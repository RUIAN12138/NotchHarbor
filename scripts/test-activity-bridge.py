import importlib.util
from pathlib import Path
import tempfile
import json
spec = importlib.util.spec_from_file_location('bridge', Path(__file__).with_name('activity-bridge.py'))
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)
request_id = 'a' * 64
base = dict(source='codex', session_id='example', cwd='/tmp/project', observed_at=1000, event='Stop', status='waiting_for_input', prompt='PRIVATE')
assert b.normalize(base, 1001)['title'] == 'Codex · 本轮回复结束'
assert b.normalize(base, 1021)['expires'] == 1020  # Retain history after the completion cue expires.
assert b.normalize(base, 1900) is None
assert b.normalize(dict(base, observed_at=float('nan')), 1001) is None
assert b.normalize(dict(base, event='SessionEnd'), 1001) is None
assert b.normalize(dict(base, event='PermissionRequest', status='waiting_for_approval'), 1001) is None
assert b.normalize(dict(base, event='PermissionRequest', status='waiting_for_approval', approval_request_id=request_id), 1001)['priority'] == 90
assert b.normalize(dict(base, event='PermissionRequest', status='waiting_for_approval', approval_request_id=request_id, pid=2147483647), 1001) is None
assert 'PRIVATE' not in json.dumps(b.normalize(base, 1001))
active = dict(base, source='antigravity', event='PreInvocation', status='processing')
assert b.normalize(active, 1899)['progress']['phase'] == 'processing'
assert b.normalize(active, 1900) is None
assert b.normalize(dict(active, pid=2147483647), 1001) is None
assert b.normalize(dict(base, event='StopFailure'), 1001)['title'].endswith('异常结束')
with tempfile.TemporaryDirectory() as d:
 p=Path(d); (p/'valid.json').write_text(json.dumps(base)); (p/'invalid.json').write_text('no')
 (p/'overflow.json').write_text(json.dumps(dict(base, observed_at=10**500)))
 (p/'nested.json').write_text('['*1500+'0'+']'*1500)
 (p/'link.json').symlink_to(p/'valid.json')
 assert len(b.collect(p,1001)) == 1
print('PASS: stop semantics, expiry, invalid timestamps, end state, priority, privacy, malformed input and symlinks')

turn = dict(base, event='PreToolUse', status='running_tool', subagent_turn_started_at=900,
            subagent_turn_had_agents=True, subagent_agents={
              'SECRET_CHILD': {'observed_at': 955, 'active': True},
              'old': {'observed_at': 855, 'active': True},
              'finished': {'observed_at': 960, 'active': False}})
item = b.normalize(turn, 1001)
assert item['title'].endswith('正在调用工具') and item['detail'] == 'project · 1 个子 Agent 运行中'
assert 'SECRET_CHILD' not in json.dumps(item)
assert b.normalize(dict(turn,event='PreCompact',status='compacting'),1001)['title'].endswith('正在整理上下文')
assert b.normalize(dict(turn,subagent_root_stopped_at=990),1001)['detail'] == 'project'
assert b.normalize(dict(turn,event='Stop'),1001)['detail'] == 'project'
assert b.normalize(dict(turn,event='SessionExpired'),1001) is None
assert b.normalize(dict(turn,event='PermissionRequest',status='waiting_for_approval',approval_request_id=request_id),1001)['title'].endswith('已请求审批')
print('PASS: Agent Notch phase names, current-turn child count, completion boundaries and child ID privacy')

import os
with tempfile.TemporaryDirectory() as d:
    p = Path(d)
    for index in range(260):
        file = p / f'a{index:03d}.json'
        file.write_text(json.dumps(dict(base, observed_at=1, session_id=str(index))))
        os.utime(file, (1, 1))
    file = p / 'zzz-new.json'
    file.write_text(json.dumps(base))
    os.utime(file, (1000, 1000))
    assert len(b.collect(p, 1001)) == 1
    (p / 'ended.json').write_text(json.dumps(dict(base, event='SessionEnd', observed_at=1001)))
    assert b.collect(p, 1002) == []
