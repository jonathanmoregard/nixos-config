# lumo: Proton's Lumo Desktop, a Tauri shell around lumo.proton.me.
#
# Not in nixpkgs. Upstream (github.com/ProtonLumo/lumo-desktop, GPL-3.0)
# publishes no GitHub releases; Linux builds ship only as .deb/.rpm from
# Proton's download host (the same URL the AUR lumo-bin package uses).
# Repackage the official .deb: unpack, autoPatchelf the single binary
# against nixpkgs' webkitgtk_4_1 stack, wrap for GSettings schemas.
#
# libayatana-appindicator is dlopen'd by Tauri's tray code (not a NEEDED
# entry), so it goes in runtimeDependencies to land on the RPATH.
#
# Pin version + hash; bump on release (no automation). The URL embeds
# the version; Proton offers no stable "latest" .deb URL.
final: prev:
let
  pname = "lumo";
  version = "0.5.11";
in
{
  lumo = prev.stdenv.mkDerivation {
    inherit pname version;

    src = prev.fetchurl {
      url = "https://proton.me/download/lumo/linux/${version}/Lumo_${version}_amd64.deb";
      hash = "sha256-BuH2+BFeqI1419UZwTr3/apKb4fZfq++jGeBoUmgG+A="; # pragma: allowlist secret
    };

    nativeBuildInputs = with prev; [
      dpkg
      autoPatchelfHook
      wrapGAppsHook3
    ];

    buildInputs = with prev; [
      webkitgtk_4_1
      gtk3
      libsoup_3
      glib
      cairo
      gdk-pixbuf
      dbus
      glib-networking
    ];

    runtimeDependencies = [ prev.libayatana-appindicator ];

    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -r usr/* $out/
      runHook postInstall
    '';

    meta = with prev.lib; {
      description = "Proton Lumo desktop app, a privacy-first AI assistant";
      homepage = "https://proton.me/lumo";
      license = licenses.gpl3Only;
      sourceProvenance = [ sourceTypes.binaryNativeCode ];
      platforms = [ "x86_64-linux" ];
      mainProgram = "lumo-desktop";
    };
  };
}
