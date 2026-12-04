class iceweasel::config {
  $secgen_params = secgen_functions::get_parameters($::base64_inputs_file)
  $accounts = $secgen_params['accounts']
  $autostart = str2bool($secgen_params['autostart'][0])
  $start_pages = $secgen_params['start_page']
  $disable_proxy = str2bool($secgen_params['disable_proxy'][0])
  $disable_https_upgrade = str2bool($secgen_params['disable_https_upgrade'][0])
  $wait_for_start_page = str2bool($secgen_params['autostart_wait_for_start_page'][0])

  # Autostart can wait for the (first) start page to answer before opening
  # Firefox, for start pages served by slow-starting services (e.g. Kibana).
  if $autostart and $wait_for_start_page and $start_pages[0] {
    $wait_url = $start_pages[0]
    ensure_packages(['curl'])
    file { '/usr/local/bin/secgen-firefox-autostart':
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0755',
      content => template('iceweasel/wait-then-firefox.sh.erb'),
    }
    $autostart_desktop = {
      content => "[Desktop Entry]\nName=Iceweasel\nGenericName=Iceweasel web browser\nComment=Autostart script (waits for the start page)\nExec=/usr/local/bin/secgen-firefox-autostart\nTerminal=false\nType=Application\nX-GNOME-Autostart-enabled=true\n",
    }
  } else {
    $autostart_desktop = { source => 'puppet:///modules/iceweasel/iceweasel.desktop' }
  }
  # Setup IW for each user account
  $accounts.each |$raw_account| {
    $account = parsejson($raw_account)
    $username = $account['username']
    # set home directory
    if $username == 'root' {
      $home_dir = "/root"
    } else {
      $home_dir = "/home/$username"
    }

    # add user profile
    file { ["$home_dir/", "$home_dir/.mozilla/",
      "$home_dir/.mozilla/firefox",
      "$home_dir/.mozilla/firefox/user.default"]:
      ensure => directory,
      owner  => $username,
      group  => $username,
    }->
    file { "$home_dir/.mozilla/firefox/profiles.ini":
      ensure => file,
      source => 'puppet:///modules/iceweasel/profiles.ini',
      owner  => $username,
      group  => $username,
    }->
    file { "$home_dir/.mozilla/firefox/installs.ini":
      ensure => file,
      source => 'puppet:///modules/iceweasel/installs.ini',
      owner  => $username,
      group  => $username,
    }->

    # set start page via template:
    file { "$home_dir/.mozilla/firefox/user.default/user.js":
      ensure => file,
      content => template('iceweasel/user.js.erb'),
      owner  => $username,
      group  => $username,
    }

    # autostart script
    if $autostart {
      file { ["$home_dir/.config/", "$home_dir/.config/autostart/"]:
        ensure => directory,
        owner  => $username,
        group  => $username,
        require => File["$home_dir/"],
      }

      file { "$home_dir/.config/autostart/iceweasel.desktop":
        ensure => file,
        owner  => $username,
        group  => $username,
        *      => $autostart_desktop,
      }
    }
  }
}
