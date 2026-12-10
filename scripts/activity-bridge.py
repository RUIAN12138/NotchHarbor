#!/usr/bin/env python3
"""Read existing AgentBridge metadata; publish a bounded, prompt-free UI snapshot.
No hooks, credentials, approval sockets or network access. Only bounded session
titles, tool names and rate-limit metadata are emitted, with no transcript content.
"""
from datetime import datetime
from itertools import chain
import re
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import stat
import subprocess
import sys
import time
import uuid
from agent_usage import WIDGET_SNAPSHOT, collect_provider_usage, collect_usage
from agent_progress import (
    CODEX_RUNNING_LIFETIME,
    RECENT_SESSION_LIFETIME,
    enrich_antigravity_sessions,
    enrich_claude_progress,
    enrich_progress,
    enrich_session_titles,
    recent_codex_sessions,
)


def active_children(state, now):
    records = state.get('subagent_agents')
    start = state.get('subagent_turn_started_at')
    stop = state.get('subagent_root_stopped_at')
    if (state.get('subagent_turn_had_agents') is not True or not isinstance(records, dict)
            or not number_valid(start) or (number_valid(stop) and stop >= start)):
        return []
    return [identity for identity, row in records.items()
            if isinstance(row, dict) and row.get('active') is True
            and number_valid(row.get('observed_at')) and start <= row['observed_at'] <= now + 5]


def normalize(state, now):
    if not isinstance(state, dict):
        return None
    cwd = state.get('cwd', '')
    if isinstance(cwd, str) and '/.cache/boringnotch-agent-suggestions/' in cwd:
        return None
    source, session = state.get('source'), state.get('session_id')
    stamp = state.get('observed_at')
    if not isinstance(source, str) or not isinstance(session, str):
        return None
    if not number_valid(stamp):
        return None
    age = now - stamp
    if age < -5 or age > 1200:
        return None
    event, status = state.get('event'), state.get('status')
    if event in ('SessionEnd', 'SessionExpired') or status == 'ended':
        return None
    if source.lower() == 'codex' and event == 'PermissionRequest' and not state.get('approval_request_id'):
        # The legacy Agent Notch hook writes this before contacting its app.
        # Only the live Notch Harbor hook can confirm this request is still open.
        return None
    pid = state.get('pid')
    has_pid = type(pid) is int and 0 < pid <= 2**31 - 1
    if has_pid and event not in ('Stop', 'StopFailure') and status in (
        'waiting_for_approval', 'waiting_for_input', 'processing', 'running_tool', 'compacting'
    ):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return None
        except PermissionError:
            pass
    if event == 'StopFailure':
        title, priority, lifetime = '本轮异常结束', 85, 60
    elif event == 'Stop':
        title, priority, lifetime = '本轮回复结束', 50, 20
    elif status in ('waiting_for_approval', 'waiting_for_input') and event != 'SessionStart':
        title = '已请求审批' if status == 'waiting_for_approval' else '等待你的输入'
        priority, lifetime = 90, 1200
    elif status in ('processing', 'running_tool', 'compacting'):
        title = {'running_tool': '正在调用工具', 'compacting': '正在整理上下文'}.get(status, '正在处理')
        # Allow long thinking, tool execution, and build turns even when hook payloads omit pid.
        priority, lifetime = 20, 900
    else:
        return None
    is_terminal_turn = event in ('Stop', 'StopFailure')
    if age >= (RECENT_SESSION_LIFETIME if is_terminal_turn else lifetime):
        return None
    agent = {'claude':'Claude', 'codex':'Codex', 'gemini':'Gemini', 'codebuddy':'CodeBuddy',
             'antigravity':'Antigravity', 'doubao':'豆包 CLI'}.get(source.lower())
    agent = agent or (str(state.get('agent_name') or source)[:28])
    cwd = state.get('cwd', '')
    project = Path(cwd).name[:60] if isinstance(cwd, str) else ''
    detail = project or '本地会话'
    children = active_children(state, now) if priority in (20, 90) else []
    if children:
        detail += f' · {len(children)} 个子 Agent 运行中'
    session_id = None
    history_id = None
    if source.lower() in ('codex', 'claude', 'gemini', 'antigravity'):
        try:
            history_id = str(uuid.UUID(session))
            if source.lower() == 'codex':
                session_id = history_id
        except (ValueError, AttributeError):
            pass
    if source.lower() in ('doubao', 'doubao-desktop') and len(session) <= 20 and session.isascii() and session.isdecimal():
        number = int(session)
        if 0 < number <= 2**64 - 1:
            history_id = str(uuid.UUID(int=(0xd0ba << 64) | number))
    phase = 'failed' if event == 'StopFailure' else 'finished' if event == 'Stop' else status
    progress = dict(phase=phase, observedAt=stamp, children=[
        dict(id=hashlib.sha256(str(identity).encode()).hexdigest()[:12], active=True) for identity in children[:16]
    ])
    for tool_key in ('last_tool', 'tool_name', 'current_tool', 'current_step'):
        tool_val = state.get(tool_key)
        if isinstance(tool_val, str) and tool_val.strip():
            progress['lastTool'] = ' '.join(tool_val.split())[:60]
            break
    if status in ('processing', 'running_tool', 'compacting'):
        for step_key in ('status_text', 'current_step'):
            step_val = state.get(step_key)
            if isinstance(step_val, str) and step_val.strip():
                progress['statusText'] = ' '.join(step_val.split())[:80]
                break
    if status in ('waiting_for_approval', 'waiting_for_input'):
        request = state.get('approval_request_id')
        action = state.get('attention_action')
        if isinstance(request, str) and len(request) == 64 and all(c in '0123456789abcdef' for c in request):
            progress['requestID'] = request
        if isinstance(action, str) and action.strip():
            progress['lastTool'] = ' '.join(action.split())[:60]
    src_norm = source.lower()
    return dict(progress=progress, sessionID=session_id, conversationID=history_id,
                id=history_id if src_norm in ('doubao', 'doubao-desktop') and history_id else hashlib.sha256((src_norm+'|'+session).encode()).hexdigest(),
                sessionTitle=state['session_title'][:80] if isinstance(state.get('session_title'), str) else None, kind='agent',
                title=agent+' · '+title, detail=detail, symbol='terminal',
                priority=priority, expires=stamp+lifetime, source=src_norm)


