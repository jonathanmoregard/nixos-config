"""local-stt: one OpenAI-compatible transcription endpoint over whisper.cpp servers.

POST /v1/audio/transcriptions goes to whisper-large-v3-turbo with language
detection on. Turbo loops and invents sentences on Swedish, and kb-whisper-large
renders English as Swedish, so audio turbo hears as Swedish is transcribed again
by kb-whisper. A caller that names the language skips detection: "sv" goes to
kb-whisper, anything else to turbo. With kb-whisper down turbo's text is
returned; with turbo down the request fails with 502.

LOCAL_STT_LANGUAGES (e.g. "sv:no:nn:da:is:fo,en") narrows detection, which is
unreliable on short clips. Codes after a colon are look-alikes whose probability
counts toward the entry, so a Nordic guess is a vote for Swedish.

Whisper always encodes a padded 30-second window. Clips of at most
LOCAL_STT_SHORT_SECONDS go to a second turbo server with a 15-second window
(-ac 768) for half the encoder work; one server cannot switch windows per
request without costing seconds. Longer clips, which a short window garbles,
clips of unknown length, short-server failures and Swedish re-transcriptions
use the full window.

/v1/prepare, pinged when recording starts, and every transcription hold the
`performance` power profile for HOLD_SECONDS, since the governor does not ramp
up for a one-second burst, and touch the ai-throttle foreground hint so
background work pauses at once.
"""

import email.parser
import email.policy
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("LOCAL_STT_PORT", "8766"))
GENERAL = os.environ.get("LOCAL_STT_GENERAL", "http://127.0.0.1:8763")
GENERAL_SHORT = os.environ.get("LOCAL_STT_GENERAL_SHORT") or GENERAL
SWEDISH = os.environ.get("LOCAL_STT_SWEDISH", "http://127.0.0.1:8764")
# [(language, (it and its look-alikes))], most likely first.
LANGUAGES = [(codes[0], tuple(codes))
             for codes in ([c.strip().lower() for c in entry.split(":") if c.strip()]
                           for entry in os.environ.get("LOCAL_STT_LANGUAGES", "").split(","))
             if codes]
TIMEOUT = 600
MODEL_ID = "local-stt"
SHORT_SECONDS = float(os.environ.get("LOCAL_STT_SHORT_SECONDS", "14"))
SHORT_TIMEOUT = float(os.environ.get("LOCAL_STT_SHORT_TIMEOUT", "20"))
POWERPROFILESCTL = os.environ.get("LOCAL_STT_POWERPROFILESCTL") or shutil.which("powerprofilesctl")
THROTTLE_HINT = os.environ.get("LOCAL_STT_THROTTLE_HINT") or os.path.join(
    os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "ai-throttle", "foreground-hint")
# One hold covers a dictation's transcription and the likely next one; a
# prepare while a hold lives changes nothing.
HOLD_SECONDS = max(1, int(os.environ.get("LOCAL_STT_HOLD_SECONDS", "30")))
# powerprofilesctl's start-up competes with the transcription, so it runs under
# nice(1). An argv prefix, not preexec_fn: that runs Python between fork and
# exec, unsafe with threads, and a stuck child would hold the slot forever.
NICE = os.environ.get("LOCAL_STT_NICE") or shutil.which("nice")


class BackendError(Exception):
    pass


def log(message):
    print("local-stt: " + message, file=sys.stderr, flush=True)


class Boost:
    """One performance hold at a time, plus the hint.

    The hold is a `powerprofilesctl launch` child: power-profiles-daemon
    releases it when that D-Bus client exits, so nothing has to release it.
    The lock keeps two request threads from both spawning a child.
    """

    def __init__(self):
        self.lock = threading.Lock()
        self.child = None
        self.said = set()

    def say_once(self, message):
        if message not in self.said:
            self.said.add(message)
            log(message)

    def hold(self):
        if not POWERPROFILESCTL or not os.path.exists(POWERPROFILESCTL):
            self.say_once(f"no powerprofilesctl at {POWERPROFILESCTL or '(PATH)'}; "
                          "transcriptions run without the performance hold")
            return
        with self.lock:
            if self.child is not None:
                if self.child.poll() is None:
                    return
                if self.child.returncode != 0:
                    self.say_once(f"powerprofilesctl exited {self.child.returncode}; "
                                  "is power-profiles-daemon running? Trying again on the next request")
            try:
                argv = [POWERPROFILESCTL, "launch", "-p", "performance", "--", "sleep", str(HOLD_SECONDS)]
                if NICE:
                    argv = [NICE, "-n", "19"] + argv
                self.child = subprocess.Popen(
                    argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            except OSError as e:
                self.child = None
                self.say_once(f"cannot start powerprofilesctl ({e}); transcriptions run without the performance hold")

    def hint(self):
        try:
            os.makedirs(os.path.dirname(THROTTLE_HINT), exist_ok=True)
            with open(THROTTLE_HINT, "a"):
                pass
            os.utime(THROTTLE_HINT, None)
        except OSError as e:
            self.say_once(f"cannot write the ai-throttle hint {THROTTLE_HINT}: {e}")

    def __call__(self):
        self.hold()
        self.hint()


boost = Boost()


def parse_form(content_type, body):
    """Fields of a multipart/form-data body as {name: (filename, content_type, bytes)}."""
    msg = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
        b"Content-Type: " + content_type.encode() + b"\r\n\r\n" + body)
    if not msg.is_multipart():
        raise ValueError("expected multipart/form-data")
    fields = {}
    for part in msg.iter_parts():
        name = part.get_param("name", header="content-disposition")
        if name:
            fields[name] = (part.get_filename(), part.get_content_type(), part.get_payload(decode=True) or b"")
    return fields


