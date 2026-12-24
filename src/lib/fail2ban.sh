# Fail2ban: защита SSH от перебора паролей.
# Управляет только jail sshd: установка/запуск службы, включение и лимиты
# (maxretry/findtime/bantime), список банов и ручной бан/разбан.
# Настройки — в отдельном drop-in F2B_CONF (zz-… читается последним и
# перекрывает прежние файлы), чужие конфиги и сам пакет не удаляются.

f2b_installed() { command -v fail2ban-client >/dev/null 2>&1; }
f2b_active() { unit_active fail2ban; }
# Ответ fail2ban-client status уже значит, что служба запущена и jail активен.
f2b_jail_up() { fail2ban-client status "$F2B_JAIL" >/dev/null 2>&1; }

f2b_time_text() {  # секунды → «10 мин», «1 ч», «1 д», «30 с»
  local s="${1:-0}"
  if (( s >= 86400 && s % 86400 == 0 )); then echo "$((s / 86400)) д"
  elif (( s >= 3600 && s % 3600 == 0 )); then echo "$((s / 3600)) ч"
  elif (( s >= 60 && s % 60 == 0 )); then echo "$((s / 60)) мин"
  else echo "$s с"; fi
}

_f2b_time_seconds() {  # «600» | «10m» | «1h» | «1d» → секунды
  local v="$1"
  if [[ "$v" =~ ^[0-9]+$ ]]; then echo "$v"; return 0; fi
  if [[ "$v" =~ ^([0-9]+)([smhd])$ ]]; then
    case "${BASH_REMATCH[2]}" in
      s) echo "$((10#${BASH_REMATCH[1]}))" ;;
      m) echo "$((10#${BASH_REMATCH[1]} * 60))" ;;
      h) echo "$((10#${BASH_REMATCH[1]} * 3600))" ;;
      d) echo "$((10#${BASH_REMATCH[1]} * 86400))" ;;
    esac
    return 0
  fi
  return 1
}

_f2b_from_conf() {  # maxretry|findtime|bantime → из нашего файла или умолчания
  local k="$1" v=""
  if [[ -r "$F2B_CONF" ]]; then
    v=$(sed -n "s/^[[:space:]]*${k}[[:space:]]*=[[:space:]]*//p" "$F2B_CONF" | tail -n 1)
    if [[ "$k" == maxretry && "$v" =~ ^[0-9]+$ ]]; then echo "$v"; return 0; fi
    if [[ "$k" != maxretry && -n "$v" ]] && v=$(_f2b_time_seconds "$v"); then echo "$v"; return 0; fi
  fi
  case "$k" in
    maxretry) echo "$F2B_DEFAULT_MAXRETRY" ;;
    findtime) echo "$F2B_DEFAULT_FINDTIME" ;;
    bantime) echo "$F2B_DEFAULT_BANTIME" ;;
  esac
}

f2b_values() {  # → «maxretry findtime bantime» действующие (из jail, файла или умолчаний)
  local max find ban
  if f2b_jail_up; then
    max=$(fail2ban-client get "$F2B_JAIL" maxretry 2>/dev/null | tail -n 1)
    find=$(fail2ban-client get "$F2B_JAIL" findtime 2>/dev/null | tail -n 1)
    ban=$(fail2ban-client get "$F2B_JAIL" bantime 2>/dev/null | tail -n 1)
    if [[ "$max" =~ ^[0-9]+$ && "$find" =~ ^[0-9]+$ && "$ban" =~ ^[0-9]+$ ]]; then
      echo "$max $find $ban"
      return 0
    fi
  fi
  echo "$(_f2b_from_conf maxretry) $(_f2b_from_conf findtime) $(_f2b_from_conf bantime)"
}

f2b_conf_enabled() {  # true|false — включён ли сейчас jail (по действующему состоянию/нашему файлу)
  if f2b_jail_up; then echo true; return 0; fi
  if [[ -r "$F2B_CONF" ]] && grep -qiE '^[[:space:]]*enabled[[:space:]]*=[[:space:]]*(false|no|0)[[:space:]]*$' "$F2B_CONF"; then
    echo false
  else
    echo true
  fi
}

f2b_write_conf() {  # enabled(true|false) maxretry findtime bantime
  write_file "$F2B_CONF" 644 <<EOF
# AWG Toolza — fail2ban: защита SSH от перебора паролей.
# Правится в awg2 → Сервер → Fail2ban. Файл принадлежит Toolza.
[${F2B_JAIL}]
enabled = $1
backend = systemd
maxretry = $2
findtime = $3
bantime = $4
EOF
}

