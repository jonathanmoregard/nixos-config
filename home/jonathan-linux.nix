{ config, pkgs, lib, ... }:
let
  # The wellbeing tracker jobs need python-dateutil (habit-tracker.py).
  wellbeingPython = pkgs.python3.withPackages (ps: with ps; [ python-dateutil ]);

  # PATH for the scheduled jobs. nix-profile first so user binaries win;
  # /run/wrappers/bin after the Nix profiles so a job never resolves to a
  # setuid wrapper ahead of its nix-profile equivalent.
  jobPath = lib.concatStringsSep ":" [
    "${config.home.homeDirectory}/.nix-profile/bin"
    "/etc/profiles/per-user/${config.home.username}/bin"
    "/run/current-system/sw/bin"
    "/run/wrappers/bin"
    "/usr/bin"
    "/bin"
  ];

  # Sink for the RSI daily reviewer: the model runs read-only and emits its
  # proposals as delimited stdout blocks, which this parses and persists. Model
  # output is downstream of untrusted transcripts, so every check below is a
  # security boundary.
  rsiProposalSink = pkgs.writers.writePython3Bin "rsi-proposal-sink" { } ''
    import datetime
    import hashlib
    import json
    import os
    import re
    import sys
    import tempfile
    from pathlib import Path

    # Exit 2 on any anomaly (reject, truncation, missing END) so the wrapper
    # keeps the raw model output for forensics.
    anomalies = 0
    # LANG may be unset, and a locale-dependent stdin encoding would
    # crash the sink on non-ASCII.
    sys.stdin.reconfigure(encoding="utf-8", errors="replace")
    dest = Path(sys.argv[1])
    # Every category under the sink root shares one dedup ledger, so its path
    # is derived from dest rather than passed in.
    index_path = dest.parent / ".index.jsonl"
    # mode applies only to the leaf and only if this call creates it; the
    # wrapper's `mkdir -p` usually gets there first. The files' 0600 is what
    # keeps model output from other users.
    dest.mkdir(parents=True, exist_ok=True, mode=0o700)
    # 10 proposals x 64 KiB plus slack, so a runaway model cannot OOM the sink.
    text = sys.stdin.read(2 * 1024 * 1024)
    if sys.stdin.read(1):
        print("sink: WARNING stdin exceeded 2MiB cap; trailing output dropped")
        anomalies += 1
    # A line state machine, not a multiline regex: a non-greedy regex would
    # glue proposals together when one END marker is missing. Here a missing
    # END rejects only its own block.
    header = re.compile(r"^===PROPOSAL: (.*?)===$")
    # Lowercase kebab fits both proposal name shapes and rejects names like
    # CLAUDE.md or README.md.
    name_ok = re.compile(r"^[a-z0-9][a-z0-9-]{0,100}\.md$")
    blocks = []
    name = None
    buf = []
    for ln in text.split("\n"):
        m = header.match(ln)
        if m:
            if name is not None:
                print("sink: rejected %r (missing END marker)" % name)
                anomalies += 1
            name = m.group(1).strip()
            buf = []
            continue
        if ln == "===END PROPOSAL===":
            if name is not None:
                blocks.append((name, "\n".join(buf) + "\n"))
                name = None
            continue
        if name is not None:
            buf.append(ln)
    if name is not None:
        print("sink: rejected %r (missing END marker)" % name)
        anomalies += 1

    # content_id hashes the slug (filename minus its date prefix) and the
    # body minus frontmatter, so a re-raise under a new date prefix matches.
    # Frontmatter changes nightly; reworded prose or a new slug gets a new id.
    fm_re = re.compile(r"\A---\n.*?\n---\n", re.DOTALL)
    date_prefix = re.compile(r"^\d{4}-\d{2}-\d{2}-")
    problem_re = re.compile(
        r"^#+[ \t]*Problem[ \t]*\n(.*?)(?=\n#|\Z)",
        re.DOTALL | re.MULTILINE | re.IGNORECASE,
    )
    session_re = re.compile(
        r"^source_sessions:[ \t]*\n[ \t]*-[ \t]*(\S+)", re.MULTILINE
    )


    def split_fm(text):
        m = fm_re.match(text)
        return (m.group(0), text[m.end():]) if m else ("", text)


    def fm_field(fm, key):
        pat = r"^%s:[ \t]*(.*?)[ \t]*$" % re.escape(key)
        m = re.search(pat, fm, re.MULTILINE)
        return m.group(1).strip().strip("\"'") if m else ""


    def content_id(fname, text):
        stem = fname[:-3] if fname.endswith(".md") else fname
        title = date_prefix.sub("", stem)
        norm = re.sub(r"[^a-z0-9 ]+", " ", split_fm(text)[1].lower())
        payload = "%s\n\n%s" % (title, " ".join(norm.split()))
        return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:16]


    def evidence(text):
        # A verbatim excerpt, not a transcript path: project storage is keyed
        # on the literal working directory, so a moved repo orphans the path.
        body = split_fm(text)[1]
        m = problem_re.search(body)
        return " ".join((m.group(1) if m else body).split())[:240]


    # Existing ledger, read once. A torn or hand-edited line must not
    # blind the whole dedup pass, so it is counted and skipped.
    seen = {}
    try:
        with open(index_path, encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                if not ln.strip():
                    continue
                try:
                    row = json.loads(ln)
                except ValueError:
                    print("sink: WARNING unparseable ledger line ignored")
                    anomalies += 1
                    continue
                if isinstance(row, dict) and row.get("id"):
                    seen[row["id"]] = row.get("status") or "unknown"
    except FileNotFoundError:
        pass
    # No lockfile: with O_APPEND and one os.write() per complete line,
    # concurrent writers cannot interleave, and a stale lock would silently
    # disable dedup.
    index_fd = None
    try:
        index_fd = os.open(
            index_path,
            os.O_WRONLY | os.O_CREAT | os.O_APPEND,
            0o600,
        )
    except OSError as exc:
        print("sink: WARNING ledger unwritable (%s): %s" % (index_path, exc))
        anomalies += 1

    written = 0
    for fname, body_s in blocks:
        if written >= 10:
            print("sink: cap of 10 proposals reached, ignoring remainder")
            anomalies += 1
            break
        body = body_s.encode("utf-8")
        if not name_ok.match(fname):
            print("sink: rejected filename %r" % fname)
            anomalies += 1
            continue
        if len(body) > 65536:
            print("sink: rejected oversized body for %s" % fname)
            anomalies += 1
            continue
        cid = content_id(fname, body_s)
        if cid in seen:
            # Any status, rejected and implemented included, means it was
            # already raised. The status shown is what the model wrote at first
            # publish, not a human's ruling.
            print("sink: skipped duplicate %s (%s)" % (cid, seen[cid]))
            continue
        # Atomic create-or-skip: an fsynced mkstemp dotfile beside the
        # destination is link(2)ed into place, which fails EEXIST instead of
        # clobbering (os.replace would overwrite). A crash leaves a dotfile the
        # *.md readers ignore or a complete proposal, never a truncated one.
        # mkstemp because it creates 0600 and a pid-named leftover from a
        # killed run would collide after pid reuse. Each I/O failure costs
        # only its own proposal.
        try:
            fd, tmp_s = tempfile.mkstemp(
                prefix=".%s.tmp-" % fname, dir=str(dest)
            )
        except OSError as exc:
            print("sink: could not publish %s: %s" % (fname, exc))
            anomalies += 1
            continue
        tmp = Path(tmp_s)
        published = False
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(body)
                f.flush()
                os.fsync(f.fileno())
            os.link(tmp, dest / fname)
            published = True
        except FileExistsError:
            # A filename can collide with a proposal the ledger never saw
            # (hand-written, restored). Must stay ahead of the OSError arm, its
            # superclass.
            print("sink: skipped existing %s" % fname)
        except OSError as exc:
            print("sink: could not publish %s: %s" % (fname, exc))
            anomalies += 1
        finally:
            try:
                os.unlink(tmp)
            except OSError:
                pass
        if not published:
            continue
        fm = split_fm(body_s)[0]
        record = {
            "id": cid,
            "file": fname,
            "date": (
                fm_field(fm, "date")
                or datetime.date.today().isoformat()
            ),
            # Recorded whatever the status is. A rejected proposal
            # missing from the ledger regenerates every single night.
            "status": fm_field(fm, "status") or "unknown",
            "session": (
                session_re.search(fm).group(1)
                if session_re.search(fm) else ""
            ),
            "evidence": evidence(body_s),
        }
        seen[cid] = record["status"]
        if index_fd is not None:
            line = json.dumps(record, ensure_ascii=False, sort_keys=True)
            try:
                os.write(index_fd, (line + "\n").encode("utf-8"))
            except OSError as exc:
                # Appended after the publish: the other order could suppress a
                # proposal that then failed to appear. A lost line costs one
                # regeneration.
                print(
                    "sink: could not record %s in the ledger: %s"
                    % (fname, exc)
                )
                anomalies += 1
        written += 1
        print("sink: wrote %s" % fname)
    print("sink: done, %d proposal(s) written" % written)
    if anomalies:
        print("sink: %d anomaly(ies) — raw output worth keeping" % anomalies)
        sys.exit(2)
  '';

  # Computed here because the reviewer's Glob returns at most 100 matches,
  # oldest first, and never reaches the newest sessions. Exit 3 = nothing in the
  # session window; the block is still printed so a run fed only by PR feedback
  # keeps its inventory.
  rsiReviewInputs = pkgs.writeShellApplication {
    name = "rsi-review-inputs";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.gawk ];
    text = builtins.readFile ./rsi-review-inputs.sh;
  };

  # The user's own PR review comments, a second review input. Authenticated as
  # the App installation through the gh wrapper passed as --gh.
  rsiPrFeedback = pkgs.writers.writePython3Bin "rsi-pr-feedback" { }
    (builtins.readFile ./rsi-pr-feedback.py);
  ghApp = (import ./gh-host-token.nix { inherit pkgs; }).gh;

  rsiDailyReview = pkgs.writeShellApplication {
    name = "rsi-daily-review";
    runtimeInputs = [ rsiProposalSink rsiReviewInputs rsiPrFeedback pkgs.coreutils pkgs.jq pkgs.util-linux ];
    text = import ../lib/script.nix ./rsi-daily-review.sh {
      ghApp = ghApp;
    };
  };

  # Unattended scheduled jobs as systemd user timers, Europe/Stockholm wall
  # clock. A tick missed while suspended runs on resume, and Persistent does
  # the same for one missed while powered off. CLAUDE_PIPELINE_INTERNAL=1 marks
  # any `claude` they spawn as a machine session, which session-reflect skips.
  # No job commits, pushes or merges unreviewed code; that goes through PRs.
  #
  # Exit 0 when the Stockholm wall-clock hour is in [$1, $2).
  withinHours = pkgs.writeShellScript "within-hours" ''
    h=$(TZ=Europe/Stockholm ${pkgs.coreutils}/bin/date +%H)
    [ $((10#$h)) -ge "$1" ] && [ $((10#$h)) -lt "$2" ]
  '';

  scheduledJobs = {
    claude-date-check = {
      description = "Weekly date-checker";
      onCalendar = "Mon *-*-* 09:00:00";
      exec = "${config.home.homeDirectory}/.claude/date-check.sh";
    };
    claude-update-submodules = {
      description = "Update ~/.claude submodules";
      onCalendar = "Mon *-*-* 10:00:00";
      exec = "${config.home.homeDirectory}/.claude/scripts/update-submodules.sh";
      log = "submodule-update.log";
    };
    wellbeing-habit-tracker = {
      description = "Wellbeing habit tracker";
      onCalendar = "*-*-* 06..22:00/30:00";
      exec = "${wellbeingPython}/bin/python3 ${config.home.homeDirectory}/.claude/wellbeing/habit-tracker.py";
      log = "habit-tracker.log";
    };
    wellbeing-sunset-walk-tracker = {
      description = "Wellbeing sunset-walk tracker";
      onCalendar = "*-*-* *:00/30:00";
      exec = "${wellbeingPython}/bin/python3 ${config.home.homeDirectory}/.claude/wellbeing/sunset-walk-tracker.py";
      log = "sunset-walk-tracker.log";
    };
    # Upstream drift of vendored forks becomes a pending proposal; never
    # merged unattended.
    claude-upstream-drift = {
      description = "Report upstream drift of vendored forks";
      onCalendar = "Mon *-*-* 10:30:00";
      exec = "${pkgs.python3}/bin/python3 ${config.home.homeDirectory}/.claude/scripts/upstream-drift.py";
      log = "upstream-drift.log";
    };
    # Recursive Self-Improvement daily reviewer. The wrapper exits before spending
    # anything unless components.daily_review in
    # ~/.claude/recursive-self-improvement/config/config.json is true. The hours
    # window skips a tick missed while suspended, and a manual start outside it
    # too, so run the binary directly.
    rsi-daily-review = {
      description = "Recursive Self-Improvement daily reviewer";
      onCalendar = "*-*-* 03:20:00";
      hours = { from = 3; until = 5; };
      exec = "${rsiDailyReview}/bin/rsi-daily-review";
      log = "review-agent.log";
    };
    # Keeps the research-agent working copy current for the feature VM, which
    # bind-mounts it. Production mounts the pinned research-agent-src store
    # path, so a guest fix ships by bumping that and rebuilding. --ff-only: a
    # dirty or diverged tree fails into the log instead of merging.
    research-agent-pull = {
      description = "Fast-forward the research-agent working copy";
      onCalendar = "*-*-* *:00/30:00";
      exec = "${config.programs.git.package}/bin/git -C ${config.home.homeDirectory}/Repos/research-agent pull --ff-only";
      log = "research-agent-pull.log";
    };
  };
in
{
  imports = [
    ./jonathan.nix
    ./cinnamon.nix
    ./cinnamon-watchdog.nix
    ./lid-guard.nix
    ./corne-miss-beep.nix
    ./notification-log.nix
    ./desktop-apps.nix
    ./calibre-plugins.nix
    ./ghostty.nix
    ./kitty.nix
    ./vscodium.nix
    ./claude-codium-config.nix
    ./git-hooks.nix
    ./cache-publisher-enqueue.nix
    ./autodoro.nix
    ./dcg.nix
    ./drift-analyzer.nix
    ./nixos-config-fetch.nix
    ./sota-watch.nix
    ./ai-router.nix
    ./session-reflect-backfill.nix
    ./worktree-sweep.nix
    ./cargo-target-sweep.nix
    ./appimage-cache-prune.nix
    ./beeper.nix
    ./router-services.nix
    ./claude-services.nix
    ./ai-client-config-sync.nix
    ./research-agent-mcp.nix
    ./ha-mcp.nix
    ./aggregator-mcp-backend.nix
    # Must stay after ./jonathan.nix: it redefines claude()/claudee() with
    # lib.mkAfter, and the later definition wins.
    ./claude-egress-slice.nix
  ];

  # Gemini tools read the key from this path. A session variable is enough
  # because prose-decorate runs from interactive shells.
  home.sessionVariables.GEMINI_API_KEY_FILE = "/run/agenix/gemini-api-key";

  # prompt-injection-scan: the offline classifier behind ~/.claude's
  # scan_content.py; without it the RSI auto-research pass emits samples
  # unscanned.
  # secret-redact: the ~/.claude output hooks call it on every tool result and
  # withhold the result when it is missing.
  home.packages = [ pkgs.prompt-injection-scan pkgs.secret-redact ];

  # Scheduled jobs append to ~/.claude/logs/, and systemd fails a unit whose
  # StandardOutput file cannot be opened. Created by activation, not a
  # home.file .keep: HM aborts activation if a regular file already sits at
  # that path.
  home.activation.ensureClaudeLogsDir = lib.hm.dag.entryAfter ["writeBoundary"] ''
    mkdir -p "$HOME/.claude/logs"
  '';

  systemd.user.services = lib.mapAttrs (_: job: {
    Unit.Description = job.description;
    Service = {
      Type = "oneshot";
      ExecStart = job.exec;
      Environment = [ "PATH=${jobPath}" "CLAUDE_PIPELINE_INTERNAL=1" ];
    } // lib.optionalAttrs (job ? hours) {
      # Outside the window the run is a condition skip, not a failure.
      ExecCondition = "${withinHours} ${toString job.hours.from} ${toString job.hours.until}";
    } // lib.optionalAttrs (job ? log) {
      # stderr inherits stdout.
      StandardOutput = "append:${config.home.homeDirectory}/.claude/logs/${job.log}";
    };
  }) scheduledJobs;

  systemd.user.timers = lib.mapAttrs (_: job: {
    Unit.Description = job.description;
    Timer = {
      OnCalendar = "${job.onCalendar} Europe/Stockholm";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  }) scheduledJobs;

  # router-agent reads ~/.config/router/paths.yaml, which lives outside its
  # cloned repo. Paths only, no secrets.
  home.file.".config/router/paths.yaml".text = ''
    version: 1

    # Dropbox roots: sync target for ingestion and exocortex artifacts.
    dropbox_root: ~/Dropbox
    inlet_transcripts: ''${dropbox_root}/1. Exocortex/_Inlet/Android/Transcripts
    exocortex_root: ''${dropbox_root}/1. Exocortex

    # Local-disk roots (per-machine, never in Dropbox).
    state_root: ~/.local/state/router
    inbox_root: ''${state_root}/inbox
    processed_root: ''${state_root}/processed
    queue_root: ''${state_root}/queue
    audit_root: ''${state_root}/audit
    ingestor_ledger: ''${state_root}/ingestor-ledger.db
  '';

  # Clone user repos into ~/Repos on first activation.
  #
  # Strategy: try SSH first (works for both public + private once the host's
  # SSH key is added at https://github.com/settings/keys), fall back to
  # HTTPS (works for public repos only). All clones are best-effort —
  # failures are silent so a missing key/network doesn't block rebuild.
  #
  # Re-running activation (every nixos-rebuild switch) is a no-op for any
  # repo that already exists. Update existing repos via the cron-driven
  # repo-autosync agent or `git pull` manually.
  #
  # ~/.claude is intentionally NOT auto-cloned: claude-code populates
  # ~/.claude with runtime state (backups/, projects/, sessions/, cache/)
  # on first run, and the .claude *repo* needs to coexist with that state.
  # On a fresh host: move runtime dirs aside, `git clone
  # git@github.com:jonathanmoregard/.claude.git ~/.claude`, restore
  # runtime dirs, `git submodule update --init --recursive`.
  #
  # As of home/dcg.nix, `dcg.toml` is also in the "move aside" set: this
  # module's ensureClaudeLogsDir already makes ~/.claude non-empty before
  # any clone, and home/dcg.nix additionally seeds ~/.claude/dcg.toml
  # with a bootstrap fallback when it is absent — because a missing
  # target there does not merely lose a file, it silently disarms the
  # whole dcg user layer. Move it aside with the rest, clone, then let
  # the repo's own dcg.toml win.
  home.activation.cloneRepos = lib.hm.dag.entryAfter ["writeBoundary"] (import ../lib/script.nix ./activation-clone-repos.sh {
    git = pkgs.git;
  });
}
