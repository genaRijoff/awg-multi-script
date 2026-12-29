"""TURN-транспорт (anton48 SRTP / WDTT / csqtt) и его клиенты.

Отдельный vanilla-WireGuard (wgturn0) нужен TURN-серверу: AmneziaWG-параметры он
игнорирует. Здесь — состояние TURN и варианты серверов (srtp/wdtt/csqtt), клиенты
обычного WG (сроки/лимиты/скорость), ссылки-конфиги с QR, пользователи wdtt/csqtt,
точка входа (каскад), заметка и мониторинг.
"""

from __future__ import annotations

import contextlib
import re
import time

from aiogram import Bot, Router
from aiogram.fsm.context import FSMContext
from aiogram.types import BufferedInputFile, CallbackQuery, Message

from .. import api, ask, jobs, media, store, ui
from ..ui import esc

router = Router()
act = ui.Actions(router, "turn")

NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
PROFILES = [("srtp", "anton48 SRTP (iOS)"), ("wdtt", "SRTP-WRAP-A (WDTT)"), ("csqtt", "csqtt (Android)")]
VARIANTS = ("srtp", "wdtt", "csqtt")


async def _status() -> dict:
    return await api.data("turn", "wg", "status", default={}) or {}


async def _rows() -> list[dict]:
    return (await _status()).get("rows") or []


async def _row(name: str) -> dict | None:
    return next((r for r in await _rows() if r.get("name") == name), None)


def _online(r: dict) -> bool:
    hs = int(r.get("handshake") or 0)
    return bool(hs) and time.time() - hs < 180


def _state_word(d: dict) -> str:
    if not d.get("installed"):
        return "не настроен"
    if d.get("up"):
        return f"🟢 работает — UDP {d.get('port')}"
    if d.get("on"):
        return "▲ включён, интерфейс не поднят"
    return "⚪️ выключен"


def _seen(r: dict) -> str:
    hs = int(r.get("handshake") or 0)
    if not hs:
        return "не подключался"
    ago = max(0, int(time.time()) - hs)
    return f"🟢 онлайн ({ui.fmt_dur(ago)} назад)" if ago < 180 else f"был {ui.fmt_dur(ago)} назад"


def _dot(r: dict) -> str:
    return "⛔️" if str(r.get("blocked")) == "1" else "🟢" if _online(r) else "⚪️"


async def send_link(bot: Bot, chat_id: int, name: str, link: str, profile: str) -> None:
    """Ссылка-конфиг iOS и её QR (если влезает)."""
    caption = (f"📱 <b>{esc(name)}</b> — ссылка-конфиг TURN\n"
               f"Профиль: {esc(profile)}\n\n<code>{esc(link)}</code>\n\n"
               "<i>Импорт в iOS-приложении по ссылке или QR. Ссылка сохранена за клиентом — "
               "повторно открывать не нужно.</i>")
    png = media.qr_png(link) if link else None
    if png:
        await bot.send_photo(chat_id, BufferedInputFile(png, filename=f"{name}-turn.png"),
                             caption=ui.clip(caption, 1024))
    else:
        await bot.send_message(chat_id, ui.clip(caption))


async def _apply(cb: CallbackQuery, state: FSMContext, name: str, title: str, *args: str) -> None:
    """Команда awg2 → карточка клиента (или ошибка)."""
    r = await api.call(*args)
    if not r.ok:
        await ui.render(cb, ui.fail(r, title), ui.kb(ui.back(act.data("v", name))))
        return
    with contextlib.suppress(Exception):
        await cb.answer(f"✅ {title}")
    await _view(cb, state, name)


# ── Раздел ────────────────────────────────────────────────
@act()
async def show(cb: CallbackQuery, state: FSMContext, arg: str = "") -> None:
    d = await _status()
    await ui.render(cb,
                    "<b>📡 TURN</b>\n\n"
                    f"Обычный WG: {_state_word(d)} · клиентов {len(d.get('rows') or [])}\n"
                    f"Публичный IP: <code>{esc(str(d.get('public_ip') or '—'))}</code>\n\n"
                    "<i>Каждый сервер настраивается отдельно. Клиенты TURN — в разделе «👥 Клиенты».</i>",
                    ui.kb(("🧱 Обычный WG", act.data("srv", "wg")),
                          ("📡 SRTP", act.data("srv", "srtp")),
                          ("📡 WDTT", act.data("srv", "wdtt")),
                          ("📡 csqtt", act.data("srv", "csqtt")),
                          ("🔄 Обновить", act.data("")),
                          ui.back()))


# ── Настройки отдельного сервера TURN ─────────────────────
async def _srv_apply(cb: CallbackQuery, state: FSMContext, s: str, title: str, *args: str) -> None:
    r = await api.call(*args)
    if not r.ok:
        await ui.render(cb, ui.fail(r, title), ui.kb(ui.back(act.data("srv", s))))
        return
    with contextlib.suppress(Exception):
        await cb.answer(f"✅ {title}")
    await _srv(cb, state, s)


def _srv_line(d: dict, p: str) -> str:
    if not d.get(p + "_installed"):
        return "не установлен"
    if d.get(p + "_enabled") and d.get(p + "_active") and d.get(p + "_listening"):
        return "🟢 работает"
    if d.get(p + "_enabled"):
        return "🟡 включён, служба не работает"
    return "⚪️ выключен"


