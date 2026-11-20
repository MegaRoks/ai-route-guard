#!/bin/bash
# ai-route-guard: трафик к сети Anthropic (Claude) идёт только через туннель Happ.
# Нет Happ или выход Happ оказался в запрещённой стране - трафик никуда не идёт.
#
# Как устроено (самый узкий маршрут побеждает):
#   160.79.104.0/24, 160.79.105.0/24   -> blackhole       всегда
#   четыре /25 внутри них              -> utun Happ       пока Happ подключён и проверка пройдена
#   160.79.104.0/23 от другого VPN    -> utun10          проигрывает обоим
# Пропал туннель Happ - ядро само удаляет маршруты /25, остаётся blackhole.
#
# ChatGPT/OpenAI живут на общих адресах Cloudflare, поэтому для них маршруты по доменам:
# служба раз в RESOLVE_EVERY секунд узнаёт адреса доменов из OPENAI_DOMAINS и для каждого
# ставит пару /31 -> blackhole (всегда) и два /32 -> utun Happ (пока Happ подключён и проверен).
# Адреса помнятся в STATE и снимаются через IP_TTL после того, как DNS перестал их называть.
# Новый адрес, который приложение узнало раньше службы, до 30 с может идти по старому
# маршруту (другой VPN), но не напрямую: под ним уже стоит маршрут другого VPN или blackhole.
#
# Запуск: от root через launchd (см. install.sh).
# Проверка без изменений: DRY_RUN=1 STATE=/tmp/ips ./guard.sh --once
# Снять все маршруты службы: ./guard.sh --cleanup (вызывает uninstall.sh)

set -u
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

HAPP_BUNDLE="su.ffg.happ"          # по нему ищем сервис Happ в scutil --nc list
DENY_COUNTRIES="RU"                 # выход Happ в этих странах = блокировать Claude
CHECK_URL="https://claude.ai/cdn-cgi/trace"
POLL=2                              # как часто смотреть на туннель, с
CHECK_OK=60                         # как часто перепроверять выход, когда всё хорошо, с
CHECK_BAD=10                        # как часто пробовать снова, пока проверка не прошла, с

# netstat-имя|CIDR для route
BLACKHOLE="160.79.104/24|160.79.104.0/24 160.79.105/24|160.79.105.0/24"
TUNNEL="160.79.104/25|160.79.104.0/25 160.79.104.128/25|160.79.104.128/25 160.79.105/25|160.79.105.0/25 160.79.105.128/25|160.79.105.128/25"
BLACKHOLE6="2607:6bc0::/48"         # IPv6-сеть Anthropic: только blackhole, IPv6 у Happ нет

OPENAI_DOMAINS="chatgpt.com chat.openai.com ab.chatgpt.com ws.chatgpt.com android.chat.openai.com
  ios.chat.openai.com api.openai.com openai.com auth.openai.com auth0.openai.com platform.openai.com
  cdn.oaistatic.com files.oaiusercontent.com sdmntprwestus.oaiusercontent.com sora.com sora.chatgpt.com"
RESOLVE_EVERY=30                    # как часто узнавать адреса доменов, с
IP_TTL=86400                        # сколько помнить адрес после того, как DNS перестал его называть, с
STATE="${STATE:-/var/db/ai-route-guard.ips}"   # строки "ip время_последнего_появления"

# Для приложения в строке меню
STATUS_FILE="${STATUS_FILE:-/var/run/ai-route-guard/status.json}"   # пишет только root, читают все
TRIGGER="${TRIGGER:-/Library/Application Support/ai-route-guard/check-now}"  # приложение создаёт - служба проверяет сразу
APP_PROCESS="AIRouteGuard"
VERSION="2026.11.20"

DRY_RUN="${DRY_RUN:-0}"
BH6_FAILED=""
CUR_PROBLEM=""; pif=""; egress_country=""; egress_ip=""
EXPIRED=""
MODE="${1:-}"
ONCE=0; [ "$MODE" = "--once" ] && ONCE=1

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
R() { if [ "$DRY_RUN" = 1 ]; then echo "  [dry-run] route $*"; else route -q -n "$@" >/dev/null 2>&1; fi; }

happ_uuid() {
  scutil --nc list 2>/dev/null | awk -v b="($HAPP_BUNDLE)" 'index($0, b) {
    for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F-]{36}$/) { print $i; exit } }'
}

