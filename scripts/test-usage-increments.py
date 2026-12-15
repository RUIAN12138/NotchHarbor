"""Offline incremental usage checks. All logs and caches are temporary fixtures."""
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import tempfile
from unittest.mock import patch

import agent_usage as usage

now = int(datetime.now().replace(hour=12, minute=0, second=0, microsecond=0).timestamp())
stamp = datetime.fromtimestamp(now - 30, timezone.utc).isoformat()


def line(total=None, delta=None, model=None, plan=None, timestamp=stamp):
    info = {}
    if total is not None:
        info["total_token_usage"] = {"total_tokens": total}
    if delta is not None:
        info["last_token_usage"] = {"input_tokens": delta, "total_tokens": delta}
    payload = {"type": "token_count", "info": info}
    if model is not None:
        payload["model"] = model
    if plan is not None:
        payload["rate_limits"] = {"plan_type": plan}
    return json.dumps({"payload": payload, "timestamp": timestamp}).encode() + b"\n"


# A model-only or plan-only record may precede the first counter. Check both
# compact and formatted JSON, including a long, unrelated tool result.
for record in (
    b'{"payload":{"model":"gpt-5"}}',
    b'{"payload": {"rate_limits":{}}}',
    line(50),
    b'{"payload":{"type":"tool_result","data":"' + b'x' * 524288 + b'"}}',
    b'{"payload":{"model_name":"token_counts"}}',
    b'{"payload":{"type":"rate_limits_reset"}}',
    b'{"payload":{"data":"escaped \\"model\\""}}',
    b'{"type":"token_count"}',
):
    expected = any(key in record for key in (b'"token_count"', b'"rate_limits"', b'"model"'))
    assert bool(usage._CODEX_USAGE_MARKER.search(record)) == expected
print("PASS: cold scan preserves usage, model and plan record matching")


with tempfile.TemporaryDirectory() as temp:
    home = Path(temp)
    logs = home / ".codex/sessions"
    logs.mkdir(parents=True)
    log = logs / "rollout-a.jsonl"
    memo = home / ".multiagent-notch/codex-session-usage-cache.json"
    offsets = []
    reader = usage._parse_codex_stream

    def tracked(stream, *args, **kwargs):
        offsets.append(stream.tell())
        return reader(stream, *args, **kwargs)

    def scan(expected_start=None, current=now):
        offsets.clear()
        with patch.object(usage, "_parse_codex_stream", side_effect=tracked):
            value = usage._scan_codex_history(home, current)
        assert offsets == ([] if expected_start is None else [expected_start]), offsets
        with log.open("rb") as stream:
            days, plan = reader(stream, log.stat().st_mtime, current - 366 * 86400, current)
        fresh = usage._daily_token_summary({k: v[0] for k, v in days.items()},
                                          {k: v[1] for k, v in days.items()}, current) or {}
        if plan:
            fresh["planName"] = plan
        assert value == (fresh or None), (value, fresh)
        return value

    private = b'{"payload":{"text":"PRIVATE_CONTENT"}}\n'
    log.write_bytes(private * 400 + line(10, 10, "gpt-5-PRIVATE_ALIAS", "plus"))
    assert scan(0)["tokensAllTime"] == 10
    scan()
    assert (memo.stat().st_mode & 0o077) == 0
    assert "PRIVATE" not in memo.read_text()
    for entry in [line(10, 10), line(20, 10), line(None, 10), line(40), line(1),
                  line(6, 5, "gemini-flash"), line(12, 6), line(600), line(900, plan="pro")]:
        length = log.stat().st_size
        with log.open("ab") as handle:
            handle.write(entry)
        scan(length)
    # A live writer may stop in the middle of a multibyte or JSON record.
    length = log.stat().st_size
    partial = line(999, 99)
    with log.open("ab") as handle:
        handle.write(partial[:43])
    scan(length)
    with log.open("ab") as handle:
        handle.write(partial[43:])
    scan(0)
    # A small rewrite followed by growth (same inode) must not reuse counters.
    with log.open("r+b") as handle:
        handle.write(b'{"payload":{"text":"CHANGED_CONTENT"}}\n')
        handle.seek(0, 2)
        handle.write(line(1100))
    scan(0)
    log.write_bytes(line(91, 91))
    assert scan(0)["tokensAllTime"] == 91
    old = log.stat()
    other = logs / "replacement"
    other.write_bytes(line(72, 72))
    os.utime(other, ns=(old.st_atime_ns, old.st_mtime_ns))
    other.replace(log)
    assert scan(0)["tokensAllTime"] == 72
    broken = json.loads(memo.read_text())
    broken["files"][str(log)]["resume"]["costs"] = {"bad": "invalid"}
    memo.write_text(json.dumps(broken))
    with log.open("ab") as handle:
        handle.write(line(93))
    assert scan(0)["tokensAllTime"] == 93
    with log.open("ab") as handle:
        handle.write(line(94))
    scan(0, current=now+86400)
    # Avoid charge drift when many tiny increments cross a rounding boundary.
    log.write_bytes(line(1, 1))
    scan(0)
    for i in range(2, 34):
        start = log.stat().st_size
        with log.open("ab") as handle:
            handle.write(line(i, 1))
        result = scan(start)
    assert result["daily"][-1]["costUSD"] == 0.0001
    log.write_bytes(b'{"model":' + b"[" * 1200 + b"0" + b"]" * 1200 + b"}\n" + line(44, 44))
    assert scan(0)["tokensAllTime"] == 44
    log.write_bytes(line(44, 44).rstrip(b"\n"))
    assert scan(0)["tokensAllTime"] == 44
    with log.open("ab") as handle:
        handle.write(b"\n" + line(49, 5))
    assert scan(0)["tokensAllTime"] == 49