f2b_restart() {
  f2b_installed || { err "Fail2ban не установлен"; return 1; }
  if ! systemctl restart fail2ban; then
    err "Не удалось перезапустить fail2ban"
    return 1
  fi
  for _ in 1 2 3 4 5; do
    unit_active fail2ban && return 0
    sleep 1
  done
  err "Служба fail2ban не поднялась — смотри: journalctl -u fail2ban -n 30"
  return 1
}

# Применить значения: проверить конфиг fail2ban-client -t, перезапустить,
# при ошибке вернуть прежний наш файл (или удалить новый).
f2b_apply_values() {  # enabled maxretry findtime bantime
  local enabled="$1" max="$2" find="$3" ban="$4" had=0 bak=""
  f2b_installed || { err "Fail2ban не установлен"; return 1; }
  if [[ -f "$F2B_CONF" ]]; then
    had=1
    bak=$(mktemp) || return 1
    cp -a "$F2B_CONF" "$bak" || { rm -f "$bak"; return 1; }
  fi
  if ! f2b_write_conf "$enabled" "$max" "$find" "$ban"; then
    (( had )) && cp -a "$bak" "$F2B_CONF"
    rm -f "$bak"
    err "Не удалось записать $F2B_CONF"
    return 1
  fi
  if ! fail2ban-client -t >/dev/null 2>&1; then
    if (( had )); then cp -a "$bak" "$F2B_CONF"; else rm -f "$F2B_CONF"; fi
    rm -f "$bak"
    err "Fail2ban не принял настройки (fail2ban-client -t) — оставлено как было"
    return 1
  fi
  if ! systemctl restart fail2ban; then
    if (( had )); then cp -a "$bak" "$F2B_CONF" 2>/dev/null || true; else rm -f "$F2B_CONF"; fi
    rm -f "$bak"
    systemctl restart fail2ban >/dev/null 2>&1 || true
    err "Fail2ban не перезапустился — настройки возвращены"
    return 1
  fi
  for _ in 1 2 3 4 5; do unit_active fail2ban && break; sleep 1; done
  if ! unit_active fail2ban; then
    rm -f "$bak"
    err "Служба fail2ban не активна после перезапуска"
    return 1
  fi
  rm -f "$bak"
  if [[ "$enabled" == true ]] && ! f2b_jail_up; then
    err "Служба активна, но jail $F2B_JAIL не поднялся — проверь: fail2ban-client status"
    return 1
  fi
  ok "Сохранено: sshd $([[ "$enabled" == true ]] && echo "включён" || echo "выключен"), $max попыток / $(f2b_time_text "$find") → бан $(f2b_time_text "$ban")"
}

f2b_change() {  # maxretry|findtime|bantime значение
  local k="$1" v="$2" max find ban en
  read -r max find ban <<< "$(f2b_values)"
  en=$(f2b_conf_enabled)
  case "$k" in
    maxretry) max="$v" ;;
    findtime) find="$v" ;;
    bantime) ban="$v" ;;
    *) err "Неизвестный параметр: $k"; return 1 ;;
  esac
  f2b_apply_values "$en" "$max" "$find" "$ban"
}

f2b_install() {
  if ! f2b_installed; then
    info "Ставлю fail2ban..."
    apt_install fail2ban || { err "Не удалось установить fail2ban"; apt_errors; return 1; }
    command -v fail2ban-client >/dev/null 2>&1 || { err "Пакет fail2ban установлен, но fail2ban-client не найден"; return 1; }
  fi
  [[ -f "$F2B_CONF" ]] || f2b_write_conf true "$F2B_DEFAULT_MAXRETRY" "$F2B_DEFAULT_FINDTIME" "$F2B_DEFAULT_BANTIME"
  if ! fail2ban-client -t >/dev/null 2>&1; then
    err "Fail2ban не принял конфигурацию (fail2ban-client -t)"
    return 1
  fi
  systemctl enable fail2ban >/dev/null 2>&1 || true
  f2b_restart || return 1
  local max find ban
  read -r max find ban <<< "$(f2b_values)"
  if f2b_jail_up; then
    ok "Fail2ban установлен и включён: sshd — $max попыток / $(f2b_time_text "$find") → бан $(f2b_time_text "$ban")"
  else
    warn "Fail2ban запущен, но jail $F2B_JAIL не активен — проверь: fail2ban-client status"
  fi
}