def number_valid(value):
    return ((type(value) is float and math.isfinite(value))
            or (type(value) is int and value.bit_length() <= 63))


def recent_log_tail(path, cutoff, limit):
    try:
        with open(path, 'rb', opener=lambda name, flags: os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK)) as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mtime < cutoff:
                return b''
            start = max(0, info.st_size - limit)
            if start:
                stream.seek(start - 1)
                begins_midline = stream.read(1) not in (b'\n', b'\r')
            data = stream.read(limit)
            if start and begins_midline:
                boundary = re.search(rb'[\r\n]', data)
                return data[boundary.end():] if boundary else b''
            return data
    except OSError:
        return b''


def doubao_tool_tasks(directory, now, source):
    """Read conversation-bound tool invocations only. Background polling shares this log."""
    operations = {
        'shell:run_task': '执行命令', 'shell:exec': '执行命令', 'bash:run': '执行命令',
        'shell:query_task_result': '获取任务输出',
        'file_tool:read': '读取文件', 'file_tool:edit': '编辑文件', 'file_tool:write': '写入文件',
        'file_tool:get_info': '检查文件', 'file_tool:list': '浏览目录', 'file_tool:search': '检索代码',
        'file:read_to_temp_url': '读取文件', 'browser:open': '浏览网页', 'web:search': '联网搜索',
    }
    latest = {}
    for path in sorted(directory.glob('agent_infra_*.log'), reverse=True)[:2]:
        data = recent_log_tail(path, now - 600, 262144)
        marker = b' agent_infra invoke, method=local_runtime:'
        if marker not in data:
            continue
        for raw in data.splitlines():
            if marker not in raw:
                continue
            match = re.search(rb'^\[([^]]+)\].*? agent_infra invoke, method=local_runtime:([^, ]+), sdk_call_id=(\{[^}]+\}), task_id=\d+', raw)
            if not match:
                continue
            try:
                method = match[2].decode('ascii')
                action = operations.get(method)
                if not action and ':' in method:
                    action = method.split(':', 1)[-1].replace('_', ' ')[:32]
                session = json.loads(match[3]).get('conversation_id')
                stamp = datetime.fromisoformat(match[1].decode('ascii')).timestamp()
            except (ValueError, UnicodeError, AttributeError):
                continue
            if not action or not isinstance(session, str) or not re.fullmatch(r'[0-9]{1,20}', session):
                continue
            if -5 <= now - stamp < 600 and stamp > latest.get(session, (0,))[0]:
                latest[session] = (stamp, action)
    for session, (stamp, action) in latest.items():
        if source in ('doubao', 'doubao-desktop') and not 0 < int(session) < 2**64:
            continue
        item = normalize(dict(source=source, agent_name='豆包桌面版', session_id=session,
                              observed_at=stamp, status='running_tool'), now)
        if item:
            item['detail'] = action
            item['progress']['lastTool'] = action
            yield stamp, item


