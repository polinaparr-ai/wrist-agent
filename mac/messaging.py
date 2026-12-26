"""Messages, WhatsApp and Titan email for the Wrist Agent Mac agent.

Reads come from the apps' own databases on this Mac (read-only); sends go
through the apps themselves. Every send has already been confirmed on the watch.

  Messages  ~/Library/Messages/chat.db, sends via AppleScript to Messages.
  WhatsApp  WhatsApp's ChatStorage.sqlite, sends by opening the chat with the
            text filled in and pressing Return, then checks it really went.
  Titan     IMAP/SMTP (imap.titan.email / smtp.titan.email). The password is
            kept in the login keychain, never in config.json:
              security add-generic-password -s wrist-agent-titan -a you@yourdomain.com -w

Python 3.9, standard library only.
"""
import datetime
import email
import email.header
import email.policy
import email.utils
import html
import imaplib
import re
import smtplib
import sqlite3
import subprocess
import time
import urllib.parse
from email.message import EmailMessage
from pathlib import Path

HOME = Path.home()
CHAT_DB = HOME / "Library/Messages/chat.db"
WA_DB = HOME / "Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"
ADDRESS_BOOK = HOME / "Library/Application Support/AddressBook"
APPLE_EPOCH = 978307200  # 2001-01-01 in Unix time
KEYCHAIN_SERVICE = "wrist-agent-titan"
FDA_HELP = ("Give Full Disk Access to the Python that runs the Mac agent "
            "(System Settings › Privacy & Security › Full Disk Access), then restart it with "
            "`launchctl kickstart -k gui/$(id -u)/com.wristagent.mac`.")


def _open(path):
    try:
        db = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
        db.execute("SELECT 1 FROM sqlite_master LIMIT 1")
        return db
    except sqlite3.Error as e:
        raise RuntimeError(f"Can't read {path.name} ({e}). {FDA_HELP}")


def _when(apple_time):
    if not apple_time:
        return None
    t = float(apple_time)
    if t > 1e12:  # Messages stores nanoseconds
        t /= 1e9
    return datetime.datetime.fromtimestamp(t + APPLE_EPOCH).strftime("%Y-%m-%d %H:%M")


def _digits(s):
    return re.sub(r"\D", "", s or "")


def _phone_key(s):
    d = _digits(s)
    return d[-9:] if len(d) >= 7 else None


def _looks_like_handle(s):
    return "@" in s or len(_digits(s)) >= 7 and not re.search(r"[A-Za-z]", s)