with tempfile.TemporaryDirectory() as d:
    p = Path(d)
    for index in range(20):
        (p / f'{index}.json').write_text(json.dumps(dict(base, session_id=str(index), observed_at=1000+index)))
    urgent = dict(base, session_id='urgent', event='PermissionRequest', status='waiting_for_approval', approval_request_id=request_id, observed_at=999)
    (p / 'urgent.json').write_text(json.dumps(urgent))
    items = b.collect(p, 1020)
    assert len(items) == 16 and items[0]['priority'] == 90
    assert items[1]['id'] == b.normalize(dict(base,session_id='19',observed_at=1019),1020)['id']
    (p / 'duplicate.json').write_text(json.dumps(urgent))
    assert len(b.collect(p, 1020)) == 16
print('PASS: history saturation, newest lifecycle wins, urgent selection and deduplication')

valid_id = '01a19fc6-c4f8-7570-918f-f0132a161da5'
assert b.normalize(dict(base, session_id=valid_id), 1001)['sessionID'] == valid_id
assert b.normalize(dict(base, session_id='not-a-uuid'), 1001)['sessionID'] is None
assert b.normalize(dict(base, source='claude', session_id=valid_id), 1001)['sessionID'] is None
print('PASS: Codex session links use validated UUIDs only')

hook_spec = importlib.util.spec_from_file_location('antigravity_hook', Path(__file__).with_name('antigravity-hook.py'))
hook = importlib.util.module_from_spec(hook_spec)
hook_spec.loader.exec_module(hook)
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    other = '2cf9b94a-fd5a-40b8-8980-bab6615e37f1'
    payload = dict(conversationId=valid_id, workspacePaths=['/tmp/project'], lastUserInput='PRIVATE')
    hook.record(payload, 'PreInvocation', path, 1000)
    hook.record(dict(payload, conversationId=other), 'PreInvocation', path, 1001)
    hook.record(payload, 'Stop', path, 1002)
    rows = b.collect(path, 1003)
    assert {(r['conversationID'], r['progress']['phase']) for r in rows} == {
        (valid_id, 'finished'), (other, 'processing')
    }
    assert all(r['source'] == 'antigravity' for r in rows)
    assert 'PRIVATE' not in ''.join(f.read_text() for f in path.glob('*.json'))
print('PASS: Antigravity keeps independent task lifecycle and exports no prompt')

with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    payload = dict(session_id=valid_id, cwd='/tmp/sample', prompt='PRIVATE')
    hook.record(payload, 'BeforeAgent', path, 1000, 'gemini')
    assert b.collect(path, 1001)[0]['title'] == 'Gemini · 正在处理'
    hook.record(payload, 'BeforeTool', path, 1002, 'gemini')
    assert b.collect(path, 1003)[0]['progress']['phase'] == 'running_tool'
    hook.record(payload, 'AfterAgent', path, 1004, 'gemini')
    assert b.collect(path, 1005)[0]['progress']['phase'] == 'finished'
    assert 'PRIVATE' not in next(path.glob('*.json')).read_text()
    assert b.collect(path, 1005)[0]['conversationID'] == valid_id
    hook.record(payload, 'SessionEnd', path, 1006, 'gemini')
    assert b.collect(path, 1007)[0]['progress']['phase'] == 'finished'
    hook.record(payload, 'BeforeAgent', path, 1008, 'gemini')
    hook.record(payload, 'SessionEnd', path, 1009, 'gemini')
    assert not b.collect(path, 1010)
print('PASS: Gemini CLI maps thinking, tool execution, completion and session end without prompt data')

