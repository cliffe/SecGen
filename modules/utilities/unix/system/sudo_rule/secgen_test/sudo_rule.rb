require_relative '../../../../../lib/post_provision_test'
require 'shellwords'

# Checks the sudoers drop-in exists, parses, and lets the user run each command.
class SudoRuleTest < PostProvisionTest
  def initialize
    self.module_name = 'sudo_rule'
    self.module_path = get_module_path(__FILE__)
    super
  end

  def test_module
    super
    username = (self.json_inputs['username'] || [])[0].to_s
    commands = (self.json_inputs['commands'] || []).reject(&:empty?)
    nopasswd = (self.json_inputs['nopasswd'] || ['true'])[0].to_s == 'true'
    rule_name = (self.json_inputs['rule_name'] || [])[0].to_s
    rule_name = "secgen-#{username}" unless rule_name.match?(/\A[A-Za-z0-9_-]+\z/)
    file = "/etc/sudoers.d/#{rule_name}"

    tier(1) do
      test_local_command("#{file} present", "test -f #{Shellwords.escape(file)} && echo ok", 'ok')
      test_local_command('sudoers parses', 'visudo -c >/dev/null 2>&1 && echo parsed', 'parsed')
      commands.each do |cmd|
        test_file_contains(file, cmd, label: "rule lists #{cmd}")
      end
      test_file_contains(file, 'NOPASSWD:', label: 'rule is NOPASSWD') if nopasswd
    end

    tier(2) do
      # sudo's own view of the user's rights (needs no password: run as root)
      commands.each do |cmd|
        test_local_command("sudo -l lists #{cmd} for #{username}",
                           "sudo -l -U #{Shellwords.escape(username)}", cmd)
      end
    end
  end
end

SudoRuleTest.new.run
