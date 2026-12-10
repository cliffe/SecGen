class soar_playbook::config {
  $secgen_parameters = secgen_functions::get_parameters($::base64_inputs_file)
  $role        = $secgen_parameters['role'][0]
  $soar_key    = parsejson($secgen_parameters['soar_key'][0])
  $desktop_ip  = $secgen_parameters['desktop_ip'][0]
  $siem_ip     = $secgen_parameters['siem_ip'][0]
  $kibana_port = $secgen_parameters['kibana_port'][0]

  # Threat intelligence ranges in the desktop's /24. hb_siem's bot attacks from
  # the same ranges ($malicious_ips, $scanner_ip in its lab.xml.erb): keep them in step.
  $prefix = join(split($desktop_ip, '[.]')[0, 3], '.')

  case $role {
    'console': {
      $account = parsejson($secgen_parameters['accounts'][0])
      $username = $account['username']
      $home_dir = $username ? { 'root' => '/root', default => "/home/${username}" }
      $soar_dir = "${home_dir}/soar"
      $kibana_url = "http://${siem_ip}:${kibana_port}"

      ensure_packages(['python3', 'openssh-client'])

      file { $soar_dir:
        ensure => directory,
        owner  => $username,
        group  => $username,
        mode   => '0700',
      }
      file { "${soar_dir}/playbook.py":
        ensure  => file,
        owner   => $username,
        group   => $username,
        mode    => '0750',
        content => template('soar_playbook/playbook.py.erb'),
        replace => false, # the student's own edits survive a re-provision
      }
      file { "${soar_dir}/threat_intel.csv":
        ensure  => file,
        owner   => $username,
        group   => $username,
        mode    => '0640',
        content => template('soar_playbook/threat_intel.csv.erb'),
      }
      file { "${soar_dir}/soar_key":
        ensure  => file,
        owner   => $username,
        group   => $username,
        mode    => '0600',
        content => "${soar_key['private']}\n",
      }
      file { "${soar_dir}/soar_key.pub":
        ensure  => file,
        owner   => $username,
        group   => $username,
        mode    => '0644',
        content => "${soar_key['public']}\n",
      }
    }

    'responder': {
      ensure_packages(['sudo', 'iptables'])

      user { 'soar':
        ensure     => present,
        home       => '/home/soar',
        managehome => true,
        shell      => '/bin/sh',
        password   => '!', # key login only
        comment    => 'SOAR playbook (iptables only)',
      }
      file { ['/home/soar', '/home/soar/.ssh']:
        ensure  => directory,
        owner   => 'soar',
        group   => 'soar',
        mode    => '0700',
        require => User['soar'],
      }
      # Only from the SIEM server, and no shell niceties a playbook does not need.
      file { '/home/soar/.ssh/authorized_keys':
        ensure  => file,
        owner   => 'soar',
        group   => 'soar',
        mode    => '0600',
        content => "from=\"${siem_ip}\",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding ${soar_key['public']}\n",
      }
      # sudo skips sudoers.d files whose names contain a dot.
      file { '/etc/sudoers.d/secgen-soar':
        ensure       => file,
        owner        => 'root',
        group        => 'root',
        mode         => '0440',
        content      => "# SecGen soar_playbook: the playbook may change the firewall, nothing else\nsoar ALL=(root) NOPASSWD: /usr/sbin/iptables\n",
        validate_cmd => '/usr/sbin/visudo -cf %',
        require      => [Package['sudo'], User['soar']],
      }
    }

    default: {
      notice("soar_playbook: unknown role '${role}' (console or responder): nothing to do")
    }
  }
}
