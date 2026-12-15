# Installs and runs apt-mirror-fallback: an apt-get update that switches mirrored APT sources to their
# upstream hosts when the mirror cannot serve a consistent index.
class apt_mirror_fallback::install {
  if $osfamily == 'Debian' {
    file { '/usr/local/sbin/apt-mirror-fallback':
      ensure => file,
      source => 'puppet:///modules/apt_mirror_fallback/apt-mirror-fallback',
      owner  => 'root',
      group  => 'root',
      mode   => '0755',
    }

    # Runs on every provision, like an apt-get update; the script only touches the sources if the update fails.
    exec { 'apt_mirror_fallback':
      command   => '/usr/local/sbin/apt-mirror-fallback',
      path      => ['/usr/local/sbin', '/usr/sbin', '/usr/bin', '/sbin', '/bin'],
      logoutput => true,
      timeout   => 1800,
      require   => File['/usr/local/sbin/apt-mirror-fallback'],
    }
  }
}
