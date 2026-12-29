#!/bin/sh
# Диагностика установленных профилей ConnectaRouter. Настройки не изменяются.
# Только локальный SOCKS и HTTPS 204. Не печатаем адреса серверов и названия профилей.
export LC_ALL=C
for tool in jq curl ubus; do
  command -v "$tool" >/dev/null || { echo "Не найден $tool"; exit 1; }
done
echo "ConnectaRouter: $(head -1 /etc/xray-sub/version 2>/dev/null | tr -cd '0-9')"
XRAY=/usr/bin/xray
GL=0
[ ! -r /etc/xray-sub/platform ] || . /etc/xray-sub/platform
"$XRAY" version 2>/dev/null | awk 'NR==1 {print "Xray:",$2}'
if nft list table inet connecta_pause >/dev/null 2>&1; then
  echo "VPN на паузе. Проверка профилей пропущена."
  exit 0
fi
if [ "$GL" = 1 ]; then
  nft list chain inet connecta_guard gl_mark 2>/dev/null | grep 'counter'
  nft list chain inet clash connecta_gl 2>/dev/null | grep 'counter' ||
    nft list chain inet clash flint_lan 2>/dev/null | grep 'counter' || echo "Не найдено правило GL.iNet."
fi
awk '/MemAvailable:/ {print "RAM available:",int($2/1024),"MiB"}' /proc/meminfo
net=wan
if [ -s /etc/connecta/wan ]; then net=$(head -1 /etc/connecta/wan); fi
ubus call "network.interface.$net" status 2>/dev/null |
  jq -r '"WAN: " + (.l3_device // "?") + (if .up then " up" else " down" end)'
cfg=$(ubus call service list '{"name":"xray-sub"}' 2>/dev/null |
  jq -r '.["xray-sub"].instances[]? | select(.running) | .command[-1]' | head -1)
case "$cfg" in
  /etc/xray-sub/config.json|/var/run/connecta-xray.json) ;;
  *) echo "Активная служба Xray ConnectaRouter не найдена."; exit 1 ;;
esac
[ -r "$cfg" ] || { echo "Конфигурация недоступна"; exit 1; }
jq -r '
  [.outbounds[] | select(.protocol!="freedom" and .protocol!="blackhole" and .protocol!="dns" and .protocol!="loopback")] as $ob
  | "Выходов: \($ob|length), с меткой 2: \([$ob[]|select(.streamSettings.sockopt.mark==2)]|length), с привязкой к интерфейсу: \([$ob[]|select(.streamSettings.sockopt.interface)]|length)",
    "Observatory: " + (if .observatory then
      (if .observatory.enableConcurrency then "параллельно" else "по очереди" end)
      else "выкл." end) + (if .burstObservatory then ", Burst включён" else "" end)' "$cfg" || exit 1
echo "Тест профилей по очереди, до 12 секунд на профиль. Для остановки нажмите Ctrl+C."
jq -r '
  . as $c | .inbounds[] | select(.protocol=="socks" and .listen=="127.0.0.1")
  | ("c"+(.tag|ltrimstr("in-"))+"-") as $prefix
  | [.port, any($c.outbounds[]; ((.tag // "")|startswith($prefix))
      and .protocol!="freedom" and .protocol!="blackhole" and .protocol!="dns" and .protocol!="loopback")] | @tsv' "$cfg" |
{
  total=0; ok=0; slow=0; unavailable=0
  while read -r port usable; do
    total=$((total+1))
    printf '%s — ' "$port"
    if [ "$usable" != true ]; then
      echo "нет VPN-выходов"; unavailable=$((unavailable+1)); continue
    fi
    result=$(curl -q -s --noproxy '' --max-time 12 -o /dev/null -w '%{http_code} %{time_total}' \
      -x "socks5h://127.0.0.1:$port" https://www.gstatic.com/generate_204 </dev/null)
    rc=$?
    case "$rc:$result" in
      "0:204 "*) echo "HTTP 204, ${result#* } с"; ok=$((ok+1)) ;;
      28:*) echo "тайм-аут"; slow=$((slow+1)) ;;
      *) echo "ошибка curl $rc, HTTP ${result%% *}" ;;
    esac
  done
  echo "Всего $total, HTTP 204 — $ok, тайм-аутов — $slow, без VPN-выходов — $unavailable, прочих ошибок — $((total-ok-slow-unavailable))."
  [ "$total" -gt 0 ]
}
