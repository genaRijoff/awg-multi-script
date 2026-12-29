# TURN-транспорт: клиент уходит к публичному TURN-релею (VK и др.) и уже оттуда
# трафик приходит на сервер. Полезно там, где прямой доступ к серверу закрыт, а
# разрешены только медиа-сервисы. Внутри — WireGuard: релей видит только
# зашифрованный DTLS/SRTP поток, а пакеты отдаются серверу WireGuard рядом.
#
# Варианты (сервер — внешний бинарь, код не копируется, GPL-3.0 / PolyForm):
#   srtp  — anton48/vk-turn-proxy -srtp: iOS (SRTP);
#   wdtt  — amurcanov/proxy-turn-vk-android: iOS SRTP-WRAP-A (WG встроен);
#   csqtt — amurcanov/csqtt: Android (csqtt; WG отсутствует).
#
# Порт TURN открыт наружу (UDP): релей подключается к серверу по публичному
# адресу. Отдаёт трафик на 127.0.0.1:<порт awg0> — прямого WireGuard-входа
# снаружи не добавляется. Клиенту нужен приложение/клиент TURN (не штатный AWG).

# Все варианты серверов TURN (порядок — как в меню iOS-клиента/таблице).
# cac (Legacy) убран: не даёт трафик; wrap (Moroka8) и freeturn (FreeTurn) — низкая
# скорость; wingsv (WINGS V) — Android закрыт csqtt.
turn_variants() { echo "srtp wdtt csqtt"; }
_turn_is_variant() { case " $(turn_variants) " in *" ${1:-} "*) return 0 ;; esac; return 1; }

_turn_bin() {  # вариант → путь к бинарю
  case "$1" in
    cac) echo "$TURN_BIN_DIR/server-cacggghp" ;;
    srtp) echo "$TURN_BIN_DIR/server-srtp" ;;
    wdtt) echo "$TURN_BIN_DIR/server-wdtt" ;;
    csqtt) echo "$TURN_BIN_DIR/server-csqtt" ;;
  esac
}
_turn_unit() {
  case "$1" in cac) echo "$TURN_UNIT_CAC" ;; srtp) echo "$TURN_UNIT_SRTP" ;; *) echo "awg2-turn-$1.service" ;; esac
}
_turn_repo() {
  case "$1" in
    srtp) echo "$TURN_REPO_SRTP" ;;
    wdtt) echo "$TURN_REPO_WDTT" ;; csqtt) echo "$TURN_REPO_CSQTT" ;;
  esac
}
_turn_label() {
  case "$1" in
    srtp) echo "anton48 SRTP (iOS)" ;;
    wdtt) echo "SRTP-WRAP-A (WDTT)" ;;
    csqtt) echo "csqtt (amurcanov)" ;;
  esac
}
_turn_port_default() {
  case "$1" in
    srtp) echo "$TURN_PORT_SRTP" ;;
    wdtt) echo "$TURN_PORT_WDTT" ;; csqtt) echo "$TURN_PORT_CSQTT" ;;
  esac
}
# Допустимые режимы варианта (первый — умолчание); пусто — режимов нет
_turn_modes() {
  case "$1" in
    cac) echo "udp vless" ;;
    srtp) echo "srtp" ;;
    *) echo "" ;;
  esac
}
# Внутренние порты WDTT/csqtt (у каждого свой встроенный WireGuard/панель)
turn_wdtt_wg_port() { local p; p=$(turn_get wdtt_wg_port); [[ "$p" =~ ^[0-9]{2,5}$ ]] && echo "$p" || echo 56011; }
turn_csqtt_web_port() { local p; p=$(turn_get csqtt_web_port); [[ "$p" =~ ^[0-9]{2,5}$ ]] && echo "$p" || echo 56012; }

# Подсети и интерфейсы TURN-транспортов — для маршрутизации (РФ напрямую,
# выходные ноды) так же, как awg0: wgturn0 (srtp), wdtt0 (WDTT), csqtt1 (csqtt).
turn_client_nets() { echo "${TURN_WG_ADDR%.*}.0/24 $TURN_WDTT_NET $TURN_CSQTT_NET"; }
turn_client_ifaces() { echo "$TURN_WG_IF $TURN_WDTT_IF $TURN_CSQTT_IF"; }
# Клиенты TURN обычного WG (имя|адрес) — для per-client маршрутизации, как у awg0
turn_clients_name_ip() { turn_wg_client_rows 2>/dev/null | awk -F'\t' '$1 != "" && $2 != "" {print $1"|"$2}'; }

turn_port() {  # профиль → порт (из state, иначе умолчание)
  local p
  p=$(sed -n "s/^$1_port=//p" "$TURN_STATE" 2>/dev/null | tail -1)
  [[ "$p" =~ ^[0-9]{2,5}$ ]] && echo "$p" || _turn_port_default "$1"
}

# Режим варианта: берём из state, если он входит в допустимые; иначе — умолчание
turn_mode() {
  local m modes def; modes=$(_turn_modes "$1"); def=${modes%% *}
  m=$(sed -n "s/^$1_mode=//p" "$TURN_STATE" 2>/dev/null | tail -1)
  if [[ -n "$m" && " $modes " == *" $m "* ]]; then echo "$m"; else echo "$def"; fi
}
turn_set_mode() { turn_set "$1_mode" "$2"; }

# Сменить режим с проверками и сразу применить: при отсутствии ключа (WRAP/obf)
# сгенерируем его; cac→vless требует порт Xray (из конфига или заданный).
turn_mode_apply() {  # вариант режим [порт VLESS]
  local p="$1" m="$2" port="${3:-}"
  _turn_is_variant "$p" || { err "Вариант: $(turn_variants)"; return 1; }
  [[ " $(_turn_modes "$p") " == *" $m "* ]] || { err "Режимы $p: $(_turn_modes "$p")"; return 1; }
  case "$p:$m" in
    cac:vless)
      [[ -n "$port" ]] && { valid_port "$port" || { err "Порт: 1-65535"; return 1; }; turn_set cac_vless_port "$port"; }
      [[ -n "$(_turn_backend_port_xray)" ]] || { err "Не найден inbound Xray — укажи порт VLESS (настроить: Туннели → Xray)"; return 1; } ;;
  esac
  turn_set_mode "$p" "$m"
  if turn_on "$p"; then turn_up "$p" "$(turn_port "$p")"; else ok "TURN ($p): $(_turn_type_label "$p")"; fi
  turn_wg_relink_auto >/dev/null 2>&1 || true
}
_turn_backend_port_xray() { turn_xray_port || turn_get cac_vless_port; }

# Ссылка автоподключения для iOS (vkturnproxy://import?data=base64)
turn_link_ios() {  # вариант клиент vk-ссылка
  local p="$1" c="$2" vk="$3" f priv addr peer psk dns
  _turn_is_variant "$p" || { err "Вариант: $(turn_variants)"; return 1; }
  f=$(client_file "${c:-}" 2>/dev/null) || true
  [[ -f "$f" ]] || { err "Клиента ${c:-?} нет"; return 1; }
  [[ -n "$vk" ]] || { err "Нужна ссылка на звонок VK"; return 1; }
  priv=$(sed -n 's/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*//p' "$f" | head -1)
  addr=$(sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*//p' "$f" | head -1); addr="${addr%%,*}"
  peer=$(sed -n 's/^[[:space:]]*PublicKey[[:space:]]*=[[:space:]]*//p' "$f" | head -1)
  psk=$(sed -n 's/^[[:space:]]*PresharedKey[[:space:]]*=[[:space:]]*//p' "$f" | head -1)
  dns=$(sed -n 's/^[[:space:]]*DNS[[:space:]]*=[[:space:]]*//p' "$f" | head -1); dns="${dns:-1.1.1.1}"
  case "$p" in
    wdtt|csqtt) : ;;   # WG-настройки выдаёт сервер — ключи клиента не нужны
    *) [[ -n "$priv" && -n "$peer" && -n "$addr" ]] || { err "В конфиге клиента нет ключей/адреса"; return 1; } ;;
  esac
  turn_link_for "$p" "$priv" "$addr" "$peer" "$psk" "$dns" "$vk" "" "$c"
}

# Публичный адрес для клиентов: ручной важнее авто (авто видит выход VPN)
turn_public_ip() {
  local ip
  ip=$(turn_get public_ip)
  [[ -n "$ip" ]] && { echo "$ip"; return 0; }
  public_ip_cached
}

# Порт Xray VLESS (для cac -vless): из конфига Xray, если он есть
turn_xray_port() {
  local f="$XRAY_DIR/config.json"
  [[ -f "$f" ]] || return 1
  python3 - "$f" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    for i in d.get("inbounds", []):
        if i.get("protocol") in ("vless", "vmess") and i.get("port"):
            print(i["port"]); break
except Exception:
    pass
PY
}

# Куда лить: порт AWG (awg0) или свой (например, отдельный обычный WireGuard)
turn_backend() {  # профиль → порт или пусто
  local b
  b=$(sed -n "s/^$1_backend=//p" "$TURN_STATE" 2>/dev/null | tail -1)
  [[ "$b" =~ ^[0-9]{2,5}$ ]] && echo "$b"
}
turn_set_backend() {  # профиль порт|auto
  local p="$1" v="${2:-}"
  if [[ "$v" == auto || -z "$v" ]]; then
    { grep -v "^${p}_backend=" "$TURN_STATE" 2>/dev/null || true; } | write_file "$TURN_STATE" 600
  else
    valid_port "$v" || { err "Порт: 1-65535"; return 1; }
    turn_set "${p}_backend" "$v"
  fi
  if turn_on "$p"; then turn_up "$p" "$(turn_port "$p")"; else ok "TURN ($p): назначение обновлено"; fi
  turn_wg_relink_auto >/dev/null 2>&1 || true
}

_turn_type_label() {  # профиль
  case "$1:$(turn_mode "$1")" in
    cac:udp) echo "Legacy (cacggghp)" ;;
    cac:vless) echo "Legacy + VLESS (cacggghp)" ;;
    srtp:srtp) echo "SRTP (anton48)" ;;
    wdtt:*) echo "SRTP-WRAP-A (WDTT)" ;;
    csqtt:*) echo "csqtt (amurcanov)" ;;
  esac
}

