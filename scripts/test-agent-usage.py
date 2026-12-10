from datetime import datetime, timezone
import json
from pathlib import Path
import tempfile
import time
from unittest.mock import patch
import agent_usage
from agent_usage import collect_provider_usage, collect_usage, read_snapshot, validate_cached, window

now = 1_800_000_000
limits = dict(plan_type='plus', primary=dict(used_percent=23, window_minutes=300, resets_at=now+1000), secondary=None)
record = dict(timestamp=datetime.fromtimestamp(now, timezone.utc).isoformat(), payload=dict(type='token_count', rate_limits=limits))
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    log = root/'sample.jsonl'
    log.write_text(json.dumps(dict(payload=dict(type='message', text='PRIVATE_TRANSCRIPT'))) + '\n' + json.dumps(record) + '\n')
    snapshot = read_snapshot(log, now)
    assert snapshot['primary']['usedPercent'] == 23
    assert snapshot['planType'] == 'plus'
    assert 'PRIVATE' not in json.dumps(snapshot)
    cache = root/'numeric-cache.json'
    assert collect_usage(root, now, cache) == snapshot
    log.write_text('bad json\n')
    assert collect_usage(root, now+2, cache) == snapshot
    assert collect_usage(root, now+6, cache) is None
    log.write_text(json.dumps(record)+'\n')
    linked = root/'linked.jsonl'; linked.symlink_to(log)
    assert read_snapshot(linked, now) is None
    # Keep the most recent valid quota even with malformed newer rows, or
    # when the valid JSON line crosses a block and the file ends without LF.
    extended = dict(record, padding='x' * 11200)
    noise = json.dumps({'payload': 'n' * 350})
    log.write_bytes((json.dumps(extended) + '\r\n' + (noise+'\r\n')*40 +
                     '{"rate_limits":' + '['*1400 + '0' + ']'*1400+'}').encode())
    assert read_snapshot(log, now) == snapshot
    log.write_bytes((json.dumps(extended) + '\n' + 'x'*1_048_576).encode())
    assert read_snapshot(log, now) is None
    stale = dict(record, timestamp=datetime.fromtimestamp(now-90000, timezone.utc).isoformat())
    log.write_text(json.dumps(stale)+'\n')
    assert read_snapshot(log, now) is None
    assert read_snapshot(log, now-90000) is not None
    cache.write_text('[]')
    assert collect_usage(root, now, cache) is None
    cache.write_text(json.dumps(dict(checkedAt=now, snapshot={'PRIVATE_SECRET': 'PRIVATE'})))
    assert collect_usage(root, now, cache) is None
    old = root/'touched-later.jsonl'
    old.write_text(json.dumps(dict(record, timestamp=datetime.fromtimestamp(now-10, timezone.utc).isoformat()))+'\n')
    log.write_text(json.dumps(record)+'\n')
    import os
    os.utime(log, (now, now))
    os.utime(old, (now+5, now+5))
    assert collect_usage(root, now) == snapshot
assert window(dict(used_percent=True, window_minutes=300, resets_at=now)) is None
assert window(dict(used_percent=float('nan'), window_minutes=300, resets_at=now)) is None
assert window(dict(used_percent=10**400, window_minutes=300, resets_at=now)) is None
assert window(dict(used_percent=101, window_minutes=300, resets_at=now)) is None
assert window(dict(used_percent=23, window_minutes=0, resets_at=now)) is None
assert validate_cached(dict(updatedAt=now, primary='PRIVATE'), now) is None
assert validate_cached(dict(snapshot, updatedAt=now+100), now) is None
print('PASS: local quota extraction, numeric-only output, corrupt/stale cache, symlinks, invalid numbers and TTL')

with tempfile.TemporaryDirectory(prefix='notch-codex-quota-') as directory:
    folder = Path(directory)
    root, cache = folder/'sessions', folder/'cache.json'
    root.mkdir()
    logs = [root/f'private-session-{i}.jsonl' for i in range(8)]
    stale_row = dict(record, timestamp=datetime.fromtimestamp(now-86402, timezone.utc).isoformat())
    for log in logs:
        log.write_text('{"message":"PRIVATE_TRANSCRIPT"}\n' + json.dumps(stale_row) + '\n')
    def poll(when):
        with patch.object(agent_usage, '_recent_quota_lines', wraps=agent_usage._recent_quota_lines) as scan:
            result = collect_usage(root, when, cache)
        return result, scan.call_count
    assert poll(now) == (None, 8)
    assert poll(now+8) == (None, 0)
    assert 'private' not in cache.read_text().lower()
    assert len(json.loads(cache.read_text())['filesWithoutQuota']) == 8
    # Replacing one file with equal length and mtime still invalidates its entry.
    replaced = logs[0]
    old_info = replaced.stat()
    replacement = folder/'new.tmp'
    replacement.write_text(replaced.read_text().replace(stale_row['timestamp'], record['timestamp']))
    os.utime(replacement, ns=(old_info.st_atime_ns, old_info.st_mtime_ns))
    replacement.replace(replaced)
    assert poll(now+16) == (snapshot, 1)
    # Rollback can bring expired data back into range and must discard every hint.
    assert poll(now-10) == (read_snapshot(logs[1], now-10), 8)

