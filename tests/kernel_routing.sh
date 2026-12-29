#!/usr/bin/env bash
# Маршрутизация туннелей на настоящем ядре: правила клиентов, «если туннель
# упал» (unreachable под маршрутом), метка и правило «РФ напрямую», «куда идёт
# адрес» — настоящими ip, ipset и iptables в отдельном сетевом пространстве.
# Запуск: unshare -rn bash tests/kernel_routing.sh dist/awg2.sh КАТАЛОГ tunnels|rudirect|rpf|exits|dns|blocks|egress|wgobf6|wgobfcli
# (или через tests/test_kernel_routing.py — он сам пропустит, если netns нет).
# shellcheck disable=SC2034  # пути — для функций awg2, подключённых через eval
set -u
LIB="$1"; T="$2"; PART="${3:-tunnels}"
src=$(cat "$LIB"); src="${src%main \"\$@\"*}"
eval "$src"
STATE_DIR="$T/state"; mkdir -p "$STATE_DIR"
LOG_FILE="$T/awg2.log"   # log_info пишет сюда; без него set -u роняет служебные пути
SERVER_CONF="$T/awg0.conf"; printf '[Interface]
Address = 10.23.45.1/24
ListenPort = 51820
' > "$SERVER_CONF"
WARP_PEERS="$T/warp.peers"; echo "10.23.45.2" > "$WARP_PEERS"
WARP_STATE="$T/warp.state"; touch "$WARP_STATE"; XRAY_STATE="$T/xray.state"; EXITS_STATE="$T/exits.state"; XRAY_PEERS="$T/xray.peers"
TUNFAIL_CONF="$T/tunnel-fail.conf"; TUNFAIL_LOG="$T/tunfail.log"; WGOBF_STATE="$T/wgobf"; VKBLOCK_CONF="$T/vk.conf"
RUDIRECT_DIR="$T/rud"; RUDIRECT_CONF="$RUDIRECT_DIR/rudirect.conf"; RUDIRECT_USER="$T/user"; RUDIRECT_LOG="$T/rud.log"
RUDIRECT_RPFSAVE="$RUDIRECT_DIR/rpf.saved"
TUNFAIL_RUN="$T/tunfail"; NETWORKD_DROPIN="$T/networkd.conf"; DNS_SYSCTL="$T/dns.sysctl"; FW_SAVED_DIR="$T/iptables"
DIAG_FWD=/proc/sys/net/ipv4/ip_forward
ipt_add() { :; }; ipt_ins() { :; }; ipt_del() { :; }; ipt_del_grep() { :; }; ipt_del_tagged() { :; }
systemctl() { return 1; }
server_exists() { return 0; }; clients_tsv() { printf 'alice	pub	10.23.45.2/32			
bob	pub	10.23.45.3/32			
'; }
xray_ru_on() { return 1; }
pass=0 fail=0
# С одним аргументом — это ok самого awg2 («√ готово»)
ok() { if (( $# < 2 )); then echo "$1"; elif eval "$2"; then echo "  OK   $1"; pass=$((pass+1)); else echo "  FAIL $1"; fail=$((fail+1)); fi; }
rg() { ip -4 route get "$1" from "$2" iif awg0 ${3:+mark $3} 2>&1; }

ip link set lo up
if [[ "$PART" == rpf ]]; then
  # Настоящий трафик: клиент и «интернет» — свои сетевые пространства
  for c in nsenter python3; do command -v "$c" &>/dev/null || { echo "ПРОПУСК rpf: нет $c"; exit 0; }; done
  unshare -n sleep 600 & CLI=$!; unshare -n sleep 600 & NET=$!; sleep 0.3
  trap 'kill $CLI $NET 2>/dev/null' EXIT
  ip link add awg0 type veth peer name c0; ip link set c0 netns "$CLI"
  ip link add eth0 type veth peer name i0; ip link set i0 netns "$NET"
  ip addr add 10.23.45.1/24 dev awg0; ip link set awg0 up
  ip addr add 203.0.113.10/24 dev eth0; ip link set eth0 up
  nsenter -t "$CLI" -n sh -c 'ip link set lo up; ip addr add 10.23.45.2/24 dev c0; ip link set c0 up; ip route add default via 10.23.45.1'
  nsenter -t "$NET" -n sh -c 'ip link set lo up; ip addr add 203.0.113.1/24 dev i0; ip link set i0 up; ip addr add 77.1.1.1/32 dev lo'
  cat > "$T/srv.py" <<'PY'
import socket
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", 443)); s.listen(8)
while True:
    c, _ = s.accept(); c.recv(4096); c.sendall(b"OK"); c.close()
PY
  cat > "$T/cl.py" <<'PY'
import socket, sys
try:
    c = socket.create_connection((sys.argv[1], 443), timeout=2); c.sendall(b"x" * 3000)
    sys.exit(0 if c.recv(10) == b"OK" else 1)
except OSError:
    sys.exit(1)
PY
  nsenter -t "$NET" -n python3 -I "$T/srv.py" & SRV=$!
  trap 'kill $CLI $NET $SRV 2>/dev/null' EXIT
  iptables -t nat -A POSTROUTING -s 10.23.45.0/24 -o eth0 -j MASQUERADE
  reach() { nsenter -t "$CLI" -n python3 -I "$T/cl.py" "$1"; }
elif [[ "$PART" == blocks ]]; then
  # Ограничения клиентов: порт 25 (почта) и «РФ мимо VPN». Клиенты за awg0 и
  # wgobf0, «интернет» — свой netns: 1.1.1.1 и российский 77.88.8.8, порты 25, 587, 443
  for c in nsenter python3 ipset; do command -v "$c" &>/dev/null || { echo "ПРОПУСК blocks: нет $c"; exit 0; }; done
  unshare -n sleep 600 & CA=$!; unshare -n sleep 600 & CW=$!; unshare -n sleep 600 & NET=$!; sleep 0.3
  trap 'kill $CA $CW $NET 2>/dev/null' EXIT
  ip link add awg0 type veth peer name c0; ip link set c0 netns "$CA"
  ip link add wgobf0 type veth peer name w0; ip link set w0 netns "$CW"
  ip link add eth0 type veth peer name i0; ip link set i0 netns "$NET"
  ip addr add 10.23.45.1/24 dev awg0; ip link set awg0 up
  ip addr add 10.66.66.1/24 dev wgobf0; ip link set wgobf0 up
  ip addr add 203.0.113.10/24 dev eth0; ip link set eth0 up
  nsenter -t "$CA" -n sh -c 'ip link set lo up; ip addr add 10.23.45.2/24 dev c0; ip link set c0 up; ip route add default via 10.23.45.1'
  nsenter -t "$CW" -n sh -c 'ip link set lo up; ip addr add 10.66.66.2/24 dev w0; ip link set w0 up; ip route add default via 10.66.66.1'
  nsenter -t "$NET" -n sh -c 'ip link set lo up; ip addr add 203.0.113.1/24 dev i0; ip link set i0 up
    ip addr add 1.1.1.1/32 dev lo; ip addr add 77.88.8.8/32 dev lo; ip route add 10.0.0.0/8 via 203.0.113.10'
  iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
  # Как PostUp сервера: ACCEPT первым в FORWARD — правила в mangle и ip rule от него не зависят
  iptables -I FORWARD 1 -i awg0 -j ACCEPT; iptables -I FORWARD 1 -i wgobf0 -j ACCEPT
  cat > "$T/srv.py" <<'PY'
import socket, sys, threading
def serve(host, port):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind((host, port)); s.listen(16)
    while True:
        c, _ = s.accept(); c.sendall(b"HI"); c.close()
for spec in sys.argv[1:]:
    h, p = spec.rsplit(":", 1)
    threading.Thread(target=serve, args=(h, int(p)), daemon=True).start()
threading.Event().wait()
PY
  cat > "$T/conn.py" <<'PY'
import socket, sys, time
t = time.time()
try:
    c = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=3); r = c.recv(2); c.close()
    print("OK" if r == b"HI" else "BAD", round(time.time() - t, 2))
except socket.timeout:
    print("TIMEOUT", round(time.time() - t, 2))
except OSError as e:
    print("ERR", round(time.time() - t, 2), e.strerror)
PY
  nsenter -t "$NET" -n python3 -I "$T/srv.py" 1.1.1.1:25 1.1.1.1:587 1.1.1.1:443 77.88.8.8:443 & S1=$!
  python3 -I "$T/srv.py" 10.23.45.1:25 & S2=$!            # почта самого сервера — её не трогаем
  trap 'kill $CA $CW $NET $S1 $S2 2>/dev/null' EXIT
  sleep 0.5
  cn() { nsenter -t "$1" -n python3 -I "$T/conn.py" "$2" "$3"; }
  sh_cn() { python3 -I "$T/conn.py" "$1" "$2"; }           # сам сервер
elif [[ "$PART" == egress ]]; then
  # Адрес выхода: клиенты за awg0 и wgobf0, у сервера основной 203.0.113.10 и
  # вторые: 203.0.113.20 (тот же шлюз) и 198.51.100.20 (свой шлюз 198.51.100.1 —
  # другой MAC на том же проводе). «Хостер» пускает адрес только через его шлюз.
  # Сайты отвечают, с какого адреса к ним пришли; 77.88.8.8 — «РФ»
  for c in nsenter python3 ipset curl; do command -v "$c" &>/dev/null || { echo "ПРОПУСК egress: нет $c"; exit 0; }; done
  unshare -n sleep 600 & CA=$!; unshare -n sleep 600 & CW=$!; unshare -n sleep 600 & NET=$!; sleep 0.3
  trap 'kill $CA $CW $NET 2>/dev/null' EXIT
  ip link add awg0 mtu 1300 type veth peer name c0; ip link set c0 netns "$CA"
  ip link add wgobf0 type veth peer name w0; ip link set w0 netns "$CW"
  ip link add eth0 type veth peer name i0; ip link set i0 netns "$NET"
  ip addr add 10.23.45.1/24 dev awg0; ip link set awg0 up
  ip addr add 10.66.66.1/24 dev wgobf0; ip link set wgobf0 up
  # Как на Ubuntu и Debian (systemd): убрали первый адрес сети — остальные остаются
  echo 1 > /proc/sys/net/ipv4/conf/eth0/promote_secondaries
  ip addr add 203.0.113.10/24 dev eth0; ip addr add 203.0.113.20/24 dev eth0; ip addr add 198.51.100.20/24 dev eth0
  ip link set eth0 up; ip route add default via 203.0.113.1
  nsenter -t "$CA" -n sh -c 'ip link set lo up; ip addr add 10.23.45.2/24 dev c0; ip link set c0 up; ip route add default via 10.23.45.1'
  nsenter -t "$CW" -n sh -c 'ip link set lo up; ip addr add 10.66.66.2/24 dev w0; ip link set w0 up; ip route add default via 10.66.66.1'
  nsenter -t "$NET" -n sh -c 'ip link set lo up; ip addr add 203.0.113.1/24 dev i0; ip link set i0 up
    ip link add link i0 name gw2 type macvlan mode bridge && ip addr add 198.51.100.1/24 dev gw2 && ip link set gw2 up
    ip addr add 9.9.9.9/32 dev lo; ip addr add 77.88.8.8/32 dev lo
    for f in all i0 gw2; do echo 1 > /proc/sys/net/ipv4/conf/$f/arp_ignore; echo 0 > /proc/sys/net/ipv4/conf/$f/rp_filter; done
    ip link show gw2 >/dev/null' || { echo "ПРОПУСК egress: нет macvlan"; exit 0; }
  nsenter -t "$NET" -n sh -c 'iptables -A INPUT -i i0 -s 198.51.100.0/24 -j DROP; iptables -A INPUT -i gw2 -s 203.0.113.0/24 -j DROP
    iptables -t mangle -A PREROUTING -s 203.0.113.10'
  printf 'PORT=1\nWG_PORT=2\nNET=10.66.66.0/24\n' > "$WGOBF_STATE"
  iptables -t nat -A POSTROUTING -s 10.23.45.0/24 -o eth0 -j MASQUERADE
  iptables -t nat -A POSTROUTING -s 10.66.66.0/24 ! -o wgobf0 -j MASQUERADE
  echo 1 > /proc/sys/net/ipv4/ip_forward
  cat > "$T/srv.py" <<'PY'
import socket, sys, threading
def http(host, port):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind((host, port)); s.listen(16)
    while True:
        c, a = s.accept(); threading.Thread(target=talk, args=(c, a[0]), daemon=True).start()
def talk(c, ip):
    # Одно соединение — сколько угодно запросов: проверяется и уже открытое
    try:
        while c.recv(4096):
            c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s" % (len(ip), ip.encode()))
    except OSError:
        pass
def udp():
    # Ответ больше MTU клиента и с запретом дробления: сервер шлёт ICMP «нужно дробить»
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.IPPROTO_IP, 10, 3); s.bind(("9.9.9.9", 9000))
    while True:
        try:
            _, a = s.recvfrom(100)
            s.sendto(a[0].encode(), a); s.sendto(b"x" * 1400, a)
        except OSError:
            pass
if "9.9.9.9:80" in sys.argv:
    threading.Thread(target=udp, daemon=True).start()
for spec in sys.argv[1:]:
    h, p = spec.rsplit(":", 1); threading.Thread(target=http, args=(h, int(p)), daemon=True).start()
threading.Event().wait()
PY
  # Долгое соединение клиента: по строке на запрос — адрес, который увидел сайт, или DEAD
  cat > "$T/long.py" <<'PY'
import socket, time
c = socket.create_connection(("9.9.9.9", 80), timeout=1)
while True:
    try:
        c.sendall(b"GET / HTTP/1.1\r\n\r\n"); print(c.recv(4096).decode().rsplit("\n", 1)[1], flush=True)
    except OSError:
        print("DEAD", flush=True); break
    time.sleep(0.2)
PY
  nsenter -t "$NET" -n python3 -I "$T/srv.py" 9.9.9.9:80 77.88.8.8:80 & S1=$!
  python3 -I "$T/srv.py" 0.0.0.0:2222 & S2=$!               # «SSH» сервера — на всех адресах
  trap 'kill $CA $CW $NET $S1 $S2 ${L1:-} 2>/dev/null' EXIT
  sleep 0.5
  see() { nsenter -t "$1" -n curl -s --max-time 2 "http://$2/" || echo NO; }              # кого видит сайт
  knock() { if nsenter -t "$NET" -n curl -s --max-time 1 "http://$1:2222/" >/dev/null; then echo OPEN; else echo CLOSED; fi; }
  udp_see() { nsenter -t "$1" -n python3 -I -c 'import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(1); s.sendto(b"?", ("9.9.9.9", 9000)); print(s.recv(99).decode())'; }
  # Пакеты с основного адреса, которые увидел «интернет», с прошлого вызова
  from_main() { nsenter -t "$NET" -n iptables -t mangle -L PREROUTING -v -n -x -Z | awk '$0 ~ /203\.0\.113\.10 / {print $1}'; }
elif [[ "$PART" == dns ]]; then
  # Шифрованный DNS: клиенты за awg0 и за wgobf0 (WG + обфускатор), «интернет» — свой
  # netns: его DNS на 1.1.1.1 отвечает «LEAK», а dnscrypt сервера на 127.0.2.1 — «DNSCRYPT»
  for c in nsenter python3; do command -v "$c" &>/dev/null || { echo "ПРОПУСК dns: нет $c"; exit 0; }; done
  unshare -n sleep 600 & CA=$!; unshare -n sleep 600 & CW=$!; unshare -n sleep 600 & NET=$!; sleep 0.3
  trap 'kill $CA $CW $NET 2>/dev/null' EXIT
  ip link add awg0 type veth peer name c0; ip link set c0 netns "$CA"
  ip link add eth0 type veth peer name i0; ip link set i0 netns "$NET"
  ip addr add 10.23.45.1/24 dev awg0; ip link set awg0 up
  ip addr add 203.0.113.10/24 dev eth0; ip link set eth0 up; ip route add default via 203.0.113.1
  sysctl -qw net.ipv4.ip_forward=1
  nsenter -t "$CA" -n sh -c 'ip link set lo up; ip addr add 10.23.45.2/24 dev c0; ip link set c0 up; ip route add default via 10.23.45.1'
  nsenter -t "$NET" -n sh -c 'ip link set lo up; ip addr add 203.0.113.1/24 dev i0; ip link set i0 up; ip addr add 1.1.1.1/32 dev lo'
  iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
  wgobf_link() {  # wgobf0 и его клиент — заново (обфускатор подняли после DNS)
    ip link del wgobf0 2>/dev/null
    ip link add wgobf0 type veth peer name w0; ip link set w0 netns "$CW"
    ip addr add 10.66.66.1/24 dev wgobf0; ip link set wgobf0 up
    nsenter -t "$CW" -n sh -c 'ip link set lo up; ip addr add 10.66.66.2/24 dev w0; ip link set w0 up; ip route add default via 10.66.66.1'
  }
  wgobf_link
  cat > "$T/dns.py" <<'PY'
import socket, sys, threading
host, tag = sys.argv[1], sys.argv[2].encode()
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind((host, 53))
if len(sys.argv) > 3:          # «интернет»: ещё и DoT на 853
    t = socket.socket(); t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); t.bind((host, 853)); t.listen(8)
    threading.Thread(target=lambda: [t.accept()[0].close() for _ in iter(int, 1)], daemon=True).start()
# Ответ «интернета» и dnscrypt — настоящий DNS-пакет (dnsmasq его принимает);
# признак откуда ответ — последний байт A-записи: 1 — DNSCRYPT, 2 — LEAK
ANS = {b"DNSCRYPT": 1, b"LEAK": 2}[tag]
while True:
    q, a = u.recvfrom(512)
    end = q.index(b"\x00", 12) + 5
    rr = b"\xc0\x0c\x00\x01\x00\x01\x00\x00\x01\x2c\x00\x04" + bytes([10, 0, 0, ANS])
    u.sendto(q[:2] + b"\x81\x80" + q[4:6] + b"\x00\x01\x00\x00\x00\x00" + q[12:end] + rr, a)
PY
  cat > "$T/q.py" <<'PY'
import socket, sys
kind = sys.argv[1]
try:
    if kind == "dot":
        socket.create_connection(("1.1.1.1", 853), timeout=2).close(); print("DOT-OPEN")
    else:
        # настоящий DNS-запрос A-записи example.com; ответ: последний байт A-записи = источник
        qry = b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00" + b"\x07example\x03com\x00\x00\x01\x00\x01"
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.settimeout(2); u.sendto(qry, ("1.1.1.1", 53))
        d, a = u.recvfrom(512)
        src = {1: "DNSCRYPT", 2: "LEAK"}.get(d[-1], "UNKNOWN")
        print(src, "1.1.1.1")
except OSError as e:
    print("NO", type(e).__name__)
PY
  nsenter -t "$NET" -n python3 -I "$T/dns.py" 1.1.1.1 LEAK dot & S1=$!
  python3 -I "$T/dns.py" 127.0.2.1 DNSCRYPT & S2=$!
  trap 'kill $CA $CW $NET $S1 $S2 2>/dev/null' EXIT
  sleep 0.5
  q() { nsenter -t "$1" -n python3 -I "$T/q.py" "$2"; }
  eval "$(sed -n '/^ipt_add() {/,/^}/p;/^ipt_ins() {/,/^}/p;/^ipt_del() {/,/^}/p;/^ipt_del_tagged() {/,/^}/p;/^ipt_del_grep() {/,/^}/p' "$LIB")"
  DNS_PROXY_ADDR=127.0.2.1 DNS_PROXY_PORT=53
  DNS_PROXY_STATE="$T/dns.state"; : > "$DNS_PROXY_STATE"
  dns_installed() { [[ -f "$DNS_PROXY_STATE" ]]; }   # «DNS настроен» — без пакета на стенде
  unit_active() { return 0; }                        # dnsmasq «жив»
  # Схема «dnsmasq перед dnscrypt»: клиентский DNAT → dnsmasq 127.0.2.2:5354 → dnscrypt 127.0.2.1:53
  DNSMASQ_ADDR=127.0.2.2 DNSMASQ_PORT=5354 DNSMASQ_CONF="$T/dnsmasq.conf"
  DNSMASQ_SET4=awg2-dom-direct
  # Конфиг — настоящей функцией модуля: домен direct.list попадает в ipset=
  mkdir -p "$RUDIRECT_USER"; echo "example.com" > "$RUDIRECT_USER/direct.list"
  dnsmasq_write_conf
  ipset create "$DNSMASQ_SET4" hash:ip family inet timeout "$DNSMASQ_TTL" -exist 2>/dev/null || true
  dnsmasq -C "$DNSMASQ_CONF" --pid-file="$T/dnsmasq.pid" --keep-in-foreground </dev/null >"$T/dnsmasq.log" 2>&1 & DM=$!
  trap 'kill $CA $CW $NET $S1 $S2 $DM 2>/dev/null' EXIT
  sleep 1
else
  ip tuntap add mode tun dev awg0; ip addr add 10.23.45.1/24 dev awg0; ip link set awg0 up
  ip link add eth0 type veth peer name eth0p; ip addr add 203.0.113.10/24 dev eth0; ip link set eth0 up; ip link set eth0p up
fi
ip route add default via 203.0.113.1 dev eth0
echo 1 > /proc/sys/net/ipv4/ip_forward
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 2 > "$f" 2>/dev/null; done
mkwarp() { ip tuntap add mode tun dev warp0; ip addr add 172.16.0.2/32 dev warp0; ip link set warp0 up; }

if [[ "$PART" == tunnels ]]; then
echo "── напрямую (по умолчанию) ──"
mkwarp; rt_up warp0 200 "$WARP_PEERS"
ok "клиент WARP — в warp0" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev warp0"* ]]'
ok "клиент без туннеля — eth0" '[[ "$(rg 1.1.1.1 10.23.45.3)" == *"dev eth0"* ]]'
ok "клиент WARP → сосед по VPN — по awg0, мимо туннеля" '[[ "$(rg 10.23.45.3 10.23.45.2)" == *"dev awg0"* ]]'
ok "сосед → клиент WARP — по awg0" '[[ "$(rg 10.23.45.2 10.23.45.3)" == *"dev awg0"* ]]'
ok "правило «к клиентам — по main» одно и после повторного подъёма" \
  'rt_fw_up warp0; [[ "$(ip rule show | grep -c "to 10.23.45.0/24 lookup main suppress_prefixlength 0")" == 1 ]]'
echo "NET=10.24.0.0/24" > "$WGOBF_STATE"; rt_fw_up warp0; rm -f "$WGOBF_STATE"
ok "подсети обфускатора без маршрута в main — правило есть, но пропускает дальше (в туннель)" \
  'grep -q "to 10.24.0.0/24 lookup main" <<< "$(ip rule show)" && [[ "$(rg 10.24.0.5 10.23.45.2)" == *"dev warp0"* ]]'
ok "rt_table_live видит живой маршрут" 'rt_table_live 200'
ok "_tunfail_rule_tables читает таблицу из ip rule show" '[[ "$(_tunfail_rule_tables)" == 200 ]]'
ok "ip rule show: «lookup 200» в конце строки (на этом держатся проверки)" 'grep -qE "lookup 200$" <<< "$(ip rule show)"'
ip link del warp0
ok "WARP упал (устройство пропало): маршрут ушёл сам — клиент идёт напрямую (eth0)" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev eth0"* ]]'
rt_down warp0 200
ok "rt_down в «напрямую» снимает правила" '! grep -q "lookup 200" <<< "$(ip rule show)"'

echo "── РФ напрямую: метка и правило 90 ──"
mkwarp; rt_up warp0 200 "$WARP_PEERS"
_rud_ip_rule_on || ip rule add fwmark "$RUDIRECT_MARK" lookup main priority "$RUDIRECT_PRIO"
ok "правило 90 найдено проверкой _rud_ip_rule_on" '_rud_ip_rule_on'
ok "помеченный пакет клиента WARP — мимо туннеля (eth0)" '[[ "$(rg 77.88.8.8 10.23.45.2 0x52550000)" == *"dev eth0"* ]]'
ok "метка с чужими младшими битами (wg-quick 0xca6c) — тоже мимо туннеля" '[[ "$(rg 77.88.8.8 10.23.45.2 0x5255ca6c)" == *"dev eth0"* ]]'
ok "без метки — в туннель" '[[ "$(rg 77.88.8.8 10.23.45.2)" == *"dev warp0"* ]]'
ok "чужая метка — в туннель" '[[ "$(rg 77.88.8.8 10.23.45.2 0x00010000)" == *"dev warp0"* ]]'

echo "── блокировать ──"
echo "warp=block" > "$TUNFAIL_CONF"
rt_fail_route 200
ok "«недоступно» лежит под живым маршрутом — трафик по-прежнему в warp0" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev warp0"* ]]'
ok "ip route show: «unreachable default metric 4096» (на этом держится tunfail_held)" 'grep -q "^unreachable default" <<< "$(ip route show table 200)"'
ip link del warp0
r=$(rg 1.1.1.1 10.23.45.2)
ok "WARP упал сам (устройство пропало, rt_down ещё не было) — клиент без маршрута: $r" '[[ "$r" == *"No route to host"* || "$r" == *"nreachable"* ]]'
ok "…а сеть России у него — напрямую" '[[ "$(rg 77.88.8.8 10.23.45.2 0x52550000)" == *"dev eth0"* ]]'
ok "клиент без туннеля не задет" '[[ "$(rg 1.1.1.1 10.23.45.3)" == *"dev eth0"* ]]'
rt_down warp0 200
ok "rt_down в «блокировать»: правило осталось, таблица — «недоступно»" 'grep -q "lookup 200" <<< "$(ip rule show)" && ! rt_table_live 200 && tunfail_held warp'
mkwarp; rt_up warp0 200 "$WARP_PEERS"
ok "WARP вернулся — клиент снова в warp0" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev warp0"* ]]'
ok "правило клиента одно (без дублей)" '(( $(ip rule show | grep -c "lookup 200") == 1 ))'
ip link del warp0; rt_down warp0 200
rm -f "$WARP_STATE"; rt_down warp0 200
ok "выключили руками (состояния нет) — отпущен напрямую" '! grep -q "lookup 200" <<< "$(ip rule show)" && [[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev eth0"* ]]'

echo "── сторож после перезагрузки ──"
touch "$WARP_STATE"; tunfail_guard_run >/dev/null
ok "WARP включён, не поднялся — сторож удержал клиента" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"No route"* ]]'
ip tuntap add mode tun dev tun0; ip addr add 198.18.0.1/30 dev tun0; ip link set tun0 up
rt_up tun0 100 -
ok "поднят tun2socks — удержание WARP снято, клиент в tun0" '! grep -q "lookup 200" <<< "$(ip rule show)" && [[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev tun0"* ]]'
tunfail_guard_run >/dev/null
ok "сторож при живом tun2socks WARP не держит" '! grep -q "lookup 200" <<< "$(ip rule show)"'
rt_down tun0 100; ip link del tun0

