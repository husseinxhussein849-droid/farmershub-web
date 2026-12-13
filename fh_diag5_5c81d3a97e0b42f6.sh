#!/usr/bin/env bash
# fh-diag5-5c81d3a97e0b42f6
# Read-only diagnostics, fourth pass (redirect): what api.altaharer.tech actually
# reaches, and how the Flutter client turns the failure into that message.
# Writes ONE report file. Restarts nothing, edits nothing, submits nothing. Safe to re-run.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=5c81d3a97e0b42f6
OUT=/var/www/plant-disease/uploads/fh-diag5-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-diag5-$SUF.txt
LIB=/home/hussein/plant-disease/backend/lib
SCREEN=$LIB/presentation/screens/diagnosis/my_fields_screen.dart

hdr() { echo; echo "== $* =="; }

report() {
  echo "== fh-diag5 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo

  # ------------------------------------------------------- 1. cloudflared config
  hdr "1. cloudflared ingress rules"
  found=0
  for f in /etc/cloudflared/config.yml /root/.cloudflared/config.yml /home/hussein/.cloudflared/config.yml /etc/cloudflared/*.yml /etc/cloudflared/*.yaml /root/.cloudflared/*.yml /home/hussein/.cloudflared/*.yml; do
    [ -f "$f" ] || continue
    found=1
    echo "-- $f"
    nl -ba "$f" 2>/dev/null | head -120 | sed 's/^/   /'
    echo
  done
  if [ "$found" = "0" ]; then
    echo "no cloudflared config found in /etc/cloudflared or the two .cloudflared dirs"
    echo "looking for it instead:"
    find /etc /root /home/hussein -maxdepth 4 -name '*.yml' -path '*cloudflared*' 2>/dev/null | head -10
    systemctl cat cloudflared 2>/dev/null | head -40
  fi
  echo

  echo "-- hostname -> service pairs found in those files"
  PORT=""
  for f in /etc/cloudflared/config.yml /root/.cloudflared/config.yml /home/hussein/.cloudflared/config.yml; do
    [ -f "$f" ] || continue
    awk '/hostname:/ {h=$2} /service:/ {print "   " h " -> " $2}' "$f" 2>/dev/null
  done
  # the local port behind api.altaharer.tech
  for f in /etc/cloudflared/config.yml /root/.cloudflared/config.yml /home/hussein/.cloudflared/config.yml; do
    [ -f "$f" ] || continue
    p=$(awk '/api\.altaharer\.tech/ {f=1} f && /service:/ {print $2; exit}' "$f" 2>/dev/null)
    if [ -n "$p" ]; then PORT=$(echo "$p" | grep -oE '[0-9]{2,5}$'); break; fi
  done
  if [ -n "$PORT" ]; then
    echo "   api.altaharer.tech -> local port $PORT"
  else
    echo "   could not read a port for api.altaharer.tech from the config; guessing from the listener table"
    for cand in 5010 5000 8000 8080 8001; do
      if ss -ltn 2>/dev/null | awk -v p=":$cand" '$4 ~ p"$" {found=1} END{exit !found}'; then PORT=$cand; break; fi
    done
    echo "   using local port ${PORT:-none found}"
  fi
  echo

  # --------------------------------------- 2. who listens on that port, and where
  hdr "2. the process behind that port, and where its output goes"
  echo "-- listening TCP ports"
  if command -v ss >/dev/null 2>&1; then ss -ltnp 2>/dev/null | head -40; else netstat -ltnp 2>/dev/null | head -40; fi
  echo
  PID=""
  if [ -n "$PORT" ]; then
    PID=$(ss -ltnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$"' | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)
  fi
  if [ -z "$PID" ] && [ -n "$PORT" ]; then
    PID=$(ss -ltnp 2>/dev/null | grep -F ":$PORT " | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)
  fi
  echo "pid on port ${PORT:-?}: ${PID:-not found}"
  if [ -n "$PID" ]; then
    echo "   cmdline: $(tr '\0' ' ' < /proc/$PID/cmdline 2>/dev/null)"
    echo "   cwd:     $(readlink -f /proc/$PID/cwd 2>/dev/null)"
    echo "   user:    $(ps -o user= -p "$PID" 2>/dev/null)"
    echo "   started: $(ps -o lstart= -p "$PID" 2>/dev/null)"
    echo "   cgroup:  $(tr '\n' ' ' < /proc/$PID/cgroup 2>/dev/null)"
    unit=$(sed -n 's#.*/\([A-Za-z0-9_.@-]*\.service\).*#\1#p' /proc/$PID/cgroup 2>/dev/null | head -1)
    echo "   unit:    ${unit:-none (running outside systemd)}"
    echo
    for fd in 1 2; do
      t=$(readlink -f /proc/$PID/fd/$fd 2>/dev/null)
      echo "   fd$fd -> ${t:-?}"
      if [ -n "${t:-}" ] && [ -f "$t" ] && [ -r "$t" ]; then
        echo "     size=$(stat -c '%s bytes, mtime %y' "$t" 2>/dev/null)"
        echo "     last 200 lines:"
        tail -200 "$t" 2>/dev/null | sed 's/^/       /'
        n=$(grep -n 'Traceback (most recent call last)' "$t" 2>/dev/null | tail -1 | cut -d: -f1)
        echo "     last traceback:"
        if [ -n "$n" ]; then
          s=$(( n > 40 ? n - 40 : 1 )); e=$(( n + 40 ))
          sed -n "${s},${e}p" "$t" | head -200 | sed 's/^/       /'
        else
          echo "       none in this file"
        fi
      fi
    done
    echo
    echo "   open sockets owned by it:"
    ls -l /proc/$PID/fd 2>/dev/null | grep -E 'socket|pipe' | head -10 | sed 's/^/     /'
  fi
  echo

  # --------------------------------------------------- 3. the screen, lines 940-1080
  hdr "3. my_fields_screen.dart lines 940 to 1080"
  if [ -f "$SCREEN" ]; then
    awk 'NR>=940 && NR<=1080 {printf "%5d: %s\n", NR, $0}' "$SCREEN"
  else
    echo "$SCREEN not found"
    find /home/hussein/plant-disease/backend/lib -name 'my_fields_screen.dart' 2>/dev/null | head -5
  fi
  echo

  # ------------------------------------------------------- 4. the ApiErrorText class
  hdr "4. ApiErrorText in full"
  hit=$(grep -rn 'class ApiErrorText' "$LIB" 2>/dev/null | head -1)
  if [ -n "$hit" ]; then
    echo "declared at: $hit"
    f=${hit%%:*}
    echo "-- whole file: $f ($(wc -l < "$f") lines)"
    nl -ba "$f" 2>/dev/null | head -400 | sed 's/^/   /'
  else
    echo "no 'class ApiErrorText' under $LIB"
    echo "files mentioning ApiErrorText:"
    grep -rl 'ApiErrorText' "$LIB" 2>/dev/null | head -10 | sed 's/^/   /'
  fi
  echo

  # -------------------------------------------------- 5. namespace in the Flutter lib
  hdr "5. 'namespace' in $LIB (40 hits, 5 lines of context)"
  tot=$(grep -rn -i 'namespace' "$LIB" 2>/dev/null | wc -l)
  echo "total matching lines: ${tot:-0}"
  if [ "${tot:-0}" != "0" ]; then
    grep -rn -i -C5 'namespace' "$LIB" 2>/dev/null | head -260 | sed 's/^/   /'
  fi
  echo

  # -------------------------------------------- 6. the client diagnosis call + errors
  hdr "6. the client code that sends the diagnosis request"
  echo "-- files mentioning api/v1/diagnosis"
  grep -rn 'api/v1/diagnosis' "$LIB" 2>/dev/null | head -20 | sed 's/^/   /'
  echo
  echo "-- files mentioning diagnosis in the service/api layer"
  grep -rln 'diagnos' "$LIB" --include='*.dart' 2>/dev/null | grep -Ei 'service|api|repo|client' | head -10 | sed 's/^/   /'
  echo
  for hit in $(grep -rn 'api/v1/diagnosis' "$LIB" --include='*.dart' 2>/dev/null | cut -d: -f1,2 | head -4); do
    f=${hit%%:*}; ln=${hit##*:}
    [ -f "$f" ] || continue
    echo "   === $f:$ln"
    start=$(awk -v t="$ln" 'NR<=t && /^[[:space:]]{0,2}[A-Za-z_][A-Za-z0-9_<>, ?]*[ ]+[A-Za-z_][A-Za-z0-9_]*\(/ {s=NR} END{if (s!="") print s}' "$f")
    [ -z "$start" ] && start=$(( ln > 40 ? ln - 40 : 1 ))
    end=$(( start + 140 ))
    echo "     function from line $start to $end:"
    awk -v s="$start" -v e="$end" 'NR>=s && NR<=e {printf "     %d: %s\n", NR, $0}' "$f"
    echo "     error handling lines in that block:"
    awk -v s="$start" -v e="$end" 'NR>=s && NR<=e' "$f" | grep -n -iE 'catch|on [A-Za-z]|ApiErrorText|throw|statusCode|timeout|SocketException' | head -20 | sed 's/^/       /'
    echo
  done

  # ---------------------------------------- 7. the SimpleNamespace code in appn.py
  hdr "7. appn.py around the SimpleNamespace block"
  APPN=/home/hussein/plant-disease/backend/appn.py
  if [ -f "$APPN" ]; then
    echo "file: $APPN ($(wc -l < "$APPN") lines)"
    echo "-- lines 5540 to 5700"
    awk 'NR>=5540 && NR<=5700 {printf "%5d: %s\n", NR, $0}' "$APPN"
    echo
    fn=$(awk 'NR<=5612 && /^[[:space:]]*(def |async def )/ {d=NR": "$0} END{if (d!="") print d}' "$APPN")
    echo "-- enclosing function of line 5612: ${fn:-not found}"
    echo
    echo "-- every line in the file that mentions SimpleNamespace"
    grep -n 'SimpleNamespace' "$APPN" 2>/dev/null | head -20 | sed 's/^/   /'
  else
    echo "$APPN not found"
  fi
  echo

  # --------------------------------------------- 8. the Flask error handler
  hdr "8. how the server turns an exception into the message the app shows"
  for f in /home/hussein/plant-disease/backend/appn.py /home/hussein/plant-disease/backend/wsgi_prod.py; do
    [ -f "$f" ] || continue
    echo "-- $f"
    grep -n -E 'errorhandler|Exception|str\(e\)|repr\(e\)|jsonify\(' "$f" 2>/dev/null | head -40 | sed 's/^/   /'
    echo
    for ln in $(grep -n -E '@[A-Za-z_]+\.errorhandler' "$f" 2>/dev/null | cut -d: -f1 | head -4); do
      echo "   === error handler at $f:$ln"
      awk -v s="$ln" -v e="$(( ln + 40 ))" 'NR>=s && NR<=e {printf "     %d: %s\n", NR, $0}' "$f"
      echo
    done
  done
  echo

  # ------------------------------------- 9. namespace inside the plant venv
  hdr "9. 'namespace' inside the plant venv"
  VDIR=""
  for v in /home/hussein/plant-venv /home/hussein/plant-disease/venv /home/hussein/plant-disease/backend/venv /home/hussein/plant-disease/backend/.venv; do
    [ -d "$v" ] && { VDIR=$v; break; }
  done
  echo "venv: ${VDIR:-not found}"
  if [ -n "$VDIR" ]; then
    tot=$(grep -rn -i --include='*.py' 'namespace' "$VDIR" 2>/dev/null | wc -l)
    echo "total .py lines mentioning namespace in that venv: ${tot:-0}"
    if [ "${tot:-0}" != "0" ]; then
      echo "-- filtered to class names, raises and error strings, max 40 hits"
      grep -rn -i --include='*.py' 'namespace' "$VDIR" 2>/dev/null \
        | grep -E 'class |raise |Error|Exception|error' | head -40 | sed 's/^/   /'
    fi
  fi
  echo

  # ------------------------------- 10. the server-side diagnosis route handler
  hdr "10. the diagnosis route handler on the server"
  for hit in $(grep -rn --include='*.py' -E '^[[:space:]]*@[A-Za-z_][A-Za-z0-9_]*\.(post|get|put|route|api_route)\(.*(diagnos|predict|analy|image|upload)' /home/hussein/plant-disease/backend --exclude-dir=__pycache__ --exclude-dir=venv 2>/dev/null | cut -d: -f1,2 | head -6); do
    f=${hit%%:*}; ln=${hit##*:}
    [ -f "$f" ] || continue
    echo "   === $f:$ln"
    sed -n "${ln}p" "$f" | sed 's/^/     decorator: /'
    end=$(awk -v s="$ln" 'NR>s && /^[[:space:]]*(@[A-Za-z_]|def |async def |class )/ {print NR; exit}' "$f")
    [ -z "$end" ] && end=$(( ln + 150 ))
    [ $(( end - ln )) -gt 150 ] && end=$(( ln + 150 ))
    awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e {printf "     %d: %s\n", NR, $0}' "$f"
    echo "     lines mentioning except, raise, Namespace, upload or another host:"
    awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e' "$f" | grep -n -iE 'except|raise|namespace|upload|requests\.|httpx|ollama|timeout' | head -25 | sed 's/^/       /'
    echo
  done
  echo "   (an empty section here means no decorator in that tree matched diagnos, predict, analyse, image or upload)"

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