with tempfile.TemporaryDirectory(prefix='notch-codex-quota-') as directory:
    folder = Path(directory)
    root, cache = folder/'sessions', folder/'cache.json'
    root.mkdir()
    log = root/'active.jsonl'
    future = dict(record, timestamp=datetime.fromtimestamp(now+20, timezone.utc).isoformat())
    log.write_text(json.dumps(future))
    assert collect_usage(root, now, cache) is None
    assert json.loads(cache.read_text())['filesWithoutQuota'] == []
    assert collect_usage(root, now+16, cache)['updatedAt'] == now+20
    log.write_text('{"rate_limits":null}\n')
    scan = agent_usage._recent_quota_lines
    def append_during_scan(stream, size):
        yield from scan(stream, size)
        with log.open('a') as writer:
            writer.write(json.dumps(record))
    with patch.object(agent_usage, '_recent_quota_lines', side_effect=append_during_scan):
        assert collect_usage(root, now+24, cache) is None
    assert json.loads(cache.read_text())['filesWithoutQuota'] == []
    # Neither a concurrent append nor a short-lived read error may hide the new quota.
    with patch.object(agent_usage, '_recent_quota_lines', side_effect=OSError('fixture read error')):
        assert collect_usage(root, now+32, cache) is None
    assert json.loads(cache.read_text())['filesWithoutQuota'] == []
    assert collect_usage(root, now+40, cache) == snapshot
    cache.write_text('['*2000 + '0' + ']'*2000)
    assert collect_usage(root, now+48, cache) == snapshot
    # An unexpected FIFO or link at the cache location must never block or be overwritten.
    fifo = folder/'fifo'
    os.mkfifo(fifo)
    link = folder/'link'
    link.symlink_to(cache)
    assert collect_usage(root, now+56, fifo) == snapshot and fifo.is_fifo()
    assert collect_usage(root, now+56, link) == snapshot and link.is_symlink()
print('PASS: unchanged Codex quota misses skip payload reads; replacements, future rows, clock rollback, races and transient errors retry')