def doubao_cli_events(directory, now):
    yield from doubao_tool_tasks(directory / 'agent_infra', now, 'doubao')
    events = {b'im_task_started', b'SSE_FULL_MSG_NOTIFY', b'SSE_STREAM_MSG_NOTIFY', b'im_task_finished'}
    for path in sorted((directory / 'native').glob('doubao-????????.log'), reverse=True)[:2]:
        data = recent_log_tail(path, now - RECENT_SESSION_LIFETIME, 1048576)
        if b'[cli-chat] ' not in data:
            continue
        for raw in data.splitlines():
            prefix, marker, payload = raw.partition(b'[cli-chat] ')
            if not marker or not any(event in payload for event in events):
                continue
            try:
                row = json.loads(payload)
                event, meta = row['eventName'], row['meta']
                if event.encode() not in events or meta.get('agent_type') != 'main':
                    continue
                session = meta.get('conversation_id')
                if not isinstance(session, str) or not re.fullmatch(r'[0-9]{1,20}', session):
                    continue
                if meta.get('root_conversation_id', session) != session:
                    continue
                clock = re.match(rb'^\[\d+:\d+:(\d{4}/\d{6}\.\d+):', prefix)
                if not clock:
                    continue
                stamp = datetime.strptime(path.stem[-8:-4] + clock[1].decode(), '%Y%m%d/%H%M%S.%f').timestamp()
                finished = event == 'im_task_finished'
                kind = ('StopFailure' if meta.get('has_error') else 'Stop') if finished else 'UserPromptSubmit'
                raw_title = meta.get('conversation_title') or meta.get('title') or meta.get('query')
                session_title = ' '.join(raw_title.split())[:80] if isinstance(raw_title, str) and raw_title.strip() else None
                item = normalize(dict(source='doubao', session_id=session, observed_at=stamp,
                                      event=kind, status='processing', session_title=session_title), now)
                if item and item['conversationID']:
                    if finished and meta.get('aborted'):
                        item['title'] = '豆包 CLI · 已停止'
                    yield stamp, item
            except (KeyError, ValueError, AttributeError, TypeError, OverflowError, RecursionError):
                continue


