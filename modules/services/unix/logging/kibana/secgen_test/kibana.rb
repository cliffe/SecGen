require_relative '../../../../../lib/post_provision_test'

class KibanaTest < PostProvisionTest
  def initialize
    self.module_name = 'kibana'
    self.module_path = get_module_path(__FILE__)
    super
    # the module's port input is kibana_port, not port
    kp = json_inputs['kibana_port']&.first
    self.port = kp.to_i if kp
  end

  def test_module
    super
    # kibana_ip is applied as server.host in kibana.yml (it used to be set from
    # elasticsearch_ip), so it is checked below.
    tier(1) do
      test_local_command('kibana installed?', 'dpkg -l kibana | grep -E "^ii"', 'kibana')
      # kibana.yml carries the configured listen port and Elasticsearch endpoint
      if (kp = json_inputs['kibana_port']&.first)
        test_local_command('kibana.yml server.port', 'cat /etc/kibana/kibana.yml', "server.port: #{kp}")
      end
      if (ki = json_inputs['kibana_ip']&.first)
        test_local_command('kibana.yml server.host', 'cat /etc/kibana/kibana.yml', "server.host: \"#{ki}\"")
      end
      es_ip = json_inputs['elasticsearch_ip']&.first
      es_port = json_inputs['elasticsearch_port']&.first
      scheme = secure? ? 'https' : 'http'
      if es_ip && es_port
        test_local_command('kibana.yml elasticsearch.hosts', 'cat /etc/kibana/kibana.yml',
                           "#{scheme}://#{es_ip}:#{es_port}")
      end
      if secure?
        test_local_command('kibana.yml elasticsearch.username', 'cat /etc/kibana/kibana.yml', 'elasticsearch.username: "kibana_system"')
        # the password is not in kibana.yml: systemd loads it from a root-only file
        test_local_command('kibana.yml password from the environment', 'cat /etc/kibana/kibana.yml', '${KIBANA_ES_PASSWORD}')
        test_local_command('credentials file root only', 'stat -c "%U:%G %a" /etc/kibana/secgen-es-credentials.env', 'root:root 600')
        test_local_command('credentials file loaded by systemd', 'systemctl show kibana -p EnvironmentFiles', '/etc/kibana/secgen-es-credentials.env')
        test_local_command('elasticsearch CA installed', 'stat -c "%U:%G %a" /etc/kibana/es-ca.crt', 'root:kibana 640')
        # the package's /etc/default/kibana must be intact (it sets KBN_PATH_CONF)
        test_local_command('/etc/default/kibana intact', 'cat /etc/default/kibana', 'KBN_PATH_CONF')
      end
    end
    tier(1) do
      test_local_command('kibana binary present', 'ls /usr/share/kibana/bin/kibana', 'kibana')
      test_local_command('kibana service enabled', 'systemctl is-enabled kibana', 'enabled')
      test_local_command('kibana.yml owner and mode', 'stat -c "%U:%G %a" /etc/kibana/kibana.yml', 'kibana:kibana 660')
    end
    # Kibana answers 503 "not ready yet" for minutes after the service starts,
    # until it has connected to Elasticsearch; settle here so the status check
    # does not race it.
    wait_for_kibana
    tier(2) do
      test_command_succeeds('kibana service active', 'systemctl is-active kibana')
      # the server process runs as the kibana account
      test_local_command('kibana process owner', 'ps -eo user:20,args | grep [k]ibana', 'kibana')
      test_service_up
      test_http('/api/status', port: self.port, match: 'overall')
      if secure?
        # green only once Kibana has logged in to Elasticsearch as kibana_system
        test_local_command('kibana connected to elasticsearch',
                           "curl -s http://#{json_inputs['kibana_ip']&.first || 'localhost'}:#{self.port}/api/status | grep -o '\"overall\":{[^}]*' | grep -o '\"state\":\"[a-z]*\"'",
                           '"state":"green"')
        # Kibana's own pages need a login
        test_http('/login', port: self.port, status: 200, label: 'login page served')
      end
    end
  end

  def secure?
    json_inputs['enable_security']&.first.to_s == 'true'
  end

  def wait_for_kibana
    tries = 0
    loop do
      response = http_get('/api/status', port: self.port)
      break if response[:status].to_i == 200 && response[:body].to_s.include?('overall')
      tries += 1
      break if tries >= 30 # ~5 minutes at 10s each
      sleep 10
    end
  end
end

KibanaTest.new.run
