#!/usr/bin/env bash
# تثبيت/تحديث مراقب راوتر Flybox على سيرفر المحل:
#   curl -fsSL https://web.altaharer.tech/install-router-watchdog.sh | sudo bash
# إعادة تشغيل نفس السطر آمنة: لو الإعدادات موجودة مش هيسأل تاني.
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
if [ -s "$ENVF" ]; then
  echo "== الإعدادات موجودة، مش هنسأل عن بيانات الراوتر"
  RU="$(sed -n 's/^ROUTER_USER=//p' "$ENVF" | head -1)"
  echo "   المستخدم الحالي: ${RU:-(فاضي)}"
else
  echo "== بيانات الراوتر (من الطرفية مباشرة، كلمة السر مش بتظهر)"
  if [ ! -r /dev/tty ]; then
    echo "محتاج طرفية تفاعلية. شغّل السطر من SSH عادي مش من سكربت." >&2
    exit 1
  fi
  RU="${ROUTER_USER:-}"
  if [ -z "$RU" ]; then
    read -rp "اسم مستخدم الراوتر [admin]: " RU < /dev/tty || true
  fi
  RU="${RU:-admin}"
  RP="${ROUTER_PASS:-}"
  if [ -z "$RP" ]; then
    read -rsp "كلمة مرور الراوتر: " RP < /dev/tty
    echo
  fi
  {
    echo "ROUTER=http://192.168.1.1"
    echo "ROUTER_USER=$RU"
    echo "ROUTER_PASS=$RP"
    echo "STATUS_FILE=$STATUS_FILE"
    echo "DISCOVER_FILE=$DISCOVER_FILE"
  } > "$ENVF"
  unset RP
fi
chmod 600 "$ENVF"

echo "== خدمة systemd"
cat > /etc/systemd/system/router-watchdog.service <<'UNIT'
[Unit]
Description=Router watchdog (Flybox reboot on internet loss)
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

echo "== اكتشاف واجهة الراوتر (قراءة فقط، مفيش إعادة تشغيل)"
python3 "$DEST" discover || true
echo "== تجربة الدخول وقراءة الاستهلاك"
python3 "$DEST" usage || true

echo
echo "== تم"
echo "اللوج:      tail -f /var/log/router-watchdog.log"
echo "الحالة:     sudo python3 $DEST probe"
echo "الاستهلاك:  sudo python3 $DEST usage"
echo "ملف الحالة: https://api.altaharer.tech/uploads/$(basename "$STATUS_FILE")"
echo "تقرير الاكتشاف: https://api.altaharer.tech/uploads/$(basename "$DISCOVER_FILE")"