with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    payload = dict(session_id=valid_id, cwd='/tmp/sample', message='PRIVATE')
    assert not hook.record(dict(payload, notification_type='warning'), 'Notification', path, 1000, 'gemini')
    assert not b.collect(path, 1001)
    notice = dict(payload, notification_type='ToolPermission',
                  details={'toolName':'run_shell_command', 'callId':'gemini-test', 'command':'PRIVATE'})
    assert hook.record(notice, 'Notification', path, 1001, 'gemini')
    gemini = b.collect(path, 1002)[0]
    assert gemini['progress']['phase'] == 'waiting_for_approval'
    assert gemini['progress']['lastTool'] == 'run_shell_command'
    assert hook.record(notice, 'Notification', path, 1003, 'gemini')
    assert b.collect(path, 1004)[0]['progress']['requestID'] == gemini['progress']['requestID']
    assert hook.record(dict(payload, tool_use_id='claude-test', tool_name='Bash', tool_input={'command':'PRIVATE'}),
                       'PermissionRequest', path, 1004, 'claude')
    reports = b.collect(path, 1005)
    assert {item['source'] for item in reports} == {'gemini', 'claude'}
    assert {item['progress']['phase'] for item in reports} == {'waiting_for_approval'}
    assert 'PRIVATE' not in ''.join(item.read_text() for item in path.glob('*.json'))
    hook.record(payload, 'PermissionDenied', path, 1005, 'claude')
    hook.record(payload, 'AfterTool', path, 1005, 'gemini')
    assert {item['progress']['phase'] for item in b.collect(path, 1006)} == {'processing'}
    hook.record(payload, 'SessionEnd', path, 1006, 'gemini')
    hook.record(payload, 'SessionEnd', path, 1006, 'claude')
    assert not b.collect(path, 1007)
print('PASS: Gemini and Claude approvals, stable request IDs, sanitized notices, and resolution')


from datetime import datetime, timezone
from uuid import uuid4
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    snapshots = root / 'snapshots'
    snapshots.mkdir()
    now = b.time.time()
    log_day = root / datetime.fromtimestamp(now).strftime('%Y/%m/%d')
    log_day.mkdir(parents=True)
    first, second, ended = [str(uuid4()) for _ in range(3)]
    def log(identity, event, *, suffix=''):
        path = log_day / f'rollout-fixture-{identity}{suffix}.jsonl'
        meta = dict(type='session_meta', payload=dict(id=identity, cwd='/tmp/example', source='vscode'))
        row = dict(type='event_msg', timestamp=datetime.fromtimestamp(now-2, timezone.utc).isoformat(),
                   payload=dict(type=event))
        path.write_text(json.dumps(meta)+'\n'+json.dumps(row)+'\n')
        os.utime(path, (now-1, now-1))
    log(first, 'task_started')
    log(second, 'task_started', suffix='_'+str(uuid4()))
    log(ended, 'turn_aborted')
    (snapshots/'first.json').write_text(json.dumps(dict(base, session_id=first, observed_at=now,
        event='PermissionRequest', status='waiting_for_approval', approval_request_id=request_id)))
    rows = b.collect(snapshots, now, root)
    assert {row['sessionID'] for row in rows} == {first, second}, rows
    assert rows[0]['progress']['phase'] == 'waiting_for_approval'
    hookless = next(row for row in rows if row['sessionID'] == second)
    assert abs(hookless['progress']['observedAt'] - (now - 2)) < 0.00001
    assert abs(hookless['expires'] - (now - 1 + b.CODEX_RUNNING_LIFETIME)) < 0.00001
    (snapshots/'second.json').write_text(json.dumps(dict(base,session_id=second,observed_at=now,event='SessionEnd')))
    assert {row['sessionID'] for row in b.collect(snapshots, now, root)} == {first}
    log(second, 'task_complete', suffix='_completed')
    os.utime(log_day / f'rollout-fixture-{second}_completed.jsonl', (now, now))
    completed_before_exit = {row['sessionID']: row['progress']['phase'] for row in b.collect(snapshots, now, root)}
    assert completed_before_exit == {first: 'waiting_for_approval', second: 'finished'}
