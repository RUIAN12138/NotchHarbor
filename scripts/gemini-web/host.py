#!/usr/bin/python3
"""Accept only aggregate quota fields from the registered local extension."""
import json
import math
import os
from pathlib import Path
import struct
import sys
import tempfile
import time
from datetime import datetime


def store(message, path):
    if message.get('mode') == 'cli':
        path.unlink(missing_ok=True)
        return
    windows = message.get('windows')
    if message.get('mode') != 'web' or not isinstance(windows, list) or len(windows) > 2:
        raise ValueError()
    entry = dict(id='gemini', windows=[], updatedAt=time.time())
    for w in windows:
        minutes, used = w['windowMinutes'], w['usedPercent']
        if minutes not in (300, 10080) or type(used) not in (float, int) or not 0 <= used <= 100:
            raise ValueError()
        item = dict(windowMinutes=minutes, usedPercent=used,
                    label='Gemini 网页 · ' + ('5 小时' if minutes == 300 else '每周'))
        if isinstance(w.get('resetsAt'), str):
            try:
                date = datetime.fromisoformat(w['resetsAt'].replace('Z', '+00:00'))
                if date.tzinfo and math.isfinite(date.timestamp()):
                    item['resetsAt'] = date.timestamp()
            except (ValueError, OverflowError):
                pass
        entry['windows'].append(item)
    if message.get('pro') is True:
        entry['planName'] = 'Pro'
    path.parent.mkdir(mode=0o700, exist_ok=True, parents=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False, mode='w') as f:
        json.dump(entry, f)
    os.replace(f.name, path)


if __name__ == '__main__':
    try:
        length, = struct.unpack('=I', sys.stdin.buffer.read(4))
        if not 0 < length <= 4096:
            raise ValueError()
        store(json.loads(sys.stdin.buffer.read(length)), Path.home()/'.multiagent-notch/gemini-web.json')
        result = b'{"ok":true}'
    except (ValueError, OSError, TypeError, KeyError, AttributeError, struct.error):
        result = b'{"ok":false}'
    sys.stdout.buffer.write(struct.pack('=I', len(result)) + result)
