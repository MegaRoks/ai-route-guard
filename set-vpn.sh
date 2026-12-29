#!/bin/bash
# Выбор VPN для ИИ: sudo ./set-vpn.sh su.ffg.happ
# Аргумент - идентификатор программы из `scutil --nc list`. Служба подхватит его за пару секунд.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Нужны права root: sudo $0 <идентификатор>"; exit 1; }
id=${1:-}
[[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,127}$ ]] || { echo "Неверный идентификатор VPN: $id"; exit 2; }
# В /var/db пишет только root, поэтому без пароля администратора выбор не подменить.
file=/var/db/ai-route-guard.vpn
printf '%s\n' "$id" > "$file.tmp"
chown root:wheel "$file.tmp"; chmod 644 "$file.tmp"; mv -f "$file.tmp" "$file"
echo "VPN для ИИ: $id"
