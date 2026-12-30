#!/bin/sh
# Установщик: Xray с балансерами из подписки Remnawave + SSClash (Mihomo)
#
# Установка:
#   wget -qO- https://raw.githubusercontent.com/Connecta-VPS/ConnectaRouter/main/install.sh | sh -s -- 'ССЫЛКА_ПОДПИСКИ'
# Сменить подписку: запустить ту же команду с новой ссылкой.
# Свои исключения (без VPN): connecta add сайт.ru | connecta del сайт.ru | connecta list
# Удаление:
#   wget -qO- https://raw.githubusercontent.com/Connecta-VPS/ConnectaRouter/main/install.sh | sh -s -- uninstall
#
# АВТООБНОВЛЕНИЕ: роутеры раз в сутки (ночью) проверяют этот файл на GitHub.
# Чтобы обновление доехало до всех — УВЕЛИЧЬТЕ число VERSION ниже (например, дата + номер).
# Если после обновления VPN на роутере не заработает, роутер сам откатится на прошлую версию.

VERSION=2026123001

# Тариф «Роутеры»: 0 — проверка выключена (работает любая подписка), 1 — включена.
# Включайте (и повышайте VERSION), когда тариф, бот и объявление для клиентов готовы.
PLAN_CHECK=0
PLAN_URL="connecta.art"

set -e

SUB_URL="$1"
DIR=/etc/xray-sub
CLASH_DIR=/opt/clash

say() { echo ">>> $*"; }
die() { echo "!!! $*" >&2; exit 1; }

# Всё тело скрипта лежит в функции main: оболочка читает файл целиком ещё до запуска,
# поэтому при установке через «wget | sh» никакая команда не сможет «съесть» остаток скрипта из stdin.
main() {

# Скрипты записываем через временный файл и mv: старый скрипт, который сейчас выполняется
# (например, connecta update), продолжает читать прежний файл, а не обрывается на середине новой версии.
put() { cat > "$1.new" && chmod +x "$1.new" && mv "$1.new" "$1"; }

# Установщик, обновление и ручная смена режима не должны перезапускать
# службы одновременно. Дочерние сценарии наследуют владельца операции.
# Скрипт отката общий для ошибки, прерванной загрузки и явного удаления.
FIRST=0
OWN_LOCK=0
if [ -z "$CONNECTA_OWNER" ]; then
  mkdir /tmp/connecta-service.lock 2>/dev/null || die "Connecta занята. Повторите позже."
  export CONNECTA_OWNER=$$
  OWN_LOCK=1
fi
UNDO=/tmp/connecta-service.lock/undo.sh
finish_install() {
  local rc=$?
  trap - EXIT
  trap '' HUP INT TERM
  if [ "$FIRST" = 1 ] && [ -f "$DIR/first.pending" ] && [ ! -e "$DIR/version" ]; then
    sh "$UNDO" abort || echo "Откат не завершён. Повторите uninstall." >&2
    rc=1
  fi
  rm -f "$UNDO" "$UNDO.new"
  if [ "$OWN_LOCK" = 1 ]; then rmdir /tmp/connecta-service.lock; fi
  exit "$rc"
}
trap finish_install EXIT
trap 'exit 1' INT TERM HUP
if [ "$SUB_URL" != uninstall ] && nft list table inet connecta_pause >/dev/null 2>&1; then
  die "Сначала завершите паузу в Connecta."
fi
put "$UNDO" <<'EOUNDO'
#!/bin/sh
# Удаление и откат доступны только при uninstall или незавершённой первой установке.
# Ветка restore-paused-dns заканчивается до любых операций удаления.
D=/etc/xray-sub
B=$D/before
C=/opt/clash
S=/etc/init.d/clash
DNS='dhcp.@dnsmasq[0]'
say() { echo ">>> $*"; }
case "$1" in
  abort) [ -f "$D/first.pending" ] && [ ! -e "$D/version" ] || exit 1 ;;
  uninstall|restore-paused-dns) ;;
  *) exit 1 ;;
esac
ours() {
  grep -q '^# connecta-countries ' "$C/config.yaml" 2>/dev/null ||
    grep -q '^# Сайты без VPN:.*connecta add' "$C/config.yaml" 2>/dev/null
}
managed=0
# Не трогаем чужой SSClash, в том числе заменённый вручную после установки.
if ours || { [ ! -s "$C/config.yaml" ] && [ -f "$D/clash-template.yaml" ] && [ ! -f "$D/first.pending" ]; } ||
   { [ -f "$B/touched" ] && { [ ! -s "$C/config.yaml" ] || [ -f "$D/first.pending" ]; }; }; then
  managed=1
fi
uses_dns() {
  for server in $(uci -q get "$DNS.server"); do
    [ "$server" != '127.0.0.1#7874' ] || return 0
  done
  return 1
}
restore_option() {
  local value
  [ -f "$B/$1" ] || return 0
  value=$(cat "$B/$1") || return 1
  if [ -n "$value" ]; then
    uci -q set "$DNS.$1=$value"
  elif uci -q get "$DNS.$1" >/dev/null; then
    uci -q delete "$DNS.$1"
  fi
}
restore_dns() {
  if uses_dns; then
    uci -q del_list "$DNS.server=127.0.0.1#7874" || return 1
    # Для старых версий без снимка и утраченного .dns_backup.
    if [ ! -f "$B/noresolv" ] && [ "$(uci -q get "$DNS.noresolv")" = 1 ]; then
      uci -q delete "$DNS.noresolv" || return 1
    fi
  fi
  restore_option noresolv && restore_option cachesize && uci -q commit dhcp || return 1
  ! uses_dns && /etc/init.d/dnsmasq restart >/dev/null 2>&1 || return 1
  /etc/init.d/dnsmasq running >/dev/null 2>&1 || { sleep 2; /etc/init.d/dnsmasq running >/dev/null 2>&1; }
}
if [ "$1" = restore-paused-dns ]; then
  # Только при остановленном собственном SSClash. Не фиксируем чужие правки LuCI.
  ours && ! nft list table inet clash >/dev/null 2>&1 &&
    ! pidof clash >/dev/null && ! pidof mihomo >/dev/null || exit 1
  changes=$(uci -q changes dhcp) || exit 1
  [ -z "$changes" ] || exit 1
  # SSClash удаляет .dns_backup при stop. Приоритет у снимка перед
  # последним запуском, а не у настроек на дату установки Connecta.
  case "$2" in
    auto|manual) original=$2 ;;
    *)
      original=unknown
      if [ -f "$B/noresolv" ]; then
        case "$(cat "$B/noresolv")" in 1) original=manual ;; 0|'') original=auto ;; esac
      fi ;;
  esac
  changed=0
  if uses_dns; then
    uci -q del_list "$DNS.server=127.0.0.1#7874" || exit 1
    changed=1
  fi
  if [ "$original" = auto ] && [ "$(uci -q get "$DNS.noresolv")" = 1 ] &&
     { [ "$changed" = 1 ] || [ -z "$(uci -q get "$DNS.server")" ]; }; then
    uci -q set "$DNS.noresolv=0" || exit 1
    changed=1
  fi
  if [ "$changed" = 1 ]; then
    if [ "$(uci -q get "$DNS.cachesize")" = 0 ] && [ -f "$B/cachesize" ]; then
      restore_option cachesize || exit 1
    fi
    uci -q commit dhcp && ! uses_dns && /etc/init.d/dnsmasq restart >/dev/null 2>&1 || exit 1
  fi
  exit 0
fi
failed=0
if [ "$managed" = 1 ]; then
  if [ -x "$S" ]; then
    "$S" disable >/dev/null 2>&1
    "$S" enabled >/dev/null 2>&1 && failed=1
  fi
  if uses_dns || [ -e "$C/.dns_backup" ] || nft list table inet clash >/dev/null 2>&1 ||
     "$S" running >/dev/null 2>&1 || pidof clash >/dev/null || pidof mihomo >/dev/null; then
    "$S" stop >/dev/null 2>&1
    n=0
    while "$S" running >/dev/null 2>&1 || pidof clash >/dev/null || pidof mihomo >/dev/null; do
      if [ "$n" -ge 8 ]; then failed=1; break; fi
      sleep 1; n=$((n+1))
    done
    if nft list table inet clash >/dev/null 2>&1; then
      "$C/bin/clash-rules" stop >/dev/null 2>&1
    fi
    if nft list table inet clash >/dev/null 2>&1; then failed=1; fi
    restore_dns || failed=1
  fi
fi
# Сначала исключаем повторное включение защиты по cron и при загрузке.
if [ -f /etc/crontabs/root ] && grep -Eq 'xray-sub-update.sh|connecta-(guard|autoupdate|ks)' /etc/crontabs/root; then
  sed -i '/xray-sub-update.sh/d; /connecta-autoupdate/d; /connecta-ks/d; /connecta-guard/d' /etc/crontabs/root || failed=1
  /etc/init.d/cron restart >/dev/null 2>&1
fi
/etc/init.d/connecta-ks disable >/dev/null 2>&1
/etc/init.d/xray-sub disable >/dev/null 2>&1
/etc/init.d/xray-sub stop >/dev/null 2>&1
/etc/init.d/connecta-dns stop >/dev/null 2>&1
/usr/bin/connecta-ks.sh flush >/dev/null 2>&1
for table in connecta_ks connecta_guard connecta_devices connecta_routes connecta_pause connecta_stats; do
  nft delete table inet "$table" 2>/dev/null
  if nft list table inet "$table" >/dev/null 2>&1; then failed=1; fi
done
nft delete table netdev connecta_stats 2>/dev/null
if [ "$failed" != 0 ]; then
  echo "Не удалось полностью убрать перехват или восстановить DNS. Сохранены копии в $D. Проверьте службы и повторите uninstall." >&2
  exit 1
fi
if [ "$managed" = 1 ]; then
  if [ -f "$B/config.yaml" ]; then
    cp -p "$B/config.yaml" "$C/config.yaml.new" && mv "$C/config.yaml.new" "$C/config.yaml" || exit 1
  elif ours; then
    rm -f "$C/config.yaml" || exit 1
  fi
  if [ -f "$B/enabled" ]; then "$S" enable || exit 1; fi
fi
[ ! -f "$B/created-ks" ] || rm -f /etc/connecta/killswitch
rm -f /tmp/connecta-stats.info /tmp/connecta-traffic/state /tmp/connecta-traffic/saved /tmp/connecta-traffic/error
rm -f /etc/init.d/connecta-dns /var/run/connecta-xray.json /usr/bin/connecta-guard.sh
rm -f /usr/lib/connecta/26.3.27/xray
if [ -f "$D/ax-core.sh" ]; then
  rm -f /usr/lib/connecta/26.11.9/arm.zip
  rmdir /usr/lib/connecta/26.11.9 2>/dev/null || :
  if [ ! -L /tmp/connecta-26119-lite ]; then
    rm -f /tmp/connecta-26119-lite/xray
    rmdir /tmp/connecta-26119-lite 2>/dev/null || :
  fi
fi
rmdir /usr/lib/connecta/26.3.27 /usr/lib/connecta 2>/dev/null || :
rm -f /etc/init.d/xray-sub /etc/init.d/connecta-ks /usr/bin/xray-sub-update.sh /usr/bin/connecta /usr/bin/connecta-autoupdate.sh /usr/bin/connecta-ks.sh
rm -rf /www/luci-static/resources/view/connecta /tmp/connecta-luci
rm -f /usr/bin/connecta-luci /usr/bin/connecta-power /usr/share/luci/menu.d/luci-app-connecta.json /usr/share/rpcd/acl.d/luci-app-connecta.json
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null
/etc/init.d/rpcd reload >/dev/null 2>&1
rm -rf "$D" /tmp/xray-sub /usr/share/xray-sub
if [ "$1" = abort ]; then
  say "Первая установка отменена. Правила Connecta сняты."
else
  say "Connecta удалена. Пакеты и личные настройки /etc/connecta сохранены."
fi
EOUNDO
if [ "$SUB_URL" = uninstall ]; then
  sh "$UNDO" uninstall
  exit 0
fi

case "$SUB_URL" in
  upgrade)
    SUB_URL=$(sed -n "s/^SUB_URL='\(.*\)'$/\1/p" "$DIR/settings" 2>/dev/null | head -1)
    [ -n "$SUB_URL" ] || die "Подписка не найдена. Укажите ссылку при установке." ;;
esac
case "$SUB_URL" in
  http://*|https://*) ;;
  *) die "Укажите ссылку подписки: sh -s -- 'https://...'" ;;
esac

# Ни отсутствие процесса, ни пустой ответ сервера не означают новую установку.
# Если состояние неполное, лучше остановиться, чем случайно снять прежнюю защиту.
if [ ! -e "$DIR/version" ] && [ ! -e "$DIR/settings" ] && [ ! -e "$DIR/config.json" ] &&
   [ ! -e /etc/init.d/connecta-ks ] && [ ! -e /etc/init.d/xray-sub ] &&
   [ ! -e /usr/bin/connecta-ks.sh ] && [ ! -e /usr/bin/xray-sub-update.sh ]; then
  tables=$(nft list tables) || die "Для Connecta нужен работающий nftables."
  if echo "$tables" | grep -Eq '^table [^ ]+ connecta_'; then
    die "Обнаружена прежняя защита Connecta. Сначала проверьте состояние установки."
  fi
  if grep -Eq 'xray-sub-update.sh|connecta-(ks|guard|autoupdate)' /etc/crontabs/root 2>/dev/null ||
     grep -q '^# connecta-countries ' "$CLASH_DIR/config.yaml" 2>/dev/null; then
    die "Остались файлы прежней установки. Проверьте конфигурацию перед повторной установкой."
  fi
  if pidof xray >/dev/null || /etc/init.d/xray enabled >/dev/null 2>&1 ||
     pidof clash >/dev/null || pidof mihomo >/dev/null || /etc/init.d/clash running >/dev/null 2>&1 ||
     [ -e "$CLASH_DIR/.dns_backup" ] || nft list table inet clash >/dev/null 2>&1 ||
     uci -q get 'dhcp.@dnsmasq[0].server' | grep -qF '127.0.0.1#7874'; then
    die "Уже используется отдельный Xray или SSClash. Существующую схему не меняю."
  fi
  uci -q get 'dhcp.@dnsmasq[0]' >/dev/null && /etc/init.d/dnsmasq running >/dev/null 2>&1 ||
    die "Нужен работающий dnsmasq OpenWrt. Настройки не изменены."
  FIRST=1
elif [ -e "$DIR/first.pending" ] && [ ! -e "$DIR/version" ]; then
  die "Первая установка прервалась. Завершите откат через uninstall."
elif [ ! -s "$DIR/version" ] && ! nft list table inet connecta_guard >/dev/null 2>&1; then
  die "Обнаружена неполная установка. Проверьте прежнюю конфигурацию или выполните uninstall."
fi

# ---------- 1. Пакеты ----------
GL=0
AX=0
case "$(cat /tmp/sysinfo/board_name 2>/dev/null)" in
  xiaomi,mi-router-ax3000t|xiaomi,mi-router-ax3000t-ubootmod)
    if [ "$(uname -m)" = aarch64 ]; then AX=1; fi ;;
  glinet,*|gl-inet,*)
    if [ -f /etc/glversion ] || ip -4 rule show | grep -Eq 'fwmark 0x8000/0xf000 .*lookup main'; then GL=1; fi ;;
esac
XRAY=/usr/bin/xray
if [ "$GL" = 1 ] && [ "$(uname -m)" = aarch64 ]; then
  XRAY=/usr/lib/connecta/26.3.27/xray
elif [ "$AX" = 1 ]; then
  # Сохраняем рабочее новое системное ядро. Уже выбранный компактный вариант
  # переживает обновления пакетов OpenWrt, подписки и самой Connecta.
  if [ -f /usr/lib/connecta-ax-26119/xray.gz ] || [ -f "$DIR/ax-core.sh" ] ||
     [ ! -x "$XRAY" ] || "$XRAY" version | grep -Eq '^Xray (25\.1\.30|26\.12\.22)( |$)'; then
    XRAY=/tmp/connecta-26119-lite/xray
  fi
fi

