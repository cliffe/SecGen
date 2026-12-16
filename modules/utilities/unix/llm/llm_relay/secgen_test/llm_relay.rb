require_relative '../../../../../lib/post_provision_test'

class LlmRelayTest < PostProvisionTest
  def initialize
    self.module_name = 'llm_relay'
    self.module_path = get_module_path(__FILE__)
    super
  end

  def test_module
    super
    conf = '/etc/nginx/conf.d/secgen_llm_relay.conf'
    # listen_port / upstream_url come from the inputs; if the build did not record them, read what nginx was given
    port = (json_inputs['listen_port']&.first || run_command("grep -oP 'listen (\\S+:)?\\K\\d+' #{conf} | head -1")[:stdout].strip).to_i
    upstream_cfg = json_inputs['upstream_url']&.first&.sub(%r{/+$}, '')
    # allowed_networks / lab_inbound_ports: empty strings mean "not set" (the defaults are empty)
    allowed = (json_inputs['allowed_networks'] || []).reject(&:empty?)
    inbound = (json_inputs['lab_inbound_ports'] || []).reject(&:empty?)
    # per-client limits (defaults in the metadata; only checked against the config when the build recorded them)
    limits = %w[rate_limit rate_burst max_connections max_body_size].to_h { |k| [k, json_inputs[k]&.first] }
    # require_api_key: the relay is meant to hold the key and add it to every relayed request (the build fails
    # without one), or it is a pass-through relay forwarding whatever Authorization header the client sent.
    # Absent on projects built before the input existed, where the relay was expected to add a key.
    require_key = (json_inputs['require_api_key']&.first || 'true').strip.downcase != 'false'
    # whether it really does add it, read from the config nginx was given
    adds_key = run_command('grep -q "proxy_set_header Authorization" /etc/nginx/conf.d/secgen_llm_relay.conf && echo yes')[:stdout].include?('yes')
    tier(1) do
      test_local_command('nginx installed', 'which nginx', 'nginx')
      test_local_command('nftables installed', 'which nft', 'nft')
      test_command_succeeds('relay config file present', "test -f #{conf}")
      # the config holds the API key, so it is root-only
      test_local_command('relay config is mode 600', "stat -c %a #{conf}", '600')
      test_command_succeeds('firewall generator script present', 'test -x /usr/local/sbin/secgen-llm-relay-firewall')
      test_command_succeeds('nftables.conf generated', 'test -s /etc/nftables.conf')
      test_local_command('nftables enabled at boot', 'systemctl is-enabled nftables', 'enabled')
      test_command_succeeds('sysctl drop-in present', 'grep -q "net.ipv4.ip_forward = 0" /etc/sysctl.d/90-secgen-llm-relay.conf')
      # the internal NIC accepts nothing new, whatever the source address
      test_local_command('firewall drops new traffic on the internal NIC', 'cat /etc/nftables.conf',
                         'drop comment "nothing new from the internal network"')
      test_local_command('nginx enabled at boot', 'systemctl is-enabled nginx', 'enabled')
      # listen_port: the relay listens where it was told to, on its lab address(es) and 127.0.0.1
      test_local_command("nginx configured to listen on #{port}", "grep -E '^\\s*listen ' #{conf}", ":#{port};")
      # only the relayed endpoints, each an exact location with one method
      %w[/api/v1/chat/completions /api/v1/models].each do |path|
        test_local_command("exact location #{path}", "grep -F 'location = #{path} ' #{conf}", path)
      end
      test_command_succeeds('no regex locations', "! grep -E 'location\\s+~' #{conf}")
      test_local_command('chat/completions accepts POST only', "grep -A1 'location = /api/v1/chat/completions ' #{conf}",
                         'limit_except POST')
      # rate_limit / rate_burst / max_connections / max_body_size: per-client limits as configured
      test_local_command('request rate limit zone', "grep limit_req_zone #{conf}",
                         limits['rate_limit'] ? "rate=#{limits['rate_limit']}r/m" : 'zone=secgen_llm_relay_req')
      test_local_command('request burst', "grep -E '^\\s*limit_req ' #{conf}",
                         limits['rate_burst'] ? "burst=#{limits['rate_burst']} " : 'zone=secgen_llm_relay_req')
      test_local_command('connection limit', "grep -E '^\\s*limit_conn ' #{conf}",
                         limits['max_connections'] ? "secgen_llm_relay_conn #{limits['max_connections']};" : 'secgen_llm_relay_conn')
      test_local_command('request body limit', "grep client_max_body_size #{conf}",
                         limits['max_body_size'] ? "client_max_body_size #{limits['max_body_size']};" : 'client_max_body_size')
      test_command_succeeds('nginx denies other clients', "grep -qE '^\\s*deny all;' #{conf}")
      # upstream_url: proxied to the configured API
      test_local_command('nginx proxies to upstream_url', "grep proxy_pass #{conf}", upstream_cfg) if upstream_cfg
      # allowed_networks: each CIDR is an nginx allow rule and a firewall client network
      allowed.each do |net|
        test_local_command("allow #{net} in nginx", "grep allow #{conf}", "allow #{net};")
        test_local_command("#{net} in nftables.conf", 'cat /etc/nftables.conf', net)
      end
      # lab_inbound_ports: each extra port is accepted from the lab subnets
      inbound.each do |p|
        test_local_command("lab_inbound_ports #{p} in nftables.conf", 'cat /etc/nftables.conf', p)
      end
      test_command_succeeds('nginx config valid', 'nginx -t')
      if require_key
        # A relay built with no key omits the header silently and every client gets 401 from the gateway, which
        # nothing notices until someone tries to use it.
        test_command_succeeds('relay adds the API key', "grep -q 'proxy_set_header Authorization' #{conf}")
      else
        pass_check('relay key mode', adds_key ? 'relay adds the API key' : "passes the client's Authorization header through")
      end
      # the relay's own firewall, loaded at boot
      test_command_succeeds('firewall rules loaded', 'nft list table inet secgen_llm_relay')
      test_local_command('IP forwarding off', 'sysctl -n net.ipv4.ip_forward', '0')
      add_evidence('nftables ruleset', 'nft list ruleset')
    end
    tier(2) do
      test_service_up(port: port)
      test_local_command('nginx service active', 'systemctl is-active nginx | grep -x active', 'active', tier: 2)
      test_local_command('nftables firewall script --check passes', '/usr/local/sbin/secgen-llm-relay-firewall --check; echo rc=$?', 'rc=0', tier: 2)
      test_http('/', status: 403, port: port)
      # only the two endpoints are relayed: anything else on the gateway is refused by the relay
      test_http('/api/v1/admin', status: 403, port: port)
      # a relayed path with the wrong method, or with more after it, is refused too
      test_http('/api/v1/chat/completions', status: 403, port: port)
      test_http('/api/v1/models/x', status: 403, port: port)
      # nginx is on the lab address(es) and 127.0.0.1, not every address (so not the internal network's)
      if run_command("grep -q 'listen 127.0.0.1:#{port};' #{conf} && echo yes")[:stdout].include?('yes')
        test_command_succeeds("nginx not listening on all addresses on #{port}",
                              "! ss -Hltn | awk '{print $4}' | grep -Ex '(0\\.0\\.0\\.0|\\*|\\[::\\]):#{port}'", tier: 2)
      end
      # Through the relay to the upstream API: a reply from the gateway shows the relay VM kept its internal NIC
      # and can reach it; 502/504 = it can't. 401 means the gateway refused the key it was sent, which is what a
      # student's client sees, so it counts as reachable only for a pass-through relay (which sends none here).
      code = run_command("curl -s -m 30 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' " \
                         "-d '{}' http://127.0.0.1:#{port}/api/v1/chat/completions")[:stdout].strip
      if (require_key ? %w[200 400 422] : %w[200 400 401 422]).include?(code)
        pass_check('relay reaches the upstream LLM API', "HTTP #{code}")
      elsif code == '401'
        fail_check('relay reaches the upstream LLM API',
                   'HTTP 401: the gateway rejected the relay key (missing, stale or rotated), so every client is unauthorised')
      else
        fail_check('relay reaches the upstream LLM API', "HTTP #{code.empty? ? '000' : code}")
      end
      # ... and nothing else on the internal network. The target must answer when unfiltered (checked from the
      # internal network on 2026-10-10: the Spark gateway's LiteLLM port 4000 does), otherwise "blocked" proves
      # nothing. HTTP 000 = no connection.
      upstream = upstream_cfg || run_command("grep -oP 'proxy_pass \\K[^;]+' #{conf} | head -1")[:stdout].strip
      upstream_host = upstream[%r{//([\d.]+)}, 1]
      other_port = upstream.end_with?(':4000') ? 8080 : 4000
      blocked = lambda do |label, url|
        next fail_check("#{label} blocked", "no upstream host found in #{conf}") if upstream_host.nil?
        r = run_command("curl -s -m 8 --noproxy '*' -o /dev/null -w '%{http_code}' #{url}")
        code = r[:stdout].strip
        # curl 7 = could not connect, 28 = timed out; anything else (e.g. 3, bad URL) proves nothing
        if code == '000' && [7, 28].include?(r[:exit_status])
          pass_check("#{label} blocked", url)
        else
          fail_check("#{label} blocked", "#{url} answered HTTP #{code} (curl exit #{r[:exit_status]})")
        end
      end
      blocked.call("upstream host's other port", "http://#{upstream_host}:#{other_port}/")
      add_evidence('relay interfaces and routes', 'ip -4 -o addr show; ip route')
      add_evidence('nginx error log', 'tail -n 50 /var/log/nginx/error.log')
    end
    # Talk to the model itself: the one check that proves the chain a student's client uses really works end to
    # end. It runs on the relay's declared intent, not on what the config turned out to hold, so a relay that was
    # meant to carry a key and didn't fails here instead of quietly skipping.
    if require_key
      tier(3) { test_llm_interaction(port) }
    else
      skip_check('model answers through the relay', 'pass-through relay: the test has no client key to send', tier: 3)
    end
    # last, so it can't hold up the calls above: the rate limit really answers 429
    tier(2) { test_rate_limited(port, (limits['rate_burst'] || run_command("grep -oP 'burst=\\K\\d+' #{conf}")[:stdout]).to_i) }
  end

  # Requests past rate_burst get 429. GETs to chat/completions are counted by limit_req and then refused by
  # limit_except (403), so this sends nothing to the gateway.
  def test_rate_limited(port, burst)
    return skip_check('rate limit answers 429', "burst #{burst} too large to test quickly") if burst > 200
    out = run_command("for i in $(seq #{burst + 5}); do curl -s -m 5 -o /dev/null -w '%{http_code} ' " \
                      "http://127.0.0.1:#{port}/api/v1/chat/completions; done")[:stdout].split
    if out.first == '403' && out.include?('429')
      pass_check('rate limit answers 429', "#{out.count('403')} refused by method, then #{out.count('429')} x 429")
    else
      fail_check('rate limit answers 429', "codes: #{out.join(' ')}")
    end
  end

  def test_llm_interaction(port)
    base = "http://127.0.0.1:#{port}/api/v1"
    models_out = run_command("curl -s -m 30 -w '\\n%{http_code}' #{base}/models")[:stdout]
    models_body, _, models_code = models_out.rpartition("\n")
    ids = (JSON.parse(models_body)['data'] || []).map { |m| m['id'] } rescue []
    if models_code.strip == '200' && !ids.empty?
      pass_check('models listed through the relay', ids.join(', '))
    elsif models_code.strip == '200'
      # the gateway accepted the key, but its account has access to no models (an Open WebUI permission setting)
      fail_check('models listed through the relay',
                 "key accepted, but its account can see no models: grant it access in Open WebUI (#{models_body[0, 100]})")
      return
    else
      fail_check('models listed through the relay', "HTTP #{models_code.strip}: #{models_body[0, 200]}")
      return
    end

    # smart is the ghidra module's default model; it reasons first, so allow it more tokens than the reply needs
    model = %w[smart fast].find { |m| ids.include?(m) } || ids.first
    payload = { model: model, max_tokens: 400,
                messages: [{ role: 'user', content: 'Reply with exactly one word: PONG' }] }.to_json
    started = Time.now
    chat_out = run_command("curl -s -m 120 -w '\\n%{http_code}' -H 'Content-Type: application/json' " \
                           "-d '#{payload}' #{base}/chat/completions", timeout: 150)[:stdout]
    chat_body, _, chat_code = chat_out.rpartition("\n")
    reply = (JSON.parse(chat_body).dig('choices', 0, 'message', 'content') rescue nil).to_s.strip
    secs = (Time.now - started).round(1)
    if chat_code.strip == '200' && !reply.empty?
      pass_check("model '#{model}' answers through the relay", "#{secs}s: #{reply[0, 120].inspect}")
    else
      fail_check("model '#{model}' answers through the relay", "HTTP #{chat_code.strip} after #{secs}s: #{chat_body[0, 300]}")
    end
  end
end

LlmRelayTest.new.run
