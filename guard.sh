#!/bin/bash
# ai-route-guard: трафик к сети Anthropic (Claude) идёт только через туннель выбранного VPN.
# По умолчанию это Happ, и дальше в комментариях он так и назван.
# Нет Happ или выход Happ оказался в запрещённой стране - трафик никуда не идёт.
#
# Как устроено (самый узкий маршрут побеждает):
#   160.79.104.0/24, 160.79.105.0/24   -> blackhole       всегда
#   четыре /25 внутри них              -> utun Happ       пока Happ подключён и проверка пройдена
#   160.79.104.0/23 от другого VPN     -> utunN           проигрывает обоим
# Пропал туннель Happ - ядро само удаляет маршруты /25, остаётся blackhole.
#
# ChatGPT/OpenAI живут на общих адресах Cloudflare, поэтому для них маршруты по доменам:
# служба раз в RESOLVE_EVERY секунд узнаёт адреса доменов из OPENAI_DOMAINS и для каждого
# ставит пару /31 -> blackhole (всегда) и два /32 -> utun Happ (пока Happ подключён и проверен).
# IPv6-адреса этих доменов просто закрываются: /128 -> blackhole (IPv6 у Happ нет), список в STATE6.
# Адреса помнятся в STATE и снимаются через IP_TTL после того, как DNS перестал их называть.
# Новый адрес, который приложение узнало раньше службы, до 30 с может идти по старому
# маршруту (через другой VPN или напрямую).
#
# Запуск: от root через launchd (см. install.sh).
# Проверка без изменений: DRY_RUN=1 STATE=/tmp/ips ./guard.sh --once
# Удалить службу и все её маршруты: ./guard.sh --uninstall (вызывает uninstall.sh)
# Если службу поставили из приложения и его удалили, служба через GONE_AFTER секунд удаляет себя сама.

set -u
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

DEFAULT_VPN="su.ffg.happ"          # Happ: через него пускаем ИИ, пока не выбран другой VPN
VPN_FILE="${VPN_FILE:-/var/db/ai-route-guard.vpn}"   # выбранный VPN, идентификатор из scutil --nc list
DENY_COUNTRIES="RU"                 # выход Happ в этих странах = блокировать Claude
CHECK_HOST="claude.ai"              # по его /cdn-cgi/trace узнаём страну и адрес выхода
BYPASS_HOSTS="claude.ai chatgpt.com" # по ним проверяем, не идёт ли ИИ в обход маршрутов
BYPASS_EVERY=60                     # как часто это проверять, с
POLL=2                              # как часто смотреть на туннель, с
CHECK_OK=60                         # как часто перепроверять выход, когда всё хорошо, с
CHECK_BAD=10                        # как часто пробовать снова, пока проверка не прошла, с
CHECK_FAILS=3                       # после стольких неудачных проверок подряд прежний «ok» больше не действует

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
STATE6="${STATE6:-${STATE}6}"                  # то же для IPv6

# Для приложения в строке меню
STATUS_FILE="${STATUS_FILE:-/var/run/ai-route-guard/status.json}"   # пишет только root, читают все
TRIGGER="${TRIGGER:-/Library/Application Support/ai-route-guard/check-now}"  # приложение создаёт - служба проверяет сразу
PAUSE_FILE="${PAUSE_FILE:-/Library/Application Support/ai-route-guard/paused}"  # есть файл - защита выключена из приложения
APP_FILE="${APP_FILE:-/var/db/ai-route-guard.app}"   # где лежит приложение; пишет install.sh, без приложения файла нет
GONE_AFTER="${GONE_AFTER:-600}"     # сколько приложения не должно быть, прежде чем служба удалит себя, с
APP_PROCESS="AIRouteGuard"
APP_ID="local.ai-route-guard.menubar"
LABEL="local.ai-route-guard"
VERSION="2026.12.35"                # отсюда же версию берёт app/build.sh

LOG_FILE="/var/log/ai-route-guard.log"   # тот же путь, что в plist
LOG_MAX=1048576                     # больше - журнал уходит в .1, начинается новый, байт

DRY_RUN="${DRY_RUN:-0}"
BH6_FAILED=""
CUR_PROBLEM=""; pif=""; egress_country=""; egress_ip=""
VPN_ID=""; VPN_LABEL=""; VPN_FOUND=0; VPN_IF=""
EXPIRED=""; EXPIRED6=""; OPEN6=0; OPEN6_LOGGED=0
MODE="${1:-}"
ONCE=0; [ "$MODE" = "--once" ] && ONCE=1

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

