class sudo_rule::config {
  $secgen_parameters = secgen_functions::get_parameters($::base64_inputs_file)
  $username = $secgen_parameters['username'][0]
  $commands = $secgen_parameters['commands'].filter |$c| { $c != '' }
  $nopasswd = str2bool($secgen_parameters['nopasswd'][0])
  $given_name = $secgen_parameters['rule_name'] ? {
    Array   => "${secgen_parameters['rule_name'][0]}",
    default => '',
  }

  ensure_packages(['sudo'])

  if $username =~ /^[a-z_][a-z0-9_-]*$/ and !empty($commands) {
    $tag = $nopasswd ? { true => 'NOPASSWD: ', default => '' }
    $command_list = join($commands, ', ')

    # Debian's /etc/sudoers already has @includedir /etc/sudoers.d. sudo skips
    # files there whose names contain a dot, so the name keeps to [A-Za-z0-9_-].
    $rule_file = $given_name ? {
      /^[A-Za-z0-9_-]+$/ => $given_name,
      default            => "secgen-${username}",
    }
    file { "/etc/sudoers.d/${rule_file}":
      ensure       => file,
      owner        => 'root',
      group        => 'root',
      mode         => '0440',
      content      => "# SecGen sudo_rule\n${username} ALL=(root) ${tag}${command_list}\n",
      validate_cmd => '/usr/sbin/visudo -cf %',
      require      => Package['sudo'],
    }
  } else {
    notice("sudo_rule: nothing to do (username '${username}', ${commands.length} commands)")
  }
}