echo "── правила клиентов пропали или меняются на ходу ──"
rm -f "$TUNFAIL_CONF"; touch "$WARP_STATE"; mkwarp
for i in $(seq 1 300); do echo "10.77.$((i / 200)).$((i % 200 + 1))"; done > "$WARP_PEERS"; echo "10.23.45.2" >> "$WARP_PEERS"
rt_up warp0 200 "$WARP_PEERS"
ip rule flush; ip rule add lookup main priority 32766; ip rule add lookup default priority 32767   # как systemd-networkd при перезапуске
ok "правила снёс systemd-networkd — клиент WARP пошёл бы с адреса сервера" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev eth0"* ]]'
tunfail_guard_run >/dev/null
ok "сторож вернул правила и в режиме «напрямую»" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev warp0"* ]] && (( $(ip rule show | grep -c "lookup 200") == 301 ))'
ok "…и правило «к клиентам — по main»" 'grep -q "to 10.23.45.0/24 lookup main" <<< "$(ip rule show)"'
ip monitor rule > "$T/mon" 2>/dev/null & M=$!; sleep 0.3
echo "10.23.45.3" >> "$WARP_PEERS"; rt_up warp0 200 "$WARP_PEERS"; sleep 0.3; kill "$M" 2>/dev/null
ok "повторный подъём со списком на одного больше: прежние правила не снимались ни на миг" \
  '! grep -q "^Deleted.*lookup 200" "$T/mon" && [[ "$(rg 1.1.1.1 10.23.45.3)" == *"dev warp0"* ]]'
