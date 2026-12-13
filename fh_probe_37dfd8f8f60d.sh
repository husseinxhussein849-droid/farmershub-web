#!/usr/bin/env bash
# =============================================================================
# fh-probe 37dfd8f8f60d   2026-12-13
# READ ONLY. Prints facts about the Farmers Hub Flutter project on this box.
# Builds nothing, restarts nothing, edits nothing. Only scratch files in /tmp.
#
#   sudo bash fh_probe_37dfd8f8f60d.sh 2>&1 | tee /tmp/fh_probe.txt
#
# Nothing here needs your input. It finishes in well under a minute unless
# flutter is cold.
# =============================================================================
set -u
export LC_ALL=C
H=/home/hussein
TMPD=$(mktemp -d /tmp/fhprobe.XXXXXX)
trap 'rm -rf "$TMPD"' EXIT
TOTAL=0
SKIPPED=0

hdr(){ printf '\n\n########## %s ##########\n' "$*"; }
sub(){ printf '\n--- %s ---\n' "$*"; }
show_region(){ awk -v s="$2" -v e="$3" 'NR>=s && NR<=e {printf "%6d| %s\n", NR, $0}' "$1" 2>/dev/null; }

hdr "0. who and where"
date -Is
hostname
id
echo "SUDO_USER=${SUDO_USER:-none}  HOME=$HOME  cwd=$(pwd)"
uname -srm

# =============================================================================
hdr "1. flutter toolchain"
# =============================================================================
sub "which flutter (this shell)"
command -v flutter || echo "not on PATH for this user"

sub "flutter installations on disk"
ls -d "$H"/flutter /opt/flutter /usr/local/flutter "$H"/development/flutter /usr/lib/flutter /snap/flutter 2>/dev/null || echo "none of the usual dirs exist"

FLUTTER=""
for f in "$H"/flutter/bin/flutter "$H"/development/flutter/bin/flutter /opt/flutter/bin/flutter /usr/local/flutter/bin/flutter /usr/lib/flutter/bin/flutter /snap/bin/flutter; do
  if [ -x "$f" ]; then FLUTTER="$f"; break; fi
done
if [ -z "$FLUTTER" ]; then
  FLUTTER=$(command -v flutter 2>/dev/null || true)
fi
echo "picked: ${FLUTTER:-<none found>}"

if [ -n "$FLUTTER" ]; then
  sub "flutter --version (run as hussein, HOME=$H)"
  timeout 120 sudo -u hussein -H env HOME="$H" FLUTTER_SUPPRESS_ANALYTICS=true \
      PATH="$H/flutter/bin:/usr/local/bin:/usr/bin:/bin:/snap/bin" \
      "$FLUTTER" --version 2>&1 | head -30
  echo "[flutter --version exit: ${PIPESTATUS[0]}]"

  sub "flutter config --list (run as hussein)"
  timeout 120 sudo -u hussein -H env HOME="$H" FLUTTER_SUPPRESS_ANALYTICS=true \
      PATH="$H/flutter/bin:/usr/local/bin:/usr/bin:/bin:/snap/bin" \
      "$FLUTTER" config --list 2>&1 | head -40
  echo "[flutter config exit: ${PIPESTATUS[0]}]"
fi

sub "disk space for /home"
df -h /home

# =============================================================================
hdr "2. the app source"
# =============================================================================
sub "every pubspec.yaml under /home/hussein, /root, /opt (depth 5)"
find "$H" /root /opt -maxdepth 5 -name pubspec.yaml \
     -not -path '*/build/*' -not -path '*/.dart_tool/*' -not -path '*/pub-cache/*' \
     -not -path '*/flutter/*' -not -path '*/flutter_*' 2>/dev/null | head -40

PROJ=""
for c in "$H"/plant-disease/backend "$H"/plant-disease "$H"/farmershub /root/plant_disease_app "$H"/farmershub-web; do
  if [ -f "$c/pubspec.yaml" ] && [ -d "$c/lib" ]; then PROJ="$c"; break; fi
done
if [ -z "$PROJ" ]; then
  while IFS= read -r p; do
    d=$(dirname "$p")
    if grep -qiE '(^|[[:space:]])sdk:[[:space:]]*flutter' "$p" 2>/dev/null; then PROJ="$d"; break; fi
  done < <(find "$H" -maxdepth 5 -name pubspec.yaml -not -path '*/build/*' -not -path '*/.dart_tool/*' 2>/dev/null)