with tempfile.TemporaryDirectory() as directory:
    home = Path(directory)
    widget = home/'Library/Group Containers/Y5PE65HELJ.com.steipete.codexbar/widget-snapshot.json'
    widget.parent.mkdir(parents=True)
    stamp = datetime.fromtimestamp(now, timezone.utc).isoformat()
    reset = datetime.fromtimestamp(now + 86400, timezone.utc).isoformat()
    daily = dict(usedPercent=33, windowMinutes=1440, resetsAt=reset)
    widget.write_text(json.dumps(dict(entries=[
        dict(provider='deepseek', updatedAt=stamp, primary=dict(usedPercent=0, resetDescription=["invalid"])),
        dict(provider='invalid', updatedAt=stamp, primary=dict(usedPercent=10**400)),
        dict(provider='claude', updatedAt=stamp, primary=dict(usedPercent=45, windowMinutes=10080, resetsAt=reset),
             secondary=dict(usedPercent=85, windowMinutes=300, resetsAt=reset), quotaOwnerKey='PRIVATE_ACCOUNT'),
        dict(provider='gemini', updatedAt=stamp, usageRows=[dict(title='Gemini Pro', window=daily),
                                                           dict(title='Gemini Flash', percentLeft=67)]),
        dict(provider='openai', updatedAt=stamp, providerCost=dict(used=7.5, limit=20, currencyCode='USD', updatedAt=stamp)),
        dict(provider='fake', updatedAt=stamp, primary=dict(usedPercent=True)),
    ])))
    providers = {entry['id']: entry for entry in collect_provider_usage(home, now, snapshot)}
    assert set(providers) == {'codex', 'claude', 'gemini', 'openai'}
    assert providers['claude']['windows'][0]['windowMinutes'] == 10080
    assert providers['claude']['windows'][1]['windowMinutes'] == 300
    assert providers['gemini']['windows'][0]['label'] == 'Gemini Pro'
    assert providers['gemini']['windows'][1]['label'] == 'Gemini Flash'
    assert providers['gemini']['windows'][1]['usedPercent'] == 33
    assert providers['openai']['windows'] == [] and providers['openai']['billing']['used'] == 7.5
    assert 'PRIVATE' not in json.dumps(providers)
    assert 'billing' not in providers['codex']
    stale = {entry['id']: entry for entry in collect_provider_usage(home, now + 86401, None)}
    assert 'openai' not in stale
    assert not collect_provider_usage(home/'missing', now, None)

    # Antigravity dual-pool (Gemini + Claude/GPT) upgrades unlabeled slots and stays distinct as 'antigravity'
    widget.write_text(json.dumps(dict(entries=[
        dict(
            provider='antigravity',
            updatedAt=stamp,
            primary=dict(usedPercent=25, windowMinutes=300, resetsAt=reset),
            secondary=dict(usedPercent=40, windowMinutes=10080, resetsAt=reset),
            usageRows=[
                dict(title='Gemini 5-hour', window=dict(usedPercent=25, windowMinutes=300, resetsAt=reset)),
                dict(title='Gemini weekly', window=dict(usedPercent=15, windowMinutes=10080, resetsAt=reset)),
                dict(title='Claude/GPT 5-hour', window=dict(usedPercent=60, windowMinutes=300, resetsAt=reset)),
                dict(title='Claude/GPT weekly', window=dict(usedPercent=40, windowMinutes=10080, resetsAt=reset)),
            ],
        ),
        dict(
            provider='gemini',
            updatedAt=stamp,
            usageRows=[dict(title='Gemini Pro', window=daily)],
        ),
    ])))
    dual = {entry['id']: entry for entry in collect_provider_usage(home, now, None)}
    assert 'antigravity' in dual and 'gemini' in dual
    labels = [w.get('label') for w in dual['antigravity']['windows']]
    assert 'Gemini 5-hour' in labels and 'Gemini weekly' in labels
    assert 'Claude/GPT 5-hour' in labels and 'Claude/GPT weekly' in labels
    assert dual['gemini']['windows'][0]['label'] == 'Gemini Pro'

    # Antigravity local brain transcripts populate dailyActivity heatmap
    agy_log = home / '.gemini/antigravity/brain/session-1/.system_generated/logs/transcript.jsonl'
    agy_log.parent.mkdir(parents=True, exist_ok=True)
    agy_log.write_text(json.dumps(dict(createdAt=stamp, totalTokens=125000)) + '\n')
    (home / '.multiagent-notch/token-history-cache.json').unlink(missing_ok=True)
    with_agy_heat = {entry['id']: entry for entry in collect_provider_usage(home, now, None)}
    assert len(with_agy_heat['antigravity'].get('dailyActivity') or []) >= 1
    assert with_agy_heat['antigravity']['tokens1Day'] >= 125000

    # Slot-id usageRows upgrade primary/secondary labels without duplicating windows, and CLI nested 'usage' parses cleanly
    widget.write_text(json.dumps(dict(entries=[
        dict(
            provider='claude',
            updatedAt=stamp,
            primary=dict(usedPercent=32, windowMinutes=300, resetsAt=reset),
            secondary=dict(usedPercent=10, windowMinutes=10080, resetsAt=reset),
            usageRows=[
                dict(id='primary', title='Session', percentLeft=68),
                dict(id='secondary', title='Weekly', percentLeft=90),
            ],
        )
    ])))
    override = home / '.multiagent-notch/provider-usage.json'
    override.parent.mkdir(parents=True, exist_ok=True)
    override.write_text(json.dumps([
        dict(
            provider='antigravity',
            source='cli',
            rateWindowLabels=dict(primary='Gemini Models', secondary='Claude and GPT'),
            usage=dict(
                updatedAt=stamp,
                primary=dict(usedPercent=86.5, windowMinutes=300, resetsAt=reset),
                secondary=dict(usedPercent=0, windowMinutes=300, resetsAt='1970-01-01T00:00:00Z'),
                extraRateWindows=[
                    dict(id='gemini-5h', title='Gemini 5-hour', window=dict(usedPercent=86.5, windowMinutes=300, resetsAt=reset)),
                    dict(id='gemini-weekly', title='Gemini weekly', window=dict(usedPercent=22, windowMinutes=10080, resetsAt=reset)),
                    dict(id='3p-5h', title='Claude/GPT 5-hour', window=dict(usedPercent=0, windowMinutes=300, resetsAt='1970-01-01T00:00:00Z')),
                    dict(id='3p-weekly', title='Claude/GPT weekly', window=dict(usedPercent=0, windowMinutes=10080, resetsAt='1970-01-01T00:00:00Z')),
                ],
            ),
        )
    ]))
    merged = {entry['id']: entry for entry in collect_provider_usage(home, now, None)}
    assert len(merged['claude']['windows']) == 2
    assert [w['label'] for w in merged['claude']['windows']] == ['Session', 'Weekly']
    assert len(merged['antigravity']['windows']) == 4
    assert [w['label'] for w in merged['antigravity']['windows']] == [
        'Gemini 5-hour', 'Gemini weekly', 'Claude/GPT 5-hour', 'Claude/GPT weekly'
    ]
    assert merged['antigravity']['windows'][2]['resetsAt'] is None and merged['antigravity']['windows'][2]['usedPercent'] == 0

    # Rich token activity, cost estimation, plan name, credits, SQLite rollup & reset counter
    import sqlite3
    codex_dir = home / '.codex'
    codex_dir.mkdir(parents=True, exist_ok=True)
    sq_con = sqlite3.connect(codex_dir / 'state_5.sqlite')
    sq_con.execute('CREATE TABLE threads (id TEXT, updated_at INTEGER, tokens_used INTEGER)')
    sq_con.executemany(
        'INSERT INTO threads VALUES (?, ?, ?)',
        [
            ('t1', now - 120 * 86400, 8_000_000_000),
            ('t2', now - 5 * 86400, 1_500_000_000),
            ('t3', now - 3600, 25_000_000),
        ],
    )
    sq_con.commit()
    sq_con.close()
    older_token_stamp = datetime.fromtimestamp(now - 4 * 86400, timezone.utc).isoformat()
    day_5d = datetime.fromtimestamp(now - 5 * 86400).astimezone().strftime('%Y-%m-%d')
    widget.write_text(json.dumps(dict(entries=[
        dict(
            provider='codex',
            updatedAt=stamp,
            creditsRemaining=0,
            primary=dict(usedPercent=12, windowMinutes=300, resetsAt=reset),
            secondary=dict(usedPercent=3, windowMinutes=10080, resetsAt=reset),
            tokenUsage=dict(
                updatedAt=older_token_stamp,
                last30DaysTokens=1_500_000_000,
                last30DaysCostUSD=360.0,
                currencyCode='USD',
            ),
            dailyUsage=[
                dict(dayKey=day_5d, totalTokens=1_500_000_000, costUSD=360.0),
            ],
        )
    ])))
    override.unlink(missing_ok=True)
    (home / '.multiagent-notch/token-history-cache.json').unlink(missing_ok=True)
    rich = {entry['id']: entry for entry in collect_provider_usage(home, now, snapshot)}
    c_entry = rich['codex']
    assert c_entry['planName'] == 'Plus'
    assert c_entry['creditsRemaining'] == 0
    assert 'tokens1Day' not in c_entry
    assert c_entry['localTokens30Days'] == 1_500_000_000
    assert c_entry['tokensAllTime'] == 9_525_000_000
    assert c_entry['cost30DaysUSD'] >= 360.0
    assert not c_entry.get('cost1DayUSD')
    assert len(c_entry['dailyActivity']) == 1
    assert 'resetCount' not in c_entry

    # Use a real weekly rollover, not a two-day jitter that the v4 ledger intentionally ignores.
    next_reset = datetime.fromtimestamp(now + 6 * 86400, timezone.utc).isoformat()
    widget.write_text(json.dumps(dict(entries=[
        dict(
            provider='codex',
            updatedAt=datetime.fromtimestamp(now + 86405, timezone.utc).isoformat(),
            primary=dict(usedPercent=0, windowMinutes=300, resetsAt=next_reset),
            secondary=dict(usedPercent=0, windowMinutes=10080, resetsAt=next_reset),
        )
    ])))
    after_reset = {entry['id']: entry for entry in collect_provider_usage(home, now + 86405, None)}
    assert 'resetCount' not in after_reset['codex']
    assert agent_usage.remaining_resets({'rateLimitResetCredits': {'availableCount': 0}}) == 0
    assert agent_usage.remaining_resets({'rate_limit_reset_credits': {'available_count': 3}}) == 3