echo "10.23.45.3" > "$WARP_PEERS"; rt_rules_file "$WARP_PEERS" 200
ok "300 клиентов сняли разом — лишних правил не осталось" \
  '(( $(ip rule show | grep -c "lookup 200") == 1 )) && [[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev eth0"* ]]'
for i in $(seq 1 400); do ip rule add from "10.78.$((i / 200)).$((i % 200 + 1))" lookup 200 priority 200; done
rt_rules_clear 200
ok "rt_rules_clear снимает и 401 правило" '! grep -q "lookup 200" <<< "$(ip rule show)"'
echo "warp=block" > "$TUNFAIL_CONF"; rt_up warp0 200 "$WARP_PEERS"
ip monitor route > "$T/mon" 2>/dev/null & M=$!; sleep 0.3
rt_down warp0 200; sleep 0.3; kill "$M" 2>/dev/null
ok "«блокировать»: выключение на миг таблицу не опустошает (unreachable не снимается)" '! grep -q "^Deleted unreachable" "$T/mon" && tunfail_held warp'
ip link del warp0
echo "10.23.45.2" > "$WARP_PEERS"; tunfail_guard_run >/dev/null
ok "удержание: снятый клиент отпущен, добавленный удержан" \
  '[[ "$(rg 1.1.1.1 10.23.45.3)" == *"dev eth0"* && "$(rg 1.1.1.1 10.23.45.2)" == *"No route"* ]]'
elif [[ "$PART" == rudirect ]]; then
mkwarp; rt_up warp0 200 "$WARP_PEERS"
mkdir -p "$RUDIRECT_DIR" "$RUDIRECT_USER"
for b in $(seq 0 255); do for c in 0 64 128 192; do echo "77.$b.$c.0/18"; done; done > "$RUDIRECT_DIR/ru.list"
echo "77.88.8.0/24" > "$RUDIRECT_USER/tunnel.list"; echo "5.255.255.5" > "$RUDIRECT_USER/direct.list"
_rud_set ON 1
echo "── РФ напрямую на настоящих ipset, iptables и ip rule ──"
rudirect_run apply; rc=$?; ok "apply: код 0" '(( rc == 0 ))'
ok "набор: сеть России, свой адрес, исключение nomatch" 'ipset test awg2-ru 77.1.1.1 2>/dev/null && ipset test awg2-ru 5.255.255.5 2>/dev/null && ! ipset test awg2-ru 77.88.8.8 2>/dev/null'
ok "правила: метка для awg0 и wgobf0, правило 90" 'rudirect_rules_ok && (( $(iptables-save -t mangle | grep -c awg2-rudirect) == 2 ))'
_rud_rule "$WGOBF_IF"; iptables -t mangle -D PREROUTING "${RUDIRECT_RULE[@]}"
ok "без метки wgobf0 состояние неисправно" '! rudirect_rules_ok'
rudirect_run heal >/dev/null
ok "таймер возвращает обе метки" 'rudirect_rules_ok && (( $(iptables-save -t mangle | grep -c awg2-rudirect) == 2 ))'
ok "сводка: $(rudirect_summary)" '[[ "$(rudirect_summary)" == "сетей РФ 1024, своих напрямую 1, через туннель 1" ]]'
rudirect_run apply >/dev/null
ok "повтор apply — без дублей правил" '(( $(iptables-save -t mangle | grep -c awg2-rudirect) == 2 && $(ip rule show | grep -c "fwmark 0x52550000") == 1 ))'
echo "── Домены direct.list, наполненные dnsmasq: отдельный набор ──"
ipset create awg2-dom-direct hash:ip family inet timeout 86400 -exist
ipset add awg2-dom-direct 10.10.10.10 -exist
rudirect_run apply >/dev/null
ok "набор доменов — правило на awg0 и wgobf0: всего 4 правила" \
  '(( $(iptables-save -t mangle | grep -c "match-set awg2-dom-direct") == 2 )) && rudirect_rules_ok'
out=$(diag_route alice 10.10.10.10)
ok "куда идёт: адрес из набора доменов — rudirect (dnsmasq): $out" \
  '[[ "$out" == *$'"'"'\trudirect\teth0\t'"'"'*"домен"* ]]'
_rud_rule_dom "$AWG_IF"; _rud_del_rule "${RUDIRECT_RULE_DOM[@]}"
ok "правило набора доменов пропало — состояние неисправно" '! rudirect_rules_ok'
rudirect_run heal >/dev/null
ok "таймер вернул правило набора доменов" '(( $(iptables-save -t mangle | grep -c "match-set awg2-dom-direct") == 2 )) && rudirect_rules_ok'
echo "── Таймер доменов: резолв на сервере, работает и без DNS ──"
v=$(_rud_entry_norm '*.example.net')
ok "*.example.net нормализуется в example.net" '[[ "$v" == example.net ]]'
echo "example.com" >> "$RUDIRECT_USER/direct.list"
getent() { [[ "$1" == ahostsv4 ]] && printf '%s  STREAM %s\n' "$([[ "$2" == www.example.com ]] && echo 93.184.216.35 || echo 93.184.216.34)" "$2"; }
rudirect_run domains >/dev/null
unset -f getent
ok "домен direct.list резолвнут сервером и попал в набор" 'ipset test awg2-dom-direct 93.184.216.34 2>/dev/null'
ok "www-поддомен тоже резолвнут (расширенный резолв)" 'ipset test awg2-dom-direct 93.184.216.35 2>/dev/null'
echo "── Набор не переживает ребут: apply создаёт его заново ──"
for dev in "$AWG_IF" "$WGOBF_IF"; do _rud_rule_dom "$dev"; _rud_del_rule "${RUDIRECT_RULE_DOM[@]}"; done
ipset destroy awg2-dom-direct
rudirect_run apply >/dev/null
ok "apply создал набор доменов и правило без DNS-состояния" \
  'ipset list -n awg2-dom-direct &>/dev/null && (( $(iptables-save -t mangle | grep -c "match-set awg2-dom-direct") == 2 ))'
ok "счётчики читаются: $(rudirect_counters)" '[[ "$(rudirect_counters)" =~ ^[0-9]+\ [0-9]+$ ]]'
# Много клиентов в туннелях — длинный «ip rule show»: при pipefail «… | grep -q»
# ловил SIGPIPE и правило «пропадало»
for i in $(seq 1 250); do ip rule add from "10.99.$((i / 200)).$((i % 200 + 1))" lookup 300 priority 300; done
f=0; for i in $(seq 1 40); do rudirect_rules_ok || f=$((f + 1)); done
ok "250 правил клиентов, pipefail — правила на месте 40 раз из 40 (ложных: $f)" '(( f == 0 ))'
f=0; for i in $(seq 1 40); do tunfail_held warp && f=$((f + 1)); done
ok "…и удержание WARP не мерещится" '(( f == 0 ))'
while ip rule del lookup 300 2>/dev/null; do :; done
echo "── свои списки: широкая подсеть, домены ──"
cp "$RUDIRECT_USER/tunnel.list" "$T/tl"; cp "$RUDIRECT_USER/direct.list" "$T/dl"
printf '77.90.0.0/16\nbank.example\n' >> "$RUDIRECT_USER/tunnel.list"; echo "77.90.1.1" >> "$RUDIRECT_USER/direct.list"
getent() { [[ "$2" == bank.example ]] && echo "77.91.5.5 STREAM bank.example"; }
rudirect_run apply
ok "«через туннель» 77.90.0.0/16 действует, хотя в списке РФ сети уже" \
  '! ipset test awg2-ru 77.90.200.1 2>/dev/null && ipset test awg2-ru 77.89.200.1 2>/dev/null'
ok "…а свой адрес «напрямую» внутри неё — напрямую" 'ipset test awg2-ru 77.90.1.1 2>/dev/null'
ok "сводка без вычеркнутых сетей: $(rudirect_summary)" '[[ "$(rudirect_summary)" == "сетей РФ 1020, своих напрямую 2, через туннель 3" ]]'
ok "домен «через туннель» — исключён" '! ipset test awg2-ru 77.91.5.5 2>/dev/null'
getent() { return 2; }; rudirect_run apply
ok "DNS молчит (сбой, загрузка раньше сети) — исключение по прошлому адресу осталось" '! ipset test awg2-ru 77.91.5.5 2>/dev/null'
unset -f getent; cp "$T/tl" "$RUDIRECT_USER/tunnel.list"; cp "$T/dl" "$RUDIRECT_USER/direct.list"; rudirect_run apply
ok "домен убрали из списка — забыт и его адрес" 'ipset test awg2-ru 77.91.5.5 2>/dev/null'
echo "── Куда идёт адрес (ядро) ──"
rudirect_on() { [[ "$(_rud_get ON)" == 1 ]]; }
out=$(diag_route alice 77.1.1.1); ok "сеть России — rudirect: $out" '[[ "$out" == *$'"'"'\trudirect\teth0\t'"'"'* ]]'
_rud_set TG 1; rudirect_run apply >/dev/null
out=$(diag_route alice 149.154.167.51)
ok "Telegram напрямую: подсети Telegram в наборе, адрес Telegram — rudirect «Telegram напрямую»: $out" \
  'ipset test awg2-ru 149.154.167.51 2>/dev/null && [[ "$out" == *$'"'"'\trudirect\teth0\t'"'"'*"Telegram напрямую"* ]]'