def _osascript(script, *args):
    p = subprocess.run(["osascript", "-", *args], input=script, capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        raise RuntimeError(p.stderr.strip()[-500:] or "AppleScript failed.")
    return p.stdout.strip()


# ---------- Contacts ----------
_contacts = {"at": 0, "by_handle": {}, "people": []}


def contacts():
    """(handle -> name, [(name, [handles])]) from the Contacts databases, cached for 10 minutes."""
    if time.time() - _contacts["at"] < 600:
        return _contacts["by_handle"], _contacts["people"]
    people = {}
    for path in list(ADDRESS_BOOK.glob("Sources/*/AddressBook-v22.abcddb")) + [ADDRESS_BOOK / "AddressBook-v22.abcddb"]:
        if not path.exists():
            continue
        try:
            db = _open(path)
            names = {pk: " ".join(x for x in (first, last) if x) or org
                     for pk, first, last, org in db.execute("SELECT Z_PK, ZFIRSTNAME, ZLASTNAME, ZORGANIZATION FROM ZABCDRECORD")}
            rows = list(db.execute("SELECT ZOWNER, ZFULLNUMBER FROM ZABCDPHONENUMBER"))
            rows += list(db.execute("SELECT ZOWNER, ZADDRESS FROM ZABCDEMAILADDRESS"))
            db.close()
        except (RuntimeError, sqlite3.Error):
            continue
        for owner, handle in rows:
            name = names.get(owner)
            if name and handle:
                people.setdefault(name, set()).add(handle)
    by_handle = {}
    for name, handles in people.items():
        for h in handles:
            by_handle[_phone_key(h) or h.lower()] = name
    _contacts.update(at=time.time(), by_handle=by_handle, people=[(n, sorted(h)) for n, h in people.items()])
    return by_handle, _contacts["people"]


def name_for(handle):
    if not handle:
        return None
    by_handle, _ = contacts()
    return by_handle.get(_phone_key(handle) or handle.lower())


def find_people(query):
    """Contacts whose name matches: exact (case-insensitive) first, then every word as a prefix."""
    _, people = contacts()
    q = query.lower().strip()
    exact = [p for p in people if p[0].lower() == q]
    if exact:
        return exact
    words = q.split()
    return [p for p in people if all(any(part.startswith(w) for part in p[0].lower().split()) for w in words)]


# ---------- Messages (iMessage / SMS) ----------
def _message_text(text, body):
    if text:
        return text
    if not body:
        return None
    # Newer macOS keeps the text only inside an archived NSAttributedString.
    i = body.find(b"NSString")
    if i < 0:
        return None
    j = body.find(b"\x01+", i)
    if j < 0:
        return None
    j += 2
    n = body[j]
    j += 1
    if n == 0x81:
        n, j = int.from_bytes(body[j:j + 2], "little"), j + 2
    elif n == 0x82:
        n, j = int.from_bytes(body[j:j + 4], "little"), j + 4
    return body[j:j + n].decode("utf-8", "replace")


def messages_read(p):
    db = _open(CHAT_DB)
    where, args = ["(m.text IS NOT NULL OR m.attributedBody IS NOT NULL)", "m.associated_message_type = 0"], []
    if p.get("unread_only"):
        where.append("m.is_from_me = 0 AND m.is_read = 0")
    contact = (p.get("contact") or "").strip()
    if contact:
        handles = [contact] if _looks_like_handle(contact) else [h for _, hs in find_people(contact) for h in hs]
        keys = {_phone_key(h) or h.lower() for h in handles}
        ids = [rid for rid, hid in db.execute("SELECT ROWID, id FROM handle") if (_phone_key(hid) or hid.lower()) in keys]
        cond = ["c.display_name LIKE ?"]
        args.append(f"%{contact}%")
        if ids:
            cond.append(f"m.handle_id IN ({','.join('?' * len(ids))})")
            cond.append(f"c.ROWID IN (SELECT chat_id FROM chat_handle_join WHERE handle_id IN ({','.join('?' * len(ids))}))")
            args += ids + ids
        where.append("(" + " OR ".join(cond) + ")")
    rows = db.execute(f"""
        SELECT m.date, m.text, m.attributedBody, m.is_from_me, h.id, c.display_name, c.chat_identifier, m.cache_has_attachments
        FROM message m
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        LEFT JOIN chat c ON c.ROWID = cmj.chat_id
        WHERE {' AND '.join(where)}
        ORDER BY m.date DESC LIMIT ?""", (*args, int(p.get("max") or 15))).fetchall()
    db.close()
    out = []
    for date, text, body, mine, handle, group, chat_id, attach in rows:
        text = _message_text(text, body)
        if not text and not attach:
            continue
        sender = "me" if mine else (name_for(handle) or handle or "unknown")
        item = {"time": _when(date), "from": sender, "text": (text or "").replace("\ufffc", "").strip() or "[attachment]"}
        if group:
            item["group"] = group
        elif mine and chat_id:
            item["to"] = name_for(chat_id) or chat_id
        out.append(item)
    if not out:
        return {"messages": [], "note": "No matching messages." + (" No contact found with that name." if contact and not _looks_like_handle(contact) and not find_people(contact) else "")}
    return {"messages": out}


SEND_IMESSAGE = """
on run argv
  set target to item 1 of argv
  set msg to item 2 of argv
  set kind to item 3 of argv
  tell application "Messages"
    if kind is "chat" then
      send msg to chat id target
    else
      try
        send msg to participant target of (1st account whose service type = iMessage)
      on error
        send msg to participant target of (1st account whose service type = SMS)
      end try
    end if
  end tell
end run
"""


def messages_send(p):
    to, text = p["to"].strip(), p["text"]
    if _looks_like_handle(to):
        target, kind, label = to, "buddy", to
    else:
        db = _open(CHAT_DB)
        groups = db.execute("SELECT guid, display_name FROM chat WHERE display_name LIKE ? ORDER BY ROWID DESC", (f"%{to}%",)).fetchall()
        db.close()
        exact = [g for g in groups if g[1].lower() == to.lower()]
        groups = exact or groups
        people = find_people(to)
        if len(groups) == 1 and not people:
            target, kind, label = groups[0][0], "chat", groups[0][1]
        elif len(people) == 1 and not groups:
            name, handles = people[0]
            phones = [h for h in handles if "@" not in h]
            target, kind, label = (phones or handles)[0], "buddy", name
        elif not people and not groups:
            raise RuntimeError(f"No contact or group called '{to}' in Contacts or Messages.")
        else:
            options = [n for n, _ in people] + [g[1] for g in groups]
            raise RuntimeError(f"'{to}' matches several: {', '.join(options[:6])}. Say which one.")
    _osascript(SEND_IMESSAGE, target, text, kind)
    return {"sent": True, "to": label, "via": target if kind == "buddy" else "group chat"}


# ---------- WhatsApp ----------
def _wa_sessions(db, name):
    rows = db.execute("""SELECT Z_PK, ZPARTNERNAME, ZCONTACTJID, ZSESSIONTYPE FROM ZWACHATSESSION
                         WHERE ZREMOVED = 0 AND ZCONTACTJID NOT LIKE '%broadcast' AND ZPARTNERNAME LIKE ?
                         ORDER BY ZLASTMESSAGEDATE DESC""", (f"%{name}%",)).fetchall()
    exact = [r for r in rows if (r[1] or "").lower() == name.lower()]
    return exact or rows


def whatsapp_read(p):
    db = _open(WA_DB)
    where, args = ["s.ZCONTACTJID NOT LIKE '%broadcast'", "m.ZMESSAGETYPE NOT IN (6, 10)"], []
    contact = (p.get("contact") or "").strip()
    if contact:
        if _looks_like_handle(contact):
            where.append("s.ZCONTACTJID LIKE ?")
            args.append(f"%{_digits(contact)[-9:]}%@%")
        else:
            ids = [r[0] for r in _wa_sessions(db, contact)]
            if not ids:
                db.close()
                return {"messages": [], "note": f"No WhatsApp chat called '{contact}'."}
            where.append(f"s.Z_PK IN ({','.join('?' * len(ids))})")
            args += ids
    if p.get("unread_only"):
        where.append("s.ZUNREADCOUNT > 0 AND m.ZISFROMME = 0")
    rows = db.execute(f"""
        SELECT m.ZMESSAGEDATE, m.ZTEXT, m.ZISFROMME, s.ZPARTNERNAME, s.ZSESSIONTYPE, gm.ZCONTACTNAME, m.ZPUSHNAME, s.ZUNREADCOUNT
        FROM ZWAMESSAGE m
        JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
        LEFT JOIN ZWAGROUPMEMBER gm ON gm.Z_PK = m.ZGROUPMEMBER
        WHERE {' AND '.join(where)}
        ORDER BY m.ZMESSAGEDATE DESC LIMIT ?""", (*args, int(p.get("max") or 15) * (3 if p.get("unread_only") else 1))).fetchall()
    db.close()
    out, per_chat = [], {}
    for date, text, mine, chat, stype, member, push, unread in rows:
        if p.get("unread_only"):  # only each chat's unread tail
            per_chat[chat] = per_chat.get(chat, 0) + 1
            if per_chat[chat] > (unread or 0):
                continue
        group = stype == 1
        sender = "me" if mine else ((member or push or "someone") if group else chat)
        item = {"time": _when(date), "from": sender, "text": text or "[media]"}
        if group:
            item["group"] = chat
        elif mine:
            item["to"] = chat
        out.append(item)
    out = out[:int(p.get("max") or 15)]
    return {"messages": out} if out else {"messages": [], "note": "No matching messages."}


PRESS_RETURN = """
tell application "WhatsApp" to activate
delay 0.4
tell application "System Events" to key code 36
"""


def whatsapp_send(p):
    to, text = p["to"].strip(), p["text"]
    db = _open(WA_DB)
    if _looks_like_handle(to):
        phone, label = _digits(to), to
        session = db.execute("SELECT Z_PK FROM ZWACHATSESSION WHERE ZCONTACTJID LIKE ?", (f"%{phone[-9:]}@s.whatsapp.net",)).fetchone()
        session = session[0] if session else None
    else:
        matches = _wa_sessions(db, to)
        people = [m for m in matches if m[3] == 0]
        if not people:
            groups = [m for m in matches if m[3] == 1]
            db.close()
            if groups:
                raise RuntimeError(f"'{groups[0][1]}' is a group. WhatsApp only lets the Mac agent send to one person.")
            raise RuntimeError(f"No WhatsApp chat with '{to}'. Say their number instead.")
        if len(people) > 1:
            db.close()
            raise RuntimeError(f"'{to}' matches several WhatsApp chats: {', '.join(m[1] for m in people[:6])}. Say which one.")
        session, label, jid = people[0][0], people[0][1], people[0][2]
        phone = jid.split("@")[0]
    before = db.execute("SELECT COALESCE(MAX(Z_PK), 0) FROM ZWAMESSAGE").fetchone()[0]
    db.close()
    url = "whatsapp://send?" + urllib.parse.urlencode({"phone": phone, "text": text}, quote_via=urllib.parse.quote)
    subprocess.run(["open", url], check=True)
    time.sleep(3)
    try:
        _osascript(PRESS_RETURN)
    except RuntimeError as e:
        raise RuntimeError("WhatsApp opened the chat with the message typed in, but couldn't press Send: " + str(e)[:200] +
                           " Allow the Mac agent's Python under System Settings › Privacy & Security › Accessibility.")
    for _ in range(10):  # confirm it really left
        time.sleep(1)
        db = _open(WA_DB)
        sent = db.execute("SELECT 1 FROM ZWAMESSAGE WHERE Z_PK > ? AND ZISFROMME = 1 AND ZTEXT = ?" +
                          (" AND ZCHATSESSION = ?" if session else ""),
                          (before, text, session) if session else (before, text)).fetchone()
        db.close()
        if sent:
            return {"sent": True, "to": label}
    raise RuntimeError("WhatsApp didn't confirm sending (the Mac may be locked). The message is typed into the chat on the Mac; check it.")


# ---------- Titan email ----------
def _titan(cfg):
    t = cfg.get("titan") or {}
    if not t.get("email"):
        raise RuntimeError("Titan isn't set up: add \"titan\": {\"email\": \"you@yourdomain.com\"} to ~/.wrist-agent/config.json.")
    p = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", t["email"], "-w"],
                       capture_output=True, text=True)
    if p.returncode != 0 or not p.stdout.strip():
        raise RuntimeError(f"No Titan password in the keychain. Run: security add-generic-password -s {KEYCHAIN_SERVICE} -a {t['email']} -w")
    return t["email"], p.stdout.rstrip("\n"), t.get("imap_host", "imap.titan.email"), t.get("smtp_host", "smtp.titan.email")


