#!/usr/bin/env bash
# تثبيت مراقب راوتر Flybox على سيرفر المحل:
#   curl -fsSL https://web.altaharer.tech/install-router-watchdog.sh | sudo bash
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "شغّله بـsudo"; exit 1; }

SCRIPT_URL="https://web.altaharer.tech/router-watchdog.py"
DEST="/usr/local/bin/router-watchdog.py"
ENVD="/etc/router-watchdog"
STATUS_FILE="/var/www/plant-disease/uploads/fh-wd-74a6f63c021019c6.json"

echo "== تحميل السكربت"
curl -fsSL "$SCRIPT_URL" -o "$DEST"
chmod 755 "$DEST"

echo "== بيانات الراوتر (من الطرفية مباشرة)"
read -rp "اسم مستخدم الراوتر [admin]: " RU < /dev/tty || true
RU="${RU:-admin}"
read -rsp "كلمة مرور الراوتر: " RP < /dev/tty
echo

umask 077
mkdir -p "$ENVD"
{
  echo "ROUTER=http://192.168.1.1"
  echo "ROUTER_USER=$RU"
  echo "ROUTER_PASS=$RP"
  echo "STATUS_FILE=$STATUS_FILE"
} > "$ENVD/env"
chmod 600 "$ENVD/env"
unset RP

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
systemctl enable --now router-watchdog
sleep 2

echo "== فحص الواجهة (بدون إعادة تشغيل)"
python3 "$DEST" probe || true

echo
echo "== تم التثبيت"
echo "الحالة:  systemctl status router-watchdog --no-pager"
echo "اللوج:   tail -f /var/log/router-watchdog.log"
echo "استهلاك: sudo python3 $DEST usage"
echo "ملف الحالة: $STATUS_FILE"
