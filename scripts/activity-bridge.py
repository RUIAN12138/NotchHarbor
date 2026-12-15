#!/usr/bin/env python3
"""Read existing AgentBridge metadata; publish a bounded, prompt-free UI snapshot.
No hooks, credentials, approval sockets or network access. Only bounded session
titles, tool names and rate-limit metadata are emitted, with no transcript content.
"""
from datetime import datetime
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
from agent_usage import collect_provider_usage, collect_usage
from agent_progress import (
    CODEX_RUNNING_LIFETIME,
    RECENT_SESSION_LIFETIME,
    enrich_antigravity_sessions,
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
        return 0
    return sum(1 for row in records.values()
               if isinstance(row, dict) and row.get('active') is True
               and number_valid(row.get('observed_at')) and start <= row['observed_at'] <= now + 5)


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
    if priority in (20, 90) and (children := active_children(state, now)):
        detail += f' · {children} 个子 Agent 运行中'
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
    children = []
    records = state.get('subagent_agents', {})
    start = state.get('subagent_turn_started_at')
    if isinstance(records, dict) and number_valid(start) and active_children(state, now):
        for identity, row in list(records.items())[:16]:
            if isinstance(row, dict) and row.get('active') is True and number_valid(row.get('observed_at')) and start <= row['observed_at'] <= now + 5:
                children.append(dict(id=hashlib.sha256(str(identity).encode()).hexdigest()[:12], active=True))
    phase = 'failed' if event == 'StopFailure' else 'finished' if event == 'Stop' else status
    progress = dict(phase=phase, observedAt=stamp, children=children)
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


def doubao_tool_tasks(directory, now, source):
    """Read conversation-bound tool invocations only. Background polling shares this log."""
    operations = {
        'shell:run_task': '执行命令', 'shell:exec': '执行命令', 'bash:run': '执行命令',
        'shell:query_task_result': '获取任务输出',
        'file_tool:read': '读取文件', 'file_tool:edit': '编辑文件', 'file_tool:write': '写入文件',
        'file_tool:get_info': '检查文件', 'file_tool:list': '浏览目录', 'file_tool:search': '检索代码',
        'file:read_to_temp_url': '读取文件', 'browser:open': '浏览网页', 'web:search': '联网搜索',
    }
    marker = b' agent_infra invoke, method=local_runtime:'
    latest = {}
    for path in sorted(directory.glob('agent_infra_*.log'), reverse=True)[:2]:
        try:
            if path.stat().st_mtime < now - 600:
                continue
            with path.open('rb') as stream:
                stream.seek(max(0, path.stat().st_size - 262144))
                data = stream.read(262144)
        except OSError:
            continue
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
        try:
            if path.stat().st_mtime < now - RECENT_SESSION_LIFETIME:
                continue
            with path.open('rb') as stream:
                stream.seek(max(0, path.stat().st_size - 1048576))
                data = stream.read(1048576)
        except OSError:
            continue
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


def collect(directory, now, codex_root=None, doubao_logs=None, doubao_cli_logs=None, *, cursor_index=None):
    result = {}
    terminal = {}
    hook_order = {}
    candidates = []
    for path in (() if directory.is_symlink() else directory.glob('*.json')):
        try:
            info = path.lstat()
            if stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_size <= 65536:
                candidates.append((info.st_mtime_ns, path))
        except OSError:
            continue
    candidates.sort(key=lambda entry: (-entry[0], entry[1].name))
    for _, path in candidates[:256]:
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, 'r') as stream:
                info = os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size > 65536:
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
                key = (source.lower(), session.lower() if source.lower() == 'codex' else session)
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
        for identity, kind, event_time, stamp, cwd in recent_codex_sessions(codex_root, now, cursor_index=cursor_index):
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
                item['progress']['turnStartedAt'] = event_time
                item['expires'] = stamp + CODEX_RUNNING_LIFETIME
                result[key] = (event_time, item)
    if doubao_cli_logs is not None:
        for stamp, item in doubao_cli_events(doubao_cli_logs, now):
            number = uuid.UUID(item['conversationID']).int & ((1 << 64) - 1)
            key = ('doubao', str(number))
            previous_stamp, previous = result.get(key, (0, None))
            if previous and not item.get('sessionTitle') and previous.get('sessionTitle'):
                item['sessionTitle'] = previous['sessionTitle']
            if (previous and isinstance(previous.get('progress'), dict)
                    and previous['progress'].get('statusText')
                    and item['progress'].get('phase') not in ('finished', 'failed')
                    and not item['progress'].get('statusText')
                    and abs(stamp - previous_stamp) <= 90):
                item['progress']['statusText'] = previous['progress']['statusText']
            if stamp <= max(previous_stamp, terminal.get(key, 0)):
                if (previous and not previous.get('sessionTitle') and item.get('sessionTitle')):
                    previous['sessionTitle'] = item['sessionTitle']
                continue
            if previous and previous['priority'] == 90 and previous['expires'] > now and item['progress']['phase'] not in ('finished', 'failed'):
                continue
            result[key] = (stamp, item)
    if doubao_logs is not None:
        for stamp, item in doubao_tool_tasks(doubao_logs, now, 'doubao-desktop'):
            conv_id = item.get('conversationID')
            if conv_id:
                number = uuid.UUID(conv_id).int & ((1 << 64) - 1)
                key = ('doubao', str(number))
                previous_stamp, previous = result.get(key, (0, None))
                if previous is not None and previous_stamp >= stamp:
                    continue
                result[key] = (stamp, item)
            else:
                result[('doubao-desktop', item['id'])] = (stamp, item)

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