# Отдельный бинарник с фиксированной версией. opkg не заменит его при обновлении
# xray-core. Не меняем системный Xray даже при неудачной первой установке.
gl_core() (
  set -e
  umask 077
  dest=${XRAY%/*}
  if [ -x "$XRAY" ] && "$XRAY" version | grep -q '^Xray 26\.3\.27 '; then exit 0; fi
  [ "$(awk '/MemAvailable:/ {print int($2/1024)}' /proc/meminfo)" -ge 96 ] || exit 1
  mkdir -p "$dest"
  work=$(mktemp -d /tmp/connecta-gl.XXXXXX)
  trap 'rm -f "$work/x.zip" "$dest/.new"; rmdir "$work"' EXIT
  trap 'exit 1' INT TERM HUP
  curl -q -fsSL --retry 2 --max-time 240 -o "$work/x.zip" \
    https://github.com/XTLS/Xray-core/releases/download/v26.3.27/Xray-linux-arm64-v8a.zip
  echo "4d30283ae614e3057f730f67cd088a42be6fdf91f8639d82cb69e48cde80413c  $work/x.zip" | sha256sum -c -
  [ "$(df -k "$dest" | awk 'END{print $(NF-2)}')" -ge 49152 ] || { echo "Для Xray на GL.iNet нужно 48 МиБ во flash."; exit 1; }
  unzip -op "$work/x.zip" xray > "$dest/.new"
  chmod 755 "$dest/.new"
  "$dest/.new" version | grep -q '^Xray 26\.3\.27 '
  mv "$dest/.new" "$XRAY"
)

# Запуск менеджера пакетов: stdin закрыт, при ошибке показываем её текст
pkg_run() {
  "$@" </dev/null >/tmp/connecta-pkg.log 2>&1 && return 0
  tail -15 /tmp/connecta-pkg.log >&2
  return 1
}
if [ "$AX" = 1 ] || [ "$GL" = 1 ]; then
  # Один недоступный feed GL не должен останавливать работу с остальными.
  # Никаких --force-* и отключения проверки подписей.
  if command -v opkg >/dev/null 2>&1; then manager=opkg; add=install
  elif command -v apk >/dev/null 2>&1; then manager=apk; add=add
  else die "Не найден менеджер пакетов OpenWrt."; fi
  need=''
  for app in jq unzip; do command -v "$app" >/dev/null || need="$need $app"; done
  if [ "$XRAY" = /usr/bin/xray ] && [ ! -x "$XRAY" ]; then need="$need xray-core"; fi
  if ! curl -V >/dev/null 2>&1; then
    need="$need curl"
    if [ "$GL" = 1 ] && [ "$manager" = opkg ]; then need="$need libcurl4"; fi
  fi
  if [ -n "$need" ] || [ ! -x /etc/init.d/clash ] || [ ! -x /opt/clash/bin/clash ] ||
     { [ ! -f "$DIR/platform" ] && ! command -v conntrack >/dev/null; }; then
    pkg_run "$manager" update || say "Часть списков $manager недоступна. Проверяю установку зависимостей."
    if [ -n "$need" ]; then pkg_run "$manager" "$add" $need || die "Не установлены пакеты OpenWrt:$need"; fi
    command -v conntrack >/dev/null || pkg_run "$manager" "$add" conntrack ||
      say "Без conntrack старые запросы DNS могут ждать истечения тайм-аута."
  fi
  curl -V >/dev/null 2>&1 || die "Проверьте совместимость curl и libcurl."
elif command -v apk >/dev/null 2>&1; then
  say "Устанавливаю пакеты (apk)..."
  pkg_run apk update || die "Не удалось обновить список пакетов (apk update). Проверьте интернет на роутере: ping -c2 downloads.openwrt.org"
  pkg_run apk add xray-core jq curl || die "Не удалось установить xray-core, jq, curl. Проверьте место: df -h /overlay"
elif command -v opkg >/dev/null 2>&1; then
  say "Устанавливаю пакеты (opkg)..."
  pkg_run opkg update || die "Не удалось обновить список пакетов (opkg update). Проверьте интернет на роутере"
  pkg_run opkg install xray-core jq curl || die "Не удалось установить xray-core, jq, curl. Проверьте место: df -h /overlay"
else
  die "Не найден менеджер пакетов (apk/opkg). Это точно OpenWrt?"
fi
if [ "$XRAY" = /usr/lib/connecta/26.3.27/xray ]; then gl_core; fi
if [ "$XRAY" = /usr/bin/xray ]; then [ -x "$XRAY" ] || die "xray-core не установился"; fi
command -v jq   >/dev/null 2>&1 || die "jq не установился"
# Для системного Xray unzip нужен только для смены панели управления.
command -v unzip >/dev/null 2>&1 || { if command -v apk >/dev/null 2>&1; then pkg_run apk add unzip || true; else pkg_run opkg install unzip || true; fi; }

# Стандартная служба xray из пакета не нужна
/etc/init.d/xray stop 2>/dev/null || true

# Мало ОЗУ (меньше 512 МБ) — включаем сжатую подкачку zram, чтобы роутер не зависал при пиках
# Важно: при set -e любая команда с кодом выхода 1 молча обрывает установку. Init-скрипт zram
# возвращает 1, если подкачка уже включена, поэтому здесь всё с «|| true» и проверкой /proc/swaps.
MEMT=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
if [ "$MEMT" -lt 500 ]; then
  if [ ! -x /etc/init.d/zram ]; then
    say "Оперативной памяти ${MEMT} МБ — включаю сжатую подкачку zram..."
    if command -v apk >/dev/null 2>&1; then pkg_run apk add zram-swap || true; else pkg_run opkg install zram-swap || true; fi
  fi
  if [ -x /etc/init.d/zram ]; then
    /etc/init.d/zram enable >/dev/null 2>&1 || true
    grep -q zram /proc/swaps 2>/dev/null || /etc/init.d/zram start >/dev/null 2>&1 || true
  fi
fi
/etc/init.d/xray disable 2>/dev/null || true

# ---------- 1b. Тариф «Роутеры»: проверка при новой установке или смене подписки ----------
MAC=$(cat /sys/class/net/br-lan/address 2>/dev/null || cat /sys/class/net/eth0/address 2>/dev/null || echo unknown)
HWID="openwrt-$(echo "$MAC" | md5sum | cut -c1-16)"
OLD_SUB=$(sed -n "s/^SUB_URL='\(.*\)'$/\1/p" "$DIR/settings" 2>/dev/null | head -1)
if [ "$PLAN_CHECK" = 1 ] && [ "$OLD_SUB" != "$SUB_URL" ]; then
  say "Проверяю тариф подписки..."
  PH=/tmp/connecta-plan.hdr
  rm -f "$PH"
  for u in "${SUB_URL%/}/v2ray-json" "$SUB_URL"; do
    curl -sL --max-time 30 -A "Happ/3.13.0" -H "x-hwid: $HWID" -H "x-device-os: Linux" \
      -H "x-ver-os: OpenWrt" -H "x-device-model: Router" -D "$PH" -o /dev/null "$u" </dev/null || true
    grep -qi '^HTTP/[0-9.]* 200' "$PH" 2>/dev/null && break
  done
  grep -qi '^HTTP/[0-9.]* 200' "$PH" 2>/dev/null \
    || die "Не удалось проверить подписку: сервер не ответил. Проверьте ссылку и интернет на роутере."
  tr -d '\r' < "$PH" | grep -qi '^x-connecta-plan:[[:space:]]*router[[:space:]]*$' \
    || die "Эта подписка не подходит для роутера. Для роутера нужен отдельный тариф «Роутеры»: $PLAN_URL"
  rm -f "$DIR/plan" "$DIR/plan-off"
fi

if [ "$FIRST" = 1 ]; then
  # Больше не меняем снимок при обновлении или смене подписки.
  B=$DIR/before
  mkdir -p "$DIR"
  mkdir -m 700 "$B"
  printf '%s\n' "$VERSION" > "$DIR/first.pending"
  if [ -f "$CLASH_DIR/config.yaml" ]; then cp -p "$CLASH_DIR/config.yaml" "$B/config.yaml"; fi
  if /etc/init.d/clash enabled >/dev/null 2>&1; then touch "$B/enabled"; fi
  for opt in noresolv cachesize; do
    value=$(uci -q get "dhcp.@dnsmasq[0].$opt" || true)
    printf '%s\n' "$value" > "$B/$opt"
  done
  if [ ! -e /etc/connecta/killswitch ] && [ ! -e /etc/connecta/killswitch-off ]; then touch "$B/created-ks"; fi
fi

# ---------- 3. Настройки ----------
mkdir -p "$DIR" /etc/connecta
put "$DIR/uninstall.sh" < "$UNDO"
if [ "$XRAY" = /tmp/connecta-26119-lite/xray ]; then
  put "$DIR/ax-core.sh" <<'EOAX'
#!/bin/sh
# На AX3000T храним во flash только архив. После перезагрузки интернет
# для распаковки не нужен. Ранее сохранённый AX3000T-Keep используем без копирования.
set -eu
umask 077
ram=/tmp/connecta-26119-lite
dest=/usr/lib/connecta/26.11.9
legacy=/usr/lib/connecta-ax-26119/xray.gz
digest=c2d1e66a130556d32089adcf38202fcb6f9027e41fb456cc2cda9a5fabdc093a
ziphash=64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be
verify() { [ -f "$1" ] && [ ! -L "$1" ] && echo "$2  $1" | sha256sum -c - >/dev/null 2>&1; }
[ ! -L "$ram" ] || exit 1
if [ ! -d "$ram" ]; then mkdir "$ram"; fi
[ "$(ls -nd "$ram" | awk '{print $3}')" = 0 ] || exit 1
chmod 700 "$ram"
if [ "$1" = prepare ] && verify "$ram/xray" "$digest"; then chmod 700 "$ram/xray"; exit 0; fi
gzip_ok=0
if [ -f "$legacy" ] && gzip -dc "$legacy" | sha256sum | grep -q "^$digest "; then gzip_ok=1; fi
archive=$dest/arm.zip
tmp=''
download=''
trap 'if [ -n "$tmp" ]; then rm -f "$tmp"; fi; if [ -n "$download" ]; then rm -f "$download"; fi' EXIT
trap 'exit 1' INT TERM HUP
if [ "$gzip_ok" = 0 ] && ! verify "$archive" "$ziphash"; then
  [ "$1" = install ] || exit 1
  mkdir -p "$dest"
  [ "$(df -k "$dest" | awk 'END{print $(NF-2)}')" -ge 19456 ] || { echo "Для архива AX3000T нужно 19 МиБ во flash."; exit 1; }
  download=$(mktemp "$dest/.arm.XXXXXX")
  curl -q -fsSL --retry 2 --max-time 240 -o "$download" \
    https://github.com/XTLS/Xray-core/releases/download/v26.11.9/Xray-linux-arm64-v8a.zip
  verify "$download" "$ziphash" || { echo "Неверная контрольная сумма архива Xray для AX3000T."; exit 1; }
  mv -f "$download" "$archive"
  download=''
fi
if verify "$ram/xray" "$digest"; then chmod 700 "$ram/xray"; exit 0; fi
[ "$(df -k /tmp | awk 'END{print $(NF-2)}')" -ge 40000 ] &&
  [ "$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)" -ge 64 ] ||
  { echo "Недостаточно памяти для Xray на AX3000T. Нужно 64 МиБ доступной ОЗУ и 40 МБ в /tmp."; exit 1; }
tmp=$(mktemp "$ram/core.XXXXXX")
if [ "$gzip_ok" = 1 ]; then gzip -dc "$legacy" > "$tmp"
else unzip -op "$archive" xray > "$tmp"; fi
verify "$tmp" "$digest" || exit 1
chmod 700 "$tmp"
mv -f "$tmp" "$ram/xray"
EOAX
  sh "$DIR/ax-core.sh" install || die "Не удалось подготовить Xray 26.11.9 для Xiaomi AX3000T."
fi
LITE_AUTO=off
if [ "${MEMT:-0}" -gt 0 ] && [ "$MEMT" -le 256 ]; then LITE_AUTO=on; fi
printf 'XRAY=%s\nGL=%s\nAX=%s\nLITE_AUTO=%s\n' "$XRAY" "$GL" "$AX" "$LITE_AUTO" > "$DIR/platform.new"
mv "$DIR/platform.new" "$DIR/platform"
MAC=$(cat /sys/class/net/br-lan/address 2>/dev/null || cat /sys/class/net/eth0/address 2>/dev/null || echo unknown)
HWID="openwrt-$(echo "$MAC" | md5sum | cut -c1-16)"
(umask 077; : > "$DIR/settings.new")
cat > "$DIR/settings.new" <<EOF
SUB_URL='$SUB_URL'
HWID='$HWID'
BASE_PORT=10808
MARK=2
PLAN_CHECK='$PLAN_CHECK'
PLAN_URL='$PLAN_URL'
EOF
chmod 600 "$DIR/settings.new" && mv "$DIR/settings.new" "$DIR/settings" || die "Не удалось записать настройки."
say "HWID роутера: $HWID"

# ---------- 4. Шаблон конфига SSClash ----------
# Строка #PROXIES# заменяется списком балансеров из подписки
cat > "$DIR/clash-template.yaml" <<'EOT'
# ⚠️ ЭТОТ ФАЙЛ СОБИРАЕТСЯ АВТОМАТИЧЕСКИ при каждом обновлении подписки — ручные правки будут стёрты!
# Сайты без VPN:        connecta add сайт.ru        (список: connecta list)
# Свои группы/правила:  /etc/connecta/groups.yaml и /etc/connecta/rules.yaml
mode: rule
tproxy-port: 7894
ipv6: false
log-level: error
allow-lan: true
unified-delay: true
tcp-concurrent: true
external-controller: 0.0.0.0:9090
#SECRET#
external-ui: ./ui
external-ui-url: 'https://github.com/Zephyruso/zashboard/releases/latest/download/dist-no-fonts.zip'

dns:
  enable: true
  listen: 0.0.0.0:7874
  ipv6: false
  default-nameserver:
    - https://77.88.8.8/dns-query
    - https://8.8.8.8/dns-query
  proxy-server-nameserver:
    - https://77.88.8.8/dns-query
    - https://8.8.8.8/dns-query
  direct-nameserver:
    - https://77.88.8.8/dns-query
    - https://8.8.8.8/dns-query
  # Явная группа не даёт DoH переключиться на провайдера при отказе узлов.
  nameserver:
    - 'https://8.8.8.8/dns-query#🛡️ VPN'
    - 'https://8.8.4.4/dns-query#🛡️ VPN'
  nameserver-policy:
#DNS_POLICY#

profile:
  store-selected: true
  store-fake-ip: true

routing-mark: 2

sniffer:
  enable: true
  sniff:
    HTTP:
      ports: [80, 8080-8880]
      override-destination: true
    TLS:
      ports: [443, 8443]
  skip-domain:
    - 'Mijia Cloud'
    - '+.lan'
    - '+.local'
    - '+.push.apple.com'
    - '+.apple.com'

proxies:
#PROXIES#

#PROVIDERS#
proxy-groups:
#CUSTOM_GROUPS#
  - name: 🛡️ VPN
    type: select
    proxies:
      - ♻️ Авто с резервом
      - ⚡ Самый быстрый
    include-all: true

  # Автогруппы скрыты в панели (hidden), чтобы в них нельзя было закрепить сервер вручную —
  # иначе они перестают выбирать сами. Выбираются как режим в группе 🛡️ VPN.
  # Работает через «🌀 АВТО-ВЫБОР» (первый в подписке). Если он перестал отвечать —
  # сам переключается на следующую живую страну, а когда АВТО оживёт — возвращается.
  - name: ♻️ Авто с резервом
    type: fallback
    hidden: true
    include-all: true
    exclude-filter: '(?i)Россия|БС'
    url: 'https://www.gstatic.com/generate_204'
    interval: 120
    timeout: 10000

  # Постоянно замеряет задержку и держит самую быструю страну (кроме России)
  - name: ⚡ Самый быстрый
    type: url-test
    hidden: true
    include-all: true
    exclude-filter: '(?i)Россия|БС'
    url: 'https://www.gstatic.com/generate_204'
    interval: 300
    timeout: 10000
    tolerance: 50

  - name: 📺 Youtube
    type: select
    proxies:
      - 🛡️ VPN
    include-all: true

  - name: 💬 Telegram
    type: select
    proxies:
      - ⚡ Самый быстрый
      - 🛡️ VPN
      - DIRECT
    include-all: true

# Раздельное туннелирование (что напрямую, что через VPN, что блокировать)
# делает Xray по правилам из вашего Xray JSON в Remnawave — как в Happ.
# Здесь: локальная сеть, Steam и игры напрямую, отдельные группы для YouTube и Telegram.
# Свои группы и правила: /etc/connecta/groups.yaml и /etc/connecta/rules.yaml
rule-providers:
  direct-video: {behavior: classical, type: inline, payload: ['DOMAIN-KEYWORD,okko']}
  private-domains: {behavior: domain, type: http, format: mrs, interval: 2592000, path: ./ruleset/geosite-private.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/private.mrs'}
  private-ips: {behavior: ipcidr, type: http, format: mrs, interval: 2592000, path: ./ruleset/geoip-private.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geoip/release/mihomo/private.mrs'}
  youtube: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/youtube.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/youtube.mrs'}
  telegram: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/telegram.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/telegram.mrs'}
  # Российские ресурсы (списки roscomvpn, обновляются сами)
  ru-domains: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/ru-domains.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/category-ru.mrs'}
  ru-geoblock: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/ru-geoblock.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/category-geoblock-ru.mrs'}
  ru-whitelist: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/ru-whitelist.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/whitelist.mrs'}
  ru-whitelist-ips: {behavior: ipcidr, type: http, format: mrs, interval: 86400, path: ./ruleset/ru-whitelist-ips.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geoip/release/mihomo/whitelist.mrs'}
  ru-ips: {behavior: ipcidr, type: http, format: mrs, interval: 86400, path: ./ruleset/ru-ips.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geoip/release/mihomo/direct.mrs'}
  steam: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/steam.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/steam.mrs'}
  epicgames: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/epicgames.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/epicgames.mrs'}
  riot: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/riot.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/riot.mrs'}
  origin: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/origin.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/origin.mrs'}
  escapefromtarkov: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/escapefromtarkov.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/escapefromtarkov.mrs'}
  faceit: {behavior: domain, type: http, format: mrs, interval: 86400, path: ./ruleset/faceit.mrs, url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/mihomo/faceit.mrs'}

rules:
  - RULE-SET,private-ips,DIRECT,no-resolve
  - IP-CIDR,::/0,REJECT-DROP,no-resolve
  - RULE-SET,private-domains,DIRECT
  # Зарубежные сервисы, которые НЕ пускают пользователей из России (ChatGPT/OpenAI, Gemini и др.) —
  # строго через VPN и раньше российских списков, чтобы их адреса не ушли напрямую
  - RULE-SET,ru-geoblock,🛡️ VPN
  # Российское ТВ и видео (Wink и др.) — напрямую: телеканалы работают только с российского IP
  - DOMAIN-SUFFIX,wink.ru,DIRECT
  - DOMAIN-SUFFIX,wink.am,DIRECT
  - DOMAIN-SUFFIX,zabava.tv,DIRECT
  - DOMAIN-SUFFIX,restream.ru,DIRECT
  - DOMAIN-SUFFIX,restream-media.net,DIRECT
  - DOMAIN-SUFFIX,ngenix.net,DIRECT
  - DOMAIN-SUFFIX,mediavitrina.ru,DIRECT
  - DOMAIN-SUFFIX,vitrina.tv,DIRECT
  - DOMAIN-SUFFIX,more.tv,DIRECT
  - DOMAIN-SUFFIX,rt.ru,DIRECT
  - DOMAIN-SUFFIX,nowdrm.co,DIRECT
  # Окко (okko.tv, Окко Спорт и др.) — напрямую
  - DOMAIN-SUFFIX,okko.tv,DIRECT
  - RULE-SET,direct-video,DIRECT
  # Защита российских сайтов от ботов (S7 и др.) — должна видеть тот же российский IP, что и сам сайт
  - DOMAIN-SUFFIX,servicepipe.tech,DIRECT
  # Приложения российских сервисов на не-.ru доменах (проверяют, не из-за границы ли вы)
  - DOMAIN-SUFFIX,uni.rest,DIRECT
  # Российские сайты и сервисы — напрямую: .ru/.рф/.su,
  # банки, госуслуги, маркетплейсы, а также любые серверы, физически находящиеся в России
  - RULE-SET,ru-domains,DIRECT
  - RULE-SET,ru-whitelist,DIRECT
  - RULE-SET,ru-whitelist-ips,DIRECT,no-resolve
  - RULE-SET,ru-ips,DIRECT,no-resolve
  # Проверки интернета в телефонах и ноутбуках — напрямую, чтобы при сбое VPN
  # устройства не писали «Нет доступа к интернету» и не отключались от Wi-Fi
  - DOMAIN,connectivitycheck.gstatic.com,DIRECT
  - DOMAIN,connectivitycheck.android.com,DIRECT
  - DOMAIN,www.gstatic.com,DIRECT
  - DOMAIN,clients3.google.com,DIRECT
  - DOMAIN-SUFFIX,msftconnecttest.com,DIRECT
  - DOMAIN-SUFFIX,msftncsi.com,DIRECT
  - DOMAIN,captive.apple.com,DIRECT
  - DOMAIN,detectportal.firefox.com,DIRECT
  # Steam и игры — без VPN (домены + игровые серверы Valve и Riot по IP)
  - RULE-SET,steam,DIRECT
  - RULE-SET,epicgames,DIRECT
  - RULE-SET,riot,DIRECT
  - RULE-SET,origin,DIRECT
  - RULE-SET,escapefromtarkov,DIRECT
  - RULE-SET,faceit,DIRECT
  # Игровые серверы Valve (Dota 2, CS2) — AS32590
  - IP-CIDR,45.121.184.0/22,DIRECT,no-resolve
  - IP-CIDR,103.10.124.0/23,DIRECT,no-resolve
  - IP-CIDR,103.28.54.0/23,DIRECT,no-resolve
  - IP-CIDR,146.66.152.0/21,DIRECT,no-resolve
  - IP-CIDR,155.133.224.0/19,DIRECT,no-resolve
  - IP-CIDR,162.254.192.0/21,DIRECT,no-resolve
  - IP-CIDR,185.25.180.0/22,DIRECT,no-resolve
  - IP-CIDR,192.69.96.0/22,DIRECT,no-resolve
  - IP-CIDR,205.196.6.0/24,DIRECT,no-resolve
  - IP-CIDR,208.64.200.0/22,DIRECT,no-resolve
  - IP-CIDR,208.78.164.0/22,DIRECT,no-resolve
  # Игровые серверы Riot (Valorant, LoL) — AS6507
  - IP-CIDR,43.229.64.0/22,DIRECT,no-resolve
  - IP-CIDR,45.7.36.0/22,DIRECT,no-resolve
  - IP-CIDR,45.250.208.0/22,DIRECT,no-resolve
  - IP-CIDR,103.219.128.0/22,DIRECT,no-resolve
  - IP-CIDR,103.240.224.0/22,DIRECT,no-resolve
  - IP-CIDR,104.160.128.0/19,DIRECT,no-resolve
  - IP-CIDR,138.0.12.0/22,DIRECT,no-resolve
  - IP-CIDR,151.106.246.0/23,DIRECT,no-resolve
  - IP-CIDR,151.106.248.0/22,DIRECT,no-resolve
  - IP-CIDR,151.106.252.0/23,DIRECT,no-resolve
  - IP-CIDR,151.106.254.0/24,DIRECT,no-resolve
  - IP-CIDR,162.249.72.0/21,DIRECT,no-resolve
  - IP-CIDR,185.40.64.0/22,DIRECT,no-resolve
  - IP-CIDR,192.64.168.0/21,DIRECT,no-resolve
  - IP-CIDR,192.207.0.0/24,DIRECT,no-resolve
  # Telegram — отдельная группа (по умолчанию самый быстрый сервер)
  - RULE-SET,telegram,💬 Telegram
  - IP-CIDR,91.108.56.0/22,💬 Telegram,no-resolve
  - IP-CIDR,91.108.4.0/22,💬 Telegram,no-resolve
  - IP-CIDR,91.108.8.0/22,💬 Telegram,no-resolve
  - IP-CIDR,91.108.16.0/22,💬 Telegram,no-resolve
  - IP-CIDR,91.108.12.0/22,💬 Telegram,no-resolve
  - IP-CIDR,149.154.160.0/20,💬 Telegram,no-resolve
  - IP-CIDR,91.105.192.0/23,💬 Telegram,no-resolve
  - IP-CIDR,91.108.20.0/22,💬 Telegram,no-resolve
  - IP-CIDR,185.76.151.0/24,💬 Telegram,no-resolve
  - RULE-SET,youtube,📺 Youtube
  - MATCH,🛡️ VPN
EOT

# Физический выход выбирается при запуске службы, а не один раз при установке.
# В netifd нужен l3_device (например pppoe-wan), не нижний Ethernet.
put "$DIR/wan.sh" <<'EOWAN'
#!/bin/sh
wan_network() {
  if [ -s /etc/connecta/wan ]; then head -1 /etc/connecta/wan; else echo wan; fi
}
wan_device() {
  ubus call "network.interface.$1" status 2>/dev/null | jq -er '
    select(.up == true) | .l3_device | strings | select(length > 0 and length <= 15)
    | select(. != "lo" and . != "br-lan" and . != "clash-tun")
    | select(all(explode[]; (.>=48 and .<=57) or (.>=65 and .<=90)
        or (.>=97 and .<=122) or .==45 or .==46 or .==95))' 2>/dev/null
}

# Не привязываем локальные SOCKS, freedom, DNS и внутренние звенья цепочек.
# В split HTTP отдельный downloadSettings может открывать второй сокет.
wan_config() {
  jq --arg dev "$1" '
    def bindstream:
      if (.sockopt.dialerProxy // "") != "" then .
      else .sockopt = ((.sockopt // {}) + {mark:2,interface:$dev}) end;
    .outbounds |= map(
      if .protocol == "freedom" or .protocol == "blackhole" or .protocol == "dns"
        or .protocol == "loopback" or (.proxySettings.tag // "") != ""
        or ((.settings.vnext[0].address // .settings.servers[0].address // .settings.address // "")
            | . == "localhost" or . == "::1" or startswith("127.") or startswith("/"))
      then . else
        (.settings.vnext[0].address // .settings.servers[0].address // .settings.address // "") as $host
        | .streamSettings |= bindstream
        # Доменные имена узлов разрешает DNS Xray через локальный Mihomo.
        # Не передаём их системному dnsmasq с возможными сторонними DNS.
        | if $host!="" and ($host|contains(":")|not) and
             ($host|explode|any(.!=46 and (. < 48 or . > 57))) and
             ((.streamSettings.sockopt.dialerProxy // "")=="") and
             ((.streamSettings.sockopt.domainStrategy // "AsIs")=="AsIs")
          then .streamSettings.sockopt.domainStrategy="ForceIPv4" else . end
        | if .streamSettings.xhttpSettings.downloadSettings then
            .streamSettings.xhttpSettings.downloadSettings |= bindstream else . end
        | if .streamSettings.xhttpSettings.extra.downloadSettings then
            .streamSettings.xhttpSettings.extra.downloadSettings |= bindstream else . end
      end)' "$2"
}
EOWAN

# Однократная проверка пользовательских профилей по локальным SOCKS.
put "$DIR/startcheck.sh" <<'EOSTART'
#!/bin/sh
umask 077
export LC_ALL=C
w=$(mktemp -d /tmp/connecta-start.XXXXXX) || exit 1
trap 'rm -f "$w/ports" "$w"/round.* "$w"/failed.* "$w"/part.*; rmdir "$w" 2>/dev/null' EXIT
trap 'exit 1' HUP TERM INT
# Порт берём из уже применённого списка Mihomo. Пропущенные при сборке
# профили не сдвигают нумерацию. В отчёт не попадают имена и адреса.
check_yaml=/opt/clash/config.yaml
first=0
if [ "$1" = first ]; then first=1; check_yaml=$2; fi
awk -v first="$first" -F 'port: ' '
function normal(s){ return !((first && index(s,"Россия")) || index(s,"БС") || index(s,"бс") || index(s,"Бс")) }
function emit(p){ if (p>=10808 && p<65536 && !seen[p]++) print p }
# Поддержка сохранённого YAML предыдущей версии.
/^  - \{name: .*type: socks5, server: 127\.0\.0\.1, port: [0-9]+, udp: true\}$/ {
  if (normal($0)) emit($NF+0)
  next
}
/^proxies:$/ {inside=1; next}
/^[^ ]/ {inside=0; stage=0}
inside && /^  - name: / {stage=normal($0) ? 1 : 0; next}
stage==1 && /^    type: socks5$/ {stage=2; next}
stage==2 && /^    server: 127\.0\.0\.1$/ {stage=3; next}
stage==3 && /^    port: [0-9]+$/ {p=$NF+0; stage=4; next}
stage==4 && /^    udp: true$/ {emit(p)}
{stage=0}' "$check_yaml" > "$w/ports" || exit 1
total=$(wc -l < "$w/ports")
[ "$total" -gt 0 ] || { echo "Нет обычных профилей для проверки."; exit 2; }
clock() { cut -d. -f1 /proc/uptime; }
# procd может уже видеть процесс, пока Xray читает geo-базы и открывает порты.
# Проверяем все локальные TCP-входы до первого запроса, не меняя маршруты.
begin=$(clock)
ready() {
  awk 'NR==FNR {wanted[sprintf("0100007F:%04X",$1)]=1; next}
       $4=="0A" && ($2 in wanted) {delete wanted[$2]}
       END {for (p in wanted) exit 1}' "$w/ports" /proc/net/tcp
}
while ! ready; do
  if [ "$first" = 1 ] && [ -n "$3" ]; then kill -0 "$3" 2>/dev/null || exit 3; fi
  if [ $(( $(clock) - begin )) -ge 20 ]; then
    echo "READY timeout elapsed=$(( $(clock) - begin ))s"
    exit 3
  fi
  sleep 1
done
start=$(clock)
echo "READY sockets elapsed=$((start - begin))s"
worker() {
  while read -r port; do
    if [ $(( $(clock) - start )) -ge 20 ]; then
      status=SKIP
    else
      status=$(curl -q -s --noproxy '' --max-time 5 -o /dev/null -w '%{http_code}' \
        -x "socks5h://127.0.0.1:$port" https://www.gstatic.com/generate_204 </dev/null) || status=E$?
    fi
    echo "$port $status"
  done < "$1"
}
run_round() {
  round=$1; input=$2; jobs=""
  for i in 0 1 2 3; do
    awk -v n="$i" '(NR-1)%4==n' "$input" > "$w/part.$i"
    worker "$w/part.$i" > "$w/round.$round.$i" &
    jobs="$jobs $!"
  done
  for job in $jobs; do wait "$job" || return 1; done
  awk -v r="$round" '{print "PROFILE", r, $1, $2}' "$w"/round."$round".*
  awk '$2!="204"{print $1}' "$w"/round."$round".* > "$w/failed.$round"
  passed=$(awk '$2=="204"{n++} END{print n+0}' "$w"/round.*)
  echo "START $round $passed/$total elapsed=$(( $(clock) - start ))s"
}
run_round first "$w/ports" || exit 1
if [ -s "$w/failed.first" ] && [ $(( $(clock) - start )) -lt 19 ]; then
  sleep 1
  run_round retry "$w/failed.first" || exit 1
fi
echo "Обычные профили при запуске: HTTP 204 — $passed из $total. Ускорение БС проверяется отдельно."
if [ "$first" = 1 ]; then [ "$passed" -gt 0 ]; else [ "$passed" -eq "$total" ]; fi
EOSTART

# ---------- 5. Скрипт обновления подписки ----------
put /usr/bin/xray-sub-update.sh <<'EOS'
#!/bin/sh
if [ -z "$CONNECTA_OWNER" ]; then
  mkdir /tmp/connecta-service.lock 2>/dev/null || { echo "Connecta занята."; exit 1; }
  trap 'rmdir /tmp/connecta-service.lock' EXIT
  trap 'exit 1' INT TERM HUP
  export CONNECTA_OWNER=$$
fi
if nft list table inet connecta_pause >/dev/null 2>&1; then
  echo "VPN на паузе. Обновление подписки отложено."; exit 1
fi
DIR=/etc/xray-sub
. "$DIR/settings"
XRAY=/usr/bin/xray
GL=0
[ ! -r "$DIR/platform" ] || . "$DIR/platform"
if [ "$XRAY" = /tmp/connecta-26119-lite/xray ]; then
  sh "$DIR/ax-core.sh" prepare || { echo "Не удалось проверить ядро AX3000T."; exit 1; }
  export GOMEMLIMIT=32MiB
fi
CLASH_CONF=/opt/clash/config.yaml
TMP_DIR=/tmp/xray-sub
mkdir -p "$TMP_DIR" && chmod 700 "$TMP_DIR" || exit 1

log() { logger -t xray-sub "$*"; echo "$*"; }
PLAN_CHECK=${PLAN_CHECK:-0}
PLAN_URL=${PLAN_URL:-connecta.art}

# ---- Тариф «Роутеры» ----
# Состояние: $DIR/plan (LAST_OK, MISSING_SINCE, LEGACY_UNTIL), флаг выключенного VPN: $DIR/plan-off
PLAN_STATE="$DIR/plan"; PLAN_OFF="$DIR/plan-off"
PLAN_WAS_OFF=0; [ -f "$PLAN_OFF" ] && PLAN_WAS_OFF=1
ps_get() { sed -n "s/^$1=//p" "$PLAN_STATE" 2>/dev/null | head -1; }
ps_set() { touch "$PLAN_STATE"; sed -i "/^$1=/d" "$PLAN_STATE"; echo "$1=$2" >> "$PLAN_STATE"; }
ps_del() { sed -i "/^$1=/d" "$PLAN_STATE" 2>/dev/null; return 0; }
plan_off() {  # $1 — причина
  if [ "$CONNECTA_INSTALL" = probe ]; then log "$1"; exit 1; fi
  if [ ! -f "$PLAN_OFF" ]; then
    /usr/bin/connecta-ks.sh apply || { log "Не удалось загрузить защиту LAN перед остановкой VPN"; exit 1; }
    echo "$1" > "$PLAN_OFF"
    /etc/init.d/xray-sub stop 2>/dev/null; /etc/init.d/xray-sub disable 2>/dev/null
    /etc/init.d/clash stop 2>/dev/null; /etc/init.d/clash disable 2>/dev/null
    [ -x /usr/bin/connecta-ks.sh ] && /usr/bin/connecta-ks.sh apply
    log "VPN выключен: $1. Защита и исключения по MAC сохраняются. Тариф «Роутеры»: $PLAN_URL"
  fi
}
plan_on() {
  if [ -f "$PLAN_OFF" ]; then
    rm -f "$PLAN_OFF"
    /etc/init.d/xray-sub enable 2>/dev/null; /etc/init.d/clash enable 2>/dev/null
    [ -x /usr/bin/connecta-ks.sh ] && /usr/bin/connecta-ks.sh apply
  fi
}
plan_eval() {  # GOT=1 — пришёл настоящий JSON; вызывается после запроса подписки
  NOW=$(date +%s)
  tr -d '\r' < "$TMP_DIR/hdr" 2>/dev/null > "$TMP_DIR/hdr.clean"
  EXP=$(sed -n 's/^[Ss]ubscription-[Uu]serinfo:.*expire=\([0-9]*\).*/\1/p' "$TMP_DIR/hdr.clean" | tail -1)
  HAS=0
  grep -qi '^x-connecta-plan:[[:space:]]*router[[:space:]]*$' "$TMP_DIR/hdr.clean" && HAS=1
  # Запоминаем, что роутер на тарифе «Роутеры» (даже пока проверка выключена)
  if [ "$GOT" = 1 ] && [ "$HAS" = 1 ]; then ps_set LAST_OK "$NOW"; ps_del MISSING_SINCE; ps_del LEGACY_UNTIL; fi
  [ "$PLAN_CHECK" = 1 ] || { plan_on; return 0; }
  # Часы роутера ещё не выставлены (после включения) — ничего не трогаем
  [ "$NOW" -gt 1796500000 ] || return 0
  # 1. Срок подписки истёк (ответ панели при этом может быть и настоящим, и заглушкой)
  if [ -n "$EXP" ] && [ "$EXP" -gt 0 ] && [ "$NOW" -gt "$EXP" ]; then plan_off "срок подписки истёк"; exit 0; fi
  [ "$GOT" = 1 ] || return 0
  # 2. Метка тарифа «Роутеры» есть
  if [ "$HAS" = 1 ]; then plan_on; return 0; fi
  # 3. Метки нет
  if [ -n "$(ps_get LAST_OK)" ]; then
    # раньше был на тарифе «Роутеры», метка пропала: даём сутки на случай ошибки в панели
    MS=$(ps_get MISSING_SINCE); [ -n "$MS" ] || { MS=$NOW; ps_set MISSING_SINCE "$NOW"; }
    if [ $((NOW - MS)) -ge 86400 ]; then plan_off "тариф «Роутеры» закончился или сменился"; exit 0; fi
    log "Внимание: подписка больше не на тарифе «Роутеры». Если его не вернуть, VPN выключится через $(( (86400 - (NOW - MS)) / 3600 )) ч."
  else
    # обычная подписка (Premium/Standard): работает до конца уже оплаченного срока
    LU=$(ps_get LEGACY_UNTIL)
    if [ -z "$LU" ]; then
      LU=${EXP:-0}; [ "$LU" -gt 0 ] 2>/dev/null || LU=$((NOW + 2592000))
      ps_set LEGACY_UNTIL "$LU"
      log "Подписка не для роутера: VPN работает до $(date -d "@$LU" '+%d.%m.%Y' 2>/dev/null || echo "$LU"), затем нужен тариф «Роутеры»: $PLAN_URL"
    fi
    if [ "$NOW" -gt "$LU" ]; then plan_off "срок прежней подписки вышел, нужен тариф «Роутеры»"; exit 0; fi
  fi
  return 0
}

# Базы geosite/geoip для правил из Xray JSON (те же, что у Happ с роутингом roscomvpn)
GEO_DIR=/usr/share/xray-sub
export XRAY_LOCATION_ASSET="$GEO_DIR"
mkdir -p "$GEO_DIR"
geo_get() {
  if [ ! -s "$GEO_DIR/$1" ] || [ -n "$(find "$GEO_DIR/$1" -mtime +7 2>/dev/null)" ]; then
    curl -fsSL --max-time 120 "$2" -o "$TMP_DIR/$1.new" && [ -s "$TMP_DIR/$1.new" ] \
      && mv "$TMP_DIR/$1.new" "$GEO_DIR/$1" && log "Обновлена база $1"
  fi
}
fetch() {
  curl -fsSL --max-time 30 -A "Happ/3.13.0" \
    -H "x-hwid: $HWID" -H "x-device-os: Linux" \
    -H "x-ver-os: OpenWrt" -H "x-device-model: Router" \
    -D "$TMP_DIR/hdr" "$1" -o "$TMP_DIR/raw" 2>/dev/null
}

is_json() { jq -e 'type == "array" or type == "object"' "$TMP_DIR/raw" >/dev/null 2>&1; }

# Вторая фаза первой установки использует ровно проверенный JSON.
# Обе фазы выполняются под одной блокировкой установщика.
if [ "$CONNECTA_INSTALL" = first ]; then
  [ -f "$DIR/first.pending" ] && [ ! -e "$DIR/version" ] &&
    [ -s "$TMP_DIR/config.json" ] && [ -s "$TMP_DIR/proxies.yaml" ] || exit 1
  CONNECTA_INSTALL=1
else
GOT=1
if ! { fetch "$SUB_URL" && is_json; }; then
  if ! { fetch "${SUB_URL%/}/v2ray-json" && is_json; }; then GOT=0; fi
fi
plan_eval
if [ "$GOT" != 1 ]; then
  log "Ошибка: подписка не отдала Xray JSON. Проверьте ссылку и лимит устройств."
  exit 1
fi

# Базы geo скачиваются, только если правила в подписке на них ссылаются
grep -q '"geosite:' "$TMP_DIR/raw" && geo_get geosite.dat "https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/geosite.dat"
grep -q '"geoip:' "$TMP_DIR/raw" && geo_get geoip.dat "https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geoip/release/geoip.dat"

# Список балансеров и порты
jq -r --argjson port "$BASE_PORT" '(if type == "array" then . else [.] end)
  | to_entries[] | "\($port + .key): \(.value.remarks // "без имени")"' \
  "$TMP_DIR/raw" > "$TMP_DIR/list.txt"

# VLESS без TLS/Reality к публичному серверу новые версии Xray не запускают —
# такие хосты пропускаем, чтобы один хост не ломал весь конфиг
INSECURE_DEF='
  def addr: (.settings.vnext[0].address // .settings.address // "");
  def enc: (.settings.vnext[0].users[0].encryption // .settings.encryption // "none");
  def private_addr:
    . == "localhost" or startswith("10.") or startswith("127.") or startswith("192.168.")
    or (startswith("172.") and (split(".") as $a |
      ($a | length) >= 3 and any(range(16;32); tostring == $a[1])));
  def insecure: .protocol == "vless"
    and ((.streamSettings.security // "none") | . == "none" or . == "")
    and (enc == "none")
    and ((addr | private_addr) | not);
  def hy: (.protocol // "" | startswith("hysteria")) or ((.streamSettings.network // "") | startswith("hysteria"));
'
SKIPPED=$(jq -r "$INSECURE_DEF"' (if type == "array" then . else [.] end)
  | [ .[] | (.remarks // "?") as $r | (.outbounds // [])[] | select(insecure) | "\($r) → \(addr)" ] | unique | .[]' "$TMP_DIR/raw" 2>/dev/null)
[ -n "$SKIPPED" ] && log "Внимание: пропущены хосты VLESS без шифрования (включите TLS/Reality в панели): $(echo "$SKIPPED" | tr '\n' ';')"

# Все балансеры в одном Xray: у каждого свой вход (порт) и свои теги.
# build_xray 1 — без серверов Hysteria (для старых версий xray-core, которые его не знают)
build_xray() {
jq --argjson port "$BASE_PORT" --argjson mark "$MARK" --argjson nohy "$1" "$INSECURE_DEF"'
  def pfx($p): if . == null then null else $p + . end;
  def vpn: .protocol!="freedom" and .protocol!="blackhole" and .protocol!="dns" and .protocol!="loopback";
  # Исключение DIRECT обязано задавать назначение. Общий выход и возврат
  # балансировщика никогда не выбирают freedom, даже под другим именем.
  def scoped:
    ([.domain[]?,.domains[]?,.ip[]?] | length>0 and
      all(.[]; type=="string" and length>0 and .!="0.0.0.0/0" and .!="::/0"
        and .!="regexp:.*" and .!="regexp:^.*$"));
  def block: "connecta-block";
  (if type == "array" then . else [.] end)
  | . as $source
  | (.[0].routing.domainStrategy // "AsIs") as $ds
  | [ to_entries[] | .key as $i | .value as $c | "c\($i)-" as $p
    | [ ($c.outbounds // [])[] | select(insecure | not) | select($nohy == 0 or (hy | not)) ] as $ob
    | ($ob | map(select(vpn) | .tag | strings | select(length>0))) as $nodes
    # Для единственного подходящего узла без заданного резерва не требуется
    # статистика. Оставляем ровно тот VPN-выход, который выбрал бы селектор.
    # У одиночного узла резерв иногда ссылается на него же или на отсутствующий тег.
    # Отдельный резерв, явный запрет и правила DIRECT сохраняем.
    | ([$c.routing.balancers[]?
         | select((.strategy.type // "" | ascii_downcase) as $kind |
             $kind=="leastping" or $kind=="leastload")
         | . as $bal
         | [$ob[] | select(vpn and (.tag|type)=="string" and .tag!="")
             | .tag as $t | select(any($bal.selector[]?; . as $sel | $t|startswith($sel)))] as $hits
         | select(($hits|length)==1)
         | $hits[0] as $node
         | ($bal.fallbackTag // "") as $f
         | select($f=="" or (($nodes|length)==1 and ($f==$node.tag or
             ($f!=block and all($c.outbounds[]?; .tag!=$f) and all($c.routing.balancers[]?; .tag!=$f)))))
         | select((["vless","vmess","shadowsocks","trojan","hysteria","hysteria2"]|index($node.protocol))!=null)
         | select(($node.proxySettings.tag // "")=="" and ($node.streamSettings.sockopt.dialerProxy // "")=="")
         | {key:($p+.tag),value:($p+$node.tag)}] | from_entries) as $single
    | ($ob | map(select(.protocol=="freedom") | .tag)) as $direct
    | ($ob | map(select(.protocol!="dns") | .tag)) as $ok
    | def target: if .==null then null elif . as $t | $direct|index([$t]) then "direct-"+$p+. else $p+. end;
      def allowed: . as $t | $nodes | index([$t])!=null;
      def chain: if .==null or .=="" then . elif allowed then $p+. else block end;
      {
      single:$single,
      inbound: {tag: "in-\($i)", listen: "127.0.0.1", port: ($port + $i), protocol: "socks",
        settings: {auth: "noauth", udp: true},
        sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}},
      outbounds: [ $ob[]
        | select(.protocol!="dns")
        | .tag |= target
        | if .proxySettings.tag then .proxySettings.tag |= chain else . end
        | .streamSettings = ((.streamSettings // {}) | .sockopt = ((.sockopt // {}) + {mark: $mark}))
        | if .streamSettings.sockopt.dialerProxy then .streamSettings.sockopt.dialerProxy |= chain else . end
        | if .streamSettings.xhttpSettings.downloadSettings.sockopt.dialerProxy then
            .streamSettings.xhttpSettings.downloadSettings.sockopt.dialerProxy |= chain else . end
        | if .streamSettings.xhttpSettings.extra.downloadSettings.sockopt.dialerProxy then
            .streamSettings.xhttpSettings.extra.downloadSettings.sockopt.dialerProxy |= chain else . end ],
      balancers: [ ($c.routing.balancers // [])[]
        | .tag |= pfx($p)
        | .selector |= map($p + .)
        | (.fallbackTag // "") as $f
        | .fallbackTag = (if $f!="" and any($ob[]; .tag==$f and
              (vpn or (.protocol=="loopback" and (.settings.inboundTag // "")!="")))
            then $p+$f else block end) ],
      rules: ([ ($c.routing.rules // [])[] | select(.inboundTag == null)
        | select($nodes|length>0)
        | select(.outboundTag == null or (.outboundTag as $t | $ok | index([$t])))
        | .inboundTag = ["in-\($i)"]
        | if .outboundTag then
            .outboundTag as $t | if ($direct|index([$t]))!=null and (scoped|not)
              then .outboundTag=block else .outboundTag |= target end
          else . end
        | if .balancerTag then .balancerTag |= pfx($p) else . end ]
        + [ {type: "field", inboundTag: ["in-\($i)"],
             outboundTag: (if ($nodes|length)==0 then block else $p+$nodes[0] end)} ]),
      obs: (($c.observatory.subjectSelector // []) | map($p + .)),
      bobs: (if ($nodes|length)==1 and ($single|length)>0
                and all($c.routing.balancers[]?; .tag as $b | $single[$p+$b]!=null)
              then [] else (($c.burstObservatory.subjectSelector // []) | map($p + .)) end),
      obsCfg: $c.observatory,
      bobsCfg: $c.burstObservatory
    } ] as $all
  | {
      log: {loglevel: "warning"},
      inbounds: [$all[].inbound],
      # Неизвестный тег не должен отправить запрос на первый выход другой страны.
      outbounds: ([{tag:block,protocol:"blackhole"}] + [$all[].outbounds[]]),
      dns: {servers:["tcp+local://127.0.0.1:7874"],disableFallback:true,queryStrategy:"UseIPv4"},
      routing: {domainStrategy: $ds, balancers: [$all[].balancers[]], rules: [$all[].rules[]]}
    }
  | if ([$all[].obs[]] | length) > 0
      then .observatory = ([$all[].obsCfg | select(. != null)][0] + {subjectSelector: [$all[].obs[]]})
      # Последовательный Xray ждёт probeInterval ПОСЛЕ КАЖДОГО хоста.
      # Для небольших объединённых подписок проверяем их за один цикл.
      | if ([$all[] | select(.obs|length>0)] | length) > 1
           and ([.outbounds[] | select(.protocol!="freedom" and .protocol!="blackhole" and .protocol!="dns" and .protocol!="loopback")] | length) <= 32
        then .observatory.enableConcurrency = true else . end
      else . end
  | if ([$all[].bobs[]] | length) > 0
      then .burstObservatory = ([$all[].bobsCfg | select(. != null)][0] + {subjectSelector: [$all[].bobs[]]}) else . end
  # Проверка профиля и внутренний DoH всегда используют VPN-маршрут.
  # Клиентское исключение www.gstatic.com продолжает работать в Mihomo.
  | .routing.rules = ([
      $all[] as $profile | $profile.inbound.tag as $in
      | ([$profile.rules[] | select((.balancerTag or .outboundTag)
          and ((.outboundTag // "") | startswith("direct-") | not)
          and ((keys - ["balancerTag","outboundTag","network","type","inboundTag","ruleTag"]) | length==0)
          and ((.network // "tcp,udp") | contains("tcp")))][0]) as $route
      | select($route!=null)
      | ($route | {type:"field",inboundTag:[$in],port:"443",network:"tcp"}
         + (if .balancerTag then {balancerTag} else {outboundTag} end))
      | (.+{ip:["8.8.8.8","8.8.4.4"]}), (.+{domain:["full:www.gstatic.com"]})
    ] + .routing.rules)
  # BEGIN CONNECTA LOOPBACK
  # Восстанавливаем только правила возврата loopback, не входы клиентских приложений.
  # У каждого профиля свой inboundTag, даже когда у всех исходных тег одинаковый.
  | . as $cfg
  | [ $source | to_entries[] | .value as $c | "c\(.key)-" as $p
      | [($c.outbounds // [])[] | select(.protocol=="loopback")
         | select((.settings.inboundTag|type)=="string" and .settings.inboundTag!="")
         | . as $loop | select(any($cfg.outbounds[];
             .protocol=="loopback" and .tag==($p+$loop.tag) and
             .settings.inboundTag==$loop.settings.inboundTag))
         | {tag:($p+.tag), back:.settings.inboundTag}] as $loops
      | select($loops|length>0)
      | ($loops | map(.back) | unique) as $back
      | [ ($c.routing.rules // [])[] | select(.inboundTag!=null)
          | .inboundTag = ([.inboundTag] | flatten | map(
              . as $in | select($back | index($in)!=null) | $p+.))
          | select(.inboundTag|length>0)
          | if .balancerTag then
              .balancerTag |= ($p+.) | .balancerTag as $target
              | select(any($cfg.routing.balancers[]; .tag==$target and
                  (.fallbackTag as $f | all($loops[]; .tag!=$f))))
            elif .outboundTag then
              .outboundTag |= ($p+.) | .outboundTag as $target
              | select(any($cfg.outbounds[]; .tag==$target and .protocol!="loopback"))
            else empty end
        ] as $returns
      | {prefix:$p, loops:$loops, rules:$returns}
    ] as $links
  | if ($links|length)>0 then
      ([$links[] as $l | $l.loops[] | {key:.tag,value:($l.prefix+.back)}] | from_entries) as $lookup
      | .outbounds |= map(if .protocol=="loopback" and $lookup[.tag] then
          .settings.inboundTag=$lookup[.tag] else . end)
      | .routing.rules += [$links[].rules[]]
      | .routing.rules += [{type:"field",inboundTag:($lookup|[.[]]|unique),outboundTag:block}]
    else . end
  # END CONNECTA LOOPBACK
  # Правила возврата уже восстановлены. Защитные правила сохраняют свой порядок.
  | ([$all[].single] | add // {}) as $single
  | .routing.rules |= map(
      if .balancerTag and $single[.balancerTag] and (.outboundTag==null)
      then .outboundTag=$single[.balancerTag] | del(.balancerTag) else . end)
  | .routing.balancers |= map(select($single[.tag]==null))
  | if .burstObservatory and (.burstObservatory.subjectSelector|length)==0 then del(.burstObservatory) else . end
  # Не даём префиксам селектора захватить внутренний loopback.
  | ( [.outbounds[] | select(.protocol=="loopback") | .tag] ) as $loopTags
  | def isolate: if . as $tag | $loopTags|index([$tag]) then "loop-"+. else . end;
  .outbounds |= map(.tag |= isolate)
  | .routing.balancers |= map(.fallbackTag |= isolate)
  | .routing.rules |= map(if .outboundTag then .outboundTag |= isolate else . end)
  # random/roundRobin с fallbackTag требуют Observatory даже без проверок.
  # При отсутствии наблюдателя оставляем обычный выбор узлов. Первый выход
  # уже blackhole, а прямые выходы исключены из всех префиксов селекторов.
  | if .observatory or .burstObservatory then . else
      .routing.balancers |= map(
        if ((.strategy.type // "random")|ascii_downcase|.=="random" or .=="roundrobin")
        then del(.fallbackTag) else . end)
    end
' "$TMP_DIR/raw" > "$TMP_DIR/config.json" || { log "Ошибка: не удалось разобрать JSON"; exit 1; }
}

# Свежий Xray с GitHub (XTLS/Xray-core) — если версия из репозитория OpenWrt не знает Hysteria.
# Новая версия сначала проверяет весь конфиг и только потом заменяет старую.
xray_upgrade() {
  [ "$XRAY" = /usr/bin/xray ] || return 1
  # Архив и распакованный Xray временно лежат в оперативной памяти (/tmp) — на слабых роутерах не рискуем
  MA=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null)
  [ "${MA:-0}" -ge 90 ] || { log "Мало свободной оперативной памяти (${MA:-?} МБ) — обновление Xray пропущено"; return 1; }
  A=$(. /etc/openwrt_release 2>/dev/null; echo "$DISTRIB_ARCH")
  case "$A" in
    aarch64*)                F=arm64-v8a ;;
    arm_arm1176*|arm_arm926*) F=arm32-v6 ;;
    arm_*)                   F=arm32-v7a ;;
    mipsel_*)                F=mips32le ;;
    mips_*)                  F=mips32 ;;
    x86_64*)                 F=64 ;;
    i386*)                   F=32 ;;
    riscv64*)                F=riscv64 ;;
    *) log "Неизвестная архитектура роутера ($A), обновить Xray не получится"; return 1 ;;
  esac
  command -v unzip >/dev/null 2>&1 || { apk add unzip >/dev/null 2>&1 || opkg install unzip >/dev/null 2>&1; } || true
  command -v unzip >/dev/null 2>&1 || { log "Нет unzip — обновить Xray не получится"; return 1; }
  N=/tmp/xray-new; rm -rf "$N"; mkdir -p "$N"
  log "Скачиваю свежий Xray (linux-$F) с GitHub..."
  curl -fsSL --max-time 300 -o "$N/x.zip" "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-$F.zip" \
    || { log "Не удалось скачать Xray с GitHub"; rm -rf "$N"; return 1; }
  unzip -o -q "$N/x.zip" xray -d "$N" >/dev/null 2>&1; rm -f "$N/x.zip"
  [ -s "$N/xray" ] || { log "Не удалось распаковать Xray"; rm -rf "$N"; return 1; }
  chmod +x "$N/xray"
  "$N/xray" run -test -c "$TMP_DIR/config.json" >"$TMP_DIR/test-new.log" 2>&1 \
    || { log "Новая версия Xray тоже не приняла конфиг. Подробности: $TMP_DIR/test-new.log"; rm -rf "$N"; return 1; }
  XB=$(command -v xray)
  NEW=$(du -k "$N/xray" | cut -f1)
  AV=$(df -k "$(dirname "$XB")" | awk 'NR==2 {print $4}')
  [ "$AV" -gt $((NEW + 512)) ] \
    || { log "Не хватает места во флеш-памяти для новой версии Xray (нужно ~$((NEW/1024)) МБ)"; rm -rf "$N"; return 1; }
  cp "$N/xray" "$XB.new" && chmod +x "$XB.new" && mv "$XB.new" "$XB" ||
    { rm -f "$XB.new"; rm -rf "$N"; log "Не удалось сохранить Xray. Прежнее ядро оставлено."; return 1; }
  rm -rf "$N"
  log "Xray обновлён до $(xray version 2>/dev/null | head -1 | awk '{print $2}') — серверы Hysteria работают"
}

build_xray 0
if ! "$XRAY" run -test -c "$TMP_DIR/config.json" >"$TMP_DIR/test.log" 2>&1; then
  if grep -qi hysteria "$TMP_DIR/test.log" && [ "$CONNECTA_INSTALL" != probe ] && xray_upgrade; then
    :   # конфиг с Hysteria уже собран и проверен новой версией Xray
  elif grep -qi hysteria "$TMP_DIR/test.log"; then
    # Обновить Xray не удалось — собираем балансеры из остальных серверов
    build_xray 1
    if "$XRAY" run -test -c "$TMP_DIR/config.json" >"$TMP_DIR/test.log" 2>&1; then
      log "Xray $("$XRAY" version 2>/dev/null | head -1 | awk '{print $2}') не принял Hysteria. Эти серверы пропущены."
    else
      log "Ошибка: Xray не принял конфиг, оставляю старый. Подробности: $TMP_DIR/test.log"
      exit 1
    fi
  else
    log "Ошибка: Xray не принял конфиг, оставляю старый. Подробности: $TMP_DIR/test.log"
    exit 1
  fi
fi

# Конфиг SSClash: шаблон + по одному прокси на каждый балансер
jq -r --argjson port "$BASE_PORT" --slurpfile xray "$TMP_DIR/config.json" '
  ([$xray[0].outbounds[] | select(.protocol!="blackhole" and .protocol!="loopback"
     and .protocol!="dns" and .protocol!="freedom") | .tag | split("-")[0]] | unique) as $usable
  | (if type == "array" then . else [.] end)
  | to_entries[] | .key as $idx | select($usable | index("c\($idx)"))
  # clash-rules ищет server: построчно. Держим IP отдельно от остальных полей.
  | ((.value.remarks // "Сервер \(.key)") | tojson | split("server:") | join("server\\u003a")) as $name
  | "  - name: \($name)\n    type: socks5\n    server: 127.0.0.1\n    port: \($port + .key)\n    udp: true"' \
  "$TMP_DIR/raw" > "$TMP_DIR/proxies.yaml" || exit 1
[ -s "$TMP_DIR/proxies.yaml" ] || { log "Нет пригодных VPN-выходов. Оставляю прежнюю конфигурацию."; exit 1; }

if [ "$CONNECTA_INSTALL" = probe ]; then exit 0; fi
fi

# Именованные профили основной подписки. Отдельный вход Mihomo на страну
# позволяет выбирать её по MAC до проксирования, без закрепления IP в DHCP.
# Сохраняем порты прежних имён, даже если подписка поменяла порядок профилей.
old=$(sed -n 's/^# connecta-countries //p' "$CLASH_CONF" 2>/dev/null | head -1)
jq -c --argjson old "${old:-[]}" --slurpfile xray "$TMP_DIR/config.json" '
  # Стандартный jq в OpenWrt собран без Oniguruma. Имя для сравнения
  # приводим к нижнему регистру, исходное имя профиля не изменяем.
  def automatic:
    ascii_downcase | explode | map(if .>=1040 and .<=1071 then .+32 else . end) | implode
    | contains("авто-выбор") or contains("авто выбор") or contains("автовыбор")
      or contains("auto-select") or contains("auto select") or contains("autoselect");
  # Не предлагать как VPN профили, в которых после фильтрации остались
  # только локальные выходы, например из-за неподдерживаемого протокола.
  ([$xray[0].outbounds[] |
    select(.protocol!="freedom" and .protocol!="blackhole" and .protocol!="dns" and .protocol!="loopback") |
    .tag | strings | split("-")[0]] | unique) as $usable |
  (if type=="array" then . else [.] end)
  | [to_entries[] | .key as $idx | select($usable | index("c\($idx)"))
      | .value.remarks | select(type=="string") | select(length>0 and length<=192)
      | select(all(explode[]; .>=32 and (. < 127 or . > 159)))
      | select(automatic|not)]
  | group_by(.) | map(select(length==1) | .[0]) as $names
  | ($old | map({key:.name,value:.port}) | from_entries) as $known
  | ($old | map(.port)) as $used
  | ([range(18080;18080+($names|length)+($old|length))] - $used) as $free
  | reduce $names[] as $name ({out:[],i:0};
      .out += [{name:$name,port:($known[$name] // $free[.i])}]
      | if $known[$name] then . else .i+=1 end)
  | .out | map(select(.port>=18080 and .port<32768))' \
  "$TMP_DIR/raw" > "$TMP_DIR/countries.json" || { log "Ошибка списка стран"; exit 1; }
country_parts() {
  jq -r "$1" "$TMP_DIR/countries.json" > "$TMP_DIR/$2" || exit 1
}
country_parts 'if length>0 then "listeners:", (.[] |
  "  - " + ({name:"conn-in-\(.port)", type:"tproxy", listen:"127.0.0.1", port, udp:true}|tojson))
  else empty end' listeners.yaml
# Псевдоним защищает синтаксис правил от пробелов, запятых и скобок в названиях.
country_parts '.[] | "  - " + ({name:"conn-via-\(.port)", type:"select", hidden:true, proxies:[.name]}|tojson)' aliases.yaml
country_parts '.[] | "  - IN-NAME,conn-in-\(.port),conn-via-\(.port)"' routes.yaml
country_parts '.[] | "  - AND,((IN-NAME,conn-in-\(.port)),(RULE-SET,ru-geoblock)),conn-via-\(.port)"' georoutes.yaml

# Личные исключения: домены из /etc/connecta/direct.list идут без VPN (по одному на строку)
: > "$TMP_DIR/direct.yaml"
if [ -f /etc/connecta/direct.list ]; then
  sed 's/#.*//; s/[[:space:]]//g; /^$/d' /etc/connecta/direct.list \
    | while read -r d; do
        case "$d" in
          *[!0-9./]*) echo "  - DOMAIN-SUFFIX,$d,DIRECT" ;;
          */*)        echo "  - IP-CIDR,$d,DIRECT,no-resolve" ;;
          *)          echo "  - IP-CIDR,$d/32,DIRECT,no-resolve" ;;
        esac
      done > "$TMP_DIR/direct.yaml"
fi
# Генерируем DNS-политику из итоговых правил, включая direct.list и режим за границей.
# Только точные адреса узлов/подписки разрешаем до запуска туннеля. Для сайтов
# без исключения нет DNS через WAN даже при пустом ответе группы.
dns_policy() {
  jq -r '.outbounds[] | select(.protocol!="blackhole" and .protocol!="freedom" and .protocol!="loopback")
    | (.settings.vnext[]?.address,.settings.servers[]?.address,
    .settings.address,.streamSettings.xhttpSettings.downloadSettings.address,
    .streamSettings.xhttpSettings.extra.downloadSettings.address) | strings' "$TMP_DIR/config.json" > "$TMP_DIR/bootstrap" || return 1
  printf '%s\n' "$SUB_URL" "$SUB2" | sed -n 's|^https*://\([^/:@]*\).*|\1|p' >> "$TMP_DIR/bootstrap"
  # Xray может содержать дополнительные прямые правила для конкретных имён.
  jq -r '. as $cfg | .routing.rules[] | select((.outboundTag // "")|startswith("direct-c"))
    | (.domain[]?,.domains[]?) | strings |
    if startswith("full:") then .[5:] elif startswith("domain:") then "+."+.[7:] else empty end' \
    "$TMP_DIR/config.json" >> "$TMP_DIR/bootstrap" || return 1
  # Только объявленная локальная зона dnsmasq, без внешнего upstream.
  local_zone=$(uci -q get 'dhcp.@dnsmasq[0].local' 2>/dev/null | sed -n 's|^/\([a-zA-Z0-9._-]*\)/$|\1|p')
  awk -v zone="$local_zone" -v file="$TMP_DIR/bootstrap" -v q="'" '
    function policy(k,v) {
      k=tolower(k)
      if (k=="" || seen[k]++) return
      print "    " q k q ": " v
    }
    function valid(k) {return k ~ /^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/ && k !~ /^[0-9.]+$/}
    BEGIN {
      direct="[https://77.88.8.8/dns-query, https://8.8.8.8/dns-query]"
      vpn="[" q "https://8.8.8.8/dns-query#🛡️ VPN" q ", " q "https://8.8.4.4/dns-query#🛡️ VPN" q "]"
      if (valid(zone)) policy("+." zone,"[127.0.0.1:53]")
      while ((getline h < file)>0) {
        n=h; sub(/^\+\./,"",n); if (valid(n)) policy(h,direct)
      }
      close(file)
    }
    /^  [a-zA-Z0-9_-]+: .*behavior: (domain|classical)/ {k=$1; sub(/:$/,"",k); sets[k]=1}
    /^rules:$/ {rules=1; next}
    rules && /^  - / {
      line=substr($0,5); sub(/[[:space:]]+#.*/,"",line); split(line,f,",")
      k=f[2]; dest=f[3]=="DIRECT"?direct:vpn
      if (f[1]=="RULE-SET" && sets[k]) policy("rule-set:" k,dest)
      if (f[1]=="DOMAIN-SUFFIX" && valid(k)) policy("+." k,dest)
      if (f[1]=="DOMAIN" && valid(k)) policy(k,dest)
    }' "$TMP_DIR/clash.raw" > "$TMP_DIR/policy" || return 1
  awk -v file="$TMP_DIR/policy" '/^#DNS_POLICY#$/ {while ((getline line < file)>0) print line; next} {print}' \
    "$TMP_DIR/clash.raw" > "$TMP_DIR/clash.yaml"
}
# Свои группы и правила (не перезаписываются): /etc/connecta/groups.yaml, /etc/connecta/rules.yaml
build_clash() {  # $1 = 1 — со своими группами, правилами и второй подпиской, 0 — без них
  SUB2=""
  : > "$TMP_DIR/cgroups.yaml"; : > "$TMP_DIR/crules.yaml"; : > "$TMP_DIR/providers.yaml"
  if [ "$1" = 1 ]; then
    [ -f /etc/connecta/groups.yaml ] && cp /etc/connecta/groups.yaml "$TMP_DIR/cgroups.yaml"
    [ -f /etc/connecta/rules.yaml ] && cp /etc/connecta/rules.yaml "$TMP_DIR/crules.yaml"
    # Вторая подписка (другой провайдер): Mihomo сам загружает её серверы и добавляет в общие группы
    if [ -s /etc/connecta/sub2 ]; then
      SUB2=$(head -1 /etc/connecta/sub2)
      . "$DIR/wan.sh"
      SUB2_DEV=$(wan_device "$(wan_network)") || {
        log "Нет устройства WAN для второй подписки, сохраняю предыдущую конфигурацию"; exit 1
      }
      cat > "$TMP_DIR/providers.yaml" <<EOP
proxy-providers:
  sub2:
    type: http
    url: '$SUB2'
    interval: 21600
    path: ./providers/sub2.yaml
    header:
      User-Agent: ['clash.meta']
      x-hwid: ['$HWID']
    health-check:
      enable: true
      url: 'https://www.gstatic.com/generate_204'
      interval: 300
      timeout: 10000
    override:
      additional-prefix: '② '
      routing-mark: 2
EOP
      printf "      interface-name: '%s'\n" "$SUB2_DEV" >> "$TMP_DIR/providers.yaml"
    fi
  fi
  # Свои настройки роутера (не перезаписываются): пароль панели, режим «за границей», выбор панели
  SECRET_V=""; [ -s /etc/connecta/secret ] && SECRET_V=$(head -1 /etc/connecta/secret)
  UI_V=""; [ -s /etc/connecta/ui ] && UI_V=$(head -1 /etc/connecta/ui)
  ABROAD_V=0; [ -f /etc/connecta/abroad ] && ABROAD_V=1
  SECRET="$SECRET_V" UIURL="$UI_V" awk -v ab="$ABROAD_V" -v q="'" \
      -v dir="$TMP_DIR" \
      -v f="$TMP_DIR/proxies.yaml" -v g="$TMP_DIR/direct.yaml" \
      -v cg="$TMP_DIR/cgroups.yaml" -v cr="$TMP_DIR/crules.yaml" -v pv="$TMP_DIR/providers.yaml" '
    function part(file, line) { while ((getline line < file)>0) print line; close(file) }
    BEGIN { getline catalog < (dir "/countries.json"); print "# connecta-countries " catalog }
    /^#PROXIES#$/ { part(f); part(dir "/listeners.yaml"); next }
    /^#PROVIDERS#$/ { while ((getline l < pv) > 0) print l; next }
    /^#CUSTOM_GROUPS#$/ { part(dir "/aliases.yaml"); part(cg); next }
    /^#SECRET#$/ { if (ENVIRON["SECRET"] != "") print "secret: " q ENVIRON["SECRET"] q; next }
    /^external-ui-url:/ { if (ENVIRON["UIURL"] != "") { print "external-ui-url: " q ENVIRON["UIURL"] q; next } }
    skip { next }
    /^  - RULE-SET,ru-geoblock,/ { part(dir "/georoutes.yaml") }
    /^  - RULE-SET,telegram,/ { part(dir "/routes.yaml") }
    { print }
    /^rules:$/ { while ((getline l < g) > 0) print l; while ((getline l < cr) > 0) print l }
    # Режим «за границей»: после локальных адресов всё идёт через VPN, российские списки не применяются
    ab == 1 && /^  - RULE-SET,private-domains,DIRECT$/ { part(dir "/routes.yaml"); print "  - MATCH,🛡️ VPN"; skip = 1 }' \
    "$DIR/clash-template.yaml" > "$TMP_DIR/clash.raw" || exit 1
  dns_policy || { log "Не удалось собрать DNS-политику"; exit 1; }
}
build_clash 1
if [ -s "$TMP_DIR/cgroups.yaml" ] || [ -s "$TMP_DIR/crules.yaml" ] || [ -s "$TMP_DIR/providers.yaml" ]; then
  if [ -x /opt/clash/bin/clash ] && ! /opt/clash/bin/clash -d /opt/clash -f "$TMP_DIR/clash.yaml" -t >"$TMP_DIR/clash-test.log" 2>&1; then
    log "Внимание: ошибка в своих группах/правилах или во второй подписке — применяю без них. Подробности: $TMP_DIR/clash-test.log"
    build_clash 0
  fi
fi

if ! /opt/clash/bin/clash -d /opt/clash -f "$TMP_DIR/clash.yaml" -t >"$TMP_DIR/routes-test.log" 2>&1; then
  log "Mihomo не принял конфигурацию. Оставляю прежнюю. См. $TMP_DIR/routes-test.log"
  exit 1
fi

# Включаем защиту до перезапуска, после проверки обеих конфигураций.
# На старой версии нет отдельного признака явного отключения.
if [ "$CONNECTA_INSTALL" = 1 ]; then
  . "$DIR/wan.sh"
  wan_device "$(wan_network)" >/dev/null || {
    log "Не найден активный WAN. Укажите сеть провайдера командой connecta wan <сеть>."; exit 1
  }
  [ -f /etc/connecta/killswitch-off ] || touch /etc/connecta/killswitch || exit 1
  /usr/bin/connecta-ks.sh apply || { log "Не удалось включить защиту LAN"; exit 1; }
fi

# Сначала запускаем DNS Mihomo с актуальными именами серверов. Xray делает
# первичную проверку сразу при запуске. Не перезапускаем его дважды.
restart_xray=0
restart_clash=0
if ! cmp -s "$TMP_DIR/config.json" "$DIR/config.json"; then
  cp "$TMP_DIR/config.json" "$DIR/config.json.new" && mv "$DIR/config.json.new" "$DIR/config.json" || exit 1
  restart_xray=1
fi
if ! cmp -s "$TMP_DIR/clash.yaml" "$CLASH_CONF"; then
  cp "$TMP_DIR/clash.yaml" "$CLASH_CONF.new" && mv "$CLASH_CONF.new" "$CLASH_CONF" || exit 1
  restart_clash=1
fi
if [ "$PLAN_WAS_OFF" = 1 ] && [ ! -f "$PLAN_OFF" ]; then
  restart_clash=1; restart_xray=1
fi
if [ "$restart_clash" = 1 ]; then
  action=restart
  # stop на ещё не запускавшемся SSClash стирает параметры dnsmasq без .dns_backup.
  if [ -f "$DIR/first.pending" ] && [ ! -f /opt/clash/.dns_backup ] &&
     ! pidof clash >/dev/null && ! pidof mihomo >/dev/null; then action=start; fi
  /etc/init.d/clash "$action" 2>/dev/null || { log "Ошибка запуска SSClash"; exit 1; }
  log "SSClash: список серверов обновлён"
elif [ "$CONNECTA_INSTALL" = 1 ] && ! pidof clash >/dev/null && ! pidof mihomo >/dev/null; then
  /etc/init.d/clash start || { log "Ошибка запуска SSClash"; exit 1; }
fi
if [ "$restart_xray" = 1 ] || [ "$CONNECTA_INSTALL" = 1 ]; then
  /etc/init.d/xray-sub enable || exit 1
  /etc/init.d/xray-sub restart 2>/dev/null || { log "Не удалось перезапустить Xray"; exit 1; }
  log "Xray: профиль и WAN применены"
fi

if [ "$GL" = 1 ] || [ -s /etc/connecta/devices.list ]; then
  /usr/bin/connecta-ks.sh apply || { log "Не удалось обновить правила устройств"; exit 1; }
fi
log "Готово. Серверы: $(tr '\n' ';' < "$TMP_DIR/list.txt")"
EOS
chmod +x /usr/bin/xray-sub-update.sh

# ---------- 5b. Команда connecta для исключений ----------
put /usr/bin/connecta <<'EOC'
#!/bin/sh
# connecta add <сайт>   — сайт пойдёт без VPN
# connecta del <сайт>   — снова через VPN
# connecta list         — список исключений
# connecta abroad on|off      — режим «за границей»
# connecta password <пароль>  — пароль на панель управления (:9090)
# connecta killswitch on|off  — нет VPN — нет интернета
# connecta ui <название|ссылка> — другая панель управления
LIST=/etc/connecta/direct.list
CF=/etc/connecta
mkdir -p /etc/connecta; touch "$LIST"

clean() {  # https://www.site.ru/page?x=1 -> site.ru ; 1.2.3.4:443 -> 1.2.3.4 ; 1.2.3.0/24 остаётся
  x=$(echo "$1" | tr 'A-Z' 'a-z' | sed -E 's#^[a-z]+://##')
  if echo "$x" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?(:[0-9]+)?$'; then
    echo "$x" | sed -E 's#:[0-9]+$##'
  else
    echo "$x" | sed -E 's#[/:?\#].*$##; s#^www\.##'
  fi
}
apply() { /usr/bin/xray-sub-update.sh >/dev/null 2>&1 && echo "Применено." || echo "Сохранено, применится при следующем обновлении подписки."; }

# Обращение к панели Mihomo (с паролем, если он задан)
api() {  # api МЕТОД /путь [аргументы curl]
  m=$1; p=$2; shift 2
  sc=$(head -1 "$CF/secret" 2>/dev/null)
  if [ -n "$sc" ]; then curl -s -m 10 -H "Authorization: Bearer $sc" -X "$m" "http://127.0.0.1:9090$p" "$@"
  else curl -s -m 10 -X "$m" "http://127.0.0.1:9090$p" "$@"; fi
}
wait_api() { i=0; while [ "$i" -lt 25 ]; do api GET /version 2>/dev/null | grep -q version && return 0; sleep 1; i=$((i+1)); done; return 1; }
sel() {  # sel «группа» «сервер» — выбрать сервер в группе
  g=$(printf '%s' "$1" | jq -sRr @uri)
  api PUT "/proxies/$g" -H 'Content-Type: application/json' -d "$(jq -nc --arg n "$2" '{name:$n}')" >/dev/null
}
paused() { nft list table inet connecta_pause >/dev/null 2>&1; }
vpn_on() { ! paused && [ ! -f /etc/xray-sub/plan-off ] && { pidof clash >/dev/null 2>&1 || pidof mihomo >/dev/null 2>&1; }; }
abroad_select() {
  vpn_on || return 0
  wait_api || { echo "Панель Mihomo пока не отвечает — выбор сервера сделайте позже: connecta abroad on"; return 0; }
  if [ -f "$CF/abroad" ]; then
    n=$(api GET /proxies | jq -r '.proxies["🛡️ VPN"].all[]' 2>/dev/null | grep 'Россия' | grep -v 'БС' | head -1)
    if [ -n "$n" ]; then sel "🛡️ VPN" "$n"; echo "Выбран сервер: $n"
    else echo "В подписке нет сервера «Россия» — выберите сервер вручную в панели (группа 🛡️ VPN)."; fi
  else
    sel "🛡️ VPN" "♻️ Авто с резервом"; echo "Сервер выбирается автоматически."
  fi
}
setpw() {  # проверка и сохранение пароля панели
  case "$1" in
    *[!A-Za-z0-9._@#%+=:,!~-]*) echo "Пароль может содержать только латинские буквы, цифры и символы . _ @ # % + = : , ! ~ -"; return 1 ;;
  esac
  [ "${#1}" -ge 6 ] || { echo "Пароль слишком короткий — минимум 6 символов."; return 1; }
  ( umask 077; echo "$1" > "$CF/secret" )
}
ui_url() {
  case "$1" in
    zashboard|default) echo "https://github.com/Zephyruso/zashboard/releases/latest/download/dist-no-fonts.zip" ;;
    metacubexd)        echo "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip" ;;
    yacd)              echo "https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip" ;;
  esac
}
# Скачать панель сами (curl идёт через VPN роутера — ядро Mihomo качает напрямую, а GitHub у части
# провайдеров недоступен) и заменить /opt/clash/ui только если всё скачалось и распаковалось.
ui_install() {  # ui_install ССЫЛКА
  if ! command -v unzip >/dev/null 2>&1; then
    echo "Устанавливаю unzip..."
    if command -v apk >/dev/null 2>&1; then apk add unzip >/dev/null 2>&1; else opkg update >/dev/null 2>&1; opkg install unzip >/dev/null 2>&1; fi
  fi
  command -v unzip >/dev/null 2>&1 || { echo "Не удалось установить unzip. Установите вручную: apk add unzip (или opkg install unzip)"; return 1; }
  T=/tmp/connecta-ui; rm -rf "$T"; mkdir -p "$T/x"
  curl -fsSL -m 180 -o "$T/ui.zip" "$1" || { echo "Не удалось скачать панель: $1"; rm -rf "$T"; return 1; }
  unzip -q -o "$T/ui.zip" -d "$T/x" || { echo "Архив панели повреждён или не распаковался"; rm -rf "$T"; return 1; }
  idx=$(find "$T/x" -name index.html 2>/dev/null | awk '{print length($0), $0}' | sort -n | head -1 | cut -d' ' -f2-)
  [ -n "$idx" ] || { echo "В архиве нет index.html — это не панель управления"; rm -rf "$T"; return 1; }
  rm -rf /opt/clash/ui.new
  mv "$(dirname "$idx")" /opt/clash/ui.new || { echo "Не удалось подготовить панель"; rm -rf "$T"; return 1; }
  rm -rf /opt/clash/ui; mv /opt/clash/ui.new /opt/clash/ui
  rm -rf "$T"
  return 0
}

# Проверяем фактическую службу, а не только имя из настроек.
wan_status() {
  net=$(wan_network)
  dev=$(wan_device "$net") || dev=""
  echo "WAN: $net → ${dev:-не найден}"
  cfg=$(ubus call service list '{"name":"xray-sub"}' 2>/dev/null |
    jq -r '.["xray-sub"].instances[]? | select(.running) | .command[-1]' | head -1)
  case "$cfg" in
    /var/run/connecta-xray.json)
      bound=$(jq -r '[.outbounds[].streamSettings.sockopt.interface | strings] | unique | join(", ")' "$cfg")
      echo "Xray: ${bound:-нет привязки}, метка 2" ;;
    /etc/xray-sub/config.json) echo "Нет привязки Xray. Задайте сеть командой connecta wan <сеть>."; return 1 ;;
    *) echo "Xray не запущен или статус недоступен."; return 1 ;;
  esac
}

check_profiles() {
  # Проверка каждого SOCKS отдельно, без массового запуска и без выбора общей группы.
  jq -r --arg port "$1" '
    . as $c | .inbounds[] | select(.protocol=="socks")
    | select($port=="" or (.port|tostring)==$port)
    | ("c"+(.tag|ltrimstr("in-"))+"-") as $prefix
    | [.port, any($c.outbounds[];
        ((.tag // "") | startswith($prefix)) and .protocol!="freedom" and .protocol!="blackhole" and .protocol!="dns" and .protocol!="loopback")]
    | @tsv' "$cfg" | while read -r port usable; do
      printf '%s — ' "$port"
      if [ "$usable" != true ]; then echo "нет поддерживаемых VPN-выходов"; continue; fi
      result=$(curl -q -s --noproxy '' -o /dev/null -w '%{http_code} %{time_total}' --max-time 12 \
        -x "socks5h://127.0.0.1:$port" https://www.gstatic.com/generate_204)
      rc=$?
      case "$rc:$result" in
        "0:204 "*) echo "HTTP 204, ${result#* } с" ;;
        28:*) echo "тайм-аут (12 с)" ;;
        *) echo "ошибка curl $rc, HTTP ${result%% *}" ;;
      esac
    done
}

if paused; then
  case "$1:$2" in
    pause:|resume:|status:|version:|plan:|devices:*|countries:|wan:|password:|pass:|ui:|abroad:status|abroad:|ks:status|killswitch:status|ks:|killswitch:|:) ;;
    *) echo "VPN на паузе. Для изменения настроек выполните connecta resume."; exit 1 ;;
  esac
fi
case "$1" in
  uninstall)
    mkdir /tmp/connecta-service.lock 2>/dev/null || { echo "Connecta занята. Повторите позже."; exit 1; }
    trap 'rmdir /tmp/connecta-service.lock' EXIT
    trap 'exit 1' INT TERM HUP
    sh /etc/xray-sub/uninstall.sh uninstall
    exit $? ;;
  pause|resume) exec /usr/bin/connecta-ks.sh "$1" ;;
  lite) exec /usr/bin/connecta-ks.sh lite "$2" ;;
  wan)
    . /etc/xray-sub/wan.sh
    case "$2" in
      '') wan_status; exit $? ;;
      auto) wan_device wan >/dev/null || { echo "Сеть wan сейчас недоступна."; exit 1; }
            rm -f "$CF/wan" ;;
      lan|loopback|*[!a-zA-Z0-9_-]*) echo "Укажите имя внешней сети OpenWrt, например wan."; exit 1 ;;
      *) wan_device "$2" >/dev/null || { echo "Сеть $2 не активна или не подходит."; exit 1; }
         printf '%s\n' "$2" > "$CF/wan.new" && mv "$CF/wan.new" "$CF/wan" || exit 1 ;;
    esac
    /etc/init.d/xray-sub restart || exit 1
    if [ -s "$CF/sub2" ]; then /usr/bin/xray-sub-update.sh >/dev/null || echo "Для второй подписки повторите xray-sub-update.sh"; fi
    echo "Настройка применена. Проверка: connecta wan" ;;
  check-start) exec /etc/xray-sub/startcheck.sh ;;
  check)
    . /etc/xray-sub/wan.sh
    wan_status || exit 1
    if [ -n "$2" ] && ! jq -e --arg p "$2" 'any(.inbounds[]; .protocol=="socks" and (.port|tostring)==$p)' "$cfg" >/dev/null; then
      echo "Нет такого порта профиля."; exit 1
    fi
    check_profiles "$2" ;;
  devices)
    /usr/bin/connecta-ks.sh devices "$2" "$3" | jq -r '.devices[] |
      [if .direct then "Без VPN" elif .country then .country + (if .missing then " (нет в подписке)" else "" end)
       else "Общие правила" end, .mac, .ip, .name,
       (if .online then "Онлайн" else "Офлайн" end), (.download // "-"), (.upload // "-"),
       (.profiles | join(", "))] | @tsv' ;;
  rename)
    [ "$#" -ge 3 ] && [ "$#" -le 4 ] || { echo "connecta rename MAC 'Имя' [auto|phone|pc|tv|tablet|console|other]"; exit 1; }
    exec /usr/bin/connecta-ks.sh rename "$2" "$3" "$4" ;;
  countries)
    /usr/bin/connecta-ks.sh devices | jq -r '.countries[]' ;;
  country)
    [ "$#" = 3 ] || { echo "Пример: connecta country 02:11:22:33:44:55 '🇩🇪 Германия'"; exit 1; }
    exec /usr/bin/connecta-ks.sh country "$2" "$3" ;;
  bypass|restore)
    [ "$#" = 2 ] || { echo "Пример: connecta $1 02:11:22:33:44:55"; exit 1; }
    exec /usr/bin/connecta-ks.sh "$1" "$2" ;;
  add)
    [ -n "$2" ] || { echo "Пример: connecta add sberbank.ru"; exit 1; }
    shift
    for a in "$@"; do
      d=$(clean "$a"); [ -n "$d" ] || continue
      if grep -qxF "$d" "$LIST"; then echo "Уже в списке: $d"; else echo "$d" >> "$LIST"; echo "Без VPN: $d"; fi
    done
    apply ;;
  del|rm)
    [ -n "$2" ] || { echo "Пример: connecta del sberbank.ru"; exit 1; }
    shift
    for a in "$@"; do
      d=$(clean "$a")
      if grep -qxF "$d" "$LIST"; then grep -vxF "$d" "$LIST" > "$LIST.tmp"; mv "$LIST.tmp" "$LIST"; echo "Снова через VPN: $d"; else echo "Нет в списке: $d"; fi
    done
    apply ;;
  list|ls)
    if [ -s "$LIST" ]; then echo "Без VPN:"; sed 's/^/  • /' "$LIST"; else echo "Список исключений пуст."; fi ;;
  sub2)
    case "$2" in
      ""|status)
        if [ -s /etc/connecta/sub2 ]; then echo "Вторая подписка: $(head -1 /etc/connecta/sub2)"; else echo "Вторая подписка не подключена."; fi ;;
      off|del|rm)
        rm -f /etc/connecta/sub2; echo "Вторая подписка отключена."; apply ;;
      http://*|https://*)
        case "$2" in *"'"*|*'"'*|*" "*) echo "В ссылке есть кавычки или пробелы — проверьте её."; exit 1 ;; esac
        echo "$2" > /etc/connecta/sub2; echo "Вторая подписка подключена."; apply ;;
      *) echo "Пример: connecta sub2 'https://провайдер/ссылка'   (отключить: connecta sub2 off)"; exit 1 ;;
    esac ;;
  update)
    /usr/bin/connecta-autoupdate.sh now ;;
  autoupdate)
    case "$2" in
      off) touch /etc/connecta/no-autoupdate; echo "Автообновление выключено." ;;
      on)  rm -f /etc/connecta/no-autoupdate; echo "Автообновление включено." ;;
      *)   echo "connecta autoupdate on | off" ;;
    esac ;;
  abroad)
    case "$2" in
      on)
        touch "$CF/abroad"
        echo "Режим «за границей» включён: всё, кроме локальной сети, идёт через VPN (сервер «Россия»)."
        apply; abroad_select ;;
      off)
        rm -f "$CF/abroad"
        echo "Режим «за границей» выключен: российские сайты снова идут напрямую."
        apply; abroad_select ;;
      ""|status)
        if [ -f "$CF/abroad" ]; then echo "Режим «за границей»: включён. Выключить: connecta abroad off"
        else echo "Режим «за границей»: выключен. Включить: connecta abroad on"; fi ;;
      *) echo "connecta abroad on | off"; exit 1 ;;
    esac ;;
  password|pass)
    case "$2" in
      "")
        if [ -s "$CF/secret" ]; then echo "Пароль панели задан. Сменить: connecta password НОВЫЙ_ПАРОЛЬ   Отключить: connecta password off"
        else echo "Пароль панели не задан. Задать: connecta password ПАРОЛЬ   (или connecta password new — случайный)"; fi ;;
      off) rm -f "$CF/secret"; echo "Пароль панели отключён."; apply ;;
      new) pw=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 12); setpw "$pw" && { echo "Пароль панели: $pw"; apply; } ;;
      *)   setpw "$2" && { echo "Пароль панели задан — панель :9090 будет его спрашивать."; apply; } ;;
    esac ;;
  killswitch|ks)
    case "$2" in
      on)
        if [ -f /etc/xray-sub/plan-off ]; then echo "VPN сейчас выключен из-за тарифа — интернет будет заблокирован."
        elif ! vpn_on; then echo "VPN сейчас не запущен: включение отрежет интернет. Сначала запустите VPN (/etc/init.d/clash start)."; exit 1; fi
        rm -f "$CF/killswitch-off"; touch "$CF/killswitch"; /etc/init.d/connecta-ks enable 2>/dev/null; /usr/bin/connecta-ks.sh apply || exit 1
        echo "Защита включена для устройств по общим правилам. Исключения по MAC работают напрямую."
        echo "Выключить: connecta killswitch off" ;;
      off)
        touch "$CF/killswitch-off" || exit 1; rm -f "$CF/killswitch"; /usr/bin/connecta-ks.sh apply || exit 1
        echo "Дополнительная защита выключена. DNS, IPv6 и перехватываемые TCP/UDP остаются защищены. Прямой доступ — в режиме «Без VPN» для выбранного устройства." ;;
      ""|status)
        if paused; then echo "Ручная пауза. Все устройства выходят напрямую без защиты. Включить VPN: connecta resume"
        elif ! nft list table inet connecta_guard >/dev/null 2>&1; then echo "Правила защиты LAN не загружены. Проверьте /usr/bin/connecta-ks.sh apply"; exit 1
        elif [ ! -f "$CF/killswitch" ]; then echo "Защита TCP/UDP, IPv6 и DNS действует. Для остальных протоколов: connecta killswitch on"
        elif nft list table inet connecta_ks >/dev/null 2>&1; then echo "Защита «нет VPN — нет интернета»: включена и действует."
        else echo "Защита включена, но сейчас не действует (правило не загружено): connecta killswitch on"; fi ;;
      *) echo "connecta killswitch on | off"; exit 1 ;;
    esac ;;
  ui)
    if [ -z "$2" ]; then
      cur=$(head -1 "$CF/ui" 2>/dev/null)
      if [ -z "$cur" ]; then echo "Панель управления: zashboard (по умолчанию)"; else echo "Панель управления: $cur"; fi
      echo "Сменить: connecta ui zashboard | metacubexd | yacd | https://ссылка-на-zip"
      exit 0
    fi
    case "$2" in
      zashboard|default) U=$(ui_url zashboard); KEEP="" ;;
      metacubexd|yacd)   U=$(ui_url "$2"); KEEP="$U" ;;
      http://*|https://*)
        case "$2" in *"'"*|*'"'*|*" "*) echo "В ссылке есть кавычки или пробелы — проверьте её."; exit 1 ;; esac
        U="$2"; KEEP="$U" ;;
      *) echo "connecta ui zashboard | metacubexd | yacd | https://ссылка-на-zip"; exit 1 ;;
    esac
    echo "Скачиваю панель «$2» (через VPN роутера)..."
    if ui_install "$U"; then
      if [ -n "$KEEP" ]; then echo "$KEEP" > "$CF/ui"; else rm -f "$CF/ui"; fi
      apply
      echo "Панель «$2» установлена. Адрес прежний: http://IP-роутера:9090/ui (обновите страницу: Ctrl+F5)"
    else
      echo "Прежняя панель оставлена без изменений."
      exit 1
    fi ;;
  status)
    /usr/bin/connecta version
    /usr/bin/connecta plan
    /usr/bin/connecta abroad status
    /usr/bin/connecta killswitch status
    /usr/bin/connecta password
    /usr/bin/connecta ui | head -1 ;;
  unlock)
    api GET /proxies | jq -r '.proxies[] | select(.type=="URLTest" or .type=="Fallback") | .name | @uri' \
      | while read -r g; do api DELETE "/proxies/$g" >/dev/null; done
    echo "Ручные закрепления в автогруппах сняты — они снова выбирают сервер сами." ;;
  plan)
    . /etc/xray-sub/settings 2>/dev/null
    S=/etc/xray-sub/plan
    g() { sed -n "s/^$1=//p" "$S" 2>/dev/null | head -1; }
    d() { date -d "@$1" '+%d.%m.%Y %H:%M' 2>/dev/null || echo "$1"; }
    if [ "${PLAN_CHECK:-0}" != 1 ]; then echo "Проверка тарифа: выключена (подходит любая подписка)."
    elif [ -f /etc/xray-sub/plan-off ]; then
      echo "VPN выключен: $(cat /etc/xray-sub/plan-off)."; echo "Оформите тариф «Роутеры»: ${PLAN_URL:-connecta.art}"
    elif [ -n "$(g LEGACY_UNTIL)" ]; then
      echo "Подписка не для роутера. VPN работает до $(d "$(g LEGACY_UNTIL)"), затем нужен тариф «Роутеры»: ${PLAN_URL:-connecta.art}"
    elif [ -n "$(g MISSING_SINCE)" ]; then
      echo "Тариф «Роутеры» не подтверждается с $(d "$(g MISSING_SINCE)"). Через сутки VPN выключится."
    elif [ -n "$(g LAST_OK)" ]; then echo "Тариф «Роутеры»: подтверждён ($(d "$(g LAST_OK)"))."
    else echo "Тариф ещё не проверялся. Выполните: connecta update"; fi ;;
  version)
    echo "Версия: $(cat /etc/xray-sub/version 2>/dev/null || echo неизвестна)"
    XRAY=/usr/bin/xray
    [ ! -r /etc/xray-sub/platform ] || . /etc/xray-sub/platform
    "$XRAY" version 2>/dev/null | awk 'NR==1 {print "Xray Connecta:",$2}'
    if [ -f /etc/connecta/no-autoupdate ]; then echo "Автообновление: выключено"; else echo "Автообновление: включено (каждую ночь)"; fi ;;
  *)
    echo "connecta pause             — все устройства напрямую до включения или перезагрузки"
    echo "connecta resume            — восстановить защиту и запустить VPN"
    echo "connecta add <сайт или IP> — сайт или адрес пойдёт без VPN"
    echo "connecta del <сайт>        — снова через VPN"
    echo "connecta list              — список исключений"
    echo "connecta devices           — устройства домашней сети и их режимы"
    echo "connecta devices day|week|month [N] — трафик за текущий период или N периодов назад"
    echo "connecta lite [auto|on|off] — состояние или выбор облегчённого режима"
    echo "connecta rename <MAC> 'Имя' — имя устройства в Connecta (пустая строка сбрасывает имя)"
    echo "connecta countries         — список стран из основной подписки"
    echo "connecta wan [сеть|auto]   — показать или выбрать сеть провайдера для Xray"
    echo "connecta check [порт]      — проверить профили по одному через Xray"
    echo "connecta country <MAC> 'название' — выбрать страну для устройства"
    echo "connecta bypass <MAC>      — без VPN и защиты для этого устройства"
    echo "connecta restore <MAC>     — вернуть общие правила устройства"
    echo "connecta sub2 <ссылка>     — подключить вторую подписку (другого провайдера)"
    echo "connecta sub2 off          — отключить вторую подписку"
    echo "connecta update            — обновить скрипт с GitHub прямо сейчас"
    echo "connecta uninstall         — удалить Connecta без подключения к GitHub"
    echo "connecta autoupdate on|off — включить/выключить автообновление"
    echo "connecta unlock            — снять ручное закрепление (замочек) в автогруппах"
    echo "connecta plan              — статус тарифа «Роутеры»"
    echo "connecta abroad on|off     — режим «за границей» (всё через VPN, сервер «Россия»)"
    echo "connecta password <пароль> — пароль на панель управления (off — убрать, new — случайный)"
    echo "connecta killswitch on|off — нет VPN — нет интернета (устройства не выходят в сеть напрямую)"
    echo "connecta ui <название>     — другая панель: zashboard, metacubexd, yacd или ссылка на zip"
    echo "connecta status            — всё состояние одной командой"
    echo "connecta version           — версия и статус автообновления" ;;
