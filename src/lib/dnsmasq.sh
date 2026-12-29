# dnsmasq перед dnscrypt-proxy: домены режима «РФ напрямую» → набор ipset.
#
# Схема: пока включены и «РФ напрямую», и шифрованный DNS, клиентский DNS
# (DNAT с awg0/wgobf0) приходит на dnsmasq 127.0.2.2:5354. dnsmasq пересылает
# все запросы в dnscrypt-proxy (127.0.2.1:53) — поведение клиентов не меняется.
# Для доменов из direct.list dnsmasq добавляет IP ответа в набор awg2-dom-direct
# (директива ipset=), а iptables по нему ставит метку «РФ напрямую».
# Раньше домены разрешались один раз через getent при apply (rudirect.sh,
# _rud_user_cidrs) и устаревали до следующего обновления; теперь — по ответу DNS.
#
# Служба живёт только при обоих включённых режимах: без «РФ напрямую» домены
# некуда применять, без шифрованного DNS dnsmasq никто не спрашивает. При
# выключении любого из них DNAT возвращается прямо в dnscrypt, юнит снимается.
# dnsmasq не слушает внешние адреса: только DNSMASQ_ADDR (127.0.2.2).

# Домены из direct.list (читает rudirect: тот же список, что и у режима)
_dnsmasq_domains() { _rud_domains; }

# Умеет ли dnsmasq добавлять адреса в ipset (иначе домены через DNS не работают)
dnsmasq_can_ipset() {
  command -v dnsmasq &>/dev/null || return 1
  dnsmasq --version 2>/dev/null | grep -qw ipset
}

# Нужен ли dnsmasq: «РФ напрямую» включено, шифрованный DNS настроен и сборка
# dnsmasq умеет ipset. Флаг режима читается прямо из его conf — так предикат
# можно встраивать в служебные скрипты, не таща туда весь модуль rudirect.
dnsmasq_wanted() {
  dns_installed && dnsmasq_can_ipset \
    && [[ "$(sed -n 's/^ON=//p' "$RUDIRECT_CONF" 2>/dev/null | tail -1)" == 1 ]]
}

# Живой ли dnsmasq. systemd — источник правды: упавшая или перезапускающаяся
# служба (activating) считается нездоровой.
dnsmasq_healthy() { unit_active "$DNSMASQ_UNIT"; }

# Куда вести DNS клиентов: на dnsmasq, пока он нужен и жив, иначе прямо в
# dnscrypt. Так падение dnsmasq не оставляет клиентов без DNS: сторож
# переставит DNAT на dnscrypt, а когда служба вернётся — обратно.
dns_target() {
  if dnsmasq_wanted && dnsmasq_healthy; then echo "$DNSMASQ_ADDR:$DNSMASQ_PORT"
  else echo "$DNS_PROXY_ADDR:$DNS_PROXY_PORT"; fi
}

# Человекочитаемый режим доменного пути (для меню, панели и API):
# dnsmasq — работает; fallback — нужен, но не поднят; no-ipset — сборка dnsmasq
# без ipset; off — режим или DNS выключены.
dnsmasq_mode() {
  if dnsmasq_wanted; then dnsmasq_healthy && echo dnsmasq || echo fallback; return; fi
  if dns_installed && [[ "$(sed -n 's/^ON=//p' "$RUDIRECT_CONF" 2>/dev/null | tail -1)" == 1 ]] \
     && ! dnsmasq_can_ipset; then echo no-ipset; return; fi
  echo off
}

