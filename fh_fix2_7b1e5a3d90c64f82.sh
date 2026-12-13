#!/usr/bin/env bash
# fh-fix2-7b1e5a3d90c64f82
# Reads how the app builds the llm_router path, then restarts it with HOME set so
# ~/Ai_API/shared/llm_router.py resolves to the real code. Rolls back on failure.
# No code edits, no database changes, no installs.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=7b1e5a3d90c64f82
OUT=/var/www/plant-disease/uploads/fh-fix2-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-fix2-$SUF.txt
APP=/home/hussein/plant-disease/backend
PY=/home/hussein/plant-venv/bin/python
LOG=/var/log/farmers-api.log
HEALTH=http://127.0.0.1:5010/api/v1/health
OLLAMA=http://127.0.0.1:11434
AIHOME=/home/hussein

hdr() { echo; echo "== $* =="; }
port_pid() { ss -ltnp 2>/dev/null | awk '$4 ~ /:5010$/ {print}' | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2; }
healthy() { curl -fsS --max-time 5 "$HEALTH" 2>/dev/null; }

work() {
  echo "== fh-fix2 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo "goal: the app resolves ~/Ai_API/shared/llm_router.py to /root/Ai_API; restart it with HOME=$AIHOME"
  echo

  # ------------------------------------------- 1. how the path is built
  hdr "1. where llm_router is referenced and how the path is built"
  for f in "$APP/appn.py" "$APP/gemma_diag.py"; do
    [ -f "$f" ] || { echo "-- $f: missing"; continue; }
    echo "-- $f"
    grep -n 'llm_router' "$f" 2>/dev/null | sed 's/^/   /'
    echo
    for ln in $(grep -n 'llm_router' "$f" 2>/dev/null | cut -d: -f1 | head -4); do
      s=$(( ln > 10 ? ln - 10 : 1 )); e=$(( ln + 10 ))
      echo "   ... lines $s..$e"
      awk -v s="$s" -v e="$e" 'NR>=s && NR<=e {printf "   %5d: %s\n", NR, $0}' "$f"
      fn=$(awk -v t="$ln" 'NR<=t && /^(def |async def )/ {d=NR} END{if (d!="") print d}' "$f")
      if [ -n "${fn:-}" ]; then
        end=$(awk -v s="$fn" 'NR>s && /^(def |async def |@|class )/ {print NR; exit}' "$f")
        [ -z "$end" ] && end=$(( fn + 60 ))
        echo "   enclosing function from line $fn:"
        awk -v s="$fn" -v e="$end" 'NR>=s && NR<=e {printf "   %5d: %s\n", NR, $0}' "$f"
      fi
      echo
    done
    echo "   lines mentioning HOME, expanduser or the path pieces:"
    grep -n -E 'expanduser|os\.environ\[.HOME|getenv\(.HOME|Path\.home|~/|/root/|/home/hussein' "$f" 2>/dev/null | head -20 | sed 's/^/     /'
    echo
  done

  # ----------------------------------------- 2. the real router file
  hdr "2. the real llm_router.py"
  R=/home/hussein/Ai_API/shared/llm_router.py
  if [ -f "$R" ]; then
    echo "exists: $R ($(wc -l < "$R") lines, $(stat -c '%s bytes' "$R"))"
    echo "-- first 100 lines"
    awk 'NR<=100 {printf "%5d: %s\n", NR, $0}' "$R"
    echo
    echo "-- provider order, priority and fallback lines"
    grep -n -iE 'gemini|deepseek|ollama|order|priority|fallback' "$R" 2>/dev/null | head -40 | sed 's/^/   /'
  else
    echo "$R is missing"
  fi
  echo

  # ------------------------------------------------- 3. restart with HOME set
  hdr "3. restarting with HOME=$AIHOME"
  MODEL=$(tr '\0' '\n' < "/proc/$(port_pid)/environ" 2>/dev/null | grep -m1 '^AI_MODEL=' | cut -d= -f2-)
  [ -z "${MODEL:-}" ] && MODEL=$(ollama list 2>/dev/null | awk 'NR>1 {print $1}' | grep -i gemma | head -1)
  [ -z "${MODEL:-}" ] && MODEL=$(ollama list 2>/dev/null | awk 'NR>1 {print $1}' | head -1)
  if [ -z "${MODEL:-}" ]; then
    echo "no model could be determined, and I will not restart without one. Nothing was changed."
    echo "== end =="
    return 0
  fi
  echo "AI_BACKEND=ollama AI_MODEL=$MODEL OLLAMA_URL=$OLLAMA HOME=$AIHOME"

  OLD_PID=$(port_pid)
  echo "pid on 5010 before: ${OLD_PID:-none}"
  B=$(healthy)
  echo "health before: ${B:-<no answer>}"
  if [ -z "$B" ]; then
    echo "health did not answer before the change, so I will not touch it. Nothing was changed."
    echo "== end =="
    return 0
  fi
  echo
  if [ -n "${OLD_PID:-}" ]; then kill -TERM "$OLD_PID" 2>/dev/null; else pkill -f 'wsgi_prod.py' 2>/dev/null; fi
  i=0
  while [ $i -lt 15 ]; do
    sleep 1
    [ -z "$(port_pid)" ] && { echo "port free after ${i}s"; break; }
    i=$((i + 1))
  done
  [ -n "$(port_pid)" ] && { kill -KILL "$(port_pid)" 2>/dev/null; pkill -f 'wsgi_prod.py' 2>/dev/null; sleep 3; }
  echo "pid on 5010 after stop: $(port_pid)"
  cd "$APP" || { echo "cannot cd to $APP"; return 1; }
  HOME="$AIHOME" AI_BACKEND=ollama OLLAMA_URL="$OLLAMA" AI_MODEL="$MODEL" \
    setsid "$PY" wsgi_prod.py >> "$LOG" 2>&1 < /dev/null &
  disown 2>/dev/null || true
  echo "started; new pid on 5010: $(sleep 2; port_pid)"
  echo

  # ------------------------------------------------------- 4. health and rollback
  hdr "4. waiting for health"
  ok=""
  i=0
  while [ $i -lt 60 ]; do
    sleep 2; i=$((i + 2))
    B=$(healthy)
    [ -n "$B" ] && { ok=$B; echo "health after ${i}s: $B"; break; }
  done
  if [ -z "$ok" ]; then
    hdr "4b. health did not come back: rolling back"
    pkill -f 'wsgi_prod.py' 2>/dev/null; sleep 3
    kill -KILL "$(port_pid)" 2>/dev/null; sleep 2
    cd "$APP" || return 1
    HOME="$AIHOME" AI_BACKEND=ollama OLLAMA_URL="$OLLAMA" AI_MODEL="$MODEL" \
      setsid "$PY" wsgi_prod.py >> "$LOG" 2>&1 < /dev/null &
    disown 2>/dev/null || true
    ok2=""
    i=0
    while [ $i -lt 60 ]; do
      sleep 2; i=$((i + 2))
      B=$(healthy); [ -n "$B" ] && { ok2=$B; echo "health answered again after ${i}s: $B"; break; }
    done
    if [ -n "$ok2" ]; then
      echo "RESULT: rolled back to the previous way of running it, app answers health."
    else
      echo "RESULT: ROLLED BACK AND HEALTH STILL DOES NOT ANSWER. Check the log now."
    fi
    echo "pid: $(port_pid)"
  else
    echo "RESULT: running with HOME=$AIHOME and the ollama backend, health is ok."
    echo "pid: $(port_pid)"
    echo "environment of the new process (AI_*, OLLAMA_*, HOME):"
    tr '\0' '\n' < "/proc/$(port_pid)/environ" 2>/dev/null | grep -E '^(AI_|OLLAMA_|HOME=|DEEPSEEK_)' | sed 's/^/   /'
    echo
    hdr "4c. the llm status path, if it can be called without a token"
    for p in /api/v1/ai/status /api/v1/llm/status /api/v1/ai/engine /api/v1/engine/status /api/v1/diagnosis/engine; do
      code=$(curl -s -o /tmp/fh-fix2-status.txt -w '%{http_code}' --max-time 6 "http://127.0.0.1:5010$p" 2>/dev/null)
      echo "   GET $p -> ${code:-no answer}"
      [ "${code:-}" = "200" ] && { head -c 600 /tmp/fh-fix2-status.txt; echo; }
    done
    echo "   (a 401 or 403 here means it needs a token; nothing was bypassed)"
  fi
  echo

  # -------------------------------------------------------------- 5. the log
  hdr "5. last 30 log lines, and every 'llm status' line"
  tail -30 "$LOG" 2>/dev/null | sed 's/^/   /'
  echo
  echo "-- 'llm status' lines in the last 400:"
  tail -400 "$LOG" 2>/dev/null | grep -i 'llm status' | tail -10 | sed 's/^/   /'
  echo "   (nothing printed above means the warning has not reappeared since the restart)"
  echo
  echo "== end =="
}

mkdir -p "$(dirname "$OUT")" 2>/dev/null || true
{ work ; } 2>&1 | tee "$OUT"
chmod 644 "$OUT" 2>/dev/null || true
echo
if [ -s "$OUT" ]; then
  echo "report written: $OUT ($(wc -c < "$OUT") bytes)"
  echo "read it over https at: $PUB"
else
  echo "could not write $OUT - the output above is all that was collected"
fi
exit 0
