"""Bounded title and tool-name metadata adapter for Codex session rows.
Never returns tool arguments, output or messages.
"""
import json
from datetime import datetime, timedelta
import hashlib
import os
from pathlib import Path
import re
import sqlite3
from contextlib import closing
import stat
import time
import uuid


def _read_json(raw):
    try:
        return json.loads(raw)
    except RecursionError as error:
        raise ValueError('JSON nesting exceeds the parser limit') from error


def enrich_session_titles(items, index):
    by_id = {item['sessionID'].lower(): item for item in items
             if item.get('source') == 'codex' and item.get('sessionID')}
    if not by_id:
        return
    try:
        fd = os.open(index, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                return
            offset = max(0, info.st_size - 524288)
            stream.seek(offset)
            lines = stream.read(524288).splitlines()
            for line in reversed(lines[1:] if offset else lines):
                try:
                    entry = _read_json(line)
                except (ValueError, UnicodeError):
                    continue
                if not isinstance(entry, dict):
                    continue
                identity = entry.get('id')
                name = entry.get('thread_name')
                if not isinstance(identity, str) or not isinstance(name, str) or identity.lower() not in by_id:
                    continue
                title = ' '.join(name.split())[:80]
                if title:
                    by_id.pop(identity.lower())['sessionTitle'] = title
                if not by_id:
                    break
    except OSError:
        return


SESSION_UUID = re.compile(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')


def matches_session(name, identity):
    return name.endswith('.jsonl') and identity.lower() in SESSION_UUID.findall(name.lower())


def is_root_lifecycle(payload):
    root, turn = payload.get('root_turn_id'), payload.get('turn_id')
    return not (isinstance(root, str) and isinstance(turn, str) and root and turn and root != turn)


def _extract_reasoning_heading(text):
    if not isinstance(text, str):
        return None
    for raw in text.splitlines()[:12]:
        line = raw.strip()
        if not line:
            continue
        m = re.match(r'^\*\*([^*]{3,110})\*\*', line)
        if m:
            cleaned = ' '.join(m.group(1).split()).strip(' :：.-')
            if cleaned:
                return cleaned[:100]
    return None


def activity_details(path, lifecycle=None, tail_bytes=131072, meta=None):
    steps = {}
    tokens = None
    latest_tool = None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                return None, [], None
            offset = max(0, info.st_size-tail_bytes)
            stream.seek(offset)
            lines = stream.read(tail_bytes).splitlines()
            if offset and lines:
                lines.pop(0)
            for line in lines:
                if not any(marker in line for marker in (b'"function_call"', b'"custom_tool_call"',
                    b'"function_call_output"', b'"custom_tool_call_output"', b'"token_count"',
                    b'"task_started"', b'"task_complete"', b'"turn_aborted"', b'"agent_reasoning"')):
                    continue
                try:
                    row = _read_json(line)
                    payload = row.get('payload', {})
                    kind = payload.get('type')
                    if row.get('type') == 'event_msg' and kind in (
                        'task_started', 'task_complete', 'turn_aborted'
                    ) and is_root_lifecycle(payload):
                        timestamp = row.get('timestamp')
                        if isinstance(timestamp, str):
                            date = datetime.fromisoformat(timestamp)
                            if date.tzinfo:
                                ts = date.timestamp()
                                if lifecycle is not None:
                                    lifecycle[:] = [(kind, ts)]
                                if meta is not None:
                                    if kind == 'task_started':
                                        meta['turnStartedAt'] = ts
                                        meta.pop('statusText', None)
                                    else:
                                        meta.pop('statusText', None)
                    elif meta is not None and row.get('type') == 'event_msg' and kind == 'agent_reasoning':
                        heading = _extract_reasoning_heading(payload.get('text'))
                        if heading:
                            meta['statusText'] = heading
                    name = payload.get('name')
                    identity = payload.get('call_id')
                    if kind in ('function_call', 'custom_tool_call') and isinstance(name, str) and re.fullmatch(r'[A-Za-z0-9_.-]{1,96}', name):
                        latest_tool = name
                        if meta is not None and name == 'update_plan':
                            plan_label = _extract_plan_progress(payload.get('arguments'))
                            if plan_label:
                                meta['statusText'] = plan_label
                        if isinstance(identity, str) and 0 < len(identity) <= 150:
                            step = dict(id=hashlib.sha256(identity.encode()).hexdigest()[:16],
                                        tool=name, returned=False)
                            timestamp = row.get('timestamp')
                            if isinstance(timestamp, str):
                                try:
                                    date = datetime.fromisoformat(timestamp)
                                    if date.tzinfo:
                                        step['startedAt'] = date.timestamp()
                                except (ValueError, OverflowError):
                                    pass
                            steps[identity] = step
                    elif kind in ('function_call_output', 'custom_tool_call_output') and isinstance(identity, str) and identity in steps:
                        steps[identity]['returned'] = True
                    elif kind == 'token_count' and isinstance(payload.get('info'), dict):
                        usage = payload['info'].get('total_token_usage')
                        if isinstance(usage, dict):
                            total = usage.get('total_tokens')
                            if type(total) is int and 0 < total <= 10_000_000_000:
                                tokens = dict(total=total)
                                for input_key, output_key in [('input_tokens', 'input'), ('output_tokens', 'output')]:
                                    count = usage.get(input_key)
                                    if type(count) is int and 0 <= count <= total:
                                        tokens[output_key] = count
                except (ValueError, TypeError, AttributeError, OverflowError):
                    continue
    except OSError:
        pass
    return latest_tool, list(steps.values())[-6:], tokens


def last_tool(path):
    return activity_details(path)[0]


def latest_codex_lifecycle(stream, size):
    """Walk back past large tool results to find the latest lifecycle event."""
    end = size
    minimum = max(0, size - 8 * 1024 * 1024)
    fragment = b''
    while end > minimum:
        # A tool can emit megabytes on one line. Grow with the unfinished line
        # to keep the total copying and scanning linear when walking past it.
        start = max(minimum, end - max(64 * 1024, len(fragment)))
        stream.seek(start)
        lines = (stream.read(end - start) + fragment).split(b'\n')
        fragment = lines.pop(0) if start > 0 else b''
        for line in reversed(lines):
            if not any(marker in line for marker in (b'"task_started"', b'"task_complete"', b'"turn_aborted"')):
                continue
            try:
                row = _read_json(line)
                kind = row.get('payload', {}).get('type')
                if row.get('type') == 'event_msg' and kind in ('task_started', 'task_complete', 'turn_aborted') and is_root_lifecycle(row.get('payload', {})):
                    timestamp = datetime.fromisoformat(row['timestamp'])
                    if timestamp.tzinfo:
                        return kind, timestamp.timestamp()
            except (AttributeError, KeyError, ValueError, TypeError, OverflowError):
                continue
        end = start
    return None


RECENT_SESSION_LIFETIME = 15 * 60
CODEX_RUNNING_LIFETIME = 20 * 60


def indexed_codex_paths(root, now):
    """Find recently updated threads whose rollouts live in old date folders."""
    databases = []
    for path in root.parent.glob('state_*.sqlite'):
        version = re.fullmatch(r'state_(\d+)\.sqlite', path.name)
        try:
            info = path.lstat()
            if version and stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid():
                databases.append((int(version[1]), path))
        except OSError:
            continue
    for _, database in sorted(databases, reverse=True):
        try:
            with closing(sqlite3.connect(database.as_uri() + '?mode=ro', uri=True, timeout=0.15)) as connection:
                return [Path(row[0]) for row in connection.execute(
                    'SELECT rollout_path FROM threads WHERE archived = 0 AND updated_at >= ? '
                    'ORDER BY updated_at DESC LIMIT 32', (int(now - RECENT_SESSION_LIFETIME),)
                ) if isinstance(row[0], str)]
        except (ValueError, sqlite3.Error):
            continue
    return []


def recent_codex_sessions(root, now):
    """Find active Desktop/CLI threads even if their hooks never wrote a snapshot."""
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        return []
    root = root.resolve()
    candidates = {}
    today = datetime.fromtimestamp(now).date()
    paths = indexed_codex_paths(root, now)
    for delta in (0, 1):
        day = root / (today - timedelta(days=delta)).strftime('%Y/%m/%d')
        if day.resolve().is_relative_to(root):
            paths.extend(day.glob('rollout-*.jsonl'))
    # The index and the date folders often point at the same rollout. Keep
    # their original order for ties and check each pathname only once.
    for path in dict.fromkeys(paths):
        try:
            meta = path.lstat()
            if (stat.S_ISREG(meta.st_mode) and meta.st_uid == os.getuid()
                    and 0 <= now - meta.st_mtime <= RECENT_SESSION_LIFETIME
                    and path.resolve().is_relative_to(root)):
                candidates[path] = meta.st_mtime
        except (OSError, ValueError):
            continue
    found = {}
    for path, stamp in sorted(candidates.items(), key=lambda item: item[1], reverse=True)[:32]:
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, 'rb') as stream:
                info = os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                    continue
                row = _read_json(stream.readline(131072))
                if row.get('type') != 'session_meta':
                    continue
                meta = row['payload']
                identity = str(uuid.UUID(meta['id']))
                if identity in found or not matches_session(path.name, identity):
                    continue
                if isinstance(meta.get('source'), dict) and 'subagent' in meta['source']:
                    continue
                if '/.cache/boringnotch-agent-suggestions/' in str(meta.get('cwd', '')):
                    continue
                lifecycle = latest_codex_lifecycle(stream, info.st_size)
            if lifecycle and lifecycle[1] <= now+5:
                kind, started = lifecycle
                # Preserve the latest file for a thread even when that file is
                # terminal, so an older fork log cannot revive it.
                found[identity] = (kind, started, stamp, meta.get('cwd', ''))
        except (OSError, KeyError, AttributeError, TypeError, ValueError, OverflowError):
            continue
    return [(identity, kind, event_time, stamp, cwd)
            for identity, (kind, event_time, stamp, cwd) in found.items()
            if event_time <= stamp + 5 and (
                (kind == 'task_started' and now - stamp < CODEX_RUNNING_LIFETIME)
                or (kind == 'task_complete' and now - event_time < RECENT_SESSION_LIFETIME)
            )]


def enrich_progress(items, root, cache):
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        return
    codex_items = [item for item in items if item.get('source') == 'codex'
                   and isinstance(item.get('sessionID'), str) and item['sessionID']]
    ids = {item['sessionID'].lower() for item in codex_items}
    if not ids:
        return
    paths = {}
    checked_at = time.time()
    try:
        cache_info = cache.lstat()
        if (stat.S_ISREG(cache_info.st_mode) and cache_info.st_uid == os.getuid()
                and cache_info.st_size < 32768):
            saved = _read_json(cache.read_text())
            if isinstance(saved, dict) and type(saved.get('checkedAt')) in (int, float) and 0 <= time.time()-saved['checkedAt'] < 20:
                checked_at = saved['checkedAt']
                saved = saved.get('paths', {})
                if not isinstance(saved, dict):
                    saved = {}
                resolved_root = root.resolve()
                for identity in ids:
                    candidate = saved.get(identity)
                    if isinstance(candidate, str):
                        path = Path(candidate)
                        if path.resolve().is_relative_to(resolved_root) and matches_session(path.name, identity) and path.exists():
                            paths[identity] = path
    except (OSError, ValueError, TypeError):
        pass
    needed = ids-paths.keys()
    if needed:
        checked_at = time.time()
        deadline = time.monotonic()+0.3
        for directory, dirs, files in os.walk(root, followlinks=False):
            dirs.sort(reverse=True)  # os.walk already excludes symlinks during descent.
            for name in files:
                if not name.endswith('.jsonl'):
                    continue
                for identity in needed.intersection(SESSION_UUID.findall(name.lower())):
                    candidate = Path(directory)/name
                    try:
                        if identity not in paths or candidate.stat().st_mtime > paths[identity].stat().st_mtime:
                            paths[identity] = candidate
                    except OSError:
                        continue
            if time.monotonic() > deadline:
                break
    for item in codex_items:
        path = paths.get(item['sessionID'].lower())
        if path and isinstance(item.get('progress'), dict):
            lifecycle = []
            meta = {}
            tool, steps, tokens = activity_details(path, lifecycle, meta=meta)
            progress = item['progress']
            observed = progress.get('observedAt')
            if lifecycle and type(observed) in (float, int) and progress.get('phase') in (
                'processing', 'running_tool', 'compacting'
            ):
                kind, timestamp = lifecycle[-1]
                # An explicit root abort can leave tools without a return record. Keep the
                # completion grace period for ordinary results from a different clock.
                aborted = kind == 'turn_aborted' and timestamp > observed
                completed = (kind == 'task_complete' and timestamp > observed + 1.0
                             and all(step.get('returned', False) for step in steps))
                if (aborted or completed) and timestamp <= time.time() + 5:
                    progress.update(phase='finished', observedAt=timestamp, children=[])
                    item.update(title='Codex · ' + ('本轮已停止' if kind == 'turn_aborted' else '本轮回复结束'),
                                priority=50, expires=timestamp + 20)
            if tool:
                item['progress']['lastTool'] = tool
            if steps:
                item['progress']['recentTools'] = steps
            if tokens:
                item['progress']['tokenUsage'] = tokens
            if meta.get('turnStartedAt'):
                item['progress']['turnStartedAt'] = meta['turnStartedAt']
            if meta.get('statusText') and progress.get('phase') in ('processing', 'running_tool', 'compacting'):
                item['progress']['statusText'] = meta['statusText']
    if not needed:
        return  # The existing index already covers every requested session.
    temporary = cache.with_name(cache.name+'.'+uuid.uuid4().hex+'.tmp')
    try:
        cache.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w') as stream:
            json.dump(dict(checkedAt=checked_at, paths={identity:str(path) for identity,path in paths.items()}), stream)
        temporary.replace(cache)
    except OSError:
        temporary.unlink(missing_ok=True)


def _extract_markdown_title_and_step(path):
    """Extract first heading and active `[/]` step from a bounded Markdown file."""
    title = None
    active_step = None
    try:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_size > 131072:
            return None, None
        text = path.read_text(encoding='utf-8', errors='ignore')
    except OSError:
        return None, None
    for raw in text.splitlines()[:120]:
        line = raw.strip()
        if not line:
            continue
        if title is None and line.startswith('#'):
            candidate = line.lstrip('#').strip()
            if candidate and candidate.lower() not in ('task', 'tasks', 'checklist', 'plan'):
                title = candidate[:80]
        if active_step is None:
            m = re.match(r'^[-*]\s*\[/\]\s*(.+)$', line)
            if m:
                active_step = ' '.join(m.group(1).split())[:64]
        if title and active_step:
            break
    return title, active_step


def _clean_antigravity_user_text(body):
    if not isinstance(body, str):
        return ''
    text = body.strip()
    if text.startswith('<USER_REQUEST>'):
        text = text[len('<USER_REQUEST>'):]
        end = text.find('</USER_REQUEST>')
        if end != -1:
            text = text[:end]
        else:
            meta = text.find('<ADDITIONAL_METADATA>')
            if meta != -1:
                text = text[:meta]
    return ' '.join(text.split()).strip()


def _parse_iso_or_epoch(value):
    if isinstance(value, (int, float)) and value > 1_000_000_000:
        return float(value)
    if isinstance(value, str) and value.strip():
        try:
            dt = datetime.fromisoformat(value.strip().replace('Z', '+00:00'))
            if dt.tzinfo:
                return dt.timestamp()
        except (ValueError, OverflowError):
            pass
    return None


def _extract_antigravity_brain_info(brain_dir):
    """Read bounded title, live status step, active tool name and turn start from an Antigravity brain folder."""
    title = None
    status_text = None
    tool_name = None
    turn_started_at = None
    for meta_name in ('metadata.json', 'session.json', 'conversation.json'):
        meta_path = brain_dir / meta_name
        try:
            if meta_path.is_file() and not meta_path.is_symlink() and meta_path.stat().st_size <= 65536:
                data = _read_json(meta_path.read_text(encoding='utf-8', errors='ignore'))
                if isinstance(data, dict):
                    for key in ('title', 'sessionTitle', 'session_title', 'taskName', 'name', 'summary'):
                        val = data.get(key)
                        if isinstance(val, str) and val.strip():
                            title = ' '.join(val.split())[:80]
                            break
                    for key in ('currentStep', 'current_step', 'statusMessage'):
                        val = data.get(key)
                        if isinstance(val, str) and val.strip():
                            status_text = ' '.join(val.split())[:100]
                            break
                    for key in ('lastTool', 'last_tool'):
                        val = data.get(key)
                        if isinstance(val, str) and val.strip():
                            tool_name = ' '.join(val.split())[:60]
                            break
        except (OSError, ValueError, TypeError):
            continue
        if title and status_text and tool_name:
            break

    for md_name in ('task.md', 'implementation_plan.md', 'walkthrough.md'):
        md_path = brain_dir / md_name
        if md_path.is_file() and not md_path.is_symlink():
            md_title, md_step = _extract_markdown_title_and_step(md_path)
            if not title and md_title:
                title = md_title
            if not status_text and md_step:
                status_text = md_step
            if title and status_text:
                break

    transcript = brain_dir / '.system_generated' / 'logs' / 'transcript.jsonl'
    if transcript.is_file() and not transcript.is_symlink():
        try:
            size = transcript.stat().st_size
            if not title:
                with transcript.open('rb') as stream:
                    head_lines = stream.read(min(size, 65536)).splitlines()
                for raw in head_lines[:40]:
                    if b'USER_INPUT' not in raw:
                        continue
                    try:
                        row = _read_json(raw)
                    except (ValueError, UnicodeError):
                        continue
                    if isinstance(row, dict) and row.get('type') == 'USER_INPUT':
                        cleaned = _clean_antigravity_user_text(row.get('content', ''))
                        if cleaned:
                            title = cleaned[:48]
                            break
            with transcript.open('rb') as stream:
                stream.seek(max(0, size - 65536))
                tail_lines = stream.read(65536).splitlines()
            for raw in reversed(tail_lines):
                if not raw.strip():
                    continue
                try:
                    row = _read_json(raw)
                except (ValueError, UnicodeError):
                    continue
                if not isinstance(row, dict):
                    continue
                if row.get('type') == 'USER_INPUT':
                    if turn_started_at is None:
                        turn_started_at = _parse_iso_or_epoch(row.get('timestamp') or row.get('createdAt'))
                    # Stop walking back at the start of the current turn so previous turns never leak.
                    break
                tool_calls = row.get('tool_calls')
                if isinstance(tool_calls, list) and tool_calls:
                    last_tc = tool_calls[-1]
                    if isinstance(last_tc, dict):
                        fn = last_tc.get('function') if isinstance(last_tc.get('function'), dict) else last_tc
                        if not tool_name:
                            tname = fn.get('name') or last_tc.get('name') or last_tc.get('tool_name')
                            if isinstance(tname, str) and tname.strip():
                                tool_name = ' '.join(tname.split())[:60]
                        if not status_text:
                            args = fn.get('arguments')
                            if isinstance(args, str) and args.strip().startswith('{'):
                                try:
                                    args = _read_json(args)
                                except ValueError:
                                    args = None
                            if isinstance(args, dict):
                                for ek in ('TaskStatus', 'explanation', 'intent', 'Description', 'TaskName'):
                                    ev = args.get(ek)
                                    if isinstance(ev, str) and ev.strip():
                                        status_text = ' '.join(ev.split())[:100]
                                        break
                if not tool_name:
                    for tk in ('tool_name', 'toolName', 'tool'):
                        tv = row.get(tk)
                        if isinstance(tv, str) and tv.strip() and len(tv.strip()) <= 64:
                            cleaned = ' '.join(tv.split())
                            if cleaned.lower() not in ('assistant', 'user', 'system', 'model', 'text'):
                                tool_name = cleaned[:60]
                                break
                if not status_text:
                    for sk in ('statusText', 'status_text', 'currentStep', 'step', 'action'):
                        sv = row.get(sk)
                        if isinstance(sv, str) and sv.strip() and len(sv.strip()) <= 110:
                            cleaned = ' '.join(sv.split())
                            if cleaned.lower() not in ('assistant', 'user', 'system', 'model', 'text'):
                                status_text = cleaned[:100]
                                break
                if not status_text and row.get('type') in ('THINKING', 'REASONING', 'PLANNER_THOUGHT'):
                    heading = _extract_reasoning_heading(row.get('content') or row.get('text'))
                    if heading:
                        status_text = heading
        except OSError:
            pass
    return title, status_text, tool_name, turn_started_at


def _recent_antigravity_dirs(valid_roots):
    now = time.time()
    recent_dirs = []
    for brain_root in valid_roots:
        try:
            for child in brain_root.iterdir():
                try:
                    st = child.lstat()
                    if stat.S_ISDIR(st.st_mode):
                        latest_mtime = st.st_mtime
                        for probe in (child / 'task.md', child / '.system_generated' / 'logs' / 'transcript.jsonl'):
                            try:
                                latest_mtime = max(latest_mtime, probe.stat().st_mtime)
                            except OSError:
                                continue
                        if now - latest_mtime <= 3600:
                            recent_dirs.append((latest_mtime, child))
                except OSError:
                    continue
        except OSError:
            continue
    recent_dirs.sort(key=lambda row: row[0], reverse=True)
    return (directory for _, directory in recent_dirs)


def enrich_antigravity_sessions(items, home):
    """Fill missing Antigravity sessionTitle, live statusText, active tool and turn start from brain dirs."""
    agy_items = [item for item in items if item.get('source') == 'antigravity']
    if not agy_items:
        return
    brain_roots = [
        Path(home) / '.gemini' / 'antigravity' / 'brain',
        Path(home) / '.gemini' / 'antigravity-cli' / 'brain',
    ]
    valid_roots = [r for r in brain_roots if not r.is_symlink() and r.is_dir()]
    if not valid_roots:
        return
    recent_dirs = None
    used_dirs = set()

    for item in agy_items:
        conv_id = item.get('conversationID')
        target_dir = None
        if isinstance(conv_id, str) and conv_id not in ('', '.', '..') and Path(conv_id).name == conv_id:
            for brain_root in valid_roots:
                exact = brain_root / conv_id.lower()
                if exact.is_dir() and not exact.is_symlink():
                    target_dir = exact
                    break
        if target_dir is None:
            if recent_dirs is None:
                recent_dirs = _recent_antigravity_dirs(valid_roots)
            target_dir = next((candidate for candidate in recent_dirs if candidate not in used_dirs), None)
        if target_dir is None:
            continue
        used_dirs.add(target_dir)
        title, status_text, tool_name, turn_started_at = _extract_antigravity_brain_info(target_dir)
        if title and not item.get('sessionTitle'):
            item['sessionTitle'] = title
        if isinstance(item.get('progress'), dict):
            progress = item['progress']
            if tool_name and not progress.get('lastTool'):
                progress['lastTool'] = tool_name
            if status_text and progress.get('phase') in ('processing', 'running_tool', 'compacting'):
                progress['statusText'] = status_text
            if turn_started_at and not progress.get('turnStartedAt'):
                progress['turnStartedAt'] = turn_started_at
            generic_details = {'project', '本地会话', '最近会话', ''}
            if status_text and str(item.get('detail') or '').strip().lower() in generic_details:
                item['detail'] = status_text


def _format_todo_progress(rows, *, text_keys=('activeForm', 'step', 'content')):
    if not isinstance(rows, list) or not rows:
        return None
    total = 0
    done = 0
    active_text = None
    fallback_text = None
    for entry in rows[:32]:
        if not isinstance(entry, dict):
            continue
        status = str(entry.get('status') or '').strip().lower()
        total += 1
        if status == 'completed':
            done += 1
            continue
        label = None
        for key in text_keys:
            val = entry.get(key)
            if isinstance(val, str) and val.strip():
                label = ' '.join(val.split())[:72]
                break
        if status == 'in_progress' and label and active_text is None:
            active_text = label
        elif label and fallback_text is None:
            fallback_text = label
    if total <= 0:
        return None
    headline = active_text or fallback_text
    if headline:
        return f'{done}/{total} · {headline}'[:96]
    return f'{done}/{total} 已完成'


def _extract_plan_progress(raw_args):
    if isinstance(raw_args, str) and len(raw_args) <= 32768:
        try:
            parsed = _read_json(raw_args)
        except ValueError:
            return None
    elif isinstance(raw_args, dict):
        parsed = raw_args
    else:
        return None
    if not isinstance(parsed, dict):
        return None
    return _format_todo_progress(parsed.get('plan'), text_keys=('step', 'content'))


def _claude_session_details(path, tail_bytes=131072):
    steps = {}
    latest_tool = None
    todo_status = None
    input_tokens = 0
    output_tokens = 0
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                return None, [], None, None
            offset = max(0, info.st_size - tail_bytes)
            stream.seek(offset)
            lines = stream.read(tail_bytes).splitlines()
            if offset and lines:
                lines = lines[1:]
            for line in lines:
                if not any(m in line for m in (b'"tool_use"', b'"tool_result"', b'"usage"')):
                    continue
                try:
                    row = _read_json(line)
                except (ValueError, UnicodeError):
                    continue
                if not isinstance(row, dict):
                    continue
                msg = row.get('message')
                if not isinstance(msg, dict):
                    continue
                usage = msg.get('usage')
                if isinstance(usage, dict):
                    inp = usage.get('input_tokens')
                    out = usage.get('output_tokens')
                    if type(inp) is int and 0 <= inp <= 10_000_000_000:
                        input_tokens += inp
                    if type(out) is int and 0 <= out <= 10_000_000_000:
                        output_tokens += out
                content = msg.get('content')
                if not isinstance(content, list):
                    continue
                timestamp = row.get('timestamp')
                started_at = None
                if isinstance(timestamp, str):
                    try:
                        dt = datetime.fromisoformat(timestamp.replace('Z', '+00:00'))
                        if dt.tzinfo:
                            started_at = dt.timestamp()
                    except (ValueError, OverflowError):
                        pass
                for block in content[:24]:
                    if not isinstance(block, dict):
                        continue
                    btype = block.get('type')
                    if btype == 'tool_use':
                        name = block.get('name')
                        tid = block.get('id')
                        if isinstance(name, str) and re.fullmatch(r'[A-Za-z0-9_.:-]{1,96}', name):
                            latest_tool = name
                            if name == 'TodoWrite' and isinstance(block.get('input'), dict):
                                label = _format_todo_progress(block['input'].get('todos'))
                                if label:
                                    todo_status = label
                            if isinstance(tid, str) and 0 < len(tid) <= 150:
                                step = dict(id=hashlib.sha256(tid.encode()).hexdigest()[:16],
                                            tool=name, returned=False)
                                if started_at is not None:
                                    step['startedAt'] = started_at
                                steps[tid] = step
                    elif btype == 'tool_result':
                        tid = block.get('tool_use_id')
                        if isinstance(tid, str) and tid in steps:
                            steps[tid]['returned'] = True
    except OSError:
        return None, [], None, None
    total = input_tokens + output_tokens
    tokens = dict(total=total, input=input_tokens, output=output_tokens) if total > 0 else None
    return latest_tool, list(steps.values())[-6:], tokens, todo_status


def enrich_claude_progress(items, projects_root):
    """Enrich Claude Code items with bounded tool-step timeline and TodoWrite progress."""
    root = Path(projects_root)
    if root.is_symlink() or not root.is_dir():
        return
    claude_items = [
        item for item in items
        if str(item.get('source') or '').lower() == 'claude'
        and isinstance(item.get('conversationID'), str) and item['conversationID']
    ]
    if not claude_items:
        return
    needed = {item['conversationID'].lower() for item in claude_items}
    found = {}
    deadline = time.monotonic() + 0.15
    try:
        for project_dir in root.iterdir():
            if time.monotonic() > deadline or len(found) == len(needed):
                break
            if project_dir.is_symlink() or not project_dir.is_dir():
                continue
            for cid in needed - found.keys():
                candidate = project_dir / f'{cid}.jsonl'
                try:
                    st = candidate.lstat()
                    if stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid():
                        found[cid] = candidate
                except OSError:
                    continue
    except OSError:
        return
    for item in claude_items:
        path = found.get(item['conversationID'].lower())
        if not path or not isinstance(item.get('progress'), dict):
            continue
        tool, steps, tokens, todo_status = _claude_session_details(path)
        progress = item['progress']
        if tool and not progress.get('lastTool'):
            progress['lastTool'] = tool
        if steps:
            progress['recentTools'] = steps
        if tokens and not progress.get('tokenUsage'):
            progress['tokenUsage'] = tokens
        if todo_status and progress.get('phase') in ('processing', 'running_tool', 'compacting'):
            progress['statusText'] = todo_status