_rud_set TG 0; rudirect_run apply >/dev/null
out=$(diag_route alice 149.154.167.51); ok "…выключили — Telegram снова через WARP" '[[ "$out" == *$'"'"'\twarp\twarp0\t'"'"'* ]]'
out=$(diag_route alice 77.88.8.8); ok "исключение — через WARP: $out" '[[ "$out" == *$'"'"'\twarp\twarp0\t'"'"'* ]]'
out=$(diag_route alice 1.1.1.1); ok "прочее — через WARP" '[[ "$out" == *$'"'"'\twarp\t'"'"'* ]]'
out=$(diag_route bob 1.1.1.1); ok "клиент без туннеля — direct: $out" '[[ "$out" == *$'"'"'\tdirect\teth0\t'"'"'* ]]'
echo "warp=block" > "$TUNFAIL_CONF"; rt_fail_route 200; ip link del warp0; rt_down warp0 200
out=$(diag_route alice 1.1.1.1); ok "WARP упал, «блокировать» — held: $out" '[[ "$out" == *$'"'"'\theld\t'"'"'* ]]'
out=$(diag_route alice 77.1.1.1); ok "…сеть России у удержанного — rudirect" '[[ "$out" == *$'"'"'\trudirect\t'"'"'* ]]'
echo 0 > /proc/sys/net/ipv4/ip_forward
out=$(diag_route alice 1.1.1.1); ok "пересылка выключена — none с подсказкой: $out" '[[ "$out" == *$'"'"'\tnone\t'"'"'*ip_forward* ]]'
echo 1 > /proc/sys/net/ipv4/ip_forward
_rud_set ON 0; rudirect_run off
ok "off: правила и наборы сняты" '! ipset list -n awg2-ru &>/dev/null && ! ipset list -n awg2-dom-direct &>/dev/null && ! grep -q awg2-rudirect <<< "$(iptables-save -t mangle)" && ! grep -q fwmark <<< "$(ip rule show)"'
elif [[ "$PART" == rpf ]]; then
echo "── РФ напрямую: настоящий трафик и строгий rp_filter на аплинке ──"
mkwarp; rt_up warp0 200 "$WARP_PEERS"
mkdir -p "$RUDIRECT_DIR" "$RUDIRECT_USER"
for b in $(seq 0 255); do for c in 0 64 128 192; do echo "77.$b.$c.0/18"; done; done > "$RUDIRECT_DIR/ru.list"
rpf() { cat "/proc/sys/net/ipv4/conf/$1/rp_filter"; }
echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter; echo 1 > /proc/sys/net/ipv4/conf/eth0/rp_filter
ok "без «РФ напрямую» сеть России — в WARP (выхода у него нет): ответа нет" '! reach 77.1.1.1'
_rud_set ON 1; rudirect_run apply; rc=$?
ok "apply: код 0, rp_filter на eth0 строгий → мягкий" '(( rc == 0 )) && [[ "$(rpf eth0)" == 2 ]] && grep -q "rp_filter на eth0: строгий → мягкий" "$RUDIRECT_LOG"'
ok "клиент в WARP получил ответ из сети России напрямую" 'reach 77.1.1.1'
echo 1 > /proc/sys/net/ipv4/conf/eth0/rp_filter
ok "rp_filter снова строгий — ответа нет (то, что ломало сайты РФ)" '! reach 77.1.1.1'
ok "…правила не на месте" '! rudirect_rules_ok'
out=$(diag_route alice 77.1.1.1); ok "куда идёт: подсказка про rp_filter: $out" '[[ "$out" == *$'"'"'\tnone\teth0\t'"'"'*rp_filter* ]]'
rudirect_run heal
ok "таймер вернул мягкий — ответ есть" '[[ "$(rpf eth0)" == 2 ]] && rudirect_rules_ok && reach 77.1.1.1'
out=$(diag_route alice 77.1.1.1); ok "куда идёт: снова rudirect" '[[ "$out" == *$'"'"'\trudirect\teth0\t'"'"'* ]]'
echo 1 > /proc/sys/net/ipv4/conf/all/rp_filter; echo 0 > /proc/sys/net/ipv4/conf/eth0/rp_filter
ok "all=1, eth0=0 — тоже строгий" '! rudirect_rules_ok && ! reach 77.1.1.1'
rudirect_run heal
ok "…починен (eth0=2 сильнее all=1) — ответ есть" '[[ "$(rpf eth0)" == 2 ]] && rudirect_rules_ok && reach 77.1.1.1'
echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter; echo 1 > /proc/sys/net/ipv4/conf/eth0/rp_filter
out=$(diag_route bob 77.1.1.1); ok "клиент без туннеля при строгом — rudirect без подсказки (обратный путь и так eth0)" '[[ "$out" == *$'"'"'\trudirect\teth0\t'"'"'* ]]'
rudirect_run off
ok "выключение «РФ напрямую» вернуло rp_filter eth0 на прежнее значение (1)" '[[ "$(rpf eth0)" == 1 ]] && [[ ! -e "$RUDIRECT_RPFSAVE" ]]'
elif [[ "$PART" == blocks ]]; then
echo "── Почта: порт 25 клиентов закрыт ──"
SMTPBLOCK_FLAG="$T/smtpblock"
ok "до включения порт 25 у клиентов открыт" '[[ "$(cn "$CA" 1.1.1.1 25)" == OK* && "$(cn "$CW" 1.1.1.1 25)" == OK* ]]'
touch "$SMTPBLOCK_FLAG"; smtpblock_run apply
ok "закрыт: клиент AWG и клиент обфускатора не открывают порт 25" \
  '[[ "$(cn "$CA" 1.1.1.1 25)" != OK* && "$(cn "$CW" 1.1.1.1 25)" != OK* ]]'
ok "587 и 443 (почтовые приложения, сайты) работают" '[[ "$(cn "$CA" 1.1.1.1 587)" == OK* && "$(cn "$CW" 1.1.1.1 443)" == OK* ]]'
ok "почта самого сервера (его адрес) клиенту доступна" '[[ "$(cn "$CA" 10.23.45.1 25)" == OK* ]]'
ok "свой трафик сервера на 25 не трогается" '[[ "$(sh_cn 1.1.1.1 25)" == OK* ]]'
ok "правила на месте (smtpblock_rules_ok), повтор apply — без дублей" \
  'smtpblock_rules_ok && smtpblock_run apply && [[ "$(iptables -t mangle -S PREROUTING | grep -c awg2-smtpblock)" == 2 ]]'
iptables -t mangle -D PREROUTING -i wgobf0 -p tcp --dport 25 -m addrtype ! --dst-type LOCAL -m comment --comment awg2-smtpblock -j DROP
ok "правило сбросили — heal видит и возвращает" '! smtpblock_rules_ok && smtpblock_run heal && smtpblock_rules_ok && [[ "$(cn "$CW" 1.1.1.1 25)" != OK* ]]'
rm -f "$SMTPBLOCK_FLAG"; smtpblock_run heal
ok "выключили — правила сняты, порт 25 снова открыт" \
  '! grep -q awg2-smtpblock <<< "$(iptables-save -t mangle)" && [[ "$(cn "$CA" 1.1.1.1 25)" == OK* ]]'

echo "── РФ мимо VPN: клиентам отказ в сетях России ──"
RUBLOCK_DIR="$T/rublock"; RUBLOCK_CONF="$RUBLOCK_DIR/rublock.conf"; RUBLOCK_LOG="$T/rublock.log"
mkdir -p "$RUBLOCK_DIR"; printf '77.88.0.0/18\n5.255.255.0/24\n' > "$RUBLOCK_DIR/ru.list"
ok "до включения сеть России у клиента открыта" '[[ "$(cn "$CA" 77.88.8.8 443)" == OK* ]]'
_rublock_set ON 1; _rublock_apply
r=$(cn "$CA" 77.88.8.8 443)
ok "клиент AWG: сеть России — сразу отказ, а не ожидание: $r" '[[ "$r" == ERR* ]] && (( $(cut -d" " -f2 <<< "$r" | tr -d .) < 100 ))'
ok "клиент обфускатора: тоже отказ" '[[ "$(cn "$CW" 77.88.8.8 443)" == ERR* ]]'
ok "не Россия (1.1.1.1) — как обычно" '[[ "$(cn "$CA" 1.1.1.1 443)" == OK* && "$(cn "$CW" 1.1.1.1 443)" == OK* ]]'
ok "свой трафик сервера в сеть России не трогается" '[[ "$(sh_cn 77.88.8.8 443)" == OK* ]]'
# Клиент в туннеле (WARP: правило 200 и маршрут в warp0) — отказ раньше туннеля
ip tuntap add mode tun dev warp0; ip addr add 172.16.0.2/32 dev warp0; ip link set warp0 up
ip route add default dev warp0 table 200; ip rule add from 10.23.45.2 lookup 200 priority 200
ok "клиент в туннеле (WARP) — тоже сразу отказ: правило раньше туннелей, а 1.1.1.1 уходит в туннель" \
  '[[ "$(cn "$CA" 77.88.8.8 443)" == ERR* && "$(ip -4 route get 1.1.1.1 from 10.23.45.2 iif awg0 2>&1)" == *"dev warp0"* ]]'
ip rule del from 10.23.45.2 lookup 200 priority 200; ip link del warp0
ok "правила на месте (rublock_rules_ok), повтор apply — без дублей" \
  'rublock_rules_ok && _rublock_apply && [[ "$(grep -c "fwmark 0x52420000/0xffff0000 prohibit" <<< "$(ip rule show)")" == 1 ]]'
ip rule del fwmark 0x52420000/0xffff0000 prohibit priority 85
# Отказ — ICMP, а их частоту ядро ограничивает (на клиента ~1 в секунду после запаса):
# здесь важно «не открылось», мгновенность проверена на первом соединении
ok "правило маршрутизации пропало — rublock_rules_ok видит, heal возвращает" \
  '! rublock_rules_ok && rublock_run heal && rublock_rules_ok && [[ "$(cn "$CA" 77.88.8.8 443)" != OK* ]]'
_rublock_set ON 0; rublock_run heal
ok "выключили — правила и набор сняты, сеть России снова открыта" \
  '! ipset list -n awg2-rublock &>/dev/null && ! grep -q 0x52420000 <<< "$(ip rule show)" && [[ "$(cn "$CA" 77.88.8.8 443)" == OK* ]]'
elif [[ "$PART" == egress ]]; then
echo "── Адрес выхода: клиенты видны со второго адреса, сервер — с основного ──"
EGRESS_DIR="$T/egress"; EGRESS_CONF="$EGRESS_DIR/egress.conf"; EGRESS_LOG="$T/egress.log"; EGRESS_SCRIPT="$T/egress.sh"
EGRESS_SVC="http://9.9.9.9/"; XRAY_CHECK_URL="http://9.9.9.9/"; WGOBF_CLIENTS="$T/none"; CERT_STATE="$T/none"; XRAY_CONF="$T/none"
write_unit() { cat > "$T/$1"; }; remove_unit() { :; }; networkd_keep_rules() { :; }
client_files() { :; }; web_conf_get() { :; }; wgobf_installed() { return 0; }
# Тот же путь, что на сервере: правила ставит записанный служебный скрипт
heal() { bash "$EGRESS_SCRIPT" heal; }
A=203.0.113.10 B=203.0.113.20 B2=198.51.100.20
both() { echo "$(see "$CA" 9.9.9.9) $(see "$CW" 9.9.9.9)"; }
ok "до включения оба клиента видны с основного адреса" '[[ "$(both)" == "$A $A" ]]'
ok "список: основной и два вторых ($(egress_rows | tr "\t\n" " ;"))" '[[ "$(egress_rows | tr "\t\n" " ;")" == "$A eth0 main;$B2 eth0 free;$B eth0 free;" ]]'
ok "основной адрес как второй — отказ, ничего не изменилось" '! egress_enable $A &>"$T/o" && grep -q "основной адрес" "$T/o" && ! egress_on'
ok "адреса нет на сервере — отказ" '! egress_enable 203.0.113.99 &>"$T/o" && grep -q "на сервере нет" "$T/o" && ! egress_on'
nsenter -t "$CA" -n python3 -I "$T/long.py" > "$T/long" & L1=$!; sleep 0.6
ok "долгое соединение открыто с основного адреса" '[[ "$(tail -1 "$T/long")" == $A ]]'
r=0; egress_enable $B > "$T/o" 2>&1 || r=$?
ok "включение: выход с $B, шлюз сервера, служебный скрипт записан" \
  '(( r == 0 )) && [[ "$(_egress_get ADDR) $(_egress_get GW)" == "$B " && -x "$EGRESS_SCRIPT" ]] || { cat "$T/o" "$EGRESS_LOG"; false; }'
