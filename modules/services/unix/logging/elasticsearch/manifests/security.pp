# Runs once Elasticsearch is up with security enabled: generates the passwords
# of the built-in users, installs a helper for calling the local API as the
# elastic user, and gives each account an Elasticsearch/Kibana login.
#
# Passwords are written to /root/es-passwords.txt (root only) and never put on
# a command line. Kibana and Logstash on the same system read them from there.
class elasticsearch::security (
  $elasticsearch_port = '9200',
  Array $accounts = [],
) {
  Exec { path => ['/bin','/sbin','/usr/bin', '/usr/sbin', '/usr/local/sbin'] }

  $ca = '/etc/elasticsearch/certs/ca/ca.crt'
  $url = "https://127.0.0.1:${elasticsearch_port}"

  # Elasticsearch answers 401 over HTTPS once security is initialised
  exec { 'es wait for https':
    command   => "for i in \$(seq 1 72); do code=\$(curl -s -o /dev/null -w '%{http_code}' --cacert ${ca} ${url}/); [ \"\$code\" = 401 ] && exit 0; sleep 5; done; exit 1",
    provider  => shell,
    timeout   => 400,
    logoutput => true,
    unless    => 'test -s /root/es-passwords.txt',
  }->
  exec { 'es setup built-in user passwords':
    command  => "umask 077 && /usr/share/elasticsearch/bin/elasticsearch-setup-passwords auto -b -u ${url} > /root/es-passwords.tmp && grep -q '^PASSWORD elastic = ' /root/es-passwords.tmp && mv /root/es-passwords.tmp /root/es-passwords.txt",
    provider => shell,
    creates  => '/root/es-passwords.txt',
  }->
  file { '/usr/local/sbin/secgen-es-api':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0700',
    content => template('elasticsearch/secgen-es-api.erb'),
  }

  # A login for each account (Kibana uses Elasticsearch's users). The password
  # goes in a root-only request body, never on the command line.
  $accounts.each |$account| {
    $username = $account['username']
    $password = $account['password']
    if length("${password}") < 6 {
      notice("elasticsearch: no login for ${username}: Elasticsearch needs a password of at least 6 characters")
    } else {
      $body = "/root/.secgen-es-user-${username}.json"
      file { $body:
        ensure    => file,
        owner     => 'root',
        group     => 'root',
        mode      => '0600',
        show_diff => false,
        content   => to_json({
          'password'  => $password,
          'roles'     => ['superuser'],
          'full_name' => $username,
        }),
        require   => File['/usr/local/sbin/secgen-es-api'],
      }->
      exec { "es create user ${username}":
        command  => "secgen-es-api PUT /_security/user/${username} ${body} && rm -f ${body}",
        provider => shell,
        unless   => "secgen-es-api GET /_security/user/${username} >/dev/null 2>&1",
      }
    }
  }
}