def wav_seconds(audio):
    """Length of a WAV clip in seconds from its header, or None if it is not one.

    Slices past the end read as 0, so a truncated header gives None, never an
    exception.
    """
    if audio[:4] != b"RIFF" or audio[8:12] != b"WAVE":
        return None
    pos, rate, channels, bits = 12, 0, 0, 0
    while pos + 8 <= len(audio):
        chunk = audio[pos:pos + 4]
        size = int.from_bytes(audio[pos + 4:pos + 8], "little")
        if chunk == b"fmt ":
            channels = int.from_bytes(audio[pos + 10:pos + 12], "little")
            rate = int.from_bytes(audio[pos + 12:pos + 16], "little")
            bits = int.from_bytes(audio[pos + 22:pos + 24], "little")
        elif chunk == b"data":
            if not (rate and channels and bits):
                return None
            # A streaming encoder may leave the size 0 or 0xFFFFFFFF: trust the bytes.
            present = len(audio) - pos - 8
            length = size if 0 < size <= present else present
            return length / (rate * channels * bits / 8)
        pos += 8 + size + (size & 1)
    return None


def transcribe(base, audio, language, prompt, timeout=TIMEOUT):
    """Run one whisper-server; returns (text, {language code: probability})."""
    boundary = uuid.uuid4().hex
    parts = [("response_format", "verbose_json"), ("temperature", "0"), ("language", language)]
    if prompt:
        parts.append(("prompt", prompt))
    body = b""
    for key, value in parts:
        body += (f"--{boundary}\r\nContent-Disposition: form-data; name=\"{key}\"\r\n\r\n"
                 f"{value}\r\n").encode()
    body += (f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n"
             "Content-Type: audio/wav\r\n\r\n").encode() + audio + f"\r\n--{boundary}--\r\n".encode()
    request = urllib.request.Request(
        base + "/inference", data=body,
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            result = json.load(response)
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise BackendError(f"{base}: {e}") from e
    if "error" in result:
        raise BackendError(f"{base}: {result['error']}")
    # whisper-server joins segments with a newline, and a segment can end in
    # the middle of a word; the segments themselves carry their own spacing.
    segments = result.get("segments")
    if isinstance(segments, list):
        text = "".join(s.get("text", "") for s in segments)
    else:
        text = result.get("text", "").replace("\n", "")
    return text.strip(), result.get("language_probabilities") or {}


def most_probable(probabilities):
    """The language turbo transcribed in: with detection on, whisper-server
    lists the candidates in no particular order, and uses the most probable."""
    return max(probabilities, key=probabilities.get) if probabilities else None


def choose_language(probabilities):
    """The clip's language among LANGUAGES (any language when that is empty)."""
    if not probabilities or not LANGUAGES:
        return most_probable(probabilities)
    scores = [(sum(probabilities.get(code, 0) for code in codes), language) for language, codes in LANGUAGES]
    best = max(score for score, _ in scores)
    # Ties, including none of them a candidate, go to the first listed.
    return next(language for score, language in scores if score == best)


def general(audio, seconds, language, prompt, short=True):
    """Turbo's (text, probabilities, window note, whether the short window
    answered): the short-window server for a short clip unless `short` is
    False, the full-window one otherwise or when that one fails."""
    clip = f"{seconds:.1f} s clip" if seconds is not None else "length unknown"
    if short and seconds is not None and seconds <= SHORT_SECONDS:
        try:
            text, probabilities = transcribe(GENERAL_SHORT, audio, language, prompt, timeout=SHORT_TIMEOUT)
            return text, probabilities, f"{clip}, 15 s window", True
        except BackendError as e:
            print(f"local-stt: short-window model unavailable or slow, using the full window: {e}",
                  file=sys.stderr, flush=True)
    text, probabilities = transcribe(GENERAL, audio, language, prompt)
    return text, probabilities, f"{clip}, 30 s window", False


def route(audio, language, prompt):
    """The text for one request, which model produced it, and a note on the clip and window."""
    seconds = wav_seconds(audio)
    clip = f"{seconds:.1f} s clip" if seconds is not None else "length unknown"
    note = f"{clip}, 30 s window"
    text = None
    if language != "sv":
        text, probabilities, note, short = general(audio, seconds, language or "auto", prompt)
        if language:
            return text, "turbo", note
        chosen = choose_language(probabilities)
        if chosen != "sv":
            heard = most_probable(probabilities)
            if chosen is not None and chosen != heard:
                # Turbo wrote out another language: redo it in the chosen one on
                # the server that just answered, so a failed short-window server
                # is not waited out twice.
                text, _, note, _ = general(audio, seconds, chosen, prompt, short=short)
                note += f", heard as {heard}, redone as {chosen}"
            return text, "turbo", note
        if most_probable(probabilities) != "sv":
            text = None  # turbo's text is in another language; no use as the fallback
    try:
        return transcribe(SWEDISH, audio, "sv", prompt)[0], "kb-whisper", f"{clip}, 30 s window"
    except BackendError as e:
        print(f"local-stt: Swedish model unavailable, answering with turbo's text: {e}",
              file=sys.stderr, flush=True)
    if text is None:
        text = transcribe(GENERAL, audio, "sv", prompt)[0]
        note = f"{clip}, 30 s window"
    return text, "turbo (Swedish model unavailable)", note


def local_origin(origin):
    """Whether the origin is a browser context on this machine.

    A Tauri app's webview (origin tauri://localhost) sends an Authorization
    header, so the browser preflights and needs a CORS grant. Only local origins
    get one, so a remote page open here cannot use the transcriber or learn it
    exists.
    """
    if origin == "tauri://localhost":
        return True
    return re.match(r"^https?://(localhost|127\.0\.0\.1)(:\d+)?$", origin) is not None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        log(fmt % args)

    def cors_headers(self):
        origin = self.headers.get("Origin", "")
        if not local_origin(origin):
            return
        self.send_header("Access-Control-Allow-Origin", origin)
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        # Allow whatever headers a local page asks for: the openai SDK adds
        # x-stainless-* headers, and the browser drops the request unless every
        # one is allowed.
        requested = self.headers.get("Access-Control-Request-Headers")
        self.send_header("Access-Control-Allow-Headers", requested or "Authorization, Content-Type")
        self.send_header("Vary", "Origin, Access-Control-Request-Headers")

    def reply(self, status, payload):
        data = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.cors_headers()
        self.end_headers()
        self.wfile.write(data)

    def no_content(self):
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.cors_headers()
        self.end_headers()

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.send_header("Access-Control-Max-Age", "600")
        self.cors_headers()
        self.end_headers()

    def prepare(self):
        boost()
        self.no_content()

    def do_GET(self):
        if self.path.rstrip("/") in ("/v1/models", "/models"):
            self.reply(200, {"object": "list", "data": [{"id": MODEL_ID, "object": "model", "owned_by": "local"}]})
        elif self.path.rstrip("/") in ("/v1/prepare", "/prepare"):
            self.prepare()
        elif self.path.rstrip("/") in ("", "/health"):
            self.reply(200, {"status": "ok"})
        else:
            self.reply(404, {"error": {"message": f"no route {self.path}"}})

    def do_POST(self):
        if self.path.rstrip("/") in ("/v1/prepare", "/prepare"):
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            self.prepare()
            return
        if self.path.rstrip("/") not in ("/v1/audio/transcriptions", "/audio/transcriptions"):
            self.reply(404, {"error": {"message": f"no route {self.path}"}})
            return
        # Boost before reading the body: the hold and hint matter most at the start.
        boost()
        try:
            length = int(self.headers.get("Content-Length") or 0)
            fields = parse_form(self.headers.get("Content-Type", ""), self.rfile.read(length))
        except (ValueError, TypeError) as e:
            self.reply(400, {"error": {"message": f"bad request: {e}"}})
            return
        if "file" not in fields or not fields["file"][2]:
            self.reply(400, {"error": {"message": "missing audio 'file' field"}})
            return
        value = lambda k: fields[k][2].decode("utf-8", "replace").strip() if k in fields else ""
        language = value("language").lower()
        language = "" if language == "auto" else language
        try:
            text, model, note = route(fields["file"][2], language, value("prompt"))
        except BackendError as e:
            self.reply(502, {"error": {"message": f"transcription backend unavailable: {e}"}})
            return
        self.log_message("%s -> %s, %d chars (%s)", self.path, model, len(text), note)
        self.reply(200, {"text": text})


def main():
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    log(f"listening on 127.0.0.1:{PORT} (general {GENERAL}, Swedish {SWEDISH}, "
        f"performance hold via {POWERPROFILESCTL or 'nothing'}, hint {THROTTLE_HINT})")
    server.serve_forever()


if __name__ == "__main__":
    main()