# Генерация конфига: по одной строке ipset на домен.
# Набор direct — «напрямую» (main), tunnel — «через туннель» (ничего не ставим:
# домен из tunnel.list в direct.list не попадает, списки взаимоисключающие).
_dnsmasq_render() {
  local d
  echo "# Сгенерирован awg2 (dnsmasq перед dnscrypt). Ручные правки будут перезаписаны."
  echo "port=$DNSMASQ_PORT"
  echo "listen-address=$DNSMASQ_ADDR"
  echo "bind-interfaces"
  echo "no-resolv"
  echo "no-hosts"
  # Пустые user=/group= — не менять права процесса. По умолчанию dnsmasq сбрасывает
  # gid на «dip» и падает, если сменить его нельзя (песочница, контейнер)
  echo "user="
  echo "group="
  echo "server=$DNS_PROXY_ADDR#$DNS_PROXY_PORT"
  echo "cache-size=2000"
  while IFS= read -r d; do
    [[ -n "$d" ]] && echo "ipset=/$d/$DNSMASQ_SET4"
  done < <(_rud_domains)
}

# Набор для доменов. TTL — чтобы адреса, которых домен больше не отдаёт, не
# оставались «напрямую» навсегда: dnsmasq кладёт запись с таймаутом набора.
_dnsmasq_sets() {
  command -v ipset &>/dev/null || return 1
  ipset create "$DNSMASQ_SET4" hash:ip family inet timeout "$DNSMASQ_TTL" -exist 2>/dev/null || return 1
}

dnsmasq_write_conf() {
  mkdir -p "$(dirname "$DNSMASQ_CONF")"
  _dnsmasq_render > "$DNSMASQ_CONF.tmp" && mv -f "$DNSMASQ_CONF.tmp" "$DNSMASQ_CONF"
  chmod 644 "$DNSMASQ_CONF"
}

dnsmasq_install_unit() {
  write_unit "$DNSMASQ_UNIT" <<EOF
[Unit]
Description=AWG Toolza — dnsmasq перед dnscrypt (домены РФ напрямую)
After=network-online.target $DNS_UNIT
Wants=network-online.target

[Service]
ExecStartPre=/usr/sbin/dnsmasq --test -C $DNSMASQ_CONF
ExecStart=/usr/sbin/dnsmasq -k -C $DNSMASQ_CONF
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
  systemctl enable "$DNSMASQ_UNIT" &>/dev/null || true
}

# Поднять dnsmasq и убедиться, что он живой: цель DNAT переключают только после.
dnsmasq_up() {
  local i
  _dnsmasq_sets || return 1
  dnsmasq_write_conf || return 1
  dnsmasq_install_unit
  systemctl reset-failed "$DNSMASQ_UNIT" &>/dev/null || true
  systemctl restart "$DNSMASQ_UNIT" &>/dev/null || true
  for i in $(seq 1 20); do unit_active "$DNSMASQ_UNIT" && return 0; sleep 0.25; done
  return 1
}

dnsmasq_down() {
  remove_unit "$DNSMASQ_UNIT"
  rm -f "$DNSMASQ_CONF"
  return 0
}

# Перечитать домены (список правили или обновили). Вызывать после записи списков.
# Перезапускает службу только если набор доменов в конфиге реально изменился:
# правки IP-записей и «Telegram напрямую» DNS не трогают.
_dnsmasq_conf_same() {
  local tmp rc
  tmp="$DNSMASQ_CONF.check.$$"
  _dnsmasq_render > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  cmp -s "$tmp" "$DNSMASQ_CONF"
  rc=$?
  rm -f "$tmp"
  return "$rc"
}

dnsmasq_refresh() {
  dnsmasq_wanted || return 0
  # Набор мог пропасть (ребут): dnsmasq ищет его по имени при добавлении,
  # перезапуск для этого не нужен
  _dnsmasq_sets || return 1
  if _dnsmasq_conf_same && dnsmasq_healthy; then return 0; fi
  dnsmasq_up
}

# Привести службу в соответствие режиму: после обновления, перезагрузки или
# восстановления из бэкапа. Ничего не меняет, если уже всё поднято.
dnsmasq_ensure() {
  dnsmasq_wanted || return 0
  need_cmds dnsmasq:dnsmasq-base || return 1
  dnsmasq_refresh
}