turn_get() { sed -n "s/^$1=//p" "$TURN_STATE" 2>/dev/null | tail -1; }
turn_set() {  # КЛЮЧ ЗНАЧЕНИЕ
  mkdir -p "$TURN_DIR" && chmod 700 "$TURN_DIR"
  { grep -v "^$1=" "$TURN_STATE" 2>/dev/null || true; printf '%s=%s\n' "$1" "$2"; } \
    | write_file "$TURN_STATE" 600
}
turn_on()  { [[ "$(turn_get "$1")" == 1 ]]; }
turn_active() { unit_active "$(_turn_unit "$1")"; }
turn_listening() { ss -Huln "sport = :$(turn_port "$1")" 2>/dev/null | grep -q .; }
_turn_backend_port() {  # профиль → порт назначения (awg0, Xray или свой)
  if [[ "$1" == cac && "$(turn_mode cac)" == vless ]]; then
    turn_xray_port || turn_get cac_vless_port
  else
    turn_backend "$1" || server_port
  fi
}
turn_target() {
  local p="$1" port backend
  port=$(turn_port "$p")
  case "$p" in
    wdtt) echo "UDP $port → DTLS, встроенный WG :$(turn_wdtt_wg_port)"; return ;;
    csqtt) echo "UDP $port → csqtt (встроенный WG, панель :$(turn_csqtt_web_port))"; return ;;
  esac
  backend=$(_turn_backend_port "$p")
  if [[ "$p" == cac && "$(turn_mode cac)" == vless ]]; then
    echo "TURN $port → VLESS 127.0.0.1:${backend:-?}"
  else
    echo "UDP $port → 127.0.0.1:${backend:-?}"
  fi
}
turn_bin_date() { stat -c %y "$(_turn_bin "$1")" 2>/dev/null | cut -d. -f1; }
turn_log() {  # профиль [строк]
  local p="$1" n="${2:-40}"
  case "$p" in
    srtp) [[ -f /var/log/awg2-turn-srtp.log ]] && tail -n "$n" /var/log/awg2-turn-srtp.log \
            || journalctl -u "$(_turn_unit "$p")" -n "$n" --no-pager 2>/dev/null ;;
    *) journalctl -u "$(_turn_unit "$p")" -n "$n" --no-pager 2>/dev/null ;;
  esac
}

# Последний блок conn-stats (srtp) — скорость/соединения для панели
turn_stats() {  # профиль
  local p="$1" f=/var/log/awg2-turn-srtp.log n
  if [[ "$p" == srtp && -f "$f" ]]; then
    n=$(grep -nE "conn-stats.*(conns=|NumConns)" "$f" 2>/dev/null | tail -1 | cut -d: -f1)
    if [[ -n "$n" ]]; then sed -n "${n},$((n + 26))p" "$f"
    else echo "Статистики пока нет — не было завершённых подключений."; fi
  else
    echo "Статистика доступна для профиля srtp (conn-stats в журнале)."
  fi
}

# ExecStart варианта (чистая функция — удобно проверять)
_turn_exec() {  # вариант порт порт_назначения [режим]
  local p="$1" port="$2" wg="$3" mode="${4:-}" flags=""
  [[ -z "$mode" ]] && mode=$(turn_mode "$p")
  case "$p" in
    cac)
      [[ "$mode" == vless ]] && flags=" -vless"
      echo "$(_turn_bin cac) -listen 0.0.0.0:$port -connect 127.0.0.1:$wg$flags" ;;
    srtp)
      echo "$(_turn_bin srtp) -listen 0.0.0.0:$port -connect 127.0.0.1:$wg -srtp -logfile /var/log/awg2-turn-srtp.log" ;;
    wdtt)
      echo "$(_turn_bin wdtt) -listen 0.0.0.0:$port -wg-port $(turn_wdtt_wg_port) -config-dir /etc/wdtt -password $(turn_get wdtt_pass) -dns 1.1.1.1" ;;
    csqtt)
      echo "$(_turn_bin csqtt) --listen 0.0.0.0:$port --web-port $(turn_csqtt_web_port) --config-dir /etc/csqtt --password $(turn_get csqtt_pass) --web-user admin --web-pass $(turn_csqtt_webpass) --public-ip $(turn_public_ip) --dns 1.1.1.1" ;;
  esac
}

turn_install() {  # вариант
  local p="${1:-}" bin asset repo arch
  _turn_is_variant "$p" || { err "Вариант: $(turn_variants)"; return 1; }
  case "$p" in wdtt|csqtt) turn_install_special "$p" && return 0 || return 1 ;; esac
  arch=$(go_arch); [[ -n "$arch" ]] || { err "Архитектура $(uname -m) не поддерживается"; return 1; }
  bin=$(_turn_bin "$p"); repo=$(_turn_repo "$p"); asset="server-linux-$arch"
  need_cmds curl:curl || return 1
  mkdir -p "$TURN_BIN_DIR"
  info "Скачиваю $repo ($asset)..."
  gh_fetch "https://github.com/$repo/releases/latest/download/$asset" "$bin.tmp" 500000 elf \
    || { err "Не скачался $repo/$asset"; rm -f "$bin.tmp"; return 1; }
  install -m 755 "$bin.tmp" "$bin" && rm -f "$bin.tmp"
  ok "TURN ($p) установлен: $("$bin" -h 2>&1 | head -1 || true)"
}

# WDTT (WG встроен) и csqtt (WG нет) не публикуют готовый linux-сервер в релизах:
# у WDTT — исходники Go в ассетах APK, у csqtt — Rust-бинарник внутри APK.
turn_install_special() {  # wdtt|csqtt
  case "$1" in
    wdtt) turn_install_wdtt ;;
    csqtt) turn_install_csqtt ;;
    *) return 1 ;;
  esac
}

# Go нужен только для сборки WDTT-сервера; ставим в /usr/local/go
turn_install_go() {
  command -v go &>/dev/null && return 0
  local arch ver
  arch=$(uname -m); case "$arch" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) return 1 ;; esac
  ver=$(curl -fsSL "https://go.dev/VERSION?m=text" 2>/dev/null | head -1)
  [[ "$ver" == go* ]] || ver=go1.25.4
  info "Ставлю $ver (для сборки WDTT)..."
  curl -fsSL "https://go.dev/dl/${ver}.linux-${arch}.tar.gz" -o /tmp/go.tgz || return 1
  rm -rf /usr/local/go && tar -C /usr/local -xzf /tmp/go.tgz || { rm -f /tmp/go.tgz; return 1; }
  rm -f /tmp/go.tgz
  ln -sf /usr/local/go/bin/go /usr/local/bin/go
  export PATH="$PATH:/usr/local/go/bin"
  go version
}

turn_install_wdtt() {
  local bin="$TURN_BIN_DIR/server-wdtt" tmp srcdir
  need_cmds curl:curl tar:tar || return 1
  mkdir -p "$TURN_BIN_DIR"
  turn_install_go || { err "Не удалось поставить Go для сборки WDTT"; return 1; }
  tmp=$(mktemp -d) || return 1
  info "Скачиваю исходники WDTT..."
  curl -fsSL "https://codeload.github.com/amurcanov/proxy-turn-vk-android/tar.gz/refs/heads/main" -o "$tmp/src.tgz" \
    || { err "Не скачались исходники WDTT"; rm -rf "$tmp"; return 1; }
  tar -xzf "$tmp/src.tgz" -C "$tmp" || { err "Не распаковались исходники WDTT"; rm -rf "$tmp"; return 1; }
  srcdir=$(find "$tmp" -type d -path '*/assets/linux-server' 2>/dev/null | head -1)
  [[ -n "$srcdir" ]] || { err "Не найден linux-server в исходниках"; rm -rf "$tmp"; return 1; }
  ( cd "$srcdir" && PATH="$PATH:/usr/local/go/bin" HOME="$tmp" GOPATH="$tmp/gopath" GOMODCACHE="$tmp/gopath/pkg/mod" GOCACHE="$tmp/gocache" GOFLAGS=-mod=mod go build -o "$bin" . ) \
    || { err "Сборка WDTT не удалась"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"; chmod 755 "$bin"
  ok "TURN (wdtt) установлен: $("$bin" -h 2>&1 | head -1 || true)"
}

turn_install_csqtt() {
  local bin="$TURN_BIN_DIR/server-csqtt" ver=2.5.0 apk
  need_cmds curl:curl python3:python3 || return 1
  apk="/tmp/csqtt-$ver.apk"
  mkdir -p "$TURN_BIN_DIR"
  info "Скачиваю CSQTT APK ($ver)..."
  curl -fsSL "https://github.com/amurcanov/csqtt/releases/download/v$ver/CSQTT-universal.apk" -o "$apk" \
    || { err "Не скачался APK csqtt"; return 1; }
  python3 - "$apk" "$bin" <<'PY'
import sys, zipfile, shutil
apk, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(apk) as z, z.open("assets/csqtt-linux-amd64") as src, open(out, "wb") as dst:
    shutil.copyfileobj(src, dst)
PY
  if [[ ! -s "$bin" ]]; then err "В APK не найден assets/csqtt-linux-amd64"; rm -f "$apk"; return 1; fi
  rm -f "$apk"; chmod 755 "$bin"
  ok "TURN (csqtt) установлен: $("$bin" --help 2>&1 | head -1 || true)"
}

_turn_write_unit() {  # вариант порт
  local p="$1" port="$2" backend mode exec
  case "$p" in
    wdtt|csqtt) backend="-" ;;
    *) backend=$(_turn_backend_port "$p"); [[ -n "$backend" ]] || { err "Нет порта назначения (для VLESS нужен Xray)"; return 1; } ;;
  esac
  mode=$(turn_mode "$p")
  # Пароль владельца wdtt/csqtt — свой у варианта; нет — сгенерируем (виден в панели)
  case "$p" in
    wdtt) [[ -n "$(turn_get wdtt_pass)" ]] || turn_set wdtt_pass "$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)" ;;
    csqtt) [[ -n "$(turn_get csqtt_pass)" ]] || turn_set csqtt_pass "$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)" ;;
  esac
  exec=$(_turn_exec "$p" "$port" "$backend" "$mode")
  write_unit "$(_turn_unit "$p")" <<EOF
[Unit]
Description=AWG Toolza — TURN-транспорт: $(_turn_label "$p")
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$exec
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

