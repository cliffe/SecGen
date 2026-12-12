class xfce::install{
  package { ['xfce4','lightdm']:
    ensure => 'installed',
  }

  # Kali's panel layout (/etc/xdg/xfce4/panel/default.xml) declares a
  # whiskermenu plugin, which a minimal Kali install does not ship, so the
  # applications menu is missing from the panel on first login. Debian's
  # layout uses applicationsmenu and does not need this.
  if $operatingsystem == 'Kali' {
    ensure_packages(['xfce4-whiskermenu-plugin'])
  }
}
