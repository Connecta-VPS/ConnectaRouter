#!/bin/sh
# Проверка профилей 2603 без замены рабочих служб.
# Установка не выполняется. Данные подписки не покидают роутер.
umask 077
export LC_ALL=C XRAY_LOCATION_ASSET=/usr/share/xray-sub GOMEMLIMIT=60MiB
XRAY=/usr/bin/xray
[ ! -r /etc/xray-sub/platform ] || . /etc/xray-sub/platform
raw=/tmp/xray-sub/raw
cfg=$(ubus call service list '{"name":"xray-sub"}' 2>/dev/null |
  jq -r '.["xray-sub"].instances[]? | select(.running) | .command[-1]' | head -1)
case "$cfg" in /etc/xray-sub/config.json|/var/run/connecta-xray.json) ;; *) echo "Xray не запущен"; exit 1 ;; esac
mem=$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)
[ "${mem:-0}" -ge 120 ] || { echo "Для временной копии Xray мало памяти"; exit 1; }
work=$(mktemp -d /tmp/connecta-trial.XXXXXX) || exit 1
pid=
cleanup() {
  if [ -n "$pid" ]; then kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fi
  rm -f "$work/raw" "$work/bound.json" "$work/config.json" "$work/ports"
  rmdir "$work" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' HUP TERM INT
base=$((28500 + ($$ % 200)*32))
echo "ConnectaRouter 2603. Сравнение профилей и WAN без смены системного DNS и правил LAN."
[ -s "$raw" ] || { echo "Нет исходного JSON. Повторите после обновления подписки."; exit 1; }
log() { echo "$*"; }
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
dev=$(wan_device "$(wan_network)") || { echo "Не удалось определить устройство WAN"; exit 1; }
TMP_DIR=$work BASE_PORT=$base MARK=2
cp "$raw" "$work/raw" || exit 1
jq -e --slurpfile running "$cfg" '
  (if type=="array" then . else [.] end) | length==($running[0].inbounds|length)
' "$work/raw" >/dev/null || { echo "Число профилей изменилось. Ничего не изменено."; exit 1; }
prepare() {
  build_xray "$1"
  wan_config "$dev" "$work/config.json" > "$work/bound.json" &&
  jq '.inbounds |= map(select(.protocol=="socks" and .listen=="127.0.0.1")) | .inbounds |= .[:32]' \
    "$work/bound.json" > "$work/config.json" &&
  "$XRAY" run -test -c "$work/config.json" >/dev/null 2>&1
}
prepare 0 || prepare 1 || { echo "Конфигурация теста не принята Xray."; exit 1; }
jq -r --argjson base "$base" '. as $c | .inbounds[] | .tag as $in
  | ("c"+($in|ltrimstr("in-"))+"-") as $p
  | [$c.outbounds[] | select(.protocol=="loopback" and (.tag|startswith("loop-"+$p))) | .settings.inboundTag] as $returns
  | [$c.routing.rules[] | select(.outboundTag!="connecta-block") |
      select(any(.inboundTag[]?; . as $t | $returns|index($t)!=null))] as $restored
  | [.port-$base+10808,.port,($restored|length)] | @tsv' "$work/config.json" > "$work/ports" || exit 1
"$XRAY" run -c "$work/config.json" </dev/null >/dev/null 2>&1 &
pid=$!
echo "Жду первых проверок Burst (12 секунд). Для остановки нажмите Ctrl+C."
sleep 12
probe() {
  code=$(curl -q -s --noproxy '' --max-time 10 -o /dev/null -w '%{http_code}' \
    -x "socks5h://127.0.0.1:$1" https://www.gstatic.com/generate_204 </dev/null)
  rc=$?
  case "$rc" in 0) echo "$code" ;; 28) echo TIME ;; *) echo "E$rc" ;; esac
}
total=0; old=0; new=0; gain=0; loss=0
while read -r p q mode; do
  kill -0 "$pid" 2>/dev/null || { echo "Тестовая копия Xray не запущена."; exit 1; }
  a=$(probe "$p"); b=$(probe "$q")
  kill -0 "$pid" 2>/dev/null || { echo "Копия остановлена, тест не завершён."; exit 1; }
  total=$((total+1))
  [ "$a" != 204 ] || old=$((old+1))
  [ "$b" != 204 ] || new=$((new+1))
  if [ "$mode" -gt 0 ]; then
    if [ "$a" != 204 ] && [ "$b" = 204 ]; then gain=$((gain+1)); fi
    if [ "$a" = 204 ] && [ "$b" != 204 ]; then loss=$((loss+1)); fi
  fi
  echo "$p правил_возврата=$mode текущий=$a тест=$b"
done < "$work/ports"
echo "HTTP 204 из $total профилей: сейчас $old, тест $new."
echo "Среди профилей с восстановленными правилами: улучшений $gain, ухудшений $loss."
