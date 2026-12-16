#!/usr/bin/env python3
"""Read-only access to the OpenChamber message store for the voice sidecar.

The OpenChamber desktop app keeps every chat session's FULL message text in
`~\\.config\\openchamber\\message-search.sqlite` (WAL mode - the app writes
concurrently; this module NEVER writes: every connection opens `mode=ro`).

Schema (probed 2026-12-15):
  sessions(id TEXT PK, directory, title, created_at ms, ..., archived_at,
           lifecycle_known)
  messages(seq INTEGER PK, id, message_id, session_id, role, created_at ms,
           text)
  messages_fts - FTS5 EXTERNAL CONTENT over messages:
           fts5(text, content='messages', content_rowid='seq',
                tokenize='trigram')
    -> messages_fts.rowid == messages.seq exactly (verified), so the FTS
    join is unambiguous. The trigram tokenizer needs >= 3 char queries;
    shorter queries and any FTS failure fall back to `LIKE '%q%'` (a full
    scan of ~7.7k rows is ~16 ms measured).

Search ranking: recency-weighted match count
(score = matching messages / (1 + age in days), age from the session's newest
matching message). Archived sessions are excluded UNLESS the query matches
only archived sessions. Max 2 snippets per session; snippets are +-120 chars
around the match, whitespace-collapsed, hard-capped at 400 chars.

Every public function returns a structured dict ({"ok": False, "error": ...}
on any failure) and NEVER raises into the HTTP layer.

Standalone diagnostics:  python sessions.py search <q> | recent | transcript <id>
Env override:            BASALT_OC_DB=<path to message-search.sqlite>
"""

import os
import sqlite3
import threading
import time

OC_DB = os.environ.get("BASALT_OC_DB") or os.path.join(
    os.path.expanduser("~"), ".config", "openchamber", "message-search.sqlite")

QUERY_TIMEOUT_S = 2.0          # sqlite busy timeout (WAL: readers never block writers)
SNIPPET_WINDOW = 120           # chars kept on each side of the match
SNIPPET_MAX = 400              # hard cap per snippet (ellipsis included)
MAX_SNIPPETS_PER_SESSION = 2   # dedupe per session
MSG_TEXT_CAP = 2000            # cap per message in a transcript
MATCH_ROW_CAP = 2000           # cap on messages scanned per search
TOOL_RESULT_BUDGET = 4000      # total tool-result payload cap (enforced by server.py)

# FTS5 availability is a property of the local sqlite3 build - check once.
_FTS = {"checked": False, "ok": False}


def _connect():
    """One read-only connection (mode=ro: this module never writes)."""
    uri = "file:///" + OC_DB.replace("\\", "/") + "?mode=ro"
    return sqlite3.connect(uri, uri=True, timeout=QUERY_TIMEOUT_S)


def _fts_ok(cur) -> bool:
    """Runtime FTS5 probe (external-content MATCH over a known phrase)."""
    if not _FTS["checked"]:
        try:
            cur.execute(
                "SELECT rowid FROM messages_fts "
                "WHERE messages_fts MATCH '\"the\"' LIMIT 1").fetchone()
            _FTS["ok"] = True
        except Exception:
            _FTS["ok"] = False
        _FTS["checked"] = True
    return _FTS["ok"]


def _like_pat(q: str) -> str:
    return "%" + q.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"


def _match_messages(cur, q: str):
    """Matching messages, newest first: (rows, via).

    rows = [(seq, session_id, role, created_at, text), ...]
    FTS5 (trigram phrase, external-content join on seq=rowid) when available
    and productive; LIKE '%q%' otherwise / as the correctness fallback.
    """
    if len(q) >= 3 and _fts_ok(cur):
        try:
            phrase = '"' + q.replace('"', '""') + '"'
            rows = cur.execute(
                "SELECT m.seq, m.session_id, m.role, m.created_at, m.text "
                "FROM messages_fts JOIN messages m ON m.seq = messages_fts.rowid "
                "WHERE messages_fts MATCH ? "
                "ORDER BY m.created_at DESC LIMIT ?",
                (phrase, MATCH_ROW_CAP)).fetchall()
            if rows:
                return rows, "fts"
        except Exception:
            pass                      # FTS quirk/absence -> LIKE below
    rows = cur.execute(
        "SELECT seq, session_id, role, created_at, text FROM messages "
        "WHERE text LIKE ? ESCAPE '\\' "
        "ORDER BY created_at DESC LIMIT ?",
        (_like_pat(q), MATCH_ROW_CAP)).fetchall()
    return rows, "like"