today = datetime.fromtimestamp(now).date()
dates = {(today - timedelta(days=i)).isoformat(): 5 for i in range(385)}
annual = usage._daily_token_summary(dates, {}, now)["daily"]
assert len(annual) == 365 and annual[0]["dayKey"] == (today - timedelta(days=364)).isoformat()
assert len(usage._parse_daily_usage(annual)) == 365
print("PASS: bounded Codex appends, replay, legacy counters, partial lines, rotation, precision, private text, annual history")


with tempfile.TemporaryDirectory() as temp:
    home = Path(temp)
    root = home / ".claude/projects/sample"
    root.mkdir(parents=True)
    log = root / "a.jsonl"
    def event(rid, model, n):
        return json.dumps({"timestamp":stamp, "requestId":rid, "text":"DO_NOT_CACHE",
                           "message":{"model":model, "usage":{"input_tokens":n}}}) + "\n"
    e = event("private-id", "claude-sonnet", 8)
    log.write_text(e + event("ds", "deepseek-chat", 15))
    (root / "b.jsonl").write_text(e)
    first = usage._load_local_history_cache(home, now)
    assert first["claude"]["tokensAllTime"] == 8 and first["deepseek"]["tokensAllTime"] == 15
    saved = (home / ".multiagent-notch/token-history-cache.json").read_text()
    assert "private-id" not in saved and "DO_NOT_CACHE" not in saved
    with patch.object(usage, "_estimate_model_cost_usd", side_effect=AssertionError("read unchanged project")):
        assert usage._load_local_history_cache(home, now + 30) == first
    with log.open("a") as handle:
        handle.write(event("unique", "claude-sonnet", 9))
    assert usage._load_local_history_cache(home, now + 60)["claude"]["tokensAllTime"] == 17
    log.unlink()
    after_delete = usage._load_local_history_cache(home, now + 90)
    assert after_delete["claude"]["tokensAllTime"] == 8 and "deepseek" not in after_delete
    (home / ".claude/stats-cache.json").write_text(json.dumps({"dailyModelTokens":[
        {"date":today.isoformat(), "tokensByModel":{"claude-sonnet":20}}]}))
    assert usage._load_local_history_cache(home, now + 120)["claude"]["tokensAllTime"] == 20
    just_before = int(datetime.combine(today+timedelta(days=1), datetime.min.time()).timestamp())-2
    assert usage._load_local_history_cache(home, just_before)["claude"]["tokens1Day"] == 20
    assert usage._load_local_history_cache(home, just_before+3)["claude"]["tokens1Day"] == 0
