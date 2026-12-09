require_relative '../../../../../lib/post_provision_test'

class HostnameTest < PostProvisionTest
  def initialize
    self.module_name = 'hostname'
    self.module_path = get_module_path(__FILE__)
    super
  end

  # Utility module: tier 1 (the name is written and live) and tier 2 (it resolves).
  # The test runs after the post-build reboot, so tier 1 also shows the name survived it.
  def test_module
    super
    short = json_inputs['hostname']&.first.to_s
    domain = json_inputs['domain']&.first.to_s
    skip!('no hostname input') if short.empty?
    fqdn = domain.empty? ? short : "#{short}.#{domain}"

    out = run_command('cat /etc/hostname; echo "--"; hostname; echo "--"; hostname -f; echo "--"; ' \
                      "getent hosts '#{fqdn}'")[:stdout].to_s
    file_name, running, full, hosts_entry = out.split(/^--\n/).map(&:strip)

    tier(1) do
      check_equal('/etc/hostname holds the hostname input', file_name, short)
      check_equal('running hostname matches the input', running, short)
    end

    tier(2) do
      check_equal('hostname -f gives the fully qualified name', full, fqdn)
      fields = hosts_entry.to_s.split
      name = "getent hosts #{fqdn} resolves on 127.0.1.1"
      if fields[0] == '127.0.1.1' && fields[1] == fqdn
        pass_check(name, "#{name}: #{hosts_entry}")
      else
        fail_check(name, "expected 127.0.1.1 #{fqdn}, got: #{hosts_entry.inspect}")
      end
    end
  end

  def check_equal(name, actual, expected)
    if actual == expected
      pass_check(name, "#{name}: #{actual}")
    else
      fail_check(name, "expected #{expected.inspect}, got #{actual.inspect}")
    end
  end
end

HostnameTest.new.run
