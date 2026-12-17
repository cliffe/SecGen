class hash_tools::install{
  # hashdeep ships the md5deep/sha*deep commands on every base. md5deep is only a
  # transitional package (dropped from kali-rolling), so install the real package everywhere.
  package { ['hashdeep']:
    ensure => 'installed',
  }
  case $facts['os']['name'] {
    'Debian': {
      exec { 'hash_tools_apt_update':
        command   => '/usr/bin/apt-get update --fix-missing',
        path      => ['/bin', '/usr/bin'],
        tries     => 3,
        try_sleep => 10,
      }
      package { ['debsums']:
        ensure  => 'installed',
        require => Exec['hash_tools_apt_update'],
      }
    }
  }
}