turn_up() {  # вариант [порт]
  local p="${1:-cac}" port="${2:-}" backend
  _turn_is_variant "$p" || { err "Вариант: $(turn_variants)"; return 1; }
  [[ -x "$(_turn_bin "$p")" ]] || turn_install "$p" || return 1
  # srtp нужен обычный WireGuard (TURN-сервер игнорирует AmneziaWG-параметры):
  # если wgturn0 ещё не поднят — поднимем сами (порт из state/умолчания)
  if [[ "$p" == srtp ]] && command -v wg &>/dev/null && command -v wg-quick &>/dev/null && ! turn_wg_on; then
    turn_wg_up &>/dev/null || info "Обычный WG не поднялся — srtp смотрит в awg0"
  fi
  case "$p" in
    wdtt|csqtt) backend="-" ;;   # встроенный WireGuard: назначение (awg0) не нужно
    *)
      [[ -n "$(server_port)" ]] || { err "Сначала создай сервер"; return 1; }
      backend=$(_turn_backend_port "$p")
      if [[ -z "$backend" ]]; then err "Для VLESS не найден inbound Xray — сначала настрой Xray"; return 1; fi ;;
  esac
  port="${port:-$(turn_port "$p")}"
  valid_port "$port" || { err "Порт: 1-65535"; return 1; }
  _turn_write_unit "$p" "$port" || return 1
  turn_set "${p}_port" "$port"; turn_set "$p" 1
  ufw_active && { ufw allow "$port"/udp comment "$TURN_TAG" &>/dev/null || true; }
  systemctl daemon-reload
  if ! systemctl enable --now "$(_turn_unit "$p")" &>/dev/null; then
    err "TURN ($p) не запустился:"
    journalctl -u "$(_turn_unit "$p")" -n 15 --no-pager 2>/dev/null | sed 's/^/    /'
    return 1
  fi
  ok "TURN ($p) включён: $(_turn_type_label "$p"), порт $port$([[ "$backend" != "-" ]] && echo " → 127.0.0.1:$backend" || echo " (встроенный WireGuard)"); для клиента $(turn_public_ip):$port"
  log_info "TURN ($p) включён: $(_turn_type_label "$p"), порт $port"
}

turn_down() {  # вариант
  local p="${1:-cac}" port
  _turn_is_variant "$p" || { err "Вариант: $(turn_variants)"; return 1; }
  port=$(turn_port "$p")
  systemctl disable --now "$(_turn_unit "$p")" &>/dev/null || true
  systemctl reset-failed "$(_turn_unit "$p")" &>/dev/null || true
  turn_set "$p" 0
  _turn_nat_cleanup "$p"
  ufw_active && ufw delete allow "$port"/udp &>/dev/null || true
  ok "TURN ($p) выключен"
  log_info "TURN ($p) выключен"
}

# WDTT/csqtt при старте добавляют свои правила NAT/FORWARD — убираем по комментарию
_turn_nat_cleanup() {  # вариант
  local tag
  case "$1" in wdtt) tag=WDTT_MANAGED ;; csqtt) tag=CSQTT_MANAGED ;; *) return 0 ;; esac
  command -v iptables &>/dev/null || return 0
  local t rule
  for t in nat filter mangle; do
    while read -r rule; do
      [[ -n "$rule" ]] || continue
      eval "iptables -t $t ${rule/-A /-D }" 2>/dev/null || break
    done < <(iptables -t "$t" -S 2>/dev/null | grep -F -- "--comment $tag")
  done
}

turn_restart() {  # вариант
  local p="${1:-cac}"
  turn_on "$p" || { err "TURN ($p) не включён"; return 1; }
  _turn_write_unit "$p" "$(turn_port "$p")" || return 1
  systemctl daemon-reload
  systemctl restart "$(_turn_unit "$p")" &>/dev/null || true
  systemctl is-active --quiet "$(_turn_unit "$p")" && ok "TURN ($p) перезапущен" || { err "не поднялся"; return 1; }
}

turn_remove() {
  local p
  # Чистим и удалённые варианты (cac, wrap/Moroka8, freeturn/FreeTurn, wingsv), и текущие.
  for p in cac srtp wrap freeturn wdtt csqtt wingsv; do
    systemctl disable --now "$(_turn_unit "$p")" &>/dev/null || true
    systemctl reset-failed "$(_turn_unit "$p")" &>/dev/null || true
    remove_unit "$(_turn_unit "$p")"
  done
  rm -f "$TURN_BIN_DIR"/server-srtp "$TURN_BIN_DIR"/server-wdtt "$TURN_BIN_DIR"/server-csqtt \
        "$TURN_BIN_DIR"/server-cacggghp "$TURN_BIN_DIR"/server-cacggghp.* \
        "$TURN_BIN_DIR"/server-moroka "$TURN_BIN_DIR"/server-freeturn "$TURN_BIN_DIR"/server-wingsv
  rm -rf "$TURN_DIR"
  ufw_delete_matching "$TURN_TAG" 2>/dev/null || true
  ok "TURN-транспорт удалён"
}

turn_status() {
  local p unit bin st
  for p in $(turn_variants); do
    unit=$(_turn_unit "$p"); bin=$(_turn_bin "$p")
    if [[ ! -x "$bin" ]]; then st="не установлен"
    elif turn_active "$p"; then st="● работает — $(turn_public_ip):$(turn_port "$p")"
    elif turn_on "$p"; then st="▲ включён, служба не работает"
    else st="○ выключен"; fi
    printf '  %-9s %-34s %s\n' "$p" "$(_turn_type_label "$p")" "$st"
  done
}

# Строка TURN для «Диагностики»: включённые варианты и их состояние
_turn_diag_line() {
  local v any=0 inst=0 out=""
  for v in $(turn_variants); do
    [[ -x "$(_turn_bin "$v")" ]] && inst=1
    turn_on "$v" || continue
    any=1
    if turn_active "$v" && turn_listening "$v"; then out+="${G}● $v:$(turn_port "$v")${N}  "
    elif turn_active "$v"; then out+="${Y}▲ $v: порт не слушается${N}  "
    else out+="${R}▲ $v: служба не работает${N}  "; fi
  done
  if (( any )); then printf '%s' "$out"
  elif (( inst )); then printf '%s' "${D}○ выключен (готов к включению)${N}"
  else printf '%s' "${D}○ не установлен${N}"; fi
}

do_turn_menu() {
  local c i v vars
  vars=($(turn_variants))
  while true; do
    echo ""
    hdr "TURN-транспорт"
    echo -e "  ${D}Клиент идёт через публичный TURN-релей (VK и др.), оттуда — на сервер."
    echo -e "  Внутри WireGuard; штатному AWG-клиенту нужен TURN-клиент (приложение).${N}"
    echo ""
    turn_status
    echo ""
    i=0
    for v in "${vars[@]}"; do
      i=$((i + 1))
      if turn_on "$v"; then printf '  %s%2d)%s Выключить %s\n' "$C" "$i" "$N" "$(_turn_label "$v")"
      else printf '  %s%2d)%s Включить %s\n' "$C" "$i" "$N" "$(_turn_label "$v")"; fi
    done
    echo -e "  ${C}$((i + 1)))${N} Переустановить бинарники всех вариантов"
    echo -e "  ${R}$((i + 2)))${N} Удалить варианты и бинарники"
    echo -e "  ${W}0)${N} ← Назад"
    read_choice c "${C}  Выбор [0-$((i + 2))]: ${N}" 0 $((i + 2)) 0
    if ((c >= 1 && c <= i)); then
      v="${vars[$((c - 1))]}"
      if turn_on "$v"; then turn_down "$v" || true; else turn_up "$v" || true; fi
    elif ((c == i + 1)); then
      for v in "${vars[@]}"; do turn_install "$v" || true; done
    elif ((c == i + 2)); then
      read_confirm "${R}  Удалить TURN-транспорт полностью? (введи yes): ${N}" && turn_remove
    elif ((c == 0)); then
      return 0
    fi
    pause
  done
}

# ── Обычный WireGuard для TURN (iOS-приложению нужен vanilla WG) ──
turn_wg_installed() { command -v wg &>/dev/null && [[ -f "$TURN_WG_CONF" ]]; }
turn_wg_on() { [[ "$(turn_get wg_on)" == 1 ]]; }
turn_wg_if_up() { ip link show "$TURN_WG_IF" &>/dev/null; }
turn_wg_port() { local p; p=$(turn_get wg_port); [[ "$p" =~ ^[0-9]{2,5}$ ]] && echo "$p" || echo "$TURN_WG_PORT"; }
turn_wg_mtu() {  # живой MTU интерфейса, иначе умолчание wg-quick
  local m; m=$(ip -o link show "$TURN_WG_IF" 2>/dev/null | sed -n 's/.* mtu \([0-9]\+\).*/\1/p' | head -1)
  [[ "$m" =~ ^[0-9]+$ ]] && echo "$m" || echo 1420
}
_turn_wg_client_file() { echo "$TURN_WG_CLIENTS/$1"; }
turn_wg_clients() { ls -1 "$TURN_WG_CLIENTS" 2>/dev/null; }
turn_wg_client_addr() { sed -n 's/^ADDR=//p' "$(_turn_wg_client_file "${1:-}")" 2>/dev/null | head -1; }

_turn_wg_server_keys() {
  [[ -n "$(turn_get wg_priv)" && -n "$(turn_get wg_pub)" ]] && { turn_get wg_pub; return 0; }
  local priv pub; priv=$(wg genkey); pub=$(printf '%s' "$priv" | wg pubkey)
  turn_set wg_priv "$priv"; turn_set wg_pub "$pub"; echo "$pub"
}

