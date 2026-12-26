# VSCodium newer than the locked nixpkgs: extensions whose `engines.vscode` the
# editor does not satisfy install but never activate (the GitHub PR extension
# needs ^1.129.0). Drop this overlay once nixpkgs catches up.
#
# Only `version` and `src` can change: `vscodeVersion` is an argument of
# vscode/generic.nix, consumed before mkDerivation, so it is corrected in
# passthru for readers only. That is safe while nothing on linux-x64 branches
# on it between the two versions; if the bundled rg path moves, the build fails
# on its `rm`.
#
# Bump: change `version` (and passthru `vscodeVersion` to the VS Code release
# it tracks), then
#   nix store prefetch-file https://github.com/VSCodium/vscodium/releases/download/<v>/VSCodium-linux-x64-<v>.tar.gz
# and paste the hash. linux-x64 only: this flake builds no darwin system.
final: prev: {
  vscodium = prev.vscodium.overrideAttrs (old: rec {
    version = "1.143.17183";
    src = prev.fetchurl {
      url = "https://github.com/VSCodium/vscodium/releases/download/${version}/VSCodium-linux-x64-${version}.tar.gz";
      hash = "sha256-sRPHzFViTwd5/hlBabtsBJeFv6rCAzyEuKTaaERdcq8="; # pragma: allowlist secret
    };
    passthru = old.passthru // { vscodeVersion = "1.143.1"; };
  });
}
