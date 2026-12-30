#!/bin/bash
# Удаление: sudo ./uninstall.sh - останавливает службу и убирает все её маршруты.
set -u
[ "$(id -u)" = 0 ] || { echo "Нужны права root: sudo $0"; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
/bin/bash "$here/guard.sh" --uninstall || exit 1
echo "Удалено. Claude снова идёт по обычным маршрутам. Журнал оставлен: /var/log/ai-route-guard.log"
