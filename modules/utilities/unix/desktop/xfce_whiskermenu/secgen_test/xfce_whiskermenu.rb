require_relative '../../../../../lib/post_provision_test'

# No SecGen inputs: the module installs one fixed package.
class XfceWhiskermenuTest < PostProvisionTest
  def initialize
    self.module_name = 'xfce_whiskermenu'
    self.module_path = get_module_path(__FILE__)
    super
  end

  def test_module
    super
    tier(1) do
      # match the status line, not the name: dpkg echoes a missing package's name on stderr
      test_local_command('xfce4-whiskermenu-plugin package installed',
                         'dpkg -s xfce4-whiskermenu-plugin', 'Status: install ok installed')
      test_local_command('plugin .so present',
                         'test -e /usr/lib/*/xfce4/panel/plugins/libwhiskermenu.so && echo found', 'found')
    end
    tier(2) do
      # the panel reads the plugin's .desktop file to offer it in the layout
      test_local_command('panel plugin registered',
                         'cat /usr/share/xfce4/panel/plugins/whiskermenu.desktop', 'whiskermenu')
    end
  end
end

XfceWhiskermenuTest.new.run
