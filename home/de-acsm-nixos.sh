cp @deacsmUpstream@ input.zip
mkdir unpacked && cd unpacked
unzip -q ../input.zip

python3 <<'PYEOF'
import os
p = "__init__.py"
src = open(p).read()
needle = 'sys.path.insert(0, os.path.join(self.moddir, "asn1crypto"))'
inject = (
    needle + "\n"
    + " " * 12 + "# NIX_PATCH: oscrypto's ctypes loader can't find libcrypto on NixOS;\n"
    + " " * 12 + "# pin absolute libcrypto/libssl paths before the libadobe imports\n"
    + " " * 12 + "# below pull in oscrypto submodules.\n"
    + " " * 12 + "import oscrypto as _osc\n"
    + " " * 12 + f'_osc.use_openssl({os.environ["libcrypto"]!r}, {os.environ["libssl"]!r})'
)
new = src.replace(needle, inject, 1)
assert new != src, "NIX_PATCH anchor not found in DeACSM __init__.py"
open(p, "w").write(new)
PYEOF

zip -qr $out *