print('PASS: CodexBar multi-provider widget input, Gemini/Claude-GPT dual-pool normalization, API spend, alternate quota periods, stale billing and identity exclusion')

# A missing login must not launch a browser or repeatedly retry every few seconds.
with tempfile.TemporaryDirectory(prefix='notch-quota-auth-test-') as directory:
    home = Path(directory)
    cli = home / '.local/bin/agy'
    cli.parent.mkdir(parents=True)
    cli.write_text('#!/bin/sh\n/usr/bin/open https://example.invalid\nexit $?\n')
    cli.chmod(0o755)
    with patch.object(Path, 'home', return_value=home):
        assert agent_usage._poll_codexbar_gemini(home, time.time()) == []
    saved = json.loads((home / '.multiagent-notch/antigravity-usage-cache.json').read_text())
    assert saved['items'] == []
    assert saved['retryAfter'] - saved['checkedAt'] == agent_usage.CLI_POLL_FAILURE_SECONDS
print('PASS: unauthenticated quota query cannot open a browser and backs off')

# Shared Google AI membership (base64 protobuf in state.vscdb) & Antigravity -> Gemini quota projection
with tempfile.TemporaryDirectory(prefix='notch-google-plan-test-') as directory:
    import base64
    import sqlite3
    home = Path(directory)
    vscdb = home / 'Library/Application Support/Antigravity/User/globalStorage/state.vscdb'
    vscdb.parent.mkdir(parents=True)
    con = sqlite3.connect(vscdb)
    con.execute('CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB)')
    proto_payload = base64.b64encode(b'\x0a\x0bg1-pro-tier\x12\x0dGoogle AI Pro').decode('ascii')
    con.execute(
        'INSERT INTO ItemTable VALUES (?, ?)',
        ('antigravityAuthStatus', json.dumps({'userStatusProtoBinaryBase64': proto_payload})),
    )
    con.commit()
    con.close()

    override = home / '.multiagent-notch/provider-usage.json'
    override.parent.mkdir(parents=True)
    stamp = datetime.fromtimestamp(now, timezone.utc).isoformat()
    reset = datetime.fromtimestamp(now + 86400, timezone.utc).isoformat()
    override.write_text(json.dumps([
        dict(
            provider='antigravity',
            updatedAt=stamp,
            usageRows=[
                dict(title='Gemini Models · Five hour limit remaining', window=dict(usedPercent=62, windowMinutes=300, resetsAt=reset)),
                dict(title='Gemini Models · Weekly limit remaining', window=dict(usedPercent=16, windowMinutes=10080, resetsAt=reset)),
                dict(title='Claude and GPT · Weekly limit remaining', window=dict(usedPercent=50, windowMinutes=10080, resetsAt=reset)),
            ],
        )
    ]))
    res = {entry['id']: entry for entry in collect_provider_usage(home, now, None)}
    assert res['antigravity']['planName'] == 'AI Pro'
    assert 'gemini' not in res

    # An all-third-party Antigravity pool must never be projected into Gemini.
    override.write_text(json.dumps([
        dict(
            provider='antigravity',
            updatedAt=stamp,
            usageRows=[
                dict(title='Claude and GPT · Five hour limit remaining', window=dict(usedPercent=61, windowMinutes=300, resetsAt=reset)),
                dict(title='Claude Sonnet · Weekly limit remaining', window=dict(usedPercent=42, windowMinutes=10080, resetsAt=reset)),
            ],
        )
    ]))
    third_party_only = {entry['id']: entry for entry in collect_provider_usage(home, now, None)}
    assert 'gemini' not in third_party_only or not third_party_only['gemini'].get('windows')

    assert agent_usage._extract_google_plan_from_text('{"membership":"g1-ultra-tier"}') == 'AI Ultra'
    assert agent_usage._extract_google_plan_from_text('{"tier":"free-tier"}') == 'Free'
    assert agent_usage._extract_google_plan_from_text('{"tier":"unrelated-account"}') is None
