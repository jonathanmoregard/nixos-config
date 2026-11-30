# local-stt: runtime harness for the router tuxedo deploys
# (modules/nixos/local-stt.nix), run against two stub whisper servers. No VM,
# no model, no GPU: the stubs answer like whisper-server does, each with its
# own text, and record what they were asked.
#
# What must hold, whatever the models are:
#   - English audio is answered by the general model alone;
#   - audio the general model detects as Swedish is answered by the Swedish
#     model, with the caller's prompt passed on;
#   - a caller that says the audio is Swedish goes straight to the Swedish
#     model, and one that names another language is not re-routed;
#   - a clip of at most LOCAL_STT_SHORT_SECONDS (14 by default) is answered by
#     the short-window general model (a second turbo server with a 15-second
#     encoder window: half the latency, same text); longer clips and audio of
#     unknown length go to the full-window one, Swedish re-transcription always
#     uses the full window, and with the short-window model down, or accepting
#     but not answering within LOCAL_STT_SHORT_TIMEOUT seconds, short clips
#     fall back to the full-window one;
#   - with the Swedish model down, Swedish audio still gets the general
#     model's text; with the general model down, the caller gets a 502, not a
#     hang or an empty 200;
#   - the detected language is the most probable candidate, wherever it
#     sits in whisper-server's list;
#   - with LOCAL_STT_LANGUAGES=sv:no:is,en (Swedish, two look-alikes,
#     English), only Swedish or English is chosen: a clip
#     whisper hears as Portuguese but finds Swedish likelier than English goes
#     to the Swedish model; one it finds English likelier is transcribed again
#     by turbo as English; one naming neither goes to the first listed,
#     Swedish; one heard as Icelandic (a look-alike listed for Swedish)
#     goes to the Swedish model even with English likelier than Swedish
#     itself. Unset, any detected language stands;
#   - text whisper-server split mid-word across segments comes back whole;
#   - the model list and a request without audio are answered like the
#     OpenAI API would;
#   - GET or POST /v1/prepare (the record-start ping) answers 204, holds the
#     performance power profile once at a time through powerprofilesctl and
#     leaves ai-throttle's foreground hint; a transcription takes the same
#     hold; without powerprofilesctl the hint is still left and 204 still
#     answered.
#
# Run: nix build .#checks.x86_64-linux.local-stt -L
{ pkgs, routerCommand }:
let
  stub = pkgs.writeText "whisper-stub.py" ''
    import json, sys, time
    from http.server import BaseHTTPRequestHandler, HTTPServer

    port, name, log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    # Optional: seconds to sit on every request before answering (a wedged server).
    delay = float(sys.argv[4]) if len(sys.argv) > 4 else 0

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            raw = body.split(b"\r\n\r\n")[-1].split(b"\r\n--")[0]
            # The client sends a bare token or a WAV whose samples start with
            # the token; the stub only needs the token.
            audio = (raw[44:] if raw.startswith(b"RIFF") else raw).split(b"\0")[0].decode()
            asked = {"audio": audio, "prompt": b'name="prompt"' in body,
                     "language": body.split(b'name="language"\r\n\r\n')[1].split(b"\r\n")[0].decode()}
            with open(log, "a") as f:
                f.write(json.dumps(asked) + "\n")
            time.sleep(delay)
            lang = "sv" if audio.startswith("SV") else "en"
            if asked["language"] not in ("auto", ""):
                lang = asked["language"]
            # Like whisper-server: several candidates, the detected one not first.
            probabilities = {"no": 0.001, "en": 0.004, lang: 0.99}
            # A short clip misheard as Portuguese: Swedish (PTSV) or English
            # (PTEN) second, or neither among the candidates (PTXX).
            if asked["language"] in ("auto", ""):
                probabilities = {"PTSV": {"en": 0.05, "pt": 0.6, "sv": 0.3},
                                 "PTEN": {"sv": 0.05, "pt": 0.6, "en": 0.3},
                                 "PTXX": {"ko": 0.3, "pt": 0.6},
                                 "ISEN": {"is": 0.9, "en": 0.02}}.get(audio[:4], probabilities)
            reply = {"language_probabilities": probabilities,
                     "segments": [{"text": " " + name + " hear"}, {"text": "d it"}]}
            # A misheard clip's text names the language it was asked for, so
            # a redone answer differs from the first pass's.
            if audio[:2] in ("PT", "IS"):
                reply["segments"].append({"text": " as " + (asked["language"] or "auto")})
            data = json.dumps(reply).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    HTTPServer(("127.0.0.1", port), Handler).serve_forever()
  '';

  client = pkgs.writeText "local-stt-client.py" ''
    import json, os, sys, urllib.error, urllib.request, uuid

    # The router under test; a second instance (other settings) listens elsewhere.
    base = "http://127.0.0.1:" + os.environ.get("LOCAL_STT_TEST_PORT", "18765")

    def wav(token, seconds):
        # 16 kHz mono 16-bit silence of the given length, the token in its first bytes.
        size = int(seconds * 32000)
        data = token.encode().ljust(size, b"\0")
        header = (b"RIFF" + (36 + size).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
                  + (1).to_bytes(2, "little") + (1).to_bytes(2, "little") + (16000).to_bytes(4, "little")
                  + (32000).to_bytes(4, "little") + (2).to_bytes(2, "little") + (16).to_bytes(2, "little")
                  + b"data" + size.to_bytes(4, "little"))
        return header + data

    def call(audio, language=None, prompt=None, with_file=True, seconds=None):
        b = uuid.uuid4().hex
        body = f'--{b}\r\nContent-Disposition: form-data; name="model"\r\n\r\nlocal-stt\r\n'.encode()
        if language:
            body += f'--{b}\r\nContent-Disposition: form-data; name="language"\r\n\r\n{language}\r\n'.encode()
        if prompt:
            body += f'--{b}\r\nContent-Disposition: form-data; name="prompt"\r\n\r\n{prompt}\r\n'.encode()
        if with_file:
            body += (f'--{b}\r\nContent-Disposition: form-data; name="file"; filename="audio.wav"\r\n'
                     f'Content-Type: audio/wav\r\n\r\n').encode()
            body += (wav(audio, seconds) if seconds is not None else audio.encode()) + b'\r\n'
        body += f'--{b}--\r\n'.encode()
        req = urllib.request.Request(base + "/v1/audio/transcriptions", data=body,
                                     headers={"Content-Type": f"multipart/form-data; boundary={b}"})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.status, json.load(r)
        except urllib.error.HTTPError as e:
            return e.code, json.load(e)
        except (urllib.error.URLError, OSError) as e:
            # No answer at all (e.g. the router held the request): a status of its own.
            return 599, {"error": str(e)}

    what = sys.argv[1]
    if what == "models":
        with urllib.request.urlopen(base + "/v1/models", timeout=10) as r:
            print(json.dumps(json.load(r)))
    elif what == "nofile":
        print(json.dumps(call("", with_file=False)))
    elif what in ("prepare", "prepare-post"):
        # The record-start ping, from the webview origin: status and headers.
        path = sys.argv[2] if len(sys.argv) > 2 else "/v1/prepare"
        req = urllib.request.Request(base + path, method="POST" if what == "prepare-post" else "GET",
                                     data=b"" if what == "prepare-post" else None,
                                     headers={"Origin": "tauri://localhost"})
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                print(json.dumps([r.status, {k.lower(): v for k, v in r.headers.items()}]))
        except urllib.error.HTTPError as e:
            print(json.dumps([e.code, {k.lower(): v for k, v in e.headers.items()}]))
    elif what in ("preflight", "models-headers"):
        # A browser-side caller: status and response headers, keys lowercased.
        origin = sys.argv[2]
        if what == "preflight":
            # Third argument: the headers the page wants to send (default: a bare key).
            requested = sys.argv[3] if len(sys.argv) > 3 else "authorization"
            req = urllib.request.Request(base + "/models", method="OPTIONS", headers={
                "Origin": origin, "Access-Control-Request-Method": "GET",
                "Access-Control-Request-Headers": requested})
        else:
            req = urllib.request.Request(base + "/v1/models", headers={"Origin": origin})
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                print(json.dumps([r.status, {k.lower(): v for k, v in r.headers.items()}]))
        except urllib.error.HTTPError as e:
            print(json.dumps([e.code, {k.lower(): v for k, v in e.headers.items()}]))
    else:
        audio, language, prompt, seconds = (sys.argv[1:] + ["", "", ""])[:4]
        print(json.dumps(call(audio, language or None, prompt or None,
                              seconds=float(seconds) if seconds else None)))
  '';
in
pkgs.runCommand "local-stt-check" { nativeBuildInputs = [ pkgs.python3 pkgs.jq ]; } (import ../lib/script.nix ./local-stt-check.sh {
  bash = pkgs.bash;
  stub = stub;
  client = client;
  routerCommand = routerCommand;
})