print('PASS: two concurrent Codex threads, hookless recovery, fork file identity, approval precedence and no resurrection')

# A Desktop conversation can be resumed weeks after its log directory was created.
import sqlite3
with tempfile.TemporaryDirectory() as directory:
    home = Path(directory)
    root = home / 'sessions'
    day = root / '2021/01/01'
    day.mkdir(parents=True)
    sessions = home / 'snapshots'
    sessions.mkdir()
    now = b.time.time()
    older, archived = str(uuid4()), str(uuid4())
    with sqlite3.connect(home / 'state_5.sqlite') as database:
        database.execute('CREATE TABLE threads(rollout_path TEXT, updated_at INTEGER, archived INTEGER)')
        for identity, is_archived in [(older, 0), (archived, 1)]:
            path = day / f'rollout-old-{identity}.jsonl'
            records = [
                dict(type='session_meta', payload=dict(id=identity, cwd='/tmp/reopened', source='vscode')),
                dict(type='event_msg', payload=dict(type='task_started'),
                     timestamp=datetime.fromtimestamp(now - 2, timezone.utc).isoformat())
            ]
            path.write_text(''.join(json.dumps(row) + '\n' for row in records)
                            + json.dumps(dict(type='response_item', payload=dict(type='function_call_output',
                                output='x' * 650_000))) + '\n')
            os.utime(path, (now - 1, now - 1))
            database.execute('INSERT INTO threads VALUES (?, ?, ?)', (str(path), int(now), is_archived))
    assert {row['sessionID'] for row in b.collect(sessions, now, root)} == {older}
    with (day / f'rollout-old-{older}.jsonl').open('a') as stream:
        stream.write(json.dumps(dict(type='event_msg', payload=dict(type='task_complete'),
                     timestamp=datetime.fromtimestamp(now - 0.5, timezone.utc).isoformat())) + '\n')
    os.utime(day / f'rollout-old-{older}.jsonl', (now, now))
    assert [row['progress']['phase'] for row in b.collect(sessions, now, root)] == ['finished']
    late = b.collect(sessions, now + 840, root)
    assert len(late) == 1 and late[0]['progress']['phase'] == 'finished'
    assert late[0]['expires'] < now + 840
    assert b.collect(sessions, now + 901, root) == []
print('PASS: old Codex threads are rediscovered by update time and report completion without hooks')

# Hook writers can emit the same timestamp, and a legacy observer writes
# unconfirmed approvals without an ID. Neither file order nor that observer
# should hide a confirmed request or leave a finished turn running.
with tempfile.TemporaryDirectory() as directory:
    folder = Path(directory)
    waiting = dict(base, event='PermissionRequest', status='waiting_for_approval',
                   approval_request_id=request_id)
    unconfirmed = dict(waiting, observed_at=1001)
    del unconfirmed['approval_request_id']
    for first, second, expected in [
        (waiting, unconfirmed, '已请求审批'),
        (dict(base, event='PreToolUse', status='running_tool'), base, '本轮回复结束'),
        (waiting, dict(base, event='SessionEnd'), None),
    ]:
        for left, right in [(first, second), (second, first)]:
            for name, state in [('a', left), ('b', right)]:
                path = folder / (name + '.json')
                path.write_text(json.dumps(state))
                os.utime(path, (1000, 1000))
            items = b.collect(folder, 1002)
            assert ([i['title'].split(' · ')[-1] for i in items]
                    == ([expected] if expected else [])), (expected, items)
print('PASS: confirmed approvals and terminal events survive duplicate hook ordering')