esac
EOC
chmod +x /usr/bin/connecta

# ---------- 5b2. Исключения по MAC и защита «нет VPN — нет интернета» ----------
# SSClash подменяет upstream общего dnsmasq на 127.0.0.1#7874. Для запросов к
# роутеру от выбранных клиентов нужен отдельный DNS без этого upstream и DHCP.
put /etc/init.d/connecta-dns <<'EODNS'
#!/bin/sh /etc/rc.common
USE_PROCD=1
start_service() {
  local lan domain resolv server noresolv
  lan=$(uci -q get network.lan.device)
  domain=$(uci -q get 'dhcp.@dnsmasq[0].domain')
  resolv=$(uci -q get 'dhcp.@dnsmasq[0].resolvfile')
  [ -n "$resolv" ] || resolv=/tmp/resolv.conf.d/resolv.conf.auto
  # Во время ранней загрузки netifd может ещё не создать каталог.
  [ "$resolv" != /tmp/resolv.conf.d/resolv.conf.auto ] || mkdir -p /tmp/resolv.conf.d
  noresolv=$(sed -n 's/^NORESOLV=//p' /opt/clash/.dns_backup 2>/dev/null)
  procd_open_instance
  procd_set_param command /usr/sbin/dnsmasq -k -C /dev/null -p 10553 \
    --pid-file=/var/run/connecta-dns.pid --user=dnsmasq --interface="${lan:-br-lan}" --except-interface=lo \
    --server="/${domain:-lan}/127.0.0.1#53" --server=//127.0.0.1#53 \
    --server=/in-addr.arpa/ip6.arpa/127.0.0.1#53 --stop-dns-rebind
  if [ "$noresolv" = 1 ]; then
    procd_append_param command --no-resolv
  else
    procd_append_param command "--resolv-file=$resolv"
  fi
  for server in $(uci -q get 'dhcp.@dnsmasq[0].server'); do
    case "$server" in *127.0.0.1#7874*) continue ;; esac
    procd_append_param command "--server=$server"
  done
  procd_set_param respawn 3600 5 5
  procd_close_instance
}
EODNS

