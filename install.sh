#!/bin/bash
# Установка: sudo ./install.sh
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Нужны права root: sudo $0"; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)

# Служба, поставленная из приложения, следит за ним и удаляет себя, если его удалили.
app=""
case "$here" in
  /Volumes/*|*/AppTranslocation/*)
    echo "Сначала перетащите AI Route Guard в папку Applications и запустите оттуда." >&2; exit 1 ;;
  /*.app/Contents/Resources) app=${here%/Contents/Resources} ;;
esac

# Скрипт запускается от root, поэтому копия принадлежит root и недоступна на запись пользователю.
install -d -m 755 -o root -g wheel /usr/local/sbin
install -m 755 -o root -g wheel "$here/guard.sh" /usr/local/sbin/ai-route-guard
install -m 644 -o root -g wheel "$here/local.ai-route-guard.plist" /Library/LaunchDaemons/local.ai-route-guard.plist
# install копирует и метку карантина, если приложение скачано из интернета; службе она ни к чему и может помешать launchd её загрузить.
for f in /usr/local/sbin/ai-route-guard /Library/LaunchDaemons/local.ai-route-guard.plist; do
  xattr -d com.apple.quarantine "$f" 2>/dev/null || true
done
# Каталог для кнопки «Проверить сейчас»: приложение (пользователь из группы admin) создаёт там пустой файл,
# служба только проверяет его наличие и удаляет. Состояние служба пишет в /var/run, куда пишет только root.
install -d -m 775 -o root -g admin "/Library/Application Support/ai-route-guard"
rm -f "/Library/Application Support/ai-route-guard/paused"
if [ -n "$app" ]; then printf '%s\n' "$app" > /var/db/ai-route-guard.app; chmod 644 /var/db/ai-route-guard.app
else rm -f /var/db/ai-route-guard.app; fi

launchctl bootout system/local.ai-route-guard 2>/dev/null || true
launchctl bootstrap system /Library/LaunchDaemons/local.ai-route-guard.plist
sleep 3
echo "Установлено. Журнал: /var/log/ai-route-guard.log"
tail -n 10 /var/log/ai-route-guard.log
