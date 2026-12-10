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
# The store path a runner's guest mounts as /workspace (the scraper's share
# is <src>/scraper), or nothing when it names none: the roll's src_of.
src_of() {
  local s
  s=$(cat "$1/share/microvm/virtiofs/workspace/source" 2>/dev/null || true)
  case "$s" in
    /nix/store/?*) printf '%s\n' "$s" | cut -d/ -f1-4 ;;
  esac
}
was=$(readlink "$STATE/next" 2>/dev/null || true)
relink next "$runner"
# microvm.nix's own: the toplevel in the unit keeps it changing with
# the guest.
ln -sfnT "$toplevel" "$STATE/toplevel"
arm=0
if [ ! -e "$STATE/current/bin/microvm-run" ]; then
  # The research VM's seed keeps the roll's order: only onto the code the
  # scraper's approved runner (its `current`, what its every start boots)
  # mounts; this unit runs after the scraper's installer. Otherwise
  # `current` stays, the VM cannot start, and the roll (retried) approves
  # `next` once the scraper runs that code.
  want=$(src_of "$runner")
  have=$(src_of /var/lib/microvms/scraper/current)
  if [ "$vm" = scraper ] || { [ -n "$want" ] && [ "$want" = "$have" ]; }; then
    relink current "$runner"
    echo "install-microvm-$vm: current names no bootable runner; seeded it from next ($runner)"
  else
    echo "install-microvm-$vm: current names no bootable runner; not seeded from next ($runner, ${want:-no workspace source}): the scraper's approved runner mounts ${have:-no workspace source}; the roll approves it after the scraper"
    arm=1
  fi
fi
if [ "$was" != "$runner" ]; then
  echo "install-microvm-$vm: next $was -> $runner"
  arm=1
fi
if [ "$arm" = 1 ]; then
  systemctl restart --no-block "research-vm-roll-retry-$vm.timer" \
    || echo "install-microvm-$vm: could not arm research-vm-roll-retry-$vm.timer; the path unit's trigger remains"
fi
