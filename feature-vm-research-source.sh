if grep -q 'research-agent-js-render' @launcher@; then
  echo "feature-vm still mounts a fixed stale research-agent worktree" >&2
  exit 1
fi
touch $out