put /usr/bin/connecta-ks.sh <<'EOK'
#!/bin/sh
GL=0
[ ! -r /etc/xray-sub/platform ] || . /etc/xray-sub/platform
CF=/etc/connecta
LIST=$CF/devices.list
LABELS=$CF/device-names.json
lite_mode() {
  mode=auto
  if [ -f "$CF/lite-mode" ]; then read -r mode < "$CF/lite-mode" || mode=auto; fi
  case "$mode" in
    on|off) lite=$mode ;;
    *) mode=auto; lite=${LITE_AUTO:-off} ;;
  esac
}
lite_mode
# В cron остаётся только короткая проверка режима, без UCI и работы со счётчиками.
case "$1:$lite" in sample:on|flush:on) exit 0 ;; esac
LAN=$(uci -q get network.lan.device); [ -n "$LAN" ] || LAN=br-lan
case "$LAN" in *[!a-zA-Z0-9._:-]*) echo "Проверьте network.lan.device"; exit 1 ;; esac
MAC_RE='^[0-9a-f][02468ace](:[0-9a-f]{2}){5}$'
catalog() {
  countries=$(sed -n 's/^# connecta-countries //p' /opt/clash/config.yaml 2>/dev/null | head -1)
  [ -n "$countries" ] || countries='[]'
}
dns_running() {
  pid=$(cat /var/run/connecta-dns.pid 2>/dev/null)
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = dnsmasq ] &&
    tr '\000' '\n' < "/proc/$pid/cmdline" 2>/dev/null | grep -qFx -- '--pid-file=/var/run/connecta-dns.pid'
}

