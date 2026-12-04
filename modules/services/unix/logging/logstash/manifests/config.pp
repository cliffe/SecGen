class logstash::config (
  $elasticsearch_ip,
  $elasticsearch_port = '9200',
  $logstash_port = '5044',
  Boolean $enable_security = false,
  $log_path = '/var/log/logstash',
  $data_path = '/var/lib/logstash',
  $config_path = '/etc/logstash/conf.d',
) {

  Exec { path => ['/bin','/sbin','/usr/bin', '/usr/sbin', '/usr/local/sbin'] }

  file { '/etc/logstash/logstash.yml':
    ensure => file,
    mode => '0644',
    owner => 'logstash',
    group => 'logstash',
    content => template('logstash/logstash.yml.erb')
  }

  file { '/etc/logstash/conf.d/':
    ensure => directory,
    mode   => '0775',
    owner  => 'logstash',
    group  => 'logstash',
  }

  # Index template for the beats indices: types the ECS address fields (ip,
  # long) so they can be searched by range and counted in rules. Logstash
  # installs it in Elasticsearch when the pipeline starts.
  file { '/etc/logstash/secgen-beats-template.json':
    ensure => file,
    mode   => '0644',
    owner  => 'root',
    group  => 'logstash',
    source => 'puppet:///modules/logstash/secgen-beats-template.json',
  }

  file { '/etc/logstash/conf.d/my_ls_config.conf':
    ensure => file,
    mode => '0644',
    owner => 'logstash',
    group => 'logstash',
    content => template('logstash/configfile-template.erb'),
    require => File['/etc/logstash/conf.d/']
  }

  if $enable_security {
    # Elasticsearch (same system, elasticsearch module with enable_security)
    # provides the CA, /root/es-passwords.txt and the secgen-es-api helper.
    # Logstash writes as logstash_writer, a user that can only create the
    # beats indices and their template, with its own random password.
    exec { 'logstash copy elasticsearch ca':
      command  => 'install -m 0640 -o root -g logstash /etc/elasticsearch/certs/ca/ca.crt /etc/logstash/es-ca.crt',
      provider => shell,
      creates  => '/etc/logstash/es-ca.crt',
    }
    file { '/root/.secgen-logstash-writer-role.json':
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0600',
      content => to_json({
        'cluster' => ['monitor', 'manage_index_templates'],
        'indices' => [{
          'names'      => ['auditbeat-*', 'filebeat-*'],
          'privileges' => ['create_index', 'create_doc', 'write', 'view_index_metadata'],
        }],
      }),
    }->
    exec { 'logstash writer role':
      command  => 'secgen-es-api PUT /_security/role/logstash_writer /root/.secgen-logstash-writer-role.json',
      provider => shell,
      unless   => 'secgen-es-api GET /_security/role/logstash_writer | grep -q logstash_writer',
    }->
    exec { 'logstash writer user':
      command  => "umask 077 && pw=\$(head -c 18 /dev/urandom | base64 | tr -d '/+=') && printf '{\"password\":\"%s\",\"roles\":[\"logstash_writer\"],\"full_name\":\"Logstash writer\"}' \"\$pw\" > /root/.secgen-logstash-writer.json && secgen-es-api PUT /_security/user/logstash_writer /root/.secgen-logstash-writer.json >/dev/null && printf 'LOGSTASH_ES_PASSWORD=%s\\n' \"\$pw\" > /etc/logstash/secgen-es-credentials.env; rc=\$?; rm -f /root/.secgen-logstash-writer.json; exit \$rc",
      provider => shell,
      creates  => '/etc/logstash/secgen-es-credentials.env',
    }->
    file { '/etc/logstash/secgen-es-credentials.env':
      ensure => file,
      owner  => 'root',
      group  => 'root',
      mode   => '0600',
    }
    # The deb ships no /etc/default/logstash: load the password through systemd
    file { '/etc/systemd/system/logstash.service.d':
      ensure => directory,
    }->
    file { '/etc/systemd/system/logstash.service.d/secgen-es-credentials.conf':
      ensure  => file,
      content => "[Service]\nEnvironmentFile=/etc/logstash/secgen-es-credentials.env\n",
    }~>
    exec { 'logstash daemon-reload':
      command     => 'systemctl daemon-reload',
      refreshonly => true,
    }
  }

}
