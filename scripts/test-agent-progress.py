import json
import time
from datetime import datetime, timezone
from pathlib import Path
import tempfile
import uuid
from agent_progress import enrich_progress, last_tool, matches_session

with tempfile.TemporaryDirectory() as directory:
    root=Path(directory); identity=str(uuid.uuid4())
    log=root/('rollout-'+identity+'.jsonl')
    log.write_text(json.dumps(dict(payload=dict(type='function_call',name='functions.exec',arguments='PRIVATE_COMMAND'))) + '\n')
    assert last_tool(log)=='functions.exec'
    item=dict(source='codex',sessionID=identity,progress=dict(phase='running_tool'))
    cache=root/'index.json'
    enrich_progress([item],root,cache)
    assert item['progress']['lastTool']=='functions.exec'
    assert matches_session('rollout-date-'+identity+'_'+str(uuid.uuid4())+'.jsonl', identity)
    assert 'PRIVATE' not in json.dumps(item)
    linked=root/'link.jsonl'; linked.symlink_to(log)
    assert last_tool(linked) is None
    log.write_text('bad json\n'+json.dumps(dict(payload=dict(type='message',name='PRIVATE_MESSAGE'))) + '\n')
    assert last_tool(log) is None
    log.write_text(json.dumps(dict(payload=dict(type='function_call',name='PRIVATE bad name',arguments='PRIVATE'))) + '\n')
    assert last_tool(log) is None
    now = int(time.time())
    def lifecycle_event(kind, timestamp):
        return json.dumps(dict(type='event_msg', payload=dict(type=kind),
            timestamp=datetime.fromtimestamp(timestamp, timezone.utc).isoformat()))
    log.write_text(lifecycle_event('task_started', now - 3) + '\n' +
                   lifecycle_event('turn_aborted', now - 1) + '\n')
    active = dict(source='codex', sessionID=identity, priority=20,
                  progress=dict(phase='running_tool', observedAt=now - 2, children=['old']))
    enrich_progress([active],root,cache)
    assert active['progress']['phase'] == 'finished' and active['progress']['children'] == []
    assert active['title'].endswith('本轮已停止') and abs(active['expires'] - (now + 19)) < 0.00001
    with log.open('a') as stream:
        stream.write(lifecycle_event('task_started', now) + '\n')
    current = dict(source='codex', sessionID=identity, progress=dict(phase='processing', observedAt=now))
    enrich_progress([current],root,cache)
    assert current['progress']['phase'] == 'processing'
    assert 'PRIVATE' not in cache.read_text()

    # An interrupted tool often never writes its return event. A late completion or
    # an old abort must not hide a newer turn (timestamps below have exact seconds).
    def outcome(kind, delta, *, pending=False, newer_start=False):
        observed = now - 6
        lines = [lifecycle_event('task_started', observed + 2 if newer_start else observed - 2)]
        if pending:
            lines.append(json.dumps(dict(type='response_item', payload=dict(
                type='function_call', name='test.tool', call_id='unfinished'))))
        lines.append(lifecycle_event(kind, observed + delta))
        log.write_text('\n'.join(lines) + '\n')
        row = dict(source='codex', sessionID=identity, progress=dict(
            phase='running_tool', observedAt=observed, children=['child']))
        enrich_progress([row], root, cache)
        return row

    for kind in ('turn_aborted', 'task_complete'):
        for delta in (-1, 0):
            kept = outcome(kind, delta)
            assert kept['progress']['phase'] == 'running_tool' and kept['progress']['children'] == ['child']
    stopped = outcome('turn_aborted', 0.25, pending=True)
    assert stopped['progress']['phase'] == 'finished' and stopped['progress']['children'] == []
    assert not stopped['progress']['recentTools'][0]['returned'] and stopped['title'].endswith('已停止')
    assert outcome('turn_aborted', 1, pending=True, newer_start=True)['progress']['phase'] == 'running_tool'
    assert outcome('task_complete', 1)['progress']['phase'] == 'running_tool'
    assert outcome('task_complete', 2, pending=True)['progress']['phase'] == 'running_tool'
    assert outcome('task_complete', 2)['progress']['phase'] == 'finished'
    assert outcome('turn_aborted', 600)['progress']['phase'] == 'running_tool'
