#!/usr/bin/env bash
# fh-after1-4d8a1c6f2b95e073
# Read-only check for the diagnosis right after the AI backend switch.
# Writes ONE report file. Restarts nothing, edits nothing, submits nothing.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=4d8a1c6f2b95e073
OUT=/var/www/plant-disease/uploads/fh-after1-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-after1-$SUF.txt
LOG=/var/log/farmers-api.log
DIAGLOG=/home/hussein/Ai_API/data/diag_log.jsonl
PY=$(command -v python3 || true)

hdr() { echo; echo "== $* =="; }

report() {
  echo "== fh-after1 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo

  # ------------------------------------------------------- 1. the log tail
  hdr "1. last 150 lines of $LOG"
  if [ -f "$LOG" ]; then
    echo "size: $(stat -c '%s bytes, mtime %y' "$LOG" 2>/dev/null)"
    tail -150 "$LOG" 2>/dev/null
  else
    echo "$LOG is not there"
  fi
  echo

  # ------------------------------------------- 2. the interesting log lines
  hdr "2. diagnosis, ai_backend, ollama, traceback and error lines from the last 400, with 5 lines of context"
  if [ -f "$LOG" ]; then
    TMP=/tmp/fh-after1-$SUF.log
    tail -400 "$LOG" > "$TMP" 2>/dev/null
    grep -n -i -B5 -A5 -E 'DIAG|field_diagnose|ai_backend|ollama|Traceback|Error|Namespace|torch' "$TMP" 2>/dev/null | head -400
    echo
    echo "-- counts in those 400 lines:"
    for pat in DIAG field_diagnose ai_backend ollama Traceback Error Namespace torch; do
      c=$(grep -c -i -- "$pat" "$TMP" 2>/dev/null); c=${c:-0}
      echo "   $pat: $c"
    done
    rm -f "$TMP"
  else
    echo "no log to read"
  fi
  echo

  # ------------------------------------------------- 3. the diagnosis json log
  hdr "3. last 40 lines of $DIAGLOG"
  if [ -f "$DIAGLOG" ]; then
    echo "size: $(stat -c '%s bytes, mtime %y' "$DIAGLOG" 2>/dev/null)"
    if [ -n "${PY:-}" ]; then
      "$PY" - "$DIAGLOG" <<'PYEOF'
import sys, json, re
lines = open(sys.argv[1], errors="replace").read().splitlines()[-40:]
for line in lines:
    line = re.sub(r"[A-Za-z0-9+/=]{200,}", "<TRUNC>", line)
    if len(line) > 400:
        line = line[:400] + "…"
    print("   " + line)
PYEOF
    else
      tail -40 "$DIAGLOG" 2>/dev/null | sed -E 's/[A-Za-z0-9+\/=]{200,}/<TRUNC>/g' | cut -c1-400 | sed 's/^/   /'
    fi
  else
    echo "$DIAGLOG is not there"
  fi
  echo

  # ------------------------------------- 4. ollama reachable, and the live env
  hdr "4. ollama and the live process"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:11434/api/tags 2>/dev/null)
  echo "ollama /api/tags http status: ${code:-no answer}"
  PID=$(ss -ltnp 2>/dev/null | awk '$4 ~ /:5010$/ {print}' | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)
  echo "pid on 5010: ${PID:-none}"
  if [ -n "${PID:-}" ]; then
    echo "cmdline: $(tr '\0' ' ' < "/proc/$PID/cmdline" 2>/dev/null)"
    echo "started: $(ps -o lstart= -p "$PID" 2>/dev/null)"
    echo "user:    $(ps -o user= -p "$PID" 2>/dev/null)"
    echo
    echo "AI_BACKEND, AI_MODEL and OLLAMA_URL in that process:"
    for v in AI_BACKEND AI_MODEL OLLAMA_URL; do
      val=$(tr '\0' '\n' < "/proc/$PID/environ" 2>/dev/null | grep -m1 "^$v=" | cut -d= -f2-)
      echo "   $v=${val:-<not set>}"
    done
    echo
    echo "any other AI or key variable in that process, secret-named ones masked:"
    if [ -n "${PY:-}" ]; then
      "$PY" - "/proc/$PID/environ" <<'PYEOF'
import sys, re
data = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
for p in sorted(x for x in data.split("\0") if x):
    if "=" not in p:
        continue
    n, v = p.split("=", 1)
    if not re.search(r"(?i)^(AI_|OLLAMA|DEEPSEEK|OPENAI|MODEL|BACKEND)", n):
        continue
    if re.search(r"(?i)key|token|secret|password", n):
        print(f"   {n}: first3={v[:3]!r} len={len(v)} last4={v[-4:] if len(v) >= 4 else '(short)'}")
    else:
        print(f"   {n}={v}")
PYEOF
    fi
  else
    echo "nothing is listening on 5010"
  fi
  echo

  echo "== end =="
}

mkdir -p "$(dirname "$OUT")" 2>/dev/null || true
{ report ; } 2>&1 | tee "$OUT"
chmod 644 "$OUT" 2>/dev/null || true
echo
if [ -s "$OUT" ]; then
  echo "report written: $OUT ($(wc -c < "$OUT") bytes)"
  echo "read it over https at: $PUB"
else
  echo "could not write $OUT - the output above is all that was collected"
fi
exit 0
