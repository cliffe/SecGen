unless defined('analysis_alert_action_server') {
  $secgen_parameters = secgen_functions::get_parameters($::base64_inputs_file)
  $elasticsearch_ip = $secgen_parameters['elasticsearch_ip'][0]
  $elasticsearch_port = 0 + $secgen_parameters['elasticsearch_port'][0]
  $logstash_port = 0 + $secgen_parameters['logstash_port'][0]
  $enable_security = str2bool($secgen_parameters['enable_security'][0])

  class { 'logstash':
    elasticsearch_ip   => $elasticsearch_ip,
    elasticsearch_port => $elasticsearch_port,
    logstash_port      => $logstash_port,
    enable_security    => $enable_security,
  }
}