print('PASS: Antigravity account-scoped Google AI plan (base64 protobuf), strict pool filtering and Pro/Ultra/Free detection')

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    (root / '.codex').mkdir()
    (root / '.codex/auth.json').write_text(json.dumps({'tokens': {'access_token': 'fixture'}}))
    response = dict(plan_type='plus', rate_limit=dict(primary_window=dict(
        used_percent=0, limit_window_seconds=18000, reset_at=now + 500)),
        rate_limit_reset_credits=dict(available_count=0))
    with patch.object(agent_usage, '_quota_json', return_value=response):
        sample = agent_usage._codex_account_snapshot(root, now)
        assert sample['resetCount'] == 0 and sample['primary']['windowMinutes'] == 300
        del response['rate_limit_reset_credits']
        assert 'resetCount' not in agent_usage._codex_account_snapshot(root, now)
    (root / '.claude').mkdir()
    settings = {'env': {'ANTHROPIC_BASE_URL': 'https://api.deepseek.com/anthropic',
                        'ANTHROPIC_AUTH_TOKEN': 'fixture'}}
    (root / '.claude/settings.json').write_text(json.dumps(settings))
    with patch.dict('os.environ', {'ANTHROPIC_BASE_URL': '', 'ANTHROPIC_AUTH_TOKEN': ''}), patch.object(
        agent_usage, '_quota_json', return_value={'balance_infos': [{'currency': 'CNY', 'total_balance': '0.00'}]}
    ) as request:
        entry = agent_usage._claude_subscription(root, now)
        assert entry is None
        request.assert_not_called()
