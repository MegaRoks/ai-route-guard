#!/bin/bash
# Состояние без root: куда сейчас идёт Claude и что видит claude.ai.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
echo "== служба"
launchctl print system/local.ai-route-guard 2>/dev/null | awk '/^\tstate|pid =/ { print; f = 1 } END { exit !f }' ||
  { [ -f /Library/LaunchDaemons/local.ai-route-guard.plist ] && echo "установлена, но не запущена" || echo "не установлена"; }
[ -e "/Library/Application Support/ai-route-guard/paused" ] && echo "защита выключена из приложения, включится при его запуске"
echo "== VPN для ИИ: $(cat /var/db/ai-route-guard.vpn 2>/dev/null || echo su.ffg.happ)"
echo "== маршруты"
netstat -rn -f inet | awk 'NR == 4 || $1 ~ /^160\.79\.10[45]/'
netstat -rn -f inet6 | awk '$1 == "2607:6bc0::/48"'
echo "== куда ядро отправит claude.ai (160.79.104.10)"
route -n get 160.79.104.10 | awk '/interface:|flags:/'
echo "== что видит claude.ai"
curl -s -m 8 https://claude.ai/cdn-cgi/trace | grep -E '^(ip|loc)=' || echo "не отвечает (если VPN для ИИ выключен - так и должно быть)"
echo "== ChatGPT: адресов под защитой, маршрутов /32 по интерфейсам"
[ -f /var/db/ai-route-guard.ips ] && wc -l < /var/db/ai-route-guard.ips | tr -d ' '
[ -f /var/db/ai-route-guard.ips ] && netstat -rn -f inet | awk '
  NR == FNR { s = $1; while (s ~ /\.0$/ && s ~ /\..*\./) sub(/\.0$/, "", s); w[s "/32"] = 1; next }
  $1 in w && $3 !~ /I/ { c[$4]++ } END { for (k in c) print "  " k ": " c[k] }' /var/db/ai-route-guard.ips -
echo "== ChatGPT, IPv6: адресов под защитой, из них закрыто"
[ -f /var/db/ai-route-guard.ips6 ] && netstat -rn -f inet6 | awk '
  NR == FNR { w[$1] = 1; n++; next }
  { sub(/\/128$/, "", $1) } ($1 in w) && $3 ~ /B/ { c++ } END { print n + 0 ", " c + 0 }' /var/db/ai-route-guard.ips6 -
echo "== что видит chatgpt.com и api.openai.com"
for u in chatgpt.com api.openai.com; do printf '%s: ' "$u"; curl -s -m 8 "https://$u/cdn-cgi/trace" | awk -F= '$1 == "ip" || $1 == "loc" { printf "%s ", $0 } END { print "" }'; done
echo "== журнал"
tail -n 8 /var/log/ai-route-guard.log 2>/dev/null
