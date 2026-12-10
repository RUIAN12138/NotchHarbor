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
    now = time.time()
    def lifecycle_event(kind, timestamp):
        return json.dumps(dict(type='event_msg', payload=dict(type=kind),
            timestamp=datetime.fromtimestamp(timestamp, timezone.utc).isoformat()))
    pending_tool = json.dumps(dict(type='response_item', payload=dict(type='function_call',
                                    name='test.tool', call_id='pending')))
    log.write_text(lifecycle_event('task_started', now - 3) + '\n' + pending_tool + '\n'
                   + lifecycle_event('turn_aborted', now - 1) + '\n')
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
    from unittest.mock import call
    root = Path(directory).resolve()
    sessions = root/'sessions'
    now = time.time()
    today = sessions/datetime.fromtimestamp(now).strftime('%Y/%m/%d')
    today.mkdir(parents=True)
    ids = [str(uuid.uuid4()) for _ in range(4)]
    logs = []
    for i, identity in enumerate(ids):
        path = today/('rollout-'+identity+'.jsonl')
        header = dict(type='session_meta', payload=dict(id=identity, source='cli'))
        tool = dict(type='response_item', payload=dict(type='function_call', name=f'tools.t{i}'))
        path.write_text(json.dumps(header)+'\n'+event('task_started', now-2, 'r', 'r')+'\n'+json.dumps(tool)+'\n')
        os.utime(path, (now, now))
        logs.append(path)
    # Equal mtimes retain the original index order even when the day glob overlaps.
    with patch('agent_progress.indexed_codex_paths', return_value=list(reversed(logs))), \
            patch.object(Path, 'lstat', autospec=True, side_effect=Path.lstat) as lstat:
        found = recent_codex_sessions(sessions, now)
    assert [row[0] for row in found] == ids[::-1]
    assert all(lstat.call_args_list.count(call(path)) == 1 for path in logs)

    items = [dict(source='codex', sessionID=identity, progress={}) for identity in ids]
    cache = root/'index.json'
    enrich_progress(items, sessions, cache)
    outside = root/logs[0].name
    logs[0].rename(outside)
    outside.write_text(json.dumps(dict(payload=dict(type='function_call', name='outside.tool')))+'\n')
    saved = json.loads(cache.read_text())
    saved['paths'][ids[0]] = str(outside)
    cache.write_text(json.dumps(saved))
    for item in items:
        item['progress'].clear()
    with patch.object(Path, 'resolve', autospec=True, side_effect=Path.resolve) as resolve:
        enrich_progress(items, sessions, cache)
    assert resolve.call_args_list.count(call(sessions)) == 1
    assert 'lastTool' not in items[0]['progress']
    assert [item['progress']['lastTool'] for item in items[1:]] == [f'tools.t{i}' for i in range(1, 4)]
print('PASS: overlapping Codex discovery checks each path once, preserves tie order and confines cached lookups')