print('PASS: native account windows, missing versus zero resets, no duplicate DeepSeek wallet')

with tempfile.TemporaryDirectory() as directory:
    home = Path(directory)
    binary = home / 'Library/Application Support/Notch Harbor/Helpers/CodexBarCLI'
    binary.parent.mkdir(parents=True)
    binary.touch()
    slot = dict(usedPercent=0, windowMinutes=300, resetsAt='1970-01-01T00:00:00Z')
    source = dict(provider='antigravity', source='cli', usage=dict(updatedAt=stamp,
                  extraRateWindows=[dict(title='Claude/GPT 5-hour', window=slot)],
                  identity=dict(accountEmail='private@example.com')))
    with patch.object(agent_usage.subprocess, 'run') as run, patch.object(
        agent_usage, '_system_proxy_env', return_value={}
    ), patch.object(agent_usage.time, 'time', return_value=now):
        run.return_value.returncode = 0
        run.return_value.stdout = json.dumps([source]).encode()
        result = agent_usage._codexbar_antigravity(home, now)
        assert result['windows'][0]['usedPercent'] == 0
        assert result['windows'][0]['resetsAt'] is None
        assert 'private@example.com' not in json.dumps(result)
        assert run.call_args.args[0][-3:] == ['--source', 'cli', '--json']
print('PASS: embedded Antigravity collector preserves zero and drops epoch reset and account identity')


def _pb_varint(val):
    out = bytearray()
    v = int(val)
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def _pb_field(num, wire, payload):
    tag = _pb_varint((num << 3) | wire)
    if wire == 0:
        return tag + _pb_varint(payload)
    if wire == 2:
        return tag + _pb_varint(len(payload)) + payload
    raise ValueError(wire)


with tempfile.TemporaryDirectory(prefix='notch-agy-db-gem-test-') as directory:
    import sqlite3
    home = Path(directory)
    cur_now = int(time.time())

    # 1) Mock Antigravity SQLite conversation DB with protobuf steps.metadata & gen_metadata
    conv_dir = home / '.gemini/antigravity/conversations'
    conv_dir.mkdir(parents=True)
    db_path = conv_dir / 'session-a.db'
    con = sqlite3.connect(db_path)
    con.execute('CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB)')
    con.execute('CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)')

    # gen_metadata.f3 = { f1: 1668, f28: 'gemini-pro-orchestrator-g1-pro' }
    f3_payload = _pb_field(1, 0, 1668) + _pb_field(28, 2, b'gemini-pro-orchestrator-g1-pro')
    con.execute('INSERT INTO gen_metadata VALUES (?, ?)', (0, _pb_field(3, 2, f3_payload)))

    ts_msg = _pb_field(1, 0, cur_now)
    # f9 ModelUsage: enum=1668, in=100_000, out=10_000, cr=200_000, resp_id='resp-1'
    u1 = (
        _pb_field(1, 0, 1668)
        + _pb_field(2, 0, 100_000)
        + _pb_field(3, 0, 10_000)
        + _pb_field(5, 0, 200_000)
        + _pb_field(7, 2, b'resp-1')
    )
    meta1 = _pb_field(1, 2, ts_msg) + _pb_field(9, 2, u1) + _pb_field(11, 0, 1668) + _pb_field(20, 2, _pb_field(3, 0, 0))
    # Duplicate resp-1 in step 1 must be deduplicated
    con.execute('INSERT INTO steps VALUES (?, ?)', (0, meta1))
    con.execute('INSERT INTO steps VALUES (?, ?)', (1, meta1))
    con.commit()
    con.close()

    # 2) Mock Gemini CLI $set.messages JSONL + gemini-web.json (must merge, not overwrite)
    chats_dir = home / '.gemini/tmp/proj-a/chats'
    chats_dir.mkdir(parents=True)
    ts_iso = datetime.fromtimestamp(cur_now, timezone.utc).isoformat()
    (chats_dir / 'session-2026-12-07T01-00-abcd1234.jsonl').write_text(
        json.dumps({'sessionId': 's1', 'startTime': ts_iso}) + '\n'
        + json.dumps({'$set': {'messages': [{
            'id': 'm1',
            'type': 'gemini',
            'model': 'gemini-2.5-pro',
            'timestamp': ts_iso,
            'tokens': {'input': 50_000, 'output': 5_000, 'cached': 20_000, 'thoughts': 2_000, 'total': 77_000},
        }]}}) + '\n'
    )
    # Also add an unfinished user-only session in proj-b
    empty_chats = home / '.gemini/tmp/proj-b/chats'
    empty_chats.mkdir(parents=True)
    (empty_chats / 'session-2026-12-07T02-00-empty1234.jsonl').write_text(
        json.dumps({'sessionId': 's2', 'startTime': ts_iso}) + '\n'
        + json.dumps({'$set': {'messages': [{'id': 'u1', 'type': 'user', 'content': 'hi'}]}}) + '\n'
    )

    web_file = home / '.multiagent-notch/gemini-web.json'
    web_file.parent.mkdir(parents=True, exist_ok=True)
    web_file.write_text(json.dumps({
        'id': 'gemini',
        'updatedAt': cur_now,
        'planName': 'Pro',
        'windows': [{'usedPercent': 22, 'windowMinutes': 10080, 'resetsAt': cur_now + 3600}],
    }))

    with patch.dict('os.environ', {'NOTCH_HARBOR_DISABLE_CLI_POLL': '1'}):
        collected = {entry['id']: entry for entry in collect_provider_usage(home, cur_now, None)}

    agy_entry = collected['antigravity']
    assert agy_entry['tokensAllTime'] == 387_000, agy_entry
    assert agy_entry['tokens1Day'] == 387_000, agy_entry
    assert agy_entry['localTokens30Days'] == 387_000, agy_entry
    assert agy_entry['cost30DaysUSD'] > 0 and agy_entry['cost1DayUSD'] > 0, agy_entry
    assert 'planName' not in agy_entry, 'A Pro model does not identify the account subscription'

    gem_entry = collected['gemini']
    assert gem_entry['planName'] == 'Pro'
    assert gem_entry['tokens1Day'] == 77_000, gem_entry
    assert gem_entry['tokensAllTime'] == 77_000, gem_entry
    assert gem_entry['cost30DaysUSD'] > 0, gem_entry
    assert len(gem_entry['windows']) == 1