# Смена страны и пересборка правил не сбрасывают счётчики ядра.
# Для старых ядер без egress — приём по IP.
stats_init() {
  STATS=off
  info=/tmp/connecta-stats.info
  if [ -r "$info" ]; then
    read -r family iface since generation < "$info"
    case "$family" in
      inet|netdev)
        if [ "$iface" = "$LAN" ] && nft list chain "$family" connecta_stats from_lan 2>/dev/null | grep -q 'hook '; then
          STATS=$family
          return 0
        fi ;;
    esac
  fi
  ip link show dev "$LAN" >/dev/null 2>&1 || return 1
  # Создание в одной транзакции. При отсутствии поддержки не трогаем fw4 и VPN.
  if nft -f - 2>/dev/null <<EONFT
add table netdev connecta_stats
delete table netdev connecta_stats
table netdev connecta_stats {
  set sent { type ether_addr; flags dynamic; size 2048; counter; }
  set received { type ether_addr; flags dynamic; size 2048; counter; }
  set recent { type ether_addr; flags dynamic,timeout; timeout 2m; size 2048; }
  chain from_lan {
    type filter hook ingress device "$LAN" priority -501; policy accept;
    ether type { ip, ip6 } update @sent { ether saddr counter } update @recent { ether saddr timeout 2m }
  }
  chain to_lan {
    type filter hook egress device "$LAN" priority 0; policy accept;
    ether type { ip, ip6 } update @received { ether daddr counter }
  }
}
EONFT
  then
    STATS=netdev
    nft delete table inet connecta_stats 2>/dev/null || true
  elif nft -f - 2>/dev/null <<EONFT
add table inet connecta_stats
delete table inet connecta_stats
table inet connecta_stats {
  set sent { type ether_addr; flags dynamic; size 2048; counter; }
  set rx4 { type ipv4_addr; flags dynamic; size 2048; counter; }
  set rx6 { type ipv6_addr; flags dynamic; size 4096; counter; }
  set recent { type ether_addr; flags dynamic,timeout; timeout 2m; size 2048; }
  chain from_lan {
    type filter hook prerouting priority -305; policy accept;
    iifname "$LAN" update @sent { ether saddr counter } update @recent { ether saddr timeout 2m }
  }
  chain to_lan {
    type filter hook postrouting priority 110; policy accept;
    oifname "$LAN" update @rx4 { ip daddr counter }
    oifname "$LAN" update @rx6 { ip6 daddr counter }
  }
}
EONFT
  then
    STATS=inet
    nft delete table netdev connecta_stats 2>/dev/null || true
  else
    return 1
  fi
  since=$(date +%s)
  generation="$since-$$"
  echo "$STATS $LAN $since $generation" > "$info"
}

# Текстовый вывод также работает в сборках nft без JSON.
stats_dump() {
  [ "$STATS" != off ] || return 0
  nft -nn list table "$STATS" connecta_stats > "$w/nft" 2>/dev/null || return 1
  awk '
    $1=="set" {kind=$2; next}
    $1=="}" {kind=""}
    kind!="" {
      gsub(/[,{}]/," ")
      for (i=2; i<=NF; i++) {
        if ($i=="counter" && $(i+3)=="bytes") print kind,tolower($(i-1)),$(i+4)
        if (kind=="recent" && ($i=="timeout" || $i=="expires") && $(i-1) ~ /:/) print kind,tolower($(i-1)),1
      }
    }' "$w/nft"
}

# Локальная панель. Не передаём в LuCI историю адресов, домены или ключи.
panel_get() {
  key=$(head -1 "$CF/secret" 2>/dev/null)
  set -- "http://127.0.0.1:9090/$1"
  [ -z "$key" ] || set -- "$@" -H "Authorization: Bearer $key"
  curl -fs --noproxy '*' -m 2 --max-filesize 2097152 "$@" 2>/dev/null
}

live_routes() {
  panel_get connections | jq -ce '
    select(has("connections")) | (.connections // []) | if type!="array" then empty else
    [ .[] | select(.metadata.sourceIP and .chains[0]) |
      {ip:.metadata.sourceIP,via:.chains[0]} ] | unique | group_by(.ip)
      | map({key:.[0].ip,value:map(.via)}) | from_entries end' 2>/dev/null
}

default_profile() {
  panel_get proxies | jq -cr '
    .proxies as $p |
    def leaf($n;$depth): if $depth>8 or $n==null then empty
      elif $p[$n].now then leaf($p[$n].now;$depth+1)
      elif $p[$n] then $n else empty end;
    leaf("🛡️ VPN";0)' 2>/dev/null
}

wifi_macs() {
  for ap in $(ubus list 'hostapd.*' 2>/dev/null); do
    ubus -t 1 call "$ap" get_clients 2>/dev/null | jq -r '
      (.clients // {}) | to_entries[] | select(.value.authorized==true or .value.assoc==true)
      | .key | ascii_downcase' 2>/dev/null
  done
}

client_rows() {
  labels=/dev/null
  [ ! -r "$LABELS" ] || labels="$LABELS"
  leases=$(uci -q get 'dhcp.@dnsmasq[0].leasefile')
  # Один файл dnsmasq может содержать и аренды из гостевых сетей.
  nets=$(ip -4 addr show dev "$LAN" 2>/dev/null | awk '$1=="inet" {printf "%s ",$2}')
  {
    awk -v now="$(date +%s)" -v nets="$nets" '
      function addr(ip, oct) {
        split(ip,oct,"[.]")
        return ((oct[1]*256+oct[2])*256+oct[3])*256+oct[4]
      }
      BEGIN {n=split(nets,net," ")}
      NF>=4 && ($1==0 || $1>now) && $3 !~ /^169[.]254[.]/ {
        for(i=1;i<=n;i++) {
          split(net[i],cidr,"/")
          size=1
          for(bit=cidr[2];bit<32;bit++) size*=2
          if(int(addr($3)/size)==int(addr(cidr[1])/size)) break
        }
        if(!n || i<=n) print tolower($2), "lease", $3, $4
      }' "${leases:-/tmp/dhcp.leases}" 2>/dev/null
    ip neigh show dev "$LAN" 2>/dev/null | awk '
      !/FAILED|INCOMPLETE/ && tolower($1) !~ /^(169[.]254[.]|fe[89ab][0-9a-f]:|ff[0-9a-f][0-9a-f]:)/ {
        for(i=2;i<NF;i++) if($i=="lladdr")
          print tolower($(i+1)), "neighbor", tolower($1), ($NF=="REACHABLE" ? 1 : 0)
      }'
    awk 'NF==1 {print $1, "saved"} NF==2 {print $1, "country", $2}' "$LIST" 2>/dev/null
    jq -r 'keys[] + " named"' "$labels" 2>/dev/null
  } | awk -v re="$MAC_RE" '$1 ~ re && $1!="00:00:00:00:00:00"'
}

# Файлы за последние 120 календарных дней. В RAM храним сутки и положение
# каждого счётчика одной атомарной записью. После перезагрузки ядро и RAM
# начинают с нуля, а итог за сегодня берётся с диска ровно один раз.
HISTORY="$CF/traffic"
RAM=/tmp/connecta-traffic
date_key() { TZ=UTC0 date -d "@$1" +%Y-%m-%d; }
calendar() {
  now=$(date +%s) || return 1
  today=$(date -d "@$now" +%Y-%m-%d) || return 1
  # Дата — по часам роутера. Календарная арифметика — в UTC, без сдвига на DST.
  noon=$(TZ=UTC0 date -d "$today 12:00:00" +%s) || return 1
  cutoff=$(date_key "$((noon-119*86400))") || return 1
}
day_files() {
  for f in "$HISTORY"/????-??-??; do
    [ -f "$f" ] || continue
    name=${f##*/}
    case "$name" in *[!0-9-]*) continue ;; esac
    printf '%s\n' "$name"
  done
}
write_day() {
  case "$1" in ????-??-??|legacy) ;; *) return 1 ;; esac
  awk '$1=="D"' "$2" | LC_ALL=C sort > "$w/daily" || return 1
  dest="$HISTORY/$1"
  cmp -s "$w/daily" "$dest" && return 0
  mkdir -p "$HISTORY" || return 1
  available=$(df -k "$HISTORY" 2>/dev/null | awk 'END {print $(NF-2)}')
  case "$available" in ''|*[!0-9]*) ;; *) [ "$available" -ge 512 ] || return 1 ;; esac
  cp "$w/daily" "$HISTORY/.new" && mv "$HISTORY/.new" "$dest"
}
checkpoint() {
  write_day "$1" "$2" || return 1
  echo "$now" > "$RAM/saved"
  for name in $(day_files); do
    [ "$name" \< "$cutoff" ] || break
    rm -f "$HISTORY/$name"
  done
}

# S — дата, время и поколение таблицы nft. B — предыдущее значение.
# D — итог по MAC. Для приёма в режиме inet сначала считаем прирост IP,
# затем относим его к текущему MAC, не перенося весь объём при смене DHCP.
advance() {
  awk -v day="$1" -v stamp="$now" -v gen="$generation" -v re="$MAC_RE" \
      -v own="$(cat "/sys/class/net/$LAN/address" 2>/dev/null)" '
    BEGIN { print "S",day,stamp,gen }
    FILENAME==ARGV[1] {
      client[$1]=1
      if ($2=="lease" || $2=="neighbor") owner[$3]=$1
      if ($2=="lease" && $4!="*" && $4!="") hostname[$1]=$4
      next
    }
    FILENAME==ARGV[2] {
      if ($1=="S") same=($4==gen)
      if ($1=="B" && same) { before[$2,$3]=$4; last[$2,$3]=$5 }
      if ($1=="D" && $2 ~ re) {
        up[$2]=$3; down[$2]=$4; saved[$2]=$5; known[$2]=1
      }
      next
    }
    $1=="sent" || $1=="received" || $1=="rx4" || $1=="rx6" {
      mac=$2
      if ($1=="rx4" || $1=="rx6") {
        mac=owner[$2]
        if (mac=="") mac=last[$1,$2]
      }
      if ($3 !~ /^[0-9]+$/) next
      # Не добавляем в список новые устройства только по служебным кадрам.
      if (!(mac in client) && !(mac in known) && last[$1,$2]!=mac) mac=""
      print "B",$1,$2,$3,mac
      if (mac !~ re || mac=="00:00:00:00:00:00" || mac==own) next
      delta=($3+0)-(before[$1,$2]+0)
      if (delta<0) delta=$3+0
      if (!delta) next
      if ($1=="sent") up[mac]+=delta
      else down[mac]+=delta
      known[mac]=1
    }
    END {
      for (m in known) {
        h=hostname[m]; if (h=="") h=saved[m]; if (h=="") h="*"
        printf "D %s %.0f %.0f %s\n",m,up[m],down[m],h
      }
    }' "$w/rows" "$2" "$w/traffic" > "$3"
}

account() {
  state="$RAM/state"
  oldday=''; previous=0; lastsave=0
  [ ! -s "$state" ] || read -r tag oldday previous oldgen < "$state"
  [ ! -s "$RAM/saved" ] || read -r lastsave < "$RAM/saved"
  if [ "$now" -lt 1767225600 ] || [ "$today" \< "$oldday" ]; then return 2; fi
  if [ -z "$oldday" ]; then
    newest=$(day_files | tail -1)
    [ ! "$today" \< "$newest" ] || return 2
  fi
  if [ "$STATS" = off ]; then
    if [ -n "$oldday" ] && [ "$1" = flush ]; then checkpoint "$oldday" "$state" || return 1; fi
    return 0
  fi
  generation=${generation:-legacy-$since}
  src="$state"
  if [ "$oldday" != "$today" ]; then
    : > "$w/seed" || return 1
    if [ -n "$oldday" ]; then
      # При опросе на границе суток последняя минута относится ко вчерашнему дню.
      if [ "$((now-previous))" -le 90 ] && [ "$oldgen" = "$generation" ]; then
        advance "$oldday" "$state" "$w/end" || return 1
        src="$w/end"
      fi
      checkpoint "$oldday" "$src" || return 1
      awk '$1=="S" || $1=="B"' "$src" > "$w/seed" || return 1
    elif [ "$generation" = "legacy-$since" ] && [ "$(date -d "@$since" +%Y-%m-%d)" != "$today" ]; then
      # Сумму из 2026122501, накопленную за несколько суток, нельзя разбить по дням.
      advance legacy /dev/null "$w/end" || return 1
      if grep -q '^D ' "$w/end"; then write_day legacy "$w/end" || return 1; fi
      awk '$1=="S" || $1=="B"' "$w/end" > "$w/seed" || return 1
    fi
    if [ -f "$HISTORY/$today" ]; then cat "$HISTORY/$today" >> "$w/seed" || return 1; fi
    src="$w/seed"
  fi
  advance "$today" "$src" "$w/next" && mv "$w/next" "$state" || return 1
  if [ "$1" = flush ] || [ "$((now-lastsave))" -ge 3600 ] || [ "$now" -lt "$lastsave" ]; then
    checkpoint "$today" "$state" || return 1
  fi
  return 0
}

# Короткая блокировка для одновременного опроса LuCI, cron и остановки службы.
traffic_lock() {
  mkdir -p "$RAM" || exit 1
  n=0
  while ! mkdir "$RAM/lock" 2>/dev/null; do
    n=$((n+1)); [ "$n" -lt 5 ] || exit 1
    sleep 1
  done
  trap 'rmdir "$RAM/lock"' EXIT
  trap 'exit 1' HUP TERM INT
}
collect_locked() {
  calendar || exit 1
  client_rows > "$w/rows" || exit 1
  stats_init || STATS=off
  stats_dump > "$w/traffic" || STATS=off
  rc=0
  account "$1" || rc=$?
  printf '%s %s %s %s %s %s\n' "$STATS" "${since:-0}" "$today" "$noon" "$cutoff" "$rc" > "$w/meta"
  if [ "$rc" != 0 ]; then
    [ -f "$RAM/error" ] || logger -t connecta "Не удалось сохранить трафик. Проверьте часы и место в /overlay."
    echo "$rc" > "$RAM/error"
  else
    rm -f "$RAM/error"
  fi
  if [ "$1" = view ]; then
    [ ! -f "$RAM/state" ] || cp "$RAM/state" "$w/state"
    return 0
  fi
  return "$rc"
}
collect() (
  traffic_lock
  lite_mode
  if [ "$lite" = on ]; then
    [ "$1" = view ] || exit 0
    # Только локальное обнаружение и сохранённые назначения.
    client_rows > "$w/rows" || exit 1
    : > "$w/traffic" && : > "$w/sums" && echo 'lite 0 - 0 - 0' > "$w/meta"
    exit $?
  fi
  collect_locked "$1"
)
traffic_work() {
  umask 077
  w=$(mktemp -d /tmp/connecta-view.XXXXXX) || exit 1
  trap 'rm -f "$w/traffic" "$w/live" "$w/wifi" "$w/rows" "$w/seed" "$w/nft" "$w/meta" "$w/daily" "$w/next" "$w/end" "$w/state" "$w/sums"; rmdir "$w"' EXIT
}
sample() (
  [ "$lite" != on ] || exit 0
  traffic_work
  collect "$1"
)

lite_status() {
  if [ "$lite" = on ]; then echo "Облегчённый режим включён ($mode). Учёт трафика приостановлен."
  else echo "Облегчённый режим выключен ($mode)."; fi
}

# Разделяем блокировку со сборщиком. Не меняем сетевые правила и службы.
change_lite() (
  traffic_lock
  lite_mode
  case "$1" in
    sync) target=$lite ;;
    auto) target=${LITE_AUTO:-off} ;;
    on|off) target=$1 ;;
    *) echo "connecta lite [auto|on|off]"; exit 1 ;;
  esac
  if [ "$target" = on ]; then
    if [ -s /tmp/connecta-stats.info ]; then
      # Сохраняем последний интервал до снятия счётчиков, в том числе при обновлении.
      ( traffic_work; collect_locked flush ) || {
        echo "Не удалось сохранить статистику. Проверьте часы и свободное место."; exit 1
      }
    fi
    for family in netdev inet; do
      if nft list table "$family" connecta_stats >/dev/null 2>&1; then
        nft delete table "$family" connecta_stats || exit 1
      fi
    done
    rm -f /tmp/connecta-stats.info || exit 1
  fi
  if [ "$1" != sync ] && [ "$1" != "$mode" ]; then
    printf '%s\n' "$1" > "$CF/lite-mode.new" && mv "$CF/lite-mode.new" "$CF/lite-mode" || exit 1
  fi
  lite_mode
  lite_status
)