print("PASS: changed/deleted Claude projects, request deduplication, DeepSeek split and rollover")


with tempfile.TemporaryDirectory() as temp:
    home = Path(temp)
    logs = home / ".codex/sessions"
    logs.mkdir(parents=True)
    path = logs / "rollout-active.jsonl"
    cache = home / ".multiagent-notch/codex-session-usage-cache.json"
    path.write_bytes(line(10, 10))
    reader = usage._parse_codex_stream
    offsets = []
    # This reproduces the live writer appending before the reader reaches EOF.
    def adding(stream, *args, **kwargs):
        offsets.append(stream.tell())
        with path.open("ab") as out:
            out.write(line(10 * (len(offsets) + 1), 10))
        return reader(stream, *args, **kwargs)
    for n in range(1, 8):
        limit = path.stat().st_size
        with patch.object(usage, "_parse_codex_stream", side_effect=adding):
            assert usage._scan_codex_history(home, now)["tokensAllTime"] == 10 * n
        saved = json.loads(cache.read_text())["files"][str(path)]
        assert saved["size"] == limit and saved.get("resume")
    assert offsets[0] == 0 and all(b > a for a,b in zip(offsets,offsets[1:]))
    assert usage._scan_codex_history(home, now)["tokensAllTime"] == 80

    def changing(stream, *args, **kwargs):
        with path.open('r+b') as out:
            out.write(line(11, 11))
            out.seek(0,2)
            out.write(line(100, 10))
        return reader(stream, *args, **kwargs)
    with path.open("ab") as out:
        out.write(line(90,10))
    prior = cache.read_bytes()
    with patch.object(usage, "_parse_codex_stream", side_effect=changing):
        assert usage._scan_codex_history(home, now)["tokensAllTime"] == 80
    assert prior == cache.read_bytes()
    assert usage._scan_codex_history(home, now)["tokensAllTime"] == 101

    # Keep the production byte limit per scan without silently dropping a
    # session when the growing file becomes larger than a single scan.
    cache.unlink()
    amounts=[]
    with patch.object(usage,"CODEX_READ_BUDGET",len(line(100, 10))*2+1):
        for _ in range(6):
            amounts.append(usage._scan_codex_history(home, now)["tokensAllTime"])
        assert amounts == [21,41,61,81,101,101], amounts
        with path.open("ab") as out:
            out.write(line(110,10))
        assert usage._scan_codex_history(home, now)["tokensAllTime"] == 111
    print("PASS: stable prefixes under concurrent writes, rewrite detection, large sessions beyond one poll")

# The Antigravity WAL can change without modifying the database file. A second
# source can add, remove or duplicate events while the DB stays unchanged.
import sqlite3