@act("srv")
async def _srv(target: ui.Target, state: FSMContext, s: str) -> None:
    d = (await api.call("turn", "status")).data or {}
    if s == "wg":
        w = (await api.call("turn", "wg", "status")).data or {}
        up = bool(w.get("up"))
        st = "🟢 работает" if up else ("🟡 включён, не поднят" if w.get("on") else "⚪️ выключен")
        await ui.render(target,
                        "<b>🧱 Обычный WireGuard для TURN</b>\n\n"
                        f"Состояние: {st}\n"
                        f"Интерфейс: <code>{esc(w.get('iface') or 'wgturn0')}</code> · UDP <code>{esc(str(w.get('port') or ''))}</code>\n"
                        f"Публичный ключ: <code>{esc(str(w.get('pub') or '—'))}</code>\n"
                        f"Клиентов: {len(w.get('clients') or [])}\n\n"
                        "<i>Нужен TURN-серверу: AmneziaWG-параметры он игнорирует. Сюда льют SRTP-клиенты.</i>",
                        ui.kb(("⏹ Выключить" if up else "▶️ Поднять", act.data("wgdown" if up else "wgup", "")),
                              ("🔄 Перезапустить", act.data("wgup", "")) if up else None,
                              ("🔌 Порт", act.data("wgport", "")),
                              ("🗑 Удалить WG", act.data("wgrm", "")),
                              ui.back("turn")))
        return
    if s not in VARIANTS:
        with contextlib.suppress(Exception):
            await target.answer("Кнопка устарела", show_alert=True)
        return
    inst, en = bool(d.get(s + "_installed")), bool(d.get(s + "_enabled"))
    await ui.render(target,
                    f"<b>📡 TURN {esc(s)}</b>\n\n"
                    f"Тип: {esc(str(d.get(s + '_type') or '—'))}\n"
                    f"Состояние: {_srv_line(d, s)}\n"
                    f"Порт: <code>{esc(str(d.get(s + '_port') or ''))}</code>\n"
                    + (f"Слушает: {esc(str(d.get(s + '_target') or ''))}\n" if en else "")
                    + f"Публичный IP: <code>{esc(str(d.get('public_ip') or '—'))}</code>\n\n"
                    "<i>Включить/выключить · перезапустить · журнал · порт · полное удаление "
                    "(служба, бинарь, настройки и пользователи).</i>",
                    ui.kb((("⏹ Выключить" if en else "▶️ Включить"), act.data("tg", s)) if inst else ("📦 Установить", act.data("inst", s)),
                          ("🔄 Перезапустить", act.data("srestart", s)) if en else None,
                          ("🔌 Порт", act.data("port", s)),
                          ("📜 Журнал", act.data("log", s)) if inst else None,
                          ("🗑 Удалить полностью", act.data("rmv", s)) if inst else None,
                          ui.back("turn")))


@act("srestart")
async def _srestart(cb: CallbackQuery, state: FSMContext, p: str) -> None:
    await _srv_apply(cb, state, p, f"{p} перезапущен", "turn", "restart", p)


@act("rmv")
async def _rmv(cb: CallbackQuery, state: FSMContext, p: str) -> None:
    await ui.confirm(cb, f"Удалить TURN {esc(p)} полностью?\n"
                     "<i>Служба, бинарь, настройки и пользователи будут сняты"
                     + ("; для SRTP — ещё и обычный WG." if p == "srtp" else ".") + "</i>",
                     ("🗑 Удалить", act.data("rmvok", p)), act.data("srv", p))


@act("rmvok")
async def _rmvok(cb: CallbackQuery, state: FSMContext, p: str) -> None:
    r = await api.call("turn", "remove-variant", p, timeout=120)
    if not r.ok:
        await ui.render(cb, ui.fail(r, "Удаление"), ui.kb(ui.back(act.data("srv", p))))
        return
    with contextlib.suppress(Exception):
        await cb.answer("✅ Удалён")
    await show(cb, state)


