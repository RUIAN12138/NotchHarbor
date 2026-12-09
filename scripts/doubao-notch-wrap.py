#!/usr/bin/env python3
"""Transparent PTY wrapper for Doubao CLI that publishes live TUI step text to NotchHarbor.

Usage:
  alias doubao='python3 /Users/apple/project/NotchHarbor/scripts/doubao-notch-wrap.py'
"""
from __future__ import annotations

import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import struct
import sys
import termios
import time
import tty


ANSI_ESCAPE_RE = re.compile(
    r'\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-9;?]*[ -/]*[@-~]|[@-Z\\-_])'
)
STEP_LINE_RE = re.compile(r'^\s*[>›❯•]\s*(.+?)\s*$')
RUNNING_HINT_RE = re.compile(
    r'(?:Running tool|Thinking|Waiting|正在执行|正在调用|运行中|esc to interrupt)',
    re.IGNORECASE,
)
DONE_SUFFIX_RE = re.compile(r'\s*[·•]\s*(Done|Completed|Finished|已完成)\s*$', re.IGNORECASE)
RUNNING_SUFFIX_RE = re.compile(r'\s*[·•]\s*(Running|In Progress|执行中|运行中)\s*$', re.IGNORECASE)

STATE_DIR = Path.home() / '.multiagent-notch' / 'session-state'
DOUBAO_LOGIN_DIR = Path.home() / 'Library' / 'Application Support' / 'doubao_cli' / 'doubao-cli-pc-login'


def find_real_doubao() -> str:
    explicit = os.environ.get('NOTCH_HARBOR_DOUBAO_BIN')
    if explicit and os.path.isfile(explicit) and os.access(explicit, os.X_OK):
        return explicit
    self_path = Path(__file__).resolve()
    for directory in os.environ.get('PATH', '').split(os.pathsep):
        if not directory:
            continue
        candidate = Path(directory) / 'doubao'
        try:
            if candidate.is_file() and os.access(candidate, os.X_OK) and candidate.resolve() != self_path:
                return str(candidate)
        except OSError:
            continue
    found = shutil.which('doubao')
    if found and Path(found).resolve() != self_path:
        return found
    sys.stderr.write('doubao-notch-wrap: could not find real `doubao` binary in PATH\n')
    sys.exit(127)


def lookup_conversation_id(cache: list[tuple[float, str | None]]) -> str | None:
    env_id = os.environ.get('MCP_VM_CONVERSATION_ID', '').strip()
    if env_id.isascii() and env_id.isdecimal() and 0 < len(env_id) <= 20:
        return env_id
    now = time.monotonic()
    if cache and now - cache[0][0] < 3.0:
        return cache[0][1]
    best_id: str | None = None
    best_ts = -1.0
    try:
        if DOUBAO_LOGIN_DIR.is_dir():
            for db_file in DOUBAO_LOGIN_DIR.glob('*/db_storage.json'):
                try:
                    raw = json.loads(db_file.read_text(encoding='utf-8', errors='ignore'))
                except (OSError, ValueError):
                    continue
                queue = raw.get('agent:multi_env:queue:v2')
                if isinstance(queue, str):
                    try:
                        queue = json.loads(queue)
                    except ValueError:
                        queue = None
                rows = queue if isinstance(queue, list) else (list(queue.values()) if isinstance(queue, dict) else [])
                for row in rows:
                    if not isinstance(row, dict):
                        continue
                    cid = str(row.get('conversationId') or row.get('conversation_id') or '').strip()
                    if not (cid.isascii() and cid.isdecimal() and 0 < len(cid) <= 20):
                        continue
                    ts = float(row.get('updatedAt') or row.get('updated_at') or 0)
                    if ts >= best_ts:
                        best_ts = ts
                        best_id = cid
    except OSError:
        pass
    cache[:] = [(now, best_id)]
    return best_id


def clean_step_candidate(line: str) -> tuple[str | None, str | None]:
    stripped = ANSI_ESCAPE_RE.sub('', line).replace('\r', '').strip()
    if not stripped or len(stripped) < 2:
        return None, None
    match = STEP_LINE_RE.match(stripped)
    if not match:
        if RUNNING_HINT_RE.search(stripped):
            return None, 'running_tool'
        return None, None
    body = ' '.join(match.group(1).split())
    if not body or body.startswith('/') or body.startswith('$') or len(body) > 96:
        return None, None
    # Skip prompt chrome or pure punctuation lines.
    if not any(ch.isalnum() or '\u4e00' <= ch <= '\u9fff' for ch in body):
        return None, None
    status = 'running_tool'
    if RUNNING_SUFFIX_RE.search(body):
        body = RUNNING_SUFFIX_RE.sub('', body).strip()
        status = 'running_tool'
    elif DONE_SUFFIX_RE.search(body):
        body = DONE_SUFFIX_RE.sub('', body).strip()
        status = 'processing'
    if not body:
        return None, None
    return body[:80], status


