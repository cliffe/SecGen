require_relative '../../../../../lib/post_provision_test'

class XfceTest < PostProvisionTest
  def initialize
    self.module_name = 'xfce'
    self.module_path = get_module_path(__FILE__)
    super
  end

  def test_module
    super
    # no inputs to check: the module takes none
    tier(1) do
      test_local_command('xfce4 installed?', 'dpkg -l xfce4 | grep -E "^ii"', 'xfce4')
      test_local_command('lightdm installed?', 'dpkg -l lightdm | grep -E "^ii"', 'lightdm')
    end
    # the whiskermenu plugin is only installed where the panel layout needs it
    if run_command('. /etc/os-release; echo $ID')[:stdout].to_s.strip == 'kali'
      tier(1) do
        test_local_command('whiskermenu plugin installed?',
                           'dpkg -l xfce4-whiskermenu-plugin | grep -E "^ii"',
                           'xfce4-whiskermenu-plugin')
      end
      tier(2) do
        test_command_succeeds('panel can load the plugin the layout declares',
                              'test -f /usr/share/xfce4/panel/plugins/whiskermenu.desktop')
      end
    end
    tier(2) do
      test_command_succeeds('xfce4-session binary exists', 'test -x /usr/bin/xfce4-session')
      test_local_command('xfce4-session runs', 'xfce4-session --version', 'xfce4-session')
      test_command_succeeds('lightdm runs', 'lightdm --version')
      test_command_succeeds('display manager unit is present', 'systemctl cat lightdm >/dev/null')
    end
  end
end

XfceTest.new.run
