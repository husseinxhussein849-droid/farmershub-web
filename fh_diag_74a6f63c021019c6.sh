#!/usr/bin/env bash
# fh-diag-74a6f63c021019c6
# Read-only diagnostics for the Farmers Hub diagnosis endpoint.
# Reads logs and code, writes ONE report file, changes nothing else. Safe to re-run.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

OUT=/var/www/plant-disease/uploads/fh-diag-74a6f63c021019c6.txt
PUB=https://api.altaharer.tech/uploads/fh-diag-74a6f63c021019c6.txt
LOG_MAIN=/var/log/farmers-api.log

report() {
  echo "== fh-diag $(date -Is) host=$(hostname) user=$(id -un) =="
  echo

  echo "== 1. backend processes =="
  ps -eo pid,ppid,user,etime,args 2>/dev/null \
    | grep -Ei 'uvicorn|gunicorn|hypercorn|farmers|main:app|plant.?disease|fastapi' \
    | grep -v grep
  echo

  echo "== listening ports =="
  if command -v ss >/dev/null 2>&1; then ss -ltnp 2>/dev/null | head -40; else netstat -ltnp 2>/dev/null | head -40; fi
  echo

  pids=$(ps -eo pid,args 2>/dev/null | grep -Ei 'uvicorn|gunicorn|hypercorn|main:app|plant.?disease' | grep -v grep | awk '{print $1}' | sort -u)

  echo "== 2. where the backend writes its output =="
  for p in $pids; do
    echo "-- pid $p"
    echo "   cmdline: $(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)"
    echo "   cwd:     $(readlink -f /proc/$p/cwd 2>/dev/null)"
    for fd in 1 2; do
      t=$(readlink -f /proc/$p/fd/$fd 2>/dev/null)
      [ -n "$t" ] && echo "   fd$fd:    $t $( [ -f "$t" ] && stat -c '(size=%s mtime=%y)' "$t" 2>/dev/null )"
    done
    echo "   env keys: $(tr '\0' '\n' < /proc/$p/environ 2>/dev/null | cut -d= -f1 | sort -u | tr '\n' ' ')"
  done
  echo

  echo "== log files considered =="
  echo "   $LOG_MAIN $( [ -e "$LOG_MAIN" ] && stat -c '(size=%s mtime=%y)' "$LOG_MAIN" 2>/dev/null || echo '(missing)' )"
  for f in /var/log/farmers*.log /var/log/uvicorn*.log /var/log/gunicorn*.log /var/log/plant*.log; do
    [ -e "$f" ] && echo "   $f $(stat -c '(size=%s mtime=%y)' "$f" 2>/dev/null)"
  done
  echo

  # pick the log: the known one first, then the newest readable candidate, then a process fd target
  LOG=""
  if [ -r "$LOG_MAIN" ]; then
    LOG=$LOG_MAIN
  else
    for f in $(ls -t /var/log/farmers*.log /var/log/uvicorn*.log /var/log/gunicorn*.log /var/log/plant*.log 2>/dev/null); do
      [ -r "$f" ] && LOG=$f && break
    done
  fi
  if [ -z "$LOG" ]; then
    for p in $pids; do
      for fd in 1 2; do
        t=$(readlink -f /proc/$p/fd/$fd 2>/dev/null)
        [ -n "$t" ] && [ -f "$t" ] && [ -r "$t" ] && LOG=$t && break 2
      done
    done
  fi

  if [ -z "$LOG" ]; then
    echo "== 3. TRACEBACK =="
    echo "no readable log found. Looked at: $LOG_MAIN, /var/log/farmers*.log, /var/log/uvicorn*.log,"
    echo "/var/log/gunicorn*.log, /var/log/plant*.log, and fd 1/2 of every backend pid listed above."
    echo
  else
    echo "== 3. TRACEBACK (log: $LOG) =="
    n=$(grep -n 'Traceback (most recent call last)' "$LOG" 2>/dev/null | tail -1 | cut -d: -f1)
    if [ -n "$n" ]; then
      s=$(( n > 6 ? n - 6 : 1 ))
      echo "-- last traceback starts at line $n; showing lines $s..$(( n + 90 )) --"
      sed -n "${s},$(( n + 90 ))p" "$LOG"
    else
      echo "no 'Traceback (most recent call last)' anywhere in $LOG"
    fi
    echo
    echo "== lines mentioning Namespace (last 20) =="
    grep -n -i 'namespace' "$LOG" 2>/dev/null | tail -20
    echo
    echo "== lines mentioning diagnosis (last 30) =="
    grep -n -iE 'diagnos|تشخيص' "$LOG" 2>/dev/null | tail -30
    echo
  fi

  CODE=""
  for p in $pids; do
    c=$(readlink -f /proc/$p/cwd 2>/dev/null)
    if [ -n "$c" ] && [ -d "$c" ]; then CODE=$c; break; fi
  done
  if [ -z "$CODE" ] && [ -d /var/www/plant-disease ]; then CODE=/var/www/plant-disease; fi

  echo "== 4. diagnosis route in the code (root: ${CODE:-none found}) =="
  if [ -z "$CODE" ]; then
    echo "no code root found"
  else
    files=$(grep -rl --include='*.py' -iE 'diagnos' "$CODE" 2>/dev/null | head -15)
    echo "python files mentioning diagnosis:"
    echo "$files" | sed 's/^/   /'
    echo
    for f in $files; do
      ln=$(grep -n -E '^[[:space:]]*@[A-Za-z_]+\.(post|get|put|api_route|route)\(.*diagnos' "$f" 2>/dev/null | head -1 | cut -d: -f1)
      echo "-- $f"
      if [ -n "$ln" ]; then
        echo "   decorator at line $ln:"
        sed -n "${ln}p" "$f" | sed 's/^/     /'
        echo "   handler from line $ln:"
        awk -v s="$ln" 'NR>=s {print "     " NR": " $0} NR>s && /^[[:space:]]*(@|def |class |async def )/ {exit}' "$f" | head -160
      else
        echo "   (no diagnosis decorator matched; first 60 lines of matching functions:)"
        grep -n -iE 'diagnos' "$f" | head -20 | sed 's/^/     /'
      fi
      echo "   namespace/config/settings lines in $f:"
      grep -n -iE 'namespace|config|settings|getenv|environ' "$f" 2>/dev/null | head -40 | sed 's/^/     /'
      echo
    done
  fi

  echo "== end =="
}

mkdir -p "$(dirname "$OUT")" 2>/dev/null || true
{ report ; } 2>&1 | tee "$OUT"
rc=${PIPESTATUS[0]}
chmod 644 "$OUT" 2>/dev/null || true
echo
if [ -s "$OUT" ]; then
  echo "report written: $OUT ($(wc -c < "$OUT") bytes)"
  echo "read it over https at: $PUB"
else
  echo "could not write $OUT (permissions?) - the output above is all that was collected"
fi
exit 0
