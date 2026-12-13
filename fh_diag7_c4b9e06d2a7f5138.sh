#!/usr/bin/env bash
# fh-diag7-c4b9e06d2a7f5138
# Read-only diagnostics, seventh pass: which upstream LLM key the diagnosis path uses,
# and whether the configured value is a real key or the name of one.
# NOTHING here prints a secret: every value whose name contains KEY, TOKEN, SECRET or
# PASSWORD is printed as NAME, length and last 4 characters only.
# Writes ONE report file. Restarts nothing, edits nothing, submits nothing.
# Run as root:  curl -fsSL <url> | sudo bash

set -u

SUF=c4b9e06d2a7f5138
OUT=/var/www/plant-disease/uploads/fh-diag7-$SUF.txt
PUB=https://api.altaharer.tech/uploads/fh-diag7-$SUF.txt
BACKEND=/home/hussein/plant-disease/backend
LOG=/tmp/plant-restart.log
PY=$(command -v python3 || true)

hdr() { echo; echo "== $* =="; }

# mask any long run of key-ish characters in text we echo
mask() { sed -E 's/[A-Za-z0-9_+\/=.-]{24,}/<MASKED>/g'; }

enclosing() { awk -v t="$1" 'NR<=t && /^(def |async def |@)/ {s=NR} END{if (s!="") print s}' "$2"; }
fn_end() { awk -v s="$1" 'NR>s && /^(def |async def |@|class )/ {print NR; exit}' "$2"; }

