unless defined('analysis_alert_action_client') {
  $secgen_parameters = secgen_functions::get_parameters($::base64_inputs_file)
  $logstash_ip = $secgen_parameters['logstash_ip'][0]
  $logstash_port = 0 + $secgen_parameters['logstash_port'][0]
  $raw_fim_paths = $secgen_parameters['file_integrity_paths'] ? { undef => [], default => $secgen_parameters['file_integrity_paths'] }
  $file_integrity_paths = $raw_fim_paths.filter |$p| { $p != '' }

  $auditd_module = {
    'module'  => 'auditd',
    'enabled' => true,
    'audit_rule_files' => ['${path.config}/audit.rules.d/*.conf'],
  }

  # Optional file_integrity module, in the same list as auditd (a second
  # top-level auditbeat.modules key would replace the auditd entry). Recursive,
  # so files in subdirectories of each path are watched too.
  if empty($file_integrity_paths) {
    $modules = [$auditd_module]
  } else {
    $modules = [$auditd_module, {
      'module'    => 'file_integrity',
      'enabled'   => true,
      'paths'     => $file_integrity_paths,
      'recursive' => true,
    }]
  }

  class { 'auditbeat':
    modules => $modules,
    outputs => {
      'logstash' => {
        'hosts' => ["$logstash_ip:$logstash_port"],
      },
    },
  }
}
