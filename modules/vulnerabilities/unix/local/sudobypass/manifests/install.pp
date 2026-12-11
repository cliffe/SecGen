class sudobypass::install {
  Exec { path => ['/bin', '/usr/bin', '/usr/local/bin', '/sbin', '/usr/sbin'] }

  $secgen_parameters = secgen_functions::get_parameters($::base64_inputs_file)
  $leaked_filenames = $secgen_parameters['leaked_filenames']
  $strings_to_leak = $secgen_parameters['strings_to_leak']
  # Debian's own build of the vulnerable sudo, for this guest's architecture (files/)
  $deb_arch = $facts['os']['architecture'] ? { /^(arm64|aarch64)$/ => 'arm64', default => 'amd64' }

  exec { 'open-sudo-bypass':
    command => "echo 'ALL ALL=(ALL,!root) /bin/bash' >> /etc/sudoers"
  }
  -> file { "/tmp/sudo_1.8.10p3-1+deb8u5_${deb_arch}.deb":
    ensure => file,
    source => "puppet:///modules/sudobypass/sudo_1.8.10p3-1+deb8u5_${deb_arch}.deb",
  }
  -> package { 'downgrade sudo':
    ensure   => installed,
    provider => dpkg,
    source   => "/tmp/sudo_1.8.10p3-1+deb8u5_${deb_arch}.deb"
  }

  # Leak a file containing a string/flag to /root/
  ::secgen_functions::leak_files { 'sudobypass-file-leak':
    storage_directory => '/root',
    leaked_filenames => $leaked_filenames,
    strings_to_leak => $strings_to_leak,
    leaked_from => "sudobypass",
    mode => '0600'
  }
}
