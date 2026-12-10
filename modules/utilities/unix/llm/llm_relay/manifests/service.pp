class llm_relay::service {
  require llm_relay::config

  service { 'nginx':
    ensure  => running,
    enable  => true,
    # ip_nonlocal_bind first: nginx listens on the lab address only
    require => Exec['apply llm_relay sysctl'],
  }
}
