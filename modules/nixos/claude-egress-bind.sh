user="${CLAUDE_EGRESS_USER:-jonathan}"
state_dir="@stateDir@"
mkdir -p "$state_dir"

uid="$(id -u "$user" 2>/dev/null || true)"
if [ -z "$uid" ]; then
  echo "claude-egress-bind: user $user does not exist — nothing to bind"
  exit 0
fi

write_state() {
  # 0644 on purpose: claude-egress-report runs as the user and this
  # is the health record it reads. Nothing secret in it.
  {
    printf 'state=%s\n' "$1"
    printf 'path=%s\n'  "${2:-}"
    printf 'level=%s\n' "${3:-}"
    printf 'inode=%s\n' "${4:-}"
    printf 'checked_at=%s\n' "$(date -Is)"
  } > "$state_dir/state.tmp"
  mv "$state_dir/state.tmp" "$state_dir/state"
  chmod 0644 "$state_dir/state"
}

user_root="/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service"
cg=""
if [ -d "$user_root" ]; then
  # DISCOVER rather than compute: systemd nests a dashed slice name
  # under auto-created parents (claude-egress.slice lives inside
  # claude.slice), so the depth is not derivable from the unit name.
  cg="$(find "$user_root" -maxdepth 4 -type d -name '@sliceUnit@' -print -quit 2>/dev/null || true)"
fi

if [ -z "$cg" ]; then
  # An unlaunched slice is not an error — exit 0.
  #
  # The chain is emptied anyway. A rule left pointing at a dead
  # inode matches nothing while still LOOKING armed, and that
  # appearance is exactly what this unit exists to prevent. An
  # empty chain is honest.
  nft flush chain inet @tableName@ @chainName@ 2>/dev/null || true
  write_state absent
  echo "claude-egress-bind: @sliceUnit@ cgroup absent under $user_root — chain left empty"
  exit 0
fi

rel="${cg#/sys/fs/cgroup/}"
ino="$(stat -c %i "$cg")"
# Depth below the cgroup2 root = number of path separators + 1.
slashes="$(printf '%s' "$rel" | tr -cd '/' | wc -c)"
level=$((slashes + 1))

want="socket cgroupv2 level $level \"$rel\""
current="$(nft list chain inet @tableName@ @chainName@ 2>/dev/null || true)"

if printf '%s' "$current" | grep -qF "$want"; then
  # nft only prints the path when the stored inode still resolves to
  # a live cgroup; a stale binding prints a bare integer and lands
  # in the rebind branch below.
  write_state bound "$rel" "$level" "$ino"
  echo "claude-egress-bind: already bound to $rel (level $level, inode $ino)"
  exit 0
fi

# Flush and add in ONE nft transaction so the chain is never
# observably empty between the two.
tmp="$(mktemp)"
# shellcheck disable=SC2064
trap "rm -f '$tmp'" EXIT
{
  printf 'flush chain inet %s %s\n' "@tableName@" "@chainName@"
  printf 'add rule inet %s %s socket cgroupv2 level %s "%s" %s\n' \
    "@tableName@" "@chainName@" "$level" "$rel" '@ruleVerdict@'
} > "$tmp"
nft -f "$tmp"

write_state bound "$rel" "$level" "$ino"
date -Is > "$state_dir/bound-at"
chmod 0644 "$state_dir/bound-at"
echo "claude-egress-bind: bound $rel (level $level, inode $ino)"