_turn_wg_write_conf() {
  local f pub addr dev net postup postdown
  dev=$(uplink_iface 2>/dev/null || true)
  net="${TURN_WG_ADDR%.*}.0/24"
  # NAT + FORWARD через PostUp/PostDown (как у awg0): переживает перезагрузку,
  # иначе после ребута wgturn0 поднимается wg-quick, но без NAT — у TURN-клиентов
  # нет выхода в интернет (симптом: «цепляется, но трафик не идёт»).
  if [[ -n "$dev" ]]; then
    postup="iptables -t nat -C POSTROUTING -s $net -o $dev -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s $net -o $dev -j MASQUERADE"
    postdown="iptables -t nat -D POSTROUTING -s $net -o $dev -j MASQUERADE 2>/dev/null || true"
  else
    postup="iptables -t nat -C POSTROUTING -s $net ! -o $TURN_WG_IF -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s $net ! -o $TURN_WG_IF -j MASQUERADE"
    postdown="iptables -t nat -D POSTROUTING -s $net ! -o $TURN_WG_IF -j MASQUERADE 2>/dev/null || true"
  fi
  postup="echo 1 > /proc/sys/net/ipv4/ip_forward; $postup; iptables -C FORWARD -i $TURN_WG_IF -j ACCEPT 2>/dev/null || iptables -I FORWARD -i $TURN_WG_IF -j ACCEPT; iptables -C FORWARD -o $TURN_WG_IF -j ACCEPT 2>/dev/null || iptables -I FORWARD -o $TURN_WG_IF -j ACCEPT"
  postdown="$postdown; iptables -D FORWARD -i $TURN_WG_IF -j ACCEPT 2>/dev/null || true; iptables -D FORWARD -o $TURN_WG_IF -j ACCEPT 2>/dev/null || true"
  mkdir -p "$TURN_WG_DIR" "$TURN_WG_CLIENTS" && chmod 700 "$TURN_WG_DIR" "$TURN_WG_CLIENTS" 2>/dev/null
  {
    echo "[Interface]"
    echo "Address = $TURN_WG_ADDR"
    echo "ListenPort = $(turn_wg_port)"
    echo "PrivateKey = $(turn_get wg_priv)"
    echo "PostUp = $postup"
    echo "PostDown = $postdown"
    for f in "$TURN_WG_CLIENTS"/*; do
      [[ -f "$f" ]] || continue
      pub=$(sed -n 's/^PUB=//p' "$f" | head -1); addr=$(sed -n 's/^ADDR=//p' "$f" | head -1)
      [[ -n "$pub" && -n "$addr" ]] || continue
      [[ "$(sed -n 's/^BLOCKED=//p' "$f" | head -1)" == 1 ]] && addr="127.0.0.2"
      printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = %s/32\n' "$pub" "$addr"
    done
  } | write_file "$TURN_WG_CONF" 600
}

turn_wg_apply_peers() {
  turn_wg_if_up || return 0
  wg syncconf "$TURN_WG_IF" <(wg-quick strip "$TURN_WG_IF") 2>/dev/null \
    || systemctl restart "$TURN_WG_UNIT" &>/dev/null || true
}

_turn_wg_nat() {  # up|down
  local dev t
  if [[ "$1" == up ]]; then
    dev=$(uplink_iface 2>/dev/null) || dev=""
    ip_forward_enable
    [[ -n "$dev" ]] && ipt_add -t nat POSTROUTING -s "$TURN_WG_ADDR" -o "$dev" -j MASQUERADE -m comment --comment "$TURN_WG_TAG"
    ipt_ins FORWARD -i "$TURN_WG_IF" -j ACCEPT -m comment --comment "$TURN_WG_TAG"
    ipt_ins FORWARD -o "$TURN_WG_IF" -j ACCEPT -m comment --comment "$TURN_WG_TAG"
  else
    for t in nat filter; do ipt_del_tagged "$t" "$TURN_WG_TAG"; done
  fi
  return 0
}

turn_wg_up() {  # [порт]
  local port
  need_cmds wg:wireguard-tools wg-quick:wireguard-tools || return 1
  port="${1:-$(turn_wg_port)}"; valid_port "$port" || { err "Порт: 1-65535"; return 1; }
  turn_set wg_port "$port"
  _turn_wg_server_keys >/dev/null
  _turn_wg_write_conf
  systemctl enable "$TURN_WG_UNIT" &>/dev/null || true
  if ! systemctl restart "$TURN_WG_UNIT" &>/dev/null; then
    err "Обычный WG не поднялся: journalctl -u $TURN_WG_UNIT -n 20"; return 1
  fi
  turn_set wg_on 1
  turnwg_install &>/dev/null || true
  # wgturn0 — общий путь для TURN-вариантов с -connect; awg0 остаётся прямым клиентам.
  # NAT/FORWARD ставит PostUp самого wgturn0.conf (переживает перезагрузку).
  local v; for v in cac srtp; do turn_set_backend "$v" "$port" &>/dev/null || true; done
  ok "Обычный WG для TURN: $TURN_WG_IF, UDP $port; ключ клиента выдаётся ссылкой в панели"
}

turn_wg_down() {
  systemctl disable --now "$TURN_WG_UNIT" &>/dev/null || true
  _turn_wg_nat down
  turn_set wg_on 0
  # TURN возвращается на awg0 (прямой сервер)
  local v; for v in cac srtp; do turn_set_backend "$v" auto 2>/dev/null || true; done
  ok "Обычный WG для TURN выключен — TURN снова смотрит на awg0"
}

# Строки клиентов TURN: имя, адрес, pub, handshake(unixtime), rx, tx
# Выход клиента через exit-ноды: off | shared | имя ноды — как у awg0 (из файла пиров)
_twg_exit_choice() {  # имя
  local addr line node
  addr=$(turn_wg_client_addr "$1")
  [[ -n "$addr" && -f "$EXITS_PEERS" ]] || { echo off; return; }
  line=$(awk -F'|' -v ip="$addr" '$1 == ip {print; exit}' "$EXITS_PEERS")
  [[ -n "$line" ]] || { echo off; return; }
  node="${line#*|}"
  if [[ "$node" == "$line" || -z "$node" ]]; then echo shared; else echo "$node"; fi
}

# Хост эндпоинта TURN-клиента: адрес его точки входа (host) или публичный IP сервера.
# Точки входа — общий список (py entry из awg0.conf); метка ENTRY — в файле клиента.
_twg_entry_host() {  # имя
  local e a
  e=$(_twg_get "$1" ENTRY)
  [[ -n "$e" ]] || { turn_public_ip; return; }
  a=$(py entry "$SERVER_CONF" get "$e" 2>/dev/null)
  if [[ "$a" == *:* ]]; then echo "${a%%:*}"
  elif [[ -n "$a" ]]; then echo "$a"
  else turn_public_ip; fi
}

turn_wg_client_rows() {
  local dump f name pub addr hsrx
  dump=$(wg show "$TURN_WG_IF" dump 2>/dev/null)
  for f in "$TURN_WG_CLIENTS"/*; do
    [[ -f "$f" ]] || continue
    name=${f##*/}
    pub=$(sed -n 's/^PUB=//p' "$f" | head -1)
    addr=$(sed -n 's/^ADDR=//p' "$f" | head -1)
    hsrx=$(awk -F'\t' -v k="$pub" '$1 == k {print $5"\t"$6"\t"$7; exit}' <<< "$dump")
    [[ -n "$hsrx" ]] || hsrx=$'\t\t'
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$addr" "$pub" "$hsrx" \
      "$(_twg_used_ro "$name")" "$(_twg_eff "$name" LIMIT)" "$(_twg_eff "$name" EXPIRES)" \
      "$(_twg_eff "$name" SPEED)" "$(_twg_eff "$name" LIMIT_SLOW)" "$(_twg_get "$name" BLOCKED)" "$(_twg_get "$name" PEER)" \
      "$(_twg_get "$name" LINK_PROFILE)" "$(_twg_get "$name" LINK_VK)" "$(_twg_get "$name" LINK)" "$(_twg_get "$name" LINK_AUTO)" \
      "$(_twg_get "$name" WDTT_PASS)" "$(_twg_get "$name" CSQTT_PASS)" "$(_twg_exit_choice "$name")" "$(_twg_get "$name" ENTRY)"
  done
}

