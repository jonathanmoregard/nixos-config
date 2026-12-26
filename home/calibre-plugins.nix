{ config, pkgs, lib, ... }:
# Calibre plugins, installed with `calibre-customize -a <zip>` from an
# activation hook. A per-plugin marker holds the source store path, so a new
# store path (version or dependency bump) reinstalls just that plugin.
let
  # DeACSM: Adobe ACSM -> EPUB/PDF (github.com/Leseratte10/acsm-calibre-plugin).
  # Its bundled oscrypto finds libcrypto via ctypes.util.find_library, which
  # cannot see Nix-store openssl, so __init__.py is patched to call
  # oscrypto.use_openssl(<libcrypto>, <libssl>) before the libadobe imports.
  deacsmVersion = "v0.0.16";

  deacsmUpstream = pkgs.fetchurl {
    url = "https://github.com/Leseratte10/acsm-calibre-plugin/releases/download/${deacsmVersion}/DeACSM_0.0.16.zip";
    sha256 = "0l0bhx8kdvmvfn9z0fpkl488kgf1rcv3vchzgjjwwnwzgfi1pxmm";
  };

  deacsmPatched = pkgs.runCommand "DeACSM-${deacsmVersion}-nixos.zip" {
    nativeBuildInputs = [ pkgs.unzip pkgs.zip pkgs.python3 ];
    libcrypto = "${pkgs.openssl.out}/lib/libcrypto.so.3";
    libssl    = "${pkgs.openssl.out}/lib/libssl.so.3";
  } (import ../lib/script.nix ./de-acsm-nixos.sh {
    deacsmUpstream = deacsmUpstream;
  });

  # DeDRM: Adobe ADEPT, Kindle, Nook (github.com/noDRM/DeDRM_tools). Only
  # DeDRM_plugin.zip from the bundle, not Obok. Its crypto is PyCryptodome,
  # which calibre bundles, so it needs no patching.
  dedrmVersion = "v10.0.9";

  dedrmBundle = pkgs.fetchurl {
    url = "https://github.com/noDRM/DeDRM_tools/releases/download/${dedrmVersion}/DeDRM_tools_10.0.9.zip";
    sha256 = "1nmb38jrrgai7zahbmx9sly850qqvbk3krmpp4g8gp269bwpyvnl";
  };

  dedrmInner = pkgs.runCommand "DeDRM_plugin-${dedrmVersion}.zip" {
    nativeBuildInputs = [ pkgs.unzip ];
  } ''
    unzip -p ${dedrmBundle} DeDRM_plugin.zip > $out
  '';

  # KFX Input: Amazon KFX. kluyg/calibre-kfx-input mirrors jhowell's plugin from
  # MobileRead (login-walled) and has no tags, so it is pinned by commit.
  kfxInputRev = "44db6b6ee8c0094a98c33770575a9070ddb90fda"; # 2025-07-29

  kfxInputSrc = pkgs.fetchFromGitHub {
    owner = "kluyg";
    repo  = "calibre-kfx-input";
    rev   = kfxInputRev;
    hash  = "sha256-wO+dsF23c6p8jPpHKWHrSnFNpo92lHxLGNX+NYYZnHE=";
  };

  kfxInputZip = pkgs.runCommand "KFXInput-${builtins.substring 0 7 kfxInputRev}.zip" {
    nativeBuildInputs = [ pkgs.zip ];
  } ''
    cd ${kfxInputSrc}
    zip -qr $out . -x '.gitignore' -x '*/.git/*'
  '';

  plugins = {
    DeACSM   = deacsmPatched;
    DeDRM    = dedrmInner;
    KFXInput = kfxInputZip;
  };
in
{
  # DeACSM's Adobe authorization and DeDRM's key import stay one-time GUI steps
  # in calibre.
  home.activation.installCalibrePlugins = lib.hm.dag.entryAfter ["writeBoundary"] ''
    mkdir -p "$HOME/.config/calibre/plugins"
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: src: ''
      marker="$HOME/.config/calibre/plugins/.${name}-source"
      want=${src}
      if [ "$(cat "$marker" 2>/dev/null)" != "$want" ]; then
        if ${pkgs.calibre}/bin/calibre-customize -a "$want"; then
          printf '%s' "$want" > "$marker"
        fi
      fi
    '') plugins)}
  '';
}
