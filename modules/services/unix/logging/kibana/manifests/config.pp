class kibana::config (
  $elasticsearch_ip,
  $kibana_ip = 'localhost',
  $elasticsearch_port = '9200',
  $kibana_port = '5601',
  Boolean $enable_security = false,
) {

  Exec { path => ['/bin','/sbin','/usr/bin', '/usr/sbin'] }

  # Configure Kibana
  file { '/etc/kibana/kibana.yml':
    ensure => file,
    mode => '0660',
    owner => 'kibana',
    group => 'kibana',
    content => template('kibana/kibana.yml.erb')
  }

  if $enable_security {
    # Elasticsearch (same system, elasticsearch module with enable_security)
    # has generated the kibana_system password and the CA. kibana.yml reads
    # the password from the environment; systemd loads it from a root-only
    # file. (/etc/default/kibana belongs to the package: leave it alone.)
    exec { 'kibana copy elasticsearch ca':
      command  => 'install -m 0640 -o root -g kibana /etc/elasticsearch/certs/ca/ca.crt /etc/kibana/es-ca.crt',
      provider => shell,
      creates  => '/etc/kibana/es-ca.crt',
    }
    exec { 'kibana elasticsearch credentials':
      command  => "umask 077 && pw=\$(awk '\$1==\"PASSWORD\" && \$2==\"kibana_system\" {print \$4}' /root/es-passwords.txt) && [ -n \"\$pw\" ] && printf 'KIBANA_ES_PASSWORD=%s\\n' \"\$pw\" > /etc/kibana/secgen-es-credentials.env",
      provider => shell,
      creates  => '/etc/kibana/secgen-es-credentials.env',
    }->
    file { '/etc/kibana/secgen-es-credentials.env':
      ensure => file,
      owner  => 'root',
      group  => 'root',
      mode   => '0600',
    }
    file { '/etc/systemd/system/kibana.service.d':
      ensure => directory,
    }->
    file { '/etc/systemd/system/kibana.service.d/secgen-es-credentials.conf':
      ensure  => file,
      content => "[Service]\nEnvironmentFile=/etc/kibana/secgen-es-credentials.env\n",
    }~>
    exec { 'kibana daemon-reload':
      command     => 'systemctl daemon-reload',
      refreshonly => true,
    }
  }

}