fi
echo "PROJECT ROOT: ${PROJ:-<not found>}"

if [ -n "$PROJ" ]; then
  sub "ls -la $PROJ"
  ls -la "$PROJ" 2>&1 | head -40

  sub "ls $PROJ/lib"
  ls -la "$PROJ/lib" 2>&1 | head -60

  sub "git state"
  if [ -d "$PROJ/.git" ]; then
    git -C "$PROJ" rev-parse --abbrev-ref HEAD 2>&1 | head -3
    git -C "$PROJ" remote -v 2>&1 | head -5
    git -C "$PROJ" log -1 --oneline 2>&1 | head -3
    git -C "$PROJ" status --porcelain 2>&1 | head -15
  else
    echo "no .git in $PROJ (not a git repo)"
  fi

  sub "pubspec.yaml (full, first 200 lines)"
  nl -ba "$PROJ/pubspec.yaml" 2>&1 | head -200
fi

# =============================================================================
hdr "3. web-unsupported API scan in lib/"
# =============================================================================
LIB="${PROJ:+$PROJ/lib}"
if [ ! -d "$LIB" ]; then
  echo "no lib/ at ${LIB:-<no project>} - trying known alternates"
  for c in /root/plant_disease_app/lib "$H"/plant-disease/backend/lib "$H"/plant-disease/lib; do
    if [ -d "$c" ]; then LIB="$c"; break; fi
  done
fi
echo "scanning: ${LIB:-<nothing>}"
echo "dart files: $(find "${LIB:-/nonexistent}" -name '*.dart' 2>/dev/null | wc -l)"
echo "note: 'printing' is matched as the package / Printing. API, not the English word."

scan_hits(){
  label="$1"; re="$2"; flags="$3"
  out="$TMPD/scan.out"
  # shellcheck disable=SC2086
  grep -rn $flags -E --include='*.dart' -- "$re" "${LIB:-/nonexistent}" 2>/dev/null \
    | grep -vE '\.(g|freezed|mocks|gr)\.dart:|/generated/|/build/|/\.dart_tool/' > "$out" || true
  n=$(wc -l < "$out" | tr -d ' ')
  printf '\n\n===== pattern: %s  (%s hit(s)) =====\n' "$label" "$n"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    file="${line%%:*}"
    rest="${line#*:}"
    ln="${rest%%:*}"
    TOTAL=$((TOTAL+1))
    if [ "$TOTAL" -gt 80 ]; then SKIPPED=$((SKIPPED+1)); continue; fi
    low=$(printf '%s' "$file" | tr 'A-Z' 'a-z')
    case "$low" in
      *diagnosis*|*photo*|*image*|*leaf*|*camera*|*upload*) tag="DIAGNOSIS-FLOW" ;;
      *) tag="other" ;;
    esac
    printf '\n[%s] (%s) %s:%s\n' "$label" "$tag" "$file" "$ln"
    show_region "$file" $(( ln > 2 ? ln - 2 : 1 )) $(( ln + 2 ))
  done < "$out"
}

if [ -d "${LIB:-/nonexistent}" ]; then
  scan_hits "dart:io"                              'dart:io'                              '-i'
  scan_hits "File( / File."                       '\bFile[.(]'                           ''
  scan_hits "Directory( / Directory."             '\bDirectory[.(]'                      ''
  scan_hits "Platform."                           '\bPlatform\.'                         ''
  scan_hits "path_provider"                       'path_provider'                        '-i'
  scan_hits "getApplicationDocumentsDirectory"    'getApplicationDocumentsDirectory'     '-i'
  scan_hits "getTemporaryDirectory"               'getTemporaryDirectory'                '-i'
  scan_hits "RandomAccessFile"                    'RandomAccessFile'                     ''
  scan_hits "dart:ffi"                            'dart:ffi'                             '-i'
  scan_hits "Bluetooth"                           'Bluetooth'                            '-i'
  scan_hits "flutter_blue"                        'flutter_blue'                         '-i'
  scan_hits "printing"                            'package:printing|\bPrinting\.'        ''
  scan_hits "Isolate"                             '\bIsolate\b'                          ''
  printf '\n>>> context printed for %s hit(s); %s more hit(s) beyond the 80 cap.\n' "$TOTAL" "$SKIPPED"
