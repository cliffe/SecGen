require_relative '../../../../../lib/post_provision_test'

class ElasticsearchTest < PostProvisionTest
  def initialize
    self.module_name = 'elasticsearch'
    self.module_path = get_module_path(__FILE__)
    super
    # the port comes only from the elasticsearch_port input (no port input exists)
    es_port = json_inputs['elasticsearch_port']&.first
    self.port = es_port.to_i if es_port
  end

  def test_module
    super
    es_ip = self.json_inputs['elasticsearch_ip']&.first
    es_port = self.json_inputs['elasticsearch_port']&.first
    secure = self.json_inputs['enable_security']&.first.to_s == 'true'

    tier(1) do
      test_local_command('elasticsearch installed?', 'dpkg -l elasticsearch | grep -E "^ii"', 'elasticsearch')
      test_local_command('elastic apt repository configured', 'cat /etc/apt/sources.list.d/elastic-7.x.list', 'artifacts.elastic.co')
      test_local_command('java installed', 'java -version 2>&1', 'version')
      test_local_command('elasticsearch.yml permissions', 'stat -c "%U:%G %a" /etc/elasticsearch/elasticsearch.yml', 'root:elasticsearch 644')
      test_local_command('node name configured', 'cat /etc/elasticsearch/elasticsearch.yml', 'node.name: my_es_node')
      test_local_command('startup timeout drop-in', 'cat /etc/systemd/system/elasticsearch.service.d/startup-timeout.conf', 'TimeoutStartSec=180')
      test_local_command('service enabled', 'systemctl is-enabled elasticsearch', 'enabled')
      test_local_command('service active', 'systemctl is-active elasticsearch | grep -x active', 'active')
      # inputs are rendered into the configuration
      # binds all interfaces: the VLAN IP isn't up at Puppet-apply time; tier 2 checks elasticsearch_ip answers
      test_local_command('network.host binds all interfaces', 'cat /etc/elasticsearch/elasticsearch.yml', 'network.host: 0.0.0.0')
      test_local_command('http.port from elasticsearch_port', 'cat /etc/elasticsearch/elasticsearch.yml', "http.port: #{es_port}") if es_port
      if secure
        test_local_command('security enabled', 'cat /etc/elasticsearch/elasticsearch.yml', 'xpack.security.enabled: true')
        test_local_command('HTTPS enabled', 'cat /etc/elasticsearch/elasticsearch.yml', 'xpack.security.http.ssl.enabled: true')
        test_local_command('single-node discovery', 'cat /etc/elasticsearch/elasticsearch.yml', 'discovery.type: single-node')
        test_local_command('node certificate readable by the service', 'stat -c "%U:%G %a" /etc/elasticsearch/certs/node/node.key', 'root:elasticsearch 640')
        # the file's contents are never printed: only whether the elastic line is there
        test_local_command('generated passwords saved', "grep -q '^PASSWORD elastic = ' /root/es-passwords.txt && echo present", 'present')
        test_local_command('generated passwords root only', 'stat -c "%U:%G %a" /root/es-passwords.txt', 'root:root 600')
        test_local_command('API helper root only', 'stat -c "%U:%G %a" /usr/local/sbin/secgen-es-api', 'root:root 700')
      end
    end
    tier(2) do
      test_service_up
      if secure
        # anonymous requests are refused; the elastic user (via the helper) gets in
        test_http('/', port: self.port, scheme: 'https', status: 401, label: 'anonymous HTTPS request refused')
        test_local_command('elastic user authenticates', '/usr/local/sbin/secgen-es-api GET /', 'cluster_name')
        test_local_command('node name', '/usr/local/sbin/secgen-es-api GET /', 'my_es_node')
        test_local_command('cluster health', '/usr/local/sbin/secgen-es-api GET /_cluster/health', 'status')
        test_local_command('API keys enabled', '/usr/local/sbin/secgen-es-api GET /_xpack/usage', '"api_key_service":{"enabled":true')
        if es_ip && es_port
          test_local_command('answers HTTPS on elasticsearch_ip',
                             "curl -s -o /dev/null -w '%{http_code}' --cacert /etc/elasticsearch/certs/ca/ca.crt https://#{es_ip}:#{es_port}/", '401')
        end
        # each account (password of 6+ characters) has a superuser login
        (self.json_inputs['accounts'] || []).reject { |a| a.to_s.strip.empty? }.each do |raw|
          account = JSON.parse(raw) rescue next
          next if account['password'].to_s.length < 6
          test_local_command("login for #{account['username']}",
                             "/usr/local/sbin/secgen-es-api GET /_security/user/#{account['username']}", '"superuser"')
        end
      else
        test_http('/', port: self.port, match: 'cluster_name')
        test_http('/', port: self.port, match: 'my_es_node')
        test_http('/_cluster/health', port: self.port, match: 'status')
        # reachable on the configured address as well as via loopback
        if es_ip && es_port
          test_local_command('answers on elasticsearch_ip', "curl -s http://#{es_ip}:#{es_port}/", 'cluster_name')
        end
      end
      # the server binary runs as the service account
      test_local_command('elasticsearch binary runs', '/usr/share/elasticsearch/bin/elasticsearch --version', 'Version: 7.10.0', user: 'elasticsearch')
    end
  end
end

ElasticsearchTest.new.run