from_main >/dev/null
ok "клиент AWG и клиент обфускатора видны с $B" '[[ "$(both)" == "$B $B" ]]'
ok "UDP — тоже (а «нужно дробить» от сервера — ниже, в счёте пакетов)" '[[ "$(udp_see "$CA")" == $B ]]'
sleep 2
ok "открытое до включения соединение оборвано, а не живёт с основного адреса" '[[ "$(tail -1 "$T/long")" == DEAD ]]'
n=$(from_main); ok "ни одного пакета с основного адреса за это время: $n" '[[ "$n" == 0 ]]'
ok "сам сервер — с основного адреса" '[[ "$(curl -s --max-time 2 http://9.9.9.9/)" == $A ]]'
ok "вход: основной открыт, второй закрыт, на пинг не отвечает" \
  '[[ "$(knock $A)" == OPEN && "$(knock $B)" == CLOSED ]] && ! nsenter -t "$NET" -n ping -c1 -W1 $B &>/dev/null'
ok "правила на месте, повтор — без дублей" \
  'egress_rules_ok && bash "$EGRESS_SCRIPT" apply && egress_rules_ok && [[ "$(iptables-save | grep -c awg2-egress)" == 5 ]]'
# awg0 перезапустили или другая программа поставила свой NAT первым
iptables -t nat -I POSTROUTING 1 -s 10.23.45.0/24 -o eth0 -j MASQUERADE
ok "чужой MASQUERADE встал раньше — это видно, и сторож возвращает SNAT на место" \
  '! egress_rules_ok && heal && egress_rules_ok && [[ "$(see "$CA" 9.9.9.9)" == $B ]]'
iptables -t nat -D POSTROUTING -s 10.23.45.0/24 -o eth0 -j MASQUERADE
iptables-save -t nat | grep -v awg2-egress | iptables-restore
ok "стёрли только NAT — соединение с основного адреса не живёт (вторая защита)" '[[ "$(see "$CA" 9.9.9.9)" == NO ]]'
iptables-save -t mangle | grep -v awg2-egress | iptables-restore
nsenter -t "$CA" -n python3 -I "$T/long.py" > "$T/long" & L1=$!; sleep 0.6
heal; sleep 2
ok "правила стёрты целиком — вернулись; что успело уйти с основного адреса, оборвано" \
  '[[ "$(head -1 "$T/long") $(tail -1 "$T/long")" == "$A DEAD" && "$(see "$CA" 9.9.9.9)" == $B ]]'
# После перезагрузки порядок адресов бывает другим
ip addr del $A/24 dev eth0; ip addr add $A/24 dev eth0; ip route replace default via 203.0.113.1
ok "второй адрес стал первым — Endpoint клиентов всё равно основной" \
  '[[ "$(ip -4 -o addr show dev eth0 | awk "NR == 1 {print \$4}")" != $A/24 && "$(egress_probe)" == ok && "$(public_ip)" == $A && "$(_egress_main)" == $A ]]'
echo "── адрес пропал: клиенты остановлены, основной не показан ──"
# До сторожа — до минуты: сосед ещё помнит, где был адрес, и ответы приходят
from_main >/dev/null; ip addr del $B/24 dev eth0; ip route replace default via 203.0.113.1
o="$(both) $(udp_see "$CA" 2>/dev/null)"; n=$(from_main)
ok "сразу после пропажи, до сторожа, основной не виден: $o, пакетов с него $n" '[[ " $o " != *" $A "* && "$n" == 0 ]]'
heal; from_main >/dev/null
ok "оба клиента без интернета, отметка для бота есть" '[[ "$(both)" == "NO NO" ]] && egress_lost'
n=$(from_main); ok "с основного адреса не ушло ничего: $n" '[[ "$n" == 0 ]]'
ok "к соседям и к самому серверу клиент ходит" \
  'nsenter -t "$CA" -n ping -c1 -W1 10.66.66.2 &>/dev/null && [[ "$(nsenter -t "$CA" -n curl -s --max-time 2 http://10.23.45.1:2222/)" == 10.23.45.2 ]]'
ok "«куда идёт адрес» говорит, почему" '[[ "$(diag_route alice 9.9.9.9)" == *held*"адреса выхода"* ]]'
ok "проверка бота: lost" '[[ "$(egress_probe)" == lost ]]'
ip addr add $B/24 dev eth0; heal
ok "адрес вернулся — клиенты снова с него, отметка снята" '[[ "$(both)" == "$B $B" && -z "$(_egress_get LOST)" && "$(egress_probe)" == ok ]]'
echo "── второй адрес со своим шлюзом, «РФ напрямую» и туннель ──"
r=0; egress_enable $B2 > "$T/o" 2>&1 || r=$?
ok "шлюз найден сам, прежний адрес сменён" '(( r == 0 )) && [[ "$(_egress_get ADDR) $(_egress_get GW)" == "$B2 198.51.100.1" ]] || { cat "$T/o" "$EGRESS_LOG"; false; }'
ok "оба клиента видны с $B2, пробных правил не осталось" \
  '[[ "$(both)" == "$B2 $B2" ]] && ! grep -qE "lookup 204|^5:" <<< "$(ip rule show)"'
ok "сервер — с основного; прямой выход Xray (сокет с адресом выхода) — с $B2" \
  '[[ "$(curl -s --max-time 2 http://9.9.9.9/)" == $A && "$(curl -s --max-time 2 --interface $B2 http://9.9.9.9/)" == $B2 ]]'
# Клиент в туннеле (WARP) и «РФ напрямую»: метка и правило 90, как ставит rudirect
ip tuntap add mode tun dev warp0; ip addr add 172.16.0.2/32 dev warp0; ip link set warp0 up
ip route add default dev warp0 table 200; ip rule add from 10.23.45.2 lookup 200 priority 200
iptables -t mangle -A PREROUTING -i awg0 -d 77.88.0.0/16 -j MARK --set-xmark "$RUDIRECT_MARK"; ip rule add fwmark "$RUDIRECT_MARK" lookup main priority 90
echo 1 > /proc/sys/net/ipv4/conf/eth0/rp_filter; bash "$EGRESS_SCRIPT" apply
ok "клиент в WARP: зарубежное — в туннель, РФ — с $B2 (и при строгом rp_filter)" \
  '[[ "$(rg 9.9.9.9 10.23.45.2)" == *"dev warp0"* && "$(see "$CA" 77.88.8.8)" == $B2 ]]'
ip rule del from 10.23.45.2 lookup 200 priority 200; ip link del warp0
# Перезапуск systemd-networkd снимает чужие правила: до сторожа клиент упирается в чужой шлюз
from_main >/dev/null
ip rule flush; ip rule add lookup main priority 32766; ip rule add lookup default priority 32767; ip rule add fwmark "$RUDIRECT_MARK" lookup main priority 90
ok "правила маршрутов слетели — клиент без интернета, но не с основного адреса" '[[ "$(see "$CA" 9.9.9.9)" == NO && "$(from_main)" == 0 ]]'
ok "сторож вернул" '! egress_rules_ok && heal && egress_rules_ok && [[ "$(see "$CA" 9.9.9.9) $(see "$CA" 77.88.8.8)" == "$B2 $B2" ]]'
from_main >/dev/null; ip addr del $B2/24 dev eth0
o="$(both) $(see "$CA" 77.88.8.8)"; n=$(from_main)
ok "свой шлюз, до сторожа: основной не виден: $o, пакетов с него $n" '[[ " $o " != *" $A "* && "$n" == 0 ]]'
heal; from_main >/dev/null
ok "адрес пропал: стоит и обычный трафик, и «РФ напрямую»" '[[ "$(see "$CA" 9.9.9.9) $(see "$CA" 77.88.8.8)" == "NO NO" && "$(from_main)" == 0 ]]'
ip addr add $B2/24 dev eth0; heal
ok "вернулся — работают" '[[ "$(see "$CA" 9.9.9.9) $(see "$CA" 77.88.8.8)" == "$B2 $B2" ]]'
ok "указан неверный шлюз — отказ, прежняя настройка работает" \
  '! egress_enable $B2 198.51.100.77 &>"$T/o" && grep -q "не выйти" "$T/o" && [[ "$EGRESS_WHY" == nopath && "$(see "$CA" 9.9.9.9)" == $B2 ]]'
ok "вход можно открыть и закрыть" 'egress_close off &>/dev/null; o=$(knock $B2); egress_close on &>/dev/null; [[ "$o" == OPEN && "$(knock $B2)" == CLOSED ]]'
echo "── выключение ──"
egress_disable > "$T/o" 2>&1
ok "клиенты снова с основного, правил, маршрутов и меток не осталось" \
  '[[ "$(both)" == "$A $A" ]] && ! grep -q awg2-egress <<< "$(iptables-save)" \
   && ! grep -qE "^(5|89|29[7-9]):" <<< "$(ip rule show)" && [[ -z "$(ip route show table 203 2>/dev/null)" ]]'
echo "── у адреса уже своё правило на сервере (netplan, cloud-init, хостер) ──"
# Сам сервер выходит с адреса по этому правилу, а клиентов оно не касается
ip route add default via 198.51.100.1 dev eth0 table 178; ip rule add from $B2 lookup 178 priority 100
ok "с адреса сервер выходит и без Тулзы" '[[ "$(curl -s --max-time 2 --interface $B2 http://9.9.9.9/)" == $B2 ]]'
r=0; egress_enable $B2 > "$T/o" 2>&1 || r=$?
ok "свой шлюз замечен, клиенты видны с $B2" \
  '(( r == 0 )) && [[ "$(_egress_get GW)" == 198.51.100.1 && "$(both)" == "$B2 $B2" ]] || { cat "$T/o"; both; false; }'
ok "неверный шлюз и при таком правиле — отказ" '! egress_enable $B2 198.51.100.77 &>"$T/o" && [[ "$EGRESS_WHY" == nopath && "$(both)" == "$B2 $B2" ]]'
egress_disable &>/dev/null
ip rule add from 10.23.45.0/24 lookup 178 priority 299
ok "маршрут клиентов уже задан вручную — отказ с номером правила" \
  '! egress_enable $B2 &>"$T/o" && grep -q "10.23.45.0/24.*299.*lookup 178" "$T/o" && ! egress_on && grep -q "^299:" <<< "$(ip rule show)"'
ip rule del priority 299; ip rule del priority 100; ip route flush table 178
elif [[ "$PART" == dns ]]; then
echo "── Шифрованный DNS: перехват с awg0 и wgobf0 на настоящем трафике ──"
ok "без перехвата DNS клиента обфускатора уходит в интернет открыто, DoT открыт" \
  '[[ "$(q "$CW" dns)" == "LEAK 1.1.1.1" && "$(q "$CW" dot)" == DOT-OPEN ]]'
_rud_set ON 1            # «РФ напрямую» включено — цель DNAT это dnsmasq
dns_rules_down; dns_rules_up
ok "клиент AWG: запрос на 1.1.1.1 ответил dnscrypt сервера, адрес ответа — 1.1.1.1" '[[ "$(q "$CA" dns)" == "DNSCRYPT 1.1.1.1" ]]'
ok "клиент WG + обфускатора: то же — DNS не уходит открыто" '[[ "$(q "$CW" dns)" == "DNSCRYPT 1.1.1.1" ]]'
ok "dnsmasq: адрес example.com из ответа клиенту попал в awg2-dom-direct" 'ipset test awg2-dom-direct 10.0.0.1 2>/dev/null'
ok "DoT (853) закрыт у обоих" '[[ "$(q "$CA" dot)" == NO* && "$(q "$CW" dot)" == NO* ]]'
ok "правила перехвата на месте (dns_rules_ok)" 'dns_rules_ok'
# Старая версия: перехват был только на awg0 — сторож увидит дыру и доставит правила
iptables -t nat -D PREROUTING -i wgobf0 -p udp --dport 53 -j DNAT --to-destination 127.0.2.2:5354 -m comment --comment awg2-dns
ok "правила wgobf0 нет (обновление со старой версии) — dns_rules_ok это видит" '! dns_rules_ok'
dns_rules_up
ok "dns_rules_up доставил его — снова dnscrypt, без дублей" \
  '[[ "$(q "$CW" dns)" == "DNSCRYPT 1.1.1.1" && "$(iptables -t nat -S PREROUTING | grep -c "wgobf0.*dport 53")" == 2 ]]'
# Обфускатор подняли уже после DNS: правила на wgobf0 стоят без интерфейса
ip link del wgobf0; dns_rules_down; dns_rules_up; wgobf_link
# route_localnet нового интерфейса на сервере ставит udev из файла sysctl
if declare -F _dns_sysctl_write >/dev/null; then _dns_sysctl_write; ok "файл sysctl — по интерфейсам, без «all»" \
  'grep -qx -- "-net.ipv4.conf.wgobf0.route_localnet=1" "$DNS_SYSCTL" && ! grep -q "conf.all" "$DNS_SYSCTL"'; fi
