"""Адрес выхода: клиенты VPN подключаются к основному адресу сервера, а в
интернет выходят со второго — сайты видят его, основной нигде не светится.
Пункт «Сервер → Адрес выхода» awg2.

Проверяет адрес и ставит правила awg2, здесь — только экран: выбрать адрес,
указать его шлюз, открыть или закрыть вход на него, выключить.
"""

from __future__ import annotations

import ipaddress

from aiogram import Router
from aiogram.fsm.context import FSMContext
from aiogram.types import CallbackQuery, Message

from .. import api, ask, ui
from ..ui import esc

router = Router()
act = ui.Actions(router, "egr")
TIMEOUT = 240                       # проба выхода: до трёх сервисов на каждый шлюз
TITLE = "Адрес выхода"
SHOWN = 8


@act()
async def show(cb: CallbackQuery, state: FSMContext, arg: str = "") -> None:
    await screen(cb)


async def screen(target: ui.Target, note: str = "") -> None:
    r = await api.call("egress", "status")
    if not r.ok or not isinstance(r.data, dict):
        await ui.render(target, ui.fail(r, TITLE), ui.kb(ui.back("srv")))
        return
    d = r.data
    on, addr = bool(d.get("enabled")), str(d.get("addr") or "")
    free = [str(x["addr"]) for x in d.get("addrs") or [] if isinstance(x, dict) and x.get("role") == "free"]
    lines = [f"<b>📤 {TITLE}</b>",
             "Клиенты подключаются к основному адресу сервера, а сайты и приложения видят второй. "
             "Второй пропал — клиенты остановлены, а не ушли с основного.", ""]
    if note:
        lines += [note, ""]
    lines.append(f"📥 Основной: <code>{esc(d.get('main') or '—')}</code> — вход клиентов, SSH, панель, бот")
    if not on:
        lines.append("⚪️ Выключено — клиенты выходят с основного")
        if not free:
            lines.append("Второго адреса на сервере нет. Возьми его у хостера и добавь в настройки сети — он появится здесь.")
    else:
        seen = str(d.get("seen") or "")
        tail = (f" · снаружи {esc(seen)}" if seen and seen != addr else "") + (
            f" · шлюз {esc(d['gw'])}" if d.get("gw") else "")
        if d.get("lost"):
            lines.append(f"🔴 Адреса <code>{esc(addr)}</code> на сервере нет — клиенты остановлены с "
                         f"{ui.fmt_time(d['lost'])}. Верни его в настройках сети: заработает само за минуту. "
                         "Или выбери другой.")
        elif d.get("active"):
            lines.append(f"🟢 Выход: <code>{esc(addr)}</code>{tail}")
        else:
            lines.append(f"🟡 Выход: <code>{esc(addr)}</code>{tail} — правила не на месте, вернёт таймер или «Починить»")
        lines.append("🔒 Вход на него закрыт: не подключиться и не пропинговать" if d.get("closed") else
                     "🔓 Вход на него открыт — по службам сканер может связать его с основным")
    lines.append("\n<i>Клиенты в WARP, Xray и exit-нодах идут, как шли. Сам сервер выходит с основного. "
                 "Только IPv4.</i>")
    buttons: list = [(f"📤 Выходить с {a}", act.data("go", a)) for a in free[:SHOWN]]
    if on:
        buttons.append(("🔓 Открыть вход", act.data("open")) if d.get("closed") else ("🔒 Закрыть вход", act.data("close")))
        buttons.append(("⏹ Выключить", act.data("off")))
    buttons += [("📜 Журнал", "diag:log:egress|egr"), ui.back("srv")]
    await ui.render(target, "\n".join(lines), ui.kb(*buttons))


# ── Включить или сменить адрес ────────────────────────────
@act("go")
async def _go(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await ui.confirm(cb, f"Выпускать клиентов с <code>{esc(arg)}</code>? Открытые соединения клиентов оборвутся и "
                     "откроются заново. Вход на этот адрес закроется: SSH, панель и клиенты — только через основной.",
                     ("✅ Включить", act.data("ok", arg)), act.data())


@act("ok")
async def _ok(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await _enable(cb, state, arg)


# Адресом пользуются для входа — включить, оставив вход открытым
@act("oko")
async def _ok_open(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await _enable(cb, state, arg, open_=True)


async def _enable(target: ui.Target, state: FSMContext, addr: str, gw: str = "", open_: bool = False) -> None:
    await ui.render(target, f"⏳ Проверяю выход с {esc(addr)} и ставлю правила…")
    r = await api.call("egress", "on", addr, gw or "auto", *(("open",) if open_ else ()), timeout=TIMEOUT)
    if r.ok:
        await screen(target, "✅ Включено. Проверь с устройства клиента: 2ip.ru покажет второй адрес.")
        return
    why = str(r.data.get("why") or "") if isinstance(r.data, dict) else ""
    if why == "nopath":
        await ask.ask(target, state, "egr_gw", f"⚠️ {esc(r.message)}\n\nШлюз адреса <code>{esc(addr)}</code> — "
                      "он в панели хостера, например <code>203.0.113.1</code>:", act.data(), addr=addr, open=open_)
    elif why == "busy":
        await ui.confirm(target, f"⚠️ {esc(r.message)}\n\nМожно включить, оставив вход открытым: клиенты выйдут с "
                         "этого адреса, но сканер сможет связать его с основным.",
                         ("🔓 Включить с входом", act.data("oko", addr)), act.data())
    else:
        await screen(target, ui.fail(r, TITLE))


@ask.on("egr_gw")
async def _gw_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    text = ask.text_of(msg)
    try:
        ipaddress.IPv4Address(text)
    except ValueError:
        await ask.retry(msg, state, ctx, "Нужен IPv4-адрес шлюза: 203.0.113.1")
        return
    await _enable(msg, state, str(ctx["addr"]), text, bool(ctx.get("open")))


# ── Вход и выключение ─────────────────────────────────────
@act("open")
async def _open(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await ui.confirm(cb, "Открыть вход на второй адрес? По одинаковым службам сканер сможет связать его с основным.",
                     ("🔓 Открыть", act.data("openok")), act.data())


@act("openok")
async def _open_ok(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    r = await api.call("egress", "close", "off", timeout=60)
    await screen(cb, "🔓 Вход открыт" if r.ok else ui.fail(r, TITLE))


@act("close")
async def _close(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    r = await api.call("egress", "close", "on", timeout=60)
    await screen(cb, "🔒 Вход закрыт" if r.ok else ui.fail(r, TITLE))


@act("off")
async def _off(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await ui.confirm(cb, "Выключить? Клиенты снова выйдут с основного адреса — сайты увидят его.",
                     ("⏹ Выключить", act.data("offok")), act.data())


@act("offok")
async def _off_ok(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    r = await api.call("egress", "off", timeout=60)
    await screen(cb, "⏹ Выключено" if r.ok else ui.fail(r, TITLE))