turn_wg_client_add() {  # имя
  local name="${1:-}" f priv pub addr n
  [[ "$name" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || { err "Имя: латиница, цифры, _ и -"; return 1; }
  command -v wg &>/dev/null || { err "Нужен wireguard-tools (wg)"; return 1; }
  f=$(_turn_wg_client_file "$name"); [[ -f "$f" ]] && { err "TURN-клиент $name уже есть"; return 1; }
  n=$(ls -1 "$TURN_WG_CLIENTS" 2>/dev/null | grep -c . || true); (( n < 200 )) || { err "Слишком много TURN-клиентов"; return 1; }
  priv=$(wg genkey); pub=$(printf '%s' "$priv" | wg pubkey); addr="10.97.0.$((n + 2))"
  mkdir -p "$TURN_WG_CLIENTS" && chmod 700 "$TURN_WG_DIR" "$TURN_WG_CLIENTS" 2>/dev/null
  printf 'PRIV=%s\nPUB=%s\nADDR=%s\n' "$priv" "$pub" "$addr" | write_file "$f" 600
  _turn_wg_write_conf; turn_wg_apply_peers
  ok "TURN-клиент $name: $addr"
}

turn_wg_client_del() {  # имя
  local name="${1:-}" f
  f=$(_turn_wg_client_file "$name"); [[ -f "$f" ]] || { err "TURN-клиента $name нет"; return 1; }
  rm -f "$f"; _turn_wg_write_conf; turn_wg_apply_peers; ok "TURN-клиент $name удалён"
}

turn_wg_conf() {  # имя → WireGuard-конфиг клиента (для ручного ввода в приложении)
  local c="${1:-}" f priv addr peer ep
  f=$(_turn_wg_client_file "$c"); [[ -f "$f" ]] || { err "TURN-клиента ${c:-?} нет"; return 1; }
  priv=$(sed -n 's/^PRIV=//p' "$f" | head -1)
  addr=$(sed -n 's/^ADDR=//p' "$f" | head -1)
  peer=$(turn_get wg_pub)
  ep="$(_twg_entry_host "$c"):$(turn_wg_port)"
  printf '# WireGuard-клиент %s (обычный WG для TURN)\n' "$c"
  printf '# Endpoint ниже — прямое подключение к wgturn0. В TURN-приложении (iOS/Android)\n'
  printf '# этот конфиг кладётся как есть, а транспорт заворачивается через TURN-профиль.\n'
  printf '#\n# TURN-профиль SRTP этого сервера:\n'
  turn_on srtp && printf '#   %-6s %s/udp  %s\n' srtp "$(turn_port srtp)" "$(_turn_type_label srtp)"
  printf '# Хост — адрес сервера (или точка входа этого клиента), порт — из строки профиля.\n\n'
  printf '[Interface]\nPrivateKey = %s\nAddress = %s/24\nMTU = 1280\nDNS = 1.1.1.1\n\n' "$priv" "$addr"
  printf '[Peer]\nPublicKey = %s\nEndpoint = %s\nAllowedIPs = 0.0.0.0/0, ::/0\nPersistentKeepalive = 25\n' "$peer" "$ep"
}

# Переименование — только имя файла: пир в wgturn0.conf привязан к ключу (PUB),
# ключи и адрес сохраняются, соединение у клиента не рвётся
turn_wg_client_rename() {  # старое новое
  local old="${1:-}" new="${2:-}" fo fn
  [[ "$new" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || { err "Имя: латиница, цифры, _ и -"; return 1; }
  [[ "$old" == "$new" ]] && { ok "TURN-клиент: $old (без изменений)"; return 0; }
  fo=$(_turn_wg_client_file "$old"); [[ -f "$fo" ]] || { err "TURN-клиента $old нет"; return 1; }
  fn=$(_turn_wg_client_file "$new"); [[ -e "$fn" ]] && { err "TURN-клиент $new уже есть"; return 1; }
  mv "$fo" "$fn" && ok "TURN-клиент: $old → $new"
}

# Общий конструктор ссылки iOS из готовых полей (env → base64 JSON).
# Поддерживает режимы iOS: SRTP, SRTP-WRAP-A (WDTT), csqtt.
_turn_link_emit() {
  python3 - <<'PY'
import base64, json, os
e = os.environ
b = lambda k: e.get(k) == "1"
s = {
    "dnsServers": e.get("TURN_L_DNS", "1.1.1.1"),
    "numConnections": int(e.get("TURN_L_N", "30") or 30),
    "peerAddress": e["TURN_L_ADDRP"],
    "vkLink": e["TURN_L_VK"],
    "useDTLS": True,
    "useUDP": False,
    "useSrtp": b("TURN_L_SRTP"),
    "useWrap": b("TURN_L_WRAP"),
    "useWrapA": b("TURN_L_WRAPA"),
    "useWrapS": b("TURN_L_WRAPS"),
    "useCsqtt": b("TURN_L_CSQTT"),
    "wrapKeyHex": e.get("TURN_L_KEY", ""),
    "presharedKey": e.get("TURN_L_PSK", ""),
}
name = e.get("TURN_L_NAME", "")
if name:
    s["serverName"] = name
# WRAP-A (WDTT) и csqtt выдают WG-настройки сами — ключи WG в ссылку не кладём
if not (s["useWrapA"] or s["useCsqtt"]):
    s["privateKey"] = e["TURN_L_PRIV"]
    s["peerPublicKey"] = e["TURN_L_PEER"]
    s["tunnelAddress"] = e["TURN_L_ADDR"]
if s["useWrapA"]:
    s["wrapAPassword"] = e.get("TURN_L_WRAPAPASS", "")
if s["useWrapS"]:
    s["obfProfile"] = e.get("TURN_L_OBFPROF", "rtpopus") or "rtpopus"
    if e.get("TURN_L_CLIENTID"):
        s["clientID"] = e["TURN_L_CLIENTID"]
if s["useCsqtt"]:
    s["csqttPassword"] = e.get("TURN_L_CSQTTPASS", "")
raw = json.dumps({"version": 1, "type": "connection", "settings": s},
                 separators=(",", ":"), sort_keys=True).encode()
print("vkturnproxy://import?data=" + base64.urlsafe_b64encode(raw).decode().rstrip("="))
PY
}

# Построить ссылку под вариант из явных WG-ключей клиента. Для wdtt/csqtt берём
# ПАРОЛЬ КЛИЕНТА из его файла (WDTT_PASS/CSQTT_PASS), иначе — пароль варианта.
turn_link_for() {  # вариант priv addr peer psk dns vk [clientid] [имя клиента]
  local p="$1" priv="$2" addr="$3" peer="$4" psk="$5" dns="$6" vk="$7" cid="${8:-}" cname="${9:-}"
  local srtp=0 wrapa=0 csqtt=0 wp="" cp=""
  case "$p" in
    cac) : ;;
    srtp) srtp=1 ;;
    wdtt) wrapa=1; wp=$(turn_get wdtt_pass) ;;
    csqtt) csqtt=1; cp=$(turn_get csqtt_pass) ;;
  esac
  TURN_L_PRIV="$priv" TURN_L_ADDR="$addr" TURN_L_PEER="$peer" TURN_L_PSK="$psk" \
  TURN_L_ADDRP="$(_twg_entry_host "$cname"):$(turn_port "$p")" TURN_L_VK="$vk" TURN_L_DNS="${dns:-1.1.1.1}" \
  TURN_L_NAME="$(_turn_label "$p")" TURN_L_SRTP="$srtp" TURN_L_WRAP=0 TURN_L_WRAPA="$wrapa" \
  TURN_L_WRAPS=0 TURN_L_CSQTT="$csqtt" TURN_L_KEY="" TURN_L_WRAPAPASS="$wp" \
  TURN_L_CSQTTPASS="$cp" TURN_L_OBFPROF="" TURN_L_CLIENTID="$cid" _turn_link_emit
}

turn_wg_link() {  # srtp клиент vk
  local p="$1" c="$2" vk="$3" f priv addr peer link
  [[ "$p" == srtp ]] || { err "Из TURN-клиента — только srtp (SRTP): он и есть клиент обычного WG. Для wdtt/csqtt заведи пользователя в разделе TURN → Пользователи"; return 1; }
  f=$(_turn_wg_client_file "${c:-}"); [[ -f "$f" ]] || { err "TURN-клиента ${c:-?} нет"; return 1; }
  [[ -n "$vk" ]] || { err "Нужна ссылка на звонок VK"; return 1; }
  [[ "$vk" == *"://"* && "$vk" != vkturnproxy://* ]] || { err "Похоже, это не ссылка на звонок VK"; return 1; }
  priv=$(sed -n 's/^PRIV=//p' "$f" | head -1); addr=$(sed -n 's/^ADDR=//p' "$f" | head -1)
  peer=$(turn_get wg_pub)
  link=$(turn_link_for "$p" "$priv" "$addr/24" "$peer" "" "1.1.1.1" "$vk" "" "$c")
  # Сохраняем последнюю ссылку и её входные данные, чтобы не вводить VK заново
  _twg_set "$c" LINK_PROFILE "$p"
  _twg_set "$c" LINK_VK "$vk"
  _twg_set "$c" LINK "$link"
  _twg_set "$c" LINK_AUTO 1
  printf '%s\n' "$link"
}

# Ссылка-конфиг iOS для пользователя wdtt/csqtt (без WG-ключей: настройки WG
# выдаёт сам TURN-сервер; в ссылке — пароль, адрес сервера и VK-ссылка).
turn_link_user() {  # wdtt|csqtt ПАРОЛЬ VK [хост]
  local p="$1" pass="$2" vk="$3" host="${4:-}" wrapa=0 csqtt=0 wp="" cp=""
  case "$p" in
    wdtt) wrapa=1; wp="$pass" ;;
    csqtt) csqtt=1; cp="$pass" ;;
    *) err "Ссылка по паролю — только wdtt|csqtt"; return 1 ;;
  esac
  [[ -n "$pass" ]] || { err "Нужен пароль пользователя"; return 1; }
  [[ -n "$vk" ]] || { err "Нужна ссылка на звонок VK"; return 1; }
  [[ "$vk" == *"://"* && "$vk" != vkturnproxy://* ]] || { err "Похоже, это не ссылка на звонок VK"; return 1; }
  [[ -n "$host" ]] || host=$(turn_public_ip)
  TURN_L_PRIV="" TURN_L_ADDR="" TURN_L_PEER="" TURN_L_PSK="" \
  TURN_L_ADDRP="$host:$(turn_port "$p")" TURN_L_VK="$vk" TURN_L_DNS="1.1.1.1" \
  TURN_L_NAME="$(_turn_label "$p")" TURN_L_SRTP=0 TURN_L_WRAP=0 TURN_L_WRAPA="$wrapa" \
  TURN_L_WRAPS=0 TURN_L_CSQTT="$csqtt" TURN_L_KEY="" TURN_L_WRAPAPASS="$wp" \
  TURN_L_CSQTTPASS="$cp" TURN_L_OBFPROF="" TURN_L_CLIENTID="" _turn_link_emit
}

turn_wg_link_clear() {  # имя — забыть сохранённую ссылку-конфиг
  local c="${1:-}" f
  f=$(_turn_wg_client_file "$c"); [[ -f "$f" ]] || { err "TURN-клиента ${c:-?} нет"; return 1; }
  _twg_set "$c" LINK -; _twg_set "$c" LINK_VK -; _twg_set "$c" LINK_PROFILE -; _twg_set "$c" LINK_AUTO -
  ok "Ссылка-конфиг TURN-клиента $c очищена"
}

turn_wg_link_auto() {  # имя 0|1 — авто-обновление ссылки при смене настроек
  local c="${1:-}" f
  f=$(_turn_wg_client_file "$c"); [[ -f "$f" ]] || { err "TURN-клиента ${c:-?} нет"; return 1; }
  [[ "$2" == 0 || "$2" == 1 ]] || { err "Значение: 0 или 1"; return 1; }
  _twg_set "$c" LINK_AUTO "$2"
  ok "Авто-обновление ссылки: $([[ "$2" == 1 ]] && echo "вкл" || echo "выкл")"
}

# Проверка входа TURN-клиента: на сервере-входе должен быть проброс
# UDP <порт профиля клиента> → этот сервер. Порт берём из профиля ссылки клиента.
turn_wg_entry_check() {  # имя
  local f e p port
  f=$(_turn_wg_client_file "${1:-}"); [[ -f "$f" ]] || { err "TURN-клиента ${1:-?} нет"; return 1; }
  e=$(_twg_get "$1" ENTRY); [[ -n "$e" ]] || { err "У клиента $1 вход не задан (напрямую)"; return 1; }
  p=$(_twg_get "$1" LINK_PROFILE); [[ "$p" == srtp || "$p" == wdtt || "$p" == csqtt ]] || p=srtp
  port=$(turn_port "$p")
  entry_check_port "$e" "$port"
}

# Пересобрать ссылку-конфиг клиента из сохранённой VK-ссылки (автоонли — только
# если у клиента включено авто-обновление). Нет VK — пропускаем.
turn_wg_relink_client() {  # имя [autoonly]
  local c="${1:-}" f vk prof
  f=$(_turn_wg_client_file "$c"); [[ -f "$f" ]] || return 1
  vk=$(_twg_get "$c" LINK_VK)
  [[ -n "$vk" && "$vk" == *"://"* && "$vk" != vkturnproxy://* ]] || return 1
  [[ "${2:-}" == autoonly ]] && [[ "$(_twg_get "$c" LINK_AUTO)" != 1 ]] && return 1
  prof=$(_twg_get "$c" LINK_PROFILE); _turn_is_variant "$prof" || prof=srtp
  turn_wg_link "$prof" "$c" "$vk" >/dev/null 2>&1
}

# Авто-обновление: пересобрать ссылки всех клиентов с включённым LINK_AUTO
turn_wg_relink_auto() {
  local f name
  for f in "$TURN_WG_CLIENTS"/*; do
    [[ -f "$f" ]] || continue; name=${f##*/}
    turn_wg_relink_client "$name" autoonly || true
  done
}

turn_wg_status() {
  local st cl
  cl=$(turn_wg_clients | grep -c . || true)
  if ! turn_wg_installed; then st="не настроен"
  elif turn_wg_if_up; then st="● работает — UDP $(turn_wg_port), клиентов $cl"
  elif turn_wg_on; then st="▲ включён, интерфейс не поднят"
  else st="○ выключен — клиентов $cl"; fi
  printf '  %s\n' "$st"
}

# Разовая миграция к модели «клиент — только srtp» (идемпотентно): снимаем с
# TURN-клиентов пароли wdtt/csqtt (WDTT_PASS/CSQTT_PASS) и их ссылки-конфиги
# wdtt/csqtt. Пользователи в БД wdtt/csqtt остаются и управляются отдельно.
turn_migrate() {
  local marker="$TURN_DIR/.model-split" f name lp
  [[ -f "$marker" ]] && return 0
  if [[ -d "$TURN_WG_CLIENTS" ]]; then
    for f in "$TURN_WG_CLIENTS"/*; do
      [[ -f "$f" ]] || continue
      name=${f##*/}
      grep -qE '^(WDTT_PASS|CSQTT_PASS)=' "$f" && { _twg_set "$name" WDTT_PASS -; _twg_set "$name" CSQTT_PASS -; }
      lp=$(_twg_get "$name" LINK_PROFILE)
      if [[ "$lp" == wdtt || "$lp" == csqtt ]]; then
        _twg_set "$name" LINK -; _twg_set "$name" LINK_VK -; _twg_set "$name" LINK_PROFILE -; _twg_set "$name" LINK_AUTO -
      fi
    done
  fi
  mkdir -p "$TURN_DIR" 2>/dev/null; touch "$marker" 2>/dev/null || true
  return 0
}

# ── Клиенты обычного WG: срок, лимит трафика, лимит скорости ──
# Мета — в файле клиента (KEY=VALUE): EXPIRES, LIMIT (байт), LIMIT_SLOW (Мбит/с),
# SPEED (Мбит/с), MONTH, BASE (счётчики на начало месяца), BLOCKED, PEER (пара к awg0).
_twg_get() { sed -n "s/^$2=//p" "$(_turn_wg_client_file "$1")" 2>/dev/null | tail -1; }
_twg_set() {  # имя КЛЮЧ ЗНАЧЕНИЕ|-
  local f; f=$(_turn_wg_client_file "$1"); [[ -f "$f" ]] || return 1
  if [[ "$3" == - ]]; then
    { grep -v "^$2=" "$f" || true; } | write_file "$f" 600
  else
    { grep -v "^$2=" "$f" || true; printf '%s=%s\n' "$2" "$3"; } | write_file "$f" 600
  fi
}
_twg_counters() {  # имя → «rx tx»
  local pub line
  pub=$(_twg_get "$1" PUB)
  line=$(wg show "$TURN_WG_IF" dump 2>/dev/null | awk -F'\t' -v k="$pub" '$1 == k {print $6, $7; exit}')
  echo "${line:-0 0}"
}
_twg_used_ro() {  # без записи месяца (для чтения статуса)
  local rx tx used base month m
  read -r rx tx <<< "$(_twg_counters "$1")"
  used=$(( ${rx:-0} + ${tx:-0} ))
  month=$(date +%Y-%m); m=$(_twg_get "$1" MONTH)
  [[ "$m" == "$month" ]] || { echo 0; return 0; }
  base=$(_twg_get "$1" BASE); [[ "$base" =~ ^[0-9]+$ ]] || base=$used
  echo $(( used - base ))
}
turnwg_used() {  # имя → байт за текущий месяц
  local rx tx used base month m
  read -r rx tx <<< "$(_twg_counters "$1")"
  used=$(( ${rx:-0} + ${tx:-0} ))
  month=$(date +%Y-%m); m=$(_twg_get "$1" MONTH)
  if [[ "$m" != "$month" ]]; then
    _twg_set "$1" MONTH "$month"; _twg_set "$1" BASE "$used"; echo 0; return 0
  fi
  base=$(_twg_get "$1" BASE); [[ "$base" =~ ^[0-9]+$ ]] || base=$used
  echo $(( used - base ))
}
turnwg_block() {  # имя
  [[ "$(_twg_get "$1" BLOCKED)" == 1 ]] && return 0
  _twg_set "$1" BLOCKED 1
  _turn_wg_write_conf; turn_wg_apply_peers
}
turnwg_unblock() {  # имя
  [[ "$(_twg_get "$1" BLOCKED)" == 1 ]] || return 0
  _twg_set "$1" BLOCKED -
  _turn_wg_write_conf; turn_wg_apply_peers
}
turnwg_set() {  # имя ключ значение (expires|limit|slow|speed|peer|entry)
  local n="$1" k="$2" v="$3"
  case "$k" in
    expires) [[ "$v" =~ ^[0-9]+$ ]] || { err "Срок: unix-время"; return 1; }; _twg_set "$n" EXPIRES "$v" ;;
    limit)   [[ "$v" =~ ^[0-9]+$ ]] || { err "Лимит: байты"; return 1; }; _twg_set "$n" LIMIT "$v" ;;
    slow)    [[ "$v" =~ ^[0-9]+$ ]] || { err "Замедление: Мбит/с"; return 1; }; _twg_set "$n" LIMIT_SLOW "$v" ;;
    speed)   [[ "$v" =~ ^[0-9]+$ ]] || { err "Скорость: Мбит/с"; return 1; }; _twg_set "$n" SPEED "$v" ;;
    peer)    _twg_set "$n" PEER "$v" ;;
    entry)   if [[ "$v" == direct || "$v" == - || -z "$v" ]]; then _twg_set "$n" ENTRY -
             else _twg_set "$n" ENTRY "$v"; fi; turn_wg_relink_auto >/dev/null 2>&1 || true ;;
    expires-clear) _twg_set "$n" EXPIRES -; turnwg_unblock "$n" ;;
    limit-clear) _twg_set "$n" LIMIT -; _twg_set "$n" BASE "$(turnwg_used "$n")"; turnwg_unblock "$n" ;;
    speed-clear) _twg_set "$n" SPEED -; _twg_set "$n" LIMIT_SLOW - ;;
    *) err "Поле: expires|limit|slow|speed|peer|entry и *-clear"; return 1 ;;
  esac
  turnwg_run
  ok "TURN-клиент $n: $k обновлён"
}

