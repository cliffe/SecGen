unless defined('analysis_alert_action_server') {
  $secgen_parameters = secgen_functions::get_parameters($::base64_inputs_file)
  $elasticsearch_ip = $secgen_parameters['elasticsearch_ip'][0]
  $elasticsearch_port = 0 + $secgen_parameters['elasticsearch_port'][0]
  $enable_security = str2bool($secgen_parameters['enable_security'][0])
  $raw_accounts = $secgen_parameters['accounts'] ? { undef => [], default => $secgen_parameters['accounts'] }
  $accounts = $raw_accounts.filter |$a| { $a != '' }.map |$a| { parsejson($a) }

  class { 'elasticsearch':
    api_host        => $elasticsearch_ip,
    api_port        => $elasticsearch_port,
    enable_security => $enable_security,
    accounts        => $accounts,
  }

}
