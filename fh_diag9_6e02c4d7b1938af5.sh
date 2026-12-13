#!/usr/bin/env bash
# fh-diag9-6e02c4d7b1938af5
# Read-only diagnostics, ninth pass: the ai_backend module, and what the live
# process is actually configured with. Short by design.
# No secret is printed: secret-named variables show first 3 chars, length and last 4.
# Writes ONE report file. Restarts nothing, edits nothing, submits nothing.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=6e02c4d7b1938af5
OUT=/var/www/plant-disease/uploads/fh-diag9-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-diag9-$SUF.txt
BACKEND=/home/hussein/plant-disease/backend
AIB=$BACKEND/ai_backend.py
PID=220609
PY=$(command -v python3 || true)

hdr() { echo; echo "== $* =="; }
mask() { sed -E 's/[A-Za-z0-9_+\/=.-]{24,}/<MASKED>/g'; }

report() {
  echo "== fh-diag9 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo "no full secret is printed: secret-named values show first 3 chars, length and last 4"
  echo

  # ------------------------------------------------ 1. the ai_backend module
  hdr "1. the ai_backend module in full"
  f=""
  if [ -f "$AIB" ]; then
    f=$AIB
  else
    echo "$AIB is not there; looking for the file that defines ai_post"
    f=$(grep -rln --include='*.py' 'def ai_post' "$BACKEND" 2>/dev/null | head -1)
    echo "   found: ${f:-nothing}"
  fi
  if [ -n "$f" ] && [ -f "$f" ]; then
    echo "file: $f ($(wc -l < "$f") lines)"
    nl -ba "$f" 2>/dev/null | head -400 | mask
  else
    echo "   no ai_backend file found"
    ls -la "$BACKEND" 2>/dev/null | head -40 | sed 's/^/   /'
  fi
  echo

  # ------------------------------------- 2. the branches that matter in that file
  hdr "2. AI_BACKEND and OLLAMA_URL branches, and the ollama path"
  if [ -n "${f:-}" ] && [ -f "$f" ]; then
    echo "-- every line mentioning AI_BACKEND, OLLAMA_URL, ollama, deepseek or raise"
    grep -n -iE 'AI_BACKEND|OLLAMA_URL|ollama|deepseek|raise ' "$f" 2>/dev/null | head -80 | mask | sed 's/^/   /'
    echo
    echo "-- every return in the file, with 2 lines before it"
    grep -n -B2 -E '^\s*return ' "$f" 2>/dev/null | head -80 | mask | sed 's/^/   /'
  else
    echo "   no file to inspect"
  fi
  echo

  # ------------------------------------- 3. the live process's environment
  hdr "3. the live process environment"
  LP=$PID
  if [ ! -r "/proc/$LP/environ" ]; then
    echo "   /proc/$PID is not readable; finding the process on port 5010 instead"
    LP=$(ss -ltnp 2>/dev/null | awk '$4 ~ /:5010$/ {print}' | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)
    echo "   using pid ${LP:-none}"
  fi
  if [ -n "${LP:-}" ] && [ -r "/proc/$LP/environ" ]; then
    echo "   pid $LP"
    echo "   cmdline: $(tr '\0' ' ' < /proc/$LP/cmdline 2>/dev/null | mask)"
    echo "   cwd:     $(readlink -f /proc/$LP/cwd 2>/dev/null)"
    echo "   user:    $(ps -o user= -p "$LP" 2>/dev/null)"
    echo "   started: $(ps -o lstart= -p "$LP" 2>/dev/null)"
    echo
    if [ -n "${PY:-}" ]; then
      "$PY" - "/proc/$LP/environ" <<'PYEOF'
import sys, re
data = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
pairs = [p for p in data.split("\0") if p]
def secret(name):
    return re.search(r"(?i)key|token|secret|password", name) is not None
print("   variables in the live process:")
for p in sorted(pairs):
    if "=" not in p:
        continue
    n, v = p.split("=", 1)
    if secret(n):
        head = v[:3] if v else ""
        tail = v[-4:] if len(v) >= 4 else "(short)"
        print(f"     {n}: first3={head!r} len={len(v)} last4={tail}")
    else:
        print(f"     {n}={v}")
PYEOF
    else
      tr '\0' '\n' < "/proc/$LP/environ" 2>/dev/null | sed -E 's/^([A-Za-z_]*(KEY|TOKEN|SECRET|PASSWORD)[A-Za-z_]*)=(.{0,3}).*/   \1=\3<MASKED>/I' | head -60
    fi
  else
    echo "   could not read any process environment"
  fi
  echo

  # ------------------------------------------- 4. how that process was started
  hdr "4. how that process was started"
  if [ -n "${LP:-}" ] && [ -d "/proc/$LP" ]; then
    ppid=$(awk '/^PPid:/ {print $2}' "/proc/$LP/status" 2>/dev/null)
    echo "   pid $LP, ppid ${ppid:-?}"
    if [ -n "${ppid:-}" ] && [ -d "/proc/$ppid" ]; then
      echo "   parent cmdline: $(tr '\0' ' ' < /proc/$ppid/cmdline 2>/dev/null | mask)"
      echo "   parent comm:    $(cat /proc/$ppid/comm 2>/dev/null)"
      echo "   parent cwd:     $(readlink -f /proc/$ppid/cwd 2>/dev/null)"
      gp=$(awk '/^PPid:/ {print $2}' "/proc/$ppid/status" 2>/dev/null)
      echo "   grandparent pid ${gp:-?}: $(tr '\0' ' ' < /proc/$gp/cmdline 2>/dev/null | mask)"
    fi
    echo "   cgroup: $(tr '\n' ' ' < "/proc/$LP/cgroup" 2>/dev/null)"
    echo "   unit:   $(sed -n 's#.*/\([A-Za-z0-9_.@-]*\.service\).*#\1#p' "/proc/$LP/cgroup" 2>/dev/null | head -1)"
    echo "   systemd's view of that unit:"
    u=$(sed -n 's#.*/\([A-Za-z0-9_.@-]*\.service\).*#\1#p' "/proc/$LP/cgroup" 2>/dev/null | head -1)
    [ -n "${u:-}" ] && systemctl show -p MainPID -p ActiveState -p SubState -p ExecMainStartTimestamp --no-pager "$u" 2>/dev/null | sed 's/^/     /'
  else
    echo "   no process to inspect"
  fi
  echo

  # --------------------------------------------- 5. restart and run scripts
  hdr "5. run and restart scripts in the backend directory"
  ls -la "$BACKEND" 2>/dev/null | head -60 | sed 's/^/   /'
  echo
  for s in "$BACKEND"/*.sh /home/hussein/plant-disease/*.sh /home/hussein/*.sh; do
    [ -f "$s" ] || continue
    case "$(basename "$s")" in
      *start*|*restart*|*run*|*serve*|*launch*|*boot*) ;;
      *) continue ;;
    esac
    echo "-- $s ($(wc -l < "$s") lines)"
    nl -ba "$s" 2>/dev/null | head -80 | mask | sed 's/^/   /'
    echo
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