def notification_bytes(payload, *, usage=False):
    def encode(value):
        return json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode()

    data = encode(payload)
    if not usage or len(data) < 262_144 or not isinstance(payload, list):
        return data
    # A full year for many accounts may exceed activity-notify's IPC limit.
    # Keep every account, its totals and reset windows; trim oldest days first.
    def limited(days):
        return encode([
            dict(entry, dailyActivity=entry['dailyActivity'][-days:] if days else [])
            if isinstance(entry, dict) and isinstance(entry.get('dailyActivity'), list) else entry
            for entry in payload
        ])

    lo, hi = 0, 365
    best = limited(0)
    while lo < hi:
        mid = (lo + hi + 1) // 2
        candidate = limited(mid)
        if len(candidate) < 262_144:
            best, lo = candidate, mid
        else:
            hi = mid - 1
    return best


def notify(helper, payload, *, usage=False):
    command = [str(helper), '--usage'] if usage else [str(helper)]
    try:
        data = notification_bytes(payload, usage=usage)
        subprocess.run(command, input=data, check=True, timeout=5)
    except (OSError, subprocess.SubprocessError, UnicodeError) as error:
        print(f"{'Usage' if usage else 'Activity'} delivery failed ({type(error).__name__})", file=sys.stderr)
        return False
    return True


def publish_snapshots(directory):
    helper = Path(__file__).with_name('activity-notify')
    items = collect(directory, time.time(), Path.home()/'.codex/sessions',
                    Path.home()/'Library/Application Support/Doubao/sdk_storage/log/agent_infra',
                    Path.home()/'Library/Application Support/doubao_cli/logs',
                    cursor_index=Path.home()/'.cache/notchharbor-codex-cursors.json')
    enrich_session_titles(items, Path.home()/'.codex/session_index.jsonl')
    enrich_progress(items, Path.home()/'.codex/sessions', Path.home()/'.cache/boringnotch-agent-log-index.json')
    enrich_antigravity_sessions(items, Path.home())
    state_sent = notify(helper, items)

    now = time.time()
    usage = collect_usage(Path.home()/'.codex/sessions', now, Path.home()/'.cache/boringnotch-agent-usage.json')
    usage = collect_provider_usage(Path.home(), now, usage)
    usage_sent = notify(helper, usage, usage=True)
    return state_sent and usage_sent


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--source', type=Path, default=Path.home()/'.multiagent-notch/session-state')
    args = parser.parse_args()
    sys.exit(0 if publish_snapshots(args.source) else 1)