ok "wgobf0 появился после включения DNS — перехват сразу работает" '[[ "$(q "$CW" dns)" == "DNSCRYPT 1.1.1.1" && "$(q "$CW" dot)" == NO* ]]'
echo "── службы сервера на 127.0.0.1 снаружи закрыты ──"
# Пакет на 127.0.0.1:10808 — готовым заголовком через шлюз: сам отправитель такой адрес наружу не выпустит
cat > "$T/lo.py" <<'PY'
import socket, struct, sys
src, gw = sys.argv[1:3]
udp = struct.pack(">HHHH", 40000, 10808, 8 + len(src), 0) + src.encode()
ip = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 1, 0, 64, 17, 0, socket.inet_aton(src), socket.inet_aton("127.0.0.1"))
socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW).sendto(ip + udp, (gw, 0))
PY
python3 -I -c 'import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.1", 10808))
while True: print(s.recv(99).decode(), file=open(sys.argv[1], "a"), flush=True)' "$T/lo.got" & S3=$!
trap 'kill $CA $CW $NET $S1 $S2 $S3 2>/dev/null' EXIT
lo_try() {  # netns свой_адрес шлюз — дошло ли до службы на 127.0.0.1
  : > "$T/lo.got"; nsenter -t "$1" -n python3 -I "$T/lo.py" "$2" "$3"; sleep 0.3; [[ -s "$T/lo.got" ]] && echo OPEN || echo NO
}
sleep 0.3
sysctl -qw net.ipv4.conf.eth0.route_localnet=1
ok "проба верная: с route_localnet на eth0 служба на 127.0.0.1 снаружи видна" '[[ "$(lo_try "$NET" 203.0.113.1 203.0.113.10)" == OPEN ]]'
sysctl -qw net.ipv4.conf.eth0.route_localnet=0
ok "сосед по сети хостера (eth0) — нет" '[[ "$(lo_try "$NET" 203.0.113.1 203.0.113.10)" == NO ]]'
ok "клиент AWG и клиент обфускатора — нет" '[[ "$(lo_try "$CA" 10.23.45.2 10.23.45.1)" == NO && "$(lo_try "$CW" 10.66.66.2 10.66.66.1)" == NO ]]'
ok "…а их DNS перехвачен по-прежнему" '[[ "$(q "$CA" dns)" == "DNSCRYPT 1.1.1.1" && "$(q "$CW" dns)" == "DNSCRYPT 1.1.1.1" ]]'
echo "net.ipv4.conf.all.route_localnet=1" > "$DNS_SYSCTL"; sysctl -qw net.ipv4.conf.all.route_localnet=1
_dns_sysctl_write
ok "обновление со старой версии: «all» снят, перехват работает" \
  '[[ "$(cat /proc/sys/net/ipv4/conf/all/route_localnet)" == 0 && "$(q "$CA" dns)" == "DNSCRYPT 1.1.1.1" ]]'
for r in "-t mangle -D PREROUTING -i awg0 -p tcp --dport 853 -j DROP" "-D INPUT -i wgobf0 -d 127.0.2.1 -p tcp --dport 53 -j ACCEPT" \
         "-t nat -D PREROUTING -i awg0 -p tcp --dport 53 -j DNAT --to-destination $(dns_target)"; do
  iptables $r -m comment --comment awg2-dns
  ok "сброшено «${r:0:44}…» — dns_rules_ok видит" '! dns_rules_ok'
  dns_rules_up
done
ok "…и всё снова на месте" 'dns_rules_ok'
dns_rules_down
ok "выключили DNS — правила сняты, клиенты снова ходят к своему DNS" \
  '! grep -q awg2-dns <<< "$(iptables-save)" && [[ "$(q "$CW" dns)" == "LEAK 1.1.1.1" && "$(q "$CW" dot)" == DOT-OPEN ]]'
mkdir -p "$FW_SAVED_DIR"; SAVED="$T/clean.v4"
{ echo "*mangle"; echo ":PREROUTING ACCEPT [0:0]"; echo "-A PREROUTING -s 192.0.2.7/32 -m comment --comment awg2-dns-mine -j DROP"; echo COMMIT; } > "$SAVED"
{ sed '$d' "$SAVED"; echo '-A PREROUTING -m set --match-set awg2-vk dst -m addrtype ! --dst-type LOCAL -m comment --comment awg2-vkblock -j DROP'
  echo '[5:300] -A PREROUTING -i awg0 -p tcp -m tcp --dport 853 -m comment --comment "awg2-dns" -j DROP'; echo COMMIT; } > "$FW_SAVED_DIR/rules.v4"
ok "сохранённые правила с набором, которого нет, iptables-restore не принимает" '! iptables-restore --test < "$FW_SAVED_DIR/rules.v4" 2>/dev/null'
fw_saved_forget awg2-vkblock awg2-dns
ok "после выключения функций их строк там нет, чужие на месте — файл принимается" \
  'cmp -s "$FW_SAVED_DIR/rules.v4" "$SAVED" && iptables-restore --test < "$FW_SAVED_DIR/rules.v4"'
echo "── Fallback: dnsmasq упал — DNS напрямую в dnscrypt (только dns_rules_up) ──"
unit_active() { return 1; }          # dnsmasq не работает
dns_rules_up
ok "dnsmasq не работает — DNAT переключён прямо в dnscrypt, старых правил нет" \
  '[[ "$(iptables -t nat -S PREROUTING | grep "dport 53" | grep -c "127.0.2.1:53")" == 4 ]] \
   && [[ "$(iptables -t nat -S PREROUTING | grep -c "127.0.2.2:5354")" == 0 ]] && dns_rules_ok'
unit_active() { return 0; }          # служба вернулась
dns_rules_up
ok "dnsmasq вернулся — DNAT снова через dnsmasq, правил на dnscrypt нет" \
  '[[ "$(iptables -t nat -S PREROUTING | grep "dport 53" | grep -c "127.0.2.2:5354")" == 4 ]] \
   && [[ "$(iptables -t nat -S PREROUTING | grep -c "127.0.2.1:53")" == 0 ]] && dns_rules_ok'
_rud_set ON 0; dns_rules_down; dns_rules_up
ok "«РФ напрямую» выключено — DNAT снова прямо в dnscrypt, правила на месте" \
  '[[ "$(iptables -t nat -S PREROUTING | grep "dport 53" | grep -c "127.0.2.1:53")" == 4 ]] && dns_rules_ok'
dns_rules_down
ok "выключили DNS — правила сняты, клиенты снова ходят к своему DNS" \
  '! grep -q awg2-dns <<< "$(iptables-save)" && [[ "$(q "$CW" dns)" == "LEAK 1.1.1.1" && "$(q "$CW" dot)" == DOT-OPEN ]]'
elif [[ "$PART" == emit ]]; then
echo "── Служебные скрипты: нужные символы встроены, под set -u не падают ──"
DNS_PERSIST_SCRIPT="$T/dns-persist.sh"; DNS_HEALTH_SCRIPT="$T/dns-health.sh"; RUDIRECT_SCRIPT="$T/rudirect.sh"
write_unit() { printf '%s\n' "$1" >> "$T/units.list"; cat >/dev/null; }
systemctl() { return 0; }
_dns_emit_helpers
_rudirect_emit
ok "awg-dns-persist знает DNSMASQ_ADDR" 'grep -q "DNSMASQ_ADDR=" "$DNS_PERSIST_SCRIPT"'
ok "awg-dns-healthcheck знает DNSMASQ_UNIT" 'grep -q "DNSMASQ_UNIT=" "$DNS_HEALTH_SCRIPT"'
ok "awg2-rudirect знает RUDIRECT_RPFSAVE" 'grep -q "RUDIRECT_RPFSAVE=" "$RUDIRECT_SCRIPT"'
ok "awg2-rudirect знает набор доменов" 'grep -q "DNSMASQ_SET4=" "$RUDIRECT_SCRIPT"'
sed 's/^dns_persist_run$/dns_rules_up/' "$DNS_PERSIST_SCRIPT" > "$T/dns-up.sh"
bash "$T/dns-up.sh"; rc=$?
ok "dns_rules_up из служебного скрипта: код 0, без unbound variable" '(( rc == 0 ))'
sed -e "s|/var/lib/awg2/rudirect|$T/rud|g" -e "s|/etc/awg2/rudirect|$T/rudusr|g" -e "s|/var/log/awg2-rudirect.log|$T/rud.log|g" "$RUDIRECT_SCRIPT" > "$T/rud-off.sh"
bash "$T/rud-off.sh" off; rc=$?
ok "rudirect_run off из служебного скрипта: код 0, без unbound variable" '(( rc == 0 ))'
ok "служба и таймер доменов записаны" \
  'grep -qx "awg2-rudirect-update-domains.service" "$T/units.list" && grep -qx "awg2-rudirect-update-domains.timer" "$T/units.list"'
printf 'ON=1\n' > "$T/rud/rudirect.conf"
ipset create awg2-ru hash:net -exist
bash "$T/rud-off.sh" domains; rc=$?
ok "rudirect_run domains из служебного скрипта: код 0" '(( rc == 0 ))'
echo "── Порядок включения/выключения: dnsmasq и DNAT ──"
LOG="$T/order.log"; : > "$LOG"
RUDIRECT_SCRIPT="$T/fake-rud.sh"; printf '#!/bin/bash\nexit 0\n' > "$RUDIRECT_SCRIPT"; chmod +x "$RUDIRECT_SCRIPT"
RUDIRECT_DIR="$T/rud2"; RUDIRECT_CONF="$RUDIRECT_DIR/rudirect.conf"; RUDIRECT_USER="$T/user"
remove_unit() { :; }; _rudirect_emit() { :; }; need_cmds() { return 0; }
server_exists() { return 0; }; rublock_on() { return 1; }; _rud_log() { :; }
dns_installed() { return 0; }
_real_dm_down=$(declare -f dnsmasq_down)   # настоящая — до подмены стабом
dnsmasq_up() { echo dnsmasq_up >> "$LOG"; }
dnsmasq_down() { echo dnsmasq_down >> "$LOG"; }
dns_rules_down() { echo dns_rules_down >> "$LOG"; }
dns_rules_up() { echo dns_rules_up >> "$LOG"; }
rudirect_abroad() { return 1; }
_saved_ok=$(declare -f ok)
ok() { :; }                       # UI-вызовы внутри enable/disable
rudirect_enable
eval "$_saved_ok"
ok "включение: dnsmasq_up раньше переключения DNAT" '[[ "$(tr "\n" " " < "$LOG")" == "dnsmasq_up dns_rules_down dns_rules_up " ]]'
: > "$LOG"
ok() { :; }
rudirect_disable
eval "$_saved_ok"
ok "выключение: DNAT на dnscrypt раньше остановки dnsmasq" '[[ "$(tr "\n" " " < "$LOG")" == "dns_rules_down dns_rules_up dnsmasq_down " ]]'
ok "выключение: флаг «РФ напрямую» снят" '! grep -qx "ON=1" "$RUDIRECT_CONF"'
echo "── Остановка dnsmasq: юнит и конфиг не остаются ──"
eval "$_real_dm_down"             # вернуть настоящую функцию после стаба
remove_unit() { echo "remove_unit $*" >> "$LOG"; }
DNSMASQ_CONF="$T/dm.conf"; : > "$DNSMASQ_CONF"
DNSMASQ_UNIT=awg2-dnsmasq.service; DNSMASQ_SET4=awg2-dom-x
dnsmasq_down
ok "dnsmasq_down снимает юнит awg2-dnsmasq и конфиг" \
  'grep -q "remove_unit awg2-dnsmasq.service" "$LOG" && [[ ! -e "$DNSMASQ_CONF" ]]'
