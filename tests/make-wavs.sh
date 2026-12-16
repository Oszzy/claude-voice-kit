#!/bin/zsh
# Makes test clips in tests/wav with the Daniel voice, plus silences and noise.
cd "$(dirname "$0")"; W=wav; T=$(mktemp -d)
s() { say -v Daniel "$2" -o "$T/$1.wav" --data-format=LEI16@16000; }
s off "off"; s okoff "okay, off"; s open "open safari"; s long1 "open my email and find the message"; s long2 "from Sam about the weekend"
s cmd1 "scroll down a bit"; s cmd2 "new tab"; s ask "what time is it in New York"
python3 -I - "$T" "$W" <<'PY'
import sys, wave, random, struct
T, W = sys.argv[1], sys.argv[2]
def read(n):
    # Trim say's own leading/trailing silence so the gaps below are exact.
    with wave.open(f"{T}/{n}.wav") as w: d = w.readframes(w.getnframes())
    s = struct.unpack(f"<{len(d)//2}h", d)
    loud = [i for i in range(0, len(s) - 320, 320) if (sum(x*x for x in s[i:i+320]) / 320) ** .5 > 60]
    return d[loud[0]*2:(loud[-1]+320)*2] if loud else d
def sil(ms, noise=0):
    return b"".join(struct.pack("<h", int(random.gauss(0, noise))) for _ in range(16 * ms))
def out(name, *parts):
    with wave.open(f"{W}/{name}.wav", "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(b"".join(parts))
out("off", sil(500, 30), read("off"), sil(1200, 30))
out("okay_off", sil(500, 30), read("okoff"), sil(1200, 30))
out("open_safari", sil(500, 30), read("open"), sil(1200, 30))
out("long_with_400ms_pause", sil(500, 30), read("long1"), sil(400, 30), read("long2"), sil(1200, 30))
out("two_commands_1500ms_gap", sil(500, 30), read("cmd1"), sil(1500, 30), read("cmd2"), sil(1200, 30))
out("question", sil(500, 30), read("ask"), sil(1200, 30))
out("noise", sil(3000, 60))
PY
rm -rf "$T"; ls -1 $W