print('PASS: Antigravity SQLite protobuf rollup/dedup/cost/plan & Gemini $set.messages merge with gemini-web')


with tempfile.TemporaryDirectory() as directory:
    home = Path(directory)
    chats = home / '.gemini/tmp/project/chats'
    chats.mkdir(parents=True)
    message = dict(id='same-message', timestamp=datetime.now(timezone.utc).isoformat())
    complete = dict(message, tokens=dict(input=100, cached=80, output=12))
    rows = [message, {'$set': {'messages': [complete]}}, complete]
    (chats / 'session-test.jsonl').write_text('\n'.join(json.dumps(r) for r in rows))
    assert agent_usage._scan_gemini_history(home, time.time())['tokensAllTime'] == 112
print('PASS: delayed Gemini token metadata, cached input and repeated snapshots')

with tempfile.TemporaryDirectory() as directory:
    import fcntl
    home = Path(directory)
    folder = home / '.multiagent-notch'
    folder.mkdir()
    entry = dict(id='claude', updatedAt=now - 150)
    (folder/'claude-account-usage.json').write_text(json.dumps(dict(entry=entry)))
    with (folder/'claude-account-usage.lock').open('w') as writer, patch.object(
        Path, 'home', return_value=home
    ), patch.dict('os.environ', {'NOTCH_HARBOR_DISABLE_CLI_POLL': '0'}):
        fcntl.flock(writer, fcntl.LOCK_EX)
        assert agent_usage._cached_native_snapshot(home, now, 'claude', None) == entry
        assert agent_usage._cached_native_snapshot(home, now+1800, 'claude', None) is None

# Optional ~/.multiagent-notch/provider-plans.json fills missing plan without overriding automatic detection
with tempfile.TemporaryDirectory(prefix='notch-manual-plan-') as directory:
    home = Path(directory)
    override = home / '.multiagent-notch/provider-usage.json'
    override.parent.mkdir(parents=True)
    stamp = datetime.fromtimestamp(now, timezone.utc).isoformat()
    reset = datetime.fromtimestamp(now + 86400, timezone.utc).isoformat()
    override.write_text(json.dumps([
        dict(
            provider='antigravity',
            updatedAt=stamp,
            usageRows=[dict(title='Gemini Models · Weekly limit remaining', window=dict(usedPercent=20, windowMinutes=10080, resetsAt=reset))],
        ),
        dict(
            provider='codex',
            updatedAt=stamp,
            planName='Plus',
            usageRows=[dict(title='Primary · Five hour limit remaining', window=dict(usedPercent=10, windowMinutes=300, resetsAt=reset))],
        ),
    ]))
    (home / '.multiagent-notch/provider-plans.json').write_text(json.dumps({
        'antigravity': 'google-ai-pro',
        'codex': 'max',
    }))
    collected = {entry['id']: entry for entry in collect_provider_usage(home, now, None)}
    assert collected['antigravity'].get('planName') == 'AI Pro', collected['antigravity']
    assert collected['codex'].get('planName') == 'Plus', 'Manual plan must not override automatically detected tier'
