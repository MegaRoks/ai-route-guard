#!/bin/bash
# Собирает ссылку профиля маршрутизации Happ из config-routing.json для поля
# «Правила маршрутизации» в 3x-ui (Настройки панели -> Подписка -> Happ).
#
#   ./happ/make-link.sh            ссылка onadd (добавить и сразу включить профиль)
#   ./happ/make-link.sh --add      ссылка add (добавить/обновить, выбор профиля у клиента не трогать)
#   ./happ/make-link.sh -f другой.json
#
# Ссылка печатается и копируется в буфер обмена. LastUpdated в ссылке ставится текущим
# временем (сам файл не меняется). Happ обновляет профиль с тем же Name, поэтому после
# смены Name у клиентов появится второй профиль - старый удалить вручную.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
file="$here/config-routing.json"
action="onadd"
while [ $# -gt 0 ]; do
  case "$1" in
    --add) action="add" ;;
    -f) shift; file="$1" ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "Неизвестный параметр: $1" >&2; exit 2 ;;
  esac
  shift
done

b64=$(python3 -I - "$file" <<'PY'
import base64, json, sys, time
path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as f:
        profile = json.load(f)
except json.JSONDecodeError as e:
    sys.exit(f"Ошибка в JSON {path}: строка {e.lineno}, столбец {e.colno}: {e.msg}")
if not isinstance(profile, dict) or not profile.get("Name"):
    sys.exit(f"В {path} нет поля Name - Happ не сможет обновлять профиль")
profile["LastUpdated"] = int(time.time())
compact = json.dumps(profile, ensure_ascii=False, separators=(",", ":"))
print(base64.b64encode(compact.encode("utf-8")).decode("ascii"))
PY
)

link="happ://routing/$action/$b64"
echo "$link"
if command -v pbcopy >/dev/null 2>&1; then
  printf '%s' "$link" | pbcopy
  echo "Скопировано в буфер обмена ($action, ${#link} символов). Вставь в 3x-ui и обнови подписку в Happ." >&2
fi