# ── tc на wgturn0 (скачивание HTB по адресу, отдача — police на входе) ──
TWG_H="b2"
TWG_IFB="${TURN_WG_IF}-ifb"
turnwg_speed_clear() {
  [[ -f "$TURN_WG_DIR/speed.own" ]] || return 0
  tc qdisc del dev "$TURN_WG_IF" root 2>/dev/null
  tc qdisc del dev "$TURN_WG_IF" ingress 2>/dev/null
  ip link show "$TWG_IFB" &>/dev/null && ip link del "$TWG_IFB" 2>/dev/null
  rm -f "$TURN_WG_DIR/speed.own"
}

_twg_batch() {  # план режим лист
  local plan="$1" mode="$2" leaf="$3" ip r id=1 h devs=("$TURN_WG_IF")
  [[ "$mode" == ifb ]] && devs+=("$TWG_IFB")
  echo "qdisc add dev $TURN_WG_IF root handle $TWG_H: htb default 1"
  echo "class add dev $TURN_WG_IF parent $TWG_H: classid $TWG_H:1 htb rate 10gbit quantum 60000"
  echo "qdisc add dev $TURN_WG_IF parent $TWG_H:1 $leaf"
  [[ "$mode" == down ]] || echo "qdisc add dev $TURN_WG_IF handle ffff: ingress"
  if [[ "$mode" == ifb ]]; then
    echo "qdisc add dev $TWG_IFB root handle $TWG_H: htb default 1"
    echo "class add dev $TWG_IFB parent $TWG_H: classid $TWG_H:1 htb rate 10gbit quantum 60000"
    echo "qdisc add dev $TWG_IFB parent $TWG_H:1 $leaf"
  fi
  while IFS=$'\t' read -r ip r; do
    [[ -n "$ip" && "$r" =~ ^[0-9]+$ ]] || continue
    id=$((id + 1)); h=$(printf '%x' "$id")
    for d in "${devs[@]}"; do
      echo "class add dev $d parent $TWG_H: classid $TWG_H:$h htb rate ${r}mbit ceil ${r}mbit burst 16k cburst 16k quantum 1514"
      echo "qdisc add dev $d parent $TWG_H:$h $leaf"
    done
    echo "filter add dev $TURN_WG_IF parent $TWG_H: protocol ip prio 1 u32 match ip dst $ip flowid $TWG_H:$h"
    if [[ "$mode" == ifb ]]; then
      echo "filter add dev $TWG_IFB parent $TWG_H: protocol ip prio 1 u32 match ip src $ip flowid $TWG_H:$h"
      echo "filter add dev $TURN_WG_IF parent ffff: protocol ip prio 1 u32 match ip src $ip action mirred egress redirect dev $TWG_IFB"
    elif [[ "$mode" == police ]]; then
      echo "filter add dev $TURN_WG_IF parent ffff: protocol ip prio 1 u32 match ip src $ip police rate ${r}mbit burst 16k drop flowid :1"
    fi
  done <<< "$plan"
}

turnwg_speed_apply() {  # план «адрес<TAB>Мбит/с»
  local plan="$1" bat leaf mode modes=(down)
  if [[ -z "$(printf '%s' "$plan" | tr -d '[:space:]')" ]]; then turnwg_speed_clear; return 0; fi
  command -v tc &>/dev/null || return 0
  turnwg_speed_clear
  [[ -d /sys/module/ifb ]] || modprobe ifb numifbs=0 2>/dev/null || true
  if { ip link show "$TWG_IFB" &>/dev/null || ip link add "$TWG_IFB" type ifb 2>/dev/null; } \
     && ip link set "$TWG_IFB" up 2>/dev/null; then modes=(ifb police down); fi
  for mode in "${modes[@]}"; do
    for leaf in "fq_codel" "pfifo limit 1000"; do
      bat=$(mktemp) || return 1
      _twg_batch "$plan" "$mode" "$leaf" > "$bat"
      if tc -batch "$bat" 2>/dev/null; then : > "$TURN_WG_DIR/speed.own"; rm -f "$bat"; return 0; fi
      rm -f "$bat"; turnwg_speed_clear
      [[ "$mode" == ifb ]] && { ip link show "$TWG_IFB" &>/dev/null || ip link add "$TWG_IFB" type ifb 2>/dev/null; ip link set "$TWG_IFB" up 2>/dev/null; }
    done
  done
  turnwg_speed_clear
  return 0
}

