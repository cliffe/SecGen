class elasticsearch::config (
  $elasticsearch_ip,
  $elasticsearch_port = '9200',
  Boolean $enable_security = false,
  $node_name = 'my_es_node',
  $log_path = '/var/log/elasticsearch',
  $data_path = '/var/lib/elasticsearch',
) {

  Exec { path => ['/bin','/sbin','/usr/bin', '/usr/sbin'] }

  # Configure Elasticsearch
  file { '/etc/elasticsearch/elasticsearch.yml':
    ensure => file,
    mode => '0644',
    owner => 'root',
    group => 'elasticsearch',
    content => template('elasticsearch/elasticsearch.yml.erb')
  }

  if $enable_security {
    # A self-signed CA and an HTTPS certificate for the node. Security on the
    # basic licence needs HTTPS for API keys (used by Kibana's detection
    # engine and alerting). Paths must be absolute: certutil resolves relative
    # ones against /usr/share/elasticsearch.
    $certs = '/etc/elasticsearch/certs'
    $certutil = '/usr/share/elasticsearch/bin/elasticsearch-certutil'

    # elasticsearch_ip may be an address or a host name (default: localhost)
    if $elasticsearch_ip =~ /^\d+\.\d+\.\d+\.\d+$/ {
      $san = "--ip 127.0.0.1,${elasticsearch_ip} --dns localhost,${::hostname}"
    } else {
      $san = "--ip 127.0.0.1 --dns localhost,${::hostname},${elasticsearch_ip}"
    }

    ensure_packages(['unzip'])

    file { $certs:
      ensure  => directory,
      owner   => 'root',
      group   => 'elasticsearch',
      mode    => '0750',
      require => File['/etc/elasticsearch/elasticsearch.yml'],
    }->
    exec { 'es generate ca':
      command  => "${certutil} ca --pem --silent --out ${certs}/ca.zip && unzip -o -q ${certs}/ca.zip -d ${certs} && rm -f ${certs}/ca.zip",
      provider => shell,
      creates  => "${certs}/ca/ca.crt",
      require  => Package['unzip'],
    }->
    exec { 'es generate node certificate':
      command  => "${certutil} cert --pem --silent --ca-cert ${certs}/ca/ca.crt --ca-key ${certs}/ca/ca.key --name node ${san} --out ${certs}/node.zip && unzip -o -q ${certs}/node.zip -d ${certs} && rm -f ${certs}/node.zip",
      provider => shell,
      creates  => "${certs}/node/node.crt",
    }->
    exec { 'es certificate permissions':
      command  => "chown -R root:elasticsearch ${certs} && find ${certs} -type d -exec chmod 750 {} + && find ${certs} -type f -exec chmod 640 {} +",
      provider => shell,
    }
  }

}
