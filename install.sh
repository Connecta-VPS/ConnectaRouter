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

VERSION=2026120604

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

# ---------- Удаление ----------
if [ "$SUB_URL" = "uninstall" ]; then
  # Аварийный выключатель интернета снимаем первым, чтобы устройства не остались без сети
  nft delete table inet connecta_ks 2>/dev/null || true
  /etc/init.d/connecta-ks disable 2>/dev/null || true
  /etc/init.d/xray-sub stop 2>/dev/null || true
  /etc/init.d/xray-sub disable 2>/dev/null || true
  rm -f /etc/init.d/xray-sub /etc/init.d/connecta-ks /usr/bin/xray-sub-update.sh /usr/bin/connecta /usr/bin/connecta-autoupdate.sh /usr/bin/connecta-ks.sh
  rm -rf "$DIR" /tmp/xray-sub /usr/share/xray-sub
  sed -i '/xray-sub-update.sh/d; /connecta-autoupdate/d; /connecta-ks/d' /etc/crontabs/root 2>/dev/null || true
  /etc/init.d/cron restart 2>/dev/null || true
  say "Xray-подписка удалена. SSClash оставлен, его можно удалить из LuCI."
  exit 0
fi

case "$SUB_URL" in
  http://*|https://*) ;;
  *) die "Укажите ссылку подписки: sh -s -- 'https://...'" ;;
esac

# ---------- 1. Пакеты ----------
# Запуск менеджера пакетов: stdin закрыт, при ошибке показываем её текст
pkg_run() {
  "$@" </dev/null >/tmp/connecta-pkg.log 2>&1 && return 0
  tail -15 /tmp/connecta-pkg.log >&2
  return 1
}
if command -v apk >/dev/null 2>&1; then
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
command -v xray >/dev/null 2>&1 || die "xray-core не установился"
command -v jq   >/dev/null 2>&1 || die "jq не установился"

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

# ---------- 2. SSClash ----------
if [ ! -x /etc/init.d/clash ] || [ ! -x /opt/clash/bin/clash ]; then
  say "Устанавливаю SSClash и ядро Mihomo..."
  curl -fsSL --retry 3 -o /tmp/install-ssclash.sh \
    https://raw.githubusercontent.com/zerolabnet/SSClash/main/install-ssclash.sh \
    || die "Не удалось скачать установщик SSClash (нет доступа к GitHub?)"
  ash /tmp/install-ssclash.sh </dev/null || true
  rm -f /tmp/install-ssclash.sh
  [ -x /etc/init.d/clash ] || die "SSClash не установился. Смотрите вывод выше."
  [ -x /opt/clash/bin/clash ] || die "Ядро Mihomo (/opt/clash/bin/clash) не скачалось. Смотрите вывод выше."
else
  say "SSClash и ядро Mihomo уже установлены"
fi

# ---------- 3. Настройки ----------
mkdir -p "$DIR"
MAC=$(cat /sys/class/net/br-lan/address 2>/dev/null || cat /sys/class/net/eth0/address 2>/dev/null || echo unknown)
HWID="openwrt-$(echo "$MAC" | md5sum | cut -c1-16)"
cat > "$DIR/settings" <<EOF
SUB_URL='$SUB_URL'
HWID='$HWID'
BASE_PORT=10808
MARK=2
PLAN_CHECK='$PLAN_CHECK'
PLAN_URL='$PLAN_URL'
EOF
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
  nameserver:
    - https://8.8.8.8/dns-query
    - https://8.8.4.4/dns-query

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
    timeout: 5000

  # Постоянно замеряет задержку и держит самую быструю страну (кроме России)
  - name: ⚡ Самый быстрый
    type: url-test
    hidden: true
    include-all: true
    exclude-filter: '(?i)Россия|БС'
    url: 'https://www.gstatic.com/generate_204'
    interval: 300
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
  - DOMAIN-KEYWORD,okko,DIRECT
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