period_totals() {
  period=${1:-day}
  offset=${2:-0}
  case "$offset" in 0|[1-9]|[1-9][0-9]|1[01][0-9]) ;; *) return 1 ;; esac
  case "$period" in
    day)
      first=$(date_key "$((noon-offset*86400))")
      last=$first ;;
    week)
      weekday=$(TZ=UTC0 date -d "@$noon" +%u)
      monday=$((noon-(weekday-1+offset*7)*86400))
      first=$(date_key "$monday")
      last=$(date_key "$((monday+6*86400))") ;;
    month)
      year=${today%%-*}; mo=${today#*-}; mo=${mo%-*}
      index=$((year*12+${mo#0}-1-offset))
      first=$(printf '%04d-%02d-01' "$((index/12))" "$((index%12+1))")
      next=$(printf '%04d-%02d-01' "$(((index+1)/12))" "$(((index+1)%12+1))")
      nextnoon=$(TZ=UTC0 date -d "$next 12:00:00" +%s) || return 1
      last=$(date_key "$((nextnoon-86400))") ;;
    legacy) first=''; last=''; offset=0 ;;
    *) return 1 ;;
  esac
  legacy=false
  [ ! -s "$HISTORY/legacy" ] || legacy=true
  [ ! "$last" \> "$today" ] || last="$today"
  memday=''
  [ ! -s "$w/state" ] || read -r tag memday rest < "$w/state"
  earliest="$today"
  set --
  if [ "$period" = legacy ]; then
    [ "$legacy" = true ] && set -- "$HISTORY/legacy"
  else
    for name in $(day_files); do
      [ ! "$name" \< "$cutoff" ] || continue
      [ ! "$name" \< "$earliest" ] || earliest=$name
      if [ "$name" != "$memday" ] && [ ! "$name" \< "$first" ] && [ ! "$name" \> "$last" ]; then
        set -- "$@" "$HISTORY/$name"
      fi
    done
    if [ -n "$memday" ] && [ ! "$memday" \< "$first" ] && [ ! "$memday" \> "$last" ]; then
      set -- "$@" "$w/state"
    fi
  fi
  days=$#
  saved=0
  [ ! -r "$RAM/saved" ] || read -r saved < "$RAM/saved"
  awk -v re="$MAC_RE" '
    $1=="D" && $2 ~ re && $3~/^[0-9]+$/ && $4~/^[0-9]+$/ {
      up[$2]+=$3; down[$2]+=$4; if ($5!="*") host[$2]=$5
    }
    END {
      for (m in up) printf "%s history %.0f %.0f %s\n",m,up[m],down[m],(host[m] ? host[m] : "*")
    }' /dev/null "$@" > "$w/sums"
}

devices() (
  catalog
  traffic_work
  collect view || exit 1
  read -r STATS since today noon cutoff failure < "$w/meta" || exit 1
  if [ "$STATS" = lite ]; then
    period=day; offset=0; first=''; last=''; earliest=''; days=0; legacy=false; saved=0
  else
    period_totals "$1" "$2" || exit 1
  fi
  active=false
  if dns_running && nft list table inet connecta_devices >/dev/null 2>&1; then active=true; fi
  wifi_macs > "$w/wifi"
  labels=/dev/null
  [ ! -r "$LABELS" ] || labels="$LABELS"
  base=''
  panel=false
  : > "$w/live"
  if [ "$STATS" != lite ] && [ ! -f /etc/xray-sub/plan-off ] && live_routes > "$w/live"; then
    panel=true
    base=$(default_profile)
  else
    : > "$w/live"
  fi
  routed=false
  if [ ! -f /etc/xray-sub/plan-off ] && nft list table inet connecta_routes >/dev/null 2>&1 &&
     nft list chain inet clash proxy >/dev/null 2>&1; then routed=true; fi
  cat "$w/rows" "$w/sums" |
    jq -Rn --arg period "$period" --argjson offset "$offset" --arg first "$first" --arg last "$last" \
      --arg earliest "$earliest" --arg today "$today" --argjson days "$days" --argjson legacy "$legacy" \
      --argjson failure "$failure" --arg saved "$saved" --argjson active "$active" --argjson routed "$routed" --argjson catalog "$countries" \
      --argjson panel "$panel" --arg base "$base" --slurpfile live "$w/live" \
      --rawfile traffic "$w/traffic" --rawfile wifi "$w/wifi" --slurpfile labels "$labels" \
      --arg stats "$STATS" --arg since "$since" '
      ($catalog|map(.name)) as $names |
      ($wifi|split("\n")) as $stations |
      (reduce ($traffic | split("\n")[] | select(length>0) | split(" ")) as $item
        ({}; .[$item[0]][$item[1]]=($item[2]|tonumber))) as $meter |
      [inputs | split(" ")] as $rows |
      # Если DHCP ещё помнит старый MAC, отдаём активный IP только его текущему владельцу.
      (reduce ($rows[] | select(.[1]=="neighbor")) as $r
        ({}; .[$r[2]]=$r[0])) as $owners |
      $rows | group_by(.[0]) | map(
        .[0][0] as $mac |
        ($labels[0][$mac] // {}) as $prefs |
        (map(select(.[1]=="lease" and (($owners[.[2]] // .[0])==.[0]))) | last) as $lease |
        (map(select(.[1]=="neighbor")) | sort_by(.[3]!="1") | map(.[2])) as $ips |
        (($ips+[$lease[2]]) | map(select(.!=null)) | unique) as $addresses |
        (map(select(.[1]=="country") | .[2] | try @base64d) | first) as $country |
        (map(select(.[1]=="history")) | first) as $usage |
        ([$lease[3],$usage[4]] | map(select(.!=null and .!="*")) | first // "") as $host |
        ([$addresses[] as $ip | $live[0][$ip][]?] | unique) as $paths |
        (any(.[]; .[1]=="neighbor" and .[3]=="1") or ($stations|index($mac))!=null
          or $meter.recent[$mac]==1) as $online |
        {mac:$mac, direct:any(.[][1]; .=="saved"),
         country:$country, missing:($country!=null and ($names|index($country))==null),
         name:(if ($prefs.name // "")!="" then $prefs.name else $host end),
         alias:($prefs.name // ""), hostname:$host, icon:($prefs.icon // "auto"),
         online:$online, profiles:($paths - ["DIRECT","REJECT","REJECT-DROP"]),
         directNow:($paths|index("DIRECT")!=null),
         upload:(if $usage then ($usage[2]|tonumber) elif $days>0 then 0 else null end),
         download:(if $usage then ($usage[3]|tonumber) elif $days>0 then 0 else null end),
         ip: (($ips | map(select(contains(":")|not)) | first) // $lease[2] // $ips[0] // "")}
      ) | sort_by((.online|not), (.direct|not), (.country==null), .name, .mac)
        | {devices:., countries:$names, active:$active, routed:$routed,
           history:{period:$period, offset:$offset, first:$first, last:$last, earliest:$earliest,
             today:$today, days:$days, legacy:$legacy, failure:$failure, saved:($saved|tonumber? // 0)},
           panel:$panel, defaultProfile:$base, stats:$stats, since:($since|tonumber? // 0)}
        | if $stats=="lite" then .history=null else . end'
)

# GL и SSClash ставят метки при одном приоритете (-150). Когда GL был первым,
# CLASH_MARK пропускает 0x8000. Повторяем штатные проверки только для этой
# метки и возвращаем её исключениям. jump работает лишь внутри таблицы clash.
# Не редактируем файлы пакета. После пересоздания таблицы восстанавливаем хук.
gl_sync() {
  [ "$GL" = 1 ] || return 0
  nft list chain inet clash flint_lan >/dev/null 2>&1 && return 0
  nft list chain inet clash connecta_gl >/dev/null 2>&1 && return 0
  nft list chain inet clash mangle 2>/dev/null | awk -v lan="$LAN" '
    /iifname/ && index($0,"\"" lan "\"")==0 {next}
    /iifname/ && /return/ {exit 1}
    /jump CLASH_MARK/ {found=1; exit}
    END {if(!found) exit 1}' || return 1
  nft list chain inet clash proxy 2>/dev/null | grep -q 'tproxy .*:7894' || return 1
  nft -f - <<EOG
add chain inet clash connecta_gl { type filter hook prerouting priority -148; policy accept; }
add chain inet clash connecta_retry
add rule inet clash connecta_gl iifname != "$LAN" return
add rule inet clash connecta_gl meta nfproto != ipv4 return
add rule inet clash connecta_gl ct status dnat return
add rule inet clash connecta_gl meta l4proto { tcp, udp } th dport 53 return
add rule inet clash connecta_gl meta l4proto { tcp, udp } meta mark 0x8000 counter jump connecta_retry
add rule inet clash connecta_retry meta mark set 0
add rule inet clash connecta_retry jump CLASH_MARK
add rule inet clash connecta_retry meta mark 0 counter meta mark set 0x8000
EOG
}

# Все таблицы обновляются одной транзакцией. Возврат из forward здесь
# не отменяет обычную фильтрацию в fw4. SSClash пропускает routing-mark 2
# в CLASH_MARK до блокировки QUIC и установки метки TPROXY (priority -150).
rules() {
  echo 'add table inet connecta_pause'
  echo 'delete table inet connecta_pause'
  echo 'add table inet connecta_guard'
  echo 'delete table inet connecta_guard'
  echo 'add table inet connecta_devices'
  echo 'delete table inet connecta_devices'
  echo 'add table inet connecta_ks'
  echo 'delete table inet connecta_ks'
  echo 'add table inet connecta_routes'
  echo 'delete table inet connecta_routes'
  # SSClash ставит метку 1 на этапе -150. Меняем только точку входа таких
  # пакетов до его TPROXY (-100), затем возвращаем метку для ip rule table 100.
  # Локальные и исключённые пакеты сюда не попадают.
  if [ -n "$routes" ] && [ ! -f /etc/xray-sub/plan-off ]; then
    cat <<EONFT
table inet connecta_routes {
  chain choose {
    type filter hook prerouting priority -101; policy accept;
    iifname != "$LAN" return
    meta nfproto != ipv4 return
    meta mark != 1 return
$routes
  }
  chain restore_mark {
    type filter hook prerouting priority -99; policy accept;
    iifname "$LAN" meta mark 0x434e0001 meta mark set 1
  }
}
EONFT
  fi
  skip=''
  if [ -n "$macs" ]; then
    skip="iifname \"$LAN\" ether saddr { $macs } counter return"
    cat <<EONFT
table inet connecta_devices {
  set clients {
    type ether_addr
    elements = { $macs }
  }
  chain before_clash {
    type filter hook prerouting priority -151; policy accept;
    iifname "$LAN" ether saddr @clients counter meta mark set 2
  }
  chain dns_out {
    type route hook output priority -151; policy accept;
    meta skuid $dns_uid meta l4proto { tcp, udp } th dport 53 counter meta mark set 2
  }
  chain dns_lan {
    type nat hook prerouting priority -105; policy accept;
    iifname "$LAN" ether saddr @clients fib daddr type local meta l4proto { tcp, udp } th dport 53 counter redirect to :10553
  }
  chain dns_input {
    type filter hook input priority -10; policy accept;
    meta l4proto { tcp, udp } th dport 10553 ct status dnat iifname "$LAN" ether saddr @clients return
    meta l4proto { tcp, udp } th dport 10553 drop
  }
}
EONFT
  fi
  # Клиенты LAN не используют сторонние upstream dnsmasq даже при остановке
  # SSClash. Для исключённых MAC сохраняется прежний путь через порт 10553.
  # Метка выставляется до SSClash. NAT не затрагивает DNS самого роутера.
  # GL после SSClash: восстанавливаем только 0x8001, до выбора страны (-101).
  local gl_mark=''
  if [ "$GL" = 1 ]; then
    gl_mark="chain gl_mark {
      type filter hook prerouting priority -149; policy accept;
      ct status dnat return
      iifname \"$LAN\" meta nfproto ipv4 meta l4proto { tcp, udp } th dport != 53 meta mark 0x8001 counter meta mark set 1
    }"
  fi
  cat <<EONFT
table inet connecta_guard {
  $gl_mark
  chain dns_mark {
    type filter hook prerouting priority -152; policy accept;
    $skip
    iifname "$LAN" meta l4proto { tcp, udp } th dport 53 meta mark set 2
  }
  chain dns_redirect {
    type nat hook prerouting priority -110; policy accept;
    $skip
    iifname "$LAN" meta l4proto { tcp, udp } th dport 53 counter redirect to :7874
  }
  chain dns_input {
    type filter hook input priority -10; policy accept;
    $skip
    iifname "$LAN" meta l4proto { tcp, udp } th dport 53 counter reject
  }
  chain no_bypass {
    type filter hook forward priority -11; policy accept;
    $skip
    iifname "$LAN" meta l4proto { tcp, udp } th dport 53 counter reject
    iifname "$LAN" meta l4proto { tcp, udp } ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 } counter reject
    iifname "$LAN" ip6 daddr != { fc00::/7, fe80::/10, ff00::/8 } counter reject
  }
}
EONFT
  if [ -f "$CF/killswitch" ]; then
    cat <<EONFT
table inet connecta_ks {
  chain forward {
    type filter hook forward priority -10; policy accept;
    $skip
    iifname "$LAN" ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 } counter reject
  }
}
EONFT
  fi
}

apply_rules() {
  macs=''
  routes=''
  if [ -s "$1" ]; then
    # Старые записи содержат только MAC. Второе поле — имя страны в base64.
    macs=$(awk -v re="$MAC_RE" '
      $1 !~ re || $1=="00:00:00:00:00:00" || NF>2 || seen[$1]++ {exit 1}
      NF==1 {printf "%s%s", (n++ ? ", " : ""), $1}' "$1") || { echo "Ошибка в $LIST"; return 1; }
    if grep -q ' ' "$1"; then
      catalog
      routes=$(jq -Rrn --argjson catalog "$countries" '
        def valid_mac:
          .[1:2] as $second |
          (split(":") | length==6 and all(.[]; length==2 and
            ((explode - ("0123456789abcdef"|explode)) | length)==0))
          and ("02468ace" | contains($second));
        ($catalog | map({key:(.name|@base64),value:.port}) | from_entries) as $ports |
        inputs | split(" ") | select(length==2) | .[0] as $mac | $ports[.[1]] as $port |
        select($port!=null) |
        if ($mac|valid_mac) and ($port|type)=="number" and $port>=18080 and $port<32768 then
          "    ether saddr \($mac) meta l4proto { tcp, udp } counter tproxy ip to 127.0.0.1:\($port) meta mark set 0x434e0001 return",
          "    ether saddr \($mac) meta l4proto { tcp, udp } counter drop"
        else error("invalid MAC or listener") end' "$1") || return 1
    fi
  fi
  if [ -n "$macs" ]; then
    dns_uid=$(awk -F: '$1=="dnsmasq" && $3~/^[0-9]+$/ {print $3; exit}' /etc/passwd)
    [ -n "$dns_uid" ] || { echo "Не найден пользователь dnsmasq."; return 1; }
    if ! dns_running; then
      /etc/init.d/connecta-dns start || return 1
      n=0
      while ! dns_running; do
        if [ "$n" -ge 4 ]; then
          /etc/init.d/connecta-dns stop 2>/dev/null
          echo "Не запустился DNS для устройств. Проверьте порт 10553 и logread."
          return 1
        fi
        sleep 1; n=$((n+1))
      done
    fi
  fi
  install_rules || return 1
  if [ "$GL" = 1 ] && nft list chain inet clash proxy >/dev/null 2>&1; then
    gl_sync || { echo "Не удалось согласовать метки GL.iNet с SSClash."; return 1; }
  fi
  if [ -z "$macs" ] && dns_running; then /etc/init.d/connecta-dns stop; fi
  return 0
}

# Только pause создаёт эту таблицу. Маркер живёт в ядре ровно столько
# же, сколько прямой режим. Состояние процессов не даёт разрешения на обход.
install_rules() {
  # Проверяем завершение генератора отдельно от транзакции nft.
  (set -e; rules) > "$lock/rules" || return 1
  grep -qx 'table inet connecta_guard {' "$lock/rules" && nft -f "$lock/rules"
}
paused() { nft list table inet connecta_pause >/dev/null 2>&1; }
clash_up() { pidof clash >/dev/null 2>&1 || pidof mihomo >/dev/null 2>&1; }
# procd видит процессы ещё во время чтения баз. Ждём DNS Mihomo (7874)
# и первый локальный SOCKS из создаваемой конфигурации Xray (10808).
listeners_ready() {
  awk '$4=="0A" && $2=="0100007F:2A38" {socks=1}
       $4=="0A" && $2 ~ /:1EC2$/ {dns=1}
       END {exit !(socks && dns)}' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}
uses_clash_dns() {
  uci -q get 'dhcp.@dnsmasq[0].server' 2>/dev/null | grep -Eq '(^| )127\.0\.0\.1#7874( |$)'
}
dns_answer() {
  local answer rc=0 domain="$1" addr="$2" mode="$3"
  # При втором проходе используем тот же простой вызов, что и LuCI.
  # Некоторые сборки не поддерживают -type=A или возвращают ошибку
  # для AAAA, хотя корректный IPv4-ответ уже напечатан.
  set -- "$domain" "$addr"
  if [ "$mode" = typed ]; then set -- -type=A "$@"; fi
  # В OpenWrt ссылка timeout на BusyBox может существовать без самого апплета.
  # Проверяем запуск, иначе у nslookup остаётся собственный тайм-аут.
  if timeout 2 /bin/sh -c : >/dev/null 2>&1; then
    answer=$(timeout 5 nslookup "$@" 2>&1) || rc=$?
  else
    answer=$(nslookup "$@" 2>&1) || rc=$?
  fi
  # Игнорируем заголовок Server/Address, пустые и блокирующие ответы.
  printf '%s\n' "$answer" | awk '
    $1=="Name:" && NF>1 {name=1; next}
    name && ($1=="Address:" || ($1=="Address" && $2~/^[0-9]+:$/)) {
      ip=($1=="Address:" ? $2 : $3)
      if (split(ip,a,/[.]/)!=4 || a[1]+0==0 || a[1]+0==127 || a[1]+0>=224) next
      for (i=1;i<=4;i++) if (a[i]!~/^[0-9]+$/ || a[i]+0>255) next
      ok=1
    }
    END {exit !ok}' && return 0
  case "$answer" in
    *REFUSED*) dns_error=REFUSED ;;
    *SERVFAIL*) dns_error=SERVFAIL ;;
    *NXDOMAIN*) dns_error=NXDOMAIN ;;
    *'timed out'*|*'no servers'*) dns_error=timeout ;;
    *'Connection refused'*) dns_error=refused ;;
    *'Usage:'*|*'invalid option'*) dns_error=options ;;
    *) dns_error="no-A/rc=$rc" ;;
  esac
  return 1
}
dns_ready() {
  local n=0
  while ! /etc/init.d/dnsmasq running >/dev/null 2>&1; do
    [ "$n" -lt 5 ] || break
    sleep 1
    n=$((n+1))
  done
  # Статус procd может отставать от фактической готовности порта.
  dns_answer example.org "$1" typed && return 0
  sleep 1
  dns_answer openwrt.org "$1" plain
}
pause_dns() {
  local addr dns_error first_error
  addr=$(ip -4 -o addr show dev "$LAN" scope global 2>/dev/null | awk 'NR==1 {split($4,a,"/"); print a[1]}')
  if [ -z "$addr" ]; then
    addr=$(uci -q get network.lan.ipaddr | cut -d/ -f1)
    case "$addr" in ''|*[!0-9.]*) addr=127.0.0.1 ;; esac
  fi
  if uses_clash_dns || { [ "$(uci -q get 'dhcp.@dnsmasq[0].noresolv')" = 1 ] &&
       [ -z "$(uci -q get 'dhcp.@dnsmasq[0].server')" ]; }; then
    sh /etc/xray-sub/uninstall.sh restore-paused-dns "$1" ||
      { echo "DNS: не удалось восстановить параметры после SSClash."; return 1; }
  fi
  if uses_clash_dns; then echo "DNS: осталась пересылка на остановленный порт 7874."; return 1; fi
  dns_ready "$addr" && return 0
  first_error=$dns_error
  /etc/init.d/dnsmasq restart >/dev/null 2>&1 ||
    { echo "DNS: не удалось перезапустить dnsmasq ($first_error)."; return 1; }
  sleep 1
  dns_ready "$addr" && return 0
  echo "DNS: запрос к $addr не дал IPv4-адреса ($first_error, после перезапуска $dns_error)."
  if ! /etc/init.d/dnsmasq running >/dev/null 2>&1; then
    echo "Служба dnsmasq не запущена."
  elif [ "$(uci -q get 'dhcp.@dnsmasq[0].noresolv')" = 1 ] && [ -z "$(uci -q get 'dhcp.@dnsmasq[0].server')" ]; then
    echo "В dnsmasq отключено чтение resolv.conf, список DNS-серверов пуст."
  elif [ "$addr" != 127.0.0.1 ] && dns_answer openwrt.org 127.0.0.1 plain; then
    echo "На 127.0.0.1 есть ответ. Проверьте интерфейсы прослушивания DNS в LAN."
  else
    echo "Проверьте доступность DNS-серверов WAN и настройки пересылки dnsmasq."
  fi
  return 1
}
forget_dns_nat() {
  # После удаления NAT-правил UDP-потоки с прежним портом клиента
  # сохраняют DNAT. Остальные подключения не сбрасываем.
  command -v conntrack >/dev/null 2>&1 || return 0
  local family port
  for family in ipv4 ipv6; do
    for port in 7874 10553; do
      conntrack -D -f "$family" -p udp --dport 53 --reply-port-src "$port" --dst-nat >/dev/null 2>&1 || :
    done
  done
}
protected() {
  nft list chain inet connecta_guard no_bypass >/dev/null 2>&1 &&
    { [ ! -f "$CF/killswitch" ] || nft list chain inet connecta_ks forward >/dev/null 2>&1; }
}
pause_all() {
  local n=0 active=0 changes direct='' original=unknown
  if clash_up && ! paused; then active=1; fi
  changes=$(uci -q changes dhcp) || return 1
  [ -z "$changes" ] || { echo "Сначала примените или отмените несохранённые изменения DHCP в LuCI."; return 1; }
  # Остановка SSClash восстанавливает прежние параметры штатного dnsmasq.
  # Повторный stop без резервной копии может сбросить их.
  if [ -f /opt/clash/.dns_backup ]; then
    case "$(grep '^NORESOLV=' /opt/clash/.dns_backup)" in
      NORESOLV=|NORESOLV=0) original=auto ;;
      NORESOLV=1) original=manual ;;
    esac
  fi
  if clash_up || uses_clash_dns || [ -f /opt/clash/.dns_backup ] ||
     nft list table inet clash >/dev/null 2>&1; then
    /etc/init.d/clash stop >/dev/null 2>&1
  fi
  /etc/init.d/xray-sub stop >/dev/null 2>&1
  while clash_up || /etc/init.d/xray-sub running >/dev/null 2>&1; do
    [ "$n" -lt 10 ] || { echo "Проверьте остановку служб VPN."; return 1; }
    sleep 1; n=$((n+1))
  done
  if nft list table inet clash >/dev/null 2>&1; then
    echo "SSClash не освободил перехват трафика."; return 1
  fi
  if ! pause_dns "$original"; then
    if [ "$active" = 1 ]; then resume_all; fi
    return 1
  fi
  # SSClash остановлен. Для прямого доступа сохраняем штатные метки GL.iNet.
  if [ "$GL" != 1 ]; then
    direct="chain direct { type filter hook prerouting priority -151; policy accept; iifname \"$LAN\" meta mark set 2; }"
  fi
  nft -f - <<EOPAUSE || return 1
add table inet connecta_devices
delete table inet connecta_devices
add table inet connecta_routes
delete table inet connecta_routes
add table inet connecta_guard
delete table inet connecta_guard
add table inet connecta_ks
delete table inet connecta_ks
add table inet connecta_pause
delete table inet connecta_pause
table inet connecta_pause {
  $direct
}
EOPAUSE
  forget_dns_nat
  if dns_running; then /etc/init.d/connecta-dns stop >/dev/null 2>&1; fi
  echo "VPN на паузе. Все устройства используют прямой доступ до включения VPN или перезагрузки роутера."
}

resume_all() {
  # Сначала в одной транзакции закрываем прямой путь и снимаем паузу.
  # Ошибка запуска после этого никогда не возвращает сеть в прямой режим.
  if ! apply_rules "$LIST"; then
    macs=''; routes=''
    install_rules
    echo "Не удалось восстановить правила устройств. Проверьте DNS и nftables."
    return 1
  fi
  protected && ! paused || return 1
  # Удаляем ранее ускоренные потоки в штатной таблице OpenWrt.
  if nft list flowtable inet fw4 ft >/dev/null 2>&1; then
    fw4 reload >/dev/null || { echo "Не удалось обновить ускоренные соединения fw4."; return 1; }
    protected || return 1
  fi
  if [ -f /etc/xray-sub/plan-off ]; then
    echo "Защита восстановлена. VPN отключён по тарифу. Проверьте подписку."; return 1
  fi
  if ! clash_up || ! nft list chain inet clash proxy >/dev/null 2>&1; then
    /etc/init.d/clash start >/dev/null 2>&1 || return 1
  fi
  /etc/init.d/xray-sub start >/dev/null 2>&1 || return 1
  local n=0
  while [ "$n" -lt 30 ]; do
    if clash_up && listeners_ready && /etc/init.d/xray-sub running >/dev/null 2>&1 &&
       nft list chain inet clash proxy >/dev/null 2>&1 && protected && gl_sync; then
      echo "Защита восстановлена. SSClash и Xray запущены. Сохранённые маршруты устройств применены."
      return 0
    fi
    sleep 1; n=$((n+1))
  done
  echo "Не подтверждён запуск SSClash или Xray. Проверьте системный журнал."
  return 1
}

case "$1" in
  devices) devices "$2" "$3"; exit $? ;;
  lite)
    case "$2" in
      ''|status) lite_status ;;
      auto|on|off) change_lite "$2" ;;
      *) echo "connecta lite [auto|on|off]"; exit 1 ;;
    esac
    exit $? ;;
  lite-sync) change_lite sync; exit $? ;;
  lite-state) printf '%s %s\n' "$mode" "$lite"; exit 0 ;;
  sample|flush) sample "$1"; exit $? ;;
  off|stop) nft delete table inet connecta_ks 2>/dev/null; exit 0 ;;
  bypass|restore|country|rename)
    mac=$(printf '%s' "$2" | tr A-F a-f)
    if [ "${#mac}" != 17 ] || [ "$mac" = 00:00:00:00:00:00 ] || ! printf '%s\n' "$mac" | grep -Eq "$MAC_RE"; then
      echo "Введите MAC устройства, например 02:11:22:33:44:55"; exit 1
    fi ;;
  gl-sync)
    [ "$GL" = 1 ] && ! paused && protected &&
      nft list chain inet connecta_guard gl_mark >/dev/null 2>&1 || exit 1
    if nft list chain inet clash connecta_gl >/dev/null 2>&1 ||
       nft list chain inet clash flint_lan >/dev/null 2>&1; then exit 0; fi ;;
  apply|pause|resume) ;;
  *) exit 1 ;;
esac

lock=/tmp/connecta-net.lock
mkdir "$lock" 2>/dev/null || { echo "Правила уже обновляются. Повторите через несколько секунд."; exit 1; }
tmp="$LIST.new"
power_lock=''
trap 'rm -f "$tmp" "$lock/rules"; rmdir "$lock"; if [ -n "$power_lock" ]; then rmdir "$power_lock"; fi' EXIT
trap 'exit 1' INT TERM HUP
if [ "$1" = gl-sync ]; then
  [ "$GL" = 1 ] && ! paused && protected && gl_sync || exit 1
  exit 0
fi
case "$1" in
  pause|resume)
    mkdir /tmp/connecta-service.lock 2>/dev/null || { echo "Идёт обновление Connecta. Повторите позже."; exit 1; }
    power_lock=/tmp/connecta-service.lock
    if [ "$1" = pause ]; then
      pause_all && exit 0
    else
      resume_all && exit 0
    fi
    if [ "$1" = pause ] && protected && clash_up; then echo "Пауза не включена. Защита LAN действует."
    elif paused; then echo "Внимание! Прямой доступ остаётся включён. Повторите включение VPN."
    elif protected; then echo "Защита LAN действует. Для запуска VPN повторите включение."
    else echo "Защита не подтверждена. Проверьте nftables."; fi
    exit 1 ;;
esac
if paused; then
  if [ "$1" = apply ]; then
    # Повторная проверка cron не должна отменять ручную паузу.
    if clash_up || uses_clash_dns; then pause_all || exit 1; fi
    exit 0
  fi
  echo "Сначала завершите паузу VPN."; exit 1
fi
if [ "$1" = rename ]; then
  case "$4" in ''|auto|phone|pc|tv|tablet|console|other) ;; *) echo "Неизвестный тип устройства."; exit 1 ;; esac
  umask 077
  tmp="$LABELS.new"
  source_file=/dev/null
  [ ! -f "$LABELS" ] || source_file="$LABELS"
  jq -ecs --arg mac "$mac" --arg name "$3" --arg icon "$4" '
    if ($name|length)>48 or any($name|explode[]; .<32 or (.>=127 and .<=159))
      then error("invalid name") else . end |
    (.[0] // {}) |
    (if $icon=="" then (.[$mac].icon // "auto") else $icon end) as $kind |
    if $name=="" and $kind=="auto" then del(.[$mac])
    else .[$mac]={name:$name, icon:$kind} end
  ' "$source_file" > "$tmp" 2>/dev/null || { echo "Проверьте имя (до 48 символов) и файл имён устройств."; exit 1; }
  mv "$tmp" "$LABELS" || exit 1
  echo "Имя и тип устройства сохранены в Connecta."
  exit 0
fi
if [ "$1" = apply ]; then
  if [ "$lite" != on ]; then sample sample || true; fi
  apply_rules "$LIST" && exit 0
  # При сбое отдельного DNS на старте защита остальных должна работать.
  if ! nft list table inet connecta_guard >/dev/null 2>&1 || { [ -f "$CF/killswitch" ] && ! nft list table inet connecta_ks >/dev/null 2>&1; }; then
    macs=''; routes=''; install_rules
  fi
  exit 1
fi

if [ "$1" = bypass ]; then
  if clash_rules=$(nft list chain inet clash CLASH_MARK 2>/dev/null || nft list chain inet clash mangle 2>/dev/null); then
    printf '%s\n' "$clash_rules" | grep -Eq 'meta mark (0x0*2|2) (counter .* )?return' ||
      { echo "В активных правилах SSClash не найден обход по метке 2."; exit 1; }
  elif ! grep -Eq 'MARK_CLASH_ROUTING.*return|meta mark (0x0*2|2) return' /opt/clash/bin/clash-rules; then
    echo "Не удалось подтвердить поддержку обхода в SSClash. Проверьте версию и nftables."; exit 1
  fi
fi
umask 077
if [ "$1" = country ]; then
  catalog
  code=$(printf '%s\n' "$countries" | jq -er --arg name "$3" '.[] | select(.name==$name) | .name | @base64') ||
    { echo "Страна не найдена в основной подписке. Обновите список устройств."; exit 1; }
  if nft list table inet clash >/dev/null 2>&1 &&
     ! nft list chain inet clash proxy 2>/dev/null | grep -Eq 'meta mark (0x0*1|1) .*tproxy'; then
    echo "Нужен режим TPROXY в SSClash. Проверьте настройки перехвата."; exit 1
  fi
fi
if [ -f "$LIST" ]; then
  awk -v m="$mac" '$1!=m' "$LIST" > "$tmp" || exit 1
else
  : > "$tmp" || exit 1
fi
if [ "$1" = bypass ]; then echo "$mac" >> "$tmp" || exit 1; fi
if [ "$1" = country ]; then printf '%s %s\n' "$mac" "$code" >> "$tmp" || exit 1; fi
if ! apply_rules "$tmp" || ! mv "$tmp" "$LIST"; then
  echo "Не удалось применить изменение. Возвращаю предыдущие правила."
  apply_rules "$LIST" || echo "Проверьте nftables и DNS через logread."
  exit 1
fi
if [ "$1" = bypass ]; then echo "$mac — без VPN и защиты Connecta."
elif [ "$1" = country ]; then echo "$mac — для VPN выбран профиль $3."
else echo "$mac — снова по общим правилам Connecta."; fi
echo "Переподключите устройство, чтобы закрыть старые соединения."
EOK
/usr/bin/connecta-ks.sh lite-sync || say "Проверьте учёт трафика командой connecta lite. Установка VPN продолжается."
put /etc/init.d/connecta-ks <<'EOF'
#!/bin/sh /etc/rc.common
START=18
STOP=10
boot() {
  # Только для оборванного первичного переключения. После атомарной
  # фиксации версии этот путь недоступен даже при отказе обеих служб.
  if [ -f /etc/xray-sub/first.pending ] && [ ! -e /etc/xray-sub/version ]; then
    sh /etc/xray-sub/uninstall.sh abort
    return $?
  fi
  start
}
start() { /usr/bin/connecta-ks.sh apply; }
stop() { /usr/bin/connecta-ks.sh flush; }
EOF
if [ "$FIRST" = 0 ]; then /etc/init.d/connecta-ks enable; fi

# ---------- 5b3. Страница «Connecta» в LuCI (Службы → Connecta): всё то же самое кнопками ----------
put /usr/bin/connecta-power <<'EOPOWER'
#!/bin/sh
# Отдельный путь в ACL LuCI с правом записи.
case "$1" in
  pause|resume) CONNECTA_POWER=1 exec /usr/bin/connecta-luci run "$1" ;;
  lite)
    case "$2" in
      on|off|auto) CONNECTA_POWER=1 exec /usr/bin/connecta-luci run lite "$2" ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac
EOPOWER
put /usr/bin/connecta-luci <<'EOL'
#!/bin/sh
# Вспомогательный скрипт страницы LuCI «Connecta». Вызывается только из LuCI (rpcd).
#   connecta-luci state        — состояние в JSON
#   connecta-luci run КОМАНДА  — запустить команду в фоне (результат: connecta-luci status)
#   connecta-luci status       — ход и результат фоновой команды в JSON
CF=/etc/connecta
J=/tmp/connecta-luci
mkdir -p "$J"

state() {
  ver=$(cat /etc/xray-sub/version 2>/dev/null)
  plan=$(/usr/bin/connecta plan 2>/dev/null)
  ui=$(head -1 "$CF/ui" 2>/dev/null)
  sec=$(head -1 "$CF/secret" 2>/dev/null)
  lan=$(uci -q get network.lan.ipaddr | cut -d/ -f1)
  ab=false; [ -f "$CF/abroad" ] && ab=true
  ks=false; [ -f "$CF/killswitch" ] && ks=true
  ksa=false; nft list table inet connecta_ks >/dev/null 2>&1 && nft list table inet connecta_guard >/dev/null 2>&1 && ksa=true
  pause=false; nft list table inet connecta_pause >/dev/null 2>&1 && pause=true
  guard=false; nft list chain inet connecta_guard no_bypass >/dev/null 2>&1 && guard=true
  run=false
  if [ "$pause" = false ] && { pidof clash >/dev/null 2>&1 || pidof mihomo >/dev/null 2>&1; } &&
     /etc/init.d/xray-sub running >/dev/null 2>&1 && nft list chain inet clash proxy >/dev/null 2>&1; then run=true; fi
  off=false; [ -f /etc/xray-sub/plan-off ] && off=true
  set -- $(/usr/bin/connecta-ks.sh lite-state)
  lite=false; [ "$2" = on ] && lite=true
  jq -n --arg ver "$ver" --arg plan "$plan" --arg ui "$ui" --arg secret "$sec" --arg lan "$lan" \
    --arg mode "${1:-auto}" --argjson lite "$lite" \
    --argjson abroad "$ab" --argjson killswitch "$ks" --argjson ks_active "$ksa" \
    --argjson running "$run" --argjson plan_off "$off" --argjson paused "$pause" --argjson guarded "$guard" \
    '{version:$ver, plan:$plan, ui:$ui, secret:$secret, lan:$lan, abroad:$abroad, killswitch:$killswitch,
      ks_active:$ks_active, running:$running, plan_off:$plan_off, paused:$paused, guarded:$guarded,
      liteMode:$mode, lite:$lite}'
}

# Команда идёт, пока нет файла результата rc и жив процесс
is_running() { [ -f "$J/pid" ] && [ ! -f "$J/rc" ] && kill -0 "$(cat "$J/pid")" 2>/dev/null; }

run() {
  cmd="$1"; shift
  case "$cmd" in
    pause|resume|lite) [ "$CONNECTA_POWER" = 1 ] || { echo '{"started":false,"error":"permission"}'; exit 0; } ;;
    abroad|killswitch|password|ui|add|del|update|bypass|restore|country|rename) ;;
    apply) ;;
    *) echo '{"started":false,"error":"unknown command"}'; exit 0 ;;
  esac
  if is_running; then echo '{"started":false,"busy":true}'; exit 0; fi
  rm -f "$J/rc"; : > "$J/out"
  (
    if [ "$cmd" = apply ]; then
      /usr/bin/xray-sub-update.sh > "$J/out" 2>&1; rc=$?
      if grep -q 'ошибка в своих группах' "$J/out"; then
        { echo; echo "--- Ошибка Mihomo:"; tail -15 /tmp/xray-sub/clash-test.log 2>/dev/null; } >> "$J/out"
        rc=1
      fi
    else
      /usr/bin/connecta "$cmd" "$@" > "$J/out" 2>&1; rc=$?
    fi
    echo "$rc" > "$J/rc"
  ) </dev/null >/dev/null 2>&1 &
  echo $! > "$J/pid"
  echo '{"started":true}'
}

status() {
  r=false; is_running && r=true
  rc=null; [ -f "$J/rc" ] && rc=$(cat "$J/rc")
  jq -n --argjson running "$r" --argjson rc "${rc:-null}" --rawfile out "$J/out" \
    '{running:$running, rc:$rc, out:$out}' 2>/dev/null || echo '{"running":false,"rc":null,"out":""}'
}

case "$1" in
  state) state ;;
  devices) /usr/bin/connecta-ks.sh devices "$2" "$3" ;;
  run) shift; run "$@" ;;
  status) status ;;
  *) echo '{"error":"usage"}' ;;
esac
EOL
if [ -d /www/luci-static/resources ] || [ -d /usr/share/luci ]; then
  mkdir -p /www/luci-static/resources/view/connecta /usr/share/luci/menu.d /usr/share/rpcd/acl.d
  put /www/luci-static/resources/view/connecta/main.js <<'EOJ'
'use strict';
'require view';
'require fs';
'require ui';

/* Страница «Connecta» в LuCI: управление VPN кнопками. Все действия выполняет /usr/bin/connecta
   (то же самое, что команды в SSH), поэтому настройки общие. */

var HELPER = '/usr/bin/connecta-luci';
var F_GROUPS = '/etc/connecta/groups.yaml';
var F_RULES = '/etc/connecta/rules.yaml';
var F_DIRECT = '/etc/connecta/direct.list';

var TEMPLATES = [
	{
		title: 'Франция, а если недоступна — любой другой сервер (для Gemini)',
		groups: [
			"  - name: 🔁 Франция (все серверы)",
			"    type: fallback",
			"    include-all: true",
			"    filter: 'Франция'",
			"    url: 'https://www.gstatic.com/generate_204'",
			"    interval: 120",
			"    timeout: 5000",
			"",
			"  - name: 🔁 Франция → резерв",
			"    type: fallback",
			"    proxies:",
			"      - 🔁 Франция (все серверы)",
			"      - ♻️ Авто с резервом",
			"    url: 'https://www.gstatic.com/generate_204'",
			"    interval: 120",
			"    timeout: 5000",
			""
		].join('\n'),
		rules: [
			"  - DOMAIN-SUFFIX,gemini.google.com,🔁 Франция → резерв",
			"  - DOMAIN-SUFFIX,aistudio.google.com,🔁 Франция → резерв",
			"  - DOMAIN-SUFFIX,generativelanguage.googleapis.com,🔁 Франция → резерв",
			"  - DOMAIN-SUFFIX,notebooklm.google.com,🔁 Франция → резерв",
			"  - DOMAIN-SUFFIX,ai.google.dev,🔁 Франция → резерв",
			""
		].join('\n')
	},
	{
		title: 'Группа «🎯 Свой выбор» — все серверы на выбор вручную',
		groups: [
			"  - name: 🎯 Свой выбор",
			"    type: select",
			"    include-all: true",
			""
		].join('\n'),
		rules: ''
	}
];

function btn(label, cls, handler) {
	return E('button', { 'class': 'cbi-button ' + (cls || ''), 'click': handler }, label);
}

function section(title, descr, children) {
	var items = [ E('h3', {}, title) ];
	if (descr) items.push(E('p', { 'class': 'cbi-section-descr' }, descr));
	return E('div', { 'class': 'cbi-section' }, items.concat(children));
}

function row(children) {
	return E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:6px 0' }, children);
}

/* Ждём завершения фоновой команды (она может идти до пары минут) */
function waitJob() {
	return new Promise(function(resolve, reject) {
		var n = 0;
		(function tick() {
			fs.exec_direct(HELPER, [ 'status' ], 'json').then(function(s) {
				if (!s.running) return resolve(s);
				if (++n > 240) return reject(new Error('Команда выполняется слишком долго. Проверьте позже: connecta status'));
				setTimeout(tick, 1500);
			}).catch(reject);
		})();
	});
}