with tempfile.TemporaryDirectory() as temp:
    home = Path(temp)
    dbdir = home / ".gemini/antigravity/conversations"
    dbdir.mkdir(parents=True)
    db = dbdir / "history#1.db"
    conn = sqlite3.connect(db)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA wal_autocheckpoint=0")
    conn.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB)")
    conn.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)")
    conn.execute("INSERT INTO steps(metadata) VALUES (?)", (b'\x4a\x05\x10\x08\x3a\x01a',))
    conn.commit()
    transcript = home / ".gemini/antigravity/brain/cli/.system_generated/logs/transcript.jsonl"
    transcript.parent.mkdir(parents=True)
    transcript.write_text('{"id":"a","tokens":8}\n{"id":"b","tokens":17,"message":"PRIVATE_CHAT"}\n')
    memo = {}
    def read_agy():
        result = usage._scan_antigravity_history(home, now, memo=memo)
        assert memo and "PRIVATE_CHAT" not in json.dumps(memo)
        return result["tokensAllTime"]
    assert read_agy() == 25
    with patch.object(usage, "_open_history_database", side_effect=AssertionError("unchanged DB reread")), \
         patch.object(usage, "_snapshot_lines", side_effect=AssertionError("unchanged transcript reread")):
        assert read_agy() == 25
    # A DB write with the same main file metadata still invalidates the aggregate.
    stamp_before = db.stat().st_mtime_ns
    conn.execute("INSERT INTO steps(metadata) VALUES (?)", (b'\x4a\x05\x10\x0a\x3a\x01c',))
    conn.commit()
    assert db.stat().st_mtime_ns == stamp_before and read_agy() == 35
    with transcript.open("a") as out:
        out.write('{"responseId":"c","tokens":10}\n{"requestId":"d","usageMetadata":{"totalTokenCount":11}}\n')
    assert read_agy() == 46
    with patch.object(usage, "_open_history_database", side_effect=AssertionError("immutable on active WAL")):
        assert read_agy() == 46
    transcript.unlink()
    assert read_agy() == 18
    conn.close()
    assert read_agy() == 18
    memo_file = home / ".multiagent-notch/antigravity-db-usage-cache.json"
    # An installed user may have a verified v1 cache, with no revision fields.
    doc = json.loads(memo_file.read_text())
    doc["updatedAt"] = db.stat().st_ctime + 1
    doc["files"][str(db)].pop("revision")
    doc["files"][str(db)].pop("walRevision")
    memo_file.write_text(json.dumps(doc))
    with patch.object(usage, "_open_history_database", side_effect=AssertionError("unneeded cache rebuild")):
        assert usage._scan_antigravity_history(home, doc["updatedAt"] + 1)["tokensAllTime"] == 18
    assert 'revision' in json.loads(memo_file.read_text())['files'][str(db)]
    # A WAL-mode archive without sidecars must not be opened immutable in
    # place. Force the OS-specific error and verify the private copy is gone.
    import shutil
    from urllib.parse import urlparse, unquote
    archive = home / 'archive.db'
    copy_source = sqlite3.connect(archive)
    copy_source.execute("CREATE TABLE steps AS SELECT 1 UNION ALL SELECT 2")
    copy_source.commit()
    copy_source.close()
    original_connect = sqlite3.connect
    copies = []
    def no_sidecars(dburl, *args, **kwargs):
        if 'immutable=1' not in dburl:
            raise sqlite3.OperationalError("unable to open database file")
        copied = Path(unquote(urlparse(dburl).path))
        assert copied != archive and copied.parent.stat().st_mode & 0o077 == 0
        copies.append(copied)
        return original_connect(dburl, *args, **kwargs)
    def clone(args, **kwargs):
        assert args[:2] == ['/bin/cp', '-c'] and args[2] == str(archive)
        shutil.copyfile(args[2], args[3])
    with patch.object(usage.sqlite3, 'connect', side_effect=no_sidecars), \
         patch.object(usage.subprocess, 'run', side_effect=clone):
        check = usage._open_history_database(archive, usage._history_revision(archive.stat()), None)
        try:
            assert check.execute('SELECT COUNT(*) FROM steps').fetchone()[0] == 2
            assert len(copies)==1 and not copies[0].exists() and not copies[0].parent.exists()
        finally:
            check.close()
        try:
            usage._open_history_database(archive, usage._history_revision(archive.stat()), [1, 2, 3])
            raise AssertionError("active WAL must never take the immutable fallback")
        except sqlite3.OperationalError:
            pass
        assert len(copies)==1
    # A disappearing source cannot leave stale data in its checkpoint.
    db.unlink()
    assert usage._scan_antigravity_history(home, now, memo=memo) is None and not memo
    print("PASS: Antigravity checkpoint, WAL changes, legacy cache, DB and transcript deduplication/deletion")
