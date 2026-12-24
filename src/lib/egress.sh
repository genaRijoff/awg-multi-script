# Адрес выхода: клиенты подключаются к одному адресу сервера, а в интернет
# выходят с другого. Сайты и приложения видят второй адрес, основной — нигде.
#
# Как устроено:
#   - SNAT на второй адрес для подсетей клиентов (awg0 и WG + обфускатор) стоит
#     раньше MASQUERADE сервера. Своё — обновления, бот, SSH, туннели — сервер
#     по-прежнему шлёт с основного;
#   - у второго адреса свой шлюз — ещё и своя таблица маршрутов (EGRESS_TABLE)
#     с правилами ip rule: после туннелей, а для «РФ напрямую» — раньше его
#     правила. Клиенты в WARP, Xray и exit-нодах идут туда же, куда шли;
#   - соединение клиента, которое уже идёт с основного адреса (открыто до
#     включения или пока правил не было), обрывается — откроется со второго;
#   - на второй адрес снаружи не войти: ни пинга, ни портов. Иначе сканер по
#     одинаковым службам связал бы его с основным. Выключается отдельно;
#   - адрес пропал с сервера — клиенты, которые шли с него, остановлены
#     (отказ «запрещено»), а не ушли с основного. Вернулся — работают снова;
#   - «РФ-сайты напрямую» внутри Xray — соединения самого сервера: их прямому
#     выходу адрес задаёт sendThrough. Адреса нет — соединения нет.
#
# Служба ставит правила при загрузке — до awg0, таймер раз в минуту проверяет
# адрес и правила. Только IPv4: с IPv6 в туннеле сайты видели бы IPv6 сервера.

_egress_get() { sed -n "s/^$1=//p" "$EGRESS_CONF" 2>/dev/null | tail -1; }

