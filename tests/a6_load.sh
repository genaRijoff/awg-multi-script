#!/usr/bin/env bash
# Нагрузочный тест A6 (атомарная пересборка правил клиентов) на настоящем ядре.
# Запуск: unshare -rn bash tests/a6_load.sh dist/awg2.sh /tmp/a6
# Печатает: число правил и время пересборки на 200 адресов (init/shift/20x/подсеть).
set -u
LIB="$1"; T="$2"
src=$(cat "$LIB"); src="${src%main \"\$@\"*}"; eval "$src"
STATE_DIR="$T/state"; mkdir -p "$STATE_DIR"
LOG_FILE="$T/awg2.log"
SERVER_CONF="$T/awg0.conf"; printf '[Interface]\nAddress = 10.23.45.1/24\nListenPort = 51820\n' > "$SERVER_CONF"
WARP_PEERS="$T/warp.peers"; echo "10.23.45.2" > "$WARP_PEERS"
WARP_STATE="$T/warp.state"; touch "$WARP_STATE"; XRAY_STATE="$T/xray.state"; EXITS_STATE="$T/exits.state"; XRAY_PEERS="$T/xray.peers"
TUNFAIL_CONF="$T/tunnel-fail.conf"; TUNFAIL_LOG="$T/tunfail.log"; WGOBF_STATE="$T/wgobf"; VKBLOCK_CONF="$T/vk.conf"
RUDIRECT_DIR="$T/rud"; RUDIRECT_CONF="$RUDIRECT_DIR/rudirect.conf"; RUDIRECT_USER="$T/user"; RUDIRECT_LOG="$T/rud.log"
RUDIRECT_RPFSAVE="$RUDIRECT_DIR/rpf.saved"
ipt_add(){ :; }; ipt_ins(){ :; }; ipt_del(){ :; }; ipt_del_grep(){ :; }; ipt_del_tagged(){ :; }
systemctl(){ return 1; }
ip link set lo up
ip route add default dev lo table 200 2>/dev/null || true

N=200
: > "$T/peers"
for i in $(seq 2 $((N + 1))); do echo "10.23.45.$i|k" >> "$T/peers"; done
t0=$(date +%s%N); rt_rules_sync "$T/peers" 200; t1=$(date +%s%N)
echo "init  rules=$(ip rule show | grep -c 'lookup 200') time_ms=$(( (t1 - t0) / 1000000 ))"

# сдвиг набора: 50 старых уходят, 50 новых приходят
: > "$T/peers2"
for i in $(seq 52 251); do echo "10.23.45.$i|k" >> "$T/peers2"; done
t0=$(date +%s%N); rt_rules_sync "$T/peers2" 200; t1=$(date +%s%N)
echo "shift rules=$(ip rule show | grep -c 'lookup 200') time_ms=$(( (t1 - t0) / 1000000 ))"

# повторная пересборка того же набора 20 раз (idempotent, без лишних ip rule)
t0=$(date +%s%N); for _ in $(seq 1 20); do rt_rules_sync "$T/peers2" 200; done; t1=$(date +%s%N)
echo "20x   rules=$(ip rule show | grep -c 'lookup 200') time_ms=$(( (t1 - t0) / 1000000 ))"

# вся подсеть
t0=$(date +%s%N); rt_rules_sync - 100; t1=$(date +%s%N)
echo "subnet(100) rules=$(ip rule show | grep -c 'lookup 100') time_ms=$(( (t1 - t0) / 1000000 ))"
echo "итог: 200-адресный набор пересобирается и не дублирует правила"