def _imap(cfg, ssl_ctx):
    user, password, host, _ = _titan(cfg)
    m = imaplib.IMAP4_SSL(host, 993, ssl_context=ssl_ctx, timeout=30)
    try:
        m.login(user, password)
    except imaplib.IMAP4.error as e:
        raise RuntimeError(f"Titan rejected the login ({e}). Check the keychain password.")
    return m


def _quote(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _select(m, folder):
    typ, _ = m.select(_quote(folder or "INBOX"), readonly=True)
    if typ != "OK":
        raise RuntimeError(f"No Titan folder called '{folder}'.")


def _header(v):
    return str(email.header.make_header(email.header.decode_header(v or ""))).strip()


def titan_search(cfg, ssl_ctx, p):
    m = _imap(cfg, ssl_ctx)
    try:
        _select(m, p.get("folder"))
        crit = ["UNSEEN"] if p.get("unread_only") else []
        q = (p.get("query") or "").strip()
        if q and not q.isascii():
            m.literal = q.encode("utf-8")  # sent as a literal after TEXT
            typ, data = m.uid("SEARCH", "CHARSET", "UTF-8", *crit, "TEXT")
        else:
            typ, data = m.uid("SEARCH", *(crit + ["TEXT", _quote(q)] if q else crit or ["ALL"]))
        uids = data[0].split()[-int(p.get("max") or 8):][::-1] if typ == "OK" and data[0] else []
        out = []
        for uid in uids:
            typ, d = m.uid("FETCH", uid, "(FLAGS BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)])")
            if typ != "OK" or not d or not isinstance(d[0], tuple):
                continue
            h = email.message_from_bytes(d[0][1])
            out.append({"uid": uid.decode(), "from": _header(h["From"]), "subject": _header(h["Subject"]),
                        "date": _header(h["Date"]), "unread": b"\\Seen" not in d[0][0]})
        return {"emails": out} if out else {"emails": [], "note": "No matching emails."}
    finally:
        m.logout()


def _body_text(msg):
    part = msg.get_body(preferencelist=("plain", "html"))
    if not part:
        return ""
    text = part.get_content()
    if part.get_content_type() == "text/html":
        text = re.sub(r"(?is)<(script|style).*?</\1>", " ", text)
        text = re.sub(r"(?i)<br\s*/?>|</p>|</div>", "\n", text)
        text = html.unescape(re.sub(r"<[^>]+>", " ", text))
    return re.sub(r"\n\s*\n+", "\n\n", re.sub(r"[ \t]+", " ", text)).strip()


def _fetch(m, uid):
    typ, d = m.uid("FETCH", str(uid), "(BODY.PEEK[])")
    if typ != "OK" or not d or not isinstance(d[0], tuple):
        raise RuntimeError(f"No Titan email with uid {uid}.")
    return email.message_from_bytes(d[0][1], policy=email.policy.default)


def titan_read(cfg, ssl_ctx, p):
    m = _imap(cfg, ssl_ctx)
    try:
        _select(m, p.get("folder"))
        msg = _fetch(m, p["uid"])
    finally:
        m.logout()
    attachments = [a.get_filename() for a in msg.iter_attachments() if a.get_filename()]
    out = {"from": str(msg["From"] or ""), "to": str(msg["To"] or ""), "cc": str(msg["Cc"] or ""),
           "subject": str(msg["Subject"] or ""), "date": str(msg["Date"] or ""), "body": _body_text(msg)[:8000]}
    if attachments:
        out["attachments"] = attachments
    return out


def titan_send(cfg, ssl_ctx, p):
    user, password, _, smtp_host = _titan(cfg)
    msg = EmailMessage()
    to, subject = (p.get("to") or "").strip(), (p.get("subject") or "").strip()
    if p.get("reply_to_uid"):
        m = _imap(cfg, ssl_ctx)
        try:
            _select(m, "INBOX")
            orig = _fetch(m, p["reply_to_uid"])
        finally:
            m.logout()
        to = to or str(orig["Reply-To"] or orig["From"])
        osub = str(orig["Subject"] or "")
        subject = subject or (osub if osub.lower().startswith("re:") else "Re: " + osub)
        if orig["Message-ID"]:
            msg["In-Reply-To"] = orig["Message-ID"]
            msg["References"] = (str(orig["References"] or "") + " " + orig["Message-ID"]).strip()
    if not to:
        raise RuntimeError("No recipient.")
    name = (cfg.get("titan") or {}).get("name")
    msg["From"] = email.utils.formataddr((name, user)) if name else user
    msg["To"] = to
    if p.get("cc"):
        msg["Cc"] = p["cc"]
    msg["Subject"] = subject or "(no subject)"
    msg["Date"] = email.utils.formatdate(localtime=True)
    msg["Message-ID"] = email.utils.make_msgid(domain=user.split("@")[-1])
    msg.set_content(p["body"])
    with smtplib.SMTP_SSL(smtp_host, 465, context=ssl_ctx, timeout=30) as s:
        s.login(user, password)
        s.send_message(msg)
    saved = _save_sent(cfg, ssl_ctx, msg)
    return {"sent": True, "to": to, "subject": msg["Subject"], "saved_to_sent": saved}


def _save_sent(cfg, ssl_ctx, msg):
    """Keep a copy in the Sent folder, as a mail app would. Best effort."""
    try:
        m = _imap(cfg, ssl_ctx)
        try:
            typ, folders = m.list()
            sent = next((f.decode().rsplit(' "', 1)[-1].strip('"') for f in folders or [] if b"\\Sent" in f), None)
            sent = sent or next((f.decode().rsplit(' "', 1)[-1].strip('"') for f in folders or [] if b"Sent" in f), "Sent")
            typ, _ = m.append(_quote(sent), "\\Seen", imaplib.Time2Internaldate(time.time()), msg.as_bytes())
            return typ == "OK"
        finally:
            m.logout()
    except Exception:
        return False


# ---------- wiring ----------
def features(cfg):
    """What this Mac can do, reported to the gateway so the agent only offers working tools."""
    out = []
    for name, path in (("messages", CHAT_DB), ("whatsapp", WA_DB)):
        if cfg.get(name, True) is not False and path.exists():
            try:
                _open(path).close()
                out.append(name)
            except RuntimeError:
                pass
    if (cfg.get("titan") or {}).get("email"):
        out.append("titan")
    return out


def handlers(ssl_ctx):
    def chats_read(cfg, p):
        return whatsapp_read(p) if p.get("app") == "whatsapp" else messages_read(p)

    def chat_send(cfg, p):
        return whatsapp_send(p) if p.get("app") == "whatsapp" else messages_send(p)

    return {
        "chats_read": chats_read,
        "chat_send": chat_send,
        "titan_search": lambda cfg, p: titan_search(cfg, ssl_ctx, p),
        "titan_read": lambda cfg, p: titan_read(cfg, ssl_ctx, p),
        "titan_send": lambda cfg, p: titan_send(cfg, ssl_ctx, p),
    }