function showResult(title, s) {
	var ok = (s.rc === 0);
	ui.showModal(title, [
		E('p', { 'style': 'font-weight:bold;color:' + (ok ? 'green' : 'crimson') }, ok ? 'Готово' : 'Не получилось'),
		E('pre', { 'style': 'max-height:50vh;overflow:auto;white-space:pre-wrap' }, (s.out || '').trim() || '(нет вывода)'),
		E('div', { 'class': 'right' }, [
			btn('OK', 'cbi-button-action', function() { ui.hideModal(); window.location.reload(); })
		])
	]);
}

/* Запустить команду connecta (или применение настроек) и показать результат */
function runJob(title, args) {
	ui.showModal(title, [ E('p', { 'class': 'spinning' }, 'Выполняется, подождите…') ]);
	var power = args[0] === 'pause' || args[0] === 'resume' || args[0] === 'lite';
	return fs.exec_direct(power ? '/usr/bin/connecta-power' : HELPER, power ? args : [ 'run' ].concat(args), 'json').then(function(r) {
		if (r && r.busy) throw new Error('Другая команда ещё выполняется. Подождите минуту.');
		if (!r || !r.started) throw new Error('Команда не запустилась');
		return waitJob();
	}).then(function(s) {
		if (power && s.rc === 0) return window.location.reload();
		showResult(title, s);
	}).catch(function(e) {
		ui.hideModal();
		ui.addNotification(null, E('p', {}, String((e && e.message) || e) +
			(power ? ' Обновите страницу, чтобы проверить режим сети.' : '')), 'danger');
	});
}

function powerSection(st) {
	var paused = st.paused;
	var protectedLan = st.guarded && (!st.killswitch || st.ks_active);
	var text = paused
		? 'Все устройства выходят через провайдера. Защита отключена до включения VPN или перезагрузки роутера. Перед включением остановите торренты и раздачи.'
		: !protectedLan ? 'Защита сети не подтверждена. Проверьте правила OpenWrt или восстановите защиту.'
		: !st.running ? 'Защита действует. Устройства без исключений могут остаться без интернета до запуска VPN.'
		: 'При сбое VPN защита продолжит действовать. Пауза разрешит прямой доступ для всей сети.';
	var controls = [];
	if (!paused) controls.push(btn('Приостановить VPN', 'cbi-button-neutral', function() {
		ui.showModal('Приостановить VPN для всех устройств?', [
			E('p', {}, 'Трафик и DNS пойдут через провайдера. Сайты увидят ваш обычный IP-адрес. Возможен краткий перерыв связи.'),
			E('p', {}, 'Пауза закончится при включении VPN или перезагрузке роутера. Перед этим остановите загрузки и раздачи торрентов.'),
			row([
				btn('Отмена', '', function() { ui.hideModal(); }),
				btn('Приостановить VPN', 'cbi-button-negative', function() {
					return runJob('Пауза VPN', [ 'pause' ]);
				})
			])
		]);
	}));
	if (paused || !st.running || !protectedLan) {
		controls.push(btn(paused || protectedLan ? 'Включить VPN' : 'Восстановить защиту', 'cbi-button-action', function() {
			return runJob('Включение VPN', [ 'resume' ]);
		}));
	}
	return E('div', { 'style': 'border-left:4px solid ' + (paused ? '#d97706' : protectedLan ? '#24916a' : '#c93742') +
		';padding:5px 12px;margin:12px 0 18px' }, [
		row(controls), E('div', { 'class': 'cbi-section-descr' }, text)
	]);
}

function uiNameFromUrl(u) {
	if (!u) return 'zashboard';
	if (/zashboard/i.test(u)) return 'zashboard';
	if (/metacubexd/i.test(u)) return 'metacubexd';
	if (/yacd/i.test(u)) return 'yacd';
	return 'custom';
}

function randomPassword() {
	var a = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789';
	var b = new Uint8Array(12);
	window.crypto.getRandomValues(b);
	var s = '';
	for (var i = 0; i < b.length; i++) s += a.charAt(b[i] % a.length);
	return s;
}

var deviceIcons = {
	phone: ['Телефон', 'M8 2h8a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2M11 19h2'],
	pc: ['Компьютер', 'M4 4h16v12H4zM2 19h20M10 16v3m4-3v3'],
	tv: ['Телевизор', 'M4 5h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2M8 19l-2 3m10-3 2 3M9 2l3 3 3-3'],
	tablet: ['Планшет', 'M5 2h14a1 1 0 0 1 1 1v18a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1M11 19h2'],
	console: ['Приставка', 'M8 6h8c3 0 4 2 5 6l1 5c0 3-3 4-5 1l-2-2H9l-2 2c-2 3-5 2-5-1l1-5c1-4 2-6 5-6M6 11h4m-2-2v4m7-1h.1M17 10h.1'],
	other: ['Устройство', 'M5 5h14v14H5zM9 9h6v6H9zM9 2v3m6-3v3M9 19v3m6-3v3M2 9h3m-3 6h3M19 9h3m-3 6h3']
};

function deviceIcon(d) {
	if (Object.prototype.hasOwnProperty.call(deviceIcons, d.icon)) return d.icon;
	var name = (d.name + ' ' + d.hostname).toLowerCase();
	if (/ipad|tablet|планшет|galaxy.tab/.test(name)) return 'tablet';
	if (/xbox|playstation|nintendo|\bps[345]\b|приставк/.test(name)) return 'console';
	if (/television|smart.?tv|android.?tv|webos|bravia|телевизор|(^|[^a-z])tv([^a-z]|$)|\bтв\b/.test(name)) return 'tv';
	if (/phone|pixel|redmi|galaxy|телефон|айфон|смартфон/.test(name)) return 'phone';
	if (/desktop|laptop|macbook|imac|windows|ноутбук|компьютер|(^|[^a-z])pc([^a-z]|$)/.test(name)) return 'pc';
	return 'other';
}

function deviceGlyph(path, size) {
	var ns = 'http://www.w3.org/2000/svg';
	var svg = document.createElementNS(ns, 'svg'), p = document.createElementNS(ns, 'path');
	svg.setAttribute('viewBox', '0 0 24 24');
	svg.setAttribute('width', size); svg.setAttribute('height', size);
	svg.setAttribute('aria-hidden', 'true');
	p.setAttribute('d', path); p.setAttribute('fill', 'none'); p.setAttribute('stroke', 'currentColor');
	p.setAttribute('stroke-width', '1.8'); p.setAttribute('stroke-linecap', 'round'); p.setAttribute('stroke-linejoin', 'round');
	svg.appendChild(p);
	return svg;
}

function trafficSize(bytes) {
	if (bytes == null) return '—';
	var units = ['Б', 'КБ', 'МБ', 'ГБ', 'ТБ'], n = 0;
	while (bytes >= 1024 && n < 4) { bytes /= 1024; n++; }
	return bytes.toFixed(n && bytes < 100 ? 1 : 0).replace('.', ',') + ' ' + units[n];
}

function editDevice(d) {
	var input = E('input', { 'class': 'cbi-input-text', 'type': 'text', 'maxlength': 48,
		'style': 'width:100%', 'value': d.alias || '', 'placeholder': d.hostname || 'Например, телевизор в гостиной' });
	var icon = E('select', { 'class': 'cbi-input-select', 'style': 'width:100%' },
		['auto'].concat(Object.keys(deviceIcons)).map(function(k) {
			var a = { 'value': k };
			if (k === (d.icon || 'auto')) a.selected = 'selected';
			return E('option', a, k === 'auto' ? 'Определять автоматически' : deviceIcons[k][0]);
		}));
	ui.showModal('Имя и значок устройства', [
		E('p', {}, [ document.createTextNode([d.hostname, d.ip, d.mac].filter(Boolean).join(' · ')) ]),
		E('label', {}, [ 'Имя в Connecta', input ]),
		E('p', { 'class': 'cbi-section-descr' }, 'Оставьте поле пустым, чтобы вернуть исходное имя.'),
		E('label', {}, [ 'Тип устройства', icon ]),
		E('div', { 'class': 'right', 'style': 'margin-top:16px' }, [
			btn('Отмена', '', function() { ui.hideModal(); }), ' ',
			btn('Сохранить', 'cbi-button-save', function() {
				return runJob('Имя и значок', [ 'rename', d.mac, input.value.trim(), icon.value ]);
			})
		])
	]);
	input.focus();
}

function liteSection(st) {
	var label = 'Облегчённый режим';
	var options = [['auto','Авто'], ['on','Включить'], ['off','Выключить']];
	var buttons = options.map(function(opt) {
		var active = st.liteMode === opt[0];
		var b = btn(opt[1], active ? 'cbi-button-action' : '', function() {
			return runJob(label, ['lite', opt[0]]);
		});
		b.disabled = active;
		return b;
	});
	return section(label, 'Авто включает режим на роутерах с ОЗУ до 256 МиБ. Переключение не перезапускает VPN.', [
		row(buttons),
		E('p', { 'class': 'cbi-section-descr' }, st.lite
			? 'Включён. Учёт трафика приостановлен. История сохранена. Список устройств обновляется вручную.'
			: 'Выключен. В облегчённом режиме отключаются счётчики трафика, показ активных соединений и автообновление списка устройств.')
	]);
}

function deviceSection(data, lite) {
	var css = [
		'.ca-dev{container-type:inline-size;font-size:inherit}',
		'.ca-dev .ca-line{display:grid;grid-template-columns:minmax(0,1.3fr) minmax(0,1fr) minmax(154px,.88fr) minmax(250px,1.42fr);gap:12px;align-items:center;border-bottom:1px solid rgba(128,140,159,.22);padding:13px 4px}',
		'.ca-dev .ca-id,.ca-dev .ca-choice,.ca-dev .ca-title,.ca-dev .ca-top{display:flex;align-items:center;gap:8px;min-width:0}',
		'.ca-dev .ca-title{gap:4px}.ca-dev .ca-title strong{overflow-wrap:anywhere}',
		'.ca-dev .ca-top{justify-content:space-between;flex-wrap:wrap;padding:6px 0 10px}',
		'.ca-dev .ca-history{border:1px solid rgba(128,140,159,.28);background:rgba(95,142,202,.055);padding:12px;border-radius:9px;margin:0 0 12px}',
		'.ca-dev .ca-bar,.ca-dev .ca-tabs,.ca-dev .ca-nav,.ca-dev .ca-summary{display:flex;align-items:center;gap:6px;flex-wrap:wrap}',
		'.ca-dev .ca-bar{justify-content:space-between;gap:10px}.ca-dev .ca-tabs{gap:3px}',
		'.ca-dev .ca-tabs button,.ca-dev .ca-nav button{font:inherit;text-transform:none;cursor:pointer;min-height:30px;padding:4px 10px;color:inherit;box-shadow:none;background:transparent;border:1px solid transparent;border-radius:6px}',
		'.ca-dev .ca-tabs button[aria-pressed=true]{color:white;background:#2365ae}.ca-dev .ca-nav button{border-color:rgba(128,140,159,.35)}',
		'.ca-dev .ca-history button:disabled{opacity:.42;cursor:default}.ca-dev .ca-history button:hover:not(:disabled):not([aria-pressed=true]){background:rgba(95,142,202,.13)}',
		'.ca-dev .ca-nav strong{padding:0 5px;text-align:center}.ca-dev .ca-summary{margin-top:12px;gap:5px 16px;font-variant-numeric:tabular-nums}',
		'.ca-dev .ca-summary b{font-size:1.28em}.ca-dev .ca-coverage{opacity:.75;font-size:.92em;margin-left:auto}',
		'@container (max-width:545px){.ca-dev .ca-history{padding:9px}.ca-dev .ca-coverage{margin-left:0}.ca-dev .ca-summary b{width:100%}.ca-dev .ca-nav{gap:4px}.ca-dev .ca-nav button{padding:4px 8px}}',
		'.ca-dev .ca-glyph{display:grid;place-items:center;flex:none;width:36px;height:36px;border-radius:10px;background:rgba(65,126,207,.12);color:#4282cd}',
		'.ca-dev .ca-edit{background:transparent;box-shadow:none;padding:4px;border:0;color:inherit;opacity:.7;cursor:pointer;line-height:1}',
		'.ca-dev .ca-edit:hover{opacity:1;color:#3681d3}.ca-dev .ca-status{display:flex;gap:5px;align-items:center;font-size:.92em}',
		'.ca-dev .ca-status:before{content:"";width:7px;height:7px;border-radius:50%;background:#929ba7}.ca-dev .ca-on:before{background:#18aa71}',
		'.ca-dev .ca-muted{opacity:.76;font-size:.91em;line-height:1.55}.ca-dev .ca-change{overflow-wrap:anywhere;min-width:0;line-height:1.5}',
		'.ca-dev .ca-choice select{flex:1 1 0%;min-width:0;width:0;max-width:none}.ca-dev .ca-choice button{flex:none}',
		'.ca-dev .ca-stats{font-variant-numeric:tabular-nums;line-height:1.55}.ca-dev .ca-info{overflow-wrap:anywhere;min-width:0}',
		'.ca-dev .ca-head{opacity:.72;font-size:.92em;padding:8px 4px;background:rgba(128,140,159,.07)}',
		'.ca-dev .ca-warning{color:#bb6314;padding:5px 0}.ca-dev .ca-note{opacity:.78;line-height:1.5;margin:10px 0 0;font-size:.94em}',
		'.ca-dev .ca-line.ca-lite{grid-template-columns:minmax(0,1fr) minmax(248px,1fr)}',
		'@container (max-width:850px){.ca-dev .ca-line{grid-template-columns:minmax(0,1fr) minmax(248px,1fr)}.ca-dev .ca-head{display:none}}',
		'@container (max-width:545px){.ca-dev .ca-line.ca-lite{grid-template-columns:minmax(0,1fr)}}',
		'@container (max-width:545px){.ca-dev .ca-line{grid-template-columns:minmax(0,1fr);gap:8px;padding:14px 0}.ca-dev .ca-stats{display:flex;flex-wrap:wrap;align-items:baseline;gap:10px}}'
	].join('\n');
	var body = E('div'), totals = E('strong'), note = E('p', { 'class': 'ca-note' });
	var historyBox = E('div', { 'class':'ca-history' });
	var period = 'day', offset = 0;
	var refresh = btn('Обновить список', '', function() { return loadDevices(true); });
	var root = E('div', { 'class': 'ca-dev' }, [
		E('style', {}, [ document.createTextNode(css) ]), E('div', { 'class': 'ca-top' }, [totals,refresh]), historyBox, body, note
	]);
	function textNode(tag, cls, value) {
		return E(tag, { 'class': cls }, [ document.createTextNode(value) ]);
	}
	function warning(t) { body.appendChild(textNode('div', 'ca-warning', t)); }
	function showPeriod(s) {
		var h = s.history;
		historyBox.textContent = '';
		historyBox.hidden = !h;
		if (!h) return;
		period = h.period; offset = h.offset;
		var tabs = E('div', { 'class':'ca-tabs', 'role':'group', 'aria-label':'Период учёта' });
		var nav = E('div', { 'class':'ca-nav' });
		function control(label, title, mode, count, disabled) {
			var b = E('button', { 'type':'button', 'title':title, 'aria-label':title,
				'click':function() { return loadDevices(true, mode, count); } }, label);
			b.disabled = !!disabled;
			return b;
		}
		var modes = { day:'День', week:'Неделя', month:'Месяц' };
		if (h.legacy) modes.legacy = 'До обновления';
		Object.keys(modes).forEach(function(mode) {
			var b = control(modes[mode], modes[mode], mode, 0);
			b.setAttribute('aria-pressed', mode === period ? 'true' : 'false');
			tabs.appendChild(b);
		});
		function dateLabel(day) {
			return new Date(day + 'T12:00:00Z').toLocaleDateString('ru-RU', {
				timeZone:'UTC', day:'numeric', month:'short', year:'numeric'
			}).replace(/\s*г\.$/,'');
		}
		var legacy = period === 'legacy';
		if (!legacy) {
			var range = dateLabel(h.first);
			if (h.last !== h.first) range += ' – ' + dateLabel(h.last);
			nav.appendChild(control('‹','Предыдущий период',period,offset+1,h.first <= h.earliest || offset >= 119));
			nav.appendChild(textNode('strong','',range));
			nav.appendChild(control('›','Следующий период',period,offset-1,!offset));
			if (offset) nav.appendChild(control('К текущему','К текущему периоду',period,0));
		}
		var down = 0, up = 0;
		s.devices.forEach(function(d) { down += d.download || 0; up += d.upload || 0; });
		var summary = E('div', { 'class':'ca-summary', 'aria-live':'polite' });
		summary.appendChild(textNode('b','',h.days ? 'Всего ' + trafficSize(down+up) : 'Нет данных за период'));
		if (h.days) {
			summary.appendChild(textNode('span','','↓ Получено ' + trafficSize(down)));
			summary.appendChild(textNode('span','','↑ Отправлено ' + trafficSize(up)));
		}
		var span = legacy ? 0 : 1 + (Date.parse(h.last) - Date.parse(h.first)) / 86400000;
		if (span > 1) summary.appendChild(textNode('span','ca-coverage','Дней с данными ' + h.days + ' из ' + span));
		historyBox.appendChild(E('div', { 'class':'ca-bar' }, [tabs,nav]));
		historyBox.appendChild(summary);
		if (h.failure === 2) warning('Проверьте время на роутере. Учёт приостановлен до синхронизации часов.');
		else if (h.failure) warning('Не удалось сохранить расход. Проверьте свободное место на роутере.');
	}
	function connection(s, d) {
		var paths = d.profiles || [], main = 'Нет соединений', sub = '';
		if (!d.online) main = 'Офлайн';
		else if (paths.length) {
			main = paths.join(' · ');
			sub = d.directNow ? 'VPN и прямой доступ' : 'Активный профиль VPN';
		} else if (d.direct && s.active) main = 'Без VPN';
		else if (!s.panel) main = 'Нет данных от Mihomo';
		else if (d.directNow) main = 'Прямой доступ';
		if (!paths.length && !d.direct && d.online && s.panel) {
			if (d.country && !d.missing && s.routed) sub = 'Назначено · ' + d.country;
			else if (s.defaultProfile) sub = 'Общий профиль · ' + s.defaultProfile;
		}
		return E('div', { 'class': 'ca-change' }, [textNode('div', '', main), textNode('div', 'ca-muted', sub)]);
	}
	function draw(s) {
		body.textContent = '';
		if (!s || !Array.isArray(s.devices)) {
			totals.textContent = 'Устройства';
			warning('Не удалось получить данные. Обновите список.');
			return;
		}
		var online = s.devices.filter(function(d) { return d.online; }).length;
		lite = s.stats === 'lite';
		totals.textContent = 'Онлайн ' + online + ' из ' + s.devices.length;
		showPeriod(s);
		note.textContent = lite ? 'Статус по Wi-Fi и таблице соседей. Показаны назначенные маршруты. Для обновления нажмите «Обновить список».' :
			(s.stats === 'off' ? 'Счётчики сейчас недоступны. ' : '') +
			(period === 'legacy' ? 'Сумма из предыдущей версии без разбивки по датам. ' :
			'За выбранный период показан только трафик. Статус и маршруты — текущие. История за 120 дней по времени роутера. ') +
			(s.stats === 'inet' ? 'Приём оценён по IP. ' : '') + 'Обновление каждые 20 секунд.';
		if (!s.active && s.devices.some(function(d) { return d.direct; }))
			warning('Режим «Без VPN» не подтверждён. Проверьте правила и DNS.');
		if (!s.devices.length) {
			warning('Подключите устройство к домашней сети и обновите список.');
			return;
		}
		var countries = s.countries || [];
		if (!countries.length) warning('В основной подписке нет доступных стран. Обновите подписку или выберите общие правила.');
		var line = lite ? 'ca-line ca-lite' : 'ca-line';
		var columns = lite ? ['Устройство', 'Маршрут'] : ['Устройство', 'Сейчас', 'Трафик', 'Маршрут'];
		body.appendChild(E('div', { 'class': line + ' ca-head' },
			columns.map(function(t) { return textNode('strong', '', t); })));
		s.devices.forEach(function(d) {
			var title = d.name || d.ip || 'Сохранённое устройство';
			var kind = deviceIcons[deviceIcon(d)];
			var edit = E('button', { 'type': 'button', 'title': 'Имя и значок', 'aria-label': 'Изменить имя и значок ' + d.mac,
				'class': 'ca-edit', 'click': function() { editDevice(d); } },
				[deviceGlyph('M4 16 16 4l4 4L8 20l-5 1zM14 6l4 4', 15)]);
			var info = E('div', { 'class': 'ca-id' }, [
				E('span', { 'class': 'ca-glyph', 'title': kind[0] }, [deviceGlyph(kind[1], 22)]),
				E('div', { 'class': 'ca-info' }, [
					E('div', { 'class': 'ca-title' }, [ textNode('strong','',title), edit ]),
					textNode('div', 'ca-status' + (d.online ? ' ca-on' : ''), (d.online ? 'Онлайн' : 'Офлайн') + (d.name && d.ip ? ' · ' + d.ip : '')),
					textNode('div','ca-muted',d.mac)
				])
			]);
			var current = d.direct ? 'direct' : (d.country ? 'vpn:' + d.country : 'default');
			function option(value, label) {
				var attrs = { 'value': value };
				if (current === value) attrs.selected = 'selected';
				return E('option', attrs, [ document.createTextNode(label) ]);
			}
			var options = [ option('default', 'Общие правила'), option('direct', 'Без VPN') ];
			countries.forEach(function(name) { options.push(option('vpn:' + name, name)); });
			if (d.missing) options.push(option(current, d.country + ' (нет в подписке)'));
			var select = E('select', {
				'class': 'cbi-input-select', 'aria-label': 'Маршрут для ' + d.mac,
				'change': function() { save.disabled = select.value === current; }
			}, options);
			var save = btn('Применить', 'cbi-button-save', function() {
				if (select.value === current) return;
				if (select.value === 'direct') return runJob('Устройство без VPN', [ 'bypass', d.mac ]);
				if (select.value === 'default') return runJob('Общие правила', [ 'restore', d.mac ]);
				return runJob('Страна для устройства', [ 'country', d.mac, select.value.slice(4) ]);
			});
			save.disabled = true;
			var sum = d.download == null || d.upload == null ? null : d.download + d.upload;
			var meter = E('div', { 'class':'ca-stats', 'title':'↓ Получено · ↑ Отправлено' }, [
				textNode('strong','',trafficSize(sum)),
				textNode('div','ca-muted','↓ ' + trafficSize(d.download) + '   ↑ ' + trafficSize(d.upload))
			]);
			var choice = E('div', { 'class':'ca-choice' }, [select,save]);
			body.appendChild(E('div', { 'class':line }, lite ? [info, choice] : [info, connection(s,d), meter, choice]));
			if (d.missing || (d.country && !s.routed))
				warning(d.missing ? 'Профиль пропал из подписки. Пока действуют общие правила. При его возвращении выбор восстановится.'
					: 'Выбор сохранён, но сейчас маршрутизация по странам не активна. Проверьте VPN и режим TPROXY.');
		});
	}
	function busy() {
		return body.querySelector('.ca-choice button:not(:disabled)') || body.contains(document.activeElement);
	}
	function loadDevices(manual, mode, count) {
		if (refresh.disabled || (!manual && (document.hidden || busy()))) return;
		if (body.querySelector('.ca-choice button:not(:disabled)')) {
			ui.addNotification(null, E('p', {}, 'Примените выбранный маршрут или верните прежнее значение перед обновлением списка.'));
			return;
		}
		refresh.disabled = true;
		var args = [ 'devices', mode || period, String(count == null ? offset : count) ];
		return L.resolveDefault(fs.exec_direct(HELPER, args, 'json'), null).then(function(s) {
			refresh.disabled = false;
			if (body.querySelector('.ca-choice button:not(:disabled)')) return;
			if (s && (manual || !busy())) draw(s);
			else if (!s && manual) ui.addNotification(null, E('p', {}, 'Не удалось прочитать статистику. Попробуйте ещё раз.'));
		});
	}
	draw(data);
	if (!lite) {
		var timer = setInterval(function() {
			if (!root.isConnected || lite) { clearInterval(timer); return; }
			loadDevices(false);
		}, 20000);
	}
	return section('Устройства и страны',
		'Выберите страну и нажмите «Применить». В режиме «Без VPN» устройство выходит через провайдера даже при включённой защите.', [root]);
}