fi

# =============================================================================
hdr "4. the diagnosis upload path"
# =============================================================================
if [ -d "${LIB:-/nonexistent}" ]; then
  sub "files containing 'api/v1/diagnosis'"
  grep -rn --include='*.dart' 'api/v1/diagnosis' "$LIB" 2>/dev/null | head -40 || echo "no match"

  sub "files whose name looks like the diagnosis flow"
  find "$LIB" -name '*.dart' 2>/dev/null | grep -iE 'diagnos|photo|image|leaf|camera|upload' | head -40

  sub "files containing MultipartRequest / MultipartFile"
  grep -rln --include='*.dart' -E 'MultipartRequest|MultipartFile' "$LIB" 2>/dev/null | head -20 || echo "no match"

  sub "files mentioning diagnosis in services/ data/ api/ layers"
  for d in "$LIB"/services "$LIB"/data "$LIB"/api "$LIB"/features "$LIB"/src; do
    [ -d "$d" ] && grep -rli --include='*.dart' 'diagnosis' "$d" 2>/dev/null | head -20
  done

  sub "full print of the multipart / diagnosis request files (each under 300 lines)"
  {
    grep -rl --include='*.dart' -E 'MultipartRequest|MultipartFile' "$LIB" 2>/dev/null
    grep -rl --include='*.dart' 'api/v1/diagnosis' "$LIB" 2>/dev/null
  } | sort -u | head -12 > "$TMPD/reqfiles"
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    lines=$(wc -l < "$f" | tr -d ' ')
    printf '\n\n===== %s  (%s lines) =====\n' "$f" "$lines"
    if [ "$lines" -le 300 ]; then
      nl -ba "$f"
    else
      echo "[too long to print whole - showing 30 lines around each multipart/diagnosis call]"
      grep -nE 'MultipartRequest|MultipartFile|api/v1/diagnosis' "$f" | head -8 | while IFS=: read -r ln _rest; do
        echo "----- $f around line $ln -----"
        show_region "$f" $(( ln > 15 ? ln - 15 : 1 )) $(( ln + 15 ))
      done
    fi
  done < "$TMPD/reqfiles"
fi

# =============================================================================
hdr "5. web/ folder and an existing web build"
# =============================================================================
if [ -n "$PROJ" ]; then
  sub "web/ in the project"
  if [ -d "$PROJ/web" ]; then
    ls -la "$PROJ/web" 2>&1 | head -30
    if [ -f "$PROJ/web/index.html" ]; then
      echo "--- web/index.html (first 40 lines) ---"
      nl -ba "$PROJ/web/index.html" | head -40
    fi
  else
    echo "no web/ directory in $PROJ"
  fi

  sub "build/web in the project"
  if [ -d "$PROJ/build/web" ]; then
    du -sh "$PROJ/build/web" 2>/dev/null
    echo "newest file: $(find "$PROJ/build/web" -type f -printf '%TY-%Tm-%Td %TH:%TM  %p\n' 2>/dev/null | sort -r | head -1)"
    echo "file count: $(find "$PROJ/build/web" -type f 2>/dev/null | wc -l)"
    ls -la "$PROJ/build/web" 2>&1 | head -20
    for k in main.dart.js flutter_service_worker.js version.json index.html assets; do
      [ -e "$PROJ/build/web/$k" ] && echo "present: $k" || echo "MISSING: $k"
    done
  else
    echo "no build/web in $PROJ"
  fi
fi

sub "/var/www/plant-disease"
ls -la /var/www/plant-disease 2>&1 | head -25

# =============================================================================
hdr "6. what is running"
# =============================================================================
ps -eo pid,user,etime,args 2>/dev/null | grep -E 'appn\.py|waitress|gunicorn|flask' | grep -v grep | head -15
sub "cwd and HOME of the app process"
for p in $(ps -eo pid,args 2>/dev/null | grep -E 'appn\.py' | grep -v grep | awk '{print $1}' | head -5); do
  echo "pid $p cwd=$(readlink /proc/"$p"/cwd 2>/dev/null)"
  tr '\0' '\n' < /proc/"$p"/environ 2>/dev/null | grep -E '^(HOME|AI_BACKEND|AI_MODEL|OLLAMA_URL)=' | sed 's/^/    /'
done

hdr "done - nothing was changed"
