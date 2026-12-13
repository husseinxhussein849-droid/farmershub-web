#!/usr/bin/env bash
# fh-diag2-3f9b27c4d1e05a68
# Read-only diagnostics for the Farmers Hub diagnosis endpoint, second pass.
# Reads journald and the code on disk, writes ONE report file, removes the previous
# report file. Restarts nothing, edits nothing, submits nothing. Safe to re-run.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=3f9b27c4d1e05a68
OUT=/var/www/plant-disease/uploads/fh-diag2-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-diag2-$SUF.txt
OLD=/var/www/plant-disease/uploads/fh-diag-74a6f63c021019c6.txt
CODE=/home/hussein/Ai_API
TMP=$(mktemp /tmp/fh-diag2-$SUF.XXXXXX) 2>/dev/null || TMP=/tmp/fh-diag2-$SUF.tmp
trap 'rm -f "$TMP"' EXIT

hdr() { echo; echo "== $* =="; }

report() {
  echo "== fh-diag2 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo "code root: $CODE"
  echo "report:    $OUT"
  echo

  # ---------------------------------------------------------------- 1. the unit
  hdr "1. the systemd unit that runs uvicorn gateway:app"

  GWPID=$(pgrep -f 'uvicorn[[:space:]]+gateway:app' 2>/dev/null | head -1)
  if [ -z "${GWPID:-}" ]; then
    GWPID=$(pgrep -f 'gateway:app' 2>/dev/null | head -1)
  fi
  echo "gateway pid: ${GWPID:-not found}"
  if [ -n "${GWPID:-}" ]; then
    echo "cmdline: $(tr '\0' ' ' < /proc/$GWPID/cmdline 2>/dev/null)"
    echo "cwd:     $(readlink -f /proc/$GWPID/cwd 2>/dev/null)"
    echo "cgroup:  $(cat /proc/$GWPID/cgroup 2>/dev/null | tr '\n' ' ')"
    echo "started: $(ps -o lstart= -p "$GWPID" 2>/dev/null)"
  fi
  echo

  UNIT=""
  # from the process cgroup: .../system.slice/<unit>.service
  if [ -n "${GWPID:-}" ]; then
    UNIT=$(sed -n 's#.*/\([A-Za-z0-9_.@-]*\.service\).*#\1#p' /proc/$GWPID/cgroup 2>/dev/null | head -1)
  fi
  # from the unit files themselves
  echo "-- unit files whose ExecStart mentions gateway:app"
  for d in /etc/systemd/system /run/systemd/system /lib/systemd/system /usr/lib/systemd/system; do
    [ -d "$d" ] || continue
    grep -l 'gateway:app' "$d"/*.service 2>/dev/null | while read -r f; do
      echo "   $f"
      grep -n -E '^(ExecStart|WorkingDirectory|User|StandardOutput|StandardError|Environment)=' "$f" 2>/dev/null | sed 's/^/     /'
    done
  done
  echo

  echo "-- candidate units from systemctl"
  systemctl list-units --type=service --all --no-pager --no-legend 2>/dev/null \
    | awk '{print $1}' | grep -Ei 'farmer|gateway|api|uvicorn|plant|diag' | head -20 | sed 's/^/   /'
  echo

  if [ -z "$UNIT" ]; then
    UNIT=$(grep -l 'gateway:app' /etc/systemd/system/*.service /run/systemd/system/*.service /lib/systemd/system/*.service /usr/lib/systemd/system/*.service 2>/dev/null | head -1 | xargs -r basename 2>/dev/null)
  fi
  echo "UNIT SELECTED: ${UNIT:-none found}"
  echo

  # ---------------------------------------------------------- 2. the journal
  hdr "2. journald for ${UNIT:-the unit}"
  if [ -z "$UNIT" ]; then
    echo "no unit found, so no journal was read."
    echo "falling back to the process's own recent output, if any:"
    if [ -n "${GWPID:-}" ]; then
      for fd in 1 2; do
        t=$(readlink -f /proc/$GWPID/fd/$fd 2>/dev/null)
        echo "   fd$fd -> ${t:-?}"
      done
    fi
  else
    journalctl -u "$UNIT" --since "48 hours ago" --no-pager > "$TMP" 2>&1
    lines=$(wc -l < "$TMP" 2>/dev/null || echo 0)
    echo "journal lines in the last 48 hours: $lines"
    if [ "$lines" = "0" ]; then
      echo "(journalctl returned nothing: the unit may log elsewhere, or the journal may be rotated)"
      journalctl -u "$UNIT" --no-pager -n 60 2>&1 | sed 's/^/   /'
      echo
    fi

    n=$(grep -n 'Traceback (most recent call last)' "$TMP" 2>/dev/null | tail -1 | cut -d: -f1)
    echo
    echo "-- last traceback"
    if [ -n "$n" ]; then
      s=$(( n > 40 ? n - 40 : 1 ))
      e=$(( n + 40 ))
      echo "   starts at journal line $n; showing $s..$e (40 lines either side, capped at 200)"
      sed -n "${s},${e}p" "$TMP" | head -200
    else
      echo "   no 'Traceback (most recent call last)' in the journal for this unit."
      echo "   last 60 lines instead:"
      tail -60 "$TMP" | sed 's/^/   /'
    fi
    echo

    echo "-- every line matching -i namespace, 10 lines of context, capped at 200"
    hits=$(grep -c -i 'namespace' "$TMP" 2>/dev/null || echo 0)
    echo "   matches: $hits"
    if [ "${hits:-0}" != "0" ]; then
      grep -n -i -B10 -A10 'namespace' "$TMP" 2>/dev/null | head -200
    fi
    echo

    echo "-- last 30 lines matching -iE 'diagnos|error|exception'"
    grep -n -iE 'diagnos|error|exception|500' "$TMP" 2>/dev/null | tail -30
    echo
  fi

  # ------------------------------------------------------ 3. Namespace in code
  hdr "3. 'Namespace' in the source under $CODE"
  if [ -d "$CODE" ]; then
    echo "hits (max 40):"
    grep -rn --include='*.py' 'Namespace' "$CODE" \
      --exclude-dir=venv --exclude-dir=.venv --exclude-dir=__pycache__ --exclude-dir=archive \
      --exclude-dir=site-packages --exclude-dir=node_modules 2>/dev/null | head -40 | sed 's/^/   /'
    echo
    echo "case-insensitive variant (max 20):"
    grep -rni --include='*.py' 'namespace' "$CODE" \
      --exclude-dir=venv --exclude-dir=.venv --exclude-dir=__pycache__ --exclude-dir=archive \
      --exclude-dir=site-packages --exclude-dir=node_modules 2>/dev/null | head -20 | sed 's/^/   /'
  else
    echo "$CODE is not a directory"
  fi
  echo

  # --------------------------------------------------- 4. the gateway routes
  hdr "4. the gateway app and its diagnosis routes"
  if [ -d "$CODE" ]; then
    echo "-- files defining a FastAPI/Starlette app or router"
    grep -rl --include='*.py' -E 'FastAPI\(|Starlette\(|APIRouter\(' "$CODE" \
      --exclude-dir=venv --exclude-dir=.venv --exclude-dir=__pycache__ --exclude-dir=archive 2>/dev/null \
      | head -10 | sed 's/^/   /'
    echo
    for f in $(ls "$CODE"/gateway*.py 2>/dev/null) $(grep -rl --include='*.py' -E 'FastAPI\(|APIRouter\(' "$CODE" --exclude-dir=venv --exclude-dir=.venv --exclude-dir=__pycache__ --exclude-dir=archive 2>/dev/null | head -6); do
      [ -f "$f" ] || continue
      echo "-- $f ($(wc -l < "$f") lines)"
      echo "   route decorators in this file:"
      grep -n -E '^[[:space:]]*@[A-Za-z_][A-Za-z0-9_]*\.(post|get|put|delete|patch|api_route|route)\(' "$f" 2>/dev/null | head -60 | sed 's/^/     /'
      echo
      for ln in $(grep -n -E '^[[:space:]]*@[A-Za-z_][A-Za-z0-9_]*\.(post|get|put|delete|patch|api_route|route)\(.*(diagnos|predict|analy|image|upload)' "$f" 2>/dev/null | cut -d: -f1); do
        echo "   === handler at $f:$ln"
        sed -n "${ln}p" "$f" | sed 's/^/     decorator: /'
        end=$(awk -v s="$ln" 'NR>s && /^[[:space:]]*(@[A-Za-z_]|def |async def |class )/ {print NR; exit}' "$f")
        [ -z "$end" ] && end=$(( ln + 120 ))
        [ $(( end - ln )) -gt 120 ] && end=$(( ln + 120 ))
        echo "     lines $ln..$end:"
        awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e {printf "     %d: %s\n", NR, $0}' "$f"
        echo "     auth / dependency lines inside that block:"
        awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e' "$f" | grep -n -iE 'Depends|current_user|get_current|token|auth|require|permission|credit' | head -20 | sed 's/^/       /'
        echo
      done
    done
  else
    echo "$CODE is not a directory"
  fi
  echo

  # ------------------------------------------------------------ 5. old report
  hdr "5. removing the previous report"
  if [ -e "$OLD" ]; then
    rm -f "$OLD" 2>/dev/null
    if [ -e "$OLD" ]; then echo "could NOT remove $OLD"; else echo "removed $OLD"; fi
  else
    echo "$OLD was not there (already removed or never written)"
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
  echo "could not write $OUT (permissions?) - the output above is all that was collected"
fi
exit 0