# ---------- 5. Скрипт обновления подписки ----------
put /usr/bin/xray-sub-update.sh <<'EOS'
#!/bin/sh
DIR=/etc/xray-sub
. "$DIR/settings"
CLASH_CONF=/opt/clash/config.yaml
TMP_DIR=/tmp/xray-sub
mkdir -p "$TMP_DIR"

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
  if [ ! -f "$PLAN_OFF" ]; then
    echo "$1" > "$PLAN_OFF"
    /etc/init.d/xray-sub stop 2>/dev/null; /etc/init.d/xray-sub disable 2>/dev/null
    /etc/init.d/clash stop 2>/dev/null; /etc/init.d/clash disable 2>/dev/null
    [ -x /usr/bin/connecta-ks.sh ] && /usr/bin/connecta-ks.sh apply
    log "VPN выключен: $1. Интернет работает напрямую. Тариф «Роутеры»: $PLAN_URL"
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
  def private_addr: test("^(10\\.|127\\.|192\\.168\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.|localhost$)");
  def insecure: .protocol == "vless"
    and ((.streamSettings.security // "none") | . == "none" or . == "")
    and (enc == "none")
    and ((addr | private_addr) | not);
  def hy: (.protocol // "" | test("^hysteria")) or ((.streamSettings.network // "") | test("^hysteria"));
'
SKIPPED=$(jq -r "$INSECURE_DEF"' (if type == "array" then . else [.] end)
  | [ .[] | (.remarks // "?") as $r | (.outbounds // [])[] | select(insecure) | "\($r) → \(addr)" ] | unique | .[]' "$TMP_DIR/raw" 2>/dev/null)
[ -n "$SKIPPED" ] && log "Внимание: пропущены хосты VLESS без шифрования (включите TLS/Reality в панели): $(echo "$SKIPPED" | tr '\n' ';')"

# Все балансеры в одном Xray: у каждого свой вход (порт) и свои теги.
# build_xray 1 — без серверов Hysteria (для старых версий xray-core, которые его не знают)
build_xray() {
jq --argjson port "$BASE_PORT" --argjson mark "$MARK" --argjson nohy "$1" "$INSECURE_DEF"'
  def pfx($p): if . == null then null else $p + . end;
  (if type == "array" then . else [.] end)
  | (.[0].routing.domainStrategy // "AsIs") as $ds
  | [ to_entries[] | .key as $i | .value as $c | "c\($i)-" as $p
    | [ ($c.outbounds // [])[] | select(insecure | not) | select($nohy == 0 or (hy | not)) ] as $ob
    | ($ob | map(.tag)) as $ok
    | {
      inbound: {tag: "in-\($i)", listen: "127.0.0.1", port: ($port + $i), protocol: "socks",
        settings: {auth: "noauth", udp: true},
        sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}},
      outbounds: [ $ob[]
        | .tag |= pfx($p)
        | if .proxySettings.tag then .proxySettings.tag |= pfx($p) else . end
        | .streamSettings = ((.streamSettings // {}) | .sockopt = ((.sockopt // {}) + {mark: $mark}))
        | if .streamSettings.sockopt.dialerProxy then .streamSettings.sockopt.dialerProxy |= pfx($p) else . end ],
      balancers: [ ($c.routing.balancers // [])[]
        | if .fallbackTag and (.fallbackTag as $f | $ok | index([$f]) | not) then del(.fallbackTag) else . end
        | .tag |= pfx($p) | .selector |= map($p + .)
        | if .fallbackTag then .fallbackTag |= pfx($p) else . end ],
      rules: ([ ($c.routing.rules // [])[] | select(.inboundTag == null)
        | select(.outboundTag == null or (.outboundTag as $t | $ok | index([$t])))
        | .inboundTag = ["in-\($i)"]
        | if .outboundTag then .outboundTag |= pfx($p) else . end
        | if .balancerTag then .balancerTag |= pfx($p) else . end ]
        + [ {type: "field", inboundTag: ["in-\($i)"],
             outboundTag: ($ob[0].tag | if . == null then "direct" else $p + . end)} ]),
      obs: (($c.observatory.subjectSelector // []) | map($p + .)),
      bobs: (($c.burstObservatory.subjectSelector // []) | map($p + .)),
      obsCfg: $c.observatory,
      bobsCfg: $c.burstObservatory
    } ] as $all
  | {
      log: {loglevel: "warning"},
      inbounds: [$all[].inbound],
      outbounds: ([$all[].outbounds[]] + [{tag: "direct", protocol: "freedom", streamSettings: {sockopt: {mark: $mark}}}]),
      routing: {domainStrategy: $ds, balancers: [$all[].balancers[]], rules: [$all[].rules[]]}
    }
  | if ([$all[].obs[]] | length) > 0
      then .observatory = ([$all[].obsCfg | select(. != null)][0] + {subjectSelector: [$all[].obs[]]}) else . end
  | if ([$all[].bobs[]] | length) > 0
      then .burstObservatory = ([$all[].bobsCfg | select(. != null)][0] + {subjectSelector: [$all[].bobs[]]}) else . end
' "$TMP_DIR/raw" > "$TMP_DIR/config.json" || { log "Ошибка: не удалось разобрать JSON"; exit 1; }
}

# Свежий Xray с GitHub (XTLS/Xray-core) — если версия из репозитория OpenWrt не знает Hysteria.
# Новая версия сначала проверяет весь конфиг и только потом заменяет старую.
xray_upgrade() {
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
  NEW=$(du -k "$N/xray" | cut -f1); OLD=$(du -k "$XB" | cut -f1)
  AV=$(df -k "$(dirname "$XB")" | awk 'NR==2 {print $4}')
  [ $((AV + OLD)) -gt $((NEW + 512)) ] \
    || { log "Не хватает места во флеш-памяти для новой версии Xray (нужно ~$((NEW/1024)) МБ)"; rm -rf "$N"; return 1; }
  rm -f "$XB" && cp "$N/xray" "$XB" && chmod +x "$XB"
  rm -rf "$N"
  log "Xray обновлён до $(xray version 2>/dev/null | head -1 | awk '{print $2}') — серверы Hysteria работают"
}

build_xray 0
if ! xray run -test -c "$TMP_DIR/config.json" >"$TMP_DIR/test.log" 2>&1; then
  if grep -qi hysteria "$TMP_DIR/test.log" && xray_upgrade; then
    :   # конфиг с Hysteria уже собран и проверен новой версией Xray
  elif grep -qi hysteria "$TMP_DIR/test.log"; then
    # Обновить Xray не удалось — собираем балансеры из остальных серверов
    build_xray 1
    if xray run -test -c "$TMP_DIR/config.json" >"$TMP_DIR/test.log" 2>&1; then
      log "Внимание: версия Xray на роутере ($(xray version 2>/dev/null | head -1 | awk '{print $2}')) не поддерживает Hysteria — эти серверы пропущены, работают остальные. Чтобы включить их, обновите xray-core."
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
jq -r --argjson port "$BASE_PORT" '(if type == "array" then . else [.] end)
  | to_entries[]
  | "  - {name: \((.value.remarks // "Сервер \(.key)") | tojson), type: socks5, server: 127.0.0.1, port: \($port + .key), udp: true}"' \
  "$TMP_DIR/raw" > "$TMP_DIR/proxies.yaml"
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
# Свои группы и правила (не перезаписываются): /etc/connecta/groups.yaml, /etc/connecta/rules.yaml
build_clash() {  # $1 = 1 — со своими группами, правилами и второй подпиской, 0 — без них
  : > "$TMP_DIR/cgroups.yaml"; : > "$TMP_DIR/crules.yaml"; : > "$TMP_DIR/providers.yaml"
  if [ "$1" = 1 ]; then
    [ -f /etc/connecta/groups.yaml ] && cp /etc/connecta/groups.yaml "$TMP_DIR/cgroups.yaml"
    [ -f /etc/connecta/rules.yaml ] && cp /etc/connecta/rules.yaml "$TMP_DIR/crules.yaml"
    # Вторая подписка (другой провайдер): Mihomo сам загружает её серверы и добавляет в общие группы
    if [ -s /etc/connecta/sub2 ]; then
      SUB2=$(head -1 /etc/connecta/sub2)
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
    override:
      additional-prefix: '② '

EOP
    fi
  fi
  # Свои настройки роутера (не перезаписываются): пароль панели, режим «за границей», выбор панели
  SECRET_V=""; [ -s /etc/connecta/secret ] && SECRET_V=$(head -1 /etc/connecta/secret)
  UI_V=""; [ -s /etc/connecta/ui ] && UI_V=$(head -1 /etc/connecta/ui)
  ABROAD_V=0; [ -f /etc/connecta/abroad ] && ABROAD_V=1
  SECRET="$SECRET_V" UIURL="$UI_V" awk -v ab="$ABROAD_V" -v q="'" \
      -v f="$TMP_DIR/proxies.yaml" -v g="$TMP_DIR/direct.yaml" \
      -v cg="$TMP_DIR/cgroups.yaml" -v cr="$TMP_DIR/crules.yaml" -v pv="$TMP_DIR/providers.yaml" '
    /^#PROXIES#$/ { while ((getline l < f) > 0) print l; next }
    /^#PROVIDERS#$/ { while ((getline l < pv) > 0) print l; next }
    /^#CUSTOM_GROUPS#$/ { while ((getline l < cg) > 0) print l; next }
    /^#SECRET#$/ { if (ENVIRON["SECRET"] != "") print "secret: " q ENVIRON["SECRET"] q; next }
    /^external-ui-url:/ { if (ENVIRON["UIURL"] != "") { print "external-ui-url: " q ENVIRON["UIURL"] q; next } }
    skip { next }
    { print }
    /^rules:$/ { while ((getline l < g) > 0) print l; while ((getline l < cr) > 0) print l }
    # Режим «за границей»: после локальных адресов всё идёт через VPN, российские списки не применяются
    ab == 1 && /^  - RULE-SET,private-domains,DIRECT$/ { print "  - MATCH,🛡️ VPN"; skip = 1 }' \
    "$DIR/clash-template.yaml" > "$TMP_DIR/clash.yaml"
}
build_clash 1
if [ -s "$TMP_DIR/cgroups.yaml" ] || [ -s "$TMP_DIR/crules.yaml" ] || [ -s "$TMP_DIR/providers.yaml" ]; then
  if [ -x /opt/clash/bin/clash ] && ! /opt/clash/bin/clash -d /opt/clash -f "$TMP_DIR/clash.yaml" -t >"$TMP_DIR/clash-test.log" 2>&1; then
    log "Внимание: ошибка в своих группах/правилах или во второй подписке — применяю без них. Подробности: $TMP_DIR/clash-test.log"
    build_clash 0
  fi
fi

if ! cmp -s "$TMP_DIR/config.json" "$DIR/config.json"; then
  cp "$TMP_DIR/config.json" "$DIR/config.json"
  /etc/init.d/xray-sub enable
  /etc/init.d/xray-sub restart 2>/dev/null
  log "Xray: подписка обновлена"
fi

if [ -d /opt/clash ] && ! cmp -s "$TMP_DIR/clash.yaml" "$CLASH_CONF"; then
  cp "$TMP_DIR/clash.yaml" "$CLASH_CONF"
  /etc/init.d/clash restart 2>/dev/null
  log "SSClash: список серверов обновлён"
fi

if [ "$PLAN_WAS_OFF" = 1 ] && [ ! -f "$PLAN_OFF" ]; then
  /etc/init.d/xray-sub restart 2>/dev/null
  /etc/init.d/clash restart 2>/dev/null
  log "Тариф подтверждён, VPN снова включён"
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
vpn_on() { [ ! -f /etc/xray-sub/plan-off ] && { pidof clash >/dev/null 2>&1 || pidof mihomo >/dev/null 2>&1; }; }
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

case "$1" in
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
        if [ -f /etc/xray-sub/plan-off ]; then echo "VPN сейчас выключен из-за тарифа — защита включится после его продления."
        elif ! vpn_on; then echo "VPN сейчас не запущен: включение отрежет интернет. Сначала запустите VPN (/etc/init.d/clash start)."; exit 1; fi
        touch "$CF/killswitch"; /etc/init.d/connecta-ks enable 2>/dev/null; /usr/bin/connecta-ks.sh apply
        echo "Защита включена: если VPN не работает, устройства остаются без интернета."
        echo "Выключить: connecta killswitch off" ;;
      off)
        rm -f "$CF/killswitch"; /usr/bin/connecta-ks.sh apply; /etc/init.d/connecta-ks disable 2>/dev/null
        echo "Защита выключена." ;;
      ""|status)
        if [ ! -f "$CF/killswitch" ]; then echo "Защита «нет VPN — нет интернета»: выключена. Включить: connecta killswitch on"
        elif nft list table inet connecta_ks >/dev/null 2>&1; then echo "Защита «нет VPN — нет интернета»: включена и действует."
        else echo "Защита включена, но сейчас не действует (VPN выключен по тарифу или правило не загружено): connecta killswitch on"; fi ;;
      *) echo "connecta killswitch on | off"; exit 1 ;;
    esac ;;
  ui)
    case "$2" in
      "")
        cur=$(head -1 "$CF/ui" 2>/dev/null)
        if [ -z "$cur" ]; then echo "Панель управления: zashboard (по умолчанию)"; else echo "Панель управления: $cur"; fi
        echo "Сменить: connecta ui zashboard | metacubexd | yacd | https://ссылка-на-zip" ;;
      zashboard|default) rm -f "$CF/ui"; U=$(ui_url zashboard) ;;
      metacubexd|yacd) U=$(ui_url "$2"); echo "$U" > "$CF/ui" ;;
      http://*|https://*)
        case "$2" in *"'"*|*'"'*|*" "*) echo "В ссылке есть кавычки или пробелы — проверьте её."; exit 1 ;; esac
        U="$2"; echo "$U" > "$CF/ui" ;;
      *) echo "connecta ui zashboard | metacubexd | yacd | https://ссылка-на-zip"; exit 1 ;;
    esac
    if [ -n "$2" ]; then
      rm -rf /opt/clash/ui
      apply
      if vpn_on; then /etc/init.d/clash restart 2>/dev/null; fi
      echo "Панель «$2» загрузится при запуске ядра (нужен интернет, 10–30 секунд). Адрес прежний: http://IP-роутера:9090/ui"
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
    if [ -f /etc/connecta/no-autoupdate ]; then echo "Автообновление: выключено"; else echo "Автообновление: включено (каждую ночь)"; fi ;;
  *)
    echo "connecta add <сайт или IP> — сайт или адрес пойдёт без VPN"
    echo "connecta del <сайт>        — снова через VPN"
    echo "connecta list              — список исключений"
    echo "connecta sub2 <ссылка>     — подключить вторую подписку (другого провайдера)"
    echo "connecta sub2 off          — отключить вторую подписку"
    echo "connecta update            — обновить скрипт с GitHub прямо сейчас"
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

# ---------- 5b2. Защита «нет VPN — нет интернета» (connecta killswitch on) ----------
# Отдельная таблица nft. Когда VPN работает, трафик устройств перехватывается Mihomo (TPROXY) и в
# пересылку роутера не попадает. Если перехват пропал (ядро остановлено/упало) — трафик в интернет блокируется.
put /usr/bin/connecta-ks.sh <<'EOK'
#!/bin/sh
# connecta-ks.sh apply — привести защиту в соответствие с настройками; off — снять
T=connecta_ks
LAN=$(uci -q get network.lan.device); [ -n "$LAN" ] || LAN=br-lan
case "$1" in
  off|stop) nft delete table inet $T 2>/dev/null; exit 0 ;;
esac
# Защита выключена или VPN выключен из-за тарифа (тогда интернет должен идти напрямую) — правила не нужны
if [ ! -f /etc/connecta/killswitch ] || [ -f /etc/xray-sub/plan-off ]; then
  nft delete table inet $T 2>/dev/null; exit 0
fi
nft -f - <<EONFT
add table inet $T
delete table inet $T
table inet $T {
  chain forward {
    type filter hook forward priority -10; policy accept;
    iifname "$LAN" ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 } counter reject
    iifname "$LAN" ip6 daddr != { fc00::/7, fe80::/10, ff00::/8 } counter reject
  }
}
EONFT
EOK
chmod +x /usr/bin/connecta-ks.sh
put /etc/init.d/connecta-ks <<'EOF'
#!/bin/sh /etc/rc.common
START=18
STOP=10
start() { /usr/bin/connecta-ks.sh apply; }
stop() { /usr/bin/connecta-ks.sh off; }
EOF
chmod +x /etc/init.d/connecta-ks
[ -f /etc/connecta/killswitch ] && /etc/init.d/connecta-ks enable 2>/dev/null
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
  /usr/bin/connecta-autoupdate.sh /usr/bin/connecta-ks.sh /etc/init.d/xray-sub /etc/init.d/connecta-ks /opt/clash/config.yaml /etc/crontabs/root 2>/dev/null

ok=0
if sh "$TMP/install.sh" "$SUB_URL" > "$TMP/install.log" 2>&1; then
  if [ -f "$DIR/plan-off" ]; then
    ok=1   # VPN намеренно выключен из-за тарифа — проверять нечего
  else
    sleep 20
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -x socks5h://127.0.0.1:10808 https://www.gstatic.com/generate_204)
    if [ "$code" = 204 ] && { /etc/init.d/clash running 2>/dev/null || pidof clash >/dev/null || pidof mihomo >/dev/null; }; then
      ok=1
    fi
  fi
fi

if [ "$ok" = 1 ]; then
  rm -f "$DIR/skip-version"
  log "Обновлено до версии $REMOTE"
else
  log "Версия $REMOTE не прошла проверку — откатываю. Лог: $TMP/install.log"
  tar -xzf "$TMP/backup.tgz" -C /
  echo "$REMOTE" > "$DIR/skip-version"
  /etc/init.d/cron restart 2>/dev/null
  /etc/init.d/xray-sub restart 2>/dev/null
  /etc/init.d/clash restart 2>/dev/null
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

start_service() {
	[ -f /etc/xray-sub/config.json ] || return 0
	[ -f /etc/xray-sub/plan-off ] && return 0
	procd_open_instance
	procd_set_param command /usr/bin/xray run -c /etc/xray-sub/config.json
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
/etc/init.d/xray-sub enable

# ---------- 7. Расписание: подписка (по умолчанию каждые 6 часов) и обновление скрипта ----------
# Если расписание уже есть (в т.ч. изменённое пользователем) — не трогаем его
touch /etc/crontabs/root
sed -i '/connecta-guard/d' /etc/crontabs/root; rm -f /usr/bin/connecta-guard.sh
grep -q 'xray-sub-update.sh' /etc/crontabs/root || \
  echo "0 */6 * * * /usr/bin/xray-sub-update.sh >/dev/null 2>&1" >> /etc/crontabs/root
# Проверка обновлений скрипта — каждую ночь в 4:xx
grep -q 'connecta-autoupdate' /etc/crontabs/root || \
  echo "$(awk 'BEGIN{srand(); print int(rand()*60)}') 4 * * * /usr/bin/connecta-autoupdate.sh >/dev/null 2>&1" >> /etc/crontabs/root
# Защита «нет VPN — нет интернета»: раз в 5 минут проверяем, что правило на месте (если защита включена)
grep -q 'connecta-ks' /etc/crontabs/root || \
  echo "*/5 * * * * /usr/bin/connecta-ks.sh apply >/dev/null 2>&1" >> /etc/crontabs/root
/etc/init.d/cron enable 2>/dev/null || true
/etc/init.d/cron restart 2>/dev/null || true

# ---------- 8. Первый запуск ----------
say "Загружаю подписку..."
set +e
/usr/bin/xray-sub-update.sh || die "Подписка не загрузилась. Проверьте ссылку и запустите /usr/bin/xray-sub-update.sh ещё раз."
echo "$VERSION" > "$DIR/version"
/usr/bin/connecta-ks.sh apply 2>/dev/null
if [ -f "$DIR/plan-off" ]; then
  say "VPN не включён: $(cat "$DIR/plan-off"). Оформите тариф «Роутеры»: $PLAN_URL"
  say "Когда тариф появится, VPN включится сам при ближайшем обновлении подписки (connecta plan)."
  return 0
fi
/etc/init.d/clash enable 2>/dev/null
/etc/init.d/clash start 2>/dev/null
sleep 5
if ! pidof clash >/dev/null 2>&1 && ! pidof mihomo >/dev/null 2>&1; then
  say "ВНИМАНИЕ: ядро Mihomo (SSClash) не запустилось. Причина:"
  /opt/clash/bin/clash -d /opt/clash -t 2>&1 | tail -8
  logread 2>/dev/null | grep -iE "clash|mihomo" | tail -8
  say "Пришлите этот вывод в поддержку. Свободная память: $(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo) МБ"
fi
# Снимаем ручные закрепления в автогруппах (замочки), если они остались с прошлых версий
( sleep 8; /usr/bin/connecta unlock >/dev/null 2>&1 ) &

sleep 3
IP=$(curl -s --max-time 10 -x socks5h://127.0.0.1:10808 https://ifconfig.me)
if [ -n "$IP" ]; then
  say "Всё работает. IP через VPN: $IP"
else
  say "Xray запущен, но проверка IP не прошла. Посмотрите: logread | grep xray"
fi
LANIP=$(uci -q get network.lan.ipaddr | cut -d/ -f1)
say "Панель управления: http://${LANIP:-IP-роутера}:9090/ui"
say "Сайт без VPN: connecta add сайт.ru   (список: connecta list)"
say "Все команды: connecta  (за границей: connecta abroad on, пароль на панель: connecta password, защита: connecta killswitch on)"
say "Версия $VERSION, автообновление включено (connecta version)"
[ "$PLAN_CHECK" = 1 ] && say "Статус тарифа: connecta plan"

}

main