def _snippet(text: str, q: str) -> str:
    """+-SNIPPET_WINDOW chars around the first match, collapsed + hard-capped."""
    if not text:
        return ""
    low = text.lower()
    i = low.find(q.lower())
    if i < 0:
        i = 0
    start = max(0, i - SNIPPET_WINDOW)
    end = min(len(text), i + len(q) + SNIPPET_WINDOW)
    core = " ".join(text[start:end].split())
    prefix = "..." if start > 0 else ""
    suffix = "..." if end < len(text) else ""
    budget = SNIPPET_MAX - len(prefix) - len(suffix)
    if len(core) > budget:
        core = core[:max(0, budget)].rstrip()
    return prefix + core + suffix


def search(q: str, limit: int = 5) -> dict:
    """Search all past session messages; ranked hits with snippets.

    Returns {"ok": True, "query", "total", "via", "hits": [...]} where total
    is the number of MATCHING MESSAGES (before ranking/dedupe/cap) and hits
    holds at most `limit` entries (max MAX_SNIPPETS_PER_SESSION per session,
    newest sessions first). {"ok": False, "error": ...} when the DB is
    missing/unreadable.
    """
    q = (q or "").strip()
    if not q:
        return {"ok": True, "query": q, "total": 0, "via": "none", "hits": []}
    try:
        limit = max(1, min(int(limit), 20))
    except (TypeError, ValueError):
        limit = 5
    try:
        con = _connect()
    except Exception as exc:
        return {"ok": False, "error": f"openchamber db unavailable: {type(exc).__name__}: {exc}"}
    try:
        cur = con.cursor()
        rows, via = _match_messages(cur, q)
        total = len(rows)
        if not rows:
            return {"ok": True, "query": q, "total": 0, "via": via, "hits": []}
        # session metadata for the matched sessions (chunked IN lists)
        sids = sorted({r[1] for r in rows})
        meta = {}
        for i in range(0, len(sids), 400):
            chunk = sids[i:i + 400]
            marks = ",".join("?" * len(chunk))
            for r in cur.execute(
                    "SELECT id, title, directory, created_at, archived_at "
                    f"FROM sessions WHERE id IN ({marks})", chunk):
                meta[r[0]] = {"title": r[1] or "", "directory": r[2] or "",
                              "created": r[3] or 0,
                              "archived": r[4] is not None}
        # group per session; recency-weighted match count
        now_ms = int(time.time() * 1000)
        groups = {}
        for _seq, sid, role, at, text in rows:
            groups.setdefault(sid, []).append((at or 0, role, text))
        scored = []
        for sid, msgs in groups.items():
            m = meta.get(sid) or {"title": "", "directory": "",
                                  "created": 0, "archived": True}
            latest = max(a for a, _r, _t in msgs)
            age_days = max(0.0, (now_ms - latest) / 86400000.0)
            score = len(msgs) / (1.0 + age_days)
            scored.append((score, sid, m, msgs))
        scored.sort(key=lambda t: -t[0])
        # archived exclusion: keep archived only when nothing else matched
        non_arch = [t for t in scored if not t[2]["archived"]]
        pool = non_arch if non_arch else scored
        hits = []
        for _score, sid, m, msgs in pool:
            msgs.sort(key=lambda t: -t[0])          # newest matches first
            for at, role, text in msgs[:MAX_SNIPPETS_PER_SESSION]:
                if len(hits) >= limit:
                    break
                hits.append({"sessionId": sid, "title": m["title"],
                             "directory": m["directory"], "created": m["created"],
                             "role": role, "at": at,
                             "snippet": _snippet(text, q)})
            if len(hits) >= limit:
                break
        return {"ok": True, "query": q, "total": total, "via": via, "hits": hits}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}
    finally:
        try:
            con.close()
        except Exception:
            pass