report() {
  echo "== fh-diag7 $SUF $(date -Is) host=$(hostname) user=$(id -un) =="
  echo "no secret is printed anywhere below: values are NAME, length and last 4 only"
  echo

  # ---------------------------------------- 1. the log line and its code path
  hdr "1. the 'field_diagnose upstream' failure and the code that logs it"
  echo "-- the log line and 15 lines around it ($LOG)"
  if [ -f "$LOG" ]; then
    ln=$(grep -n 'field_diagnose upstream' "$LOG" 2>/dev/null | head -1 | cut -d: -f1)
    if [ -n "$ln" ]; then
      s=$(( ln > 15 ? ln - 15 : 1 )); e=$(( ln + 15 ))
      echo "   hit at line $ln; showing $s..$e"
      sed -n "${s},${e}p" "$LOG" | mask | sed 's/^/     /'
    else
      echo "   no 'field_diagnose upstream' in $LOG"
      grep -n 'Authentication Fails' "$LOG" 2>/dev/null | head -5 | mask | sed 's/^/     /'
    fi
  else
    echo "   $LOG not present"
  fi
  echo

  echo "-- where that string is produced in the code"
  first=""
  for pat in 'field_diagnose upstream' 'Authentication Fails'; do
    first=$(grep -rn --include='*.py' -F "$pat" "$BACKEND" 2>/dev/null | head -1)
    [ -n "$first" ] && break
  done
  if [ -n "$first" ]; then
    f=${first%%:*}; rest=${first#*:}; ln=${rest%%:*}
    echo "   first hit: $f:$ln"
    echo "   line: $(sed -n "${ln}p" "$f" | mask)"
    start=$(enclosing "$ln" "$f")
    echo "   enclosing definition starts at line ${start:-?}"
    if [ -n "${start:-}" ]; then
      end=$(fn_end "$start" "$f"); [ -z "$end" ] && end=$(( start + 120 ))
      [ $(( end - start )) -gt 120 ] && end=$(( start + 120 ))
      echo "   body, lines $start..$end (capped at 120):"
      awk -v s="$start" -v e="$end" 'NR>=s && NR<=e {printf "   %5d: %s\n", NR, $0}' "$f" | mask
      echo
      echo "   lines in that body mentioning key, header, Authorization, requests, httpx, openai, deepseek, base_url or model:"
      awk -v s="$start" -v e="$end" 'NR>=s && NR<=e {printf "%5d: %s\n", NR, $0}' "$f" \
        | grep -iE 'key|header|authorization|requests|httpx|openai|deepseek|base_url|model' | mask | sed 's/^/     /'
    fi
  else
    echo "   the string is not in the source under $BACKEND"
    echo "   files mentioning field_diagnose:"
    grep -rln 'field_diagnose' "$BACKEND" 2>/dev/null | head -10 | sed 's/^/     /'
  fi
  echo

  # --------------------------- 2. where that file gets its key, masked in place
  hdr "2. how that file reads its key (long values masked in the printed lines)"
  if [ -n "${f:-}" ] && [ -f "${f:-}" ]; then
    grep -n -iE 'api_key|apikey|API_KEY|os\.getenv|os\.environ|getenv|Authorization|Bearer|base_url|BASE_URL|_KEY' "$f" 2>/dev/null \
      | head -60 | mask | sed 's/^/   /'
  else
    echo "   no source file resolved in section 1"
  fi
  echo

  # ---------------------------------------- 3. the same patterns in the siblings
  hdr "3. the same patterns in the other LLM callers"
  for d in /home/hussein/Ai_API /home/hussein/plant-agent; do
    [ -d "$d" ] || { echo "-- $d: not a directory"; continue; }
    echo "-- $d"
    grep -rn -iE --include='*.py' 'api_key|apikey|os\.getenv|os\.environ|getenv|Authorization|Bearer|base_url|BASE_URL|_KEY' "$d" 2>/dev/null \
      | grep -v -E '/(venv|\.venv|__pycache__)/' | head -60 | mask | sed 's/^/   /'
    echo
  done

  # ---------------------------------- 4 and 5. env and unit values, masked
  hdr "4. configured values, names only (length and last 4 characters)"
  ENVFILES="/etc/plant-agent.env $BACKEND/.env /home/hussein/Ai_API/.env"
  for g in /etc/default/*plant*; do [ -f "$g" ] && ENVFILES="$ENVFILES $g"; done
  for u in /etc/systemd/system/plant-*.service /etc/systemd/system/followup-*.service /etc/systemd/system/ai-*.service; do
    [ -f "$u" ] && ENVFILES="$ENVFILES $u"
  done

  if [ -n "${PY:-}" ]; then
    "$PY" - $ENVFILES <<'PYEOF'
import sys, re, os
def verdict(name, val):
    if val == "":
        return "EMPTY"
    if val.startswith("$") or val.startswith("{"):
        return "a variable REFERENCE, not a value"
    if re.fullmatch(r"[A-Z][A-Z0-9]*(_[A-Z0-9]+)+", val):
        return "looks like a VARIABLE NAME, not a value"
    if re.fullmatch(r"[A-Z0-9_]+", val):
        return "all caps, looks like a PLACEHOLDER"
    if len(val) < 20:
        return "SHORT: probably not a real key"
    return "looks like a real value (long and mixed)"
def mask_tokens(s):
    return re.sub(r"[A-Za-z0-9_+/=.-]{24,}", "<MASKED>", s)
seen = []
for path in sys.argv[1:]:
    if not os.path.isfile(path):
        print(f"-- {path}: missing")
        continue
    print(f"-- {path}")
    for line in open(path, errors="replace"):
        s = line.rstrip("\n")
        m3 = re.match(r"\s*EnvironmentFile\s*=\s*(.*)$", s)
        if m3:
            print(f"   EnvironmentFile={m3.group(1)}")
            continue
        m2 = re.match(r"\s*Environment\s*=\s*(.*)$", s)
        if m2:
            for part in m2.group(1).split():
                if "=" in part:
                    n, v = part.split("=", 1)
                    v = v.strip().strip('"').strip("'")
                    tail = v[-4:] if len(v) >= 4 else "(short)"
                    print(f"   {n}  len={len(v)}  last4={tail}   (from an Environment= line)")
                    seen.append((n, v))
            continue
        m = re.match(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$", s)
        if m:
            n, v = m.group(1), m.group(2).strip().strip('"').strip("'")
            tail = v[-4:] if len(v) >= 4 else "(short)"
            print(f"   {n}  len={len(v)}  last4={tail}")
            seen.append((n, v))
            continue
        if re.search(r"(?i)key|token|secret|password", s):
            print("   " + mask_tokens(s).strip())
    print()
print("== 5. verdict per distinct upstream key variable ==")
done = set()
for n, v in seen:
    if not re.search(r"(?i)key|token|secret|password", n):
        continue
    if n in done:
        continue
    done.add(n)
    print(f"   {n}: len={len(v)} last4={v[-4:] if len(v) >= 4 else '(short)'} -> {verdict(n, v)}")
PYEOF
  else
    echo "   python3 not found, so the env files are listed with values masked by sed instead"
    for p in $ENVFILES; do
      [ -f "$p" ] || { echo "   $p: missing"; continue; }
      echo "   -- $p"
      grep -iE 'key|token|secret|password|Environment' "$p" 2>/dev/null | sed -E 's/=(.{0,3}).*/=\1<MASKED>/' | head -40 | sed 's/^/     /'
    done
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