# Desktop and CLI observe the same numeric Doubao conversation. An older tool
# write must not revive an ended task or replace a pending decision.
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    states, desktop, native = root/'states', root/'desktop', root/'cli'/'native'
    for folder in (states, desktop, native):
        folder.mkdir(parents=True)
    now = int(b.time.time())
    def write_tool(stamp):
        instant = datetime.fromtimestamp(stamp, timezone.utc).isoformat()
        (desktop/'agent_infra_1.log').write_text(
            f'[{instant}] INFO agent_infra invoke, method=local_runtime:file_tool:read, '
            'sdk_call_id={"conversation_id":"42"}, task_id=1\n')
    def write_hook(source, event, status, stamp):
        (states/'hook.json').write_text(json.dumps(dict(source=source, session_id='42',
            observed_at=stamp, event=event, status=status, session_title='test title', approval_request_id=request_id)))
    def gather():
        return b.collect(states, now, doubao_logs=desktop, doubao_cli_logs=root/'cli')
    write_tool(now - 3)
    write_hook('doubao-desktop', 'SessionEnd', 'ended', now - 2)
    assert gather() == []
    write_hook('doubao', 'PermissionRequest', 'waiting_for_approval', now - 4)
    pending, = gather()
    assert pending['progress']['requestID'] == request_id and pending['priority'] == 90
    row = {'eventName':'im_task_finished', 'meta':{'agent_type':'main','conversation_id':'42'}}
    local = datetime.fromtimestamp(now - 3)
    (native/f'doubao-{local:%Y%m%d}.log').write_text(f'[1:2:{local:%m%d/%H%M%S.%f}:x] [cli-chat] '+json.dumps(row)+'\n')
    done, = gather()
    assert done['progress']['phase'] == 'finished' and done['sessionTitle'] == 'test title'
    write_hook('doubao-desktop', 'SessionEnd', 'ended', now - 2)
    write_tool(now - 1)
    resumed, = gather()
    assert resumed['source'] == 'doubao-desktop' and resumed['progress']['phase'] == 'running_tool'

former = {f'old-{i}': {'active': False, 'observed_at': 905} for i in range(20)}
current = {f'live-{i}': {'active': True, 'observed_at': 955} for i in range(18)}
with_children = b.normalize(dict(turn, subagent_agents=former | current), 1001)
assert with_children['detail'].endswith('18 个子 Agent 运行中')
assert len(with_children['progress']['children']) == 16
assert not b.normalize(dict(turn, event='Stop'), 1001)['progress']['children']
print('PASS: Doubao desktop/CLI terminal, approval, title and resume ordering; live child list after inactive siblings')

with tempfile.TemporaryDirectory() as directory:
    folder = Path(directory)
    log = folder / 'tail.log'
    log.write_bytes(b'first\r\nsecond\nthird')
    assert b.recent_log_tail(log, 0, 12) == b'second\nthird'
    assert b.recent_log_tail(log, 0, 9) == b'third'
    assert b.recent_log_tail(log, 0, 4) == b''
    assert not b.recent_log_tail(log, log.stat().st_mtime + 1, 1024)
    link = folder / 'link.log'
    link.symlink_to(log)
    pipe = folder / 'pipe.log'
    os.mkfifo(pipe)
    assert not any(b.recent_log_tail(path, 0, 1024) for path in (link, pipe, folder))

