# Sets the short hostname, and the fully qualified name when a domain is given,
# in /etc/hostname, the running system and the 127.0.1.1 line of /etc/hosts.
class hostname::init {
  $secgen_parameters = secgen_functions::get_parameters($::base64_inputs_file)
  $short = $secgen_parameters['hostname'][0]
  $raw_domain = $secgen_parameters['domain']

  if $raw_domain and $raw_domain[0] and $raw_domain[0] != '' {
    $full_name = "${short}.${raw_domain[0]}"
    $hosts_line = "127.0.1.1\t${full_name} ${short}"
  } else {
    $hosts_line = "127.0.1.1\t${short}"
  }

  Exec { path => ['/bin', '/usr/bin', '/sbin', '/usr/sbin'] }

  file { '/etc/hostname':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => "${short}\n",
  }

  # hostnamectl needs systemd-hostnamed; fall back to hostname(1) where it is absent.
  exec { "set running hostname ${short}":
    command  => "hostnamectl set-hostname '${short}' || hostname '${short}'",
    unless   => "test \"`hostname`\" = '${short}'",
    provider => shell,
    require  => File['/etc/hostname'],
  }

  # The first name after the address is the one `hostname -f` reports.
  file_line { 'hostname 127.0.1.1 entry':
    path     => '/etc/hosts',
    match    => '^127\.0\.1\.1',
    line     => $hosts_line,
    multiple => true,
  }

  # cloud-init images reset the hostname at boot unless told to keep it.
  exec { 'cloud-init preserve_hostname':
    command  => "printf 'preserve_hostname: true\\n' > /etc/cloud/cloud.cfg.d/99-secgen-hostname.cfg",
    onlyif   => 'test -d /etc/cloud/cloud.cfg.d',
    unless   => 'grep -qs "^preserve_hostname: true" /etc/cloud/cloud.cfg.d/99-secgen-hostname.cfg',
    provider => shell,
  }
}
