# Projects the runtime subset of claude-config (the deploy clone, see
# claude-runtime-deploy.nix) into ~/.claude through read-only bind mounts, so
# the repository's dev and test trees are not reachable as live agent code.
# Controlled runtime deployment, not filesystem isolation: anything naming
# ~/Repos/claude-config still reads it. Do not describe this as a sandbox.
#
# ~/.claude/runtime and the vendor subpaths the harness loads are read-only
# binds; each runtime/<entry> gets a ~/.claude/<entry> symlink. Untracked live
# state (projects/, plugins/) is projected by nothing.
#
# Bind mounts, never symlinks, for directories: a symlink resolves `..` against
# its target, so a symlink-based test rig passes while proving nothing.
{ config, lib, pkgs, ... }:
let
  user = "jonathan";
  group = "users";
  home = "/home/${user}";

  # What every agent path resolves to.
  live = "${home}/.claude";

  # The deploy clone, written only by claude-runtime-deploy.service as
  # claude-deploy, so ${user} can read the served content but not move it.
  #
  # Every parent of this path must stay 0755: `link_file`'s `-e` test and the
  # package.json symlink traverse it as ${user}, and a 0750 directory makes a
  # complete checkout look half-built (exit 75). The deploy module's tmpfiles
  # rules own those modes.
  checkout = "/var/lib/claude-runtime/checkout";

  # The cutover gate: nothing mounts until this file exists, created by hand at
  # cutover. Before that, binding the vendor subpaths over a flat ~/.claude
  # checkout would tie it to the clone's submodule pins and make its own
  # submodule sync fail with EROFS. The VM test creates the marker itself.
  marker = "${live}/.projection-enabled";

  # Each projection: where it lands under ~/.claude, what backs it, and
  # whether the mountpoint has to be a file rather than a directory.
  projections = [
    { at = "runtime"; from = "${checkout}/runtime"; }
    { at = "vendor/superpowers/hooks"; from = "${checkout}/vendor/superpowers/hooks"; }
    { at = "vendor/superpowers/skills"; from = "${checkout}/vendor/superpowers/skills"; }
    { at = "vendor/everything-claude-code/skills"; from = "${checkout}/vendor/everything-claude-code/skills"; }
  ];

  # A symlink, not a file bind mount: a file bind pins an inode, and git replaces
  # files by renaming a new one over the name, so the bind would serve the old
  # content while `mountpoint -q` reports healthy. Directory binds look children
  # up by name and are unaffected. A file symlink cannot be walked into, so none
  # of superpowers' other trees becomes reachable. `at` is relative to the live
  # dir and `from` to the checkout, so a test can point both at a fixture.
  fileLinks = [
    {
      at = "vendor/superpowers/package.json";
      from = "vendor/superpowers/package.json";
    }
  ];

  mountPoint = p: "${live}/${p.at}";

  # Mountpoints must exist, as the right kind, before the mount; `f` creates an
  # empty file. The `-` suffix (`d-`, `f-`) makes a failing line non-fatal: after
  # cutover these paths are the read-only binds and tmpfiles runs over them on
  # every switch, so a checkout mode other than 0755/0644 would be an EROFS chmod.
  # claude-runtime-links still refuses if a projection is not a mount point.
  # Not marker-gated: tmpfiles has no conditions.
  mountpointRules =
    [
      "d- ${live} 0755 ${user} ${group} -"
      "d- ${live}/vendor 0755 ${user} ${group} -"
      "d- ${live}/vendor/superpowers 0755 ${user} ${group} -"
      "d- ${live}/vendor/everything-claude-code 0755 ${user} ${group} -"
    ]
    ++ map
      (p:
        if p.isFile or false
        then "f- ${mountPoint p} 0644 ${user} ${group} -"
        else "d- ${mountPoint p} 0755 ${user} ${group} -")
      projections;

  # Reconciled at runtime, not declared: the entry set lives in claude-config,
  # which Nix cannot read at eval time.
  #
  # settings.json is a symlink into the read-only mount, so it tracks every
  # deploy and nothing writes through it: `/model`, `/config` and "always allow"
  # fail with EROFS. A file bind is ruled out, as for package.json above.
  #
  # Exempting a directory drops its whole projected tree, so a directory that
  # merely holds live state does not belong here: move the state out instead.
  unlinkedEntries = [ ];

  # Entries whose live regular file belongs to the repository, so the link
  # replaces it whatever it holds.
  disposableEntries = [ "settings.json" ];

  linkRuntime = pkgs.writeShellApplication {
    name = "claude-runtime-links";
    runtimeInputs = [ pkgs.coreutils pkgs.diffutils pkgs.findutils pkgs.util-linux ];
    text = ''
      # Optional: the live config dir, so tests can use a fixture. The unit passes
      # neither argument.
      live=''${1:-${lib.escapeShellArg live}}
      # Optional: the checkout the absolute-target symlinks point into.
      checkout_dir=''${2:-${lib.escapeShellArg checkout}}
      runtime="$live/runtime"
      marker="$live/.projection-enabled"

      # Find the links this unit owns: maxdepth 1 symlinks whose target is a
      # relative runtime/ path. Same predicate as the stale sweep below.
      owned_links() {
        find "$live" -maxdepth 1 -type l -lname 'runtime/*' "$@"
      }

      # The gate is here, not a systemd condition, because a condition can only skip:
      #   no marker, no owned links   pre-cutover: nothing to do, exit 0.
      #   no marker, owned links      marker removed after cutover: every link
      #                               dangles, so fail loudly.
      #   marker                      require the projection.
      if ! first_owned=$(owned_links -print -quit); then
        echo "claude-runtime-links: cannot scan $live for owned links" >&2
        exit 75
      fi
      if [ ! -e "$marker" ]; then
        if [ -n "$first_owned" ]; then
          echo "claude-runtime-links: $marker is missing but $live still has links into runtime/ ($first_owned); refusing to leave them dangling" >&2
          exit 75
        fi
        echo "claude-runtime-links: no cutover marker at $marker; nothing to link"
        exit 0
      fi

      # Every projection must be mounted: a vendor mount skips itself when its
      # submodule is uninitialised, and linking against an empty projection brings
      # the next session up with no hooks or permission rules while looking healthy.
      for relative in ${lib.concatMapStringsSep " " (p: lib.escapeShellArg p.at) projections}; do
        if ! mountpoint -q "$live/$relative"; then
          echo "claude-runtime-links: $live/$relative is not a mount point; refusing to link" >&2
          exit 75
        fi
        # Mounted is not serving. A directory bind pins its source's inode, and git
        # recreates a directory that a commit empties and refills; the mount then
        # serves the empty unlinked inode, which findmnt marks `//deleted`. Restarting
        # the mount unit repairs it.
        if ! source=$(findmnt -rno SOURCE --mountpoint "$live/$relative"); then
          echo "claude-runtime-links: cannot read the mount source of $live/$relative; refusing to link" >&2
          exit 75
        fi
        case "$source" in
        *//deleted*)
          echo "claude-runtime-links: $live/$relative is mounted from a deleted directory ($source); restart its mount unit; refusing to link" >&2
          exit 75
          ;;
        esac
      done
      if [ -z "$(ls -A "$runtime" 2>/dev/null)" ]; then
        echo "claude-runtime-links: $runtime is empty; refusing to link" >&2
        exit 75
      fi

      blocked=0
      linked=0

      for target in "$runtime"/* "$runtime"/.[!.]*; do
        [ -e "$target" ] || continue
        entry=''${target##*/}

        # Generated from unlinkedEntries: no word-splitting, no list to keep in sync.
        case "$entry" in
        ${lib.concatMapStringsSep "\n        " (e: "${lib.escapeShellArg e}) continue ;;") unlinkedEntries}
        esac

        link="$live/$entry"
        want="runtime/$entry"

        if [ -L "$link" ]; then
          current=$(readlink "$link")
          [ "$current" = "$want" ] && continue
          # Retarget only a link this unit owns, one already pointing into runtime/.
          # Anything else (a home-manager link, one the operator made) is reported, not
          # clobbered.
          case "$current" in
          runtime/*)
            ln -sfnT "$want" "$link"
            linked=$((linked + 1))
            ;;
          *)
            blocked=$((blocked + 1))
            [ "$blocked" -le 10 ] && echo "claude-runtime-links: $link is a symlink to $current, not into runtime/; left alone" >&2
            ;;
          esac
          continue
        fi

        # A regular file byte-identical to its target loses nothing by becoming
        # the link, and a disposable one is the repository's anyway. Built
        # beside it and renamed, so no reader sees the name missing.
        disposable=0
        case "$entry" in
        ${lib.concatMapStringsSep "\n        " (e: "${lib.escapeShellArg e}) disposable=1 ;;") disposableEntries}
        esac
        if [ -f "$link" ] && [ -f "$target" ] && { [ "$disposable" = 1 ] || cmp -s "$link" "$target"; }; then
          ln -sfnT "$want" "$link.runtime-link"
          mv -fT "$link.runtime-link" "$link"
          linked=$((linked + 1))
          continue
        fi

        # Never delete anything else that is not a symlink: clearing old real files is
        # a cutover step taken by hand.
        if [ -e "$link" ]; then
          blocked=$((blocked + 1))
          [ "$blocked" -le 10 ] && echo "claude-runtime-links: $link exists and is not a symlink; left alone" >&2
          continue
        fi

        # -T so that if $link became a real directory between the test above
        # and here, the link is not created *inside* it.
        ln -sT "$want" "$link"
        linked=$((linked + 1))
      done

      # Absolute-target symlinks outside runtime/, under the same don't-clobber rule.
      # owned_links does not match them, so dropping an entry from fileLinks needs
      # its own removal step.
      link_file() {
        local link="$1" want="$2"

        # A dangling link is worse than none: the reader gets ENOENT from a
        # path that looks projected. If the source is missing the checkout is
        # half-built, which is the same condition the mount check refuses on.
        if [ ! -e "$want" ]; then
          echo "claude-runtime-links: $want is missing; refusing to link $link to it" >&2
          exit 75
        fi

        if [ -L "$link" ]; then
          local current
          current=$(readlink "$link")
          [ "$current" = "$want" ] && return 0
          # Owned == already pointing into the checkout. Anything else is
          # somebody's property and is reported, not retargeted.
          case "$current" in
          "$checkout_dir"/*)
            ln -sfnT "$want" "$link"
            linked=$((linked + 1))
            ;;
          *)
            blocked=$((blocked + 1))
            [ "$blocked" -le 10 ] && echo "claude-runtime-links: $link is a symlink to $current, not into the checkout; left alone" >&2
            ;;
          esac
          return 0
        fi

        if [ -e "$link" ]; then
          blocked=$((blocked + 1))
          [ "$blocked" -le 10 ] && echo "claude-runtime-links: $link exists and is not a symlink; left alone" >&2
          return 0
        fi

        ln -sT "$want" "$link"
        linked=$((linked + 1))
      }

      ${lib.concatMapStringsSep "\n      "
        (f: "link_file \"$live\"/${lib.escapeShellArg f.at} \"$checkout_dir\"/${lib.escapeShellArg f.from}")
        fileLinks}

      # A broken symlink is `-type l -xtype l`: -xtype follows the link and reports
      # `l` only when nothing is at the other end. Listed to a file, not through
      # `< <(find ...)`, so a find failure is not lost.
      stale_list=$(mktemp)
      trap 'rm -f "$stale_list"' EXIT
      if ! owned_links -xtype l -print0 > "$stale_list"; then
        echo "claude-runtime-links: cannot scan $live for stale links" >&2
        exit 75
      fi

      # Re-check right before sweeping: if the projection went away mid-run, every
      # runtime/* link is broken and the sweep would delete them all.
      if ! mountpoint -q "$runtime"; then
        echo "claude-runtime-links: $runtime vanished mid-run; not sweeping" >&2
        exit 75
      fi

      while IFS= read -r -d "" stale; do
        rm -- "$stale"
        echo "claude-runtime-links: removed stale $stale" >&2
      done < "$stale_list"

      echo "claude-runtime-links: $linked link(s) written, $blocked path(s) left alone"

      # A left-alone path serves stale content while everything else says done, so
      # fail once the work is finished: the unit lands in `failed` and in the
      # SessionStart report. Leaving the path real also lets home-manager still
      # remove what it owns there.
      if [ "$blocked" -gt 0 ]; then
        echo "claude-runtime-links: cutover is incomplete — $blocked path(s) left alone, and agents still read the old content there" >&2
        exit 75
      fi
    '';
  };
in
{
  systemd.tmpfiles.rules = mountpointRules;

  # systemd.mounts, not fileSystems: an unsatisfiable mount unit is skipped,
  # where a fileSystems entry joins local-fs.target and can hold up boot. `ro` on
  # a bind is a second remount, which the generator handles.
  systemd.mounts = map
    (p: {
      what = p.from;
      where = mountPoint p;
      type = "none";
      options = "bind,ro";
      wantedBy = [ "multi-user.target" ];

      # After local-fs.target, because systemd-tmpfiles-setup.service creates the
      # mountpoints and itself runs after it. DefaultDependencies = "no" is required:
      # the defaults add Before=local-fs.target, a cycle systemd breaks by dropping
      # tmpfiles-setup, and nix-daemon and home-manager then fail at boot (vm-base
      # asserts it). The shutdown edges the defaults would add are restored by hand.
      unitConfig = {
        DefaultDependencies = "no";
        # Both must hold. A failed condition skips the unit cleanly, so a missing or
        # half-built checkout is not a boot problem.
        ConditionPathExists = [ p.from marker ];
        # The filesystem holding the backing tree, resolved by systemd: /home on
        # tuxedo, the root mount in a VM.
        RequiresMountsFor = p.from;
      };
      after = [ "local-fs.target" "systemd-tmpfiles-setup.service" ];
      # Before home-manager activation: it validates files under ~/.claude (dcg.toml
      # in home/dcg.nix) that dangle until this mount is up.
      before = [ "umount.target" "home-manager-${user}.service" ];
      conflicts = [ "umount.target" ];
    })
    projections;

  # A system unit running as jonathan: a user manager cannot order itself after
  # a system mount unit. No ConditionPathIsMountPoint and no marker condition: a
  # skip is silent, and an unmounted projection or a deleted marker leaves every
  # link dangling, so the script decides and fails loudly (exit 75).
  systemd.services.claude-runtime-links = {
    description = "Link ~/.claude entries to the claude-config runtime projection";
    wantedBy = [ "multi-user.target" ];
    after = [ "home-manager-${user}.service" "systemd-tmpfiles-resetup.service" ];
    unitConfig = {
      # Every projection, not just runtime/: this unit refuses unless all of
      # them are mounted, so it should pull up and order against each one.
      RequiresMountsFor = map mountPoint projections;
      # No start limit: a start-limit hit on a path-triggered service fails the
      # .path unit for good, killing the watcher. The timer bounds missed events; the
      # reconcile is idempotent and cheap.
      StartLimitIntervalSec = 0;
    };
    serviceConfig = {
      Type = "oneshot";
      # Not RemainAfterExit: a .path issues `start`, a no-op on an active unit, so
      # the watcher would fire only once. The VM test asserts that a removal
      # retriggers, which an addition alone would not catch.
      User = user;
      Group = group;
      ExecStart = "${linkRuntime}/bin/claude-runtime-links";
    };
  };

  # Re-runs the links unit when a top-level runtime entry appears or goes; an
  # inotify watch on a directory reports only its direct entries, which are the
  # ones needing symlinks. A system path unit because the unit it starts is a
  # system one. Before the directory exists, systemd watches the nearest parent.
  systemd.paths.claude-runtime-links = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${checkout}/runtime";
      Unit = "claude-runtime-links.service";
    };
  };

  # The level-triggered half: PathChanged is edge-triggered and unwatched while
  # its service runs, and inotify drops events under pressure, so this repairs
  # whatever the watcher missed. Offset to run just after claude-runtime-deploy's
  # ten-minute ticks.
  systemd.timers.claude-runtime-links = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:02,12,22,32,42,52";
      Persistent = true;
      Unit = "claude-runtime-links.service";
    };
  };
}