# Есть ли [sshd] в чужих конфигах (defaults-debian.conf, bygoo-sshd.local…)
_f2b_sshd_configured() {
  local d="${F2B_CONF%/*}" root="${F2B_CONF%/jail.d/*}" f
  for f in "$root/jail.conf" "$d"/*.conf "$root/jail.local" "$d"/*.local; do
    [[ -r "$f" ]] || continue
    grep -qE '^[[:space:]]*\[sshd\][[:space:]]*$' "$f" && return 0
  done
  return 1
}

f2b_start() {
  f2b_installed || { err "Fail2ban не установлен"; return 1; }
  local max find ban
  # Чужой рабочий конфиг sshd не переписываем: просто запускаем службу.
  if [[ ! -f "$F2B_CONF" ]] && _f2b_sshd_configured; then
    systemctl enable fail2ban >/dev/null 2>&1 || true
    if f2b_restart && f2b_jail_up; then
      read -r max find ban <<< "$(f2b_values)"
      ok "Fail2ban запущен: sshd — $max попыток / $(f2b_time_text "$find") → бан $(f2b_time_text "$ban")"
      return 0
    fi
  fi
  [[ -f "$F2B_CONF" ]] || f2b_write_conf true "$F2B_DEFAULT_MAXRETRY" "$F2B_DEFAULT_FINDTIME" "$F2B_DEFAULT_BANTIME"
  read -r max find ban <<< "$(f2b_values)"
  f2b_apply_values true "$max" "$find" "$ban"
}

f2b_toggle_enabled() {  # true|false — включить или выключить защиту SSH
  f2b_installed || { err "Fail2ban не установлен"; return 1; }
  local max find ban
  read -r max find ban <<< "$(f2b_values)"
  f2b_apply_values "$1" "$max" "$find" "$ban"
}

f2b_enable() { f2b_toggle_enabled true; }
f2b_disable() { f2b_toggle_enabled false; }

f2b_banned_list() {
  f2b_jail_up || return 0
  fail2ban-client status "$F2B_JAIL" 2>/dev/null \
    | sed -n 's/.*Banned IP list:[[:space:]]*//p' | tr ' ' '\n' | sed '/^$/d'
}

f2b_ban() {
  local ip="$1"
  valid_ip "$ip" || { err "Неверный IPv4: $ip"; return 1; }
  f2b_jail_up || { err "Fail2ban/jail $F2B_JAIL не активен"; return 1; }
  if fail2ban-client set "$F2B_JAIL" banip "$ip" >/dev/null 2>&1; then
    ok "IP забанен: $ip"
  else
    err "Не удалось забанить: $ip"
    return 1
  fi
}

f2b_unban() {
  local ip="$1"
  valid_ip "$ip" || { err "Неверный IPv4: $ip"; return 1; }
  f2b_jail_up || { err "Fail2ban/jail $F2B_JAIL не активен"; return 1; }
  if fail2ban-client set "$F2B_JAIL" unbanip "$ip" >/dev/null 2>&1; then
    ok "IP разбанен: $ip"
  else
    err "Не удалось разбанить (возможно, его нет в бане): $ip"
    return 1
  fi
}

f2b_summary() {  # строка для меню «Сервер»
  if ! f2b_installed; then echo "не установлен"; return 0; fi
  if ! f2b_active; then echo "служба остановлена"; return 0; fi
  if ! f2b_jail_up; then echo "sshd выключен"; return 0; fi
  local max find ban
  read -r max find ban <<< "$(f2b_values)"
  echo "sshd: $max попыток / $(f2b_time_text "$find") → бан $(f2b_time_text "$ban")"
}

f2b_show_status() {
  if ! f2b_installed; then
    warn "Fail2ban не установлен."
    info "Защищает SSH от перебора паролей: после нескольких неудач банит IP."
    return 0
  fi
  if f2b_active; then
    ok "Служба fail2ban: активна$(unit_enabled fail2ban && echo " · автозапуск")"
  else
    warn "Служба fail2ban: остановлена$(unit_enabled fail2ban && echo " · автозапуск включён")"
  fi
  if f2b_jail_up; then
    echo -e "  ${G}Jail ${F2B_JAIL}: активен${N}"
    fail2ban-client status "$F2B_JAIL" 2>/dev/null \
      | grep -E 'Currently failed|Total failed|Currently banned|Total banned|Banned IP list' \
      | sed -e 's/^[|` -]*//' -e 's/^/    /'
  else
    warn "Jail ${F2B_JAIL}: выключен"
  fi
  local max find ban
  read -r max find ban <<< "$(f2b_values)"
  echo -e "  Настройки: ${W}$max${N} попыток / ${W}$(f2b_time_text "$find")${N} → бан ${W}$(f2b_time_text "$ban")${N}"
}

f2b_show_log() {
  echo ""
  if [[ -r /var/log/fail2ban.log ]]; then
    tail -n 30 /var/log/fail2ban.log
  else
    journalctl -u fail2ban -n 30 --no-pager 2>/dev/null || warn "Журнал fail2ban не найден"
  fi
}