# Exercise macOS delivery under a private name so a developer's running app never sees test data.
import select
import subprocess
with tempfile.TemporaryDirectory() as directory:
    folder = Path(directory)
    channel = 'local.notchharbor.test.' + uuid4().hex
    source = Path(__file__).with_name('activity-notify.swift').read_text().replace('local.boringnotch', channel)
    listener = '''
if CommandLine.arguments.contains("--listen-test") {
    let name = Notification.Name("CHANNEL.agent-usage")
    let observer = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: nil) { event in
        FileHandle.standardOutput.write(Data((event.object as? String ?? "").utf8))
        exit(0)
    }
    FileHandle.standardOutput.write(Data("ready\\n".utf8))
    withExtendedLifetime(observer) { RunLoop.main.run(until: Date().addingTimeInterval(8)) }
    exit(1)
}
'''.replace('CHANNEL', channel)
    swift = folder / 'main.swift'
    swift.write_text(source.replace('import Foundation', 'import Foundation\n' + listener, 1))
    binary = folder / 'notify'
    subprocess.run(['xcrun', 'swiftc', str(swift), '-o', str(binary)], check=True)
    payload = json.dumps(['额' * 80_000], ensure_ascii=False).encode()
    with subprocess.Popen([str(binary), '--listen-test'], stdout=subprocess.PIPE) as receiver:
        try:
            assert select.select([receiver.stdout], [], [], 8)[0] and receiver.stdout.readline() == b'ready\n'
            subprocess.run([str(binary), '--usage'], input=payload, timeout=6, check=True)
            assert receiver.communicate(timeout=8)[0] == payload and receiver.returncode == 0
        finally:
            if receiver.poll() is None:
                receiver.kill()
    for args, invalid in [([], payload), (['--usage'], b'x' * 262144), (['--usage'], b'\xff')]:
        assert subprocess.run([str(binary), *args], input=invalid, stderr=subprocess.DEVNULL, timeout=5).returncode == 65
    invalid_fd = os.open(folder, os.O_RDONLY)
    try:
        assert subprocess.run([str(binary)], stdin=invalid_fd, stderr=subprocess.DEVNULL, timeout=5).returncode == 65
    finally:
        os.close(invalid_fd)
print('PASS: intact log tails, private nonblocking reads and byte-exact macOS delivery of large usage snapshots')

# A state delivery failure must not suppress the independently consumable quota snapshot.
from contextlib import ExitStack, redirect_stderr
from io import StringIO
from unittest.mock import patch
with tempfile.TemporaryDirectory() as temp, ExitStack() as patches:
    home = Path(temp)
    cache = home / 'state.json'
    patches.enter_context(patch.object(b.Path, 'home', return_value=home))
    patches.enter_context(patch.object(b, 'BRIDGE_STATE_CACHE', cache))
    for name in ('collect', 'enrich_session_titles', 'enrich_progress', 'enrich_claude_progress', 'enrich_antigravity_sessions', 'collect_usage', 'collect_provider_usage'):
        patches.enter_context(patch.object(b, name, return_value=[{'title': 'PRIVATE'}]))
    for state_ok, usage_ok in ((False, True), (True, False), (True, True)):
        cache.write_text('{}')
        failure = subprocess.CalledProcessError(65, ['notify'])
        deliveries = [None if ok else failure for ok in (state_ok, usage_ok)]
        errors = StringIO()
        with patch.object(b.subprocess, 'run', side_effect=deliveries) as sender, redirect_stderr(errors):
            assert b.publish_snapshots(Path('/unused')) is (state_ok and usage_ok)
        assert [call.args[0][1:] for call in sender.call_args_list] == [[], ['--usage']]
        assert 'PRIVATE' not in errors.getvalue()
    # An unchanged tick never rewrites the cache. Corrupt/future times force a refresh.
    assert not b._due({'t': 100}, 't', 110, 30)
    for stamp in (None, 'broken', {'old': 1}, float('nan'), 115, 10**500, 80):
        assert b._due({'t': stamp}, 't', 110, 30)
    with patch.object(b, 'notify') as sender, patch.object(b, '_save_bridge_state') as writer:
        assert b.publish_snapshots(home) and not sender.called and not writer.called
    with patch.object(b, 'notify', return_value=False):
        assert not b.publish_snapshots(home, force_usage=True)
    with patch.object(b, 'notify', return_value=True) as sender:
        assert b.publish_snapshots(home)
        assert [c.kwargs for c in sender.call_args_list] == [{'usage': True}]
print('PASS: independent channels, immediate retry on next poll, idle cache and invalid clocks')
