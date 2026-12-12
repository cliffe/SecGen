# Kali's default xfce4-panel layout declares a whiskermenu plugin, but the
# plugin is not part of a minimal Kali install. Without it the panel aborts on
# startup, leaving the desktop with no applications menu, so install it.
class xfce_whiskermenu::install {
  ensure_packages(['xfce4-whiskermenu-plugin'])
}
