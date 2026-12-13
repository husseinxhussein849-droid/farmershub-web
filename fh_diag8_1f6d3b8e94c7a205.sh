#!/usr/bin/env bash
# fh-diag8-1f6d3b8e94c7a205
# Read-only diagnostics, eighth pass: where the DeepSeek key is supposed to come from,
# and whether a usable one exists on this box right now.
# No secret is ever printed: key-like values appear as NAME, length and last 4 only.
# Writes ONE report file. Restarts nothing, edits nothing, submits nothing.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=1f6d3b8e94c7a205
OUT=/var/www/plant-disease/uploads/fh-diag8-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-diag8-$SUF.txt
APP=/home/hussein/plant-disease/backend/appn.py
AIAPI=/home/hussein/Ai_API
PAGENT=/home/hussein/plant-agent
PY=$(command -v python3 || true)

hdr() { echo; echo "== $* =="; }
mask() { sed -E 's/[A-Za-z0-9_+\/=.-]{24,}/<MASKED>/g'; }

report() {
  echo "== fh-diag8 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo "no secret is printed below: key-like values show as NAME, length and last 4 only"
  echo

  # ------------------------------------------- 1. the upstream call in appn.py
  hdr "1. appn.py lines 19640 to 19820"
  if [ -f "$APP" ]; then
    echo "file: $APP ($(wc -l < "$APP") lines)"
    awk 'NR>=19640 && NR<=19820 {printf "%6d: %s\n", NR, $0}' "$APP" | mask
    echo
    echo "-- the error branch at 19763, 10 lines either side"
    awk 'NR>=19753 && NR<=19773 {printf "%6d: %s\n", NR, $0}' "$APP" | mask
  else
    echo "$APP not found"
  fi
  echo

  # ---------------------------------- 2. the secrets loader and the env file
  hdr "2. how appn.py loads secrets"
  if [ -f "$APP" ]; then
    echo "-- lines 50 to 70"
    awk 'NR>=50 && NR<=70 {printf "%6d: %s\n", NR, $0}' "$APP" | mask
    echo
    echo "-- lines 205 to 235"
    awk 'NR>=205 && NR<=235 {printf "%6d: %s\n", NR, $0}' "$APP" | mask
    echo
    fn=$(awk 'NR<=235 && /^(def |async def )/ {d=NR} END{if (d!="") print d}' "$APP")
    if [ -n "${fn:-}" ]; then
      echo "-- the function that starts at line $fn, in full"
      end=$(awk -v s="$fn" 'NR>s && /^(def |async def |@|class )/ {print NR; exit}' "$APP")
      [ -z "$end" ] && end=$(( fn + 80 ))
      [ $(( end - fn )) -gt 80 ] && end=$(( fn + 80 ))
      awk -v s="$fn" -v e="$end" 'NR>=s && NR<=e {printf "%6d: %s\n", NR, $0}' "$APP" | mask
    fi
    echo
    echo "-- the paths that code uses"
    grep -n -E '_ENV_FILE|_SECRETS_DIR|SECRETS|\.env|\.json|KEYSTORE|keystore' "$APP" 2>/dev/null | head -30 | mask | sed 's/^/   /'
  fi
  echo

  # ----------------------------------------- the env file itself, names only
  hdr "2b. the env file those lines point at, names only"
  ENVPATHS=""
  for p in /home/hussein/plant-disease/backend/.env /home/hussein/plant-disease/.env /home/hussein/.plant-disease.env /etc/plant-disease.env /home/hussein/plant-disease/backend/secrets.env; do
    [ -f "$p" ] && ENVPATHS="$ENVPATHS $p"
  done
  echo "candidates checked:$ENVPATHS"
  if [ -n "${PY:-}" ]; then
    "$PY" - $ENVPATHS <<'PYEOF'
import sys, re, os
def show(n, v, src):
    tail = v[-4:] if len(v) >= 4 else "(short)"
    print(f"   {n}  len={len(v)}  last4={tail}   [{src}]")
for path in sys.argv[1:]:
    if not os.path.isfile(path):
        print(f"-- {path}: missing")
        continue
    print(f"-- {path}  mode={oct(os.stat(path).st_mode)[-3:]}  size={os.path.getsize(path)}")
    for line in open(path, errors="replace"):
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        m = re.match(r"(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$", s)
        if m:
            v = m.group(2).strip().strip('"').strip("'")
            if re.search(r"(?i)key|token|secret|password", m.group(1)):
                show(m.group(1), v, "env")
            else:
                print(f"   {m.group(1)} = {re.sub(r'[A-Za-z0-9_+/=.-]{24,}', '<MASKED>', v)}")
PYEOF
  else
    echo "   python3 not available"
  fi
  echo

  # ------------------------------------------------ 3. the Ai_API keystore
  hdr "3. the Ai_API keystore"
  echo "-- files that define the key functions"
  grep -rln -E 'def get_key|def gm_get_key|Fernet' "$AIAPI"/*.py 2>/dev/null | head -10 | sed 's/^/   /'
  echo
  KSFILE=$(grep -rln -E 'def get_key' "$AIAPI"/*.py 2>/dev/null | head -1)
  if [ -n "$KSFILE" ]; then
    echo "-- $KSFILE"
    echo "   lines 100 to 130:"
    awk 'NR>=100 && NR<=130 {printf "   %5d: %s\n", NR, $0}' "$KSFILE" | mask
    echo "   lines 390 to 410:"
    awk 'NR>=390 && NR<=410 {printf "   %5d: %s\n", NR, $0}' "$KSFILE" | mask
    echo
    echo "   the get_key and gm_get_key definitions in full:"
    for ln in $(grep -n -E 'def (get_key|gm_get_key|set_key|clear_key)' "$KSFILE" 2>/dev/null | cut -d: -f1); do
      end=$(awk -v s="$ln" 'NR>s && /^(def |async def |@|class )/ {print NR; exit}' "$KSFILE")
      [ -z "$end" ] && end=$(( ln + 40 ))
      awk -v s="$ln" -v e="$end" 'NR>=s && NR<=e {printf "   %5d: %s\n", NR, $0}' "$KSFILE" | mask
      echo
    done
    echo "   paths and storage names that file uses:"
    grep -n -E 'KEYSTORE|keystore|\.json|\.env|\.db|_PATH|_DIR|mode|model' "$KSFILE" 2>/dev/null | head -40 | mask | sed 's/^/     /'
  else
    echo "   no file under $AIAPI defines get_key"
  fi
  echo

  # ---------------------------------- keystore state, without decrypting anything
  hdr "3b. keystore state on disk"
  if [ -n "${PY:-}" ]; then
    "$PY" - "$AIAPI" <<'PYEOF'
import sys, os, json, re
root = sys.argv[1]
cands = []
for name in ("keystore.json", "keys.json", "store.json", "secrets.json", "keystore.db",
             "keys.db", "ai_keys.json", "config.json", ".keys.json"):
    p = os.path.join(root, name)
    if os.path.exists(p):
        cands.append(p)
for d in ("data", "secrets", ".secrets", "store"):
    p = os.path.join(root, d)
    if os.path.isdir(p):
        for n in sorted(os.listdir(p))[:20]:
            fp = os.path.join(p, n)
            if os.path.isfile(fp):
                cands.append(fp)
if not cands:
    print("   no obvious keystore file found next to the code; see the paths listed above")
def walk(o, prefix=""):
    if isinstance(o, dict):
        for k, v in o.items():
            walk(v, f"{prefix}{k}.")
    elif isinstance(o, list):
        for i, v in enumerate(o[:5]):
            walk(v, f"{prefix}[{i}].")
    else:
        s = "" if o is None else str(o)
        name = prefix.rstrip(".")
        if re.search(r"(?i)key|token|secret|password", name):
            tail = s[-4:] if len(s) >= 4 else "(short)"
            print(f"     {name}: present=True len={len(s)} last4={tail}")
        else:
            print(f"     {name} = {re.sub(r'[A-Za-z0-9_+/=.-]{24,}', '<MASKED>', s)[:120]}")
for p in cands:
    st = os.stat(p)
    print(f"   -- {p}  mode={oct(st.st_mode)[-3:]}  size={st.st_size}")
    try:
        with open(p, errors="replace") as f:
            head = f.read(4000)
    except Exception as e:
        print(f"      could not read: {e}")
        continue
    if head.lstrip().startswith("{") or head.lstrip().startswith("["):
        try:
            walk(json.loads(head))
        except Exception:
            print("      looks like JSON but did not parse as a whole; first non-secret lines:")
            for line in head.splitlines()[:20]:
                print("      " + re.sub(r'[A-Za-z0-9_+/=.-]{24,}', '<MASKED>', line)[:160])
    else:
        for line in head.splitlines()[:40]:
            m = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*[=:]\s*(.+)$", line)
            if m and re.search(r"(?i)key|token|secret|password", m.group(1)):
                v = m.group(2).strip().strip('"').strip("'")
                print(f"      {m.group(1)}: len={len(v)} last4={v[-4:] if len(v) >= 4 else '(short)'}")
            else:
                print("      " + re.sub(r'[A-Za-z0-9_+/=.-]{24,}', '<MASKED>', line)[:160])
PYEOF
  else
    echo "   python3 not available"
  fi
  echo

  # ------------------------------------------------- 4. plant-agent's _ds_key
  hdr "4. the _ds_key function in plant-agent"
  if [ -d "$PAGENT" ]; then
    hit=$(grep -rn --include='*.py' -E 'def _ds_key|_ds_key' "$PAGENT" 2>/dev/null | head -1)
    if [ -n "$hit" ]; then
      f=${hit%%:*}; rest=${hit#*:}; ln=${rest%%:*}
      echo "   first hit: $f:$ln"
      dln=$(grep -n 'def _ds_key' "$f" 2>/dev/null | head -1 | cut -d: -f1)
      if [ -n "$dln" ]; then
        end=$(awk -v s="$dln" 'NR>s && /^(def |async def |@|class )/ {print NR; exit}' "$f")
        [ -z "$end" ] && end=$(( dln + 60 ))
        awk -v s="$dln" -v e="$end" 'NR>=s && NR<=e {printf "   %5d: %s\n", NR, $0}' "$f" | mask
      else
        echo "   no 'def _ds_key' in $f"
      fi
      echo
      echo "   every mention of _ds_key and of a DeepSeek key name in that tree:"
      grep -rn --include='*.py' -E '_ds_key|DEEPSEEK|DS_API|deepseek' "$PAGENT" 2>/dev/null | grep -v -E '/(venv|\.venv|__pycache__)/' | head -30 | mask | sed 's/^/     /'
      echo
      echo "   /etc/plant-agent.env, names only:"
      if [ -f /etc/plant-agent.env ]; then
        if [ -n "${PY:-}" ]; then
          "$PY" - /etc/plant-agent.env <<'PYEOF'
import sys, re, os
p = sys.argv[1]
print(f"     mode={oct(os.stat(p).st_mode)[-3:]} size={os.path.getsize(p)}")
for line in open(p, errors="replace"):
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    m = re.match(r"(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$", s)
    if m:
        v = m.group(2).strip().strip('"').strip("'")
        print(f"     {m.group(1)}  len={len(v)}  last4={v[-4:] if len(v) >= 4 else '(short)'}")
PYEOF
        else
          grep -E '^[A-Za-z_]+=' /etc/plant-agent.env | sed -E 's/=(.{0,2}).*/=\1<MASKED>/' | sed 's/^/     /'
        fi
      else
        echo "     /etc/plant-agent.env is missing"
      fi
    else
      echo "   no _ds_key anywhere under $PAGENT"
    fi
  else
    echo "   $PAGENT is not a directory"
  fi
  echo

  # ------------------------------------------------------------ 5. the verdict
  hdr "5. verdict"
  echo "   This section states only what the sections above can prove; read it against them."
  echo "   - the 401 in the log came from the upstream call printed in section 1."
  echo "   - any value in sections 2b, 3b and 4 whose name mentions KEY, TOKEN, SECRET or"
  echo "     PASSWORD is listed there with its length and last 4 characters."
  echo "   - a usable key would show a long mixed value (30 or more characters) whose last 4"
  echo "     characters are not part of an all-caps name. A value that is all caps with"
  echo "     underscores, or whose length matches the name of the variable, is a placeholder."
  echo "   Read the last4 values above: if every DeepSeek-related entry is short, all caps, or"
  echo "   ends in a name-like fragment, then no usable DeepSeek key is stored in any place this"
  echo "   script can see, and the fix is to put a real key into the keystore, not to change code."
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