# launchd держит журнал открытым, поэтому после переименования служба сама переходит на новый файл.
rotate_log() {
  [ "$DRY_RUN" = 0 ] && [ -z "$MODE" ] && [ ! -t 1 ] || return 0
  [ "$(stat -f %z "$LOG_FILE" 2>/dev/null || echo 0)" -gt "$LOG_MAX" ] || return 0
  mv -f "$LOG_FILE" "$LOG_FILE.1" && exec >> "$LOG_FILE" 2>&1
  log "журнал начат заново, прежний - $LOG_FILE.1"
}

R() { if [ "$DRY_RUN" = 1 ]; then echo "  [dry-run] route $*"; else route -q -n "$@" >/dev/null 2>&1; fi; }

# VPN для ИИ выбирают в приложении (set-vpn.sh, нужен пароль). Нет файла или он испорчен - Happ.
load_vpn() {
  local id=""
  [ -f "$VPN_FILE" ] && read -r id < "$VPN_FILE"
  [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,127}$ ]] || id=$DEFAULT_VPN
  [ "$id" = "$VPN_ID" ] && return 0
  [ -n "$VPN_ID" ] && log "VPN для ИИ: $id (был $VPN_ID)"
  VPN_ID=$id; VPN_LABEL=$id; [ "$id" = "$DEFAULT_VPN" ] && VPN_LABEL="Happ"
  return 0
}

# Сервисы выбранного VPN. Сверяем последнее поле: имя в кавычках программа задаёт сама и может вписать туда что угодно.
vpn_uuids() {
  scutil --nc list 2>/dev/null | awk -v b="[VPN:$VPN_ID]" '$NF == b {
    for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F-]{36}$/) { print $i; break } }'
}

# Находит туннель выбранного VPN: VPN_FOUND=1, если macOS его знает; VPN_IF - имя utun, если он подключён.
find_vpn() {
  local uuid st i
  VPN_FOUND=0; VPN_IF=""
  for uuid in $(vpn_uuids); do
    VPN_FOUND=1
    st=$(scutil --nc status "$uuid" 2>/dev/null) || continue
    [ "$(printf '%s\n' "$st" | head -1)" = "Connected" ] || continue
    i=$(printf '%s\n' "$st" | awk '$1 == "InterfaceName" && $3 ~ /^utun[0-9]+$/ { print $3; exit }')
    [ -n "$i" ] && ifconfig "$i" >/dev/null 2>&1 && { VPN_IF=$i; return 0; }
  done
  return 0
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
  [ "$changed" = 1 ] && log "Claude -> $1 ($VPN_LABEL)"
}

remove_tunnel() { # $1 = причина
  local p name cidr changed=0
  for p in $TUNNEL; do
    name=${p%%|*}; cidr=${p#*|}
    if has_route "$name" any; then R delete -net "$cidr"; changed=1; fi
  done
  [ "$changed" = 1 ] && log "Claude заблокирован: $1"
}

# "страна ip", которые видит сайт. Пусто - не ответил. Ответ приходит из сети и попадает в журнал,
# JSON и уведомление, поэтому берём только то, что похоже на страну и адрес.
probe() { # $1 = сайт, $2 = сколько ждать, с; остальное - параметры curl
  local host=$1 t=$2; shift 2
  curl -s -m "$t" "$@" "https://$host/cdn-cgi/trace" 2>/dev/null |
    awk -F= '$1 == "loc" && $2 ~ /^[A-Z0-9][A-Z0-9]$/ { l = $2 } $1 == "ip" && $2 ~ /^[0-9a-f.:]+$/ { i = $2 }
      END { if (l != "" && i != "") print l, i }'
}

# Выход Happ. curl привязан к интерфейсу, поэтому работает и когда маршруты сняты.
egress_info() { probe "$CHECK_HOST" 8 --interface "$1"; }

denied() { case " $DENY_COUNTRIES " in *" $1 "*) return 0 ;; esac; return 1; }

# --- ChatGPT / OpenAI: маршруты по доменам ---

