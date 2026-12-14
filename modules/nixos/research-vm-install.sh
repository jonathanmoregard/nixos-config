vm=${1:?vm}
runner=${2:?runner}
toplevel=${3:?toplevel}
STATE=/var/lib/microvms/$vm
# relink <name> <target>: atomically, owned as microvm.nix's links.
relink() {
  ln -sfnT "$2" "$STATE/.$1.tmp"
  chown -h microvm:kvm "$STATE/.$1.tmp"
  mv -fT "$STATE/.$1.tmp" "$STATE/$1"
}
was=$(readlink "$STATE/next" 2>/dev/null || true)
relink next "$runner"
# microvm.nix's own: the toplevel in the unit keeps it changing with
# the guest.
ln -sfnT "$toplevel" "$STATE/toplevel"
if [ ! -e "$STATE/current/bin/microvm-run" ]; then
  relink current "$runner"
  echo "install-microvm-$vm: current names no bootable runner; seeded it from next ($runner)"
fi
if [ "$was" != "$runner" ]; then
  echo "install-microvm-$vm: next $was -> $runner"
  systemctl restart --no-block "research-vm-roll-retry-$vm.timer" \
    || echo "install-microvm-$vm: could not arm research-vm-roll-retry-$vm.timer; the path unit's trigger remains"
fi
