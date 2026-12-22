# tuxedo-drivers' Makefile splices $(MAKEFLAGS) into a shell recipe
# (`make -C $(KDIR) M=$(PWD) $(MAKEFLAGS) modules`). nixpkgs' kernel signing
# override (`cmd_sign=<kmodigest>$(space)$@`, kernel/common-flags.nix) lands in
# MAKEFLAGS as `$$(space)`, which bash reads as its PID and a syntax error.
# Dropping the splice is safe: make passes command-line variables to a sub-make
# anyway, and the build still logs a SIGN line per .ko.
#
# `--replace-fail` is the removal condition: when the Makefile is fixed, this
# overlay fails loudly instead of doing nothing.
final: prev: {
  linuxPackages = prev.linuxPackages.extend (
    kfinal: kprev: {
      tuxedo-drivers = kprev.tuxedo-drivers.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace Makefile --replace-fail ' $(MAKEFLAGS)' ""
        '';
      });
    }
  );
}