# Обновляет STATE и STATE6 адресами доменов; адреса старше IP_TTL попадают в EXPIRED и EXPIRED6.
refresh_ips() { # $1 = сейчас
  local answers
  answers=$(for d in $OPENAI_DOMAINS; do dscacheutil -q host -a name "$d" 2>/dev/null; done)
  merge_ips "$1" "$STATE" "$(printf '%s\n' "$answers" |
    awk '$1 == "ip_address:" && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { print $2 }' | sort -u)"
  EXPIRED=$GONE
  # ::ffff:a.b.c.d - это IPv4 в записи IPv6, его закрывают маршруты IPv4
  merge_ips "$1" "$STATE6" "$(printf '%s\n' "$answers" |
    awk '$1 == "ipv6_address:" && $2 ~ /^[23][0-9a-f]*:[0-9a-f:]+$/ { print $2 }' | sort -u)"
  EXPIRED6=$GONE
}

# Дописывает адреса в файл списка и убирает устаревшие; их печатает в переменную GONE.
merge_ips() { # $1 = сейчас, $2 = файл, $3 = адреса из DNS
  local merged
  GONE=""
  [ -n "$3" ] || return 0   # DNS не ответил - оставляем прежний список
  merged=$( { [ -f "$2" ] && cat "$2"; printf '%s\n' "$3" | awk -v t="$1" '{ print $1, t }'; } |
    awk -v now="$1" -v ttl="$IP_TTL" 'NF >= 2 { if ($2 > last[$1]) last[$1] = $2 }
      END { for (ip in last) print ip, last[ip], (now - last[ip] > ttl ? "x" : "") }')
  GONE=$(printf '%s\n' "$merged" | awk '$3 == "x" { print $1 }')
  printf '%s\n' "$merged" | awk '$3 != "x" { print $1, $2 }' | sort > "$2.tmp" && mv "$2.tmp" "$2"
  [ -n "$GONE" ] && log "ChatGPT: снимаю устаревшие адреса: $(echo $GONE)"
  return 0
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
      for (i = 1; i <= 2; i++) { h = nsname(ips[i], 32); if (h in rif) print "delete -net " ips[i] "/32" }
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
          # нельзя в Happ - снимаем /32 на любой интерфейс, даже если Happ уже не называет свой
          else if (h in rif) print "delete -net " ips[i] "/32"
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
  if [ "${3:-0}" = 1 ]; then log "маршруты ChatGPT сняты"; return 0; fi
  adds=$(printf '%s\n' "$plan" | grep -c -- '-interface')
  dels=$(printf '%s\n' "$plan" | grep -c '^delete .*/32')
  if [ "$adds" -gt 0 ]; then log "ChatGPT -> $1 ($VPN_LABEL): $adds адресов"
  elif [ "$dels" -gt 0 ]; then log "ChatGPT заблокирован: сняты $dels маршрутов на $VPN_LABEL"; fi
  [ "$DRY_RUN" = 1 ] || ROUTES=$(netstat -rn -f inet 2>/dev/null)   # write_status считает уже новые маршруты
}

# Печатает команды route для IPv6-адресов OpenAI: каждый известный адрес -> blackhole.
openai6_plan() { # $1 = таблица маршрутов IPv6, $2 = 1 - снять всё (cleanup)
  { printf '%s\n' "$1" | sed 's/^/R /'
    [ -f "$STATE6" ] && awk '{ print "S", $1 }' "$STATE6"
    printf '%s\n' "$EXPIRED6" | awk 'NF { print "E", $1 }'
  } | awk -v wipe="${2:-0}" '
    $1 == "R" { sub(/\/128$/, "", $2); if ($4 !~ /I/) rfl[$2] = $4; next }
    $1 == "S" { want[$2] = 1; next }
    $1 == "E" { gone[$2] = 1; next }
    END {
      for (a in want) {
        has = (a in rfl); bh = has && rfl[a] ~ /B/
        if (wipe == 1) { if (bh) print "delete -inet6 -host " a; continue }
        if (bh) continue
        if (has) print "delete -inet6 -host " a
        print "add -inet6 -host " a " ::1 -blackhole"
      }
      for (a in gone) if (!(a in want) && (a in rfl) && rfl[a] ~ /B/) print "delete -inet6 -host " a
    }'
}

# OPEN6 - сколько IPv6-адресов закрыть не удалось; попытки повторяются, в журнал - только изменения.
sync_openai6() { # $1 = 1 - снять всё
  local plan adds cmd
  OPEN6=0
  plan=$(openai6_plan "$(netstat -rn -f inet6 2>/dev/null)" "${1:-0}")
  EXPIRED6=""
  if [ -n "$plan" ]; then
    adds=0
    while read -r cmd; do
      if R $cmd; then case "$cmd" in add*) adds=$((adds + 1)) ;; esac
      else case "$cmd" in add*) OPEN6=$((OPEN6 + 1)) ;; esac; fi
    done <<< "$plan"
    [ "$adds" -gt 0 ] && log "ChatGPT: закрыто IPv6-адресов: $adds"
  fi
  if [ "$OPEN6" != "$OPEN6_LOGGED" ]; then
    [ "$OPEN6" -gt 0 ] && log "ОШИБКА: не удалось закрыть IPv6-адресов ChatGPT: $OPEN6, пробую дальше"
    OPEN6_LOGGED=$OPEN6
  fi
}

