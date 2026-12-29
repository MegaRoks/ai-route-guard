#!/bin/bash
# Удаление: sudo ./uninstall.sh - останавливает службу и убирает все её маршруты.
set -u
[ "$(id -u)" = 0 ] || { echo "Нужны права root: sudo $0"; exit 1; }

launchctl bootout system/local.ai-route-guard 2>/dev/null
# Маршруты ChatGPT служба знает по своему списку адресов - снимает их сама.
[ -f /usr/local/sbin/ai-route-guard ] && /bin/bash /usr/local/sbin/ai-route-guard --cleanup
rm -f /Library/LaunchDaemons/local.ai-route-guard.plist /usr/local/sbin/ai-route-guard /var/db/ai-route-guard.ips /var/db/ai-route-guard.ips6 /var/db/ai-route-guard.vpn
rm -rf "/Library/Application Support/ai-route-guard" /var/run/ai-route-guard

for n in 160.79.104.0/25 160.79.104.128/25 160.79.105.0/25 160.79.105.128/25 160.79.104.0/24 160.79.105.0/24; do
  route -q -n delete -net "$n" >/dev/null 2>&1
done
route -q -n delete -inet6 -net 2607:6bc0::/48 >/dev/null 2>&1
echo "Удалено. Claude снова идёт по обычным маршрутам. Журнал оставлен: /var/log/ai-route-guard.log"
