require_relative '../../../../../lib/post_provision_test'
require 'json'
require 'shellwords'

# console: ~/soar for the first account (starter playbook, threat intel, key pair).
# responder: the soar user, its restricted key and its iptables-only sudo rule.
class SoarPlaybookTest < PostProvisionTest
  def initialize
    self.module_name = 'soar_playbook'
    self.module_path = get_module_path(__FILE__)
    super
  end

  def test_module
    super
    role = (self.json_inputs['role'] || ['console'])[0].to_s
    key = JSON.parse((self.json_inputs['soar_key'] || ['{}'])[0].to_s) rescue {}
    public_key = key['public'].to_s.split[0..1].join(' ') # type and key, without the comment
    desktop_ip = (self.json_inputs['desktop_ip'] || [''])[0].to_s
    siem_ip = (self.json_inputs['siem_ip'] || [''])[0].to_s
    kibana_port = (self.json_inputs['kibana_port'] || ['5601'])[0].to_s
    prefix = desktop_ip.split('.')[0..2].join('.')

    case role
    when 'console'
      raw = (self.json_inputs['accounts'] || []).reject { |a| a.to_s.strip.empty? }.first
      username = raw ? JSON.parse(raw)['username'] : nil
      dir = username == 'root' ? '/root/soar' : "/home/#{username}/soar"
      q = Shellwords.escape(dir)

      tier(1) do
        test_local_command('playbook present', "test -x #{q}/playbook.py && echo ok", 'ok')
        test_file_contains("#{dir}/playbook.py", "KIBANA = 'http://#{siem_ip}:#{kibana_port}'", label: 'playbook points at Kibana')
        test_file_contains("#{dir}/playbook.py", "KIBANA_USER = '#{username}'", label: 'playbook logs in as the lab account')
        test_file_contains("#{dir}/playbook.py", "DESKTOP = '#{desktop_ip}'", label: 'playbook contains the desktop')
        test_file_contains("#{dir}/threat_intel.csv", "#{prefix}.200,malicious", label: 'intel lists the malicious range')
        test_file_contains("#{dir}/threat_intel.csv", "#{prefix}.210,authorised", label: 'intel lists the scanner range')
        test_local_command('private key is owner-only', "stat -c '%a %U' #{q}/soar_key", "600 #{username}")
        test_local_command('soar dir owned by the lab account', "stat -c '%U' #{q}", username.to_s)
      end

      tier(2) do
        # the starter parses, and stops at the first TODO rather than changing anything
        test_local_command('playbook compiles', "python3 -m py_compile #{q}/playbook.py && echo compiled", 'compiled')
        test_local_command('private key matches soar_key', "ssh-keygen -y -f #{q}/soar_key", public_key) unless public_key.empty?
      end

    when 'responder'
      tier(1) do
        test_local_command('soar user exists', 'getent passwd soar', '/home/soar')
        test_file_contains('/home/soar/.ssh/authorized_keys', public_key, label: 'soar_key authorised') unless public_key.empty?
        test_file_contains('/home/soar/.ssh/authorized_keys', "from=\"#{siem_ip}\"", label: 'key limited to the SIEM server')
        test_local_command('sudo rule installed', 'test -f /etc/sudoers.d/secgen-soar && echo ok', 'ok')
      end

      tier(2) do
        test_local_command('sudoers parses', 'visudo -c >/dev/null 2>&1 && echo parsed', 'parsed')
        test_local_command('soar may run iptables', 'sudo -l -U soar', '/usr/sbin/iptables')
        test_local_command('soar may run nothing else',
                           "sudo -l -U soar | grep -c NOPASSWD", '1')
        test_local_command('iptables present', 'test -x /usr/sbin/iptables && echo ok', 'ok')
      end
    end
  end
end

SoarPlaybookTest.new.run