print('PASS: real tool-name extraction, no arguments/messages, invalid names, symlinks and stable session lookup')

with tempfile.TemporaryDirectory() as directory:
    from agent_progress import latest_codex_lifecycle, activity_details
    log = Path(directory) / 'root.jsonl'
    def event(kind, stamp, turn, root):
        return json.dumps(dict(type='event_msg', timestamp=datetime.fromtimestamp(stamp, timezone.utc).isoformat(),
                               payload=dict(type=kind, turn_id=turn, root_turn_id=root)))
    now = time.time()
    log.write_text(event('task_started', now-2, 'root', 'root')+'\n'+
                   event('task_complete', now-1, 'child', 'root')+'\n')
    events = []
    activity_details(log, events)
    assert events[-1][0] == 'task_started'
    with log.open('rb') as stream:
        assert latest_codex_lifecycle(stream, log.stat().st_size)[0] == 'task_started'
    with log.open('a') as stream:
        stream.write(event('task_complete', now, 'root', 'root')+'\n')
    with log.open('rb') as stream:
        assert latest_codex_lifecycle(stream, log.stat().st_size)[0] == 'task_complete'
print('PASS: child turn completion cannot mark the root task complete')

with tempfile.TemporaryDirectory() as directory:
    import os
    import agent_progress as progress_module
    from unittest.mock import patch
    root = Path(directory) / 'sessions'
    today = root / datetime.fromtimestamp(time.time()).strftime('%Y/%m/%d')
    today.mkdir(parents=True)
    identity = str(uuid.uuid4())
    log = today / ('rollout-' + identity + '.jsonl')
    cursor = Path(directory) / 'cache' / 'cursor.json'
    header = json.dumps(dict(type='session_meta', payload=dict(id=identity, cwd='PRIVATE'))) + '\n'
    start = event('task_started', time.time() - 1800, 'root', 'root').replace('+00:00', 'Z') + '\n'
    def phases():
        return [r[1] for r in progress_module.recent_codex_sessions(root, time.time(), cursor_index=cursor)]
    # More than the old 8 MiB tail, with a line too large to retain in memory.
    with log.open('w') as stream:
        stream.write(header + start + '{"type":"response_item","payload":{"output":"')
        for _ in range(80):
            stream.write('x' * 131072)
        stream.write('"}}\n' + event('task_complete', time.time() - 2, 'child', 'root') + '\n')
    assert phases() == ['task_started']
    assert cursor.stat().st_mode & 0o777 == 0o600
    assert all(s not in cursor.read_text() for s in ('PRIVATE', identity, 'task_started', 'sessions'))
    before = cursor.stat().st_mtime_ns
    with patch.object(progress_module, '_locate_codex_transition',
                      wraps=progress_module._locate_codex_transition) as locate:
        assert phases() == ['task_started']
        assert locate.call_args.args[1] == locate.call_args.args[2] == log.stat().st_size
        assert cursor.stat().st_mtime_ns == before
        with log.open('a') as stream:
            stream.write('{"type":"event_msg","payload":')
        assert phases() == ['task_started']
        with log.open('a') as stream:
            stream.write('{"type":"task_complete"},"timestamp":' +
                         json.dumps(datetime.now(timezone.utc).isoformat()) + '}\n')
        assert phases() == ['task_complete']
        assert locate.call_args.args[1] - locate.call_args.args[2] < 256
    log.write_text(header + start)
    assert phases() == ['task_started']  # same inode, truncated
    with log.open('a') as stream:
        stream.write(event('turn_aborted', time.time() - 1, 'root', 'root') + '\n')
    assert phases() == []
    cursor.write_text('{broken')
    assert phases() == []
    new = today / 'replacement'
    new.write_text(header + start + '{}\n' * 128)
    new.replace(log)
    assert phases() == ['task_started']
    # Start record straddles a read boundary. The quote and closing brace are in separate blocks.
    log.write_text(header + start + 'x' * (131072 - 5) + '\n')
    with log.open('rb') as stream:
        assert latest_codex_lifecycle(stream, log.stat().st_size)[0] == 'task_started'
    os.utime(log, (time.time() - 4000, time.time() - 4000))
    assert phases() == []
print('PASS: >10 MiB turn recovery, append-only cursor, partial records, child turns, expiry and replacement')

