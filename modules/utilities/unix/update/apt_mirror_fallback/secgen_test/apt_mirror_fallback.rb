require_relative '../../../../../lib/post_provision_test'

class AptMirrorFallbackTest < PostProvisionTest
  STATE_FILE = '/var/lib/apt-mirror-fallback.state'
  # the same pattern the script uses for a mirrored source
  MIRROR_RE = 'https?://([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]+)?/(([A-Za-z0-9-]+\.)+[A-Za-z]{2,})(/|[[:space:]]|$)'
  SOURCES = '/etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources'

  def initialize
    self.module_name = 'apt_mirror_fallback'
    self.module_path = get_module_path(__FILE__)
    super
  end

  def test_module
    super
    tier(1) do
      test_command_succeeds('script installed and executable', 'test -x /usr/local/sbin/apt-mirror-fallback')
      test_command_succeeds('outcome recorded', "test -s #{STATE_FILE}")
    end

    tier(2) do
      # The update itself can't be re-run here: tests run after the provisioning network has gone.
      state = run_command("cat #{STATE_FILE}")[:stdout].to_s.strip
      mirrored = run_command("grep -lE '#{MIRROR_RE}' #{SOURCES} 2>/dev/null")[:stdout].to_s.split("\n")

      case state
      when 'mirror'
        pass_check('update succeeded from the configured sources', 'sources left unchanged')
      when 'direct'
        if mirrored.empty?
          pass_check('fell back to the upstream hosts', 'no mirrored sources remain')
        else
          fail_check('fell back to the upstream hosts', "mirrored sources remain in: #{mirrored.join(', ')}")
        end
        test_command_succeeds('original sources backed up', 'ls /var/backups/apt-mirror-fallback/ | grep -q .')
      else
        fail_check('apt-get update succeeded', "state file says '#{state}'")
      end

      test_command_succeeds('apt lists hold package indexes', 'ls /var/lib/apt/lists | grep -q _Packages')
      test_local_command('apt-cache sees a candidate', 'apt-cache policy apt', 'Candidate:')
    end
  end
end

AptMirrorFallbackTest.new.run