# Точка входа таймера: срок/лимиты/скорость клиентов обычного WG
turnwg_run() {
  local f name plan="" exp limit slow sp used um now peer p_exp p_lim p_slow p_sp p_blk
  [[ "$(turn_get wg_on)" == 1 ]] || { turnwg_speed_clear; return 0; }
  ip link show "$TURN_WG_IF" &>/dev/null || return 0
  now=$(date +%s)
  for f in "$TURN_WG_CLIENTS"/*; do
    [[ -f "$f" ]] || continue
    name=${f##*/}
    used=$(turnwg_used "$name")
    exp=$(_twg_get "$name" EXPIRES); limit=$(_twg_get "$name" LIMIT)
    slow=$(_twg_get "$name" LIMIT_SLOW); sp=$(_twg_get "$name" SPEED)
    # Пара к клиенту awg0: срок/лимиты берём у него (для совместной настройки)
    peer=$(_twg_get "$name" PEER)
    if [[ -n "$peer" && -f "$SERVER_CONF" ]]; then
      p_exp=$(_twg_peer_meta "$peer" expires)
      p_lim=$(_twg_peer_meta "$peer" limit); p_lim="${p_lim%%/*}"
      p_slow=$(_twg_peer_meta "$peer" limit_slow)
      p_sp=$(_twg_peer_meta "$peer" speed)
      p_blk=$(_twg_peer_meta "$peer" blocked_by)
      [[ -n "$p_exp" ]] && exp=$p_exp
      [[ -n "$p_lim" ]] && limit=$p_lim
      [[ -n "$p_slow" ]] && slow=$p_slow
      [[ -n "$p_sp" ]] && sp=$p_sp
      [[ -n "$p_blk" ]] && { turnwg_block "$name"; continue; }
    fi
    um=$used
    if [[ "$exp" =~ ^[0-9]+$ ]] && (( now > exp )); then turnwg_block "$name"; continue; fi
    if [[ "$limit" =~ ^[0-9]+$ ]] && (( um >= limit )); then
      if [[ "$slow" =~ ^[0-9]+$ ]]; then plan+="$(_turn_wg_get_addr "$name")"$'\t'"$slow"$'\n'; turnwg_unblock "$name"; continue
      else turnwg_block "$name"; continue; fi
    fi
    turnwg_unblock "$name"
    if [[ "$sp" =~ ^[0-9]+$ ]]; then plan+="$(_turn_wg_get_addr "$name")"$'\t'"$sp"$'\n'; fi
  done
  turnwg_speed_apply "$plan"
}
_turn_wg_get_addr() { _twg_get "$1" ADDR; }

# Метка клиента awg0 по имени из awg0.conf (для пары): # key=value в блоке [Peer]
_twg_peer_meta() {  # имя ключ
  [[ -f "$SERVER_CONF" ]] || return 0
  awk -v n="$1" -v k="$2" '
    /^\[Peer\]/ { pn=""; next }
    /^#/ {
      s=$0; sub(/^#[ \t]*/, "", s); sub(/[ \t]*$/, "", s)
      if (index(s, "=") == 0) { pn=s; next }
      split(s, a, "=")
      if (pn == n && a[1] == k) { sub(/^[^=]*=/, "", s); print s; exit }
    }' "$SERVER_CONF"
}

# Эффективное значение: у пары берём из клиента awg0, иначе — локальное
_twg_eff() {  # имя ключ (верхний регистр локальной меты → ключ awg0)
  local v peer pv pkey
  v=$(_twg_get "$1" "$2")
  peer=$(_twg_get "$1" PEER)
  case "$2" in
    LIMIT) pkey=limit ;; EXPIRES) pkey=expires ;; SPEED) pkey=speed ;; LIMIT_SLOW) pkey=limit_slow ;; *) pkey="${2,,}" ;;
  esac
  if [[ -n "$peer" ]]; then pv=$(_twg_peer_meta "$peer" "$pkey"); [[ -n "$pv" ]] && { echo "${pv%%/*}"; return; }; fi
  echo "$v"
}

turnwg_install() {
  emit_script "$TURN_WG_SCRIPT" 'turnwg_run' TURN_WG_IF TURN_WG_CLIENTS TURN_WG_DIR TURN_WG_CONF TWG_H TWG_IFB TURN_STATE SERVER_CONF \
    turn_get turn_wg_clients _turn_wg_client_file _twg_get _twg_set _twg_counters turnwg_used turnwg_block turnwg_unblock \
    _turn_wg_write_conf turn_wg_apply_peers turnwg_speed_clear _twg_batch turnwg_speed_apply turnwg_run _turn_wg_get_addr _twg_peer_meta write_file || return 1
  write_unit "$TURN_WG_SVC" <<EOF
[Unit]
Description=AWG Toolza — TURN-клиенты обычного WG: срок, лимиты, скорость
After=network-online.target $TURN_WG_UNIT
[Service]
Type=oneshot
ExecStart=$TURN_WG_SCRIPT
EOF
  write_unit "$TURN_WG_TIMER" <<'EOF'
[Unit]
Description=AWG Toolza — проверка TURN-клиентов обычного WG раз в 20 секунд
[Timer]
OnBootSec=40
OnUnitActiveSec=20
AccuracySec=5
[Install]
WantedBy=timers.target
EOF
  systemctl enable --now "$TURN_WG_TIMER" &>/dev/null || true
}

# ── Пользователи wdtt/csqtt: свой пароль на клиента, управление в БД сервера ──
# csqtt — живой HTTP API панели (без перезапуска); wdtt — passwords.json + перезапуск
# (у WDTT нет HTTP-API, только Telegram-бот, поэтому правка файла и рестарт).

turn_csqtt_webpass() {  # фиксированный пароль веб-панели csqtt (для API)
  local p; p=$(turn_get csqtt_webpass)
  if [[ -z "$p" ]]; then
    p=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)
    turn_set csqtt_webpass "$p"
  fi
  echo "$p"
}

_csqtt_api() {  # METHOD PATH [JSON] — вход в панель csqtt и запрос
  local method="$1" path="$2" data="${3:-}" port cookie
  port=$(turn_csqtt_web_port)
  cookie=$(mktemp) || return 1
  curl -sk -m 8 -c "$cookie" -X POST "https://127.0.0.1:$port/api/login" \
    -H "Content-Type: application/json" \
    -d "{\"user\":\"admin\",\"pass\":\"$(turn_csqtt_webpass)\"}" -o /dev/null 2>/dev/null \
    || { rm -f "$cookie"; err "csqtt: вход в API не удался"; return 1; }
  if [[ -n "$data" ]]; then
    curl -sk -m 12 -b "$cookie" -X "$method" "https://127.0.0.1:$port$path" -H "Content-Type: application/json" -d "$data" 2>/dev/null
  else
    curl -sk -m 12 -b "$cookie" -X "$method" "https://127.0.0.1:$port$path" 2>/dev/null
  fi
  rm -f "$cookie"
}

_wdtt_edit() {  # add|del|set pass [поле значение] — правка passwords.json
  local cmd="$1" pass="$2" f="${3:-}" v="${4:-}"
  python3 - "$cmd" "$pass" "$f" "$v" <<'PY'
import json, sys, os
cmd, pass_, field, val = sys.argv[1:5]
p = "/etc/wdtt/passwords.json"
d = json.load(open(p))
pws = d.setdefault("passwords", {})
if cmd == "add":
    if pass_ in pws:
        print("exists"); sys.exit(3)
    pws[pass_] = {"device_id": "", "expires_at": 0, "down_bytes": 0, "up_bytes": 0}
elif cmd == "del":
    pws.pop(pass_, None)
elif cmd == "set":
    e = pws.setdefault(pass_, {"device_id": "", "expires_at": 0, "down_bytes": 0, "up_bytes": 0})
    if field in ("expires_at", "down_bytes", "up_bytes"):
        val = int(val)
    elif field == "is_deactivated":
        val = str(val) in ("1", "true", "True")
    e[field] = val
tmp = p + ".tmp"
json.dump(d, open(tmp, "w"), ensure_ascii=False, indent=1)
os.replace(tmp, p)
print("ok")
PY
}

# Имена пользователей WDTT: passwords.json имени не хранит — держим своё отображение
# pass→имя рядом с состоянием TURN (переживает перезапуск wdtt).
_wdtt_names_file() { echo "$TURN_DIR/wdtt-names.json"; }
_wdtt_name_set() {  # pass имя
  local f; f=$(_wdtt_names_file); mkdir -p "$TURN_DIR" 2>/dev/null
  python3 - "$f" "$1" "$2" <<'PY'
import json, sys, os
f, pw, name = sys.argv[1:4]
try: d = json.load(open(f))
except Exception: d = {}
d[pw] = name
tmp = f + ".tmp"; json.dump(d, open(tmp, "w"), ensure_ascii=False); os.replace(tmp, f)
PY
}
_wdtt_name_del() {  # pass
  local f; f=$(_wdtt_names_file); [[ -f "$f" ]] || return 0
  python3 - "$f" "$1" <<'PY'
import json, sys, os
f, pw = sys.argv[1:3]
try: d = json.load(open(f))
except Exception: d = {}
d.pop(pw, None)
tmp = f + ".tmp"; json.dump(d, open(tmp, "w"), ensure_ascii=False); os.replace(tmp, f)
PY
}

# Главный пароль варианта как пользователь (как у csqtt): у wdtt в passwords.json его
# может не быть — заведём, чтобы серверным паролем тоже можно было подключаться.
turn_user_ensure_main() {  # wdtt
  [[ "$1" == wdtt ]] || return 0
  local pw has; pw=$(turn_get wdtt_pass); [[ -n "$pw" ]] || return 0
  has=$(python3 - "$pw" <<'PY'
import json, sys
pw = sys.argv[1]
try: d = json.load(open("/etc/wdtt/passwords.json"))
except Exception: print("no"); raise SystemExit
print("yes" if pw in (d.get("passwords") or {}) else "no")
PY
)
  [[ "$has" == "no" ]] || return 0
  _wdtt_edit add "$pw" >/dev/null 2>&1 && _wdtt_name_set "$pw" "сервер"
  systemctl restart "$(_turn_unit wdtt)" &>/dev/null || true
}

turn_user_list() {  # wdtt|csqtt → TAB: pass name ip expires disabled down up sessions peer
  local mf; mf=$(_turn_user_meta_file)
  case "$1" in
    csqtt) _csqtt_api GET /api/clients | python3 -c '