with tempfile.TemporaryDirectory() as directory:
    from agent_progress import enrich_session_titles
    index = Path(directory) / 'session_index.jsonl'
    identity = str(uuid.uuid4())
    index.write_text(json.dumps(dict(id=identity, thread_name='Restored title')) + '\n'
                     + '[' * 1500 + '0' + ']' * 1500)
    item = dict(source='codex', sessionID=identity.upper())
    enrich_session_titles([item], index)
    assert item['sessionTitle'] == 'Restored title'

with tempfile.TemporaryDirectory() as directory:
    import os
    from unittest.mock import patch
    from agent_progress import recent_codex_sessions, enrich_antigravity_sessions

    root = Path(directory)
    brain = root/'.gemini'/'antigravity'/'brain'
    brain.mkdir(parents=True)
    ids = [str(uuid.uuid4()) for _ in range(3)]
    now = time.time()
    for i, identity in enumerate(ids):
        folder = brain/identity
        folder.mkdir()
        (folder/'metadata.json').write_text(json.dumps({'title': f'Task {i}'}))
        os.utime(folder, (now-i, now-i))
    exact = dict(source='antigravity', conversationID=ids[1].upper())
    with patch('agent_progress._recent_antigravity_dirs', side_effect=AssertionError("unexpected scan")):
        enrich_antigravity_sessions([exact], root)
    assert exact['sessionTitle'] == 'Task 1'
    no_id = [dict(source='antigravity'), dict(source='antigravity')]
    enrich_antigravity_sessions([exact, *no_id], root)
    assert [row['sessionTitle'] for row in no_id] == ['Task 0', 'Task 2']

    sessions = root/'sessions'
    today = sessions/datetime.fromtimestamp(now).strftime('%Y/%m/%d')
    today.mkdir(parents=True)
    identity = str(uuid.uuid4())
    log = today/('rollout-'+identity+'.jsonl')
    header = dict(type='session_meta', payload=dict(id=identity, source={'subagent': 'worker'}))
    start = event('task_started', now-2, 'root', 'root')
    large = json.dumps(dict(type='response_item', payload=dict(output='x' * 2**21)))
    log.write_text(json.dumps(header)+'\n'+start+'\n'+large+'\n')
    with patch('agent_progress.latest_codex_lifecycle', side_effect=AssertionError("unexpected log scan")):
        assert recent_codex_sessions(sessions, time.time()) == []
    with log.open('rb') as stream:
        assert latest_codex_lifecycle(stream, log.stat().st_size)[0] == 'task_started'

    log.write_text(json.dumps(dict(payload=dict(type='function_call', name='test.tool'))) + '\n')
    cache = root/'index.json'
    item = dict(source='codex', sessionID=identity.upper(), progress={})
    enrich_progress([item],sessions,cache)
    assert item['progress']['lastTool'] == 'test.tool'
    before = cache.stat()
    with log.open('a') as stream:
        stream.write(json.dumps(dict(payload=dict(type='function_call', name='fresh.tool'))) + '\n')
    enrich_progress([item],sessions,cache)
    assert item['progress']['lastTool'] == 'fresh.tool'
    unrelated = dict(source='gemini', sessionID=identity.upper(), progress={})
    enrich_progress([item, unrelated], sessions, cache)
    assert unrelated['progress'] == {}

    after = cache.stat()
    assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns)
print('PASS: lazy AGY fallback, excluded child logs, multi-megabyte tool output and fresh cached paths')

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    path = root / 'turns.jsonl'
    now = time.time()
    previous = {'type':'response_item', 'payload':{'type':'function_call', 'name':'exec', 'call_id':'old'}}
    raw = {'type':'event_msg', 'payload':{'type':'agent_reasoning', 'text':'**PRIVATE**'}}
    path.write_text(json.dumps(previous) + '\n' + event('task_started', now, 'new', 'new') + '\n' + json.dumps(raw) + '\n')
    meta = {}
    tool, steps, _ = activity_details(path, meta=meta)
    assert not steps and not tool and 'turnStartedAt' in meta
    assert 'statusText' not in meta and 'PRIVATE' not in str(meta)
print('PASS: root turn resets older tools and ignores raw reasoning content')