print('PASS: manual provider-plans.json fills missing tier without overriding detected plan')

with tempfile.TemporaryDirectory() as directory:
    home = Path(directory)
    cache = home / '.multiagent-notch/token-history-cache.json'
    cache.parent.mkdir()
    for invalid in ('null', '[]', '[' * 2000 + '0' + ']' * 2000):
        cache.write_text(invalid)
        assert agent_usage._load_local_history_cache(home, now) == {}
print('PASS: malformed local history cache does not interrupt quota collection')

with tempfile.TemporaryDirectory(prefix='notch-claude-history-') as directory:
    home = Path(directory)
    project = home / '.claude/projects/example'
    project.mkdir(parents=True)
    stamp = datetime.fromtimestamp(now, timezone.utc).isoformat()
    def event(rid, count, model='claude-sonnet'):
        return json.dumps(dict(requestId=rid, timestamp=stamp,
                               message=dict(model=model, usage=dict(input_tokens=count)))) + '\n'
    empty = project / 'private-title.jsonl'
    empty.write_text('{"text":"PRIVATE_TRANSCRIPT"}\n')
    unknown = project / 'unknown.jsonl'
    unknown.write_text('{"usage":' + '['*2000 + '0' + ']'*2000 + '}\n' + '{"usage":null}\n')
    older, newer = project/'older.jsonl', project/'newer.jsonl'
    older.write_text(event('private-duplicate', 999) + event('private-extra', 20))
    newer.write_text(event('private-duplicate', 10) + event('private-routed', 7, 'deepseek'))
    os.utime(older, (now-5, now-5))
    os.utime(newer, (now-1, now-1))
    cache = home / '.multiagent-notch/token-history-cache.json'
    result = agent_usage._load_local_history_cache(home, now)
    assert result['claude']['tokensAllTime'] == 30 and result['deepseek']['tokensAllTime'] == 7
    assert len(json.loads(cache.read_bytes())['claudeFilesWithoutUsage']) == 1
    assert 'private' not in cache.read_text().lower()
    def refresh(t):
        with patch.object(os, 'open', wraps=os.open) as opened:
            hist = agent_usage._load_local_history_cache(home, t)
        return hist, {args.args[0] for args in opened.call_args_list if str(args.args[0]).endswith('.jsonl')}
    hist, read = refresh(now+21)
    assert hist == result and read == {older, newer, unknown}
    # File replacement can preserve size and mtime. Identity still invalidates the empty entry.
    changed = event('private-new', 17).rstrip('\n')
    empty.write_text(' ' * len(changed) + '\n')
    hist, read = refresh(now+42)
    assert hist == result and empty in read
    previous = empty.stat()
    replacement = project/'replacement.tmp'
    replacement.write_text(changed + '\n')
    os.utime(replacement, ns=(previous.st_atime_ns, previous.st_mtime_ns))
    replacement.replace(empty)
    newer.unlink()
    hist, read = refresh(now+63)
    assert empty in read and hist['claude']['tokensAllTime'] == 1036 and 'deepseek' not in hist
    assert not json.loads(cache.read_bytes())['claudeFilesWithoutUsage']
    # A file changed between enumeration and finishing the read is not remembered as empty.
    racing = project/'racing.jsonl'
    racing.touch()
    real_open = os.open
    def mutate_then_open(path, *args, **kwargs):
        if path == racing:
            racing.write_text('{"type":"progress"}\n')
        return real_open(path, *args, **kwargs)
    with patch.object(os, 'open', side_effect=mutate_then_open):
        agent_usage._load_local_history_cache(home, now+84)
    assert not json.loads(cache.read_bytes())['claudeFilesWithoutUsage']
    hist, read = refresh(now+105)
    assert racing in read
    with racing.open('a') as stream:
        stream.write(event('appended', 23))
    hist, read = refresh(now+126)
    assert racing in read and hist['claude']['tokensAllTime'] == 1059
print('PASS: Claude skips only unchanged files with no usage marker, keeps cross-file dedup and detects writes/replacements')
