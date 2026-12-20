{ config, pkgs, lib, ... }:
let
  # The wellbeing tracker jobs need python-dateutil (habit-tracker.py)
  # plus stdlib, as an absolute store path.
  wellbeingPython = pkgs.python3.withPackages (ps: with ps; [ python-dateutil ]);

  # PATH for the scheduled jobs below (what the user crontab used to set).
  # nix-profile paths first so user-installed binaries win over the
  # system; /run/wrappers/bin last so a job can't accidentally resolve to
  # a setuid wrapper ahead of its nix-profile equivalent.
  jobPath = lib.concatStringsSep ":" [
    "${config.home.homeDirectory}/.nix-profile/bin"
    "/etc/profiles/per-user/${config.home.username}/bin"
    "/run/current-system/sw/bin"
    "/run/wrappers/bin"
    "/usr/bin"
    "/bin"
  ];

  # RSI daily reviewer. Three stacked failures killed the naive
  # `claude --print --allowedTools "... Write(...)"` cron approach:
  #   1. path-scoped Write(...) grants passed via --allowedTools never
  #      register headless (probed 2026-08-01: unscoped "Write" writes,
  #      "Write(/tmp/x/*)" and "Write(/tmp/x/**)" both deny);
  #   2. even a registered Write is refused for any path under ~/.claude/
  #      by Claude Code's built-in sensitive-path gate, which --print
  #      short-circuits from ask into deny (probed: --allowedTools,
  #      --settings allow-rule and unscoped grants all lose to it);
  #   3. `crontab -e` installs were wiped on every rebuild by the
  #      declared crontab (since replaced by the user timers below).
  # So the reviewer model runs READ-ONLY (Read/Glob/Grep — which also
  # means a prompt-injected transcript can't make it write anywhere) and
  # emits proposals as delimited stdout blocks; a trusted sink parses
  # and persists them. Proposer emits, pipeline persists.
  #
  # The sink enforces: basename-only *.md filenames (no traversal), no
  # overwrite of existing proposals, content-id dedup against the sink's
  # ledger, atomic publish, 64 KiB body cap, 10 proposals per run. Model
  # output is downstream of untrusted transcript content, so every one of
  # these is a security boundary, not tidiness.
  rsiProposalSink = pkgs.writers.writePython3Bin "rsi-proposal-sink" { } ''
    import datetime
    import hashlib
    import json
    import os
    import re
    import sys
    import tempfile
    from pathlib import Path

    # Exit codes: 0 clean; 2 anomaly (reject/truncation/missing-END) so
    # the wrapper preserves the raw model output for forensics — a
    # bad-model night must stay distinguishable from a quiet good one.
    anomalies = 0
    # Cron sets no LANG; don't let a locale-dependent stdin encoding
    # crash the sink on non-ASCII prose.
    sys.stdin.reconfigure(encoding="utf-8", errors="replace")
    dest = Path(sys.argv[1])
    # The dedup ledger belongs to the SINK ROOT, not to one category:
    # production hands us <root>/rsi and every category subdir shares
    # <root>/.index.jsonl. Derived from dest rather than taken as a
    # second argument so exactly one place decides where it lives.
    index_path = dest.parent / ".index.jsonl"
    # mode applies to the LEAF only, and only when this call is the one
    # that creates it — the wrapper's `mkdir -p` usually gets there first
    # and umask wins. The parent chain is ~/.local/state, not the 0700
    # ~/.claude this used to live under, so the directory mode is no
    # longer the boundary: the 0600 the files below are created with is,
    # and it is what keeps model output shaped by untrusted transcript
    # material out of other users' reach.
    dest.mkdir(parents=True, exist_ok=True, mode=0o700)
    # 2 MiB stdin cap: 10 proposals x 64 KiB bodies + delimiter/prose
    # slack. A runaway model can't OOM the sink or the scan.
    text = sys.stdin.read(2 * 1024 * 1024)
    if sys.stdin.read(1):
        print("sink: WARNING stdin exceeded 2MiB cap; trailing output dropped")
        anomalies += 1
    # Line state machine, NOT a multiline regex: a non-greedy regex body
    # would glue proposals together when the model omits one END marker,
    # then lose them all to the size cap. Here a missing END rejects
    # only the block it belongs to.
    header = re.compile(r"^===PROPOSAL: (.*?)===$")
    # Lowercase kebab only — matches both known proposal shapes
    # (YYYY-MM-DD-<slug>.md, monthly-themes-YYYY-MM.md) and rejects
    # squat-bait like CLAUDE.md / README.md as a side effect.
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

    # --- content-derived identity -----------------------------------
    # A proposal's identity is derived from its CONTENT, not from its
    # filename.
    # The reviewer re-derives the same observation on a later night under
    # a fresh YYYY-MM-DD- prefix, so a filename-keyed guard lets every
    # rejected proposal come back forever and the queue never converges
    # (Renovate's documented failure mode). Normalization, in order:
    #   1. the YAML frontmatter is dropped WHOLE — it carries the date,
    #      the status, source-session ids and the intake gate's
    #      annotation block, every one of which moves between nights for
    #      the same underlying observation;
    #   2. the title is the filename minus its YYYY-MM-DD- prefix and
    #      .md suffix, i.e. the slug the model chose for the
    #      observation;
    #   3. the body is lowercased, every character outside [a-z0-9 ] is
    #      dropped so markdown emphasis, punctuation and list markers
    #      cannot move the id, and whitespace runs collapse to one
    #      space.
    # Property that matters, and the only one claimed: regenerating the
    # SAME proposal yields the same id, so the ledger lookup below
    # catches it. What this deliberately does NOT claim is robustness to
    # re-worded prose — it is a hash, so a model that restates the same
    # observation in different sentences produces a different id and the
    # proposal comes back. Two things cover that residue: the filename
    # guard below (the model reuses slugs), and prompt.md telling the
    # reviewer to read the existing proposals of every status before
    # proposing. Closing it properly needs similarity matching, which is
    # a scoring change and does not belong in a relocation.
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
        # A verbatim excerpt, never a transcript path: Claude Code keys
        # project storage on a slug derived from the literal working
        # directory string, so a moved or renamed repo orphans the path
        # while the excerpt stays readable forever.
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
    # O_APPEND makes "seek to end, then write" a single atomic step in
    # the kernel, and each record below goes out as exactly one complete
    # line in one os.write(), so a concurrent writer cannot interleave
    # half a record into another's. That is why there is no lockfile: a
    # stale lock would silently disable dedup, which is the one failure
    # this ledger exists to prevent.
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
            # The enforcement half of the ledger, and it deliberately
            # ignores status: an id at ANY status — rejected and
            # implemented included — means this observation has already
            # been raised once and must not be raised again.
            # The status in the message is the value recorded when the
            # proposal was first written, which is whatever the model
            # put in frontmatter (in practice always "pending"). Keeping
            # it current when a human rejects or implements belongs to
            # the drain, not to this writer — so read it as provenance,
            # not as the human's ruling. The skip never depends on it.
            print("sink: skipped duplicate %s (%s)" % (cid, seen[cid]))
            continue
        # Atomicity and create-or-skip in ONE step. The body goes to a
        # dotfile tmp beside its destination and is fsynced FIRST, then
        # published under its real name with link(2), which fails EEXIST
        # rather than clobbering. os.replace() cannot be used here:
        # rename(2) overwrites silently, so buying atomicity that way
        # would sell the skip-existing guard. Consequence: a crash before
        # the link leaves only a dotfile the *.md readers ignore, a crash
        # after it leaves a complete proposal, and there is no window in
        # which a truncated .md is visible to triage. The directory entry
        # is deliberately not fsynced — a power cut may lose a proposal,
        # which is fine because it regenerates, but it can never expose a
        # half-written one, which is not.
        #
        # mkstemp, not a pid-suffixed name: a run killed mid-write leaves
        # its tmp behind (that is the point — no finally block runs), and
        # a pid-derived name would collide with that leftover after pid
        # reuse and crash the next night's sink outright. mkstemp also
        # creates 0600. Leftovers are dotfiles, so every *.md reader
        # ignores them; they are left in place rather than swept, because
        # a sweeper deleting files in a data directory is a worse risk
        # than the tidiness it buys.
        #
        # Every I/O failure below is contained to the one proposal it
        # belongs to. An hour of headless Opus already went into this
        # batch, so a single ENOSPC or EIO must cost one proposal, not
        # the other nine — the pre-containment code let one OSError
        # unwind the whole loop and drop the night on the floor.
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
            # Second line of defence, kept: a filename can collide with
            # a proposal this ledger never saw (pre-ledger files, a
            # hand-written one, a drained-and-restored one). Must stay
            # ahead of the OSError arm below — it is a subclass.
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
                # Ledger append comes AFTER the publish on purpose: the
                # other order would suppress a proposal that then failed
                # to appear. The cost of this order is that a lost line
                # means one regeneration next night; the cost of the
                # other is a proposal silently dead forever.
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

  # Deterministic inputs for the nightly review, computed here rather than
  # asked of the model. The review runs with Read/Glob/Grep only, and
  # Glob caps at 100 matches returned oldest-first: over a sessions dir of
  # thousands it never reached the newest twelve, so every night spent
  # turns improvising a different (and day-boundary-drifting) workaround
  # for prompt.md Step 2. This prints a markdown block with
  #   1. the Step 2 window: top-level <sessions>/<id>/final.json, mtime
  #      within 24h, newest first, at most 12; oversize (>32 KiB) ones
  #      listed as skipped instead;
  #   2. the proposal inventory (path + status, every category, archived
  #      and rejected included) so dedup is a comparison, not a sweep.
  # Exit 3 = nothing in the window. The block is still printed, with the
  # window marked empty, so a run fed only by PR review feedback keeps its
  # inventory. Manifest eligibility (sessionend complete) stays with the
  # model per prompt.md Step 2.
  rsiReviewInputs = pkgs.writeShellApplication {
    name = "rsi-review-inputs";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.gawk ];
    text = builtins.readFile ./rsi-review-inputs.sh;
  };

  # The user's own PR review comments, a second review input. The
  # script's docstring states what it collects and why PR conversation
  # comments are left out. Its GitHub identity is the App installation
  # token, through the gh wrapper passed below as --gh.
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

  # Unattended scheduled jobs: systemd user timers, formerly the declared
  # user crontab. Times are Europe/Stockholm wall clock (the crontab's
  # CRON_TZ). Unlike cron, a missed tick runs late instead of not at all: one
  # missed while suspended runs on resume (systemd.timer(5)), and Persistent
  # does the same for one missed while powered off. Every job is
  # unattended, so any `claude` it spawns is a machine session that
  # session-reflect skips: CLAUDE_PIPELINE_INTERNAL=1 is set on all of them.
  #
  # Removed on purpose, not to come back as timers:
  #   - token-optimizer upstream-merge autosync (2026-10-03): merged
  #     third-party hook code into a live plugin with no human review.
  #   - aggregator and ~/.claude auto-commit + push (2026-11-23, 2026-08-31):
  #     ~/.claude is the running configuration, served read-only from a
  #     deploy clone (modules/nixos/claude-runtime-deploy.nix); an unattended
  #     author committing whatever a session left half-finished is exactly
  #     what that replaced. Work reaches master through worktrees and PRs.
  #   - permission-ledger nightly evaluator (2026-12): deleted from
  #     claude-config.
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
    # Recursive Self-Improvement daily reviewer. Off-peak 03:20 so the
    # headless `claude --print` subagent doesn't contend with the wellbeing
    # trackers. The wrapper reads components.daily_review from
    # ~/.claude/recursive-self-improvement/config/config.json and exits
    # before spending anything unless it is exactly true, so pausing it is a
    # JSON edit, not a rebuild. The model runs read-only and emits stdout
    # proposal blocks a trusted sink persists; see rsiDailyReview above.
    # A tick missed while suspended is skipped, as under cron, rather than
    # spending an hour of Opus at morning resume: the run is allowed only
    # between 03:00 and 05:00. A manual `systemctl --user start` outside that
    # window is skipped too; run the binary directly instead.
    rsi-daily-review = {
      description = "Recursive Self-Improvement daily reviewer";
      onCalendar = "*-*-* 03:20:00";
      hours = { from = 3; until = 5; };
      exec = "${rsiDailyReview}/bin/rsi-daily-review";
      log = "review-agent.log";
    };
    # Keep the research-agent working copy current for the feature VM, which
    # bind-mounts this checkout. Production does NOT read it: the research
    # microvm mounts the pinned research-agent-src store path. To ship a
    # merged guest fix to production, bump research-agent-src and rebuild.
    # --ff-only so a dirty or diverged tree fails loudly into the log
    # instead of fabricating a merge commit in the feature VM's source.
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
    ./router-services.nix
    ./meetily.nix
    ./claude-services.nix
    ./ai-client-config-sync.nix
    ./research-agent-mcp.nix
    ./ha-mcp.nix
    ./aggregator-mcp-backend.nix
    ./egress-sink.nix
    # Must stay AFTER ./jonathan.nix: it redefines claude()/claudee()
    # through `programs.zsh.initContent = lib.mkAfter`, and the later
    # definition is the one the shell keeps.
    ./claude-egress-slice.nix
  ];

  # Point Gemini-aware tools at the agenix-decrypted key path. Consumers
  # (prose-decorate --audio, future Gemini tools) read this env var and
  # do `Path($GEMINI_API_KEY_FILE).read_text().strip()` — wrapping with
  # writeShellApplication is unnecessary because home.sessionVariables
  # reach interactive shells (which is where prose-decorate runs).
  home.sessionVariables.GEMINI_API_KEY_FILE = "/run/agenix/gemini-api-key";

  # Offline prompt-injection classifier behind ~/.claude's scan_content.py
  # (the RSI auto-research pass). Without it that pass reports
  # "unavailable" and emits samples unscanned.
  # See overlays/prompt-injection-scan.nix.
  # secret-redact: the ~/.claude output hooks call it on every tool result and
  # withhold the result when it is missing. See overlays/secret-redact.nix.
  home.packages = [ pkgs.prompt-injection-scan pkgs.secret-redact ];

  # Several scheduled jobs append to ~/.claude/logs/; systemd fails a unit
  # whose StandardOutput file cannot be opened, so the directory must exist.
  # mkdir via activation rather than a home.file .keep: HM aborts activation
  # outright if a regular file already sits at the .keep path.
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
      # stderr inherits stdout, as the crontab's `>> log 2>&1` did.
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

  # router-agent expects ~/.config/router/paths.yaml. Project is cloned
  # by cloneRepos activation but its config dir lives outside the repo.
  # Content migrated 1:1 from the prior Mint install (mint-backup-2026-05-05).
  # Contains no secrets — just Dropbox roots and local-state directory
  # paths.
  home.file.".config/router/paths.yaml".text = ''
    version: 1

    # Dropbox roots — sync target for ingestion and exocortex artifacts.
    # Change ~/Dropbox to wherever your Dropbox folder lives.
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