# --- Чужие узкие маршруты ---
# Другой VPN может добавить маршрут уже наших, и тогда выиграет он. Такие маршруты к Claude и ChatGPT снимаем.
# Маршрут к одному адресу netstat пишет без маски: 160.79.104.10. Записи с флагом I привязаны
# к интерфейсу и на обычный трафик не влияют, с флагом B - blackhole.
foreign_plan() { # $1 = таблица IPv4, $2 = таблица IPv6, $3 = utun Happ или пусто, $4 = 1 если можно в Happ
  { [ -f "$STATE" ] && awk '{ print "S", $1 }' "$STATE"
    printf '%s\n' "$1" | sed 's/^/R /'; printf '%s\n' "$2" | sed 's/^/6 /'
  } | awk -v ifc="$3" -v ok="$4" -v own6="$BLACKHOLE6" '
    $1 == "S" { want[$2] = 1; next }
    $4 ~ /[IB]/ || (ok == 1 && $5 == ifc) { next }
    $1 == "6" && $2 ~ /^2607:6bc0:(:|0+:)/ && $2 != own6 {
      print "delete -inet6 " ($2 ~ /\// ? "-net " : "-host ") $2 "|" $2 " через " $5; next }
    $1 == "R" && $2 ~ /^[0-9]+\./ {
      host = ($2 !~ /\//); split($2, p, "/"); n = split(p[1], o, ".")
      if (host && n != 4) next
      len = host ? 32 : p[2]; ip = p[1]; for (; n < 4; n++) ip = ip ".0"
      claude = (o[1] == 160 && o[2] == 79 && (o[3] == 104 || o[3] == 105) && len > 25)
      if (claude || (host && ip in want)) print "delete " (host ? "-host " ip : "-net " ip "/" len) "|" ip "/" len " через " $5
    }'
}

foreign_seen=""; foreign_ts=0
drop_foreign() { # $1 = сейчас, $2 = utun Happ или пусто, $3 = 1 если можно в Happ
  local plan cmd list failed=0
  plan=$(foreign_plan "$ROUTES" "$(netstat -rn -f inet6 2>/dev/null)" "$2" "$3")
  [ -n "$plan" ] || return 0
  while read -r cmd; do R ${cmd%%|*} || failed=$((failed + 1)); done <<< "$plan"
  [ "$DRY_RUN" = 1 ] || ROUTES=$(netstat -rn -f inet 2>/dev/null)
  # VPN может возвращать маршрут снова и снова: об одном и том же пишем не чаще раза в 10 минут
  list=$(printf '%s\n' "$plan" | cut -d'|' -f2 | sort)
  if [ "$list" != "$foreign_seen" ] || [ $(($1 - foreign_ts)) -ge 600 ]; then
    log "снят чужой маршрут к ИИ: $(printf '%s\n' "$list" | head -3 | paste -sd, -) (всего $(printf '%s\n' "$list" | wc -l | tr -d ' '), не удалось снять: $failed)"
    foreign_seen=$list; foreign_ts=$1
  fi
}

# --- Обход таблицы маршрутов ---
# Прокси и некоторые VPN перехватывают трафик раньше маршрутов. Снять это служба не может, только заметить:
# обычный запрос к ИИ должен выходить там же, где Happ, а без Happ - не проходить совсем.
# VPN, который перехватывает только отдельные приложения, так не увидеть: запрос делает сама служба.
BYPASS=""; bypass_hits=0; last_bypass=0
happ_ips=""                         # адреса выхода, которые видели через этот туннель Happ

system_proxy() { # прокси из настроек macOS: браузеры и приложения ходят через него
  scutil --proxy 2>/dev/null | awk '{ v[$1] = $3 } END {
    if (v["HTTPSEnable"] == 1) u = "http://" v["HTTPSProxy"] ":" v["HTTPSPort"]
    else if (v["SOCKSEnable"] == 1) u = "socks5h://" v["SOCKSProxy"] ":" v["SOCKSPort"]
    if (u ~ /^[a-z0-9]+:\/\/[A-Za-z0-9.:-]+$/) print u }'
}

check_bypass() { # $1 = сейчас, $2 = utun Happ или пусто, $3 = 1 если можно в Happ
  local every=$BYPASS_EVERY proxy res found="" h loc ip r
  [ "$bypass_hits" -gt 0 ] && every=$CHECK_BAD
  [ $(($1 - last_bypass)) -ge "$every" ] || return 0
  last_bypass=$1
  proxy=$(system_proxy)
  res=$(for h in $BYPASS_HOSTS; do ( r=$(probe "$h" 5 ${proxy:+-x "$proxy"}); [ -n "$r" ] && echo "$h $r" ) & done; wait)
  while read -r h loc ip; do
    [ -n "$h" ] || continue
    if [ "$3" = 1 ]; then
      case " $egress_ip $happ_ips " in *" $ip "*) continue ;; esac
      # У Happ может быть несколько адресов выхода: спрашиваем тот же сайт через туннель
      r=$(probe "$h" 5 --interface "$2"); [ -n "$r" ] && happ_ips="$happ_ips ${r#* }"
      [ "${r#* }" = "$ip" ] && continue
    fi
    found="$h видит $ip ($loc)"; break
  done <<< "$res"

  if [ -z "$found" ]; then
    [ -n "$BYPASS" ] && log "ИИ больше не идёт в обход $VPN_LABEL"
    BYPASS=""; bypass_hits=0
    return 0
  fi
  bypass_hits=$((bypass_hits + 1))   # одному расхождению не верим, перепроверяем через CHECK_BAD
  [ "$bypass_hits" -ge 2 ] || return 0
  if [ -z "$BYPASS" ]; then
    log "ВНИМАНИЕ: ИИ идёт в обход $VPN_LABEL: $found${proxy:+, в системе включён прокси $proxy}"
    notify "ИИ идёт мимо $VPN_LABEL: $found. Отключите другой VPN или прокси."
  fi
  BYPASS=$found
}

# --- Сторож основного интерфейса ---
# VPN-клиент может оставить основным интерфейс, которого уже нет: тогда интернета нет совсем.
# Служба это замечает и сообщает, но чужие VPN и системные настройки не трогает.
# Основной интерфейс не Happ - не сбой: обычный трафик может идти через другой VPN, ИИ всё равно идёт через Happ.
STALE_AFTER="${STALE_AFTER:-6}"     # сколько секунд подряд терпеть сбой, прежде чем сообщить
stale_since=0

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

check_primary() { # $1 = сейчас
  pif=${TEST_PRIMARY:-$(printf 'show State:/Network/Global/IPv4\n' | scutil 2>/dev/null | awk '$1 == "PrimaryInterface" { print $3 }')}
  if [ -z "$pif" ] || ifconfig "$pif" >/dev/null 2>&1; then
    [ -n "$CUR_PROBLEM" ] && log "основной интерфейс снова в порядке: ${pif:-нет}"
    stale_since=0; CUR_PROBLEM=""
    return 0
  fi
  [ "$stale_since" = 0 ] && stale_since=$1
  [ $(($1 - stale_since)) -ge "$STALE_AFTER" ] || return 0
  if [ -z "$CUR_PROBLEM" ]; then
    CUR_PROBLEM="основным числится $pif, которого уже нет - интернет не работает"
    log "ВНИМАНИЕ: $CUR_PROBLEM"
    notify "Сбой сети: $CUR_PROBLEM. Переподключите VPN."
  fi
}

# happ_if и openai_via_happ названы по-старому, чтобы не ломать приложение прежней версии: это выбранный VPN.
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
  printf '{"version":"%s","ts":%s,"happ_if":"%s","verdict":"%s","country":"%s","egress_ip":"%s","primary_if":"%s","claude_via":"%s","openai_total":%s,"openai_via_happ":%s,"openai6_open":%s,"problem":"%s","bypass":"%s","vpn_id":"%s","vpn_found":%s,"paused":%s}\n' \
    "$VERSION" "$1" "$2" "$verdict" "$egress_country" "$egress_ip" "$pif" \
    "$claude_via" "$total" "$via" "$OPEN6" "$CUR_PROBLEM" "$BYPASS" "$VPN_ID" "$([ "$VPN_FOUND" = 1 ] && echo true || echo false)" \
    "$([ "$paused" = 1 ] && echo true || echo false)" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$STATUS_FILE"
}