def collect(directory, now, codex_root=None, doubao_logs=None, doubao_cli_logs=None):
    result = {}
    terminal = {}
    hook_order = {}
    candidates = []
    owner = os.getuid()
    if not directory.is_symlink():
        try:
            with os.scandir(directory) as entries:
                for entry in entries:
                    if not entry.name.endswith('.json'):
                        continue
                    try:
                        info = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if stat.S_ISREG(info.st_mode) and info.st_uid == owner and info.st_size <= 65536:
                        candidates.append((-info.st_mtime_ns, entry.name))
        except OSError:
            pass
    candidates.sort()
    for _, name in candidates[:256]:
        path = directory / name
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, 'r') as stream:
                info = os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_uid != owner or info.st_size > 65536:
                    continue
                state = json.loads(stream.read(65537))
                item = normalize(state, now)
                if not isinstance(state, dict):
                    continue
                source, session, stamp = state.get('source'), state.get('session_id'), state.get('observed_at')
                if (not isinstance(source, str) or not isinstance(session, str)
                        or not number_valid(stamp)
                        or stamp > now + 5):
                    continue
                # An end record must also win over an older duplicate activity.
                provider = source.lower()
                key = (provider, session.lower() if provider == 'codex' else session)
                if provider in ('doubao', 'doubao-desktop') and session.isascii() and session.isdecimal() and len(session) <= 20:
                    key = ('doubao', str(int(session)))
                event = state.get('event')
                ended = event in ('SessionEnd', 'SessionExpired') or state.get('status') == 'ended'
                stopped = event in ('Stop', 'StopFailure')
                if ended or stopped:
                    terminal[key] = max(stamp, terminal.get(key, 0))
                elif key[0] == 'codex' and event == 'PermissionRequest' and not state.get('approval_request_id'):
                    continue

                # When clocks tie, prefer the explicit lifecycle transition;
                # otherwise keep the richer actionable state.
                rank = 4 if ended else 3 if stopped else 2 if item and item['priority'] == 90 else 1 if item else 0
                order = (stamp, rank)
                if key not in hook_order or order > hook_order[key]:
                    hook_order[key] = order
                    result[key] = (stamp, item)
        except (OSError, ValueError, TypeError, RecursionError):
            continue
    if codex_root is not None:
        for identity, kind, event_time, stamp, cwd in recent_codex_sessions(codex_root, now):
            key = ('codex', identity)
            previous = result.get(key)
            if previous is not None and previous[0] >= event_time and previous[1] is not None:
                # Keep the live hook's richer status, including approvals.
                continue
            if kind == 'task_complete':
                # The client can exit before the next poll records Stop. A
                # SessionEnd blocks old running state, not its confirmed result.
                item = normalize(dict(source='codex', session_id=identity, cwd=cwd,
                                      observed_at=event_time, event='Stop'), now)
                if item:
                    result[key] = (event_time, item)
                continue
            if terminal.get(key, 0) >= event_time:
                continue
            item = normalize(dict(source='codex', session_id=identity, cwd=cwd,
                                  observed_at=now, event='UserPromptSubmit', status='processing'), now)
            if item:
                # Rollout writes keep the running state fresh but do not start
                # a new turn. Using mtime here can outrank the actual completion.
                item['progress']['observedAt'] = event_time
                item['expires'] = stamp + CODEX_RUNNING_LIFETIME
                result[key] = (event_time, item)
    streams = []
    if doubao_cli_logs is not None:
        streams.append(doubao_cli_events(doubao_cli_logs, now))
    if doubao_logs is not None:
        streams.append(doubao_tool_tasks(doubao_logs, now, 'doubao-desktop'))
    for stamp, item in chain.from_iterable(streams):
        number = uuid.UUID(item['conversationID']).int & ((1 << 64) - 1)
        key = ('doubao', str(number))
        previous_stamp, previous = result.get(key, (0, None))
        finished = item['progress']['phase'] in ('finished', 'failed')
        if previous and not previous.get('sessionTitle') and item.get('sessionTitle'):
            previous['sessionTitle'] = item['sessionTitle']
        if stamp <= terminal.get(key, 0) or stamp < previous_stamp:
            continue
        if stamp == previous_stamp and (not finished or previous and previous['progress']['phase'] in ('finished', 'failed')):
            continue
        if previous:
            if not finished and previous['priority'] == 90 and previous['expires'] > now:
                continue
            if not item.get('sessionTitle'):
                item['sessionTitle'] = previous.get('sessionTitle')
            if (not finished and not item['progress'].get('statusText')
                    and previous['progress'].get('statusText') and stamp - previous_stamp <= 90):
                item['progress']['statusText'] = previous['progress']['statusText']
        result[key] = (stamp, item)

    def canonical_brand(src):
        s = (src or '').lower()
        return 'doubao' if s in ('doubao', 'doubao-desktop') else s

    # Deduplicate by (canonical_brand, conversationID/sessionID) and fold fallback
    # wrapper entries without a conversationID into an active session of the same brand.
    deduped = []
    seen_ids = set()
    seen_conv = {}
    raw_active = [(stamp, item) for stamp, item in result.values() if item is not None]

    def snapshot_order(row):
        stamp, item = row
        terminal_turn = item['progress']['phase'] in ('finished', 'failed')
        has_conv = 0 if (item.get('conversationID') or item.get('sessionID')) else 1
        return terminal_turn, 0 if terminal_turn else -item['priority'], has_conv, -stamp, item['id']

    ordered = sorted(raw_active, key=snapshot_order)
    active_brands_with_conv = {}
    for stamp, item in ordered:
        item_id = item['id']
        if item_id in seen_ids:
            continue
        brand = canonical_brand(item.get('source'))
        conv = (item.get('conversationID') or item.get('sessionID') or '').lower()
        if conv:
            conv_key = (brand, conv)
            if conv_key in seen_conv:
                existing = seen_conv[conv_key]
                if not existing['progress'].get('statusText') and item['progress'].get('statusText'):
                    existing['progress']['statusText'] = item['progress']['statusText']
                if not existing.get('sessionTitle') and item.get('sessionTitle'):
                    existing['sessionTitle'] = item['sessionTitle']
                continue
            seen_conv[conv_key] = item
            if item['progress']['phase'] not in ('finished', 'failed'):
                active_brands_with_conv.setdefault(brand, []).append((stamp, item))
        else:
            # Fallback entry without conversationID (e.g. PTY wrapper before ID sync):
            # merge its live statusText into a concurrently running session of the same brand.
            peers = active_brands_with_conv.get(brand, [])
            merged = False
            for peer_stamp, peer in peers:
                if abs(stamp - peer_stamp) <= 90 and (peer.get('detail') == item.get('detail') or brand == 'doubao'):
                    if item['progress'].get('statusText') and not peer['progress'].get('statusText'):
                        peer['progress']['statusText'] = item['progress']['statusText']
                    merged = True
                    break
            if merged:
                continue
        seen_ids.add(item_id)
        deduped.append(item)

    return deduped[:16]