echo "── Правка списков: restart только при смене доменов ──"
RUDIRECT_DIR="$T/rud3"; RUDIRECT_CONF="$RUDIRECT_DIR/rudirect.conf"; RUDIRECT_USER="$T/user3"
mkdir -p "$RUDIRECT_USER"; echo "example.com" > "$RUDIRECT_USER/direct.list"; _rud_set ON 1
DNSMASQ_CONF="$T/dm3.conf"; DNSMASQ_SET4=awg2-dom-chg
dnsmasq_write_conf
LOG="$T/restart.log"; : > "$LOG"
dnsmasq_healthy() { return 0; }
dnsmasq_up() { echo up >> "$LOG"; }
dnsmasq_refresh
ok "домены не менялись — dnsmasq не перезапускается" '[[ ! -s "$LOG" ]]'
echo "5.6.7.8" >> "$RUDIRECT_USER/direct.list"
dnsmasq_refresh
ok "добавили только IP — dnsmasq не перезапускается" '[[ ! -s "$LOG" ]]'
echo "example.org" >> "$RUDIRECT_USER/direct.list"
dnsmasq_refresh
ok "добавили домен — ровно один перезапуск" '[[ "$(grep -c up "$LOG")" == 1 ]]'
_rud_set ON 0; ipset destroy "$DNSMASQ_SET4" 2>/dev/null || true
echo "── Сторож: заглохшие таймеры heal и domains ──"
RUDIRECT_DIR="$T/wd"; RUDIRECT_CONF="$RUDIRECT_DIR/rudirect.conf"; mkdir -p "$RUDIRECT_DIR"; printf 'ON=1\n' > "$RUDIRECT_CONF"
LOG="$T/wd.log"; : > "$LOG"
rudirect_on() { return 0; }
timer_heal() { echo "heal $*" >> "$LOG"; }
systemctl() { echo "systemctl $*" >> "$LOG"; }
touch -d '-4 hours' "$RUDIRECT_DIR/heal" "$RUDIRECT_DIR/domains"
rudirect_watchdog
ok "заглохшие heal и domains перезапущены" \
  'grep -q "heal awg2-rudirect-update.timer" "$LOG" && grep -q "heal awg2-rudirect-update-domains.timer" "$LOG"'
ok "домены: служба таймера тоже запущена" 'grep -q "systemctl start --no-block awg2-rudirect-update-domains.service" "$LOG"'
: > "$LOG"
touch "$RUDIRECT_DIR/heal" "$RUDIRECT_DIR/domains"
rudirect_watchdog
ok "живые таймеры сторож не трогает" '[[ ! -s "$LOG" ]]'
echo "── Сборка dnsmasq без ipset: домены только серверным резолвом ──"
mkdir -p "$T/fakebin"
printf '#!/bin/bash\necho "Dnsmasq version 2.91  Copyright"\necho "Compile time options: IPv6 DHCP no-Lua TFTP conntrack nftset"\n' > "$T/fakebin/dnsmasq"
chmod +x "$T/fakebin/dnsmasq"
PATH="$T/fakebin:$PATH" dnsmasq_can_ipset; rc=$?
ok "сборка без ipset распознана" '(( rc != 0 ))'
PATH="$T/fakebin:$PATH" dnsmasq_wanted; rc=$?
ok "без ipset dnsmasq не нужен (цель — dnscrypt)" '(( rc != 0 ))'
out=$(PATH="$T/fakebin:$PATH" dnsmasq_mode)
ok "режим доменов без ipset — no-ipset" '[[ "$out" == no-ipset ]]'
ok "рабочая сборка с ipset распознана" 'dnsmasq_can_ipset'
unit_active() { return 0; }
out=$(dnsmasq_mode)
ok "режим доменов с ipset и живой службой — dnsmasq" '[[ "$out" == dnsmasq ]]'
ok "rudirect_units перечисляет пять юнитов" '[[ "$(rudirect_units | wc -w)" == 5 ]]'
RUDIRECT_USER="$T/user3"
out=$(_rud_dom_hosts | tr "\n" " ")
ok "резолв домена включает www-поддомен: $out" '[[ "$out" == *"www.example.com"* ]]'
elif [[ "$PART" == order ]]; then
echo "── A2: при включении «РФ напрямую» правило раньше метки ──"
OLOG="$T/a2.log"; : > "$OLOG"; RULE_ADDED=0
ip() {
  case "$1 $2" in
    "rule show") (( RULE_ADDED )) && printf '90:\tfrom all fwmark 0x52550000/0xffff0000 lookup main\n' ;;
    "rule add") RULE_ADDED=1; echo "ip rule add $*" >> "$OLOG" ;;
    "-4 route") echo "default via 203.0.113.1 dev eth0" ;;
    *) : ;;
  esac
}
iptables() {
  [[ " $* " == *" -C "* ]] && return 1
  [[ " $* " == *" -I "* ]] && echo "iptables $*" >> "$OLOG"
  return 0
}
_rud_rules_up
first_ip=$(grep -n "ip rule add" "$OLOG" | head -1 | cut -d: -f1)
first_mark=$(grep -n -- "--set-xmark" "$OLOG" | head -1 | cut -d: -f1)
ok "ip rule добавлено раньше первой метки (A2)" '[[ -n "$first_ip" && -n "$first_mark" && "$first_ip" -lt "$first_mark" ]]'
echo "── A3/A4: юниты tun2socks и сторожа ──"
ok "tun2socks: остановка службы не снимает правила (нет ExecStopPost stop)" '! grep -q "T2S_ROUTING_SCRIPT stop" "$LIB"'
write_unit() { cat > "$T/unit.$1"; }
TUNFAIL_SCRIPT="$T/tunfail.sh"
_tunfail_emit
ok "сторож при загрузке стартует до awg0" \
  'grep -q "Before=awg-quick@awg0.service" "$T/unit.awg2-tunfail.service"'
echo "── systemd-networkd: сторонние правила и маршруты не удаляются ──"
if command -v networkctl &>/dev/null; then
  NETWORKD_KEEP_CONF="$T/networkd.conf"; NDLOG="$T/nd.log"; : > "$NDLOG"
  systemctl() {
    case "$1 $2" in
      "is-active --quiet") return 0 ;;
      "restart systemd-networkd") echo restart >> "$NDLOG" ;;
    esac
    return 0
  }
  networkd_keep_rules
  ok "drop-in записан, networkd перезапущен" \
    'grep -qx "ManageForeignRoutingPolicyRules=no" "$NETWORKD_KEEP_CONF" && grep -qx "ManageForeignRoutes=no" "$NETWORKD_KEEP_CONF" && grep -qx restart "$NDLOG"'
  : > "$NDLOG"; networkd_keep_rules
  ok "повторный вызов сеть не трогает" '[[ ! -s "$NDLOG" ]]'
  NETWORKD_KEEP_CONF="$T/nd2.conf"; systemctl() { return 1; }
  networkd_keep_rules
  ok "networkd не активен — drop-in не пишется" '[[ ! -e "$T/nd2.conf" ]]'
else
  echo "  ПРОПУСК networkd: нет networkctl"
fi
echo "── TURN: команды профилей ──"
TURN_BIN_DIR=/opt/awg2-turn
TURN_STATE="$T/turn.state"; : > "$TURN_STATE"; turn_set public_ip 1.2.3.4
ok "варианты TURN: srtp wdtt csqtt" '[[ "$(turn_variants)" == "srtp wdtt csqtt" ]]'
ok "srtp: exec с -srtp и журналом" \
  '[[ "$(_turn_exec srtp 56001 51820)" == *"-srtp -logfile /var/log/awg2-turn-srtp.log" ]]'
ok "wdtt: exec со встроенным WG (порт 56011)" \
  '[[ "$(_turn_exec wdtt 56004 51820)" == *"-wg-port 56011"* ]]'
ok "csqtt: exec с панелью (56012) и публичным адресом" \
  '[[ "$(_turn_exec csqtt 56005 51820)" == *"--web-port 56012"* && "$(_turn_exec csqtt 56005 51820)" == *"--public-ip 1.2.3.4"* ]]'
ok "порты профилей по умолчанию" '[[ "$(turn_port srtp)" == 56001 && "$(turn_port wdtt)" == 56004 && "$(turn_port csqtt)" == 56005 ]]'
printf 'srtp_port=56101\npublic_ip=1.2.3.4\n' > "$TURN_STATE"
ok "порт профиля из состояния" '[[ "$(turn_port srtp)" == 56101 ]]'
echo "── TURN: ссылка автоподключения iOS ──"
CLIENT_DIR="$T"; printf '[Interface]\nPrivateKey = aaa=\nAddress = 10.17.203.2/24\nDNS = 1.1.1.1\n[Peer]\nPublicKey = bbb=\nPresharedKey = ccc=\nAllowedIPs = 0.0.0.0/0\n' > "$T/client1_awg3.conf"
: > "$TURN_STATE"; turn_set public_ip 1.2.3.4
link=$(turn_link_ios srtp client1 "https://vk.ru/call/join/x")
ok "ссылка iOS начинается с vkturnproxy://import?data=" '[[ "$link" == "vkturnproxy://import?data="* ]]'
dec=$(python3 -c "import base64,sys,json;s=sys.argv[1].split('data=')[1];s+='='*(-len(s)%4);print(json.dumps(json.loads(base64.urlsafe_b64decode(s))))" "$link" 2>/dev/null)
ok "в ссылке адрес TURN, VK-ссылка и ключи" '[[ "$dec" == *"1.2.3.4:56001"* && "$dec" == *"vk.ru/call/join/x"* && "$dec" == *"aaa="* ]]'
echo "── TURN: клиент — только srtp, пользователи wdtt/csqtt отдельно ──"
TURN_DIR="$T/turn"; TURN_WG_CLIENTS="$T/turn-wg/clients"; mkdir -p "$TURN_WG_CLIENTS"
printf 'PRIV=x\nPUB=p\nADDR=10.97.0.2\nWDTT_PASS=abc\nCSQTT_PASS=def\nLINK_PROFILE=csqtt\nLINK=x\nLINK_AUTO=1\n' > "$TURN_WG_CLIENTS/iph"
turn_migrate
ok "миграция: с клиента сняты WDTT_PASS/CSQTT_PASS и wdtt/csqtt-ссылка" \
  '! grep -qE "^(WDTT_PASS|CSQTT_PASS|LINK|LINK_PROFILE|LINK_AUTO)=" "$TURN_WG_CLIENTS/iph"'
ok "turn_wg_link из клиента — только srtp (wdtt — отказ)" '! turn_wg_link wdtt iph "https://vk.ru/x" 2>/dev/null'
ok "turn_link_user: iOS-ссылка csqtt по паролю (без WG-ключей)" \
  '[[ "$(turn_link_user csqtt def "https://vk.ru/x" 1.2.3.4 2>/dev/null)" == vkturnproxy://* ]]'
elif [[ "$PART" == wgobf6 ]]; then
echo "── WG + обфускатор: правила IPv6 в туннеле — настоящие iptables и ip6tables ──"
ip6tables -t nat -S POSTROUTING &>/dev/null || { echo "ПРОПУСК wgobf6: нет ip6tables с таблицей nat"; exit 0; }
eval "$(sed -n '/^ipt_del_tagged() {/,/^}/p;/^ipt_del_grep() {/,/^}/p;/^ip6t_del_tagged() {/,/^}/p' "$LIB")"
ip link add wgobf0 type veth peer name w0; ip link set wgobf0 up
printf 'NET=10.66.66.0/24\nWG_PORT=51900\nIPV6=1\nNET6=fd12:3456:789a:1::/64\n' > "$WGOBF_STATE"
WARP_PEERS="$T/warp.peers"; echo 10.66.66.3 > "$WARP_PEERS.wgobf"
EXITS_PEERS="$T/exits.peers"; echo "10.66.66.200|n1" > "$EXITS_PEERS.wgobf"
# IPv6 в ядре песочницы может быть выключен: sysctl — без него, сами правила проверяются
sysctl() { echo "sysctl $*" >> "$T/sysctl.log"; [[ "$1" == -n ]] && echo 1; return 0; }
ip() { if [[ "$1 $2" == "-6 route" ]]; then echo "default via fe80::1 dev eth0 proto ra"; return 0; fi; command ip "$@"; }
err=$(wgobf_fw_run up 2>&1); rc=$?
s6=$(ip6tables-save)
ok "wgobf_fw_run up: без ошибок ($err)" '(( rc == 0 )) && [[ -z "$err" ]]'
ok "NAT66 сети клиентов, вход из wgobf0, ответы по conntrack" \
  'grep -q -- "-A POSTROUTING -s fd12:3456:789a:1::/64 ! -o wgobf0 -m comment --comment awg-wgobf -j MASQUERADE" <<< "$s6" \
   && grep -q -- "-A FORWARD -i wgobf0 -m comment --comment awg-wgobf -j ACCEPT" <<< "$s6" \
   && grep -qE -- "-A FORWARD -o wgobf0 -m conntrack --ctstate (RELATED,ESTABLISHED|ESTABLISHED,RELATED) -m comment --comment awg-wgobf -j ACCEPT" <<< "$s6"'