# --- Выключение и удаление ---

X() { if [ "$DRY_RUN" = 1 ]; then echo "  [dry-run] $*"; else "$@"; fi; }

# Снимает все маршруты службы. Список адресов ChatGPT остаётся: пригодится, когда защиту включат снова.
cleanup_routes() {
  local p
  ROUTES=$(netstat -rn -f inet 2>/dev/null)
  sync_openai "" 0 1
  sync_openai6 1
  for p in $TUNNEL $BLACKHOLE; do has_route "${p%%|*}" any && R delete -net "${p#*|}"; done
  R delete -inet6 -net "$BLACKHOLE6"
  return 0
}

remove_files() { # пути постоянные, чтобы переменные окружения не увели rm в другое место
  X rm -f "/Library/LaunchDaemons/$LABEL.plist" /usr/local/sbin/ai-route-guard \
    /var/db/ai-route-guard.ips /var/db/ai-route-guard.ips6 /var/db/ai-route-guard.vpn /var/db/ai-route-guard.app
  X rm -rf "/Library/Application Support/ai-route-guard" /var/run/ai-route-guard
}

# Приложение удалили: убираем всё, что от него осталось. Последняя команда завершает и саму службу.
remove_self() {
  local f
  log "приложения нет $app_gone с, удаляю службу"
  cleanup_routes
  remove_files
  for f in /Users/*/Library/LaunchAgents/$LABEL.app.plist; do [ -f "$f" ] && X rm -f "$f"; done
  X rm -f "$LOG_FILE" "$LOG_FILE.1"
  if [ "$DRY_RUN" = 0 ]; then as_user defaults delete "$APP_ID" >/dev/null 2>&1; fi
  notify "AI Route Guard удалён вместе со службой. Claude и ChatGPT больше не защищены."
  sleep 3   # уведомление показывает отдельный процесс, даём ему успеть
  X launchctl bootout "system/$LABEL"
  exit 0
}

# Считаем только время, когда служба работала: за ночь во сне приложение могли просто не успеть заменить.
app_gone=0; app_tick=0
check_app() { # $1 = сейчас
  local app="" step
  [ -f "$APP_FILE" ] && IFS= read -r app < "$APP_FILE"
  [[ "$app" == /*.app ]] || return 0
  step=$(($1 - app_tick)); app_tick=$1
  [ "$step" -ge 0 ] || step=0
  [ "$step" -le 30 ] || step=30
  # Нет самой папки - скорее всего, не подключён диск. Запущено - значит, приложение перенесли.
  if [ -d "$app" ] || [ ! -d "${app%/*}" ] || pgrep -x "$APP_PROCESS" >/dev/null 2>&1; then
    [ "$app_gone" -gt 0 ] && log "приложение снова на месте"
    app_gone=0
    return 0
  fi
  if [ "$app_gone" = 0 ]; then
    app_gone=1; log "приложения нет в $app; если не вернётся за $GONE_AFTER с, служба удалит себя"
    return 0
  fi
  app_gone=$((app_gone + step))
  [ "$app_gone" -lt "$GONE_AFTER" ] || remove_self
}

paused=0
case "$MODE" in
  --cleanup)   # так службу снимает uninstall.sh прежних версий
    cleanup_routes; X rm -f "$STATE" "$STATE6"; exit 0 ;;
  --uninstall)
    X launchctl bootout "system/$LABEL" 2>/dev/null
    # Пока служба завершается, она может вернуть маршруты, поэтому ждём её остановки
    for i in 1 2 3 4 5 6 7 8 9 10; do launchctl print "system/$LABEL" >/dev/null 2>&1 || break; sleep 1; done
    cleanup_routes; remove_files; exit 0 ;;
esac

prev_if="-"
verdict="unknown"   # unknown | ok | deny
last_check=0
check_fails=0         # неудачных проверок выхода подряд
last_resolve=0
load_vpn
log "старт (VPN=$VPN_LABEL, DENY=$DENY_COUNTRIES, DRY_RUN=$DRY_RUN)"

while :; do
  now=$(date +%s)
  check_app "$now"
  load_vpn

  if [ -e "$PAUSE_FILE" ]; then   # «Выключить и выйти» в приложении; при запуске оно файл удаляет
    if [ "$paused" = 0 ]; then
      paused=1; cleanup_routes
      verdict="unknown"; egress_country=""; egress_ip=""; CUR_PROBLEM=""; BYPASS=""; bypass_hits=0
      log "защита выключена из приложения"
    fi
    write_status "$now" ""
    [ "$ONCE" = 1 ] && break
    sleep "$POLL"
    continue
  fi
  if [ "$paused" = 1 ]; then
    paused=0; prev_if="-"; last_resolve=0; log "защита снова включена"
  fi

  ROUTES=$(netstat -rn -f inet 2>/dev/null)
  ensure_blackhole
  find_vpn; ifc=$VPN_IF

  if [ -e "$TRIGGER" ]; then   # «Проверить сейчас» из приложения; файл только удаляем, не читаем
    rm -f "$TRIGGER"; last_check=0; last_resolve=0; last_bypass=0; log "проверка по запросу из приложения"
  fi

  if [ "$ifc" != "$prev_if" ]; then
    log "туннель $VPN_LABEL: ${ifc:-нет}"
    # Маршруты на исчезнувший туннель ядро уже удалило само, остался blackhole.
    [ -z "$ifc" ] && [ -n "$prev_if" ] && [ "$prev_if" != "-" ] && log "Claude и ChatGPT заблокированы: $VPN_LABEL не подключён"
    verdict="unknown"; last_check=0; check_fails=0; last_bypass=0; happ_ips=""
  fi

  if [ -n "$ifc" ]; then
    every=$CHECK_BAD; [ "$verdict" = ok ] && [ "$check_fails" = 0 ] && every=$CHECK_OK
    if [ $((now - last_check)) -ge "$every" ]; then
      last_check=$now
      e=$(egress_info "$ifc"); c=${e%% *}; [ -n "$e" ] && egress_ip=${e#* }
      if [ -z "$c" ]; then
        # Одиночный сбой прощаем. Потом «ok» снимаем; «deny» остаётся, он и так блокирует.
        check_fails=$((check_fails + 1))
        if [ "$verdict" = ok ] && [ "$check_fails" -ge "$CHECK_FAILS" ]; then
          verdict="unknown"; egress_country=""; egress_ip=""
          log "ВНИМАНИЕ: выход $VPN_LABEL не удалось проверить $check_fails раз подряд, блокирую Claude и ChatGPT"
        elif [ "$check_fails" = 1 ]; then
          if [ "$verdict" = ok ]; then log "проверка выхода не удалась, повторю через $CHECK_BAD с"
          else log "проверка выхода не удалась, Claude и ChatGPT пока заблокированы"; fi
        fi
      elif denied "$c"; then
        [ "$verdict" = deny ] || log "ВНИМАНИЕ: через $VPN_LABEL claude.ai видит страну $c"
        verdict="deny"
      else
        [ "$verdict" = ok ] || log "выход $VPN_LABEL: $c"
        verdict="ok"
      fi
      [ -n "$c" ] && { egress_country=$c; check_fails=0; }
    fi
    if [ "$verdict" = ok ]; then ensure_tunnel "$ifc"; else remove_tunnel "выход $VPN_LABEL не подтверждён ($verdict)"; fi
  else
    remove_tunnel "$VPN_LABEL не подключён"
  fi

  ok=0; [ -n "$ifc" ] && [ "$verdict" = ok ] && ok=1
  [ -n "$ifc" ] || { egress_country=""; egress_ip=""; }
  sync_openai "$ifc" "$ok"
  # Без сети DNS отвечает долго, поэтому маршруты и состояние обновляем до него
  [ "$ifc" != "$prev_if" ] && write_status "$now" "$ifc"

  if [ $((now - last_resolve)) -ge "$RESOLVE_EVERY" ]; then
    rotate_log; refresh_ips "$now"; last_resolve=$now
    sync_openai "$ifc" "$ok"
  fi
  sync_openai6
  drop_foreign "$now" "$ifc" "$ok"
  check_bypass "$now" "$ifc" "$ok"
  check_primary "$now"
  write_status "$now" "$ifc"

  prev_if=$ifc
  [ "$ONCE" = 1 ] && break
  sleep "$POLL"
done
