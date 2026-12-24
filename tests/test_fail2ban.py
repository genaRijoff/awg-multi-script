"""
test_fail2ban.py — меню «Сервер → Fail2ban» без root и без сети: разбор
времени, запись своего drop-in, установка/показ статуса, бан и разбан,
смена лимитов, откат при ошибке fail2ban-client -t, пункт 15 в меню «Сервер».

Запуск:  python3 tests/test_fail2ban.py [путь/к/awg2.sh]
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sandbox import *  # noqa: E402,F401,F403

F2B = os.path.join(ROOT, "etc/fail2ban/jail.d/zz-awg2-sshd.local")
STUB = f'''
systemctl() {{ echo "systemctl $*" >> "$CALLS"
  case "$1" in
    restart|start) grep -qx fail2ban "$ACTIVE" || echo fail2ban >> "$ACTIVE"
                   [[ -f "{ROOT}/f2b-nojail" ]] || : > "{ROOT}/f2b-jail" ;;
    stop) grep -vx fail2ban "$ACTIVE" > "$ACTIVE.t"; mv "$ACTIVE.t" "$ACTIVE" ;;
  esac; return 0; }}
unit_active() {{ grep -qx fail2ban "$ACTIVE"; }}
unit_enabled() {{ return 0; }}
fail2ban-client() {{
  echo "fail2ban-client $*" >> "$CALLS"
  local cmd="${{1:-}}" key val
  case "$cmd" in
    -t) [[ -f "{ROOT}/f2b-bad-t" ]] && return 1; return 0 ;;
    status)
      [[ -f "{ROOT}/f2b-jail" ]] || return 1
      printf 'Status for the jail: sshd\\n'
      printf '|- Filter\\n|  |- Currently failed:\\t2\\n|  `- Total failed:\\t8\\n'
      printf '`- Actions\\n   |- Currently banned:\\t1\\n   `- Banned IP list:\\t203.0.113.7\\n' ;;
    get)
      key="$3"; [[ -r "${{F2B_CONF}}" ]] || return 1
      val=$(sed -n "s/^[[:space:]]*$key[[:space:]]*=[[:space:]]*//p" "${{F2B_CONF}}" | tail -1)
      [[ -n "$val" ]] || return 1; printf '%s\\n' "$val" ;;
    set) [[ "${{2:-}}" == sshd && ( "$3" == banip || "$3" == unbanip ) && -n "${{4:-}}" ]] || return 1; return 0 ;;
    *) return 1 ;;
  esac
}}
'''


def fresh():
    shutil.rmtree(os.path.join(ROOT, "etc/fail2ban"), ignore_errors=True)
    for f in ("f2b-jail", "f2b-bad-t", "f2b-nojail"):
        try:
            os.remove(os.path.join(ROOT, f))
        except FileNotFoundError:
            pass
    open(ACTIVE, "w").close()
    reset_calls()


def read(path):
    if not os.path.exists(path):
        return ""
    with open(path, errors="replace") as f:
        return f.read()


print("\n── Время и конфиг ──")
fresh()
rc, out, err = bash('''
for v in 30 10m 1h 1d 600; do printf '%s=%s ' "$v" "$(_f2b_time_seconds "$v")"; done; echo
for s in 30 600 3600 7200 86400; do printf '%s:%s ' "$s" "$(f2b_time_text "$s")"; done; echo
_f2b_time_seconds кривое; echo "bad=$?"
''')
chk("секунды из 30/10m/1h/1d/600", out.startswith("30=30 10m=600 1h=3600 1d=86400 600=600"), out + err)
chk("подпись времени: 30 с / 10 мин / 1 ч / 2 ч / 1 д",
    "30:30 с 600:10 мин 3600:1 ч 7200:2 ч 86400:1 д" in out, out)
chk("кривое время — не число", "bad=1" in out, out)
bash('f2b_write_conf true 5 600 600')
chk("drop-in записан в F2B_CONF с [sshd] и лимитами",
    "[sshd]" in read(F2B) and "enabled = true" in read(F2B) and "maxretry = 5" in read(F2B)
    and "findtime = 600" in read(F2B) and "bantime = 600" in read(F2B), read(F2B))
rc, out, _ = bash('echo "$(f2b_values) $(f2b_conf_enabled)"')
chk("без запущенного jail значения читаются из файла", out.strip() == "5 600 600 true", out)
bash('f2b_write_conf false 7 900 3600')
rc, out, _ = bash('echo "$(f2b_values) $(f2b_conf_enabled)"')
chk("выключенный jail и новые лимиты видны из файла", out.strip() == "7 900 3600 false", out)

print("\n── Установка, статус, бан, лимиты, откат ──")
fresh()
rc, out, err = bash(STUB + 'f2b_install; echo "rc=$?"')
chk("установка: rc=0 и сообщение о включении", "rc=0" in out and "установлен и включён" in out, [out, err])
chk("установка: enabled + restart в systemctl", "systemctl enable fail2ban" in calls()
    and "systemctl restart fail2ban" in calls(), calls())
chk("установка: sshd-конфиг с умолчаниями", "maxretry = 5" in read(F2B) and "findtime = 600" in read(F2B)
    and "bantime = 600" in read(F2B), read(F2B))
rc, out, _ = bash(STUB + 'f2b_summary')
chk("сводка для меню", out.strip() == "sshd: 5 попыток / 10 мин → бан 10 мин", out)
rc, out, _ = bash(STUB + 'f2b_show_status')
plain = re.sub(r"\x1b\[[0-9;]*m", "", out)
chk("статус: служба, jail, счётчики и забаненный IP",
    "Служба fail2ban: активна" in plain and "Jail sshd: активен" in plain
    and "Total failed:" in plain and "8" in plain and "Banned IP list:" in plain
    and "203.0.113.7" in plain, plain)
reset_calls()
rc, out, _ = bash(STUB + 'f2b_ban 203.0.113.9; echo "rc=$?"; f2b_unban 203.0.113.9; echo "rc=$?"; f2b_ban 999.1.1.1; echo "bad=$?"')
chk("бан и разбан: команды fail2ban-client", "fail2ban-client set sshd banip 203.0.113.9" in calls()
    and "fail2ban-client set sshd unbanip 203.0.113.9" in calls(), calls())
chk("неверный IP не банится", "bad=1" in out and "Неверный IPv4" in out, out)
rc, out, _ = bash(STUB + 'f2b_change maxretry 3; echo "rc=$?"; f2b_summary')
chk("смена maxretry: файл обновлён, jail перезапущен, сводка новая",
    "rc=0" in out and "maxretry = 3" in read(F2B) and out.strip().endswith("sshd: 3 попыток / 10 мин → бан 10 мин"), [out, read(F2B)])
hit = "f2b_write_conf false 9 1200 7200"
old = bash(hit + '; cat "$F2B_CONF"')[1]
open(os.path.join(ROOT, "f2b-bad-t"), "w").close()
rc, out, _ = bash(STUB + 'f2b_change bantime 3600; echo "rc=$?"')
os.remove(os.path.join(ROOT, "f2b-bad-t"))
chk("fail2ban-client -t не принял — ошибка названа", "rc=1" in out and "не принял настройки" in out, out)
chk("после ошибки файл прежний", read(F2B) == old, [read(F2B)[-200:], old[-200:]])
rc, out, _ = bash(STUB + 'f2b_disable; echo "rc=$?"')
chk("выключение защиты: enabled = false в файле", "rc=0" in out and "enabled = false" in read(F2B), [out, read(F2B)])

print("\n── Запуск со старым конфигом sshd (bygoo) ──")
fresh()
BG = os.path.join(ROOT, "etc/fail2ban/jail.d/bygoo-sshd.local")
os.makedirs(os.path.dirname(BG), exist_ok=True)
with open(BG, "w") as f:
    f.write("[sshd]\nenabled = true\nbackend = systemd\nmaxretry = 5\nfindtime = 10m\nbantime = 1h\n")
rc, out, _ = bash(STUB + 'f2b_start; echo "rc=$?"')
chk("остановленная служба с чужим sshd-конфигом запускается без нашего drop-in",
    "rc=0" in out and "Fail2ban запущен" in out and not os.path.exists(F2B), [out, read(F2B)])

print("\n── Меню: пункт 15 и экран Fail2ban ──")
fresh()
rc, out, err = bash('do_fail2ban_menu </dev/null')
chk("без fail2ban меню предлагает установку и выходит по 0",
    rc == 0 and "Fail2ban — защита SSH" in out and "Установить и включить fail2ban" in out, [out, err])
rc, out, err = bash(STUB + f'''
echo fail2ban >> "$ACTIVE"; : > "{ROOT}/f2b-jail"; f2b_write_conf true 5 600 600
do_fail2ban_menu </dev/null''')
plain = re.sub(r"\x1b\[[0-9;]*m", "", out)
chk("с запущенным fail2ban меню показывает статус и пункты 1-6",
    rc == 0 and "Служба fail2ban: активна" in plain and "Jail sshd: активен" in plain
    and "Выключить защиту SSH" in plain and "Настроить лимиты" in plain
    and "Разбанить IP" in plain and "Забанить IP вручную" in plain and "Журнал fail2ban" in plain, [plain, err])
rc, out, err = bash('do_fail2ban_menu() { echo TRIGGER_F2B_MENU; }; do_server_menu <<< $\'15\\n0\\n\'')
chk("меню «Сервер»: пункт 15 Fail2ban и переход в него",
    rc == 0 and "15)" in out and "Fail2ban" in out and "TRIGGER_F2B_MENU" in out, [out[-500:], err])

summary()