_egress_set() {  # КЛЮЧ ЗНАЧЕНИЕ [КЛЮЧ ЗНАЧЕНИЕ]... — одной записью
  local re="" kvs=""
  mkdir -p "$EGRESS_DIR" && chmod 700 "$EGRESS_DIR"
  while (( $# > 1 )); do
    re+="${re:+|}$1"; kvs+="$1=${2//[$'\n\r']/ }"$'\n'
    shift 2
  done
  { grep -vE "^($re)=" "$EGRESS_CONF" 2>/dev/null; printf '%s' "$kvs"; } | write_file "$EGRESS_CONF" 600
}

_egress_log() { mkdir -p "$(dirname "$EGRESS_LOG")"; echo "[$(date '+%F %T')] $*" >> "$EGRESS_LOG"; }

egress_on() { [[ "$(_egress_get ON)" == 1 ]]; }
# Второй адрес, пока включено; выключено — пусто
egress_addr() { if egress_on; then _egress_get ADDR; fi; }
# Адрес пропал с сервера: клиенты остановлены
egress_lost() { egress_on && [[ -n "$(_egress_get LOST)" ]]; }

# Подсети клиентов: awg0 и WG + обфускатор
_egress_nets() {
  local n
  for n in "$(server_net 2>/dev/null)" "$(sed -n 's/^NET=//p' "$WGOBF_STATE" 2>/dev/null | head -1)"; do
    if valid_cidr "$n"; then echo "$n"; fi
  done
}

# Устройство, на котором сейчас стоит адрес. Нет его — ошибка
_egress_dev() {  # адрес
  ip -4 -o addr show 2>/dev/null \
    | awk -v a="$1" '{split($4, p, "/"); if (p[1] == a && !d) d = $2} END {if (!d) exit 1; print d}'
}

# ── Правила ───────────────────────────────────────────────
# Нужные правила iptables таблицы: «ЦЕПОЧКА правило» построчно. SNAT — на обоих
# устройствах (аплинк и устройство адреса): слетят правила маршрутов — клиенты
# не выйдут с основного адреса, а упрутся в чужой шлюз.
_egress_fw_want() {  # nat|mangle адрес устройства...
  local t="$1" addr="$2" net dev tag="-m comment --comment $EGRESS_TAG"
  shift 2
  while read -r net; do
    for dev in "$@"; do
      if [[ "$t" == nat ]]; then echo "POSTROUTING -s $net -o $dev $tag -j SNAT --to-source $addr"
      else echo "FORWARD -s $net -o $dev -m conntrack --ctstate ESTABLISHED,RELATED --ctdir ORIGINAL ! --ctrepldst $addr $tag -j DROP"; fi
    done
  done < <(_egress_nets)
  # Вход на второй адрес: только ответы на свои соединения
  if [[ "$t" == mangle && "$(_egress_get CLOSE)" != 0 ]]; then
    echo "PREROUTING -d $addr ! -i lo -m conntrack ! --ctstate ESTABLISHED,RELATED $tag -j DROP"
  fi
}

# Свои правила таблицы, как их печатает iptables-save
_egress_fw_ours() { iptables-save -t "$1" 2>/dev/null | grep -E -- "^-A .*--comment \"?$EGRESS_TAG\"?( |\$)" || true; }

# Заменить свои правила одной операцией: между снятием старых и установкой
# новых клиент не успеет уйти с основного адреса. Без аргументов — снять.
_egress_fw_sync() {  # [адрес устройства...]
  local t
  for t in nat mangle; do
    { echo "*$t"
      _egress_fw_ours "$t" | sed 's/^-A /-D /'
      if (( $# )); then _egress_fw_want "$t" "$@" | sed -E 's/^([A-Z]+) /-I \1 1 /'; fi
      echo COMMIT
    } | iptables-restore -n 2>/dev/null || return 1
  done
}

# Правила iptables на месте: все нужные, лишних нет, и ни один чужой NAT тех же
# клиентов не стоит раньше SNAT
_egress_fw_ok() {  # адрес устройства...
  local t r rule want
  for t in nat mangle; do
    want=$(_egress_fw_want "$t" "$@")
    [[ "$(grep -c . <<< "$want")" == "$(_egress_fw_ours "$t" | grep -c .)" ]] || return 1
    while read -r r; do
      [[ -n "$r" ]] || continue
      read -ra rule <<< "$r"
      iptables -t "$t" -C "${rule[@]}" 2>/dev/null || return 1
    done <<< "$want"
  done
  _egress_nat_first
}

# Ни одно MASQUERADE/SNAT, под которое попал бы клиент, не стоит раньше нашего
# SNAT: сработало бы оно, и сайт увидел бы основной адрес
_egress_nat_first() {
  local nets
  nets=$(_egress_nets | tr '\n' ' ')
  iptables-save -t nat 2>/dev/null | awk -v tag="$EGRESS_TAG" -v nets=" $nets" -v own="$OWN_IFACES" '
    /^-A POSTROUTING / {
      if ($0 ~ "--comment \"?" tag "\"?( |$)") {seen = 1; next}
      if (seen || $0 !~ /-j (MASQUERADE|SNAT|NETMAP)/) next
      s = o = ""
      for (i = 1; i < NF; i++) {
        if ($i == "-s" && $(i - 1) != "!") s = $(i + 1)
        if ($i == "-o" && $(i - 1) != "!") o = $(i + 1)
        if ($i == "-d" && $(i - 1) != "!") next                  # каскад: только к его серверу
      }
      if (s != "" && !index(nets, " " s " ")) next
      if (o != "" && (index(own, " " o " ") || o ~ /^awg-exit-/)) next
      bad = 1
    }
    END {exit bad}'
}

# Нужные правила ip rule. gw — у адреса свой шлюз, stop — адреса нет: клиентам
# отказ, main — адрес за тем же шлюзом: маршруты обычные, правил не нужно.
_egress_ip_want() {  # gw|stop|main адрес
  local net act="lookup $EGRESS_TABLE"
  [[ "$1" == main ]] && return 0
  [[ "$1" == stop ]] && act=prohibit
  while read -r net; do
    echo "$EGRESS_PRIO_RU from $net fwmark $RUDIRECT_MARK $act"
    echo "$EGRESS_PRIO_LAN from $net lookup main suppress_prefixlength 0"
    echo "$EGRESS_PRIO from $net $act"
  done < <(_egress_nets)
  [[ "$1" == stop ]] || echo "$EGRESS_PRIO_SELF from $2 $act"
}

# Свои правила ip rule сейчас, в том же виде
_egress_ip_have() {
  ip rule show 2>/dev/null | awk -v t="$EGRESS_TABLE" -v m="$RUDIRECT_MARK" \
    -v ru="$EGRESS_PRIO_RU" -v lan="$EGRESS_PRIO_LAN" -v self="$EGRESS_PRIO_SELF" -v all="$EGRESS_PRIO" '
    {
      p = $1; sub(/:$/, "", p); $1 = p; $0 = $0; $1 = $1
      if ($2 != "from" || $3 == "all") next
      ours = (p == ru && index($0, " fwmark " m " ")) || p == self || p == all
      if (ours && ($0 ~ (" lookup " t "$") || $0 ~ / prohibit$/)) print
      else if (p == lan && $0 ~ / lookup main suppress_prefixlength 0$/) print
    }'
}

# Новые правила — раньше, чем снимаются прежние: без единого клиент ушёл бы по main
_egress_ip_sync() {  # gw|stop|main адрес | down
  local want="" have line prio spec rc=0
  [[ "$1" == down ]] || want=$(_egress_ip_want "$@")
  have=$(_egress_ip_have)
  while read -r prio spec; do
    [[ -n "$prio" ]] || continue
    grep -qxF -- "$prio $spec" <<< "$have" && continue
    # shellcheck disable=SC2086  # правило — словами
    ip rule add $spec priority "$prio" 2>/dev/null || rc=1
  done <<< "$want"
  while read -r line; do
    [[ -n "$line" ]] || continue
    grep -qxF -- "$line" <<< "$want" && continue
    read -r prio spec <<< "$line"
    # shellcheck disable=SC2086
    ip rule del $spec priority "$prio" 2>/dev/null || true
  done <<< "$have"
  return "$rc"
}

_egress_ip_ok() { [[ "$(_egress_ip_want "$@" | sort)" == "$(_egress_ip_have | sort)" ]]; }

# Таблица адреса со своим шлюзом. Под маршрутом — «недоступно»: интерфейс упал,
# маршрут ушёл — клиенты стоят, а не уходят по main с основного адреса
_egress_table_up() {  # устройство шлюз
  ip route replace unreachable default metric 4096 table "$EGRESS_TABLE" 2>/dev/null || return 1
  ip route replace default via "$2" dev "$1" onlink table "$EGRESS_TABLE" 2>/dev/null
}
_egress_table_ok() {  # устройство шлюз
  local r
  r=$(ip -4 route show table "$EGRESS_TABLE" 2>/dev/null)
  [[ "$r" == *"default via $2 dev $1 "* && "$r" == *"unreachable default"* ]]
}

# Строгий rp_filter на своём устройстве адреса отбросил бы ответы «РФ напрямую»
# клиентам в туннеле: обратный путь ядро ищет без метки, и он ведёт в туннель
_egress_rpf() {  # устройство
  local a d
  a=$(cat "$RUDIRECT_RPF/all/rp_filter" 2>/dev/null) || a=0
  d=$(cat "$RUDIRECT_RPF/$1/rp_filter" 2>/dev/null) || return 0
  (( (a > d ? a : d) == 1 )) || return 0
  echo 2 > "$RUDIRECT_RPF/$1/rp_filter" 2>/dev/null \
    && _egress_log "rp_filter на $1: строгий → мягкий (иначе ответы «РФ напрямую» отбрасываются)"
  return 0
}

# Что должно быть сейчас → EGRESS_MODE (gw|stop|main), EGRESS_NOW (адрес),
# EGRESS_DEVS (устройства для SNAT), EGRESS_AT (где стоит адрес)
EGRESS_MODE="" EGRESS_NOW="" EGRESS_AT="" EGRESS_DEVS=()
_egress_plan() {
  local up gw
  EGRESS_NOW=$(_egress_get ADDR); gw=$(_egress_get GW)
  valid_ip "$EGRESS_NOW" || return 1
  up=$(uplink_iface) || up=$(_egress_get UPLINK)
  if EGRESS_AT=$(_egress_dev "$EGRESS_NOW"); then
    EGRESS_MODE=main; [[ -n "$gw" ]] && EGRESS_MODE=gw
  else
    EGRESS_MODE=stop; EGRESS_AT=$(_egress_get DEV)
  fi
  EGRESS_DEVS=()
  [[ -n "$up" ]] && EGRESS_DEVS=("$up")
  [[ -n "$EGRESS_AT" && "$EGRESS_AT" != lo && "$EGRESS_AT" != "$up" ]] && EGRESS_DEVS+=("$EGRESS_AT")
  (( ${#EGRESS_DEVS[@]} ))
}

# Всё на месте: iptables, ip rule, таблица. 1 — нет
egress_rules_ok() {
  _egress_plan || return 1
  _egress_fw_ok "$EGRESS_NOW" "${EGRESS_DEVS[@]}" || return 1
  _egress_ip_ok "$EGRESS_MODE" "$EGRESS_NOW" || return 1
  if [[ "$EGRESS_MODE" == gw ]]; then _egress_table_ok "$EGRESS_AT" "$(_egress_get GW)"; fi
}

_egress_apply() {
  local rc=0 gw
  _egress_plan || { _egress_log "нечего применять: не задан адрес или не найден внешний интерфейс"; return 3; }
  gw=$(_egress_get GW)
  if [[ "$EGRESS_MODE" == gw ]]; then
    # Нет маршрута через свой шлюз — клиентам отказ, а не путь с основного адреса
    _egress_table_up "$EGRESS_AT" "$gw" || { _egress_log "маршрут через $gw ($EGRESS_AT) не встал"; rc=5; }
    _egress_rpf "$EGRESS_AT"
  fi
  _egress_ip_sync "$EGRESS_MODE" "$EGRESS_NOW" || { _egress_log "ip rule: правило не поставилось"; rc=5; }
  _egress_fw_sync "$EGRESS_NOW" "${EGRESS_DEVS[@]}" || { _egress_log "iptables: правила не поставились"; rc=5; }
  [[ "$EGRESS_MODE" == gw ]] || ip route flush table "$EGRESS_TABLE" 2>/dev/null || true
  ip route flush cache 2>/dev/null || true
  # Помним, где стоит адрес и куда выходит сервер: понадобится, когда их не будет видно
  if [[ "$EGRESS_MODE" != stop && "$EGRESS_AT" != "$(_egress_get DEV)" ]]; then _egress_set DEV "$EGRESS_AT"; fi
  if [[ "${EGRESS_DEVS[0]}" != "$(_egress_get UPLINK)" ]] && uplink_iface >/dev/null; then _egress_set UPLINK "${EGRESS_DEVS[0]}"; fi
  return "$rc"
}

egress_down() {
  _egress_ip_sync down
  _egress_fw_sync || true
  ip route flush table "$EGRESS_TABLE" 2>/dev/null || true
  ip route flush cache 2>/dev/null || true
  return 0
}

# Адрес пропал или вернулся — запомнить (это читают бот и панель) и записать
_egress_mark() {
  local was
  was=$(_egress_get LOST)
  if [[ "$EGRESS_MODE" == stop && -z "$was" ]]; then
    _egress_set LOST "$(date +%s)"
    _egress_log "адреса $EGRESS_NOW на сервере нет — клиенты, которые шли с него, остановлены"
  elif [[ "$EGRESS_MODE" != stop && -n "$was" ]]; then
    _egress_set LOST ""
    _egress_log "адрес $EGRESS_NOW вернулся — клиенты снова выходят с него"
  fi
}

# Точка входа службы и таймера (и awg2): apply | heal | off.
egress_run() {
  local mode="${1:-heal}" rc=0
  EGRESS_MODE="" EGRESS_NOW="" EGRESS_AT="" EGRESS_DEVS=()
  mkdir -p "$EGRESS_DIR" && chmod 700 "$EGRESS_DIR"
  exec 9>"$EGRESS_DIR/.lock"
  flock -w 60 9 || { _egress_log "$mode: занято другой операцией"; return 75; }
  if [[ "$mode" == off || "$(_egress_get ON)" != 1 ]]; then
    egress_down
    return 0
  fi
  case "$mode" in
    apply)
      _egress_apply || rc=$?
      if (( rc != 3 )); then _egress_mark; _egress_log "применено: выход с $EGRESS_NOW ($EGRESS_MODE, ${EGRESS_DEVS[*]})"; fi ;;
    heal)
      touch "$EGRESS_DIR/heal"
      if ! egress_rules_ok; then
        # Адрес пропал или вернулся — об этом своя запись; иначе правила сбили
        if [[ "$EGRESS_MODE" == stop && -n "$(_egress_get LOST)" ]] || [[ "$EGRESS_MODE" != stop && -z "$(_egress_get LOST)" ]]; then
          _egress_log "правила сбиты — ставлю заново"
        fi
        _egress_apply || rc=$?
      fi
      if (( rc != 3 )); then _egress_mark; fi ;;
    *) echo "использование: ${0##*/} apply|heal|off" >&2; return 2 ;;
  esac
  return "$rc"
}

# ── Выбор адреса и проверка ───────────────────────────────
# Адреса сервера, с которых можно выходить: «адрес/маска устройство». Туннели,
# Docker и прочие внутренние интерфейсы — нет; частные — только если и основной
# адрес частный (сервер за NAT хостера: наружу у каждого свой внешний)
_egress_addrs() {
  local cidr dev main
  main=$(_egress_main)
  while read -r dev cidr; do
    [[ "$cidr" == */* ]] || cidr+=/32
    [[ "$OWN_IFACES" == *" $dev "* || "$dev" =~ ^(awg-exit-|docker|br-|veth|virbr|lxc|lxd|cni|flannel|wg|awg|tun|tap|tailscale|zt) ]] && continue
    valid_ip "${cidr%/*}" || continue
    if ip_is_private "${cidr%/*}" && ! ip_is_private "$main"; then continue; fi
    echo "$cidr $dev"
  done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}')
}

# Основной адрес: с него выходит сам сервер, а без «Адреса выхода» — и клиенты
_egress_main() {
  local dev
  dev=$(uplink_iface) || return 0
  uplink_addr "$dev"
}

# С каким адресом нас видно снаружи, если идти с этого. Пусто — не выйти
_egress_ask() {  # адрес [секунд на сервис]
  local svc ip
  for svc in $EGRESS_SVC; do
    ip=$(curl -4 -fsS --max-time "${2:-6}" --interface "$1" "$svc" 2>/dev/null | tr -d '[:space:]')
    valid_ip "$ip" && { echo "$ip"; return 0; }
  done
  return 1
}

# Куда уходит трафик с этого адреса (без адреса — сервера): «шлюз устройство»
_egress_hop() {  # [адрес]
  ip -4 route get 1.1.1.1 ${1:+from "$1"} 2>/dev/null \
    | awk 'NR == 1 {for (i = 1; i < NF; i++) {if ($i == "via") g = $(i + 1); if ($i == "dev") d = $(i + 1)}; print g, d}'
}

# То же через шлюз: своя таблица и правило на время пробы, клиентов не касается
_egress_ask_gw() {  # адрес устройство шлюз
  local seen rc=0
  _egress_tmp_clear "$1"
  if ip route replace default via "$3" dev "$2" onlink table "$EGRESS_TMP_TABLE" 2>/dev/null \
     && ip rule add from "$1" lookup "$EGRESS_TMP_TABLE" priority "$EGRESS_PRIO_TMP" 2>/dev/null; then
    seen=$(_egress_ask "$1" 5) || rc=1
  else rc=1; fi
  _egress_tmp_clear "$1"
  [[ -n "${seen:-}" ]] && echo "$seen"
  return "$rc"
}
_egress_tmp_clear() {
  ip rule del from "$1" lookup "$EGRESS_TMP_TABLE" priority "$EGRESS_PRIO_TMP" 2>/dev/null || true
  ip route flush table "$EGRESS_TMP_TABLE" 2>/dev/null || true
  ip route flush cache 2>/dev/null || true
}

# Какие шлюзы пробовать адресу: маршруты по умолчанию его устройства (в любой
# таблице), затем первый и последний адрес его сети. Шлюз сервера уже пробовали
_egress_gws() {  # адрес/маска устройство
  local ip="${1%/*}" m="${1#*/}" a b c d n lo hi main
  main=$(ip -4 route show default 2>/dev/null | awk -v d="$2" '{g = v = ""; for (i = 1; i < NF; i++) {if ($i == "via") g = $(i + 1); if ($i == "dev") v = $(i + 1)}
         if (g != "" && !f) {f = 1; if (v == d) print g}}')
  {
    ip -4 route show table all default dev "$2" 2>/dev/null \
      | awk '{for (i = 1; i < NF; i++) if ($i == "via") print $(i + 1)}'
    if (( 10#$m >= 8 && 10#$m <= 30 )); then
      IFS=. read -r a b c d <<< "$ip"
      n=$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
      lo=$(( n & ((0xFFFFFFFF << (32 - 10#$m)) & 0xFFFFFFFF) )); hi=$(( lo + (1 << (32 - 10#$m)) - 1 ))
      for n in $(( lo + 1 )) $(( hi - 1 )); do echo "$(( n >> 24 & 255 )).$(( n >> 16 & 255 )).$(( n >> 8 & 255 )).$(( n & 255 ))"; done
    fi
  } | awk -v self="$ip" -v main="$main" '$1 != self && $1 != main && !seen[$1]++' | head -5
}

# Как выйти с адреса: сперва обычным маршрутом, затем через его шлюз.
# → EGRESS_GW (пусто — шлюз сервера), EGRESS_SEEN. 1 — не выйти никак
EGRESS_GW="" EGRESS_SEEN=""
_egress_path() {  # адрес/маска устройство [шлюз]
  local gw
  EGRESS_GW="" EGRESS_SEEN=""
  if [[ -z "${3:-}" ]]; then
    info "Проверяю выход с ${1%/*}..."
    # Свой путь адреса — наш или правило «from адрес», которое уже есть на сервере
    # (netplan, хостер), — клиентов не касается: у них адрес меняется после выбора
    # маршрута. Проба прошла бы, а клиенты ушли бы в чужой шлюз
    if [[ "$(_egress_hop "${1%/*}")" == "$(_egress_hop)" ]] && EGRESS_SEEN=$(_egress_ask "${1%/*}"); then return 0; fi
  fi
  for gw in ${3:-$(_egress_gws "$1" "$2")}; do
    info "Пробую выход через шлюз $gw..."
    if EGRESS_SEEN=$(_egress_ask_gw "${1%/*}" "$2" "$gw"); then EGRESS_GW="$gw"; return 0; fi
  done
  EGRESS_SEEN=""
  return 1
}

# Имя ведёт на этот адрес (или само — он)
_egress_names() {  # адрес имя
  [[ -n "$2" ]] || return 1
  [[ "$2" == "$1" ]] && return 0
  valid_domain "$2" || return 1
  grep -qxF -- "$1" <<< "$(getent ahostsv4 "$2" 2>/dev/null | awk '{print $1}')"
}

# Чем адрес занят на вход — строками. Закрыть вход при этом нельзя: пропали бы
# SSH владельца, панель или связь клиентов
_egress_in_use() {  # адрес
  local a="$1" port proc h n
  read -r _ _ h _ <<< "${SSH_CONNECTION:-}"
  # Только вошедшие: сканеры стучатся в SSH любого адреса постоянно
  if [[ "${h#::ffff:}" == "$a" ]] || grep -qxF -- "$a" <<< "$(_antiscan_ssh_conns local | sed 's/^::ffff://')"; then
    echo "к нему подключён твой SSH"
  fi
  # Служба, настроенная именно на этот адрес (DNS-сервер сам садится на каждый)
  while read -r port proc; do
    [[ -n "$port" ]] && echo "на нём работает служба: порт $port${proc:+ ($proc)}"
  done < <(ss -Hltnp 2>/dev/null | awk -v me="$a" '{
    l = $4; gsub(/[][]/, "", l); sub(/^::ffff:/, "", l); sub(/%[^:]*/, "", l)
    n = split(l, p, ":"); if (p[n] == 53 || substr(l, 1, length(l) - length(p[n]) - 1) != me) next
    s = ""; if (match($0, /"[^"]+"/)) s = substr($0, RSTART + 1, RLENGTH - 2)
    print p[n], s }' | sort -u)
  # Панель или Mini App, из которых включают прямо сейчас
  h=$(_antiscan_client_ip)
  if [[ -n "$h" ]] && ss -Htn state established 2>/dev/null | awk -v me="$a" -v peer="$h" '
       {l = $3; r = $4; gsub(/[][]/, "", l); gsub(/[][]/, "", r); gsub(/::ffff:/, "", l); gsub(/::ffff:/, "", r)
        sub(/:[0-9]+$/, "", l); sub(/:[0-9]+$/, "", r)
        if (l == me && tolower(r) == peer) f = 1} END {exit !f}'; then
    echo "через него открыта панель, в которой ты сейчас"
  fi
  h=$(endpoint_domain)
  if [[ -n "$h" ]] && _egress_names "$a" "$h"; then echo "Endpoint клиентов ($h) ведёт на него"; fi
  if [[ "$(wgobf_get ENDPOINT 2>/dev/null)" == "$a" ]]; then echo "к нему подключаются клиенты WG + обфускатора"; fi
  h=$(cert_get name 2>/dev/null)
  if [[ -n "$h" ]] && _egress_names "$a" "$h"; then echo "сертификат панели и Mini App выдан на имя, которое ведёт на него ($h)"; fi
  # Конфиги, которые уже у клиентов: с Endpoint на этот адрес они бы отключились
  n=$({ client_files; [[ -d "$WGOBF_CLIENTS" ]] && find "$WGOBF_CLIENTS" -type f -size -256k 2>/dev/null; } \
      | while IFS= read -r h; do grep -lE -- "(^|[^0-9.])${a//./\\.}([^0-9.]|\$)" "$h" 2>/dev/null; done | grep -c .)
  (( n )) && echo "он стоит в выданных конфигах клиентов: $n"
  # Клиенты, которые пришли на него сейчас, — через каскад или вход на другом сервере
  for port in "$(server_port 2>/dev/null)" "$(wgobf_get PORT 2>/dev/null)"; do
    [[ -n "$port" ]] || continue
    n=$(grep -cE "^ipv4 .* udp .* src=[0-9.]+ dst=${a//./\\.} sport=[0-9]+ dport=$port " "$EGRESS_CT" 2>/dev/null)
    (( ${n:-0} )) && echo "на него сейчас подключаются клиенты VPN (порт $port)"
  done
  return 0
}

# Сделанное руками по чужой инструкции: два SNAT одним клиентам спорили бы
_egress_foreign() {
  local net rule
  if grep -q "toolza_awg_egress" <<< "$(nft list tables 2>/dev/null)" || compgen -G '/etc/systemd/system/awg-egress*.service' >/dev/null; then
    echo "На сервере уже настроен выход со второго адреса вручную (службы awg-egress*, таблица nft toolza_awg_egress). Сначала убери его"
    return 0
  fi
  while read -r net; do
    if grep -E -- "^-A POSTROUTING .*-s ${net//./\\.} .*-j SNAT" <<< "$(iptables-save -t nat 2>/dev/null)" | grep -qvE -- "--comment \"?$EGRESS_TAG\"?( |\$)"; then
      echo "В iptables уже есть своё правило SNAT для клиентов ($net). Сначала убери его"
      return 0
    fi
    # Правила туннелей Тулзы — до 250, свои отсеиваются
    rule=$(ip rule show 2>/dev/null | awk -v n="$net" '{p = $1; sub(/:$/, "", p); $1 = p; $0 = $0; $1 = $1}
             $2 == "from" && $3 == n && p >= 250' | grep -vxFf <(_egress_ip_have; echo) | head -1)
    if [[ -n "$rule" ]]; then
      echo "Клиентам ($net) уже задан свой маршрут — ip rule ${rule%% *}: ${rule#* } (обычно из netplan). Сначала убери его"
      return 0
    fi
  done < <(_egress_nets)
  return 1
}

# ── Установка ─────────────────────────────────────────────
_egress_emit() {
  emit_script "$EGRESS_SCRIPT" 'egress_run "$@"' \
    EGRESS_DIR EGRESS_CONF EGRESS_LOG EGRESS_TAG EGRESS_TABLE EGRESS_PRIO_RU EGRESS_PRIO_LAN EGRESS_PRIO_SELF EGRESS_PRIO \
    RUDIRECT_MARK RUDIRECT_RPF WGOBF_STATE SERVER_CONF OWN_IFACES \
    write_file valid_ip valid_cidr conf_iface_get server_net uplink_iface \
    _egress_get _egress_set _egress_log _egress_nets _egress_dev _egress_fw_want _egress_fw_ours _egress_fw_sync \
    _egress_nat_first _egress_fw_ok _egress_ip_want _egress_ip_have _egress_ip_sync _egress_ip_ok _egress_table_up \
    _egress_table_ok _egress_rpf _egress_plan egress_rules_ok _egress_apply egress_down _egress_mark egress_run || return 1
  # Не раньше сети, как у блокировок, а после неё: адрес ещё не встал — клиенты
  # были бы остановлены до первого прохода таймера. Но раньше awg0 и wgobf0 и
  # после iptables-persistent, который чужие правила стирает
  write_unit "$EGRESS_UNIT" <<EOF
[Unit]
Description=AWG Toolza — адрес выхода: клиенты выходят в интернет со второго адреса сервера
Wants=network-online.target
After=network-online.target ufw.service netfilter-persistent.service nftables.service
Before=awg-quick@awg0.service wg-quick@$WGOBF_IF.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=90
ExecStart=$EGRESS_SCRIPT apply

[Install]
WantedBy=multi-user.target
EOF
  write_unit "${EGRESS_TIMER%.timer}.service" <<EOF
[Unit]
Description=AWG Toolza — адрес выхода: адрес на сервере, правила на месте

[Service]
Type=oneshot
ExecStart=$EGRESS_SCRIPT heal
EOF
  write_unit "$EGRESS_TIMER" <<'EOF'
[Unit]
Description=AWG Toolza — адрес выхода: проверка раз в минуту

[Timer]
OnBootSec=30
OnUnitActiveSec=60
AccuracySec=10

[Install]
WantedBy=timers.target
EOF
}

# Прямой выход Xray («РФ-сайты напрямую») — с того же адреса. Зовётся после
# каждой сборки конфига. EGRESS_XRAY=1 — адрес сменился у выхода, которым пользуются
EGRESS_XRAY=0
egress_xray_sync() {
  local a
  EGRESS_XRAY=0
  [[ -f "$XRAY_CONF" ]] || return 0
  a=$(egress_addr)
  [[ -n "$a$(_egress_get VIA)" ]] || return 0
  EGRESS_XRAY=$(py xray-via "$XRAY_CONF" "$a" "$(_egress_get VIA)") || return 1
  if [[ "$(_egress_get VIA)" != "$a" ]]; then _egress_set VIA "$a"; fi
  return 0
}
_egress_xray() {
  egress_xray_sync || { warn "Конфиг Xray не изменён: его прямой выход остался на прежнем адресе"; return 0; }
  if (( EGRESS_XRAY )) && _xray_enabled; then
    info "Прямой выход Xray (РФ-сайты) — с того же адреса, что у клиентов"
    _xray_apply_restart || true
  fi
}

# Включить или сменить адрес. Сначала всё проверяется, прежняя настройка работает.
# Вход на адрес закрывается; занят — отказ с причиной (open — оставить открытым)
# EGRESS_WHY — почему нет: busy (адресом пользуются для входа), nopath (с него не
# выйти — нужен шлюз), пусто — прочее
EGRESS_WHY=""
egress_enable() {  # адрес [шлюз|auto] [open]
  local a="${1:-}" gw="${2:-}" close=1 row dev main seen why old rc=0
  EGRESS_WHY=""
  [[ "$gw" == auto ]] && gw=""
  [[ "${3:-}" == open ]] && close=0
  [[ -n "$(_egress_nets)" ]] || { err "Сервер не создан"; return 1; }
  valid_ip "$a" || { err "Нужен IPv4-адрес сервера"; return 1; }
  if [[ -n "$gw" ]] && ! valid_ip "$gw"; then err "Шлюз — IPv4-адрес"; return 1; fi
  row=$(_egress_addrs | awk -v a="$a" '{split($1, p, "/")} p[1] == a && !f {f = 1; print}')
  [[ -n "$row" ]] || { err "Адреса $a на сервере нет — сначала добавь его в настройках сети (у хостера обычно есть инструкция)"; return 1; }
  read -r row dev <<< "$row"
  main=$(_egress_main)
  [[ "$a" != "$main" ]] || { err "$a — основной адрес сервера: клиенты и так выходят с него. Нужен второй"; return 1; }
  # NAT66 обфускатора выводит клиентов с IPv6 сервера — второй адрес тут не помог бы
  if wgobf_installed && [[ "$(wgobf_get IPV6)" == 1 ]]; then
    err "У WG + обфускатора включён IPv6 в туннеле: сайты видели бы IPv6 сервера. Сначала выключи его (Обфускатор → Настройки)"
    return 1
  fi
  if why=$(_egress_foreign); then err "$why"; return 1; fi
  need_cmds flock:util-linux || return 1
  if (( close )); then
    why=$(_egress_in_use "$a")
    if [[ -n "$why" ]]; then
      EGRESS_WHY=busy
      err "Адресом $a уже пользуются для входа, а «Адрес выхода» вход на него закрывает: ${why//$'\n'/; }"
      info "Перенеси это на $main — или включи, оставив вход открытым"
      return 1
    fi
  fi
  seen=$(_egress_ask "$main") || { err "С основного адреса $main сервер не выходит в интернет — проверить второй нечем"; return 1; }
  if ! _egress_path "$row" "$dev" "$gw"; then
    EGRESS_WHY=nopath
    err "С адреса $a в интернет не выйти — ничего не изменено"
    if [[ -n "$gw" ]]; then info "Через шлюз $gw ответа нет: проверь его в панели хостера"
    else info "Если у адреса свой шлюз — укажи его (он в панели хостера)"; fi
    return 1
  fi
  if [[ "$EGRESS_SEEN" == "$seen" ]]; then
    err "Снаружи $a виден как $seen — тот же адрес, что и у основного. Скрыть сервер он не поможет, ничего не изменено"
    return 1
  fi
  old=$(cat "$EGRESS_CONF" 2>/dev/null)
  _egress_set ON 1 ADDR "$a" MAIN "$main" GW "$EGRESS_GW" DEV "$dev" UPLINK "$(uplink_iface)" SEEN "$EGRESS_SEEN" CLOSE "$close" LOST ""
  if ! _egress_emit; then rc=1; else "$EGRESS_SCRIPT" apply || rc=$?; fi
  if (( rc == 0 )) && ! egress_rules_ok; then rc=5; fi
  if (( rc )); then
    if grep -qx 'ON=1' <<< "$old"; then
      printf '%s\n' "$old" | write_file "$EGRESS_CONF" 600
      "$EGRESS_SCRIPT" apply &>/dev/null || true
      info "Прежний адрес выхода остался: $(_egress_get ADDR)"
    else
      _egress_set ON 0
      egress_run_locked off
    fi
    err "Правила не встали (код $rc) — журнал: $EGRESS_LOG"
    return 1
  fi
  systemctl enable "$EGRESS_UNIT" &>/dev/null || true
  systemctl enable --now "$EGRESS_TIMER" &>/dev/null || true
  networkd_keep_rules
  _egress_xray
  log_info "адрес выхода: включён${EGRESS_GW:+, свой шлюз}"
  ok "Клиенты выходят в интернет с $EGRESS_SEEN$([[ "$EGRESS_SEEN" != "$a" ]] && echo " (на сервере — $a)")${EGRESS_GW:+, шлюз $EGRESS_GW}"
  if (( close )); then ok "Вход на $a закрыт: подключиться к серверу можно только по основному адресу"
  else warn "Вход на $a открыт: по службам на нём сканер может связать его с основным"; fi
  info "Открытые соединения клиентов оборвутся и откроются заново — уже со второго адреса"
  info "Проверь с устройства клиента: на 2ip.ru должен быть $EGRESS_SEEN"
}

egress_run_locked() { ( egress_run "$1" ) &>/dev/null || true; }

egress_disable() {
  _egress_set ON 0 LOST ""
  remove_unit "$EGRESS_TIMER" "${EGRESS_TIMER%.timer}.service" "$EGRESS_UNIT"
  egress_run_locked off
  fw_saved_forget "$EGRESS_TAG"
  _egress_xray
  log_info "адрес выхода: выключен"
  ok "Выключено — клиенты снова выходят с основного адреса сервера ($(_egress_main))"
}

# Вход на второй адрес: закрыт (по умолчанию) или открыт
egress_close() {  # on|off
  local a why
  a=$(egress_addr)
  [[ -n "$a" ]] || { err "Адрес выхода выключен"; return 1; }
  if [[ "$1" == on ]]; then
    why=$(_egress_in_use "$a")
    if [[ -n "$why" ]]; then
      err "Вход на $a не закрыт — им пользуются: ${why//$'\n'/; }"
      return 1
    fi
    _egress_set CLOSE 1
  else _egress_set CLOSE 0; fi
  _egress_emit && "$EGRESS_SCRIPT" apply || { err "Правила не встали — журнал: $EGRESS_LOG"; return 1; }
  log_info "адрес выхода: вход $([[ "$1" == on ]] && echo закрыт || echo открыт)"
  if [[ "$1" == on ]]; then ok "Вход на $a закрыт"
  else ok "Вход на $a открыт"; warn "По службам на нём сканер может связать его с основным адресом"; fi
}

# Подсети клиентов меняются (новый сервер, восстановление, обфускатор) — правила
# под них сразу, до подъёма интерфейса: ждать минуту таймера нельзя, клиенты
# успели бы выйти с основного адреса
egress_refresh() {
  egress_on || return 0
  [[ -x "$EGRESS_SCRIPT" ]] || _egress_emit || return 0
  "$EGRESS_SCRIPT" apply &>/dev/null || log_warn "адрес выхода: правила под новые подсети не встали"
  return 0
}

# Живой ли выход (бот спрашивает раз в две минуты): ok — с адреса ответили,
# dead — не ответили, хотя с основного сервер в интернет выходит, unknown —
# интернета нет и у самого сервера, off — выключено
egress_probe() {
  local a
  a=$(egress_addr)
  [[ -n "$a" ]] || { echo off; return 0; }
  egress_lost && { echo lost; return 0; }
  if curl -4 -fsS -o /dev/null --max-time 8 --interface "$a" "$XRAY_CHECK_URL" 2>/dev/null; then echo ok
  elif curl -4 -fsS -o /dev/null --max-time 8 --interface "$(_egress_main)" "$XRAY_CHECK_URL" 2>/dev/null; then echo dead
  else echo unknown; fi
}

# Список адресов для меню, бота и панели: «адрес устройство роль», роль —
# main (основной), exit (выбран), free
egress_rows() {
  local cidr dev main now
  main=$(_egress_main); now=$(egress_addr)
  while read -r cidr dev; do
    printf '%s\t%s\t%s\n' "${cidr%/*}" "$dev" \
      "$(if [[ "${cidr%/*}" == "$now" ]]; then echo exit; elif [[ "${cidr%/*}" == "$main" ]]; then echo main; else echo free; fi)"
  done < <(_egress_addrs)
}

# ── Меню ──────────────────────────────────────────────────
_egress_show() {
  local a seen lost gw
  hdr "Адрес выхода"
  echo -e "  ${D}Если у сервера два адреса: клиенты подключаются к основному, а сайты и приложения"
  echo -e "  видят второй. Основной нигде не светится. Второй пропал — клиенты остановлены,"
  echo -e "  а не ушли с основного. Клиенты в WARP, Xray и exit-нодах идут, как шли.${N}"
  echo ""
  echo -e "  Основной  : ${W}$(_egress_main)${N} ${D}— вход клиентов, SSH, панель, бот${N}"
  a=$(egress_addr)
  if [[ -z "$a" ]]; then
    echo -e "  Выход     : ${D}○ с основного${N}"
    return 0
  fi
  seen=$(_egress_get SEEN); lost=$(_egress_get LOST); gw=$(_egress_get GW)
  if [[ -n "$lost" ]]; then
    echo -e "  Выход     : ${R}▲ адреса $a на сервере нет${N} — клиенты остановлены с $(date -d "@$lost" '+%d.%m %H:%M' 2>/dev/null)"
    echo -e "  ${D}Верни адрес в настройках сети — заработает само в течение минуты. Или выбери другой${N}"
  elif egress_rules_ok; then
    echo -e "  Выход     : ${G}● $a${N}$([[ -n "$seen" && "$seen" != "$a" ]] && echo " ${D}(снаружи — $seen)${N}")${gw:+ ${D}через $gw${N}}"
  else echo -e "  Выход     : ${Y}▲ $a, правила не на месте${N} — вернёт таймер или «Проверить и починить»"; fi
  if [[ "$(_egress_get CLOSE)" == 0 ]]; then echo -e "  Вход      : ${Y}открыт${N} ${D}— сканер может связать адреса${N}"
  else echo -e "  Вход      : ${G}закрыт${N} ${D}— на $a не подключиться и не пропинговать${N}"; fi
}

do_egress_menu() {
  local c i a dev role gw open rows=() pick=()
  while true; do
    echo ""
    _egress_show
    echo ""
    mapfile -t rows < <(egress_rows)
    pick=()
    for i in "${rows[@]}"; do
      IFS=$'\t' read -r a dev role <<< "$i"
      [[ "$role" == free ]] || continue
      pick+=("$a")
      echo -e "  ${C}${#pick[@]})${N} Выходить с ${W}$a${N} ${D}($dev)${N}"
    done
    if (( ! ${#pick[@]} )) && ! egress_on; then
      info "Второго адреса на сервере нет. Возьми его у хостера и добавь в настройки сети — он появится здесь"
    fi
    if egress_on; then
      if [[ "$(_egress_get CLOSE)" == 0 ]]; then echo -e "  ${C}v)${N} Закрыть вход на второй адрес"
      else echo -e "  ${C}v)${N} Открыть вход на второй адрес"; fi
      echo -e "  ${C}x)${N} Выключить ${D}— выходить с основного${N}"
    fi
    echo -e "  ${C}l)${N} Журнал"
    echo -e "  ${W}0)${N} ← Назад"
    read_choice c "${C}  Выбор: ${N}" 0 "${#pick[@]}" 0 "$(egress_on && echo "v|x|l" || echo l)"
    case "$c" in
      0) return 0 ;;
      l) tail -n 40 "$EGRESS_LOG" 2>/dev/null || info "Журнал пуст" ;;
      v) if [[ "$(_egress_get CLOSE)" == 0 ]]; then egress_close on || true; else egress_close off || true; fi ;;
      x) if ask_yes "  Выключить? Сайты снова увидят основной адрес. [y/N]: " n; then egress_disable; fi ;;
      *) a="${pick[$((c - 1))]}" gw="" open=""
         # Не вышло — спросить недостающее: шлюз адреса или оставить ли вход открытым
         until egress_enable "$a" "$gw" "$open"; do
           case "$EGRESS_WHY" in
             nopath) read_line gw "${C}  Шлюз этого адреса (пусто — отмена): ${N}"; [[ -n "$gw" ]] || break ;;
             busy) ask_yes "  Включить, оставив вход на $a открытым? [y/N]: " n || break; open=open ;;
             *) break ;;
           esac
         done ;;
    esac
    pause
  done
}

# «Проверить и починить»: адрес на месте, правила стоят
_repair_egress() {
  egress_on || return 0
  if [[ ! -x "$EGRESS_SCRIPT" ]]; then _issue "Адрес выхода: нет его службы"; _egress_emit && _fixed "Служба записана"; fi
  if ! egress_rules_ok; then
    if [[ "$EGRESS_MODE" != stop ]]; then
      _issue "Адрес выхода: правила не на месте"
      "$EGRESS_SCRIPT" apply &>/dev/null && egress_rules_ok && _fixed "Адрес выхода: правила возвращены"
    else "$EGRESS_SCRIPT" apply &>/dev/null || true; fi
  fi
  if [[ "$EGRESS_MODE" == stop ]]; then
    _issue "Адреса выхода $EGRESS_NOW на сервере нет — клиенты остановлены. Верни его в настройках сети или выбери другой: Сервер → Адрес выхода"
  else ok "Адрес выхода: $EGRESS_NOW"; fi
  systemctl is-active --quiet "$EGRESS_TIMER" 2>/dev/null || systemctl enable --now "$EGRESS_TIMER" &>/dev/null || true
}

# Таймер молчит (сброшен, заглох) — вернуть. Он раз в минуту: полчаса — уже долго
egress_watchdog() {
  local seen
  egress_on || return 0
  seen=$(stat -c %Y "$EGRESS_DIR/heal" 2>/dev/null || stat -c %Y "$EGRESS_CONF" 2>/dev/null || echo 0)
  (( $(date +%s) - seen < 1800 )) && return 0
  touch "$EGRESS_DIR/heal"
  _egress_emit &>/dev/null || return 0
  systemctl enable "$EGRESS_UNIT" "$EGRESS_TIMER" &>/dev/null || true
  timer_heal "$EGRESS_TIMER"
  systemctl start --no-block "${EGRESS_TIMER%.timer}.service" &>/dev/null || true
}

egress_remove() {
  remove_unit "$EGRESS_TIMER" "${EGRESS_TIMER%.timer}.service" "$EGRESS_UNIT"
  _egress_set ON 0
  egress_run_locked off
  fw_saved_forget "$EGRESS_TAG"
  egress_xray_sync || true
  rm -rf "$EGRESS_DIR" "$EGRESS_SCRIPT" "$EGRESS_LOG"
}