@act("wgrm")
async def _wgrm(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await ui.confirm(cb, "Удалить обычный WG для TURN (wgturn0)?\n"
                     "<i>Служба, конфиг, клиенты и настройки будут сняты.</i>",
                     ("🗑 Удалить", act.data("wgrmok", "")), act.data("srv", "wg"))


@act("wgrmok")
async def _wgrmok(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    r = await api.call("turn", "wg", "remove", timeout=120)
    if not r.ok:
        await ui.render(cb, ui.fail(r, "Удаление WG"), ui.kb(ui.back(act.data("srv", "wg"))))
        return
    with contextlib.suppress(Exception):
        await cb.answer("✅ Удалён")
    await _srv(cb, state, "wg")


# ── Настройки транспорта TURN ─────────────────────────────
async def _cfg_apply(cb: CallbackQuery, state: FSMContext, title: str, *args: str) -> None:
    r = await api.call(*args)
    if not r.ok:
        await ui.render(cb, ui.fail(r, title), ui.kb(ui.back(act.data("cfg"))))
        return
    with contextlib.suppress(Exception):
        await cb.answer(f"✅ {title}")
    await _cfg(cb, state)


async def _wg_apply(cb: CallbackQuery, state: FSMContext, title: str, *args: str) -> None:
    r = await api.call(*args)
    if not r.ok:
        await ui.render(cb, ui.fail(r, title), ui.kb(ui.back(act.data("srv", "wg"))))
        return
    with contextlib.suppress(Exception):
        await cb.answer(f"✅ {title}")
    await _srv(cb, state, "wg")


def _cfg_prof(d: dict, p: str) -> str:
    t = esc(str(d.get(p + "_type") or "—"))
    port = esc(str(d.get(p + "_port") or "—"))
    inst = "✅" if d.get(p + "_installed") else "❌"
    en = "✅" if d.get(p + "_enabled") else "⬜️"
    ls = "✅" if d.get(p + "_listening") else "❌"
    return (f"<b>{p}</b>: {t}\n"
            f"     UDP <code>{port}</code> · слушает {ls} · установлен {inst} · включён {en}")


@act("cfg")
async def _cfg(target: ui.Target, state: FSMContext, arg: str = "") -> None:
    r = await api.call("turn", "status")
    if not r.ok or not isinstance(r.data, dict):
        await ui.render(target, ui.fail(r, "TURN"), ui.kb(ui.back("turn")))
        return
    d = r.data
    buttons = [
        (f"⏹ Выключить {p}" if d.get(p + "_enabled") else f"▶️ Включить {p}", act.data("tg", p))
        for p in VARIANTS]
    buttons += [(f"🔌 Порт {p} ({d.get(p + '_port') or '—'})", act.data("port", p)) for p in VARIANTS]
    buttons += [
        ("🌍 IP клиентов", act.data("ip", "")),
        ("🔄 Перезапустить", act.data("restart", "")),
        ("🧱 Обычный WG", act.data("wg", "")),
        ("👥 Пользователи wdtt/csqtt", act.data("users", "")),
        ("📜 Журнал srtp", act.data("log", "srtp")),
        ("📊 Статистика srtp", act.data("stats", ""))]
    buttons += [(f"📦 Установить {p}", act.data("inst", p)) for p in VARIANTS if not d.get(p + "_installed")]
    if any(d.get(p + "_installed") for p in VARIANTS):
        buttons.append(("🗑 Удалить TURN", act.data("rm", "")))
    buttons.append(ui.back("turn"))
    await ui.render(target,
                    "<b>⚙️ Настройки TURN</b>\n\n"
                    + "\n\n".join(_cfg_prof(d, p) for p in VARIANTS) + "\n\n"
                    f"Публичный IP: <code>{esc(str(d.get('public_ip') or '—'))}</code>"
                    + (" (вручную)" if d.get("public_ip_manual") else " (авто)") + "\n\n"
                    "<i>srtp — anton48 SRTP (iOS). wdtt — SRTP-WRAP-A (WDTT). csqtt — Android.\n"
                    "Backend — куда лить: порт awg0 или обычного WG wgturn0.\n"
                    "Пользователи wdtt/csqtt — свои пароли на клиента.</i>",
                    ui.kb(*buttons))


@act("tg")
async def _tg(cb: CallbackQuery, state: FSMContext, p: str) -> None:
    if p not in VARIANTS:
        await cb.answer("Кнопка устарела — открой настройки заново", show_alert=True)
        return
    d = (await api.call("turn", "status")).data or {}
    if d.get(p + "_enabled"):
        await _srv_apply(cb, state, p, f"{p} выключен", "turn", "off", p)
    else:
        await _srv_apply(cb, state, p, f"{p} включён", "turn", "on", p)


@act("port")
async def _port(cb: CallbackQuery, state: FSMContext, p: str) -> None:
    await ask.ask(cb, state, "turn_port", f"UDP-порт профиля <b>{esc(p)}</b> (1-65535).", act.data("srv", p), p=p)


@ask.on("turn_port")
async def _port_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v = ask.text_of(msg)
    if not v.isdigit() or not 1 <= int(v) <= 65535:
        await ask.retry(msg, state, ctx, "Порт — число 1-65535")
        return
    await _srv_apply(msg, state, ctx["p"], "Порт обновлён", "turn", "port", ctx["p"], str(int(v)))


@act("be")
async def _be(cb: CallbackQuery, state: FSMContext, p: str) -> None:
    d = (await api.call("turn", "status")).data or {}
    hint = (f"Например <code>{d.get('srtp_backend') or 51821}</code> — wgturn0, "
            f"<code>{d.get('awg_port') or 64416}</code> — awg0.")
    await ask.ask(cb, state, "turn_be",
                  f"Backend для <b>{esc(p)}</b>: порт или <b>auto</b>.\n{hint}", act.data("cfg"), p=p)


@ask.on("turn_be")
async def _be_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v = ask.text_of(msg).lower()
    if v != "auto" and not (v.isdigit() and 1 <= int(v) <= 65535):
        await ask.retry(msg, state, ctx, "Порт 1-65535 или auto")
        return
    await _cfg_apply(msg, state, "Backend обновлён", "turn", "backend", ctx["p"], v)


@act("ip")
async def _ip(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await ask.ask(cb, state, "turn_ip",
                  "Публичный IP для клиентов (IPv4) или <b>auto</b>.\n"
                  "<i>Ручной важнее авто: авто видит выход VPN, а не вход.</i>", act.data("cfg"))


@ask.on("turn_ip")
async def _ip_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v = ask.text_of(msg)
    if v != "auto" and not re.fullmatch(r"\d{1,3}(?:\.\d{1,3}){3}", v):
        await ask.retry(msg, state, ctx, "IPv4 (1.2.3.4) или auto")
        return
    await _cfg_apply(msg, state, "IP обновлён", "turn", "setip", v)


@act("restart")
async def _restart(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    d = (await api.call("turn", "status")).data or {}
    profs = [p for p in VARIANTS if d.get(p + "_enabled")]
    if not profs:
        await cb.answer("TURN выключен — сначала включи профиль", show_alert=True)
        return
    bad = None
    for p in profs:
        bad = await api.call("turn", "restart", p)
    if bad is not None and not bad.ok:
        await ui.render(cb, ui.fail(bad, "Перезапуск"), ui.kb(ui.back(act.data("cfg"))))
        return
    with contextlib.suppress(Exception):
        await cb.answer("✅ Перезапущен")
    await _cfg(cb, state)


@act("log")
async def _log(cb: CallbackQuery, state: FSMContext, p: str) -> None:
    if p not in VARIANTS:
        p = "srtp"
    r = await api.call("turn", "log", p, "40")
    await ui.render(cb, f"<b>📜 Журнал TURN {esc(p)}</b>\n" + ui.pre(r.log, 3500),
                    ui.kb(ui.back(act.data("srv", p))))


@act("stats")
async def _stats(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    r = await api.call("turn", "stats", "srtp", timeout=60)
    body = ui.pre(r.log, 3000) if r.ok else ui.fail(r, "Статистика")
    await ui.render(cb, "<b>📊 Статистика TURN (SRTP)</b>\n" + body, ui.kb(ui.back(act.data("cfg"))))


@act("inst")
async def _inst(cb: CallbackQuery, state: FSMContext, p: str) -> None:
    if p not in VARIANTS:
        await cb.answer("Кнопка устарела — открой настройки заново", show_alert=True)
        return
    await jobs.start(cb, f"Установка TURN {p}", "turn", "install", p,
                     back_to=act.data("srv", p), ok_buttons=[("📡 К серверу", act.data("srv", p))])


@act("rm")
async def _rm(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await ui.confirm(cb, "Удалить TURN-транспорт целиком (оба профиля)?\n"
                     "<i>Службы, бинарники и правила UFW будут сняты. Клиенты обычного WG (wgturn0) останутся.</i>",
                     ("🗑 Удалить", act.data("rmok", "")), act.data("cfg"))


@act("rmok")
async def _rmok(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    r = await api.call("turn", "remove", timeout=120)
    if not r.ok:
        await ui.render(cb, ui.fail(r, "Удаление TURN"), ui.kb(ui.back(act.data("cfg"))))
        return
    with contextlib.suppress(Exception):
        await cb.answer("✅ TURN удалён")
    await _cfg(cb, state)


# ── Обычный WG для TURN ───────────────────────────────────
@act("wg")
async def _wg(cb: ui.Target, state: FSMContext, arg: str = "") -> None:
    await _srv(cb, state, "wg")


@act("wgup")
async def _wgup(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await _wg_apply(cb, state, "Обычный WG поднят", "turn", "wg", "up")


@act("wgdown")
async def _wgdown(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await _wg_apply(cb, state, "Обычный WG выключен", "turn", "wg", "down")


@act("wguse")
async def _wguse(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    r = await api.call("turn", "wg", "use")
    if not r.ok:
        await ui.render(cb, ui.fail(r, "TURN → обычный WG"), ui.kb(ui.back(act.data("wg"))))
        return
    with contextlib.suppress(Exception):
        await cb.answer("✅ TURN направлен на обычный WG")
    await _wg(cb, state, "")


@act("wgport")
async def _wgport(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await ask.ask(cb, state, "turn_wgport", "UDP-порт обычного WG для TURN (1-65535).", act.data("wg"))


@ask.on("turn_wgport")
async def _wgport_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v = ask.text_of(msg)
    if not v.isdigit() or not 1 <= int(v) <= 65535:
        await ask.retry(msg, state, ctx, "Порт — число 1-65535")
        return
    r = await api.call("turn", "wg", "port", str(int(v)))
    if not r.ok:
        await ask.retry(msg, state, ctx, r.message)
        return
    await _wg(msg, state, "")


@act("list")
async def _list(cb: CallbackQuery, state: FSMContext, arg: str = "") -> None:
    rows = await _rows()
    page = int(arg) if arg.isdigit() else 0
    pages = max(1, (len(rows) + 19) // 20)
    page = min(page, pages - 1)
    lines = [f"{_dot(r)} <b>{esc(r['name'])}</b> <code>{esc(r.get('addr') or '')}</code>"
             + (f" · пара: {esc(r['peer'])}" if r.get("peer") else "")
             for r in rows[page * 20:(page + 1) * 20]]
    await ui.render(cb, "<b>👥 Клиенты TURN (обычный WG)</b>"
                    + (f" · стр. {page + 1} из {pages}" if pages > 1 else "") + "\n\n"
                    + ("\n".join(lines) or "Клиентов нет."),
                    ui.kb(ui.paged([(f"{_dot(r)} {r['name']}", act.data("v", r["name"])) for r in rows],
                                   page, lambda p: act.data("list", str(p))),
                          ui.back("turn")))


# ── Карточка клиента ──────────────────────────────────────
@act("v")
async def _view(cb: ui.Target, state: FSMContext, name: str) -> None:
    r = await _row(name)
    if r is None:
        await ui.render(cb, f"TURN-клиента <b>{esc(name)}</b> нет.", ui.kb(ui.back(act.data("list"))))
        return
    key = store.TURNWG + name
    mon = store.monitored(key)
    note = store.strip_tag(store.note(key))
    limit, used = int(r.get("limit") or 0), int(r.get("used") or 0)
    exp, sp, slow = int(r.get("expires") or 0), int(r.get("speed") or 0), int(r.get("slow") or 0)
    blocked = str(r.get("blocked")) == "1"
    auto = str(r.get("link_auto")) == "1"
    await ui.render(cb,
                    f"<b>📡 {esc(name)}</b> — TURN-клиент (обычный WG)\n\n"
                    f"Адрес: <code>{esc(r.get('addr') or '')}</code>\n"
                    f"Статус: {'⛔️ заблокирован' if blocked else _seen(r)}\n"
                    f"Трафик за месяц: {ui.fmt_bytes(used)}" + (f" из {ui.fmt_bytes(limit)}" if limit else "") + "\n"
                    f"Срок: {ui.fmt_expire(exp) if exp else 'бессрочно'}\n"
                    f"Скорость: {(str(sp) + ' Мбит/с') if sp else 'без ограничения'}"
                    + (f" · 🐢 до {slow} Мбит/с при исчерпании" if slow else "") + "\n"
                    f"Пара к awg0: {esc(r['peer']) if r.get('peer') else 'нет'}\n"
                    f"Вход (каскад): {esc(r['entry']) if r.get('entry') else 'напрямую'}\n"
                    f"Ссылка-конфиг: {'✅ сохранена' if r.get('link') else '— нет'}"
                    + (f" · авто {'вкл' if auto else 'выкл'}" if r.get("link") else "") + "\n"
                    + (f"Заметка: {esc(note)}\n" if note else "")
                    + f"Мониторинг: {'🔔 вкл' if mon else '🔕 выкл'}\n\n"
                    "<i>📱 Конфиг — ручной WG-конфиг, ссылка автонастройки и QR\n"
                    "⏳ Срок · 📶 Лимит · 🚀 Скорость · 🐢 Замедление\n"
                    "🔗 Пара — срок и лимиты берутся у клиента awg0\n"
                    "🚪 Вход — точка входа (каскад)\n"
                    "🔔 Мониторинг — сообщу, когда клиент пропал (5 минут) и вернулся</i>",
                    ui.kb(("📱 Конфиг и QR", act.data("link", name)),
                          ("♻️ Обновить ссылку", act.data("lref", name)) if r.get("link_vk") else None,
                          ("🗑 Очистить ссылку", act.data("lclr", name)) if r.get("link") else None,
                          (f"{'✅' if auto else '⬜️'} Авто-обновление ссылки", act.data("lauto", name)),
                          ("⏳ Срок", act.data("exp", name)),
                          ("📶 Лимит", act.data("lim", name)),
                          ("🚀 Скорость", act.data("spd", name)),
                          ("🐢 Замедление", act.data("slow", name)),
                          ("🔗 Пара к awg0", act.data("pair", name)),
                          ("🚪 Вход (каскад)", act.data("entry", name)),
                          (f"{'🔕 Выключить' if mon else '🔔 Включить'} мониторинг", act.data("mon", name)),
                          ("📝 Заметка", act.data("note", name)),
                          ("✏️ Имя", act.data("ren", name)),
                          ("🗑 Удалить", act.data("del", name)),
                          ui.back(act.data("list"))))


# ── Добавить / переименовать ──────────────────────────────
@act("add")
async def _add(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    await ask.ask(cb, state, "turn_add", "Имя TURN-клиента: латиница, цифры, _ и -, до 32.", "turn")


@ask.on("turn_add")
async def _add_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    name = ask.text_of(msg)
    if not NAME_RE.match(name):
        await ask.retry(msg, state, ctx, "Имя: латиница, цифры, _ и -, до 32 символов")
        return
    r = await api.call("turn", "wg", "add", name)
    if not r.ok:
        await ask.retry(msg, state, ctx, r.message)
        return
    await _view(msg, state, name)


@act("ren")
async def _ren(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await ask.ask(cb, state, "turn_ren", f"Новое имя для <b>{esc(name)}</b>\n<i>латиница, цифры, _ и -, до 32</i>",
                  act.data("v", name), old=name)


@ask.on("turn_ren")
async def _ren_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    new = ask.text_of(msg)
    if not NAME_RE.match(new):
        await ask.retry(msg, state, ctx, "Имя: латиница, цифры, _ и -, до 32 символов")
        return
    r = await api.call("turn", "wg", "rename", ctx["old"], new)
    if not r.ok:
        await ask.retry(msg, state, ctx, r.message)
        return
    store.rename_note(store.TURNWG + ctx["old"], store.TURNWG + new)   # заметка переезжает с именем
    await _view(msg, state, new)


# ── Ссылка-конфиг ─────────────────────────────────────────
@act("link")
async def _link(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    r = await _row(name)
    # Ссылка уже сохранена за клиентом — показываем её и QR, VK не спрашиваем
    if r and r.get("link"):
        await _view(cb, state, name)
        await send_link(cb.bot, ui.chat_of(cb).chat.id, name, r["link"], "srtp")  # type: ignore[arg-type]
        return
    prof = "srtp"
    await ask.ask(cb, state, "turn_link",
                  f"Ссылка на звонок VK для <b>{esc(name)}</b> (профиль srtp).\n"
                  "<i>Вставь https://vk.ru/call/join/… — соберу ссылку-конфиг iOS (SRTP) и QR.\n"
                  "Для wdtt/csqtt заведи пользователя в разделе «Пользователи wdtt/csqtt».</i>",
                  act.data("v", name), name=name)


@ask.on("turn_link")
async def _link_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    name, vk = ctx["name"], ask.text_of(msg)
    if not (vk.startswith(("http://", "https://")) and not vk.startswith("vkturnproxy://")):
        await ask.retry(msg, state, ctx, "Нужна ссылка на звонок VK (https://vk.ru/call/join/…)")
        return
    r = await _row(name)
    prof = "srtp"
    res = await api.call("turn", "wg", "link", prof, name, vk)
    if not res.ok:
        await ask.retry(msg, state, ctx, res.message)
        return
    link = (res.log or "").strip()
    await _view(msg, state, name)
    await send_link(msg.bot, msg.chat.id, name, link, prof)   # type: ignore[arg-type]


@act("lref")
async def _lref(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    r = await _row(name)
    res = await api.call("turn", "wg", "link-refresh", name)
    if not res.ok:
        await ui.render(cb, ui.fail(res, "Ссылка"), ui.kb(ui.back(act.data("v", name))))
        return
    link = ((await _row(name)) or {}).get("link") or ""
    prof = "srtp"
    await _view(cb, state, name)
    await send_link(cb.bot, ui.chat_of(cb).chat.id, name, link, prof)   # type: ignore[arg-type]


@act("lclr")
async def _lclr(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await ui.confirm(cb, f"Очистить сохранённую ссылку-конфиг <b>{esc(name)}</b>?",
                     ("🗑 Очистить", act.data("lclrok", name)), act.data("v", name))


@act("lclrok")
async def _lclr_ok(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await _apply(cb, state, name, "Ссылка очищена", "turn", "wg", "link-clear", name)


@act("lauto")
async def _lauto(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    r = await _row(name)
    on = "0" if str((r or {}).get("link_auto")) == "1" else "1"
    await _apply(cb, state, name, "Авто-обновление " + ("включено" if on == "1" else "выключено"),
                 "turn", "wg", "link-auto", name, on)


# ── Срок / лимит / скорость / замедление ──────────────────
@act("exp")
async def _exp(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await ask.ask(cb, state, "turn_exp", f"Срок для <b>{esc(name)}</b>, дней (число).\n"
                  "<i>Пусто не принимается — чтобы снять срок, есть кнопка «♾ Снять срок».</i>",
                  act.data("v", name), name=name)


@ask.on("turn_exp")
async def _exp_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v = ask.text_of(msg)
    if not v.isdigit() or int(v) <= 0:
        await ask.retry(msg, state, ctx, "Дней — целое число больше 0")
        return
    ts = str(int(time.time()) + int(v) * 86400)
    await _apply(msg, state, ctx["name"], "Срок задан", "turn", "wg", "set", ctx["name"], "expires", ts)


@act("expc")
async def _expc(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await _apply(cb, state, name, "Срок снят", "turn", "wg", "set", name, "expires-clear")


@act("lim")
async def _lim(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await ask.ask(cb, state, "turn_lim", f"Лимит трафика для <b>{esc(name)}</b>, ГБ в месяц.",
                  act.data("v", name), name=name)


@ask.on("turn_lim")
async def _lim_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v = ask.text_of(msg)
    if not v.isdigit() or int(v) <= 0:
        await ask.retry(msg, state, ctx, "ГБ — целое число больше 0")
        return
    b = str(int(v) * 1073741824)
    await _apply(msg, state, ctx["name"], "Лимит задан", "turn", "wg", "set", ctx["name"], "limit", b)


@act("limc")
async def _limc(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await _apply(cb, state, name, "Лимит снят", "turn", "wg", "set", name, "limit-clear")


@act("spd")
async def _spd(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await ask.ask(cb, state, "turn_spd", f"Лимит скорости для <b>{esc(name)}</b>, Мбит/с.",
                  act.data("v", name), name=name)


@ask.on("turn_spd")
async def _spd_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v = ask.text_of(msg)
    if not v.isdigit() or int(v) <= 0:
        await ask.retry(msg, state, ctx, "Мбит/с — целое число больше 0")
        return
    await _apply(msg, state, ctx["name"], "Скорость задана", "turn", "wg", "set", ctx["name"], "speed", str(int(v)))


@act("spdc")
async def _spdc(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await _apply(cb, state, name, "Скорость снята", "turn", "wg", "set", name, "speed-clear")


@act("slow")
async def _slow(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await ask.ask(cb, state, "turn_slow", f"Замедлять <b>{esc(name)}</b> до, Мбит/с (вместо блокировки).",
                  act.data("v", name), name=name)


@ask.on("turn_slow")
async def _slow_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v = ask.text_of(msg)
    if not v.isdigit() or int(v) <= 0:
        await ask.retry(msg, state, ctx, "Мбит/с — целое число больше 0")
        return
    await _apply(msg, state, ctx["name"], "Замедление задано", "turn", "wg", "set", ctx["name"], "slow", str(int(v)))


# ── Пара к клиенту awg0 ───────────────────────────────────
@act("pair")
async def _pair(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    clients = await api.data("clients", "list", default=[]) or []
    cur = (await _row(name) or {}).get("peer") or ""
    items = [("— не связан —", act.data("pairs", name + "|-"))]
    items += [(("✅ " if c["name"] == cur else "") + c["name"], act.data("pairs", name + "|" + c["name"]))
              for c in clients if NAME_RE.match(str(c.get("name") or ""))][:15]
    await ui.render(cb, f"<b>🔗 Пара к клиенту awg0</b> для <b>{esc(name)}</b>\n\n"
                    "Срок и лимиты TURN-клиента будут браться у выбранного клиента awg0.",
                    ui.kb(items, ui.back(act.data("v", name))))


@act("pairs")
async def _pairs(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    name, _, target = arg.partition("|")
    if not NAME_RE.match(name):
        await cb.answer("Кнопка устарела — открой клиента заново", show_alert=True)
        return
    await _apply(cb, state, name, "Связь обновлена", "turn", "wg", "peer", name, target or "-")


# ── Вход (каскад) ─────────────────────────────────────────
@act("entry")
async def _entry(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    ents = await api.data("entry", "list", default=[]) or []
    cur = (await _row(name) or {}).get("entry") or ""
    items = [("Напрямую (по адресу сервера)", act.data("entrys", name + "|direct"))]
    items += [(("✅ " if e.get("name") == cur else "") + (e.get("name") or "напрямую")
               + (f" · {esc(str(e.get('addr') or ''))}" if e.get("addr") else ""),
               act.data("entrys", name + "|" + (e.get("name") or "direct")))
              for e in ents if e.get("name")]
    await ui.render(cb, f"<b>🚪 Вход (каскад)</b> для <b>{esc(name)}</b>\n\n"
                    "<i>Клиент подключается к адресу входа; порт — профиля. Список входов общий с awg0.</i>",
                    ui.kb(items,
                          ("🩺 Проверить проброс", act.data("echk", name)) if cur else None,
                          ui.back(act.data("v", name))))


@act("entrys")
async def _entrys(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    name, _, target = arg.partition("|")
    if not NAME_RE.match(name):
        await cb.answer("Кнопка устарела — открой клиента заново", show_alert=True)
        return
    await _apply(cb, state, name, "Вход обновлён", "turn", "wg", "set", name, "entry", target or "direct")


@act("echk")
async def _echk(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    r = await api.call("turn", "wg", "entry-check", name, timeout=60)
    body = ui.pre(r.log, 2000) if r.ok else ui.fail(r, "Проверка входа")
    await ui.render(cb, f"<b>🩺 Проверка входа</b> — {esc(name)}\n" + body,
                    ui.kb(ui.back(act.data("entry", name))))


# ── Заметка / мониторинг / удаление ───────────────────────
@act("note")
async def _note(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    cur = store.strip_tag(store.note(store.TURNWG + name))
    await ask.ask(cb, state, "turn_note",
                  f"Заметка для <b>{esc(name)}</b>" + (f"\n<i>сейчас: {esc(cur)}</i>" if cur else "")
                  + "\n<i>Пусто — убрать заметку.</i>", act.data("v", name), name=name)


@ask.on("turn_note")
async def _note_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    name = ctx["name"]
    text = store.strip_tag(ask.text_of(msg))[:store.NOTE_MAX]
    key = store.TURNWG + name
    if store.monitored(key):
        text = f"{text[:store.NOTE_MAX - len(store.MONITOR_TAG) - 1]} {store.MONITOR_TAG}".strip()
    store.set_note(key, text)
    await _view(msg, state, name)


@act("mon")
async def _mon(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    if not NAME_RE.match(name):
        await cb.answer("Кнопка устарела — открой клиента заново", show_alert=True)
        return
    key = store.TURNWG + name
    on = not store.monitored(key)
    store.set_monitored(key, on)
    with contextlib.suppress(Exception):
        await cb.answer("🔔 Мониторинг включён" if on else "🔕 Мониторинг выключен")
    await _view(cb, state, name)


@act("del")
async def _del(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    await ui.confirm(cb, f"Удалить TURN-клиента <b>{esc(name)}</b>? Его конфиг перестанет работать.",
                     ("🗑 Удалить", act.data("delok", name)), act.data("v", name))


@act("delok")
async def _del_ok(cb: CallbackQuery, state: FSMContext, name: str) -> None:
    r = await api.call("turn", "wg", "del", name)
    if not r.ok:
        await ui.render(cb, ui.fail(r, "Удаление"), ui.kb(ui.back(act.data("list"))))
        return
    store.drop_note(store.TURNWG + name)
    await _list(cb, state, "")


# ── Пользователи wdtt/csqtt (свой пароль на клиента) ──────
UN_LABEL = {"wdtt": "WDTT (SRTP-WRAP-A)", "csqtt": "csqtt"}


async def _urows(v: str) -> list[dict]:
    return (await api.data("turn", "users", v, default={}) or {}).get("rows") or []


def _uonline(r: dict) -> bool:
    return bool(int(r.get("sessions") or 0))


@act("users")
async def _users(cb: ui.Target, state: FSMContext, arg: str = "") -> None:
    v = arg if arg in UN_LABEL else "wdtt"
    rows = await _urows(v)
    lines = []
    for r in rows:
        pw = str(r.get("password") or "")
        lines.append(f"{'🟢' if _uonline(r) else '⚪️'} <code>{esc(pw)}</code>"
                     + (f" · {esc(str(r.get('name') or ''))}" if r.get("name") else "")
                     + (f" · {esc(str(r.get('ip') or ''))}" if r.get("ip") else "")
                     + (f" · ↓{ui.fmt_bytes(int(r.get('down') or 0))} ↑{ui.fmt_bytes(int(r.get('up') or 0))}"
                        if (r.get("down") or r.get("up")) else "")
                     + (" · ⛔️" if str(r.get("disabled")) == "1" else ""))
    items = [("➕ Добавить пользователя", act.data("uadd", v)),
             ("🚺 WDTT", act.data("users", "wdtt")), ("🚹 csqtt", act.data("users", "csqtt"))]
    items += [(f"{'🟢' if _uonline(r) else '⚪️'} {str(r.get('name') or r.get('password'))[:16]}",
               act.data("uv", v + "|" + str(r.get("password") or ""))) for r in rows[:12]]
    items.append(ui.back("turn"))
    await ui.render(cb,
                    f"<b>👤 Пользователи {esc(UN_LABEL[v])}</b>\n\n"
                    f"Всего: {len(rows)}\n\n" + ("\n".join(lines) or "Пользователей нет.")
                    + "\n\n<i>У wdtt/csqtt свой пароль на клиента (не как у обычного WG): имя, срок, "
                    "трафик, вкл/выкл, удаление, iOS-ссылка; у csqtt — ещё родная ссылка csqtt://.</i>",
                    ui.kb(*items))


@act("uadd")
async def _uadd(cb: CallbackQuery, state: FSMContext, v: str) -> None:
    if v not in UN_LABEL:
        await cb.answer("Кнопка устарела — открой список заново", show_alert=True)
        return
    await ask.ask(cb, state, "turn_uadd", f"Имя пользователя {esc(v)} (для заметки): латиница, цифры, _ и -, до 32.",
                  act.data("users", v), v=v)


@ask.on("turn_uadd")
async def _uadd_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v, name = ctx["v"], ask.text_of(msg)
    if not NAME_RE.match(name):
        await ask.retry(msg, state, ctx, "Имя: латиница, цифры, _ и -, до 32 символов")
        return
    r = await api.call("turn", "user-add", v, name, "0")
    if not r.ok or not isinstance(r.data, dict):
        await ask.retry(msg, state, ctx, r.message)
        return
    pw = r.data.get("password") or ""
    await ui.render(msg, f"✅ Пользователь <b>{esc(name)}</b> ({esc(v)}) создан.\n\n"
                    f"<i>Сохрани его ссылку в карточке пользователя (iOS-ссылка и QR"
                    + (", родная csqtt://" if v == "csqtt" else "") + ").</i>",
                    ui.kb(("👤 К пользователям", act.data("users", v)),
                          ("🔗 Родная ссылка", act.data("ulink", v + "|" + str(pw))) if v == "csqtt" else None,
                          ui.back("turn")))


@act("uv")
async def _uv(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    v, _, pw = arg.partition("|")
    if v not in UN_LABEL or not pw:
        await cb.answer("Кнопка устарела — открой список заново", show_alert=True)
        return
    rows = await _urows(v)
    r = next((x for x in rows if str(x.get("password")) == pw), None) or {"password": pw}
    off = str(r.get("disabled")) == "1"
    await ui.render(cb,
                    f"<b>👤 {esc(v)} · <code>{esc(pw)}</code></b>\n\n"
                    f"Имя: {esc(str(r.get('name') or '—'))}\n"
                    f"IP: <code>{esc(str(r.get('ip') or '—'))}</code>\n"
                    f"Статус: {'⛔️ выключен' if off else ('🟢 онлайн' if _uonline(r) else '⚪️ не подключался')}\n"
                    f"Трафик: ↓{ui.fmt_bytes(int(r.get('down') or 0))} ↑{ui.fmt_bytes(int(r.get('up') or 0))}\n"
                    f"Срок: {ui.fmt_expire(int(r.get('expires') or 0)) if r.get('expires') else 'бессрочно'}",
                    ui.kb(("▶️ Включить" if off else "⏸ Отключить", act.data("utgl", v + "|" + pw)),
                          ("➕ 30 дней", act.data("uext", v + "|" + pw)),
                          ("♻️ Сбросить трафик", act.data("urst", v + "|" + pw)),
                          ("📱 iOS-ссылка (VK)", act.data("uios", v + "|" + pw)),
                          ("🔗 Родная ссылка csqtt", act.data("ulink", v + "|" + pw)) if v == "csqtt" else None,
                          ("🗑 Удалить", act.data("udel", v + "|" + pw)),
                          ui.back(act.data("users", v))))


async def _uapply(cb: CallbackQuery, state: FSMContext, title: str, v: str, pw: str, *args: str) -> None:
    r = await api.call(*args)
    if not r.ok:
        await ui.render(cb, ui.fail(r, title), ui.kb(ui.back(act.data("uv", v + "|" + pw))))
        return
    with contextlib.suppress(Exception):
        await cb.answer(f"✅ {title}")
    await _uv(cb, state, v + "|" + pw)


@act("utgl")
async def _utgl(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    v, _, pw = arg.partition("|")
    rows = await _urows(v)
    r = next((x for x in rows if str(x.get("password")) == pw), None) or {}
    off = str(r.get("disabled")) != "1"
    await _uapply(cb, state, "Отключён" if off else "Включён", v, pw,
                  "turn", "user-toggle", v, pw, "off" if off else "on")


@act("uext")
async def _uext(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    v, _, pw = arg.partition("|")
    await _uapply(cb, state, "Продлён на 30 дней", v, pw, "turn", "user-extend", v, pw, "30")


@act("urst")
async def _urst(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    v, _, pw = arg.partition("|")
    await _uapply(cb, state, "Трафик сброшен", v, pw, "turn", "user-reset", v, pw)


@act("udel")
async def _udel(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    v, _, pw = arg.partition("|")
    await ui.confirm(cb, f"Удалить пользователя <code>{esc(pw)}</code> ({esc(v)})?",
                     ("🗑 Удалить", act.data("udelok", v + "|" + pw)), act.data("uv", v + "|" + pw))


@act("udelok")
async def _udelok(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    v, _, pw = arg.partition("|")
    r = await api.call("turn", "user-del", v, pw)
    if not r.ok:
        await ui.render(cb, ui.fail(r, "Удаление"), ui.kb(ui.back(act.data("users", v))))
        return
    with contextlib.suppress(Exception):
        await cb.answer("✅ Удалён")
    await _users(cb, state, v)


@act("ulink")
async def _ulink(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    v, _, pw = arg.partition("|")
    res = await api.call("turn", "user-link", v, pw)
    if not res.ok or not isinstance(res.data, dict) or not res.data.get("link"):
        await ui.render(cb, ui.fail(res, "Ссылка"), ui.kb(ui.back(act.data("users", v))))
        return
    link = res.data["link"]
    caption = (f"🔗 Родная ссылка {esc(v)}\n\n<code>{esc(link)}</code>\n\n"
               "<i>Открой в приложении или отсканируй QR.</i>")
    png = media.qr_png(link)
    chat = ui.chat_of(cb).chat.id
    if png:
        await cb.bot.send_photo(chat, BufferedInputFile(png, filename=f"{v}-{pw[:8]}.png"), caption=ui.clip(caption, 1024))
    else:
        await cb.bot.send_message(chat, ui.clip(caption))


@act("uios")
async def _uios(cb: CallbackQuery, state: FSMContext, arg: str) -> None:
    v, _, pw = arg.partition("|")
    if v not in UN_LABEL or not pw:
        await cb.answer("Кнопка устарела — открой список заново", show_alert=True)
        return
    await ask.ask(cb, state, "turn_uios",
                  f"Ссылка на звонок VK для пользователя <code>{esc(pw)}</code> ({esc(v)}).\n"
                  "<i>Вставь https://vk.ru/call/join/… — соберу ссылку-конфиг iOS и QR.</i>",
                  act.data("uv", v + "|" + pw), v=v, pw=pw)


@ask.on("turn_uios")
async def _uios_answer(msg: Message, state: FSMContext, ctx: ask.Ctx) -> None:
    v, pw, vk = ctx["v"], ctx["pw"], ask.text_of(msg)
    if not (vk.startswith(("http://", "https://")) and not vk.startswith("vkturnproxy://")):
        await ask.retry(msg, state, ctx, "Нужна ссылка на звонок VK (https://vk.ru/call/join/…)")
        return
    res = await api.call("turn", "user-ios", v, pw, vk)
    link = (res.log or "").strip()
    if not res.ok or not link.startswith("vkturnproxy://"):
        await ask.retry(msg, state, ctx, link or res.message or "Не удалось собрать ссылку")
        return
    await send_link(msg.bot, msg.chat.id, pw, link, v)  # type: ignore[arg-type]
