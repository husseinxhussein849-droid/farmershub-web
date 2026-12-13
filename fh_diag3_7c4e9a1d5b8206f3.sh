#!/usr/bin/env bash
# fh-diag3-7c4e9a1d5b8206f3
# Read-only diagnostics, third pass: find the service behind the proxy that emits
# the Arabic diagnosis error. Reads code and journald, writes ONE report file.
# Restarts nothing, edits nothing, submits nothing. Safe to re-run.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=7c4e9a1d5b8206f3
OUT=/var/www/plant-disease/uploads/fh-diag3-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-diag3-$SUF.txt
GATEWAY=/home/hussein/Ai_API/gateway.py
ROOTS="/home/hussein/Ai_API /home/hussein/plant-disease"
UNITS="followup-api.service plant-api.service plant-agent.service ai-gateway.service"
EXC="--exclude-dir=venv --exclude-dir=.venv --exclude-dir=__pycache__ --exclude-dir=node_modules --exclude-dir=site-packages --exclude-dir=archive"

hdr() { echo; echo "== $* =="; }

unitfile() {
  for d in /etc/systemd/system /run/systemd/system /lib/systemd/system /usr/lib/systemd/system; do
    [ -f "$d/$1" ] && { echo "$d/$1"; return 0; }
  done
  return 1
}

ports_for_pid() {
  pid=$1
  [ -n "$pid" ] || return 0
  if command -v ss >/dev/null 2>&1; then
    ss -ltnp 2>/dev/null | grep -F "pid=$pid," | awk '{print "       listening: " $4}'
  fi
}

