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
    assert c_entry['tokens1Day'] == 25_000_000
    assert c_entry['localTokens30Days'] == 1_525_000_000
    assert c_entry['tokensAllTime'] == 9_525_000_000
    assert c_entry['cost30DaysUSD'] >= 360.0
    assert c_entry['cost1DayUSD'] > 0
    assert len(c_entry['dailyActivity']) == 3
    assert c_entry['resetCount'] == 0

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
    assert after_reset['codex']['resetCount'] == 1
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
    assert res['gemini']['planName'] == 'AI Pro'
    assert len(res['gemini']['windows']) == 2
    assert all('claude' not in (w.get('label') or '').lower() for w in res['gemini']['windows'])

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
print('PASS: Antigravity & Gemini shared Google AI plan (base64 protobuf), strict pool filtering and Pro/Ultra/Free detection')
