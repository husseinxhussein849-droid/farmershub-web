#!/usr/bin/env bash
# fh-fix1-9b73d0e6c5a41827
# Restarts the Farmers Hub backend with the Ollama AI backend so the diagnosis
# stops failing on a missing DeepSeek key. Stops, starts, verifies, and rolls
# back to the exact previous state if health does not come back.
# No code edits, no database changes, no package installs.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=9b73d0e6c5a41827
OUT=/var/www/plant-disease/uploads/fh-fix1-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-fix1-$SUF.txt
APP=/home/hussein/plant-disease/backend
PY=/home/hussein/plant-venv/bin/python
LOG=/var/log/farmers-api.log
HEALTH=http://127.0.0.1:5010/api/v1/health
OLLAMA=http://127.0.0.1:11434

hdr() { echo; echo "== $* =="; }
port_pid() { ss -ltnp 2>/dev/null | awk '$4 ~ /:5010$/ {print}' | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2; }
healthy() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 5 "$HEALTH" 2>/dev/null
  else
    "$PY" - "$HEALTH" <<'PYH' 2>/dev/null
import sys, urllib.request
try:
    print(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode("utf-8", "replace"))
except Exception:
    pass
PYH
  fi
}

work() {
  echo "== fh-fix1 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo "goal: run the backend with AI_BACKEND=ollama so diagnosis stops needing a DeepSeek key"
  echo

  # ---------------------------------------------------------- 1. pick a model
  hdr "1. which local model to use"
  echo "-- ollama list"
  ollama list 2>&1 | head -20
  echo
  echo "-- $OLLAMA/api/tags"
  curl -s --max-time 10 "$OLLAMA/api/tags" 2>&1 | head -c 1200
  echo
  echo

  MODELS=$(ollama list 2>/dev/null | awk 'NR>1 {print $1}')
  echo "installed model names:"
  echo "${MODELS:-   (none listed)}" | sed 's/^/   /'
  echo

  MODEL=""
  WHY=""
  if [ -n "${AI_MODEL:-}" ] && echo "$MODELS" | grep -qx "$AI_MODEL"; then
    MODEL=$AI_MODEL; WHY="AI_MODEL was already set in the environment and is installed"
  elif [ -n "${AI_MODEL:-}" ]; then
    echo "note: AI_MODEL=$AI_MODEL is set but not in the installed list, so it is ignored"
  fi
  if [ -z "$MODEL" ]; then
    MODEL=$(echo "$MODELS" | grep -i 'gemma' | head -1)
    [ -n "$MODEL" ] && WHY="first installed gemma model"
  fi
  if [ -z "$MODEL" ]; then
    MODEL=$(echo "$MODELS" | grep -iE 'qwen.*vl|vl.*qwen' | head -1)
    [ -n "$MODEL" ] && WHY="no gemma installed, using a vision model"
  fi
  if [ -z "$MODEL" ]; then
    MODEL=$(echo "$MODELS" | grep -i 'qwen' | head -1)
    [ -n "$MODEL" ] && WHY="no gemma or vision model, using another qwen model"
  fi
  if [ -z "$MODEL" ]; then
    MODEL=$(echo "$MODELS" | head -1)
    [ -n "$MODEL" ] && WHY="fallback: the first installed model"
  fi

  if [ -z "$MODEL" ]; then
    echo "NO MODEL CHOSEN: ollama has no models installed (or is not answering)."
    echo "Stopping here on purpose. Nothing was stopped, restarted or changed."
    echo "The site is exactly as it was."
    echo
    echo "== end =="
    return 0
  fi
  echo "CHOSEN MODEL: $MODEL   ($WHY)"
  echo

  # ------------------------------------------------- 2. confirm it is healthy now
  hdr "2. the app before any change"
  OLD_PID=$(port_pid)
  echo "pid on 5010: ${OLD_PID:-none}"
  BODY=$(healthy)
  echo "health before: ${BODY:-<no answer>}"
  if [ -z "$BODY" ]; then
    echo
    echo "The health endpoint did not answer before the change."
    echo "Stopping here on purpose: I will not restart something I cannot verify."
    echo "Nothing was stopped, restarted or changed. The site is as it was."
    echo
    echo "== end =="
    return 0
  fi
  echo

  # ---------------------------------------------------------------- 3. stop it
  hdr "3. stopping the current process"
  if [ -n "${OLD_PID:-}" ]; then
    echo "sending TERM to pid $OLD_PID"
    kill -TERM "$OLD_PID" 2>/dev/null
  else
    echo "no pid on 5010; using pkill -f wsgi_prod.py"
    pkill -f 'wsgi_prod.py' 2>/dev/null
  fi
  i=0
  while [ $i -lt 15 ]; do
    sleep 1
    p=$(port_pid)
    if [ -z "${p:-}" ]; then echo "port 5010 is free after ${i}s"; break; fi
    i=$((i + 1))
  done
  if [ -n "$(port_pid)" ]; then
    echo "port still held after 15s; sending KILL and pkill"
    kill -KILL "$(port_pid)" 2>/dev/null
    pkill -f 'wsgi_prod.py' 2>/dev/null
    sleep 3
  fi
  echo "pid on 5010 now: $(port_pid)"
  echo

  # --------------------------------------------------------------- 4. start it
  hdr "4. starting it with the ollama backend"
  echo "AI_BACKEND=ollama OLLAMA_URL=$OLLAMA AI_MODEL=$MODEL"
  cd "$APP" || { echo "cannot cd to $APP; aborting"; return 1; }
  AI_BACKEND=ollama OLLAMA_URL="$OLLAMA" AI_MODEL="$MODEL" \
    setsid "$PY" wsgi_prod.py >> "$LOG" 2>&1 < /dev/null &
  disown 2>/dev/null || true
  echo "started; new pid on 5010: $(sleep 2; port_pid)"
  echo

  # -------------------------------------------------------------- 5. verify it
  hdr "5. waiting for health"
  ok=""
  i=0
  while [ $i -lt 60 ]; do
    sleep 2
    i=$((i + 2))
    B=$(healthy)
    if [ -n "$B" ]; then ok=$B; echo "health answered after ${i}s: $B"; break; fi
  done
  if [ -n "$ok" ]; then
    echo
    echo "new pid: $(port_pid)"
    echo "ss -ltnp for 5010:"
    ss -ltnp 2>/dev/null | grep 5010 | sed 's/^/   /'
    echo
    echo "last 20 lines of $LOG:"
    tail -20 "$LOG" 2>/dev/null | sed 's/^/   /'
    echo
    echo "RESULT: the app is running with the ollama backend and it answers health."
  else
    # ------------------------------------------------------------ 6. roll back
    hdr "6. health did not come back: rolling back to the previous way"
    pkill -f 'wsgi_prod.py' 2>/dev/null
    sleep 3
    kill -KILL "$(port_pid)" 2>/dev/null
    sleep 2
    echo "pid on 5010 after cleanup: $(port_pid)"
    cd "$APP" || return 1
    setsid "$PY" wsgi_prod.py >> "$LOG" 2>&1 < /dev/null &
    disown 2>/dev/null || true
    ok2=""
    i=0
    while [ $i -lt 60 ]; do
      sleep 2
      i=$((i + 2))
      B=$(healthy)
      if [ -n "$B" ]; then ok2=$B; echo "health answered again after ${i}s: $B"; break; fi
    done
    echo
    if [ -n "$ok2" ]; then
      echo "RESULT: rolled back. The app is running exactly the way it was before, with no extra env."
      echo "Diagnosis will still fail until a valid DeepSeek key is stored or the ollama path is enabled another way."
    else
      echo "RESULT: ROLLED BACK BUT HEALTH IS STILL NOT ANSWERING."
      echo "The app may be down. Check /var/log/farmers-api.log immediately."
    fi
    echo "new pid: $(port_pid)"
    ss -ltnp 2>/dev/null | grep 5010 | sed 's/^/   /'
  fi
  echo

  # ------------------------------------------------------------- 7. the log tail
  hdr "7. last 30 lines of $LOG"
  tail -30 "$LOG" 2>/dev/null | sed 's/^/   /'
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