ok "DNS и DoT по IPv6 — отказ раньше ACCEPT; клиенты в туннелях (WARP .3 → ::3, нода .200 → ::c8) — отказ ещё раньше" \
  '[[ "$(ip6tables -S FORWARD | grep -c -- "-i wgobf0 -p .* --dport \(53\|853\) .*-j REJECT")" == 4 ]] \
   && ip6tables -S FORWARD | sed -n 2,3p | grep -q "icmp6-adm-prohibited" \
   && ip6tables -S FORWARD | grep -q -- "-s fd12:3456:789a:1::3/128 -i wgobf0 .*awg-wgobf-v6r -j REJECT --reject-with icmp6-adm-prohibited" \
   && ip6tables -S FORWARD | grep -q -- "-s fd12:3456:789a:1::c8/128 " \
   && [[ "$(ip6tables -S FORWARD | sed -n 2p)" == *"awg-wgobf-v6r"* ]]'
ok "порт WireGuard закрыт снаружи и по IPv6, accept_ra=2 до пересылки IPv6" \
  'ip6tables -S INPUT | grep -q -- "-p udp -m udp --dport 51900 .*-j DROP" \
   && grep -n "accept_ra=2\|forwarding=1" "$T/sysctl.log" | head -1 | grep -q accept_ra'
wgobf_fw_run up 2>/dev/null
ok "повторный up — без дублей" '[[ "$(ip6tables-save | grep -c awg-wgobf)" == "$(grep -c awg-wgobf <<< "$s6")" ]]'
rm -f "$WARP_PEERS.wgobf"; wgobf_fw6_routes
ok "клиент ушёл из туннеля — его отказ снят, остальное на месте" \
  '! ip6tables -S FORWARD | grep -q "fd12:3456:789a:1::3/128" && ip6tables -S FORWARD | grep -q "::c8/128" \
   && ip6tables -t nat -S POSTROUTING | grep -q awg-wgobf'
wgobf_fw_run down
ok "down — ни одного правила обфускатора ни в iptables, ни в ip6tables" \
  '! grep -q awg-wgobf <<< "$(iptables-save; ip6tables-save)"'
sed -i '/^IPV6=/d' "$WGOBF_STATE"; wgobf_fw_run up 2>/dev/null
ok "IPv6 в туннеле выключен — в ip6tables только закрытый порт WireGuard" \
  '[[ "$(ip6tables-save | grep -c awg-wgobf)" == 1 ]] && [[ "$(iptables-save | grep -c awg-wgobf)" == 5 ]]'
elif [[ "$PART" == wgobfcli ]]; then
echo "── Клиент обфускатора на Linux: ответы на входящие (SSH) — мимо туннеля, настоящие ip rule ──"
_wgobf_keep_script > "$T/keep.sh"
# Аплинк — общий eth0 (203.0.113.10/24, шлюз .1). Туннель «весь интернет, кроме сервера» — маршрутами в main, как у wg-quick
ip link add wgc type veth peer name wgc1; ip link set wgc up; ip link set wgc1 up; ip addr add 10.70.1.2/32 dev wgc
ip route add 0.0.0.0/1 dev wgc; ip route add 128.0.0.0/1 dev wgc
ok "без службы ответ SSH с адреса аплинка ушёл бы в туннель (сессия рвётся)" \
  '[[ "$(ip -4 route get 198.51.100.7 from 203.0.113.10)" == *"dev wgc"* ]]'
bash "$T/keep.sh" up
ok "ответ с адреса аплинка — прежним шлюзом, соседям по сети — напрямую" \
  '[[ "$(ip -4 route get 198.51.100.7 from 203.0.113.10)" == *"via 203.0.113.1 dev eth0"* ]] \
   && r=$(ip -4 route get 203.0.113.50 from 203.0.113.10) && [[ "$r" == *"dev eth0"* && "$r" != *via* ]]'
ok "исходящие (адрес не выбран) — по-прежнему в туннель" '[[ "$(ip -4 route get 198.51.100.7)" == *"dev wgc"* ]]'
bash "$T/keep.sh" up
ok "повторный up — правило одно" '[[ "$(ip -4 rule show | grep -c "lookup 51819")" == 1 ]]'
bash "$T/keep.sh" down
ok "down — ни правил, ни таблицы; ответ снова как без службы" \
  '! ip -4 rule show | grep -q 51819 && [[ -z "$(ip -4 route show table 51819 2>/dev/null)" ]] \
   && [[ "$(ip -4 route get 198.51.100.7 from 203.0.113.10)" == *"dev wgc"* ]]'
elif [[ "$PART" == exits ]]; then
echo "── Сторож exit-нод: ноды — настоящие сетевые пространства, проба — настоящий ping ──"
command -v ping &>/dev/null || { echo "ПРОПУСК exits: нет ping"; exit 0; }
EXITS_DIR="$T/exits"; mkdir -p "$EXITS_DIR"; EXITS_PEERS="$EXITS_DIR/exits_peers.list"
EXITS_HEALTH_DIR="$T/health"; EXITS_LOCK="$T/exits.lock"; EXITS_HEALTH_LOG="$T/health.log"
# Проба — через «интернет» ноды (одна цель): живая нода отвечает на ping, без
# интернета — отказ сразу, молчащая — ping ждёт таймаута; HTTP-проба — отказ сразу
EXITS_HC_TARGETS="1.1.1.1"; EXITS_HC_URL="http://1.1.1.1:9/"
awg() { :; }                                   # рукопожатий нет — «не отвечает»
NS=()
for n in a b; do
  unshare -n sleep 600 & NS+=($!); sleep 0.2
  : > "$EXITS_DIR/awg-exit-$n.conf"
done
trap 'kill "${NS[@]}" 2>/dev/null' EXIT
# «Интернет» ноды — адреса 1.1.1.1 и 8.8.8.8 на её стороне; сбой — правилами на входе
node_fw() {  # нода правила...
  local p="${NS[$([[ $1 == a ]] && echo 0 || echo 1)]}"
  shift
  nsenter -t "$p" -n sh -c "ip addr add 1.1.1.1/32 dev n0 2>/dev/null; ip addr add 8.8.8.8/32 dev n0 2>/dev/null
    iptables -F INPUT; $*"
}
node_on() { node_fw "$1" true; }                           # проба проходит
node_off() { node_fw "$1" iptables -A INPUT -i n0 -j REJECT; }  # без интернета: отказ — проба падает сразу
node_silent() {  # молчит: ping ждёт таймаута, как с настоящей мёртвой нодой; HTTP — отказ сразу
  node_fw "$1" "iptables -A INPUT -i n0 -p icmp -j DROP; iptables -A INPUT -i n0 -p tcp -j REJECT --reject-with tcp-reset"
}
mknode() {  # нода → veth awg-exit-<нода> ↔ n0 в её пространстве
  local i=$([[ $1 == a ]] && echo 1 || echo 2) p="${NS[$([[ $1 == a ]] && echo 0 || echo 1)]}"
  ip link add "awg-exit-$1" type veth peer name n0 netns "$p"
  ip addr add "10.200.$i.1/30" dev "awg-exit-$1"; ip link set "awg-exit-$1" up
  # Без лимита ICMP-ошибок: иначе отказ на частые пробы ядро глушит и ping ждёт таймаута
  nsenter -t "$p" -n sh -c "ip link set lo up; ip addr add 10.200.$i.2/30 dev n0; ip link set n0 up
    sysctl -qw net.ipv4.icmp_ratelimit=0"
  node_on "$1"
}
mknode a; mknode b
printf 'active\nmode=peers\nbalancer=single\nsingle_exit=a\norder=b\n' > "$EXITS_STATE"
printf '10.23.45.2\n10.23.45.3|b\n' > "$EXITS_PEERS"
echo "exits=block" > "$TUNFAIL_CONF"
hc() { local i; for i in $(seq 1 "$1"); do exits_routing_run health; done; }
exits_routing_run start
ok "старт: общий выход — основная a, персональная нода клиента — b" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-a"* && "$(rg 1.1.1.1 10.23.45.3)" == *"dev awg-exit-b"* ]]'
hc 1
ok "проба через ноду настоящим ping: обе живы — ничего не меняется, «up» у обеих" \
  '[[ "$(exits_shared_now)" == a && "$(_exits_hstate a)" == "up 0 1 "* && "$(_exits_hstate b)" == "up 0 1 "* ]]'
node_silent a; hc 1                            # молчит совсем: проба ждёт таймаутов
node_off a; hc 1
ok "a молчит 2 проверки — ещё основная (упала — после 3)" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-a"* ]]'
hc 1
ok "a молчит 3 проверки — общий выход переключён на запасную b, правило клиента прежнее" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-b"* && "$(ip rule show | grep -c "from 10.23.45.2 lookup 202")" == 1 ]]'
ok "журнал: нода a не отвечает, общий выход a → b" 'grep -q "нода a: не отвечает" "$EXITS_HEALTH_LOG" && grep -q "общий выход: a → b" "$EXITS_HEALTH_LOG"'
node_off b
orig_online=$(declare -f _exits_server_online)
_exits_server_online() { return 0; }          # у сервера интернет есть: молчат именно ноды
hc 3
ok "обе молчат, «блокировать» — клиенты удержаны: «недоступно», правила на месте" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"No route"* && "$(rg 1.1.1.1 10.23.45.3)" == *"No route"* ]] && grep -q "from 10.23.45.3 lookup 211" <<< "$(ip rule show)"'
node_on a; hc 1
ok "a ответила 1 раз — ещё не вернулась (нужно 2)" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"No route"* ]]'
hc 1
ok "a вернулась — общий выход снова через неё; клиент лежащей b — через общий выход" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-a"* && "$(rg 1.1.1.1 10.23.45.3)" == *"dev awg-exit-a"* ]]'
node_on b; hc 2
ok "b вернулась — её клиент снова через b" '[[ "$(rg 1.1.1.1 10.23.45.3)" == *"dev awg-exit-b"* ]]'
printf 'active\nmode=peers\nbalancer=single\nsingle_exit=b\norder=a\n' > "$EXITS_STATE"
exits_routing_run refresh
ok "порядок поменяли (основная b) — общий выход на ходу через b" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-b"* ]]'
ip link del awg-exit-b; hc 1
ok "интерфейс b пропал — сразу, без трёх проверок: общий выход на a" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-a"* && "$(_exits_hstate b)" == "down "*" link" ]]'
mknode b; hc 2
ok "b снова поднята и отвечает — основная b снова общий выход" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-b"* ]]'
printf 'active\nmode=peers\nbalancer=ecmp\nsingle_exit=a\norder=b\n' > "$EXITS_STATE"
exits_routing_run start
ok "ECMP: обе живы — общий выход по обеим" '[[ "$(ip route show table 202)" == *"nexthop dev awg-exit-a"*"nexthop dev awg-exit-b"* ]]'
node_off a; hc 3
ok "ECMP: a упала — выпала, общий выход только через b" \
  '[[ "$(ip route show table 202 | grep default | grep -v unreachable)" == "default dev awg-exit-b"* && "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-b"* ]]'
node_on a; hc 2
echo "exits=direct" > "$TUNFAIL_CONF"
node_off a; node_off b; hc 3
ok "обе молчат, «напрямую» — правила сняты, клиенты идут с адреса сервера" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev eth0"* ]] && ! grep -q "lookup 202" <<< "$(ip rule show)"'
node_on a; hc 2
ok "a вернулась после «напрямую» — правила клиентов снова на месте, общий выход через a" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-a"* ]] && grep -q "from 10.23.45.2 lookup 202" <<< "$(ip rule show)"'
ip rule flush; ip rule add lookup main priority 32766
hc 1
ok "правила клиентов пропали — сторож вернул, хотя ноды не менялись" '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-a"* ]]'
node_on b; hc 2; exits_routing_run refresh
ip monitor rule > "$T/mon" 2>/dev/null & M=$!; sleep 0.3
echo "10.23.45.4" >> "$EXITS_PEERS"; exits_routing_run refresh; sleep 0.3; kill "$M" 2>/dev/null
# Здесь ECMP: клиент попадает на любую из двух нод — какую, решает ядро
ok "добавили клиента — правила остальных не снимались" \
  '! grep -q "^Deleted.*from 10.23.45.2 " "$T/mon" && [[ "$(rg 1.1.1.1 10.23.45.4)" == *"dev awg-exit-"[ab]* ]]'
node_off b
eval "$orig_online"                           # настоящая проверка: у сервера в тесте интернета нет
iptables -I OUTPUT -o eth0 -j REJECT          # и не ждём таймаутов — отказ сразу
node_off a; node_off b
hc 3
ok "все молчат, у сервера нет интернета — ноды не трогаем" \
  '[[ "$(rg 1.1.1.1 10.23.45.2)" == *"dev awg-exit-"[ab]* ]] && grep -q "у сервера нет выхода в интернет" "$EXITS_HEALTH_LOG"'
fi
echo "проверок: $((pass+fail)), провалов: $fail"
(( fail == 0 ))