report() {
  echo "== fh-diag3 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo

  # --------------------------------------------------------- 1. the proxy file
  hdr "1. the whole proxy: $GATEWAY"
  if [ -f "$GATEWAY" ]; then
    echo "lines: $(wc -l < "$GATEWAY")"
    echo
    nl -ba "$GATEWAY" 2>/dev/null || awk '{printf "%6d\t%s\n", NR, $0}' "$GATEWAY"
  else
    echo "$GATEWAY not found"
    echo "python files under /home/hussein/Ai_API that mention api_route or proxy:"
    grep -rn --include='*.py' -E 'api_route|proxy|httpx|requests\.' /home/hussein/Ai_API $EXC 2>/dev/null | head -30
  fi
  echo

  # ------------------------------------------------- 2. the three backend units
  hdr "2. the backend units: ExecStart, WorkingDirectory, Environment, ports"
  for u in $UNITS; do
    echo "-- $u"
    f=$(unitfile "$u")
    if [ -n "${f:-}" ]; then
      echo "   file: $f"
      grep -n -E '^(ExecStart|WorkingDirectory|Environment|EnvironmentFile|User|StandardOutput|StandardError)=' "$f" 2>/dev/null | sed 's/^/     /'
    else
      echo "   no unit file found in /etc/systemd/system, /run/systemd/system, /lib/systemd/system"
    fi
    if command -v systemctl >/dev/null 2>&1; then
      echo "   systemctl show:"
      systemctl show -p MainPID -p ExecStart -p WorkingDirectory -p Environment --no-pager "$u" 2>/dev/null | sed 's/^/     /'
      mp=$(systemctl show -p MainPID --value "$u" 2>/dev/null)
      echo "   MainPID: ${mp:-?}"
      ports_for_pid "${mp:-}"
    fi
    echo
  done
  echo "-- every listening TCP port with its process, for cross-checking"
  if command -v ss >/dev/null 2>&1; then ss -ltnp 2>/dev/null | head -40; else netstat -ltnp 2>/dev/null | head -40; fi
  echo

  # --------------------------------------------- 3. who prints the Arabic error
  hdr "3. which service emits the Arabic diagnosis error"
  echo "searching for the literal string 'تعذر تشخيص الصور' and the fragment 'تشخيص الصور'"
  echo "roots: $ROOTS"
  echo
  hits=0
  for root in $ROOTS; do
    [ -d "$root" ] || { echo "-- $root: not a directory"; continue; }
    echo "-- $root"
    rhits=0
    for pat in 'تعذر تشخيص الصور' 'تشخيص الصور' 'تعذر إرسال البلاغ'; do
      found=$(grep -rn --include='*.py' --include='*.json' --include='*.yaml' --include='*.yml' --include='*.dart' --include='*.js' -F "$pat" "$root" $EXC 2>/dev/null | head -10)
      if [ -n "$found" ]; then
        echo "   pattern: $pat"
        echo "$found" | sed 's/^/     /'
        rhits=$((rhits + 1))
        hits=$((hits + 1))
      fi
    done
    [ "$rhits" = "0" ] && echo "   no hit under $root"
    echo
  done
  echo "   pattern groups found in total: $hits"

  echo "-- 40 lines of code around each hit (with the nearest route decorator above it)"
  for root in $ROOTS; do
    [ -d "$root" ] || continue
    for hit in $(grep -rn --include='*.py' -F 'تشخيص الصور' "$root" $EXC 2>/dev/null | cut -d: -f1,2 | head -10); do
      f=${hit%%:*}; ln=${hit##*:}
      [ -f "$f" ] || continue
      echo "   === $f:$ln"
      dec=$(awk -v s="$ln" 'NR<=s && /^[[:space:]]*@[A-Za-z_][A-Za-z0-9_]*\.(post|get|put|delete|patch|api_route|route)\(/ {d=NR": "$0} END{if (d!="") print d}' "$f")
      [ -n "$dec" ] && echo "     nearest decorator above: $dec"
      s=$(( ln > 10 ? ln - 10 : 1 )); e=$(( ln + 30 ))
      awk -v s="$s" -v e="$e" 'NR>=s && NR<=e {printf "     %d: %s\n", NR, $0}' "$f"
      echo
    done
  done
  echo

  # -------------------------------------------------- 4. Namespace in plant-disease
  hdr "4. 'Namespace' in /home/hussein/plant-disease (40 hits, 3 lines of context)"
  if [ -d /home/hussein/plant-disease ]; then
    grep -rn -i --include='*.py' -C3 'namespace' /home/hussein/plant-disease $EXC 2>/dev/null | head -200
    echo
    echo "   total matching lines: $(grep -rn -i --include='*.py' 'namespace' /home/hussein/plant-disease $EXC 2>/dev/null | wc -l)"
  else
    echo "/home/hussein/plant-disease is not a directory"
  fi
  echo

  # ------------------------------------------------------------- 5. the journals
  hdr "5. journals, last 48 hours, per unit"
  if ! command -v journalctl >/dev/null 2>&1; then
    echo "journalctl not available"
  else
    for u in $UNITS; do
      echo "-- $u"
      J=/tmp/fh-j3-$SUF-${u%%.service}.log
      journalctl -u "$u" --since "48 hours ago" --no-pager > "$J" 2>&1
      n=$(wc -l < "$J" 2>/dev/null || echo 0)
      echo "   journal lines: $n"
      tb=$(grep -n 'Traceback (most recent call last)' "$J" 2>/dev/null | tail -1 | cut -d: -f1)
      if [ -n "$tb" ]; then
        s=$(( tb > 40 ? tb - 40 : 1 )); e=$(( tb + 40 ))
        echo "   last traceback at line $tb; showing $s..$e (capped 200)"
        sed -n "${s},${e}p" "$J" | head -200 | sed 's/^/     /'
      else
        echo "   no traceback in the last 48 hours"
        echo "   last 15 lines:"
        tail -15 "$J" 2>/dev/null | sed 's/^/     /'
      fi
      nh=$(grep -c -i 'namespace' "$J" 2>/dev/null); nh=${nh:-0}
      echo "   lines matching -i namespace: $nh"
      if [ "${nh:-0}" != "0" ]; then
        grep -n -i -B10 -A10 'namespace' "$J" 2>/dev/null | head -200 | sed 's/^/     /'
      fi
      rm -f "$J" 2>/dev/null
      echo
    done
  fi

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