def transcript(session_id: str, limit: int = 20) -> dict:
    """Latest `limit` messages of one session, OLDEST FIRST.

    {"ok": True, "session": {id,title,directory,created},
     "messages": [{role, at, text}, ...]} (text capped at MSG_TEXT_CAP).
    {"ok": False, "notFound": True, ...} for an unknown session id;
    {"ok": False, "error": ...} when the DB is missing/unreadable.
    """
    sid = (session_id or "").strip()
    if not sid:
        return {"ok": False, "error": "sessionId required"}
    try:
        limit = max(1, min(int(limit), 50))
    except (TypeError, ValueError):
        limit = 20
    try:
        con = _connect()
    except Exception as exc:
        return {"ok": False, "error": f"openchamber db unavailable: {type(exc).__name__}: {exc}"}
    try:
        cur = con.cursor()
        srow = cur.execute(
            "SELECT id, title, directory, created_at FROM sessions WHERE id = ?",
            (sid,)).fetchone()
        if not srow:
            return {"ok": False, "notFound": True,
                    "error": f"unknown session id {sid!r}"}
        rows = cur.execute(
            "SELECT role, created_at, text FROM messages "
            "WHERE session_id = ? ORDER BY seq DESC LIMIT ?",
            (sid, limit)).fetchall()
        msgs = [{"role": r, "at": a or 0, "text": (t or "")[:MSG_TEXT_CAP]}
                for r, a, t in reversed(rows)]
        return {"ok": True,
                "session": {"id": srow[0], "title": srow[1] or "",
                            "directory": srow[2] or "", "created": srow[3] or 0},
                "messages": msgs}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}
    finally:
        try:
            con.close()
        except Exception:
            pass


def recent(limit: int = 8) -> dict:
    """Sessions by recency: lastAt = max(created_at, newest message created_at).

    {"ok": True, "sessions": [{id,title,directory,created,lastAt}, ...]}
    newest first. Archived sessions are included (the mission's archived
    exclusion applies to search() only).
    """
    try:
        limit = max(1, min(int(limit), 30))
    except (TypeError, ValueError):
        limit = 8
    try:
        con = _connect()
    except Exception as exc:
        return {"ok": False, "error": f"openchamber db unavailable: {type(exc).__name__}: {exc}"}
    try:
        cur = con.cursor()
        rows = cur.execute(
            "SELECT s.id, s.title, s.directory, s.created_at, "
            "MAX(s.created_at, IFNULL(MAX(m.created_at), 0)) AS last_at "
            "FROM sessions s LEFT JOIN messages m ON m.session_id = s.id "
            "GROUP BY s.id ORDER BY last_at DESC LIMIT ?",
            (limit,)).fetchall()
        return {"ok": True, "sessions": [
            {"id": r[0], "title": r[1] or "", "directory": r[2] or "",
             "created": r[3] or 0, "lastAt": r[4] or 0} for r in rows]}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}
    finally:
        try:
            con.close()
        except Exception:
            pass


# ---------- /health support: cheap cached DB status ----------
_DB_STATUS = {"at": 0.0, "db": False, "count": 0}
_DB_LOCK = threading.Lock()
_DB_STATUS_TTL_S = 60.0


def db_status() -> dict:
    """{"db": bool, "count": int} - existence + message count, cached ~60 s.

    Never raises: a missing/unreadable DB reports db/count truthfully.
    """
    with _DB_LOCK:
        now = time.monotonic()
        if now - _DB_STATUS["at"] < _DB_STATUS_TTL_S:
            return {"db": _DB_STATUS["db"], "count": _DB_STATUS["count"]}
        exists = os.path.isfile(OC_DB)
        count = 0
        if exists:
            try:
                con = _connect()
                try:
                    count = int(con.execute(
                        "SELECT COUNT(*) FROM messages").fetchone()[0])
                finally:
                    con.close()
            except Exception:
                count = 0               # exists but unreadable: db true, count 0
        _DB_STATUS.update(at=now, db=exists, count=count)
        return {"db": exists, "count": count}


if __name__ == "__main__":
    import json
    import sys
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    args = sys.argv[1:]
    if not args:
        print(json.dumps({"db": OC_DB, **db_status()}, indent=1))
    elif args[0] == "search":
        print(json.dumps(search(" ".join(args[1:]) or "nemotron"), indent=1))
    elif args[0] == "recent":
        print(json.dumps(recent(), indent=1))
    elif args[0] == "transcript":
        print(json.dumps(transcript(args[1] if len(args) > 1 else ""), indent=1))
    else:
        print("usage: sessions.py [search <q> | recent | transcript <id>]")