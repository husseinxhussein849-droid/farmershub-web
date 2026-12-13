#!/usr/bin/env bash
# fh-diag4-2b6f5d8c41a937e0
# Read-only diagnostics, fourth pass: follow the proxy upstream to the service that
# actually runs the diagnosis, then read its journal, its code and its venv.
# Writes ONE report file. Restarts nothing, edits nothing, submits nothing. Safe to re-run.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=2b6f5d8c41a937e0
OUT=/var/www/plant-disease/uploads/fh-diag4-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-diag4-$SUF.txt
GATEWAY=/home/hussein/Ai_API/gateway.py
ALT_GATEWAY=/home/hussein/Ai_API/app.py
EXC="--exclude-dir=__pycache__ --exclude-dir=node_modules --exclude-dir=.git"

hdr() { echo; echo "== $* =="; }
unitfile() { for d in /etc/systemd/system /run/systemd/system /lib/systemd/system /usr/lib/systemd/system; do [ -f "$d/$1" ] && { echo "$d/$1"; return 0; }; done; return 1; }

report() {
  echo "== fh-diag4 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo

  # ------------------------------------------------------------- 1. the proxy
  hdr "1. the proxy and where it forwards"
  GW=""
  for f in "$GATEWAY" "$ALT_GATEWAY"; do [ -f "$f" ] && { GW=$f; break; }; done
  if [ -z "$GW" ]; then
    echo "no gateway file at $GATEWAY or $ALT_GATEWAY"
    GW=$(grep -rl --include='*.py' -E 'api_route|uvicorn' /home/hussein/Ai_API $EXC 2>/dev/null | head -1)
    echo "using ${GW:-nothing}"
  fi
  if [ -n "$GW" ] && [ -f "$GW" ]; then
    echo "file: $GW ($(wc -l < "$GW") lines)"
    echo
    nl -ba "$GW" 2>/dev/null || awk '{printf "%6d\t%s\n", NR, $0}' "$GW"
    echo
    echo "-- every URL-looking string in it"
    grep -n -oE 'https?://[A-Za-z0-9_.:-]+' "$GW" 2>/dev/null | sort -u | head -20 | sed 's/^/   /'
  fi
  echo

  # candidate upstreams
  UP=""
  if [ -n "${GW:-}" ] && [ -f "$GW" ]; then
    UP=$(grep -oE '(127\.0\.0\.1|localhost|0\.0\.0\.0|\[::1\]):[0-9]{2,5}' "$GW" 2>/dev/null | head -1)
  fi
  if [ -z "$UP" ]; then
    for cand in $(grep -ohE 'https?://[A-Za-z0-9_.:-]+' "$GW" 2>/dev/null | head -20); do
      h=${cand#*://}; case "$h" in *:[0-9]*) UP=$h; break;; esac
    done
  fi
  PORT=""
  [ -n "$UP" ] && PORT=${UP##*:}
  if [ -n "$UP" ]; then
    ln=$(grep -n -F "$UP" "$GW" 2>/dev/null | head -1 | cut -d: -f1)
    echo "UPSTREAM: $UP (from ${GW}${ln:+, line $ln})"
  else
    echo "UPSTREAM: not found in the proxy source; falling back to the listening table below"
  fi
  echo

  # ------------------------------------------- 2. upstream -> port -> pid -> unit
  hdr "2. which process and unit is behind that upstream"
  echo "-- listening TCP ports (process names included)"
  if command -v ss >/dev/null 2>&1; then ss -ltnp 2>/dev/null | head -40; else netstat -ltnp 2>/dev/null | head -40; fi
  echo
  UPID=""
  if [ -n "$PORT" ]; then
    UPID=$(ss -ltnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" {print}' | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)
  fi
  if [ -z "$UPID" ]; then
    echo "could not match port ${PORT:-?} to a pid; trying the service names directly"
    for u in plant-api.service followup-api.service plant-agent.service ai-gateway.service; do
      p=$(systemctl show -p MainPID --value "$u" 2>/dev/null)
      echo "   $u MainPID=${p:-?}"
    done
  fi
  echo "upstream pid: ${UPID:-unknown}"
  UNIT=""
  if [ -n "$UPID" ]; then
    echo "   cmdline: $(tr '\0' ' ' < /proc/$UPID/cmdline 2>/dev/null)"
    echo "   cwd:     $(readlink -f /proc/$UPID/cwd 2>/dev/null)"
    echo "   user:    $(ps -o user= -p "$UPID" 2>/dev/null)"
    echo "   cgroup:  $(tr '\n' ' ' < /proc/$UPID/cgroup 2>/dev/null)"
    UNIT=$(sed -n 's#.*/\([A-Za-z0-9_.@-]*\.service\).*#\1#p' /proc/$UPID/cgroup 2>/dev/null | head -1)
  fi
  echo "upstream unit: ${UNIT:-unknown}"
  echo
  if [ -n "$UNIT" ]; then
    f=$(unitfile "$UNIT")
    echo "-- unit file: ${f:-not found}"
    [ -n "${f:-}" ] && grep -n -E '^(ExecStart|WorkingDirectory|Environment|EnvironmentFile|User|Group|StandardOutput|StandardError|Restart)=' "$f" 2>/dev/null | sed 's/^/     /'
    echo "-- systemctl show"
    systemctl show -p MainPID -p ExecStart -p WorkingDirectory -p Environment -p User --no-pager "$UNIT" 2>/dev/null | sed 's/^/     /'
  fi
  WD=""
  [ -n "$UPID" ] && WD=$(readlink -f /proc/$UPID/cwd 2>/dev/null)
  if [ -z "$WD" ] && [ -n "$UNIT" ]; then WD=$(systemctl show -p WorkingDirectory --value "$UNIT" 2>/dev/null); fi
  echo "upstream WorkingDirectory: ${WD:-unknown}"
  echo

  # --------------------------------------------------------- 3. its journal
  hdr "3. journal for ${UNIT:-the upstream unit}, last 72 hours"
  if [ -z "$UNIT" ]; then
    echo "no upstream unit resolved, so no journal was read."
  elif ! command -v journalctl >/dev/null 2>&1; then
    echo "journalctl not available"
  else
    J=/tmp/fh-j4-$SUF.log
    journalctl -u "$UNIT" --since "72 hours ago" --no-pager > "$J" 2>&1
    echo "journal lines: $(wc -l < "$J" 2>/dev/null || echo 0)"
    tb=$(grep -n 'Traceback (most recent call last)' "$J" 2>/dev/null | tail -1 | cut -d: -f1)
    echo
    echo "-- last traceback"
    if [ -n "$tb" ]; then
      s=$(( tb > 60 ? tb - 60 : 1 )); e=$(( tb + 60 ))
      echo "   at line $tb; showing $s..$e (capped 250)"
      sed -n "${s},${e}p" "$J" | head -250 | sed 's/^/     /'
    else
      echo "   no traceback in the last 72 hours for this unit"
      echo "   last 20 lines:"
      tail -20 "$J" | sed 's/^/     /'
    fi
    echo
    nh=$(grep -c -i 'namespace' "$J" 2>/dev/null); nh=${nh:-0}
    echo "-- lines matching -i namespace: $nh"
    if [ "$nh" != "0" ]; then
      grep -n -i -B15 -A15 'namespace' "$J" 2>/dev/null | head -250 | sed 's/^/     /'
    fi
    echo
    echo "-- last 40 lines mentioning diagnos, error, exception, timeout, 500 or 504"
    grep -n -iE 'diagnos|error|exception|timeout| 500 | 504 |status_code=5' "$J" 2>/dev/null | tail -40 | sed 's/^/     /'
    rm -f "$J" 2>/dev/null
  fi
  echo

  # ------------------------------------------------- 4. namespace in venv/code
  hdr "4. 'namespace' inside the upstream venv and source tree"
  if [ -n "${WD:-}" ] && [ -d "$WD" ]; then
    for v in $(ls -d "$WD"/venv "$WD"/.venv "$WD"/env "$WD"/../venv "$WD"/../.venv 2>/dev/null); do
      sp="$v/lib"
      echo "-- venv: $v"
      tot=$(grep -rn -i --include='*.py' 'namespace' "$sp" 2>/dev/null | wc -l)
      echo "   total .py lines mentioning namespace under $sp: $tot"
      if [ "${tot:-0}" != "0" ]; then
        echo "   filtered to class names, raises and error strings (max 60, 2 lines of context):"
        grep -rn -i --include='*.py' 'namespace' "$sp" 2>/dev/null \
          | grep -E 'class |raise |Error|Exception|error|"|'"'" | head -60 \
          | while IFS=: read -r f l rest; do
              echo "     === $f:$l"
              s=$(( l > 2 ? l - 2 : 1 )); e=$(( l + 2 ))
              awk -v s="$s" -v e="$e" 'NR>=s && NR<=e {printf "       %d: %s\n", NR, $0}' "$f" 2>/dev/null
            done
      fi
      echo
    done
    echo "-- source tree: $WD"
    tot2=$(grep -rn -i --include='*.py' 'namespace' "$WD" $EXC --exclude-dir=venv --exclude-dir=.venv 2>/dev/null | wc -l)
    echo "   total .py lines mentioning namespace: $tot2"
    if [ "${tot2:-0}" != "0" ]; then
      grep -rn -i --include='*.py' 'namespace' "$WD" $EXC --exclude-dir=venv --exclude-dir=.venv 2>/dev/null | head -60 | sed 's/^/     /'
    fi
  else
    echo "no WorkingDirectory resolved for the upstream, so nothing was grepped here"
  fi
  echo

  # ----------------------------------------------- 5. the Arabic strings, wide
  hdr "5. the Arabic diagnosis strings across both roots, venvs included"
  ROOTS="/home/hussein/Ai_API /home/hussein/plant-disease"
  [ -n "${WD:-}" ] && ROOTS="$ROOTS $WD"
  for root in $ROOTS; do
    [ -d "$root" ] || { echo "-- $root: not a directory"; continue; }
    for pat in 'تعذر تشخيص الصور' 'تشخيص الصور'; do
      n=$(grep -rn -F "$pat" "$root" --include='*.py' --include='*.json' --include='*.dart' --include='*.js' $EXC 2>/dev/null | head -20)
      if [ -n "$n" ]; then echo "-- $root :: $pat"; echo "$n" | sed 's/^/     /'; fi
    done
  done
  echo "   (an empty section here means the text is not on disk in either root)"
  echo

  # -------------------------------------------- 6. the diagnosis handler itself
  hdr "6. the diagnosis route handler in whichever service owns it"
  for root in $ROOTS; do
    [ -d "$root" ] || continue
    for hit in $(grep -rn --include='*.py' -E '^[[:space:]]*@[A-Za-z_][A-Za-z0-9_]*\.(post|get|put|delete|patch|api_route|route)\(.*(diagnos|predict|analy|image)' "$root" $EXC 2>/dev/null | cut -d: -f1,2 | head -6); do
      f=${hit%%:*}; ln=${hit##*:}
      [ -f "$f" ] || continue
      echo "   === $f:$ln"
      sed -n "${ln}p" "$f" | sed 's/^/     decorator: /'
      end=$(awk -v s="$ln" 'NR>s && /^[[:space:]]*(@[A-Za-z_]|def |async def |class )/ {print NR; exit}' "$f")
      [ -z "$end" ] && end=$(( ln + 150 ))
      [ $(( end - ln )) -gt 150 ] && end=$(( ln + 150 ))
      echo "     body, lines $ln..$end:"
      awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e {printf "     %d: %s\n", NR, $0}' "$f"
      echo "     lines mentioning except, raise, error, timeout or another host:"
      awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e' "$f" | grep -n -iE 'except|raise|error|timeout|https?://|requests\.|httpx|socket|connect' | head -25 | sed 's/^/       /'
      echo
    done
  done
  echo "   (if this is empty, the route lives in a file whose decorator does not match; section 4 lists the files)"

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