def write_state(
    state_file: Path,
    child_pid: int,
    cwd: str,
    session_id: str,
    status: str,
    step_text: str | None,
    event: str = 'UserPromptSubmit',
) -> None:
    payload: dict[str, object] = {
        'source': 'doubao',
        'session_id': session_id,
        'pid': child_pid,
        'cwd': cwd,
        'status': status,
        'event': event,
        'observed_at': time.time(),
    }
    if step_text:
        payload['status_text'] = step_text
        payload['current_step'] = step_text
    tmp = state_file.with_suffix(f'.{os.getpid()}.tmp')
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding='utf-8')
        tmp.replace(state_file)
    except OSError:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass


def copy_winsize(src_fd: int, dst_fd: int) -> None:
    try:
        packed = fcntl.ioctl(src_fd, termios.TIOCGWINSZ, b'\x00' * 8)
        fcntl.ioctl(dst_fd, termios.TIOCSWINSZ, packed)
    except OSError:
        pass


def main() -> int:
    real_bin = find_real_doubao()
    args = [real_bin, *sys.argv[1:]]

    # Non-interactive invocations bypass the PTY completely.
    if not (sys.stdin.isatty() and sys.stdout.isatty()):
        os.execv(real_bin, args)

    stdin_fd = sys.stdin.fileno()
    stdout_fd = sys.stdout.fileno()
    cwd = os.getcwd()

    child_pid, master_fd = pty.fork()
    if child_pid == 0:
        os.execv(real_bin, args)

    copy_winsize(stdin_fd, master_fd)
    old_tty = termios.tcgetattr(stdin_fd)
    state_file = STATE_DIR / f'doubao-pty-{child_pid}.json'
    conv_cache: list[tuple[float, str | None]] = []
    latest_step: str | None = None
    latest_status = 'processing'
    last_emit = 0.0
    pending_buf = ''

    def handle_winch(_signum: int, _frame: object) -> None:
        copy_winsize(stdin_fd, master_fd)
        try:
            os.kill(child_pid, signal.SIGWINCH)
        except OSError:
            pass

    prev_winch = signal.signal(signal.SIGWINCH, handle_winch)

    try:
        tty.setraw(stdin_fd)
        while True:
            try:
                rlist, _, _ = select.select([stdin_fd, master_fd], [], [], 0.5)
            except InterruptedError:
                continue

            if stdin_fd in rlist:
                try:
                    data = os.read(stdin_fd, 4096)
                except OSError:
                    data = b''
                if not data:
                    break
                os.write(master_fd, data)

            if master_fd in rlist:
                try:
                    data = os.read(master_fd, 8192)
                except OSError as exc:
                    if exc.errno == errno.EIO:
                        break
                    raise
                if not data:
                    break
                os.write(stdout_fd, data)

                chunk = data.decode('utf-8', errors='ignore')
                pending_buf = (pending_buf + chunk)[-8192:]
                lines = re.split(r'[\n\r]+', pending_buf)
                pending_buf = lines[-1]
                changed = False
                for raw_line in lines[:-1]:
                    step, st = clean_step_candidate(raw_line)
                    if step:
                        if step != latest_step or st != latest_status:
                            latest_step = step
                            latest_status = st or 'running_tool'
                            changed = True
                    elif st and latest_step:
                        if st != latest_status:
                            latest_status = st
                            changed = True
                now_mono = time.monotonic()
                if latest_step and (changed or now_mono - last_emit >= 2.0):
                    sid = lookup_conversation_id(conv_cache) or f'pty-{child_pid}'
                    write_state(state_file, child_pid, cwd, sid, latest_status, latest_step)
                    last_emit = now_mono
    finally:
        signal.signal(signal.SIGWINCH, prev_winch)
        try:
            termios.tcsetattr(stdin_fd, termios.TCSADRAIN, old_tty)
        except OSError:
            pass
        try:
            os.close(master_fd)
        except OSError:
            pass
        try:
            state_file.unlink(missing_ok=True)
        except OSError:
            pass

    _, wait_status = os.waitpid(child_pid, 0)
    if os.WIFEXITED(wait_status):
        return os.WEXITSTATUS(wait_status)
    if os.WIFSIGNALED(wait_status):
        return 128 + os.WTERMSIG(wait_status)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
