class llm_relay::config {
  require llm_relay::install

  # The relay is only useful with a leg on the internal network: SecGen sets this fact when the system has an
  # internal_network module ("dhcp" or its static IP)
  if !$::secgen_internal_network or $::secgen_internal_network == '' {
    fail('llm_relay: this system has no internal network, so the relay cannot reach the LLM API. Add <network type="internal_network"/> to the system in the scenario.')
  }

  $secgen_parameters = secgen_functions::get_parameters($::base64_inputs_file)
  $upstream_url     = regsubst($secgen_parameters['upstream_url'][0], '/+$', '')
  # secgen.rb --llm-api-key arrives as a fact (never written to the project)
  $require_api_key = str2bool($secgen_parameters['require_api_key'][0])
  if $::llm_api_key and $::llm_api_key != '' {
    $api_key = $::llm_api_key
  } elsif $require_api_key {
    # Silently relaying without a key builds a VM set that looks healthy and answers every client 401, which is
    # only discovered when someone tries to use it. Fail here instead.
    fail('llm_relay: no API key reached the relay, so every relayed request would be unauthorised. Pass one with secgen.rb --llm-api-key (scripts/secgen-dev-run reads it from the options file as SECGEN_LLM_API_KEY), or set the module input require_api_key to false for a relay that forwards the client\'s own Authorization header.')
  } else {
    # pass-through: clients send their own key
    $api_key = ''
  }
  $listen_port      = $secgen_parameters['listen_port'][0]
  $allowed_networks = $secgen_parameters['allowed_networks'].filter |$n| { $n != '' }
  # the system's lab networks and its addresses on them, from SecGen (set alongside secgen_internal_network)
  $lab_networks     = split("${::secgen_lab_networks}", ' ').filter |$n| { $n != '' }
  $lab_ips          = split("${::secgen_lab_ips}", ' ').filter |$n| { $n != '' }
  # who may use the relay: the same networks the firewall lets in
  if empty($allowed_networks) {
    $client_networks = $lab_networks
  } else {
    $client_networks = $allowed_networks
  }
  if empty($client_networks) {
    fail('llm_relay: no lab network to serve. Give the system a lab <network> as well as its internal_network, or set allowed_networks.')
  }

  # limits per client IP, so one student cannot tie up the shared gateway
  $rate_limit      = $secgen_parameters['rate_limit'][0]
  $rate_burst      = $secgen_parameters['rate_burst'][0]
  $max_connections = $secgen_parameters['max_connections'][0]
  $max_body_size   = $secgen_parameters['max_body_size'][0]
  [$rate_limit, $rate_burst, $max_connections].each |$n| {
    unless $n =~ /^[0-9]+$/ { fail("llm_relay: rate_limit, rate_burst and max_connections must be whole numbers, got '${n}'") }
  }
  unless $max_body_size =~ /^[0-9]+[kKmM]?$/ { fail("llm_relay: max_body_size must be an nginx size such as 2m, got '${max_body_size}'") }

  # the relayed endpoints and the one method each accepts (GET also allows HEAD)
  $endpoints = {
    '/api/v1/models'           => 'GET',
    '/api/v1/chat/completions' => 'POST',
    '/api/models'              => 'GET',
    '/api/chat/completions'    => 'POST',
  }

  # holds the API key: readable by root and nginx's master process only
  file { '/etc/nginx/conf.d/secgen_llm_relay.conf':
    ensure  => file,
    content => template('llm_relay/secgen_llm_relay.conf.erb'),
    mode    => '0600',
    owner   => 'root',
    group   => 'root',
    notify  => Service['nginx'],
  }
}
