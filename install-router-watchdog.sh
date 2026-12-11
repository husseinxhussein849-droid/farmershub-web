#!/usr/bin/env bash
# تثبيت/تحديث مراقب راوتر Flybox (HH40V) على سيرفر المحل:
#   curl -fsSL https://web.altaharer.tech/install-router-watchdog.sh | sudo bash
# نفس السطر آمن يتكرر: بيسأل عن اسم المستخدم (Enter = يخلي القديم)
# وكلمة السر بس لو مش محفوظة قبل كده.
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "شغّله بـsudo"; exit 1; }

SCRIPT_URL="https://web.altaharer.tech/router-watchdog.py"
DEST="/usr/local/bin/router-watchdog.py"
ENVD="/etc/router-watchdog"
ENVF="$ENVD/env"
UPDIR="/var/www/plant-disease/uploads"
STATUS_FILE="$UPDIR/fh-wd-74a6f63c021019c6.json"
DISCOVER_FILE="$UPDIR/fh-wd-74a6f63c021019c6-discover.json"

echo "== تحديث السكربت"
curl -fsSL "$SCRIPT_URL" -o "$DEST"
chmod 755 "$DEST"
mkdir -p "$UPDIR"

umask 077
mkdir -p "$ENVD"

CUR_USER=""; CUR_PASS=""
if [ -s "$ENVF" ]; then
  CUR_USER="$(sed -n 's/^ROUTER_USER=//p' "$ENVF" | head -1)"
  CUR_PASS="$(sed -n 's/^ROUTER_PASS=//p' "$ENVF" | head -1)"
fi

NEW_USER="${ROUTER_USER:-}"
NEW_PASS="${ROUTER_PASS:-}"

if [ -r /dev/tty ]; then
  echo "== بيانات الراوتر (من الطرفية مباشرة)"
  if [ -z "$NEW_USER" ]; then
    read -rp "اسم مستخدم الراوتر [${CUR_USER:-admin}]: " NEW_USER < /dev/tty || true
  fi
  if [ -z "$NEW_USER" ]; then NEW_USER="${CUR_USER:-admin}"; fi
  if [ -z "$NEW_PASS" ] && [ -z "$CUR_PASS" ]; then
    read -rsp "كلمة مرور الراوتر: " NEW_PASS < /dev/tty || true
    echo
  fi
else
  echo "== مفيش طرفية تفاعلية: هستخدم الإعدادات المحفوظة زي ما هي"
  NEW_USER="${NEW_USER:-${CUR_USER:-admin}}"
  NEW_PASS="${NEW_PASS:-$CUR_PASS}"
fi

# أي قيمة ما اتقالتش، ناخدها من المحفوظ
NEW_USER="${NEW_USER:-${CUR_USER:-admin}}"
NEW_PASS="${NEW_PASS:-$CUR_PASS}"

if [ -z "$NEW_PASS" ]; then
  echo "محتاج كلمة مرور الراوتر. شغّل السطر من SSH عادي (مش من سكربت) عشان يسألك." >&2
  exit 1
fi

{
  echo "ROUTER=http://192.168.1.1"
  echo "ROUTER_USER=$NEW_USER"
  echo "ROUTER_PASS=$NEW_PASS"
  echo "STATUS_FILE=$STATUS_FILE"
  echo "DISCOVER_FILE=$DISCOVER_FILE"
} > "$ENVF"
chmod 600 "$ENVF"
unset NEW_PASS CUR_PASS

echo "== خدمة systemd"
cat > /etc/systemd/system/router-watchdog.service <<'UNIT'
[Unit]
Description=Router watchdog (Flybox HH40V reboot on internet loss)
After=network-online.target
[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/router-watchdog.py run
Restart=always
RestartSec=30
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable router-watchdog >/dev/null 2>&1 || true
systemctl restart router-watchdog
sleep 2

echo "== اكتشاف واجهة الراوتر والدخول (قراءة فقط، مفيش إعادة تشغيل)"
python3 "$DEST" discover || true

echo
echo "== تم. المستخدم المحفوظ: $NEW_USER"
echo "اللوج:          tail -f /var/log/router-watchdog.log"
echo "فحص الحالة:     sudo python3 $DEST probe"
echo "الاستهلاك:      sudo python3 $DEST usage"
echo "ملف الحالة:     https://api.altaharer.tech/uploads/$(basename "$STATUS_FILE")"
echo "تقرير الاكتشاف: https://api.altaharer.tech/uploads/$(basename "$DISCOVER_FILE")"