def notify(helper, payload, *, usage=False):
    command = [str(helper), '--usage'] if usage else [str(helper)]
    try:
        encoded = json.dumps(payload, ensure_ascii=False, separators=(',', ':')).encode()
        subprocess.run(command, input=encoded, check=True, timeout=5)
    except (OSError, subprocess.SubprocessError, UnicodeError) as error:
        # Never log the snapshot; titles and provider metadata belong to the user.
        print(f"{'Usage' if usage else 'Activity'} delivery failed ({type(error).__name__})", file=sys.stderr)
        return False
    return True


BRIDGE_STATE_CACHE = Path.home() / '.cache/boringnotch-bridge-state.json'
USAGE_REFRESH_INTERVAL = 30.0
ACTIVITY_HEARTBEAT_INTERVAL = 60.0
USAGE_HEARTBEAT_INTERVAL = 120.0


def _payload_hash(payload):
    encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(',', ':')).encode('utf-8', 'backslashreplace')
    return hashlib.sha256(encoded).hexdigest()


def _load_bridge_state(path):
    try:
        st = path.lstat()
        if stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and st.st_size <= 8192:
            data = json.loads(path.read_text())
            if isinstance(data, dict):
                return data
    except (OSError, ValueError, TypeError):
        pass
    return {}


def _save_bridge_state(path, state):
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(path.name + '.' + uuid.uuid4().hex + '.tmp')
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w') as stream:
            json.dump(state, stream)
        tmp.replace(path)
    except OSError:
        pass


def _due(state, key, now, interval):
    stamp = state.get(key)
    return not number_valid(stamp) or not 0 <= now - stamp < interval


def _widget_snapshot_mtime(home):
    try:
        return (home / WIDGET_SNAPSHOT).stat().st_mtime
    except OSError:
        return 0.0


def publish_snapshots(directory, *, force_usage=False):
    helper = Path(__file__).with_name('activity-notify')
    home = Path.home()
    now = time.time()
    bridge_state = _load_bridge_state(BRIDGE_STATE_CACHE)
    prior_state = bridge_state.copy()

    items = collect(directory, now, home/'.codex/sessions',
                    home/'Library/Application Support/Doubao/sdk_storage/log/agent_infra',
                    home/'Library/Application Support/doubao_cli/logs')
    enrich_session_titles(items, home/'.codex/session_index.jsonl')
    enrich_progress(items, home/'.codex/sessions', home/'.cache/boringnotch-agent-log-index.json')
    enrich_claude_progress(items, home/'.claude/projects')
    enrich_antigravity_sessions(items, home)

    activity_hash = _payload_hash(items)
    if activity_hash != bridge_state.get('activityHash') or _due(bridge_state, 'activitySentAt', now, ACTIVITY_HEARTBEAT_INTERVAL):
        state_sent = notify(helper, items)
        if state_sent:
            bridge_state['activityHash'] = activity_hash
            bridge_state['activitySentAt'] = now
    else:
        state_sent = True

    now = time.time()
    widget_mtime = _widget_snapshot_mtime(home)
    should_refresh_usage = (
        force_usage
        or _due(bridge_state, 'usageCheckedAt', now, USAGE_REFRESH_INTERVAL)
        or widget_mtime != bridge_state.get('widgetMtime', 0)
    )
    usage_sent = True
    if should_refresh_usage:
        usage = collect_usage(home/'.codex/sessions', now, home/'.cache/boringnotch-agent-usage.json')
        usage = collect_provider_usage(home, now, usage)
        usage_hash = _payload_hash(usage)
        if force_usage or usage_hash != bridge_state.get('usageHash') or _due(bridge_state, 'usageSentAt', now, USAGE_HEARTBEAT_INTERVAL):
            usage_sent = notify(helper, usage, usage=True)
            if usage_sent:
                bridge_state['usageHash'] = usage_hash
                bridge_state['usageSentAt'] = now

        if usage_sent:
            bridge_state['usageCheckedAt'] = now
            bridge_state['widgetMtime'] = widget_mtime
        else:
            bridge_state.pop('usageCheckedAt', None)

    if bridge_state != prior_state:
        _save_bridge_state(BRIDGE_STATE_CACHE, bridge_state)
    return state_sent and usage_sent


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--source', type=Path, default=Path.home()/'.multiagent-notch/session-state')
    parser.add_argument('--force-usage', action='store_true')
    args = parser.parse_args()
    sys.exit(0 if publish_snapshots(args.source, force_usage=args.force_usage) else 1)
