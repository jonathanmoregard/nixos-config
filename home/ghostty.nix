{ pkgs, ... }:
{
  home.packages = [ pkgs.ghostty ];

  home.file.".config/ghostty/config".text = ''
    # Single-instance mode needs a D-Bus session, which XFCE does not
    # guarantee; without one the app fails to launch from the menu.
    gtk-single-instance = false

    keybind = ctrl+minus=new_split:down
    keybind = ctrl+period=new_split:right
    keybind = ctrl+w=close_surface
    keybind = ctrl+up=goto_split:top
    keybind = ctrl+down=goto_split:bottom
  '';
}