# Имя utun Happ, если он подключён; иначе пусто.
happ_if() {
  local uuid st ifc
  uuid=$(happ_uuid); [ -n "$uuid" ] || return 0
  st=$(scutil --nc status "$uuid" 2>/dev/null) || return 0
  [ "$(printf '%s\n' "$st" | head -1)" = "Connected" ] || return 0
  ifc=$(printf '%s\n' "$st" | awk '$1 == "InterfaceName" && $3 ~ /^utun[0-9]+$/ { print $3; exit }')
  [ -n "$ifc" ] && ifconfig "$ifc" >/dev/null 2>&1 && echo "$ifc"
}

# Есть ли в снимке таблицы ($ROUTES) маршрут: $1 - имя как в netstat, $2 - "B" (blackhole), интерфейс или "any".
has_route() {
  printf '%s\n' "$ROUTES" | awk -v d="$1" -v w="$2" '
    $1 == d { if (w == "any" || (w == "B" && $3 ~ /B/) || $4 == w) f = 1 }
    END { exit !f }'
}

ensure_blackhole() {
  local p name cidr
  for p in $BLACKHOLE; do
    name=${p%%|*}; cidr=${p#*|}
    if ! has_route "$name" B; then
      has_route "$name" any && R delete -net "$cidr"
      if R add -net "$cidr" 127.0.0.1 -blackhole; then log "blackhole $cidr поставлен"
      else log "ОШИБКА: не удалось поставить blackhole $cidr"; fi
    fi
  done
  if [ -z "$BH6_FAILED" ] && ! netstat -rn -f inet6 2>/dev/null | awk -v d="$BLACKHOLE6" '$1 == d { f = 1 } END { exit !f }'; then
    if R add -inet6 -net "$BLACKHOLE6" ::1 -blackhole; then log "blackhole $BLACKHOLE6 поставлен"
    else log "не удалось поставить blackhole $BLACKHOLE6 (IPv6), больше не пробую"; BH6_FAILED=1; fi
  fi
}

ensure_tunnel() { # $1 = utunN
  local p name cidr changed=0
  for p in $TUNNEL; do
    name=${p%%|*}; cidr=${p#*|}
    if ! has_route "$name" "$1"; then
      has_route "$name" any && R delete -net "$cidr"
      R add -net "$cidr" -interface "$1" || log "ОШИБКА: не удалось направить $cidr в $1"
      changed=1
    fi
  done
  [ "$changed" = 1 ] && log "Claude -> $1 (Happ)"
}

remove_tunnel() { # $1 = причина
  local p name cidr changed=0
  for p in $TUNNEL; do
    name=${p%%|*}; cidr=${p#*|}
    if has_route "$name" any; then R delete -net "$cidr"; changed=1; fi
  done
  [ "$changed" = 1 ] && log "Claude заблокирован: $1"
}

# "страна ip", которые claude.ai видит при запросе через туннель (curl привязан к интерфейсу,
# поэтому работает и когда маршруты сняты). Пусто - не удалось проверить.
egress_info() {
  curl -s -m 8 --interface "$1" "$CHECK_URL" 2>/dev/null |
    awk -F= '$1 == "loc" { l = $2 } $1 == "ip" { i = $2 } END { if (l != "") print l, i }'
}

denied() { case " $DENY_COUNTRIES " in *" $1 "*) return 0 ;; esac; return 1; }

# --- ChatGPT / OpenAI: маршруты по доменам ---

# Обновляет STATE адресами доменов; адреса старше IP_TTL попадают в EXPIRED.
refresh_ips() { # $1 = сейчас
  local fresh merged
  fresh=$(for d in $OPENAI_DOMAINS; do dscacheutil -q host -a name "$d" 2>/dev/null; done |
    awk '$1 == "ip_address:" && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { print $2 }' | sort -u)
  [ -n "$fresh" ] || return 0   # DNS не ответил - оставляем прежний список
  merged=$( { [ -f "$STATE" ] && cat "$STATE"; printf '%s\n' "$fresh" | awk -v t="$1" '{ print $1, t }'; } |
    awk -v now="$1" -v ttl="$IP_TTL" 'NF >= 2 { if ($2 > last[$1]) last[$1] = $2 }
      END { for (ip in last) print ip, last[ip], (now - last[ip] > ttl ? "x" : "") }')
  EXPIRED=$(printf '%s\n' "$merged" | awk '$3 == "x" { print $1 }')
  printf '%s\n' "$merged" | awk '$3 != "x" { print $1, $2 }' | sort > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
  [ -n "$EXPIRED" ] && log "ChatGPT: снимаю устаревшие адреса: $(echo $EXPIRED)"
}

# Печатает команды route, которые приводят маршруты OpenAI к нужному виду.
# $1 = utun Happ или пусто, $2 = 1 если трафик можно пускать в Happ, $3 = 1 - снять всё (cleanup)
openai_plan() {
  { printf '%s\n' "$ROUTES" | sed 's/^/R /'
    [ -f "$STATE" ] && awk '{ print "S", $1 }' "$STATE"
    printf '%s\n' "$EXPIRED" | awk 'NF { print "E", $1 }'
  } | awk -v ifc="$1" -v ok="$2" -v wipe="${3:-0}" '
    function nsname(ip, len,   s) { s = ip; while (s ~ /\.0$/ && s ~ /\..*\./) sub(/\.0$/, "", s); return s "/" len }
    function base(ip,   o) { split(ip, o, "."); return o[1] "." o[2] "." o[3] "." (o[4] - o[4] % 2) }
    function next1(b,   o) { split(b, o, "."); return o[1] "." o[2] "." o[3] "." (o[4] + 1) }
    function cur(h) { return (h in rif) ? rif[h] : "" }   # без создания пустых ключей в rif
    function drop(b,   n, i, ips, h) {
      n = nsname(b, 31); if (n in rif) print "delete -net " b "/31"
      ips[1] = b; ips[2] = next1(b)
      for (i = 1; i <= 2; i++) { h = nsname(ips[i], 32); if (ifc != "" && cur(h) == ifc) print "delete -net " ips[i] "/32" }
    }
    $1 == "R" { if ($4 !~ /I/) { rif[$2] = $5; rfl[$2] = $4 }; next }
    $1 == "S" { want[base($2)] = 1; next }
    $1 == "E" { gone[base($2)] = 1; next }
    END {
      for (b in want) {
        if (wipe == 1) { drop(b); continue }
        n = nsname(b, 31)
        if (!(n in rif) || rfl[n] !~ /B/) { if (n in rif) print "delete -net " b "/31"; print "add -net " b "/31 127.0.0.1 -blackhole" }
        ips[1] = b; ips[2] = next1(b)
        for (i = 1; i <= 2; i++) {
          h = nsname(ips[i], 32)
          if (ok == 1) { if (cur(h) != ifc) { if (h in rif) print "delete -net " ips[i] "/32"; print "add -net " ips[i] "/32 -interface " ifc } }
          else if (ifc != "" && cur(h) == ifc) print "delete -net " ips[i] "/32"
        }
      }
      for (b in gone) if (!(b in want)) drop(b)
    }'
}

sync_openai() { # $1 = utun Happ или пусто, $2 = 1 если можно в Happ, $3 = 1 - снять всё
  local plan adds dels
  plan=$(openai_plan "$@")
  EXPIRED=""
  [ -n "$plan" ] || return 0
  printf '%s\n' "$plan" | while read -r cmd; do R $cmd || log "ОШИБКА: route $cmd"; done
  adds=$(printf '%s\n' "$plan" | grep -c -- '-interface')
  dels=$(printf '%s\n' "$plan" | grep -c '^delete .*/32')
  if [ "$adds" -gt 0 ]; then log "ChatGPT -> $1 (Happ): $adds адресов"
  elif [ "$dels" -gt 0 ]; then log "ChatGPT заблокирован: сняты $dels маршрутов на Happ"; fi
}

# --- Сторож основного интерфейса ---
# другой VPN держит копию основного сетевого сервиса с OverridePrimary и не всегда обновляет её,
# когда Happ появляется или пропадает. Отсюда два сбоя:
#   - основным числится исчезнувший utun Happ: интернета нет, Happ не может переподключиться;
#   - Happ подключён, но основным остался Wi-Fi: обычный трафик идёт мимо Happ.
# Лечится переподключением другой VPN. Служба делает это сама (не чаще RECONNECT_COOLDOWN,
# не больше RECONNECT_MAX раз подряд) и показывает уведомление. Системные настройки не трогает.
STALE_AFTER="${STALE_AFTER:-6}"     # сколько секунд подряд терпеть сбой, прежде чем действовать
RECONNECT_COOLDOWN=120              # минимум секунд между переподключениями другой VPN
RECONNECT_MAX=3                     # после стольких безуспешных попыток подряд - только уведомление
stale_since=0; stale_notified=0; last_reconnect=0; reconnect_tries=0

as_user() { # запустить команду от имени пользователя, сидящего за компьютером
  local u uid
  u=$(stat -f %Su /dev/console 2>/dev/null)
  [ -n "$u" ] && [ "$u" != root ] || return 1
  uid=$(id -u "$u" 2>/dev/null) || return 1
  launchctl asuser "$uid" sudo -u "$u" "$@"
}

notify() {
  if [ "$DRY_RUN" = 1 ]; then echo "  [dry-run] уведомление: $1"; return 0; fi
  pgrep -x "$APP_PROCESS" >/dev/null 2>&1 && return 0   # приложение запущено - уведомит само
  as_user osascript -e "display notification \"$1\" with title \"ai-route-guard\" sound name \"Basso\"" >/dev/null 2>&1 &
}

othervpn_running() { pgrep -f '/OtherVPN/othervpn' >/dev/null 2>&1; }

# Отключает и снова подключает все подключённые соединения другой VPN. Печатает их имена.
reconnect_othervpn() {
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run]"; return 0; fi
  as_user osascript \
    -e 'tell application "OtherVPN"' \
    -e 'set names to {}' \
    -e 'repeat with c in connections' \
    -e 'if state of c is "Connected" then set end of names to (name of c as text)' \
    -e 'end repeat' \
    -e 'repeat with n in names' -e 'disconnect (contents of n)' -e 'end repeat' \
    -e 'delay 4' \
    -e 'repeat with n in names' -e 'connect (contents of n)' -e 'end repeat' \
    -e 'end tell' \
    -e "set AppleScript's text item delimiters to \", \"" \
    -e 'return names as text' 2>&1
}

check_primary() { # $1 = сейчас, $2 = utun Happ или пусто
  local problem=""
  CUR_PROBLEM=""
  pif=${TEST_PRIMARY:-$(printf 'show State:/Network/Global/IPv4\n' | scutil 2>/dev/null | awk '$1 == "PrimaryInterface" { print $3 }')}
  if [ -n "$pif" ] && ! ifconfig "$pif" >/dev/null 2>&1; then
    problem="основным числится $pif, которого нет - интернета нет"
  elif [ -n "$2" ] && [ -n "$pif" ] && [ "$pif" != "$2" ]; then
    problem="Happ подключён ($2), но основной интерфейс $pif - обычный трафик идёт мимо Happ"
  fi

  if [ -z "$problem" ]; then
    [ "$stale_notified" != 0 ] && log "основной интерфейс снова в порядке: ${pif:-нет}"
    stale_since=0; stale_notified=0; reconnect_tries=0
    return 0
  fi

  CUR_PROBLEM=$problem
  [ "$stale_since" = 0 ] && stale_since=$1
  [ $(($1 - stale_since)) -ge "$STALE_AFTER" ] || return 0

  if othervpn_running && [ "$reconnect_tries" -lt "$RECONNECT_MAX" ] &&
     [ $(($1 - last_reconnect)) -ge "$RECONNECT_COOLDOWN" ]; then
    last_reconnect=$1; reconnect_tries=$((reconnect_tries + 1)); stale_since=0; stale_notified=1
    log "ВНИМАНИЕ: $problem. Переподключаю другой VPN (попытка $reconnect_tries из $RECONNECT_MAX)"
    notify "Сбой сети: $problem. Переподключаю другой VPN."
    ( r=$(reconnect_othervpn); log "другой VPN переподключён: ${r:-нет ответа}" ) &
  elif [ "$stale_notified" = 0 ] || { [ "$reconnect_tries" -ge "$RECONNECT_MAX" ] && [ "$stale_notified" = 1 ]; }; then
    log "ВНИМАНИЕ: $problem. Сам не исправлю - нужна твоя помощь"
    notify "Сбой сети: $problem. Переподключи VPN вручную."
    stale_notified=2
  fi
}

# Состояние для приложения: один JSON, записывается атомарно в каталог, куда пишет только root.
write_status() { # $1 = сейчас, $2 = utun Happ или пусто
  local claude_via total via dir tmp
  if [ "$(route -n get 160.79.104.10 2>/dev/null | grep -c BLACKHOLE)" -gt 0 ]; then claude_via="blackhole"
  else claude_via=$(route -n get 160.79.104.10 2>/dev/null | awk '/interface:/ { print $2 }'); fi
  total=0; via=0
  if [ -f "$STATE" ]; then
    total=$(wc -l < "$STATE" | tr -d ' ')
    # netstat пишет x.y.z.0/32 как x.y.z/32 - приводим имена к его виду
    [ -n "$2" ] && via=$(printf '%s\n' "$ROUTES" | awk -v i="$2" '
      NR == FNR { s = $1; while (s ~ /\.0$/ && s ~ /\..*\./) sub(/\.0$/, "", s); w[s "/32"] = 1; next }
      $1 in w && $3 !~ /I/ && $4 == i { c++ } END { print c + 0 }' "$STATE" -)
  fi
  dir=$(dirname "$STATUS_FILE"); [ -d "$dir" ] || mkdir -p -m 755 "$dir"
  tmp="$STATUS_FILE.tmp"
  printf '{"version":"%s","ts":%s,"happ_if":"%s","verdict":"%s","country":"%s","egress_ip":"%s","primary_if":"%s","othervpn":%s,"claude_via":"%s","openai_total":%s,"openai_via_happ":%s,"problem":"%s","last_fix":%s,"fix_tries":%s}\n' \
    "$VERSION" "$1" "$2" "$verdict" "$egress_country" "$egress_ip" "$pif" "$(othervpn_running && echo true || echo false)" \
    "$claude_via" "$total" "$via" "$CUR_PROBLEM" "$last_reconnect" "$reconnect_tries" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$STATUS_FILE"
}

if [ "$MODE" = "--test-reconnect" ]; then   # sudo ai-route-guard --test-reconnect
  echo "Переподключаю другой VPN так же, как это сделает служба..."
  r=$(reconnect_othervpn); echo "Ответ: ${r:-нет ответа}"
  exit 0
fi

if [ "$MODE" = "--cleanup" ]; then
  ROUTES=$(netstat -rn -f inet 2>/dev/null)
  sync_openai "$(happ_if)" 0 1
  rm -f "$STATE"
  log "маршруты ChatGPT сняты"
  exit 0
fi

prev_if="-"
verdict="unknown"   # unknown | ok | deny
last_check=0
last_resolve=0
log "старт (DENY=$DENY_COUNTRIES, DRY_RUN=$DRY_RUN)"

while :; do
  ROUTES=$(netstat -rn -f inet 2>/dev/null)
  ensure_blackhole
  ifc=$(happ_if)
  now=$(date +%s)

  if [ -e "$TRIGGER" ]; then   # «Проверить сейчас» из приложения; файл только удаляем, не читаем
    rm -f "$TRIGGER"; last_check=0; last_resolve=0; log "проверка по запросу из приложения"
  fi

  if [ "$ifc" != "$prev_if" ]; then
    log "туннель Happ: ${ifc:-нет}"
    # Маршруты на исчезнувший туннель ядро уже удалило само, остался blackhole.
    [ -z "$ifc" ] && [ -n "$prev_if" ] && [ "$prev_if" != "-" ] && log "Claude и ChatGPT заблокированы: Happ не подключён"
    verdict="unknown"; last_check=0
  fi

  if [ -n "$ifc" ]; then
    every=$CHECK_BAD; [ "$verdict" = ok ] && every=$CHECK_OK
    if [ $((now - last_check)) -ge "$every" ]; then
      last_check=$now
      e=$(egress_info "$ifc"); c=${e%% *}; [ -n "$e" ] && egress_ip=${e#* }
      if [ -z "$c" ]; then
        [ "$verdict" = ok ] || log "проверка выхода не удалась, Claude пока заблокирован"
      elif denied "$c"; then
        [ "$verdict" = deny ] || log "ВНИМАНИЕ: через Happ claude.ai видит страну $c"
        verdict="deny"
      else
        [ "$verdict" = ok ] || log "выход Happ: $c"
        verdict="ok"
      fi
      [ -n "$c" ] && egress_country=$c
    fi
    if [ "$verdict" = ok ]; then ensure_tunnel "$ifc"; else remove_tunnel "выход Happ не подтверждён ($verdict)"; fi
  else
    remove_tunnel "Happ не подключён"
  fi

  if [ $((now - last_resolve)) -ge "$RESOLVE_EVERY" ]; then refresh_ips "$now"; last_resolve=$now; fi
  ok=0; [ -n "$ifc" ] && [ "$verdict" = ok ] && ok=1
  sync_openai "$ifc" "$ok"
  check_primary "$now" "$ifc"
  [ -n "$ifc" ] || { egress_country=""; egress_ip=""; }
  write_status "$now" "$ifc"

  prev_if=$ifc
  [ "$ONCE" = 1 ] && break
  sleep "$POLL"
done