import sys, json
mf = sys.argv[1]
try: meta = json.load(open(mf))
except Exception: meta = {}
try: data = json.load(sys.stdin)
except Exception: sys.exit(0)
for c in data:
    pw = str(c.get("password", ""))
    peer = (meta.get("csqtt:" + pw) or {}).get("peer", "")
    print("\t".join(str(x) for x in (pw, c.get("name", ""), c.get("ip", ""),
          c.get("expires", 0), 0 if c.get("active") else 1, c.get("down", 0), c.get("up", 0),
          c.get("active_sessions", 0), peer)))' "$mf" ;;
    wdtt) turn_user_ensure_main wdtt >/dev/null 2>&1 || true
          python3 - "$(_wdtt_names_file)" "$mf" <<'PY'
import json, sys
try: names = json.load(open(sys.argv[1]))
except Exception: names = {}
try: meta = json.load(open(sys.argv[2]))
except Exception: meta = {}
try: d = json.load(open("/etc/wdtt/passwords.json"))
except Exception: raise SystemExit(0)
devs = d.get("devices") or {}
for pw, e in (d.get("passwords") or {}).items():
    dev = e.get("device_id", ""); ip = (devs.get(dev) or {}).get("ip", "")
    name = names.get(pw, "") or dev or "—"
    peer = (meta.get("wdtt:" + pw) or {}).get("peer", "")
    print("\t".join(str(x) for x in (pw, name, ip or "—", e.get("expires_at", 0),
          1 if e.get("is_deactivated") else 0, e.get("down_bytes", 0), e.get("up_bytes", 0), 0, peer)))
PY
    ;;
  esac
}

turn_user_add() {  # wdtt|csqtt ИМЯ [дней] → печатает выданный пароль
  local v="$1" name="$2" days="${3:-0}" pass out
  [[ -n "$name" ]] || { err "Нужно имя"; return 1; }
  case "$v" in
    csqtt)
      out=$(_csqtt_api POST /api/clients "{\"name\":\"$name\",\"days\":$days}")
      pass=$(printf '%s' "$out" | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("password",""))
except Exception: print("")')
      [[ -n "$pass" ]] || { err "csqtt: не удалось создать пользователя"; return 1; }
      printf '%s\n' "$pass" ;;
    wdtt)
      pass=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 16)
      _wdtt_edit add "$pass" >/dev/null || { err "wdtt: не удалось добавить"; return 1; }
      _wdtt_name_set "$pass" "$name"
      if [[ "$days" =~ ^[0-9]+$ && "$days" -gt 0 ]]; then
        _wdtt_edit set "$pass" expires_at "$(( $(date +%s) + days * 86400 ))" >/dev/null
      fi
      systemctl restart "$(_turn_unit wdtt)" &>/dev/null || true
      printf '%s\n' "$pass" ;;
    *) err "wdtt|csqtt"; return 1 ;;
  esac
}

turn_user_del() {  # wdtt|csqtt ПАРОЛЬ
  case "$1" in
    csqtt) _csqtt_api POST /api/clients/batch-delete "{\"passwords\":[\"$2\"]}" >/dev/null ;;
    wdtt) _wdtt_edit del "$2" >/dev/null; _wdtt_name_del "$2"; systemctl restart "$(_turn_unit wdtt)" &>/dev/null || true ;;
    *) return 1 ;;
  esac
}

turn_user_toggle() {  # wdtt|csqtt ПАРОЛЬ on|off
  local act d
  if [[ "$3" == off ]]; then act=false d=1; else act=true d=0; fi
  case "$1" in
    csqtt) _csqtt_api POST /api/clients/batch-toggle "{\"passwords\":[\"$2\"],\"active\":$act}" >/dev/null ;;
    wdtt) _wdtt_edit set "$2" is_deactivated "$d" >/dev/null; systemctl restart "$(_turn_unit wdtt)" &>/dev/null || true ;;
    *) return 1 ;;
  esac
}

turn_user_extend() {  # wdtt|csqtt ПАРОЛЬ ДНЕЙ
  local days="${3:-0}"
  [[ "$days" =~ ^[0-9]+$ ]] || { err "Дней: число"; return 1; }
  case "$1" in
    csqtt) _csqtt_api POST /api/clients/batch-extend "{\"passwords\":[\"$2\"],\"days\":$days}" >/dev/null ;;
    wdtt) _wdtt_edit set "$2" expires_at "$(( $(date +%s) + days * 86400 ))" >/dev/null; systemctl restart "$(_turn_unit wdtt)" &>/dev/null || true ;;
    *) return 1 ;;
  esac
}

turn_user_reset() {  # wdtt|csqtt ПАРОЛЬ — сброс трафика
  case "$1" in
    csqtt) _csqtt_api POST /api/clients/batch-reset-traffic "{\"passwords\":[\"$2\"]}" >/dev/null ;;
    wdtt) _wdtt_edit set "$2" down_bytes 0 >/dev/null; _wdtt_edit set "$2" up_bytes 0 >/dev/null; systemctl restart "$(_turn_unit wdtt)" &>/dev/null || true ;;
    *) return 1 ;;
  esac
}

turn_user_ip() {  # wdtt|csqtt ПАРОЛЬ → IP клиента на сервере
  turn_user_list "$1" | awk -F'\t' -v p="$2" '$1 == p {print $3; exit}'
}

turn_user_link() {  # csqtt ПАРОЛЬ → родная ссылка csqtt:// для приложения csqtt
  case "$1" in
    csqtt)
      _csqtt_api GET /api/clients | python3 -c '
import sys, json
pw = sys.argv[1]
try: data = json.load(sys.stdin)
except Exception: sys.exit(1)
for c in data:
    if c.get("password") == pw:
        print(c.get("link", "")); break' "$2" ;;
    *) return 1 ;;
  esac
}

# Мета пользователей wdtt/csqtt, которой нет в их БД (пара к awg0 и т.п.):
# $TURN_DIR/user-meta.json, ключ «v:pass» → объект.
_turn_user_meta_file() { echo "$TURN_DIR/user-meta.json"; }
turn_user_meta_get() {  # v pass поле
  python3 - "$(_turn_user_meta_file)" "$1:$2" "$3" <<'PY' 2>/dev/null
import json, sys
f, k, fld = sys.argv[1:4]
try: d = json.load(open(f))
except Exception: d = {}
print((d.get(k) or {}).get(fld, "") or "")
PY
}
turn_user_meta_set() {  # v pass поле значение|-
  local f; f=$(_turn_user_meta_file); mkdir -p "$TURN_DIR" 2>/dev/null
  python3 - "$f" "$1:$2" "$3" "$4" <<'PY'
import json, sys, os
f, k, fld, val = sys.argv[1:5]
try: d = json.load(open(f))
except Exception: d = {}
e = d.setdefault(k, {})
if val == "-": e.pop(fld, None)
else: e[fld] = val
if not e: d.pop(k, None)
tmp = f + ".tmp"; json.dump(d, open(tmp, "w"), ensure_ascii=False); os.replace(tmp, f)
PY
}
turn_user_peer() {  # wdtt|csqtt ПАРОЛЬ <клиент awg0>|-
  local v="$1" pw="$2" awg="${3:-}"
  if [[ "$awg" == "-" || -z "$awg" ]]; then turn_user_meta_set "$v" "$pw" peer -; ok "Пара снята"; return 0; fi
  client_exists "$awg" || { err "Клиента awg0 $awg нет"; return 1; }
  turn_user_meta_set "$v" "$pw" peer "$awg"; ok "Пара: $awg"
}
turn_user_expire() {  # wdtt|csqtt ПАРОЛЬ дней|none
  local v="$1" pw="$2" days="${3:-}"
  if [[ "$days" == none || "$days" == 0 || -z "$days" ]]; then
    case "$v" in
      wdtt) _wdtt_edit set "$pw" expires_at 0 >/dev/null; systemctl restart "$(_turn_unit wdtt)" &>/dev/null || true ;;
      csqtt) _csqtt_api POST /api/clients/batch-extend "{\"passwords\":[\"$pw\"],\"days\":0}" >/dev/null ;;
    esac
    ok "Срок снят"; return 0
  fi
  [[ "$days" =~ ^[0-9]+$ ]] || { err "Дней: число"; return 1; }
  turn_user_extend "$v" "$pw" "$days"
}

# Полностью убрать обычный WG для TURN (wgturn0): служба, конфиг, клиенты, состояние
turn_wg_remove() {
  systemctl disable --now "$TURN_WG_UNIT" &>/dev/null || true
  _turn_wg_nat down
  rm -f "$TURN_WG_CONF"
  rm -rf "$TURN_WG_DIR"
  # Снимаем состояние WG и назначение srtp/cac напрямую (без turn_set_backend:
  # он бы перезапустил/переустановил ещё включённый srtp и пересоздал wgturn0)
  { grep -vE '^(wg_on|wg_port|wg_priv|wg_pub|srtp_backend|cac_backend)=' "$TURN_STATE" 2>/dev/null || true; } \
    | write_file "$TURN_STATE" 600 2>/dev/null || true
  ok "Обычный WG для TURN удалён (клиенты и настройки сняты)"
}

# Полностью убрать один вариант TURN: служба, бинарь, настройки и его данные
turn_remove_variant() {
  local v="${1:-}"
  _turn_is_variant "$v" || { err "Вариант: $(turn_variants)"; return 1; }
  systemctl disable --now "$(_turn_unit "$v")" &>/dev/null || true
  systemctl reset-failed "$(_turn_unit "$v")" &>/dev/null || true
  remove_unit "$(_turn_unit "$v")"
  rm -f "$(_turn_bin "$v")" 2>/dev/null || true
  ufw_delete_matching "$TURN_TAG" 2>/dev/null || true
  # Сначала выключаем вариант в состоянии — чтобы turn_wg_remove не перезапустил его
  { grep -vE "^${v}(_port|_pass|_backend|_mode|_webpass)?=" "$TURN_STATE" 2>/dev/null || true; } \
    | write_file "$TURN_STATE" 600 2>/dev/null || true
  case "$v" in
    wdtt)
      rm -rf /etc/wdtt 2>/dev/null || true
      rm -f "$(_wdtt_names_file)" 2>/dev/null || true ;;
    csqtt) rm -rf /etc/csqtt 2>/dev/null || true ;;
    srtp) turn_wg_remove ;;
  esac
  # мета (пары) пользователей этого варианта
  python3 - "$(_turn_user_meta_file)" "${v}:" <<'PY' 2>/dev/null || true
import json, sys, os
f, pref = sys.argv[1:3]
try: d = json.load(open(f))
except Exception: sys.exit(0)
for k in [k for k in d if k.startswith(pref)]: d.pop(k, None)
tmp = f + ".tmp"; json.dump(d, open(tmp, "w"), ensure_ascii=False); os.replace(tmp, f)
PY
  ok "TURN ($v) удалён полностью (служба, бинарь, настройки, пользователи)"
}
