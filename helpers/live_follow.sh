#!/bin/zsh
# Follows Parley's live transcript: waits for a call, prints one line per segment as
# "[HH:MM:SS] Speaker: text", and exits when the call ends. Meant for Claude Code's Monitor tool.
#
#   helpers/live_follow.sh [live directory] [--from-start]
#
# Without --from-start, a call already in progress is followed from its current end, so a restarted
# follower does not replay what it has seen.
set -u
DIR="${1:-$HOME/Documents/Parley/Live}"
FROM_START="${2:-}"
POINTER="$DIR/current"

until [[ -s "$POINTER" ]]; do sleep 1; done
FILE="$(cat "$POINTER")"
echo "== following $(basename "$FILE" .jsonl)"

python3 -u - "$FILE" "$FROM_START" <<'PY'
import json, sys, time
path, from_start = sys.argv[1], sys.argv[2] == "--from-start"
f = open(path, encoding="utf-8")
if not from_start: f.seek(0, 2)
buf = ""
while True:
    chunk = f.readline()
    if not chunk:
        time.sleep(0.5); continue
    buf += chunk
    if not buf.endswith("\n"): continue   # a line still being written
    raw, buf = buf, ""
    try: e = json.loads(raw)
    except ValueError: continue
    if e.get("event") == "end":
        print("== call ended (%s, %s lines)" % (e.get("reason"), e.get("lines")), flush=True); break
    if "text" in e:
        print("[%s] %s: %s" % (e["clock"], e["speaker"], e["text"]), flush=True)
PY