return view.extend({
	load: function() {
		return Promise.all([
			L.resolveDefault(fs.exec_direct(HELPER, [ 'state' ], 'json'), null),
			L.resolveDefault(fs.read(F_DIRECT), ''),
			L.resolveDefault(fs.read(F_GROUPS), ''),
			L.resolveDefault(fs.read(F_RULES), ''),
			L.resolveDefault(fs.exec_direct(HELPER, [ 'devices' ], 'json'), null)
		]);
	},

	render: function(data) {
		var st = data[0], direct = (data[1] || '').split('\n').map(function(x) { return x.trim(); }).filter(Boolean);
		var groupsText = data[2] || '', rulesText = data[3] || '';

		if (!st) {
			return E('div', { 'class': 'cbi-section' }, [
				E('h2', {}, 'Connecta'),
				E('p', {}, 'Не удалось получить состояние. Установите/обновите Connecta командой connecta update и обновите страницу.')
			]);
		}

		var self = this;
		var abroad = !!st.abroad;
		var uiName = uiNameFromUrl(st.ui);

		/* ---- Состояние ---- */
		var head = [
			E('h2', {}, 'Connecta'),
			E('p', {}, [
				'Версия: ', E('b', {}, st.version || 'неизвестна'), ' · VPN: ',
				st.paused ? E('b', { 'style': 'color:#b45309' }, 'на паузе · все устройства без VPN') :
					st.running ? E('b', { 'style': 'color:green' }, 'службы запущены') : E('b', { 'style': 'color:crimson' }, 'не запущен'),
				st.plan ? E('div', { 'style': 'margin-top:4px;color:#666' }, st.plan) : ''
			])
		];

		head.push(powerSection(st));
		if (st.paused) {
			head.push(E('p', {}, 'Страны, исключения и параметры защиты сохранены. Настройки и обновления снова будут доступны после включения VPN.'));
			return E('div', {}, head);
		}

		/* ---- Режим «где вы» ---- */
		var modeSec = section('Где вы сейчас',
			'Дома, в России: российские сайты открываются напрямую, остальное через VPN. За границей: всё идёт через VPN с российским адресом (сервер «Россия»), чтобы работали российские сервисы.', [
			row([
				btn('🏠 Я в России', abroad ? '' : 'cbi-button-action', function() { runJob('Режим «в России»', [ 'abroad', 'off' ]); }),
				btn('✈️ Я за границей', abroad ? 'cbi-button-action' : '', function() { runJob('Режим «за границей»', [ 'abroad', 'on' ]); })
			]),
			E('p', { 'class': 'cbi-section-descr' }, 'Сейчас: ' + (abroad ? 'за границей' : 'в России'))
		]);

		/* ---- Kill switch ---- */
		var ksText = !st.killswitch ? 'выключена' : (st.ks_active ? 'включена и действует' : 'включена, но правило не загружено');
		var ksSec = section('Защита «нет VPN — нет интернета»',
			'Вне ручной паузы действует базовая защита TCP/UDP, DNS и IPv6. Этот переключатель блокирует прямую пересылку остальных протоколов. Для прямого доступа одного устройства выберите «Без VPN».', [
			row([
				btn(st.killswitch ? 'Выключить защиту' : 'Включить защиту', st.killswitch ? '' : 'cbi-button-action', function() {
					runJob('Защита «нет VPN — нет интернета»', [ 'killswitch', st.killswitch ? 'off' : 'on' ]);
				}),
				E('span', {}, 'Сейчас: ' + ksText)
			])
		]);

		/* ---- Панель управления + пароль ---- */
		var panelUrl = 'http://' + window.location.hostname + ':9090/ui/' +
			(st.secret ? '?secret=' + encodeURIComponent(st.secret) + '&hostname=' + window.location.hostname + '&port=9090' : '');
		var pw = E('input', { 'type': 'password', 'class': 'cbi-input-text', 'style': 'width:220px', 'value': st.secret || '', 'placeholder': 'пароль панели' });
		function opt(v, label) {
			var a = { 'value': v };
			if (uiName === v) a.selected = 'selected';
			return E('option', a, label);
		}
		var uiSel = E('select', { 'class': 'cbi-input-select' }, [
			opt('zashboard', 'zashboard (по умолчанию)'),
			opt('metacubexd', 'metacubexd'),
			opt('yacd', 'yacd (простая)')
		]);
		var panelSec = section('Панель управления (выбор серверов)',
			'Здесь выбирают страну и смотрят соединения. Пароль защищает панель от других устройств в вашей сети; пустое поле — без пароля.', [
			row([ E('a', { 'class': 'cbi-button cbi-button-action', 'href': panelUrl, 'target': '_blank', 'rel': 'noopener' }, 'Открыть панель') ]),
			row([
				E('span', {}, 'Пароль:'), pw,
				btn('Показать', '', function(ev) {
					pw.type = (pw.type === 'password') ? 'text' : 'password';
					ev.target.textContent = (pw.type === 'password') ? 'Показать' : 'Скрыть';
				}),
				btn('Случайный', '', function() { pw.type = 'text'; pw.value = randomPassword(); }),
				btn('Сохранить пароль', 'cbi-button-save', function() {
					var v = (pw.value || '').trim();
					runJob('Пароль панели', v ? [ 'password', v ] : [ 'password', 'off' ]);
				})
			]),
			row([
				E('span', {}, 'Вид панели:'), uiSel,
				btn('Применить', 'cbi-button-save', function() { runJob('Смена панели', [ 'ui', uiSel.value ]); })
			]),
			uiName === 'custom' ? E('p', { 'class': 'cbi-section-descr' }, 'Сейчас своя панель: ' + st.ui) : ''
		]);

		/* ---- Сайты без VPN ---- */
		var addInp = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'style': 'width:260px', 'placeholder': 'sberbank.ru или 1.2.3.4' });
		var listEls = direct.length ? direct.map(function(d) {
			return row([ E('code', { 'style': 'min-width:200px' }, d), btn('Удалить', 'cbi-button-remove', function() { runJob('Снова через VPN', [ 'del', d ]); }) ]);
		}) : [ E('p', { 'class': 'cbi-section-descr' }, 'Список пуст: все сайты идут по обычным правилам.') ];
		var directSec = section('Сайты без VPN',
			'Эти сайты и адреса открываются напрямую. Можно вставлять адрес из браузера целиком.',
			listEls.concat([ row([ addInp, btn('Добавить', 'cbi-button-add', function() {
				var v = (addInp.value || '').split(/\s+/).filter(Boolean);
				if (v.length) runJob('Сайт без VPN', [ 'add' ].concat(v));
			}) ]) ]));

		/* ---- Свои группы и правила ---- */
		var gArea = E('textarea', { 'rows': 10, 'style': 'width:100%;font-family:monospace', 'spellcheck': 'false' }, groupsText);
		var rArea = E('textarea', { 'rows': 8, 'style': 'width:100%;font-family:monospace', 'spellcheck': 'false' }, rulesText);
		var tplSel = E('select', { 'class': 'cbi-input-select' }, TEMPLATES.map(function(t, i) { return E('option', { 'value': i }, t.title); }));
		function addTo(area, text) {
			if (!text) return;
			var cur = area.value.replace(/\s+$/, '');
			area.value = (cur ? cur + '\n\n' : '') + text;
		}
		var customSec = section('Свои группы и правила',
			'Группа появляется карточкой в панели, правило направляет сайт в группу. Файлы не стираются обновлениями. Если в тексте ошибка, роутер применит настройки без ваших групп и покажет причину.', [
			row([ E('span', {}, 'Шаблон:'), tplSel, btn('Добавить в поля ниже', '', function() {
				var t = TEMPLATES[parseInt(tplSel.value, 10)];
				addTo(gArea, t.groups); addTo(rArea, t.rules);
			}) ]),
			E('div', {}, [ E('b', {}, 'Группы'), E('div', { 'class': 'cbi-section-descr' }, 'Файл groups.yaml'), gArea ]),
			E('div', { 'style': 'margin-top:10px' }, [ E('b', {}, 'Правила'), E('div', { 'class': 'cbi-section-descr' }, 'Файл rules.yaml (работают раньше встроенных)'), rArea ]),
			row([ btn('Сохранить и применить', 'cbi-button-save', function() {
				var g = gArea.value.replace(/\s+$/, ''), r = rArea.value.replace(/\s+$/, '');
				Promise.all([
					fs.write(F_GROUPS, g ? g + '\n' : ''),
					fs.write(F_RULES, r ? r + '\n' : '')
				]).then(function() {
					return runJob('Применяю настройки', [ 'apply' ]);
				}).catch(function(e) {
					ui.addNotification(null, E('p', {}, 'Не удалось сохранить файлы: ' + ((e && e.message) || e)), 'danger');
				});
			}) ])
		]);

		/* ---- Обновление ---- */
		var updSec = section('Обновление', 'Роутер сам проверяет обновления каждую ночь. Можно проверить сейчас.', [
			row([ btn('Проверить обновления', '', function() { runJob('Обновление', [ 'update' ]); }) ])
		]);

		return E('div', {}, head.concat([ modeSec, liteSection(st), deviceSection(data[4], st.lite), ksSec, panelSec, directSec, customSec, updSec ]));
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
EOJ
  put /usr/share/luci/menu.d/luci-app-connecta.json <<'EOM'
{
	"admin/services/connecta": {
		"title": "Connecta",
		"order": 60,
		"action": {
			"type": "view",
			"path": "connecta/main"
		},
		"depends": {
			"acl": [ "luci-app-connecta" ]
		}
	}
}
EOM
  put /usr/share/rpcd/acl.d/luci-app-connecta.json <<'EOA'
{
	"luci-app-connecta": {
		"description": "Connecta VPN: управление с веб-страницы",
		"read": {
			"file": {
				"/usr/bin/connecta-luci": [ "exec" ],
				"/etc/connecta/direct.list": [ "read" ],
				"/etc/connecta/groups.yaml": [ "read" ],
				"/etc/connecta/rules.yaml": [ "read" ]
			}
		},
		"write": {
			"file": {
				"/usr/bin/connecta-power": [ "exec" ],
				"/etc/connecta/groups.yaml": [ "write" ],
				"/etc/connecta/rules.yaml": [ "write" ]
			}
		}
	}
}
EOA
  rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null
  /etc/init.d/rpcd reload >/dev/null 2>&1
fi
true

# ---------- 5c. Автообновление скрипта с GitHub ----------
put /usr/bin/connecta-autoupdate.sh <<'EOU'
#!/bin/sh
# Раз в сутки проверяет install.sh на GitHub. Если VERSION там больше установленной —
# ставит обновление, проверяет, что VPN работает, а если нет — откатывается назад.
DIR=/etc/xray-sub
URL=https://raw.githubusercontent.com/Connecta-VPS/ConnectaRouter/main/install.sh
TMP=/tmp/connecta-upd
log() { logger -t connecta-update "$*"; echo "$*"; }

[ -f /etc/connecta/no-autoupdate ] && [ "$1" != "now" ] && exit 0
. "$DIR/settings" || exit 1
# Разносим обновления роутеров по времени (до 30 минут), чтобы не все сразу
[ "$1" = "now" ] || sleep "$(awk 'BEGIN{srand(); print int(rand()*1800)}')"

mkdir /tmp/connecta-service.lock 2>/dev/null || { echo "Connecta занята."; exit 1; }
trap 'rmdir /tmp/connecta-service.lock' EXIT
trap 'exit 1' INT TERM HUP
export CONNECTA_OWNER=$$
if nft list table inet connecta_pause >/dev/null 2>&1; then
  echo "VPN на паузе. Обновление отложено."; exit 1
fi
mkdir -p "$TMP"
curl -fsSL --max-time 60 "$URL?t=$(date +%s)" -o "$TMP/install.sh" || { log "Не удалось скачать обновление"; exit 1; }
REMOTE=$(sed -n 's/^VERSION=\([0-9][0-9]*\).*/\1/p' "$TMP/install.sh" | head -1)
LOCAL=$(cat "$DIR/version" 2>/dev/null || echo 0)
SKIP=$(cat "$DIR/skip-version" 2>/dev/null || echo 0)
[ -n "$REMOTE" ] || { log "В скачанном файле нет VERSION, пропускаю"; exit 1; }
if [ "$REMOTE" -le "$LOCAL" ]; then
  [ "$1" = "now" ] && log "Уже установлена последняя версия ($LOCAL)"
  exit 0
fi
if [ "$REMOTE" = "$SKIP" ] && [ "$1" != "now" ]; then exit 0; fi
sh -n "$TMP/install.sh" || { log "Файл обновления $REMOTE повреждён, пропускаю"; exit 1; }

log "Обновляю: $LOCAL -> $REMOTE"
tar -czf "$TMP/backup.tgz" /etc/xray-sub /usr/bin/xray-sub-update.sh /usr/bin/connecta \
  /usr/bin/connecta-autoupdate.sh /usr/bin/connecta-ks.sh /etc/init.d/xray-sub /etc/init.d/connecta-ks /etc/init.d/connecta-dns \
  /usr/bin/connecta-luci /usr/bin/connecta-power /www/luci-static/resources/view/connecta/main.js /opt/clash/config.yaml /etc/crontabs/root 2>/dev/null ||
  { log "Не удалось создать резервную копию. Обновление отложено."; exit 1; }

ok=0
if sh "$TMP/install.sh" "$SUB_URL" > "$TMP/install.log" 2>&1; then
  if [ -f "$DIR/plan-off" ]; then
    ok=1   # VPN намеренно выключен из-за тарифа — проверять нечего
  else
    # Несколько попыток: сразу после перезапуска Xray ещё собирает данные о серверах
    why="VPN не ответил"
    n=0
    while [ "$n" -lt 4 ] && [ "$ok" != 1 ]; do
      sleep 15
      n=$((n+1))
      code=000
      for port in 10808 10809 10810 10811 10812; do
        code=$(curl -q -s --noproxy '' -o /dev/null -w '%{http_code}' --max-time 8 -x socks5h://127.0.0.1:$port https://www.gstatic.com/generate_204)
        [ "$code" = 204 ] && break
      done
      if pidof clash >/dev/null || pidof mihomo >/dev/null || /etc/init.d/clash running 2>/dev/null; then run=да; else run=нет; fi
      if [ "$code" = 204 ] && [ "$run" = да ]; then
        if grep -qx 'GL=1' "$DIR/platform" 2>/dev/null && ! /usr/bin/connecta-ks.sh gl-sync; then
          why="Не подтверждены правила GL.iNet"
        else ok=1; fi
      else why="попытка $n: ответ $code, Mihomo запущен: $run"; fi
    done
    [ "$ok" = 1 ] || log "Проверка после установки: $why"
  fi
else
  log "Установщик завершился с ошибкой (код $?), подробности в $TMP/install.log"
  # В интерфейсе показываем этап сбоя, не копируем ссылки и ключи из журнала.
  if grep -q 'without ONIGURUMA' "$TMP/install.log"; then
    log "Ошибка обработки подписки. Код обновления требует поддержки регулярных выражений в jq."
  elif grep -q 'Ошибка списка стран' "$TMP/install.log"; then
    log "Не удалось сформировать список стран из подписки."
  elif grep -q 'Mihomo не принял конфигурацию' "$TMP/install.log"; then
    log "Новая конфигурация не прошла проверку Mihomo. Подробности в /tmp/xray-sub/routes-test.log"
  elif grep -q 'не отдала Xray JSON' "$TMP/install.log"; then
    log "Сервер подписки не вернул Xray JSON."
  elif grep -q 'Xray не принял конфиг' "$TMP/install.log"; then
    log "Проверка Xray завершилась ошибкой. Подробности в /tmp/xray-sub/test.log"
  fi
fi

if [ "$ok" = 1 ]; then
  rm -f "$DIR/skip-version"
  log "Обновлено до версии $REMOTE"
else
  log "Версия $REMOTE не прошла проверку — откатываю. Лог: $TMP/install.log"
  tar -xzf "$TMP/backup.tgz" -C / || { log "Не удалось восстановить резервную копию."; exit 1; }
  /usr/bin/connecta-ks.sh apply
  echo "$REMOTE" > "$DIR/skip-version"
  /etc/init.d/cron restart 2>/dev/null
  /etc/init.d/clash restart 2>/dev/null
  /etc/init.d/xray-sub restart 2>/dev/null
  if grep -qx 'GL=1' "$DIR/platform" 2>/dev/null; then /usr/bin/connecta-ks.sh gl-sync; fi
  exit 1
fi
EOU
chmod +x /usr/bin/connecta-autoupdate.sh

# ---------- 6. Служба Xray ----------
put /etc/init.d/xray-sub <<'EOF'
#!/bin/sh /etc/rc.common
START=95
STOP=10
USE_PROCD=1
. /etc/xray-sub/wan.sh
XRAY=/usr/bin/xray
GL=0
[ ! -r /etc/xray-sub/platform ] || . /etc/xray-sub/platform

# Повторно используем только успешный результат проверки того же WAN-конфига.
# В ключ входят итоговые байты JSON, ядро и обе стандартные базы.
# Xray при запуске всегда загружает конфигурацию заново.
validation_key() {
	local file h
	command -v sha256sum >/dev/null || return 1
	# Внешние наборы и дополнительные файлы могут меняться отдельно.
	grep -Eiq 'ext(-ip|-domain)?:[^" ]+\.dat:|"(certificateFile|keyFile|filePath)"' "$1" && return 1
	for file in "$1" "$XRAY" /usr/share/xray-sub/geoip.dat /usr/share/xray-sub/geosite.dat; do
		[ -s "$file" ] || return 1
		h=$(sha256sum < "$file") || return 1
		[ -n "$h" ] || return 1
		echo "$h"
	done
}
validate_wan() {
	local dir="$1" stamp=/etc/xray-sub/wan.valid use=0 temp
	if validation_key "$dir/config.json" > "$dir/key"; then
		use=1
		if cmp -s "$dir/key" "$stamp"; then
			return 0
		fi
	fi
	XRAY_LOCATION_ASSET=/usr/share/xray-sub "$XRAY" run -test -c "$dir/config.json" >/dev/null 2>&1 || return 1
	if [ "$use" = 1 ]; then
		temp=$(mktemp /etc/xray-sub/.valid.XXXXXX) || return 0
		cat "$dir/key" > "$temp" && mv -f "$temp" "$stamp" || rm -f "$temp"
	fi
	return 0
}

service_triggers() {
	procd_add_interface_trigger "interface.*" "$(wan_network)" /etc/init.d/xray-sub reload
}

start_service() {
	[ -f /etc/xray-sub/config.json ] || return 0
	[ -f /etc/xray-sub/plan-off ] && return 0
	nft list table inet connecta_pause >/dev/null 2>&1 && return 0
	if [ "$XRAY" = /tmp/connecta-26119-lite/xray ]; then
		sh /etc/xray-sub/ax-core.sh prepare || { logger -t xray-sub "Не удалось подготовить ядро AX3000T"; return 1; }
		export GOMEMLIMIT=32MiB
	fi
	local net dev tmp cfg=/etc/xray-sub/config.json
	net=$(wan_network)
	dev=$(wan_device "$net") || dev=""
	if [ -n "$dev" ]; then
		tmp=$(mktemp -d /var/run/connecta-xray.XXXXXX) || return 1
		if ! (umask 077; wan_config "$dev" "$cfg" > "$tmp/config.json") ||
		   ! validate_wan "$tmp"; then
			rm -f "$tmp/config.json" "$tmp/key"; rmdir "$tmp"
			logger -t xray-sub "Ошибка проверки конфигурации WAN $net ($dev)"
			return 1
		fi
		rm -f "$tmp/key"
		cfg=/var/run/connecta-xray.json
		mv -f "$tmp/config.json" "$cfg" || { rm -f "$tmp/config.json"; rmdir "$tmp"; return 1; }
		rmdir "$tmp"
		logger -t xray-sub "Подключения к серверам через $net ($dev)"
	elif [ -s /etc/connecta/wan ] || uci -q get network.wan >/dev/null 2>&1; then
		logger -t xray-sub "Выбранный WAN $net недоступен, жду подключения"
		return 0
	else
		logger -t xray-sub "WAN не найден. Задайте сеть провайдера: connecta wan <сеть>"
		return 1
	fi
	# DNS Xray использует tcp+local://127.0.0.1:7874 (1EC2).
	# Ждём фактический LISTEN, без фиксированной задержки на работающем DNS.
	# При сбое DNS оставляем шанс запуститься профилям с IP-адресом сервера.
	local attempt=0
	while ! awk '$2 ~ /:1EC2$/ && $4=="0A" {ok=1} END{exit !ok}' /proc/net/tcp /proc/net/tcp6 2>/dev/null; do
		[ "$attempt" -lt 6 ] || { logger -t xray-sub "Порт DNS 7874 ещё не готов"; break; }
		sleep 1
		attempt=$((attempt+1))
	done
	if [ "$GL" = 1 ]; then /usr/bin/connecta-ks.sh gl-sync >/dev/null 2>&1 || :; fi
	procd_open_instance
	procd_set_param command "$XRAY" run -c "$cfg"
	procd_set_param file "$cfg"
	# Мягкий лимит памяти для Xray: четверть ОЗУ роутера — сборщик мусора работает активнее, без пиков
	MEMT=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
	procd_set_param env XRAY_LOCATION_ASSET=/usr/share/xray-sub GOMEMLIMIT=$((MEMT / 4))MiB
	procd_set_param respawn 3600 5 0
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance
}
EOF
chmod +x /etc/init.d/xray-sub
if [ "$FIRST" = 0 ]; then /etc/init.d/xray-sub enable; fi

# Одни и те же профили до и после активации. До переключения DNS на Mihomo
# только временный Xray разрешает имена серверов через текущий DNS роутера.
probe_vpn() (
  set -e
  umask 077
  . "$DIR/wan.sh"
  dev=$(wan_device "$(wan_network)") || die "Не найден активный WAN. Проверьте сеть провайдера."
  t=/tmp/xray-sub
  work=$(mktemp -d /tmp/connecta-probe.XXXXXX)
  pid=
  cleanup_probe() {
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
    rm -rf "$work"
  }
  trap cleanup_probe EXIT
  trap 'exit 1' HUP TERM INT
  export XRAY_LOCATION_ASSET=/usr/share/xray-sub
  wan_config "$dev" "$t/config.json" > "$work/wan.json"
  "$XRAY" run -test -c "$work/wan.json" > "$work/test.log" 2>&1 ||
    die "Ядро Xray не приняло настройки выбранного WAN."
  # Даже при наличии исключения DIRECT успешная проверка возможна только через VPN.
  jq -e '
    .dns={servers:["localhost"],queryStrategy:"UseIPv4"}
    | .outbounds |= map(if .protocol=="freedom" then {tag,protocol:"blackhole"} else . end)
    | select((.inbounds|length)>0 and all(.inbounds[]; .listen=="127.0.0.1" and .protocol=="socks"))
  ' "$work/wan.json" > "$work/config.json"
  jq -r '.inbounds[].port' "$work/config.json" > "$work/ports"
  awk 'NR==FNR {p[sprintf("%04X",$1)]=1;next}
       $4=="0A" {split($2,a,":"); if(a[2] in p) exit 1}' "$work/ports" /proc/net/tcp ||
    die "Один из портов Xray уже занят. Не могу проверить подписку."
  { echo 'proxies:'; cat "$t/proxies.yaml"; } > "$work/proxies"
  GOMEMLIMIT=$((MEMT/4))MiB "$XRAY" run -c "$work/config.json" > "$work/run.log" 2>&1 </dev/null &
  pid=$!
  "$DIR/startcheck.sh" first "$work/proxies" "$pid" &&
    kill -0 "$pid" 2>/dev/null || die "Xray не подтвердил доступ через VPN. Проверьте подписку, WAN и совместимость xray-core. E35 и E28 не доказывают причину."
)

first_api() {
  local key
  key=$(head -1 /etc/connecta/secret 2>/dev/null || true)
  if [ -n "$key" ]; then
    printf 'Authorization: Bearer %s\n' "$key" |
      curl -q -fs --noproxy '*' -m 10 --max-filesize 2097152 -H @- "http://127.0.0.1:9090/$1"
  else
    curl -q -fs --noproxy '*' -m 10 --max-filesize 2097152 "http://127.0.0.1:9090/$1"
  fi
}
selected_ready() {
  local node
  # Проверяем конечный узел текущей группы, даже если остальные профили рабочие.
  node=$(first_api proxies | jq -ser '
    .[0].proxies as $p |
    def leaf($n;$d):
      if $d>7 or $n==null then empty
      elif $p[$n].now then leaf($p[$n].now;$d+1)
      elif ($p[$n].type // "" | ascii_downcase)=="socks5" then $n|@uri
      else empty end;
    leaf("🛡️ VPN";0)' 2>/dev/null) || return 1
  [ -n "$node" ] || return 1
  first_api "proxies/$node/delay?timeout=7000&url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204" |
    jq -se '.[0].delay | numbers | .>0' >/dev/null 2>&1
}
lan_ready() {
  local lan
  lan=$(uci -q get network.lan.device) || lan=br-lan
  /etc/init.d/dnsmasq running >/dev/null 2>&1 &&
    /etc/init.d/xray-sub running >/dev/null 2>&1 &&
    uci -q get 'dhcp.@dnsmasq[0].server' | grep -qF '127.0.0.1#7874' &&
    nft list chain inet connecta_guard no_bypass >/dev/null 2>&1 &&
    { [ ! -f /etc/connecta/killswitch ] || nft list chain inet connecta_ks forward >/dev/null 2>&1; } &&
    nft list chain inet clash mangle 2>/dev/null | awk -v lan="$lan" '
      /iifname/ && index($0,"\"" lan "\"")==0 {next}
      /iifname/ && /return/ {exit 1}
      /jump CLASH_MARK/ {found=1; exit}
      END {if(!found) exit 1}' &&
    nft list chain inet clash CLASH_MARK 2>/dev/null | grep -Eq '(l4proto (6|tcp)|tcp) .*mark set (0x0*1|1)( |$)' &&
    nft list chain inet clash proxy 2>/dev/null | grep -Eq '(l4proto (6|tcp)|tcp) .*tproxy .*:7894' &&
    ip rule show | grep -Eq 'fwmark (0x0*1|1)(/0xffffffff)? .*lookup 100( |$)' &&
    ip route show table 100 | grep -Eq '^local (default|0\.0\.0\.0/0) dev lo' &&
    awk '$4=="0A" && $2 ~ /:1EC2$/ {dns=1}
         $4=="0A" && $2 ~ /:1ED6$/ {proxy=1}
         END {exit !(dns && proxy)}' /proc/net/tcp /proc/net/tcp6 &&
    nslookup www.gstatic.com 127.0.0.1 >/dev/null 2>&1 &&
    selected_ready
}

if [ "$FIRST" = 1 ]; then
  say "Проверяю Xray $("$XRAY" version | head -1 | awk '{print $2}') и подписку до переключения домашней сети..."
  CONNECTA_INSTALL=probe /usr/bin/xray-sub-update.sh || die "Не удалось подготовить Xray для проверки."
  probe_vpn
  say "VPN ответил. Сохраняю возможность отката до проверки LAN."
  /etc/init.d/connecta-ks enable
  touch "$B/touched"
fi

# ---------- 2. SSClash ----------
if [ ! -x /etc/init.d/clash ] || [ ! -x /opt/clash/bin/clash ]; then
  say "Устанавливаю SSClash и ядро Mihomo..."
  curl -fsSL --retry 3 -o /tmp/install-ssclash.sh \
    https://raw.githubusercontent.com/zerolabnet/SSClash/main/install-ssclash.sh \
    || die "Не удалось скачать установщик SSClash (нет доступа к GitHub?)"
  if [ "$GL" = 1 ] && command -v opkg >/dev/null 2>&1; then
    # Уже обновили доступные списки выше. Установку зависимостей выполняет SSClash.
    sed -i 's/^PKG_UPDATED=0 /PKG_UPDATED=1 /' /tmp/install-ssclash.sh
  fi
  ash /tmp/install-ssclash.sh </dev/null || true
  rm -f /tmp/install-ssclash.sh
  [ -x /etc/init.d/clash ] || die "SSClash не установился. Смотрите вывод выше."
  [ -x /opt/clash/bin/clash ] || die "Ядро Mihomo (/opt/clash/bin/clash) не скачалось. Смотрите вывод выше."
else
  say "SSClash и ядро Mihomo уже установлены"
fi

schedule() {
# ---------- 7. Расписание: подписка (по умолчанию каждые 6 часов) и обновление скрипта ----------
# Если расписание уже есть (в т.ч. изменённое пользователем) — не трогаем его
touch /etc/crontabs/root
sed -i '/connecta-guard/d' /etc/crontabs/root; rm -f /usr/bin/connecta-guard.sh
grep -q 'xray-sub-update.sh' /etc/crontabs/root || \
  echo "0 */6 * * * /usr/bin/xray-sub-update.sh >/dev/null 2>&1" >> /etc/crontabs/root
# Проверка обновлений скрипта — каждую ночь в 4:xx
grep -q 'connecta-autoupdate' /etc/crontabs/root || \
  echo "$(awk 'BEGIN{srand(); print int(rand()*60)}') 4 * * * /usr/bin/connecta-autoupdate.sh >/dev/null 2>&1" >> /etc/crontabs/root
# Раз в 5 минут проверяем защиту и правила для устройств.
grep -q 'connecta-ks.sh apply' /etc/crontabs/root || \
  echo "*/5 * * * * /usr/bin/connecta-ks.sh apply >/dev/null 2>&1" >> /etc/crontabs/root
grep -q 'connecta-ks.sh sample' /etc/crontabs/root || \
  echo "* * * * * /usr/bin/connecta-ks.sh sample >/dev/null 2>&1" >> /etc/crontabs/root
if [ "$GL" = 1 ]; then
  grep -q 'connecta-ks.sh gl-sync' /etc/crontabs/root || \
    echo "* * * * * /usr/bin/connecta-ks.sh gl-sync >/dev/null 2>&1" >> /etc/crontabs/root
fi
/etc/init.d/cron enable 2>/dev/null || true
/etc/init.d/cron restart 2>/dev/null || true
}
if [ "$FIRST" = 0 ]; then schedule; fi

# ---------- 8. Первый запуск ----------
say "Загружаю подписку..."
mode=1
if [ "$FIRST" = 1 ]; then mode=first; else set +e; fi
CONNECTA_INSTALL="$mode" /usr/bin/xray-sub-update.sh || die "Не удалось применить подписку и настройки. Причина указана выше."
/usr/bin/connecta-ks.sh apply || die "Не удалось применить правила защиты LAN"
if [ -f "$DIR/plan-off" ]; then
  [ "$FIRST" = 0 ] || die "Тариф не позволяет включить VPN."
  echo "$VERSION" > "$DIR/version" || die "Не удалось сохранить версию"
  say "VPN не включён: $(cat "$DIR/plan-off"). Оформите тариф «Роутеры»: $PLAN_URL"
  say "Когда тариф появится, VPN включится сам при ближайшем обновлении подписки (connecta plan)."
  return 0
fi
/etc/init.d/clash enable 2>/dev/null
if ! pidof clash >/dev/null 2>&1 && ! pidof mihomo >/dev/null 2>&1; then
  /etc/init.d/clash start 2>/dev/null
fi
for n in 1 2 3 4 5; do
  if pidof xray >/dev/null 2>&1 && { pidof clash >/dev/null 2>&1 || pidof mihomo >/dev/null 2>&1; }; then break; fi
  sleep 1
done
if ! pidof clash >/dev/null 2>&1 && ! pidof mihomo >/dev/null 2>&1; then
  say "ВНИМАНИЕ: ядро Mihomo (SSClash) не запустилось. Причина:"
  /opt/clash/bin/clash -d /opt/clash -t 2>&1 | tail -8
  logread 2>/dev/null | grep -iE "clash|mihomo" | tail -8
  say "Пришлите этот вывод в поддержку. Свободная память: $(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo) МБ"
fi
if [ "$GL" = 1 ]; then
  /usr/bin/connecta-ks.sh gl-sync || { sleep 2; /usr/bin/connecta-ks.sh gl-sync; } ||
    die "Не подтверждены правила GL.iNet и SSClash."
fi
if [ "$FIRST" = 1 ]; then
  "$DIR/startcheck.sh" first "$CLASH_DIR/config.yaml" || die "После запуска Xray не ответил ни один основной профиль."
  lan_ready || { sleep 3; lan_ready; } || die "Проверка DNS, защиты, TPROXY или выбранного профиля VPN не прошла."
  schedule
  # Единственная точка фиксации. После неё ни одна ошибка не снимает защиту.
  mv "$DIR/first.pending" "$DIR/version"
  say "Первая установка завершена. Проверены VPN, DNS и правила LAN."
else
  echo "$VERSION" > "$DIR/version" || die "Не удалось сохранить версию"
  "$DIR/startcheck.sh" || say "Часть профилей не ответила. Повторить проверку: connecta check-start"
fi
set +e
( sleep 8; /usr/bin/connecta unlock >/dev/null 2>&1 ) &
LANIP=$(uci -q get network.lan.ipaddr | cut -d/ -f1)
say "Панель управления: http://${LANIP:-IP-роутера}:9090/ui"
say "Сайт без VPN: connecta add сайт.ru   (список: connecta list)"
[ -f /usr/share/luci/menu.d/luci-app-connecta.json ] && say "Страница с кнопками: LuCI → Службы → Connecta (обновите страницу браузера: Ctrl+F5)"
say "Все команды: connecta  (за границей: connecta abroad on, пароль на панель: connecta password, защита: connecta killswitch on)"
/usr/bin/connecta version
[ "$PLAN_CHECK" = 1 ] && say "Статус тарифа: connecta plan"
return 0

}

main
