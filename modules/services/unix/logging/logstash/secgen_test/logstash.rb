require_relative '../../../../../lib/post_provision_test'

class LogstashTest < PostProvisionTest
  def initialize
    self.module_name = 'logstash'
    self.module_path = get_module_path(__FILE__)
    super
    # the module's port input is logstash_port, not port
    lp = json_inputs['logstash_port']&.first
    self.port = lp.to_i if lp
  end

  def test_module
    super
    tier(1) do
      test_local_command('logstash installed?', 'dpkg -l logstash | grep -E "^ii"', 'logstash')
      test_local_command('logstash binary present', 'ls /usr/share/logstash/bin/logstash', 'logstash')
      test_local_command('logstash service enabled', 'systemctl is-enabled logstash', 'enabled')
      test_local_command('logstash.yml paths', 'cat /etc/logstash/logstash.yml', '/etc/logstash/conf.d')
      test_local_command('combined_path.rb installed', 'ls /etc/logstash/combined_path.rb', '/etc/logstash/combined_path.rb')
      # the pipeline config holds the configured beats port and Elasticsearch endpoint
      if (lp = json_inputs['logstash_port']&.first)
        test_local_command('pipeline beats port', 'cat /etc/logstash/conf.d/my_ls_config.conf', "port => #{lp}")
      end
      es_ip = json_inputs['elasticsearch_ip']&.first
      es_port = json_inputs['elasticsearch_port']&.first
      if es_ip && es_port
        test_local_command('pipeline elasticsearch output', 'cat /etc/logstash/conf.d/my_ls_config.conf',
                           "#{es_ip}:#{es_port}")
      end
      # no debug outputs: they fed Logstash's own output back into the logs it ships and filled the disk
      test_local_command('no stdout or file debug outputs',
                         "grep -qE '^[[:space:]]*(stdout|file)[[:space:]]*\\{' /etc/logstash/conf.d/my_ls_config.conf || echo none", 'none')
      test_local_command('sshd lines parsed', 'cat /etc/logstash/conf.d/my_ls_config.conf', 'sshd_parsed')
      test_local_command('index template installed', 'cat /etc/logstash/secgen-beats-template.json', '"type": "ip"')
      # filebeat lines get a content ID, so a log rewritten in place is not indexed twice
      test_local_command('log lines deduplicated', 'cat /etc/logstash/conf.d/my_ls_config.conf', 'document_id => "%{[@metadata][doc_id]}"')
      test_local_command('pipeline loads the index template', 'cat /etc/logstash/conf.d/my_ls_config.conf', 'template_name => "secgen-beats"')
      if secure?
        test_local_command('pipeline writes over HTTPS', 'cat /etc/logstash/conf.d/my_ls_config.conf', "https://#{es_ip}:#{es_port}") if es_ip && es_port
        test_local_command('pipeline writes as logstash_writer', 'cat /etc/logstash/conf.d/my_ls_config.conf', 'user => "logstash_writer"')
        test_local_command('credentials file root only', 'stat -c "%U:%G %a" /etc/logstash/secgen-es-credentials.env', 'root:root 600')
        test_local_command('credentials file loaded by systemd', 'systemctl show logstash -p EnvironmentFiles', '/etc/logstash/secgen-es-credentials.env')
        test_local_command('elasticsearch CA installed', 'stat -c "%U:%G %a" /etc/logstash/es-ca.crt', 'root:logstash 640')
      end
    end
    tier(2) do
      test_local_command('logstash process running?', 'ps -ef | grep "[l]ogstash"', 'logstash')
      # the pipeline runs as the logstash account
      test_local_command('logstash process owner', 'ps -eo user:20,args | grep [l]ogstash', 'logstash')
      test_command_succeeds('logstash service active', 'systemctl is-active logstash')
      # The beats input listens on logstash_port; there is no HTTP endpoint by default
      test_service_up
      if secure?
        # Elasticsearch is on this system (needed for security): check through its API helper
        test_local_command('logstash_writer user', '/usr/local/sbin/secgen-es-api GET /_security/user/logstash_writer', '"logstash_writer"')
        test_local_command('logstash_writer role limited to the beats indices',
                           '/usr/local/sbin/secgen-es-api GET /_security/role/logstash_writer', '"auditbeat-*","filebeat-*"')
        test_local_command('index template loaded into elasticsearch', '/usr/local/sbin/secgen-es-api GET /_template/secgen-beats', '"ip"')
      end
    end
  end

  def secure?
    json_inputs['enable_security']&.first.to_s == 'true'
  end
end

LogstashTest.new.run
