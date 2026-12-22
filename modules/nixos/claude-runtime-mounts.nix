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
      # Defaults to the real config directory; takes one optional argument so
      # the behaviour can be exercised against a fixture without a test-only
      # code path. The unit never passes one.
      live=''${1:-${lib.escapeShellArg live}}
      # Second optional argument, same purpose as the first: the backing
      # checkout, which the absolute-target symlinks below point into. The
      # unit never passes either one.
      checkout_dir=''${2:-${lib.escapeShellArg checkout}}
      runtime="$live/runtime"
      marker="$live/.projection-enabled"

      # Find the links this unit owns: maxdepth 1 symlinks whose target is a
      # relative runtime/ path. Same predicate as the stale sweep below.
      owned_links() {
        find "$live" -maxdepth 1 -type l -lname 'runtime/*' "$@"
      }

      # The cutover gate lives here rather than in a systemd condition,
      # because a condition can only skip, and skipping has to be right in
      # one case and wrong in the other:
      #
      #   no marker, no owned links   pre-cutover. Nothing to do; say so and
      #                               exit 0. This is the state in which this
      #                               module lands and auto-deploys.
      #   no marker, owned links      the marker was removed after cutover.
      #                               Every one of those links now dangles.
      #                               That is the silent-disarm failure this
      #                               whole migration exists to prevent, so
      #                               it must be loud.
      #   marker                      post-cutover. Require the projection.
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

      # Every projection must actually be mounted, not just runtime/. A
      # vendor mount skips on its own ConditionPathExists if that submodule is
      # uninitialised, and an unnoticed skip leaves an empty directory where
      # ~455 instruction files used to be — or an empty package.json. Linking
      # against an empty or unmounted projection would point entries at
      # nothing, and the next session would come up with no hooks and no
      # permission rules while looking entirely healthy. Refuse instead.
      for relative in ${lib.concatMapStringsSep " " (p: lib.escapeShellArg p.at) projections}; do
        if ! mountpoint -q "$live/$relative"; then
          echo "claude-runtime-links: $live/$relative is not a mount point; refusing to link" >&2
          exit 75
        fi
        # Mounted is not the same as serving. A directory bind pins its
        # source's inode, and git removes and recreates a directory whenever
        # a commit empties it and re-adds its contents; the mount then serves
        # the unlinked inode — empty — and `mountpoint -q` above still passes.
        # The kernel marks such a source `//deleted`, which findmnt shows.
        # Measured (#391): with this check absent, each vendor projection
        # exited 0 while serving nothing. Restarting the mount unit repairs it.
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

        # Generated from unlinkedEntries, so there is no word-splitting here
        # and no list to keep in sync by hand.
        case "$entry" in
        ${lib.concatMapStringsSep "\n        " (e: "${lib.escapeShellArg e}) continue ;;") unlinkedEntries}
        esac

        link="$live/$entry"
        want="runtime/$entry"

        if [ -L "$link" ]; then
          current=$(readlink "$link")
          [ "$current" = "$want" ] && continue
          # Only retarget a link this unit owns, i.e. one already pointing
          # into runtime/. Anything else is somebody's property — a
          # home-manager store link, or one the operator made — and
          # retargeting it would be exactly the clobber this unit promises
          # not to do. Report it like any other occupied path.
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

        # Never delete anything else that is not already a symlink. The old
        # flat tracked files collide with these links, and clearing them is a
        # deliberate cutover step taken with the operator present, not
        # something an activation unit does to a live home directory.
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

      # Symlinks with absolute targets outside runtime/, reconciled under the
      # same don't-clobber discipline as the loop above: retarget only a link
      # already pointing where this unit puts them, never replace a real file
      # or somebody else's link.
      #
      # These are NOT covered by owned_links (maxdepth 1, relative runtime/
      # target), so the stale sweep below leaves them alone — correct while the
      # list is additive, but dropping an entry from fileLinks will need its
      # own removal step rather than being swept.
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

      # Drop links this unit owns whose target has left the runtime set.
      # A broken symlink is `-type l -xtype l`: -xtype follows the link, and
      # reports `l` only when there is nothing at the other end.
      #
      # The listing goes through a file rather than a process substitution so
      # that a find failure is visible. Through `< <(find ...)` its exit
      # status is lost, and an unreadable directory would silently skip the
      # cleanup while reporting success.
      stale_list=$(mktemp)
      trap 'rm -f "$stale_list"' EXIT
      if ! owned_links -xtype l -print0 > "$stale_list"; then
        echo "claude-runtime-links: cannot scan $live for stale links" >&2
        exit 75
      fi

      # Re-check the mount immediately before acting on that listing. If the
      # projection went away mid-run — a restart of the mount unit, a failed
      # remount — then every runtime/* link is broken at once and this sweep
      # would cheerfully delete all ~52 of them and exit 0, which is the
      # silent-disarm outcome arrived at by a different road.
      if ! mountpoint -q "$runtime"; then
        echo "claude-runtime-links: $runtime vanished mid-run; not sweeping" >&2
        exit 75
      fi

      while IFS= read -r -d "" stale; do
        rm -- "$stale"
        echo "claude-runtime-links: removed stale $stale" >&2
      done < "$stale_list"

      echo "claude-runtime-links: $linked link(s) written, $blocked path(s) left alone"

      # A left-alone path is not a tidy-up note, it is stale live content: the
      # agent reading ~/.claude/<entry> gets the old real directory, or
      # somebody else's symlink, instead of the projection — while every other
      # signal says the migration is done. So exit non-zero once all the work
      # is finished, which lands the unit in `failed` and puts it in
      # `systemctl --failed` and the SessionStart report.
      #
      # A true signal rather than a permanent alarm: nothing here is blocked
      # once ~/.claude holds no real entries of its own. While anything IS blocked the unit
      # sits in `failed`, which is the intended report — the projection is
      # genuinely incomplete until then.
      #
      # Leaving a blocked path alone is also what keeps home-manager clear of
      # the read-only mount: a path stays real for as long as it is blocked, so
      # anything home-manager still owns there it can still remove, and the
      # path only becomes a symlink into the projection once nothing is left.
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
