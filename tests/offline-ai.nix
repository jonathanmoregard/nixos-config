# offline-ai: runtime-invocation harness for the deployed `offline-ai`
# wrapper and library server (modules/nixos/offline-ai.nix), run against a
# stub model server. No VM and no model: the stub plays the model's side of
# one conversation, asking for a fixed list of tools.
#
# What must hold, whatever the model is:
#   - a tool the model asks for is run and its result goes back to the model
#     (checked with a real option from the deployed option reference, so a
#     wrong store subpath in the wrapper fails here);
#   - a read outside the allowed roots is refused, and the refusal is fed
#     back as a tool result instead of ending the run;
#   - a tool name that does not exist is answered, not fatal;
#   - the same call made twice is not run twice (a small model can loop);
#   - a manual section that looks like a command-line option is refused;
#   - an answer that tells the operator to run one of the assistant's own
#     tools as a shell command is sent back once for a real answer;
#   - the library chain works end to end: the deployed serve script serves
#     a real ZIM archive, skipping a damaged one beside it, and a search
#     through the wrapper returns the article and its visible text only;
#   - an article path that climbs out of the library is refused;
#   - an HTML document in a collection is searchable by its visible text;
#   - the serve script fails with a message when no archive is readable;
#   - the archive fetcher puts a file in place only when it matches the
#     published checksum, continues a partial download instead of starting
#     over, keeps what arrived when the connection drops mid-file, and leaves
#     nothing behind for a corrupted one;
#   - a path such as `-delete` handed to big_files is a path, not a find
#     expression (nothing in the working directory is deleted);
#   - offline-AI mode: a conversation started in default mode stops only the
#     listed units that are running (timers first), loads the model, and on
#     the way out stops the model and starts exactly those units again, in
#     reverse order; `up` stays in the mode until `down`; a unit that will not
#     restart is remembered and reported; if the model cannot load, what was
#     stopped for it is started again; when that is not enough, the user's
#     other large units (never desktop applications) are frozen, largest
#     first, only until the model fits, and thawed on the way out or when the
#     model still cannot load;
#   - the model's final text reaches stdout;
#   - tool output is budgeted: one result is capped with a tail that counts
#     what was left out, and once the retained results outgrow the budget
#     the oldest become stubs naming the call while the newest stay whole;
#   - a reply the server cut off at the context limit is announced on both
#     streams and never leaves stdout empty with exit 0 (it exits 2);
#   - swap is counted as the RAM it frees: a swap file one for one, zram at
#     its compression ratio, bounded by free swap and anonymous memory, and
#     the "will move to swap" message reports what really moves;
#   - two models: a run loads the default (small) model's unit unless --model
#     names the other; selecting the other while one is loaded stops the
#     loaded one (its marker with it) before the other starts; a conversation
#     while the mode is on only switches models and leaves the model it
#     loaded, one from default mode leaves nothing loaded; `down` stops every
#     model unit and clears every marker; an unknown --model exits 1 naming
#     the models; a missing model names its own fetch hint; status and
#     models name the loaded model; without OFFLINE_AI_DEFAULT_MODEL the
#     default is `small`, not whichever name sorts first; a switch to a
#     model that is not on disk stops nothing and leaves the loaded model
#     and the mode as they were. And, read from the deployed units: each
#     model unit names the other in Conflicts= and in After= (Conflicts=
#     alone orders nothing: with the ordering, systemd runs the stop job
#     before the start job, so a by-hand start of the other unit cannot run
#     both servers at once), and the gated units refuse to start while
#     either model's marker stands;
#   - the help text is a complete reference: every command the CLI
#     dispatches on, every option its parser defines, every model (with its
#     line and fetch hint), the default, and the exit statuses — the
#     expected list read from the script, so a command or option added
#     without a line of help fails here.
#
# Run: nix build .#checks.x86_64-linux.offline-ai -L
{ pkgs, offlineAi, libraryServe, libraryFetch
, conflicts ? { }               # model name -> Conflicts= of its deployed unit (string or list)
, after ? { }                   # model name -> After= of its deployed unit (string or list)
, gatedUserDropIn ? ""          # the drop-in text one gated user service carries
, gatedSystemConditions ? [ ]   # ConditionPathExists= of one gated system unit
}:
let
  stub = pkgs.writeText "offline-ai-stub.py" ''
    import json, sys
    from http.server import BaseHTTPRequestHandler, HTTPServer

    CALLS = [
        ("show_option", {"name": "networking.firewall.allowedTCPPorts"}),
        ("read_file", {"path": "/etc/shadow"}),
        ("no_such_tool", {}),
        ("search_library", {"query": "cantenna waveguide"}),
        ("read_article", {"article": "fixture_en_2026-01/antenna.html"}),
        ("read_article", {"article": "fixture_en_2026-01/../../etc/passwd"}),
        ("search_docs", {"query": "quillfeather", "collection": "guides"}),
        ("show_option", {"name": "networking.firewall.allowedTCPPorts"}),
        ("read_man", {"name": "ls", "section": "--version"}),
        ("big_files", {"path": "-delete", "min_mb": 0}),
    ]

    class Handler(BaseHTTPRequestHandler):
        turns = 0

        def log_message(self, *args):
            pass

        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"{}")

        def sse(self, delta):
            chunk = {"choices": [{"delta": delta}]}
            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            Handler.turns += 1
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            if Handler.turns == 1:
                for index, (name, arguments) in enumerate(CALLS):
                    # Arguments split across two chunks, as a real server streams them.
                    text = json.dumps(arguments)
                    self.sse({"tool_calls": [{"index": index, "id": f"c{index}",
                              "function": {"name": name, "arguments": text[:3]}}]})
                    self.sse({"tool_calls": [{"index": index, "function": {"arguments": text[3:]}}]})
            elif Handler.turns == 2:
                # An answer that hands one of the assistant's own tools to the operator.
                results = [m["content"] for m in body["messages"] if m["role"] == "tool"]
                with open(sys.argv[2], "w") as fh:
                    json.dump(results, fh)
                self.sse({"content": "Run this:\n```\nsudo big_files --min_mb 500\n```\n"})
            else:
                with open(sys.argv[2] + ".last", "w") as fh:
                    json.dump(body["messages"][-1], fh)
                self.sse({"content": "STUB FINAL "})
                self.sse({"content": "ANSWER"})
            self.wfile.write(b"data: [DONE]\n\n")

    server = HTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[1], "w") as fh:
        fh.write(str(server.server_address[1]))
    server.serve_forever()
  '';

  # A 48x48 grey PNG: zimwriterfs refuses to build an archive without one.
  illustration = pkgs.writeText "offline-ai-illustration.py" ''
    import struct, sys, zlib

    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    raw = b"".join(b"\x00" + b"\x80" * 48 for _ in range(48))
    with open(sys.argv[1], "wb") as fh:
        fh.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 48, 48, 8, 0, 0, 0, 0))
                 + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
  '';

  # A mirror: serves files from a folder, honours Range requests, and logs
  # the Range header of every request so the test can see a resume happen.
  mirror = pkgs.writeText "offline-ai-mirror.py" ''
    import os, sys
    from http.server import BaseHTTPRequestHandler, HTTPServer

    ROOT, LOG = sys.argv[2], sys.argv[3]

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            path = os.path.join(ROOT, self.path.lstrip("/"))
            with open(LOG, "a") as fh:
                fh.write(f"{self.path} range={self.headers.get('Range')}\n")
            if not os.path.isfile(path):
                self.send_error(404)
                return
            data = open(path, "rb").read()
            start = 0
            if self.headers.get("Range"):
                start = int(self.headers["Range"].split("=")[1].rstrip("-"))
                if start >= len(data):
                    self.send_error(416)
                    return
                self.send_response(206)
            else:
                self.send_response(200)
            self.send_header("Content-Length", str(len(data) - start))
            self.end_headers()
            # A *short* file is cut off after 40000 bytes, as a dropped connection would be.
            self.wfile.write(data[start:start + 40000] if "short" in path else data[start:])

    server = HTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[1], "w") as fh:
        fh.write(str(server.server_address[1]))
    server.serve_forever()
  '';

  # Stands in for systemctl in the mode scenarios: units are files in a state
  # folder (present = active), every call is logged, and units listed in
  # $FAKE_REFUSE refuse to start. Starting a model unit makes the model stub
  # report healthy; stopping it makes it unhealthy again. Two model units,
  # each with its own reservation and marker file: the small model's
  # (mode/marker) and the coder's (mode/marker-coder). No Conflicts= here:
  # the CLI itself must stop the loaded model before it starts the other,
  # or the fake keeps the first unit active.
  fakeSystemctl = pkgs.writeShellScript "systemctl" (builtins.readFile ./offline-ai-systemctl.sh);

  # The manager's view of a transient unit, as busctl prints it, and a
  # systemd-run that records how it was asked to recreate one.
  fakeBusctl = pkgs.writeShellScript "busctl" (builtins.readFile ./busctl.sh);
  fakeSystemdRun = pkgs.writeShellScript "systemd-run" ''
    printf '%s\n' "$@" > "$FAKE_STATE/relaunched"
  '';

  # A model server that is healthy only while the fake model unit runs.
  modeStub = pkgs.writeText "offline-ai-mode-stub.py" ''
    import json, os, sys
    from http.server import BaseHTTPRequestHandler, HTTPServer

    STATE = sys.argv[2]

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            self.send_response(200 if os.path.exists(os.path.join(STATE, "healthy")) else 503)
            self.end_headers()

        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            chunk = {"choices": [{"delta": {"content": "MODE ANSWER"}}]}
            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\ndata: [DONE]\n\n")

    server = HTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[1], "w") as fh:
        fh.write(str(server.server_address[1]))
    server.serve_forever()
  '';

  # A model asked how to treat a burn: it searches the documents, then answers
  # without naming a source ("nocite", every time) or with one ("cite"). It
  # records whether it was sent back to cite. In "exhaust" mode it keeps
  # looking things up until the CLI runs out of steps and forces an answer
  # (a request without tools), then answers without a source.
  citeStub = pkgs.writeText "offline-ai-cite-stub.py" ''
    import json, sys
    from http.server import BaseHTTPRequestHandler, HTTPServer

    MODE, LOG = sys.argv[2], sys.argv[3]

    class Handler(BaseHTTPRequestHandler):
        turns = 0

        def log_message(self, *args):
            pass

        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"{}")

        def sse(self, delta):
            self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": delta}]}).encode() + b"\n\n")

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            Handler.turns += 1
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            if Handler.turns == 1 or (MODE == "exhaust" and "tools" in body):
                self.sse({"tool_calls": [{"index": 0, "id": "c%d" % Handler.turns, "function": {
                    "name": "search_docs", "arguments": json.dumps({"query": "burn cool water %d" % Handler.turns, "collection": "guides"})}}]})
            else:
                last = body["messages"][-1]
                with open(LOG, "a") as fh:
                    fh.write(json.dumps({"turn": Handler.turns, "role": last["role"], "content": last["content"]}) + "\n")
                cite = MODE == "cite"
                self.sse({"content": "Cool the burn under running water for 20 minutes."
                          + ("\nSources: burns, page 1" if cite else "")})
            self.wfile.write(b"data: [DONE]\n\n")

    server = HTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[1], "w") as fh:
        fh.write(str(server.server_address[1]))
    server.serve_forever()
  '';

  # A model that reads a long file three times, a slice per turn, and then
  # runs out of context: its last reply is empty and the server reports
  # finish_reason "length" (what llama-server sends when the context fills).
  # Every request's message list is logged, one JSON line per turn.
  budgetStub = pkgs.writeText "offline-ai-budget-stub.py" ''
    import json, sys
    from http.server import BaseHTTPRequestHandler, HTTPServer

    LOG = sys.argv[2]

    class Handler(BaseHTTPRequestHandler):
        turns = 0

        def log_message(self, *args):
            pass

        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"{}")

        def sse(self, delta, finish=None):
            chunk = {"choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            Handler.turns += 1
            with open(LOG, "a") as fh:
                fh.write(json.dumps(body["messages"]) + "\n")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            if Handler.turns <= 3:
                arguments = json.dumps({"path": "big.nix", "start": 1 + 200 * (Handler.turns - 1), "lines": 200})
                self.sse({"tool_calls": [{"index": 0, "id": f"c{Handler.turns}",
                          "function": {"name": "read_file", "arguments": arguments}}]}, "tool_calls")
            else:
                self.sse({}, "length")
            self.wfile.write(b"data: [DONE]\n\n")

    server = HTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[1], "w") as fh:
        fh.write(str(server.server_address[1]))
    server.serve_forever()
  '';

  # Swap accounting as a pure function of /proc/swaps, AnonPages and the zram
  # mm_stat files: a disk swap area frees RAM one for one; a zram area is RAM
  # itself and frees only what compression saves; what is free in swap and
  # what there is to swap both bound it; zram fills first (priority).
  # The citation gate's rules, on the functions themselves: what counts as a
  # safety question, what counts as a Sources line, what a name must match.
  # Each row is a way the gate was shown to be fooled or to misfire
  # (close-out review, 2026-10-02).
  citeUnit = pkgs.writeText "offline-ai-cite-unit.py" ''
    import importlib.util, sys

    spec = importlib.util.spec_from_file_location("offline_ai", sys.argv[1])
    oai = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(oai)

    failed = []
    def check(label, cond):
        if not cond:
            failed.append(label)

    for q in ("jag har bränt mig på handen", "jag brände mig", "han har brutit armen",
              "min son har 39 graders feber", "fick en stöt av kabeln", "how do I treat a burn",
              "is it safe to run a petrol generator in the garage"):
        check("safety question not recognised: " + q, oai.SAFETY.search(q))
    for q in ("why does my systemd generator unit fail", "temp pause autodoro",
              "long boot list, limit to 8", "print both sides", "ingest failed"):
        check("sysadmin question taken for a safety one: " + q, not oai.SAFETY.search(q))

    doc = {"where_there_is_no_doctor"}
    check("prose opening with 'Sources of' passed as a citation line",
          not oai.cited("Sources of infection are dirt.\nSee where there is no doctor, page 96.", doc))
    check("a Sources: line naming the retrieved document is a citation",
          oai.cited("Cool it.\n\nSources: Where There Is No Doctor, page 96", doc))
    check("a bold **Källor:** line is a citation",
          oai.cited("Kyl.\n**Källor:** Where there is no doctor s. 76", doc))
    check("'burn' does not vouch for a retrieved 'burns'",
          not oai.cited("Sources: burn", {"burns"}))
    check("a Sources line naming nothing retrieved is not a citation",
          not oai.cited("Sources: Mayo Clinic", doc))

    if failed:
        print("citation rules:\n  " + "\n  ".join(failed), file=sys.stderr)
        sys.exit(1)
    print("citation rules ok")
  '';

  # The help text as a reference. The expected words come from the script
  # itself: the commands it dispatches on (COMMANDS), the option strings its
  # parser defines (build_parser), the model names in its table; plus the
  # default marked, the two-word library form, the exit statuses, and each
  # model's line and fetch hint. A word counts only as a whole word.
  helpUnit = pkgs.writeText "offline-ai-help-unit.py" ''
    import importlib.util, re, sys

    spec = importlib.util.spec_from_file_location("oai", sys.argv[1])
    oai = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(oai)
    for name in ("COMMANDS", "build_parser", "usage"):
        if not hasattr(oai, name):
            sys.exit(f"the CLI has no {name} to derive the help reference from")
    text = oai.usage()
    expected = list(oai.COMMANDS) + list(oai.MODELS)
    expected += [flag for action in oai.build_parser()._actions for flag in action.option_strings]
    missing = [word for word in expected
               if not re.search(r"(?<![\w-])" + re.escape(word) + r"(?![\w-])", text)]
    for needle, what in ((oai.DEFAULT_MODEL + " (default)", "which model is the default"),
                         ("library fetch", "the two-word library form"),
                         ("Exit status", "the exit statuses")):
        if needle not in text:
            missing.append(what)
    for name, entry in oai.MODELS.items():
        for key in ("about", "fetch"):
            if entry.get(key) and entry[key] not in text:
                missing.append(f"the {name} model's {key}")
    if missing:
        sys.exit("the help text lacks: " + ", ".join(missing))
    print("help reference ok")
  '';

  swapUnit = pkgs.writeText "offline-ai-swap-unit.py" ''
    import importlib.util, sys

    spec = importlib.util.spec_from_file_location("offline_ai", sys.argv[1])
    oai = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(oai)

    G = 2**30
    HEAD = "Filename\tType\tSize\tUsed\tPriority\n"
    FILE = "/var/lib/swapfile file %d %d -2\n"
    ZRAM = "/dev/zram0 partition %d %d 5\n"
    KIB = 1024
    stats = {}
    mm_stat = lambda name: stats.get(name)

    def swappable(swaps, anon):
        return oai.swappable_bytes(anon=anon * G, areas=oai.swap_areas(swaps, mm_stat))

    def check(label, got, want):
        if got != want * G:
            sys.exit(f"FAIL: {label}: {got / G:.2f} GiB, expected {want} GiB")

    # file only: 16 GiB free in the file, 20 GiB of anonymous memory: 16 GiB can go.
    check("file only", swappable(HEAD + FILE % (16 * G // KIB, 0), 20), 16)
    # file only, nearly full: 2 GiB of 16 left.
    check("file nearly full", swappable(HEAD + FILE % (16 * G // KIB, 14 * G // KIB), 20), 2)
    # zram only, ratio 4 (mm_stat: 4 bytes in for every 1 kept): 32 GiB free, 20 GiB of
    # anonymous memory: all 20 GiB fit, and each GiB swapped frees 3/4 GiB.
    stats["zram0"] = "4000000 1000000 1100000 0 2000000 0 0 0 0"
    check("zram only", swappable(HEAD + ZRAM % (32 * G // KIB, 0), 20), 15)
    # zram only, swap the bound: 8 GiB free at ratio 4 frees 6 GiB however much there is.
    check("zram bound by its size", swappable(HEAD + ZRAM % (32 * G // KIB, 24 * G // KIB), 20), 6)
    # empty zram (nothing compressed yet): ratio 2 assumed, so half of what goes in is freed.
    stats["zram0"] = "0 0 0 0 0 0 0 0 0"
    check("empty zram", swappable(HEAD + ZRAM % (32 * G // KIB, 0), 10), 5)
    # mm_stat unreadable: the same assumption.
    del stats["zram0"]
    check("zram without mm_stat", swappable(HEAD + ZRAM % (32 * G // KIB, 0), 10), 5)
    # mixed: zram (priority 5) fills before the file (priority -2). 8 GiB free in zram at
    # ratio 2 frees 4 GiB; the file takes the remaining 4 GiB of 12 GiB of anonymous memory.
    stats["zram0"] = "2000000 1000000 1100000 0 2000000 0 0 0 0"
    mixed = HEAD + ZRAM % (32 * G // KIB, 24 * G // KIB) + FILE % (16 * G // KIB, 0)
    check("mixed", swappable(mixed, 12), 8)
    # how much must move to free 6 GiB with that mix: 8 GiB into zram frees 4, then 2 GiB into the file.
    check("to free 6 GiB, mixed", oai.swap_needed(6 * G, 12 * G, oai.swap_areas(mixed, mm_stat)), 10)
    # no swap at all
    check("no swap", swappable(HEAD, 20), 0)
    print("swap accounting ok")
  '';

  freePort = pkgs.writeText "offline-ai-free-port.py" ''
    import socket
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        print(sock.getsockname()[1])
  '';
in
pkgs.runCommand "offline-ai-harness"
  {
    nativeBuildInputs = [ pkgs.python3 pkgs.jq pkgs.coreutils pkgs.zim-tools pkgs.findutils pkgs.gnused ];
  }
  (import ../lib/script.nix ./offline-ai-harness.sh {
    illustration = illustration;
    libraryServe = libraryServe;
    freePort = freePort;
    stub = stub;
    offlineAi = offlineAi;
    citeStub = citeStub;
    citeUnit = citeUnit;
    budgetStub = budgetStub;
    mirror = mirror;
    fakeSystemctl = fakeSystemctl;
    fakeBusctl = fakeBusctl;
    fakeSystemdRun = fakeSystemdRun;
    modeStub = modeStub;
    small = pkgs.lib.escapeShellArg (toString (conflicts.small or [ ]));
    coder = pkgs.lib.escapeShellArg (toString (conflicts.coder or [ ]));
    small_or = pkgs.lib.escapeShellArg (toString (after.small or [ ]));
    coder_or = pkgs.lib.escapeShellArg (toString (after.coder or [ ]));
    gatedUserDropIn = pkgs.lib.escapeShellArg gatedUserDropIn;
    gatedSystemConditions = pkgs.lib.escapeShellArg (toString gatedSystemConditions);
    helpUnit = helpUnit;
    swapUnit = swapUnit;
  })
