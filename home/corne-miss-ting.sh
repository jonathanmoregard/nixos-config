python3 - "$out" <<'PY'
import math, struct, sys, wave
rate, dur, f0, vol = 48000, 0.5, 2637, 0.25
partials = [(1, 1.0, 0.18), (1.006, 0.6, 0.18), (2.32, 0.3, 0.08), (4.25, 0.12, 0.04)]
attack = int(0.002 * rate)
out = []
for i in range(int(dur * rate)):
    t = i / rate
    s = sum(a * math.exp(-t / tau) * math.sin(2 * math.pi * f0 * r * t) for r, a, tau in partials)
    out.append(s * min(1, i / attack))
peak = max(abs(x) for x in out)
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(rate)
    w.writeframes(b"".join(struct.pack("<h", int(x / peak * vol * 32767)) for x in out))
PY