do_f2b_limits() {
  local c v n max find ban
  while true; do
    echo ""
    hdr "Fail2ban · лимиты sshd"
    read -r max find ban <<< "$(f2b_values)"
    echo -e "  Сейчас: ${W}$max${N} попыток / ${W}$(f2b_time_text "$find")${N} → бан ${W}$(f2b_time_text "$ban")${N}"
    echo -e "  ${C}1)${N} Максимум неудачных попыток ${D}(сейчас $max)${N}"
    echo -e "  ${C}2)${N} Окно подсчёта, минут ${D}(сейчас $((find / 60)))${N}"
    echo -e "  ${C}3)${N} Время бана, минут ${D}(сейчас $((ban / 60)))${N}"
    echo -e "  ${W}0)${N} ← Назад"
    read_choice c "${C}  Выбор [0-3]: ${N}" 0 3 0
    case "$c" in
      1) read_line v "  Максимум попыток [1-100] (Enter — отмена): "
         if [[ -z "$v" ]]; then continue; fi
         if [[ "$v" =~ ^[0-9]+$ ]] && (( 10#$v >= 1 && 10#$v <= 100 )); then
           f2b_change maxretry "$((10#$v))" || true
         else err "Нужно число от 1 до 100"; fi ;;
      2) read_line v "  Окно подсчёта, минут [1-10080] (Enter — отмена): "
         if [[ -z "$v" ]]; then continue; fi
         if [[ "$v" =~ ^[0-9]+$ ]] && (( 10#$v >= 1 && 10#$v <= 10080 )); then
           n=$((10#$v * 60)); f2b_change findtime "$n" || true
         else err "Нужно число минут от 1 до 10080"; fi ;;
      3) read_line v "  Время бана, минут [1-10080] (Enter — отмена): "
         if [[ -z "$v" ]]; then continue; fi
         if [[ "$v" =~ ^[0-9]+$ ]] && (( 10#$v >= 1 && 10#$v <= 10080 )); then
           n=$((10#$v * 60)); f2b_change bantime "$n" || true
         else err "Нужно число минут от 1 до 10080"; fi ;;
      0) return 0 ;;
    esac
    pause
  done
}

do_fail2ban_menu() {
  local c ip bans=()
  while true; do
    echo ""
    hdr "Fail2ban — защита SSH"
    echo -e "  ${D}После нескольких неудачных входов по SSH IP попадает в бан.${N}"
    echo ""
    f2b_show_status
    echo ""
    if ! f2b_installed; then
      echo -e "  ${C}1)${N} Установить и включить fail2ban"
      read_choice c "${C}  Выбор [0-1]: ${N}" 0 1 0
      case "$c" in
        1) f2b_install || true ;;
        0) return 0 ;;
      esac
      pause
      continue
    fi
    if ! f2b_active; then
      echo -e "  ${C}1)${N} Запустить fail2ban"
    elif f2b_jail_up; then
      echo -e "  ${C}1)${N} Выключить защиту SSH"
    else
      echo -e "  ${C}1)${N} Включить защиту SSH"
    fi
    echo -e "  ${C}2)${N} Настроить лимиты"
    echo -e "  ${C}3)${N} Разбанить IP"
    echo -e "  ${C}4)${N} Забанить IP вручную"
    echo -e "  ${C}5)${N} Перезапустить fail2ban"
    echo -e "  ${C}6)${N} Журнал fail2ban"
    echo -e "  ${W}0)${N} ← Назад"
    read_choice c "${C}  Выбор [0-6]: ${N}" 0 6 0
    case "$c" in
      1) if ! f2b_active; then f2b_start || true
         elif f2b_jail_up; then f2b_disable || true
         else f2b_enable || true; fi ;;
      2) do_f2b_limits ;;
      3) mapfile -t bans < <(f2b_banned_list)
         if (( ${#bans[@]} )); then echo -e "  ${D}Сейчас в бане: ${bans[*]}${N}"
         else info "Сейчас никто не забанен"; fi
         read_line ip "  IP для разбана (Enter — отмена): "
         [[ -n "$ip" ]] && { f2b_unban "$ip" || true; } ;;
      4) read_line ip "  IP для бана: "
         [[ -n "$ip" ]] && { f2b_ban "$ip" || true; } ;;
      5) f2b_restart && ok "Fail2ban перезапущен" ;;
      6) f2b_show_log ;;
      0) return 0 ;;
    esac
    pause
  done
}

f2b_remove() {
  [[ -f "$F2B_CONF" ]] || return 0
  rm -f "$F2B_CONF"
  if f2b_installed && f2b_active && fail2ban-client -t >/dev/null 2>&1; then
    systemctl restart fail2ban >/dev/null 2>&1 || true
  fi
  info "Fail2ban: настройки Toolza убраны, пакет и чужие конфиги не тронуты"
}
