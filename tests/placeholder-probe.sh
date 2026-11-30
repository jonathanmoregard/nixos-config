export XDG_CACHE_HOME=@probeCache@
printf 'read=%s\n' "$(wc -c < .gitmodules)"
if ( : > .gitmodules ) 2>/dev/null; then echo create=allowed; else echo create=blocked; fi
if ( echo x > srt-probe-write ) 2>/dev/null && rm srt-probe-write; then echo write=ok; else echo write=failed; fi
if out=$(nix flake metadata --no-write-lock-file . 2>&1); then echo nix=ok; else echo "nix=failed $out"; fi
echo READY
while [ ! -e "$1" ]; do sleep 0.2; done
