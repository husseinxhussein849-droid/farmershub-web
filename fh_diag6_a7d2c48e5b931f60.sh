#!/usr/bin/env bash
# fh-diag6-a7d2c48e5b931f60
# Read-only diagnostics, sixth pass: the create_diagnosis function, _fu_to_result,
# and wherever the raw exception is interpolated into an error response.
# Writes ONE report file. Restarts nothing, edits nothing, submits nothing. Safe to re-run.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=a7d2c48e5b931f60
OUT=/var/www/plant-disease/uploads/fh-diag6-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-diag6-$SUF.txt
APP=/home/hussein/plant-disease/backend/appn.py
BACKEND=/home/hussein/plant-disease/backend

hdr() { echo; echo "== $* =="; }

# print a function body: from the line of its def to the next top-level def or decorator
body() {
  f=$1; ln=$2; cap=${3:-300}
  end=$(awk -v s="$ln" 'NR>s && /^(@|def |async def |class )/ {print NR; exit}' "$f")
  [ -z "$end" ] && end=$(( ln + cap ))
  [ $(( end - ln )) -gt "$cap" ] && end=$(( ln + cap ))
  echo "   lines $ln..$end of $f"
  awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e {printf "   %5d: %s\n", NR, $0}' "$f"
  [ "$end" = "$(( ln + cap ))" ] && echo "   (capped at $cap lines; the function may continue past line $end)"
}

report() {
  echo "== fh-diag6 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  if [ -f "$APP" ]; then echo "file under test: $APP ($(wc -l < "$APP") lines)"; else echo "file under test: $APP (missing)"; fi
  echo

  # ------------------------------------------------- 1. create_diagnosis in full
  hdr "1. def create_diagnosis, in full"
  if [ -f "$APP" ]; then
    hits=$(grep -n 'def create_diagnosis' "$APP" 2>/dev/null)
    if [ -z "$hits" ]; then
      echo "   no 'def create_diagnosis' in $APP"
      echo "   closest candidates:"
      grep -rn --include='*.py' 'def .*diagnos' "$BACKEND" 2>/dev/null | head -10 | sed 's/^/     /'
    else
      echo "$hits" | sed 's/^/   /'
      for ln in $(echo "$hits" | cut -d: -f1 | head -3); do
        echo
        echo "-- function starting at line $ln"
        body "$APP" "$ln" 300
      done
    fi
  else
    echo "   $APP not found"
  fi
  echo

  # ------------------------------- 2. the error lines inside that function only
  hdr "2. error and exception lines inside create_diagnosis"
  if [ -f "$APP" ]; then
    for ln in $(grep -n 'def create_diagnosis' "$APP" 2>/dev/null | cut -d: -f1 | head -3); do
      end=$(awk -v s="$ln" 'NR>s && /^(@|def |async def |class )/ {print NR; exit}' "$APP")
      [ -z "$end" ] && end=$(( ln + 300 ))
      echo "-- inside lines $ln..$end"
      awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e {printf "%5d: %s\n", NR, $0}' "$APP" \
        | grep -iE 'except|raise|error\(|str\(e\)|repr\(e\)|f.\{e\}|f.\{.*exc|logger' \
        | head -80 | sed 's/^/   /'
      echo
    done
  fi
  echo

  # --------------------------------------------------------- 3. _fu_to_result
  hdr "3. _fu_to_result, and every attribute it touches on its second parameter"
  deff=$(grep -rn --include='*.py' 'def _fu_to_result' "$BACKEND" 2>/dev/null | head -1)
  if [ -n "$deff" ]; then
    f=${deff%%:*}; ln=${deff#*:}; ln=${ln%%:*}
    echo "   defined at: $deff"
    echo
    body "$f" "$ln" 300
    echo
    sig=$(sed -n "${ln}p" "$f")
    echo "   signature: $sig"
    p2=$(echo "$sig" | sed 's/^[^(]*(//; s/).*$//' | awk -F, '{print $2}' | sed 's/:.*//' | tr -d ' ')
    echo "   second parameter: ${p2:-not parsed}"
    if [ -n "${p2:-}" ]; then
      echo "   every '$p2.' attribute access in $f:"
      grep -n -F "$p2." "$f" 2>/dev/null | head -60 | sed 's/^/     /'
      echo
      echo "   every '$p2.' access inside the function body only:"
      end=$(awk -v s="$ln" 'NR>s && /^(@|def |async def |class )/ {print NR; exit}' "$f")
      [ -z "$end" ] && end=$(( ln + 300 ))
      awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e {printf "%5d: %s\n", NR, $0}' "$f" | grep -F "$p2." | head -60 | sed 's/^/     /'
    fi
    echo
    echo "   other callers of _fu_to_result:"
    grep -rn --include='*.py' '_fu_to_result' "$BACKEND" 2>/dev/null | head -20 | sed 's/^/     /'
  else
    echo "   no 'def _fu_to_result' under $BACKEND"
    echo "   files mentioning _fu_to_result:"
    grep -rln '_fu_to_result' "$BACKEND" 2>/dev/null | head -10 | sed 's/^/     /'
  fi
  echo

  # ------------------------------------- 4. error responses that interpolate
  hdr "4. error responses in appn.py that interpolate an exception"
  if [ -f "$APP" ]; then
    echo "-- 'return error(' hits (max 40)"
    grep -n 'return error(' "$APP" 2>/dev/null | head -40 | sed 's/^/   /'
    echo
    echo "-- 'error(f' hits (max 40)"
    grep -n 'error(f' "$APP" 2>/dev/null | head -40 | sed 's/^/   /'
    echo
    echo "-- any error call whose argument mentions e, exc or err (max 40)"
    grep -n -E '(return )?error\([^)]*(str\(e\)|\{e\}|\{exc\}|\{err\}|repr\(e\))' "$APP" 2>/dev/null | head -40 | sed 's/^/   /'
  else
    echo "   $APP not found"
  fi
  echo

  # ------------------------------------------------------ 5. where it is logged
  hdr "5. logs on disk"
  echo "-- /tmp/plant-restart.log"
  if [ -f /tmp/plant-restart.log ]; then
    echo "   size: $(stat -c '%s bytes, mtime %y' /tmp/plant-restart.log 2>/dev/null)"
    nl -ba /tmp/plant-restart.log 2>/dev/null | head -400 | sed 's/^/   /'
  else
    echo "   not present"
  fi
  echo
  echo "-- other log files"
  ls -la "$BACKEND"/*.log /var/log/plant*.log /home/hussein/plant-disease/*.log 2>/dev/null | sed 's/^/   /'
  for f in "$BACKEND"/*.log /var/log/plant*.log /home/hussein/plant-disease/*.log; do
    [ -f "$f" ] || continue
    echo
    echo "-- tail of $f ($(stat -c '%s bytes' "$f" 2>/dev/null))"
    tail -100 "$f" 2>/dev/null | sed 's/^/   /'
    n=$(grep -n 'Traceback (most recent call last)' "$f" 2>/dev/null | tail -1 | cut -d: -f1)
    if [ -n "$n" ]; then
      s=$(( n > 20 ? n - 20 : 1 )); e=$(( n + 40 ))
      echo "   last traceback, lines $s..$e:"
      sed -n "${s},${e}p" "$f" | head -120 | sed 's/^/     /'
    fi
  done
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
  echo "could not write $OUT (permissions?) - the output above is all that was collected"
fi
exit 0
