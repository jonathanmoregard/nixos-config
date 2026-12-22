{ pkgs, lib, ... }:
# Autodoro pomodoro timer. The script lives in ~/Repos/autodoro; this module
# provides its runtime environment (NixOS has no /bin/bash and no global GI
# typelibs, so without the wrapper the service fails with 203/EXEC or "Namespace
# Gtk not available") and restarts the service on `git push` from that repo.
let
  pythonEnv = pkgs.python3.withPackages (ps: with ps; [ pygobject3 ]);

  # Typelibs the script's gi imports touch; Pango/Atk/HarfBuzz because Gtk's
  # typelib references them. `.out` explicitly: several of these default to
  # `.bin` but ship their typelibs in `.out`.
  giTypelibPath = lib.makeSearchPath "lib/girepository-1.0" [
    pkgs.gtk3.out
    pkgs.gdk-pixbuf.out
    pkgs.pango.out
    pkgs.atk.out
    pkgs.harfbuzz.out
    pkgs.glib.out
    pkgs.gobject-introspection.out
  ];

  # A loader cache with the webp loader added, since blocker.py loads a .webp
  # image. Loader .so paths go as arguments: GDK_PIXBUF_MODULEDIR honors only
  # one directory and silently drops a second.
  pixbufModuleFile = pkgs.runCommand "autodoro-gdk-pixbuf-loaders.cache" {
    nativeBuildInputs = [ pkgs.gdk-pixbuf ];
  } (import ../lib/script.nix ./autodoro-gdk-pixbuf-loaders.sh {
    gdk_pixbuf = pkgs.gdk-pixbuf.out;
    webp_pixbuf_loader = pkgs.webp-pixbuf-loader;
  });

  runtimeInputs = [
    pkgs.bash
    pkgs.coreutils
    pkgs.procps                 # ps
    pkgs.pulseaudio             # pactl, paplay
    pkgs.xprintidle
    pkgs.cinnamon-screensaver   # cinnamon-screensaver-command
    pythonEnv
  ];

  envExports = ''
    export GI_TYPELIB_PATH="${giTypelibPath}''${GI_TYPELIB_PATH:+:$GI_TYPELIB_PATH}"
    export GDK_PIXBUF_MODULE_FILE="${pixbufModuleFile}"
  '';

  launcher = pkgs.writeShellApplication {
    name = "autodoro";
    inherit runtimeInputs;
    text = ''
      ${envExports}
      exec "$HOME/Repos/autodoro/autodoro.sh" "$@"
    '';
  };

  # Same env and PATH as the launcher for any command; the VM test runs its
  # smoke checks through it.
  envWrapper = pkgs.writeShellApplication {
    name = "autodoro-env";
    inherit runtimeInputs;
    text = ''
      ${envExports}
      exec "$@"
    '';
  };
in
{
  home.packages = [ launcher envWrapper ];

  systemd.user.services.autodoro = {
    Unit = {
      Description = "Autodoro pomodoro timer";
      After = [ "graphical-session.target" ];
      PartOf = [ "graphical-session.target" ];
      # Caps a crash loop after a bad push; the next push restarts it.
      StartLimitIntervalSec = 30;
      StartLimitBurst = 5;
    };
    Service = {
      ExecStart = "${launcher}/bin/autodoro";
      ExecCondition = "/bin/sh -c 'test -f %h/Repos/autodoro/autodoro.sh'";
      Restart = "on-failure";
      RestartSec = "2s";
      Environment = [
        "DISPLAY=:0"
        "DBUS_SESSION_BUS_ADDRESS=unix:path=%t/bus"
      ];
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };

  # Restart after a push from ~/Repos/autodoro, via the shared pre-push hook
  # (home/git-hooks.nix). `|| true` so a systemd error never blocks the push.
  homeGitHooks.prePush = [
    {
      name = "autodoro-reload";
      repoPath = "$HOME/Repos/autodoro";
      body = ''
        ${pkgs.systemd}/bin/systemctl --user restart autodoro.service || true
      '';
    }
  ];
}
