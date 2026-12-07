"""Agent Notch's bounded local token_count.rate_limits reader, adapted for the
existing read-only bridge. Apache-2.0 source: Services/Usage/UsageLimitMonitor.swift.
No credential files, network requests, prompts or transcript content are emitted.
"""
import base64
from datetime import datetime, timedelta
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import time
import uuid

USAGE_CACHE_SECONDS = 6
HISTORY_CACHE_SECONDS = 20
CLI_POLL_CACHE_SECONDS = 75
CLI_POLL_FAILURE_SECONDS = 900
# Limit only the spawned usage query. A failed authentication must not launch
# a browser, ask another app to open a URL, or send an Apple event.
AGY_NO_BROWSER_PROFILE = r'''(version 1)
(allow default)
(deny process-exec (literal "/usr/bin/open"))
(deny process-exec (literal "/usr/bin/osascript"))
(deny process-exec (subpath "/Applications"))
(deny process-exec (subpath "/System/Applications"))
(deny process-exec (regex #".*[.]app/Contents/MacOS/.*"))
(deny mach-lookup (global-name "com.apple.coreservices.launchservicesd"))
(deny appleevent-send)
'''
WIDGET_SNAPSHOT = Path('Library/Group Containers/Y5PE65HELJ.com.steipete.codexbar/widget-snapshot.json')


def number(value):
    if type(value) not in (int, float):
        return None
    try:
        return value if math.isfinite(value) else None
    except OverflowError:
        return None


def window(value):
    if not isinstance(value, dict):
        return None
    used, minutes, reset = (number(value.get(key)) for key in ('used_percent', 'window_minutes', 'resets_at'))
    if used is None or minutes is None or reset is None or not 0 <= used <= 100 or not 1 <= minutes <= 527040 or reset <= 0:
        return None
    return dict(usedPercent=used, windowMinutes=int(minutes), resetsAt=reset)


def read_snapshot(path, now):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                return None
            offset = max(0, info.st_size - 1048576)
            stream.seek(offset)
            lines = stream.read(1048576).splitlines()
            if offset and lines:
                lines.pop(0)
            for line in reversed(lines):
                if b'"rate_limits"' not in line:
                    continue
                try:
                    record = json.loads(line)
                    payload = record.get('payload', {})
                    if payload.get('type') != 'token_count':
                        continue
                    limits = payload.get('rate_limits')
                    if not isinstance(limits, dict):
                        continue
                    primary, secondary = window(limits.get('primary')), window(limits.get('secondary'))
                    if primary is None and secondary is None:
                        continue
                    timestamp = record.get('timestamp')
                    updated = datetime.fromisoformat(timestamp.replace('Z', '+00:00')).timestamp() if isinstance(timestamp, str) else info.st_mtime
                    if not now - 86400 <= updated <= now + 5:
                        continue
                    plan = limits.get('plan_type')
                    plan = plan[:32] if isinstance(plan, str) and all(c.isalnum() or c in '_- ' for c in plan) else None
                    return dict(planType=plan, primary=primary, secondary=secondary, updatedAt=updated)
                except (ValueError, TypeError, AttributeError, OverflowError):
                    continue
    except OSError:
        pass
    return None


def validate_cached(value, now):
    if not isinstance(value, dict):
        return None
    updated = number(value.get('updatedAt'))
    if updated is None or not now - 86400 <= updated <= now + 5:
        return None
    result = dict(updatedAt=updated)
    for key in ('primary', 'secondary'):
        raw = value.get(key)
        result[key] = window(dict(used_percent=raw.get('usedPercent'), window_minutes=raw.get('windowMinutes'),
                                  resets_at=raw.get('resetsAt'))) if isinstance(raw, dict) else None
    if result['primary'] is None and result['secondary'] is None:
        return None
    plan = value.get('planType')
    result['planType'] = plan[:32] if isinstance(plan, str) and all(c.isalnum() or c in '_- ' for c in plan) else None
    return result


def collect_usage(root, now, cache=None):
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        return None
    if cache is not None:
        try:
            if not cache.is_symlink() and cache.stat().st_uid == os.getuid() and cache.stat().st_size < 16384:
                stored = json.loads(cache.read_text())
                if not isinstance(stored, dict):
                    stored = {}
                stamp = number(stored.get('checkedAt'))
                if stamp is not None and 0 <= now - stamp < USAGE_CACHE_SECONDS:
                    return validate_cached(stored.get('snapshot'), now)
        except (OSError, ValueError, TypeError):
            pass
    candidates = []
    deadline = time.monotonic() + 0.3
    for directory, dirs, files in os.walk(root, followlinks=False):
        dirs[:] = sorted((d for d in dirs if not d.startswith('.') and not (Path(directory) / d).is_symlink()), reverse=True)
        for name in files:
            if not name.endswith('.jsonl'):
                continue
            path = Path(directory) / name
            try:
                info = path.lstat()
                if stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid():
                    candidates.append((info.st_mtime, path))
            except OSError:
                pass
        if time.monotonic() > deadline or len(candidates) >= 4096:
            break
    snapshot = None
    for _, path in sorted(candidates, reverse=True)[:8]:
        candidate = read_snapshot(path, now)
        if candidate is not None and (snapshot is None or candidate['updatedAt'] > snapshot['updatedAt']):
            snapshot = candidate
    if cache is not None:
        temporary = cache.with_name(cache.name + '.' + uuid.uuid4().hex + '.tmp')
        try:
            cache.parent.mkdir(parents=True, exist_ok=True)
            fd = os.open(temporary, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, 'w') as stream:
                json.dump(dict(checkedAt=now, snapshot=snapshot), stream)
            temporary.replace(cache)
        except OSError:
            temporary.unlink(missing_ok=True)
    return snapshot


def snapshot_time(value):
    if not isinstance(value, str):
        return None
    try:
        date = datetime.fromisoformat(value.replace('Z', '+00:00'))
        return date.timestamp() if date.tzinfo is not None else None
    except (ValueError, OverflowError, OSError):
        return None


def clean_label(value, limit):
    if isinstance(value, str):
        return ''.join(c for c in value if c.isprintable()).strip()[:limit] or None
    return None


def widget_window(raw, now, label=None):
    if not isinstance(raw, dict):
        return None
    used = number(raw.get('usedPercent'))
    minutes = number(raw.get('windowMinutes'))
    reset = snapshot_time(raw.get('resetsAt'))
    if used is None:
        return None
    # CodexBar uses 1970-01-01T00:00:00Z (epoch <= 86400) when a rolling quota pool is untouched (0% used).
    valid_reset = reset if reset is not None and 86400 < reset < now + 366 * 86400 else None
    return dict(usedPercent=max(0, min(100, used)),
                windowMinutes=int(minutes) if minutes is not None and 1 <= minutes <= 527040 else None,
                resetsAt=valid_reset,
                label=clean_label(label, 48))


def widget_provider(entry, now):
    if not isinstance(entry, dict) or entry.get('error'):
        return None
    provider = entry.get('provider')
    usage_body = entry.get('usage') if isinstance(entry.get('usage'), dict) else entry
    stamp = snapshot_time(usage_body.get('updatedAt') or entry.get('updatedAt'))
    if not isinstance(provider, str) or not 1 <= len(provider) <= 64 or not all(
        c in 'abcdefghijklmnopqrstuvwxyz0123456789-' for c in provider
    ) or stamp is None or stamp > now + 5:
        return None
    rate_labels = entry.get('rateWindowLabels') if isinstance(entry.get('rateWindowLabels'), dict) else {}
    extra_rows = (usage_body.get('extraRateWindows')
                  if isinstance(usage_body.get('extraRateWindows'), list)
                  else entry.get('extraRateWindows'))
    slot_map = {}
    windows = []
    if isinstance(extra_rows, list) and extra_rows:
        for row in extra_rows[:8]:
            if not isinstance(row, dict):
                continue
            parsed = widget_window(row.get('window'), now, row.get('title'))
            if parsed is not None:
                windows.append(parsed)
    if not windows:
        for key in ('primary', 'secondary', 'tertiary'):
            w = widget_window(usage_body.get(key), now, rate_labels.get(key))
            if w is not None:
                slot_map[key] = w
                windows.append(w)
    rows = usage_body.get('usageRows') if isinstance(usage_body.get('usageRows'), list) else entry.get('usageRows')
    if isinstance(rows, list):
        for row in rows[:8]:
            if not isinstance(row, dict):
                continue
            row_id = row.get('id')
            row_label = row.get('title')
            parsed = widget_window(row.get('window'), now, row_label)
            if parsed is None:
                percent_left = number(row.get('percentLeft'))
                label = clean_label(row_label, 48)
                if percent_left is not None and 0 <= percent_left <= 100 and label:
                    parsed = widget_window({'usedPercent': 100 - percent_left}, now, label)
            if parsed is None:
                continue
            if isinstance(row_id, str) and row_id in slot_map:
                target_slot = slot_map[row_id]
                if target_slot['label'] is None and parsed['label'] is not None:
                    target_slot['label'] = parsed['label']
                continue
            # Upgrade an unlabeled primary/secondary slot when a named row matches its metrics,
            # so Gemini vs Claude/GPT model pool labels from Antigravity/CodexBar survive intact.
            upgraded = False
            for old in windows:
                same_full = all(old[k] == parsed[k] for k in ('usedPercent', 'windowMinutes', 'resetsAt'))
                same_pct_only = (parsed['windowMinutes'] is None and parsed['resetsAt'] is None
                                 and abs(old['usedPercent'] - parsed['usedPercent']) < 0.01)
                if (same_full or same_pct_only) and old['label'] is None and parsed['label'] is not None:
                    old['label'] = parsed['label']
                    upgraded = True
                    break
                if same_full and (old['label'] == parsed['label'] or parsed['label'] is None):
                    upgraded = True
                    break
            if not upgraded:
                windows.append(parsed)
    result = dict(id=provider, updatedAt=stamp, windows=windows[:8])
    billing = entry.get('providerCost') or usage_body.get('providerCost')
    if isinstance(billing, dict):
        billed_at = snapshot_time(billing.get('updatedAt'))
        currency = billing.get('currencyCode')
        if billed_at is not None and now - 86400 <= billed_at <= now + 5 and isinstance(currency, str) and (
            1 <= len(currency) <= 12 and currency.isascii() and currency.isalpha()
        ):
            amounts = {key: number(billing.get(key)) for key in ('used', 'limit', 'balance')}
            balance_at = snapshot_time(billing.get('balanceUpdatedAt'))
            if balance_at is not None and not now - 86400 <= balance_at <= now + 5:
                amounts['balance'] = None
            if any(value is not None and abs(value) <= 1e12 for value in amounts.values()):
                result['billing'] = dict(currencyCode=currency, **{
                    key: value for key, value in amounts.items() if value is not None and abs(value) <= 1e12
                })
    if provider == 'deepseek':
        # CodexBar represents this balance in the primary reset description.
        # Its 0/100 percentage is a synthetic availability flag, not quota.
        primary = usage_body.get('primary')
        description = primary.get('resetDescription') if isinstance(primary, dict) else None
        match = re.match(r'^\s*([¥￥$])\s*([0-9]+(?:\.[0-9]+)?)', description) if isinstance(description, str) else None
        if match:
            amount = float(match.group(2))
            if amount <= 1e12:
                result['billing'] = dict(currencyCode='CNY' if match.group(1) in '¥￥' else 'USD',
                                         balance=amount)
        result['windows'] = []
    token_usage = entry.get('tokenUsage') if isinstance(entry.get('tokenUsage'), dict) else usage_body.get('tokenUsage')
    if isinstance(token_usage, dict):
        counted_at = snapshot_time(token_usage.get('updatedAt'))
        if counted_at is not None and now - 30 * 86400 <= counted_at <= now + 5:
            tokens = token_usage.get('last30DaysTokens')
            if type(tokens) is int and 0 <= tokens <= 10**14:
                result['localTokens30Days'] = tokens
            cost_30d = number(token_usage.get('last30DaysCostUSD'))
            if cost_30d is not None and 0 <= cost_30d <= 1e9:
                result['cost30DaysUSD'] = round(float(cost_30d), 4)
            if now - 86400 <= counted_at <= now + 5:
                session_tokens = token_usage.get('sessionTokens')
                if type(session_tokens) is int and 0 < session_tokens <= 10**14:
                    result['tokens1Day'] = session_tokens
                session_cost = number(token_usage.get('sessionCostUSD'))
                if session_cost is not None and 0 < session_cost <= 1e9:
                    result['cost1DayUSD'] = round(float(session_cost), 4)
    credits = number(entry.get('creditsRemaining'))
    if credits is None and isinstance(usage_body, dict):
        credits = number(usage_body.get('creditsRemaining'))
    if credits is not None and 0 <= credits <= 1e12:
        result['creditsRemaining'] = round(float(credits), 2)
    for rc_key in ('resetCount', 'resetsCount', 'availableResets', 'resetCredits'):
        rc = number(entry.get(rc_key))
        if rc is None and isinstance(usage_body, dict):
            rc = number(usage_body.get(rc_key))
        if rc is not None and 0 <= rc <= 1_000_000:
            result['resetCount'] = int(round(rc))
            result['_explicitResetCount'] = True
            break
    plan_keys = (
        'planName', 'planType', 'plan', 'accountPlan', 'subscriptionType',
        'subscriptionTier', 'rateLimitTier', 'tierName', 'userTier', 'tier',
        'membership', 'loginMethod', 'accountOrganization', 'subtitle', 'badge',
    )
    nested_keys = ('identity', 'account', 'accountInfo', 'subscription', 'planInfo', 'planStatus', 'userInfo', 'metadata')
    plan_candidates = [entry.get(k) for k in plan_keys]
    if isinstance(usage_body, dict):
        plan_candidates.extend(usage_body.get(k) for k in plan_keys)
        for nested_key in nested_keys:
            nested = usage_body.get(nested_key)
            if isinstance(nested, dict):
                plan_candidates.extend(nested.get(k) for k in plan_keys)
    for nested_key in nested_keys:
        nested = entry.get(nested_key)
        if isinstance(nested, dict):
            plan_candidates.extend(nested.get(k) for k in plan_keys)
    plan_name = next((p for raw in plan_candidates if (p := _normalize_plan_name(raw)) is not None), None)
    if plan_name is not None:
        result['planName'] = plan_name
    daily_raw = entry.get('dailyUsage') if isinstance(entry.get('dailyUsage'), list) else (
        usage_body.get('dailyUsage') if isinstance(usage_body, dict) else None
    )
    daily = _parse_daily_usage(daily_raw)
    if daily:
        result['dailyActivity'] = daily
        today_key = datetime.fromtimestamp(now).astimezone().strftime('%Y-%m-%d')
        for point in reversed(daily):
            if point['dayKey'] == today_key:
                if point['tokens'] > 0 and 'tokens1Day' not in result:
                    result['tokens1Day'] = point['tokens']
                if point.get('costUSD') and 'cost1DayUSD' not in result:
                    result['cost1DayUSD'] = point['costUSD']
                break
    return result if windows or 'billing' in result or 'localTokens30Days' in result or 'dailyActivity' in result else None


_SAFE_PLAN_WORDS = {
    'free': 'Free',
    'free tier': 'Free',
    'legacy tier': 'Free',
    'go': 'Go',
    'hobby': 'Hobby',
    'standard': 'Standard',
    'standard tier': 'Standard',
    'individual': 'Individual',
    'plus': 'Plus',
    'advanced': 'AI Pro',
    'gemini advanced': 'AI Pro',
    'gemini pro': 'AI Pro',
    'google one ai pro': 'AI Pro',
    'google ai pro': 'AI Pro',
    'ai pro': 'AI Pro',
    'g1 pro tier': 'AI Pro',
    'g1 pro': 'AI Pro',
    'pro tier': 'AI Pro',
    'pro': 'Pro',
    'pro 5x': 'Pro 5x',
    'pro 20x': 'Pro 20x',
    'max': 'Max',
    'max 5x': 'Max 5x',
    'max 20x': 'Max 20x',
    'team': 'Team',
    'workspace': 'Workspace',
    'code assist': 'Code Assist',
    'business': 'Business',
    'enterprise': 'Enterprise',
    'google one ai ultra': 'AI Ultra',
    'google ai ultra': 'AI Ultra',
    'ai ultra': 'AI Ultra',
    'g1 ultra tier': 'AI Ultra',
    'g1 ultra': 'AI Ultra',
    'ultra tier': 'AI Ultra',
    'ultra': 'Ultra',
    'api': 'API',
    'edu': 'Edu',
}


def _normalize_plan_name(raw):
    if not isinstance(raw, str):
        return None
    cleaned = ' '.join(re.sub(r'[_/()\-]+', ' ', raw).split()).strip().lower()
    if not cleaned or len(cleaned) > 120:
        return None
    if cleaned in _SAFE_PLAN_WORDS:
        return _SAFE_PLAN_WORDS[cleaned]
    for key in (
        'google one ai ultra', 'google ai ultra', 'g1 ultra tier', 'g1 ultra', 'ultra tier', 'ai ultra',
        'google one ai pro', 'google ai pro', 'g1 pro tier', 'g1 pro', 'pro tier', 'gemini advanced', 'gemini pro', 'ai pro',
        'code assist', 'workspace',
        'max 20x', 'max 5x', 'pro 20x', 'pro 5x',
        'enterprise', 'business', 'advanced', 'standard tier', 'standard', 'individual',
        'ultra', 'plus', 'team', 'max', 'pro', 'edu', 'hobby', 'free tier', 'legacy tier', 'free', 'go', 'api',
    ):
        if re.search(rf'\b{re.escape(key)}\b', cleaned):
            return _SAFE_PLAN_WORDS[key]
    return None


def _parse_daily_usage(rows):
    if not isinstance(rows, list):
        return []
    merged = {}
    for item in rows[:400]:
        if not isinstance(item, dict):
            continue
        day = item.get('dayKey') or item.get('date')
        if not isinstance(day, str) or not re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
            continue
        raw_tokens = item.get('totalTokens') if 'totalTokens' in item else item.get('tokens', 0)
        tokens = int(raw_tokens) if type(raw_tokens) in (int, float) and math.isfinite(raw_tokens) and 0 <= raw_tokens <= 10**14 else 0
        cost = number(item.get('costUSD'))
        valid_cost = round(float(cost), 4) if cost is not None and 0 <= cost <= 1e9 else None
        if tokens <= 0 and (valid_cost is None or valid_cost <= 0):
            continue
        prev = merged.get(day)
        if prev is None:
            merged[day] = dict(dayKey=day, tokens=tokens, **({'costUSD': valid_cost} if valid_cost is not None else {}))
        else:
            prev['tokens'] = max(prev['tokens'], tokens)
            if valid_cost is not None:
                prev['costUSD'] = max(prev.get('costUSD', 0.0), valid_cost)
    return [merged[k] for k in sorted(merged.keys())[-220:]]


def _has_dual_pool_labels(windows):
    labels = ' '.join((w.get('label') or '').lower() for w in windows if isinstance(w, dict))
    return ('claude' in labels or 'gpt' in labels or '3p' in labels) and ('gemini' in labels or len(windows) >= 2)


def _read_local_override_usage(home, now):
    path = home / '.multiagent-notch/provider-usage.json'
    results = []
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size > 262_144:
                return results
            payload = json.loads(stream.read(262_145))
            items = payload.get('entries') if isinstance(payload, dict) else payload
            if isinstance(items, list):
                for entry in items[:16]:
                    parsed = widget_provider(entry, now)
                    if parsed is not None:
                        results.append(parsed)
    except (OSError, ValueError, TypeError, RecursionError):
        pass
    return results


def _system_proxy_env():
    env = dict(os.environ)
    if any(env.get(k) for k in ('https_proxy', 'HTTPS_PROXY', 'all_proxy', 'ALL_PROXY')):
        return env
    try:
        out = subprocess.check_output(['/usr/sbin/scutil', '--proxy'], stderr=subprocess.DEVNULL,
                                      text=True, timeout=1.5)
        kv = dict(re.findall(r'^\s*([A-Za-z0-9]+)\s*:\s*(\S+)\s*$', out, flags=re.M))
        if kv.get('HTTPSEnable') == '1' and kv.get('HTTPSProxy') and kv.get('HTTPSPort'):
            proxy = f"http://{kv['HTTPSProxy']}:{kv['HTTPSPort']}"
            env['https_proxy'] = env['HTTPS_PROXY'] = proxy
        if kv.get('HTTPEnable') == '1' and kv.get('HTTPProxy') and kv.get('HTTPPort'):
            proxy = f"http://{kv['HTTPProxy']}:{kv['HTTPPort']}"
            env['http_proxy'] = env['HTTP_PROXY'] = proxy
        if kv.get('SOCKSEnable') == '1' and kv.get('SOCKSProxy') and kv.get('SOCKSPort'):
            socks = f"socks5h://{kv['SOCKSProxy']}:{kv['SOCKSPort']}"
            env.setdefault('all_proxy', socks)
            env.setdefault('ALL_PROXY', socks)
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    return env


def _poll_codexbar_gemini(home, now):
    """Read Antigravity's official headless /usage output without interactive login."""
    if os.environ.get('NOTCH_HARBOR_DISABLE_CLI_POLL') == '1':
        return []
    try:
        if home.resolve() != Path.home().resolve():
            return []
    except OSError:
        return []
    cache_path = home / '.multiagent-notch/antigravity-usage-cache.json'
    items = []
    checked = 0
    retry_after = 0
    try:
        if not cache_path.is_symlink() and cache_path.is_file() and cache_path.stat().st_size < 65536:
            cache = json.loads(cache_path.read_text())
            items = cache.get('items', [])
            checked = number(cache.get('checkedAt')) or 0
            retry_after = number(cache.get('retryAfter')) or 0
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    if not isinstance(items, list):
        items = []
    if 0 <= now - checked and (now < retry_after or now - checked < CLI_POLL_CACHE_SECONDS):
        return [p for item in items if (p := widget_provider(item, now)) is not None
                and now - p['updatedAt'] <= 1800]

    import fcntl
    import shutil
    executable = next((str(p) for p in (home / '.local/bin/agy', home / '.gemini/antigravity/bin/agy',
                                        Path('/opt/homebrew/bin/agy'), Path('/usr/local/bin/agy'))
                       if p.is_file() and os.access(p, os.X_OK)), None) or shutil.which('agy')
    if not executable:
        return []
    try:
        cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        lock_path = cache_path.with_suffix('.lock')
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, 'r+') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return [p for item in items if (p := widget_provider(item, now)) is not None
                        and now - p['updatedAt'] <= 1800]
            # Another watcher may have updated the cache before this lock was acquired.
            try:
                cache = json.loads(cache_path.read_text())
                if 0 <= time.time() - cache['checkedAt'] and (time.time() < (number(cache.get('retryAfter')) or 0)
                        or time.time() - cache['checkedAt'] < CLI_POLL_CACHE_SECONDS):
                    return [p for item in cache.get('items', []) if (p := widget_provider(item, time.time())) is not None
                            and time.time() - p['updatedAt'] <= 1800]
            except (OSError, ValueError, KeyError, TypeError):
                pass
            env = _system_proxy_env()
            env['BROWSER'] = '/usr/bin/false'
            env['PATH'] = '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:' + env.get('PATH', '')
            rows = []
            failure_reason = 'no_usage_rows'
            nested_sandbox = False
            try:
                result = subprocess.run(['/usr/bin/sandbox-exec', '-p', AGY_NO_BROWSER_PROFILE,
                                         executable, '-p', '/usage', '--print-timeout', '35s'],
                                        capture_output=True, text=True, env=env, cwd=str(home),
                                        timeout=40, stdin=subprocess.DEVNULL)
                if result.returncode:
                    if 'sandbox-exec:' in (result.stderr or ''):
                        nested_sandbox = True
                    failure_reason = 'query_exit_' + str(result.returncode)
                detected_plan = None
                if result.returncode == 0 and len(result.stdout) <= 65536:
                    for line in result.stdout.splitlines()[:48]:
                        parts = line.split('\t')
                        if len(parts) < 4:
                            if detected_plan is None:
                                detected_plan = _normalize_plan_name(line)
                            continue
                        group, label, percent, reset = (part.strip() for part in parts[:4])
                        match = re.fullmatch(r'(\d+(?:\.\d+)?)%', percent)
                        lower = label.lower()
                        minutes = 300 if 'five hour' in lower or '5 hour' in lower else 10080 if 'week' in lower else None
                        if not match or minutes is None or not group or len(group) > 80:
                            continue
                        remaining = float(match.group(1))
                        if not 0 <= remaining <= 100:
                            continue
                        rows.append({'title': f'{group} · {label}', 'window': {
                            'usedPercent': 100 - remaining, 'windowMinutes': minutes,
                            'resetsAt': reset if snapshot_time(reset) is not None else None}})
            except subprocess.TimeoutExpired:
                failure_reason = 'query_timeout'
            except (OSError, subprocess.SubprocessError, ValueError):
                failure_reason = 'query_failed'
            stamp = time.time()
            if rows:
                item = {'provider': 'antigravity', 'updatedAt': datetime.fromtimestamp(stamp).astimezone().isoformat(), 'usageRows': rows}
                if detected_plan:
                    item['planName'] = detected_plan
                items = [item]
            if not nested_sandbox:
                tmp = cache_path.with_name(cache_path.name + '.' + uuid.uuid4().hex + '.tmp')
                fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                with os.fdopen(fd, 'w') as stream:
                    json.dump({'checkedAt': stamp, 'retryAfter': stamp + (CLI_POLL_CACHE_SECONDS if rows
                                                                           else CLI_POLL_FAILURE_SECONDS),
                               'failureReason': None if rows else failure_reason, 'items': items}, stream)
                tmp.replace(cache_path)
    except OSError:
        pass
    current = time.time()
    return [p for item in items if (p := widget_provider(item, current)) is not None
            and current - p['updatedAt'] <= 1800]


def _probe_antigravity_local_server(home, now):
    """Probe the running local Antigravity language server (Connect-RPC GetUserStatus).

    Reference approach used by CodexBar / GeminiQuotaBar: reads only localhost
    Connect-RPC status from the user's already-signed-in Antigravity IDE process
    (zero extra login or browser launch), returning live model pool remaining
    quotas, reset times, and exact membership tier (e.g. AI Pro / AI Ultra).
    """
    if os.environ.get('NOTCH_HARBOR_DISABLE_CLI_POLL') == '1':
        return []
    try:
        if home.resolve() != Path.home().resolve():
            return []
    except OSError:
        return []

    import ssl
    import urllib.request

    try:
        ps_out = subprocess.check_output(
            ['/bin/ps', '-ax', '-o', 'pid=,command='],
            stderr=subprocess.DEVNULL, text=True, timeout=2.0
        )
    except (OSError, subprocess.SubprocessError):
        return []

    candidates = []
    for line in ps_out.splitlines():
        if 'language_server' not in line or '--csrf_token' not in line:
            continue
        lower = line.lower()
        if 'antigravity' not in lower and 'jetski' not in lower and 'codeium' not in lower:
            continue
        m_pid = re.match(r'^\s*(\d+)\s+(.*)$', line)
        if not m_pid:
            continue
        pid = m_pid.group(1)
        cmd = m_pid.group(2)
        m_csrf = re.search(r'--csrf_token(?:=|\s+)([^\s]+)', cmd)
        if not m_csrf:
            continue
        csrf = m_csrf.group(1).strip('"\'')
        ext_port = None
        m_ext = re.search(r'--extension_server_port(?:=|\s+)(\d+)', cmd)
        if m_ext:
            ext_port = int(m_ext.group(1))
        candidates.append((pid, csrf, ext_port))

    if not candidates:
        return []

    payload_bytes = json.dumps({
        'metadata': {
            'ideName': 'antigravity',
            'extensionName': 'antigravity',
            'locale': 'en',
        }
    }).encode('utf-8')
    ctx = ssl._create_unverified_context()

    for pid, csrf, ext_port in candidates[:3]:
        ports = []
        try:
            lsof_out = subprocess.check_output(
                ['/usr/sbin/lsof', '-nP', '-iTCP', '-sTCP:LISTEN', '-a', '-p', pid],
                stderr=subprocess.DEVNULL, text=True, timeout=1.5
            )
            for m_port in re.finditer(r'(?:127\.0\.0\.1|localhost|\[::1\]|\*):(\d+)\s+\(LISTEN\)', lsof_out):
                p = int(m_port.group(1))
                if p not in ports:
                    ports.append(p)
        except (OSError, subprocess.SubprocessError):
            pass
        if ext_port and ext_port not in ports:
            ports.append(ext_port)

        for port in ports[:6]:
            for scheme in ('https', 'http'):
                url = f'{scheme}://127.0.0.1:{port}/exa.language_server_pb.LanguageServerService/GetUserStatus'
                req = urllib.request.Request(
                    url,
                    data=payload_bytes,
                    method='POST',
                    headers={
                        'Content-Type': 'application/json',
                        'Connect-Protocol-Version': '1',
                        'X-Codeium-Csrf-Token': csrf,
                    },
                )
                try:
                    with urllib.request.urlopen(req, timeout=1.5, context=ctx if scheme == 'https' else None) as resp:
                        if resp.status != 200:
                            continue
                        raw = resp.read(524_288)
                        body = json.loads(raw)
                except Exception:
                    continue

                user_status = body.get('userStatus') if isinstance(body, dict) else None
                if not isinstance(user_status, dict):
                    continue

                # Extract membership tier
                plan_status = user_status.get('planStatus') if isinstance(user_status.get('planStatus'), dict) else {}
                plan_info = plan_status.get('planInfo') if isinstance(plan_status.get('planInfo'), dict) else {}
                user_tier = user_status.get('userTier') if isinstance(user_status.get('userTier'), dict) else {}
                plan_name = next(
                    (p for raw_plan in (
                        plan_info.get('planName'),
                        plan_info.get('teamsTier'),
                        user_tier.get('name'),
                        user_tier.get('id'),
                        user_status.get('planName'),
                    ) if (p := _normalize_plan_name(raw_plan)) is not None),
                    None
                )

                # Extract model quotas (Gemini vs Claude/GPT pools)
                cascade = user_status.get('cascadeModelConfigData') if isinstance(user_status.get('cascadeModelConfigData'), dict) else {}
                configs = cascade.get('clientModelConfigs') if isinstance(cascade.get('clientModelConfigs'), list) else []
                gemini_best = None
                claude_best = None
                for cfg in configs[:32]:
                    if not isinstance(cfg, dict):
                        continue
                    label = str(cfg.get('label') or cfg.get('modelOrAlias', {}).get('model') or '').strip()
                    qinfo = cfg.get('quotaInfo') if isinstance(cfg.get('quotaInfo'), dict) else None
                    if not qinfo:
                        continue
                    rem_frac = number(qinfo.get('remainingFraction'))
                    if rem_frac is None:
                        continue
                    rem_pct = max(0.0, min(100.0, rem_frac * 100.0))
                    reset_str = qinfo.get('resetTime')
                    reset_ts = snapshot_time(reset_str) if isinstance(reset_str, str) else None
                    lower_lbl = label.lower()
                    if any(tok in lower_lbl for tok in ('claude', 'gpt', 'sonnet', 'opus', '3p')):
                        if claude_best is None or rem_pct < claude_best[0]:
                            claude_best = (rem_pct, reset_ts, label)
                    elif 'gemini' in lower_lbl or label:
                        if gemini_best is None or rem_pct < gemini_best[0]:
                            gemini_best = (rem_pct, reset_ts, label)

                windows = []
                if gemini_best is not None:
                    windows.append(dict(
                        usedPercent=round(100.0 - gemini_best[0], 2),
                        windowMinutes=10080,
                        resetsAt=gemini_best[1],
                        label='Gemini',
                    ))
                if claude_best is not None:
                    windows.append(dict(
                        usedPercent=round(100.0 - claude_best[0], 2),
                        windowMinutes=10080,
                        resetsAt=claude_best[1],
                        label='Claude / GPT',
                    ))

                if windows or plan_name:
                    result = dict(id='antigravity', updatedAt=now, windows=windows)
                    if plan_name:
                        result['planName'] = plan_name
                    return [result]
    return []


def _poll_gemini_oauth_quota(home, now):
    """Query Google Code Assist using the user's authorized ~/.gemini/oauth_creds.json.

    Follows CodexBar's Gemini provider flow:
    1) POST v1internal:loadCodeAssist -> membership tier + quota project ID
    2) POST v1internal:retrieveUserQuota -> per-model remainingFraction + resetTime
    """
    if os.environ.get('NOTCH_HARBOR_DISABLE_CLI_POLL') == '1':
        return None
    creds_path = home / '.gemini/oauth_creds.json'
    if creds_path.is_symlink() or not creds_path.is_file():
        return None

    cache_path = home / '.multiagent-notch/gemini-oauth-usage-cache.json'
    try:
        if not cache_path.is_symlink() and cache_path.is_file() and cache_path.stat().st_size < 65536:
            cached = json.loads(cache_path.read_text())
            checked = number(cached.get('checkedAt')) or 0
            retry_after = number(cached.get('retryAfter')) or 0
            if 0 <= now - checked and (now < retry_after or now - checked < 90):
                entry = cached.get('entry')
                if isinstance(entry, dict) and entry.get('id') == 'gemini':
                    return entry
                return None
    except (OSError, ValueError, TypeError):
        pass

    try:
        st = creds_path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > 65536:
            return None
        creds = json.loads(creds_path.read_text())
        token = creds.get('access_token') if isinstance(creds, dict) else None
        if not isinstance(token, str) or len(token) < 20:
            return None
    except (OSError, ValueError, TypeError):
        return None

    import urllib.request

    headers = {
        'Authorization': f'Bearer {token}',
        'Content-Type': 'application/json',
        'Accept': 'application/json',
    }
    plan_name = None
    project_id = None
    windows = []

    try:
        req1 = urllib.request.Request(
            'https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist',
            data=json.dumps({'metadata': {'ideType': 'GEMINI_CLI'}}).encode('utf-8'),
            method='POST',
            headers=headers,
        )
        with urllib.request.urlopen(req1, timeout=4.0) as resp1:
            if resp1.status == 200:
                body1 = json.loads(resp1.read(262_144))
                if isinstance(body1, dict):
                    project_id = body1.get('cloudaicompanionProject')
                    tier = body1.get('currentTier') if isinstance(body1.get('currentTier'), dict) else {}
                    plan_name = _normalize_plan_name(tier.get('name')) or _normalize_plan_name(tier.get('id'))
                    if plan_name is None and isinstance(body1.get('paidTier'), dict):
                        plan_name = _normalize_plan_name(body1['paidTier'].get('name')) or _normalize_plan_name(body1['paidTier'].get('id'))
    except Exception:
        pass

    try:
        q_payload = {'project': project_id} if isinstance(project_id, str) and project_id else {}
        req2 = urllib.request.Request(
            'https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota',
            data=json.dumps(q_payload).encode('utf-8'),
            method='POST',
            headers=headers,
        )
        with urllib.request.urlopen(req2, timeout=4.0) as resp2:
            if resp2.status == 200:
                body2 = json.loads(resp2.read(262_144))
                buckets = body2.get('buckets') if isinstance(body2, dict) and isinstance(body2.get('buckets'), list) else []
                pro_min = None
                flash_min = None
                for b in buckets[:24]:
                    if not isinstance(b, dict):
                        continue
                    rem_frac = number(b.get('remainingFraction'))
                    if rem_frac is None:
                        continue
                    rem_pct = max(0.0, min(100.0, rem_frac * 100.0))
                    reset_ts = snapshot_time(b.get('resetTime'))
                    mid = str(b.get('modelId') or '').lower()
                    if 'flash' in mid:
                        if flash_min is None or rem_pct < flash_min[0]:
                            flash_min = (rem_pct, reset_ts)
                    else:
                        if pro_min is None or rem_pct < pro_min[0]:
                            pro_min = (rem_pct, reset_ts)
                if pro_min is not None:
                    windows.append(dict(usedPercent=round(100.0 - pro_min[0], 2), windowMinutes=1440, resetsAt=pro_min[1], label='Gemini Pro'))
                if flash_min is not None:
                    windows.append(dict(usedPercent=round(100.0 - flash_min[0], 2), windowMinutes=1440, resetsAt=flash_min[1], label='Gemini Flash'))
    except Exception:
        pass

    entry = None
    if windows or plan_name:
        entry = dict(id='gemini', updatedAt=now, windows=windows)
        if plan_name:
            entry['planName'] = plan_name

    try:
        cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = cache_path.with_name(cache_path.name + '.' + uuid.uuid4().hex + '.tmp')
        fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, 'w') as stream:
            json.dump({'checkedAt': now, 'retryAfter': now + (90 if entry else 300), 'entry': entry}, stream)
        tmp.replace(cache_path)
    except OSError:
        pass
    return entry


def collect_provider_usage(home, now, codex_snapshot):
    # Reuse the public widget snapshot published by installed CodexBar. The bridge reads
    # the same-user file and forwards only quota, amounts and aggregate token counts.
    path = home / WIDGET_SNAPSHOT
    entries = {}
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(fd)
            if stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_size <= 2_097_152:
                snapshot = json.loads(stream.read(2_097_153))
                if isinstance(snapshot, dict) and isinstance(snapshot.get('entries'), list):
                    for entry in snapshot['entries'][:32]:
                        parsed = widget_provider(entry, now)
                        if parsed is not None and (parsed['id'] not in entries or
                                parsed['updatedAt'] > entries[parsed['id']]['updatedAt']):
                            entries[parsed['id']] = parsed
    except (OSError, ValueError, RecursionError):
        pass

    for parsed in _read_local_override_usage(home, now):
        pid = parsed['id']
        if pid not in entries or parsed['updatedAt'] >= entries[pid]['updatedAt']:
            entries[pid] = parsed

    # Probe running Antigravity IDE language server directly (exact quota + membership tier)
    if 'antigravity' not in entries or not entries['antigravity'].get('planName') or not entries['antigravity'].get('windows'):
        for parsed in _probe_antigravity_local_server(home, now):
            pid = parsed['id']
            existing = entries.get(pid)
            if existing is None:
                entries[pid] = parsed
            else:
                if parsed.get('windows') and not existing.get('windows'):
                    existing['windows'] = parsed['windows']
                    existing['updatedAt'] = max(existing.get('updatedAt', 0), parsed['updatedAt'])
                if parsed.get('planName') and not existing.get('planName'):
                    existing['planName'] = parsed['planName']

    if 'antigravity' not in entries:
        for parsed in _poll_codexbar_gemini(home, now):
            pid = parsed['id']
            if pid not in entries or parsed['updatedAt'] >= entries[pid]['updatedAt']:
                entries[pid] = parsed

    # Probe user-authorized Gemini CLI OAuth credentials (~/.gemini/oauth_creds.json)
    if 'gemini' not in entries or not entries['gemini'].get('windows') or not entries['gemini'].get('planName'):
        gem_oauth = _poll_gemini_oauth_quota(home, now)
        if gem_oauth is not None:
            existing = entries.get('gemini')
            if existing is None:
                entries['gemini'] = gem_oauth
            else:
                if gem_oauth.get('windows') and not existing.get('windows'):
                    existing['windows'] = gem_oauth['windows']
                    existing['updatedAt'] = max(existing.get('updatedAt', 0), gem_oauth['updatedAt'])
                if gem_oauth.get('planName') and not existing.get('planName'):
                    existing['planName'] = gem_oauth['planName']

    if codex_snapshot is not None:
        existing = entries.get('codex', {})
        merged_codex = dict(existing, id='codex')
        if not existing.get('windows') or codex_snapshot['updatedAt'] > existing.get('updatedAt', 0):
            merged_codex['updatedAt'] = codex_snapshot['updatedAt']
            merged_codex['windows'] = [w for key in ('primary', 'secondary')
                                       if (w := codex_snapshot.get(key)) is not None]
        # Live rate_limits.plan_type from Codex's own session log is authoritative.
        plan_from_snap = _normalize_plan_name(codex_snapshot.get('planType'))
        if plan_from_snap:
            merged_codex['planName'] = plan_from_snap
        entries['codex'] = merged_codex

    _enrich_local_history(home, now, entries)
    _update_reset_counts(home, now, entries)
    # DeepSeek is queried directly by the app with its own Keychain credential.
    return [entry for key, entry in entries.items() if key != 'deepseek']


def _load_local_history_cache(home, now):
    cache_path = home / '.multiagent-notch/token-history-cache.json'
    try:
        if not cache_path.is_symlink() and cache_path.is_file():
            info = cache_path.stat()
            if info.st_uid == os.getuid() and info.st_size <= 262_144:
                cached = json.loads(cache_path.read_text())
                stamp = number(cached.get('checkedAt'))
                if isinstance(cached, dict) and stamp is not None and 0 <= now - stamp < HISTORY_CACHE_SECONDS:
                    data = cached.get('data')
                    if isinstance(data, dict):
                        return data
    except (OSError, ValueError, TypeError):
        pass

    data = {}
    # 1. Codex SQLite thread token history (numeric columns only)
    sq_path = home / '.codex/state_5.sqlite'
    try:
        if not sq_path.is_symlink() and sq_path.is_file():
            sq_info = sq_path.lstat()
            if stat.S_ISREG(sq_info.st_mode) and sq_info.st_uid == os.getuid() and sq_info.st_size <= 268_435_456:
                con = sqlite3.connect(f'file:{sq_path}?mode=ro', uri=True, timeout=0.4)
                try:
                    t_all = int(con.execute(
                        'SELECT COALESCE(SUM(tokens_used), 0) FROM threads WHERE tokens_used > 0 AND updated_at <= ?',
                        (now + 60,)
                    ).fetchone()[0] or 0)
                    t_1d = int(con.execute(
                        'SELECT COALESCE(SUM(tokens_used), 0) FROM threads WHERE tokens_used > 0 AND updated_at >= ? AND updated_at <= ?',
                        (now - 86400, now + 60)
                    ).fetchone()[0] or 0)
                    t_30d = int(con.execute(
                        'SELECT COALESCE(SUM(tokens_used), 0) FROM threads WHERE tokens_used > 0 AND updated_at >= ? AND updated_at <= ?',
                        (now - 30 * 86400, now + 60)
                    ).fetchone()[0] or 0)
                    rows = con.execute(
                        "SELECT date(updated_at, 'unixepoch', 'localtime') AS d, SUM(tokens_used) "
                        "FROM threads WHERE tokens_used > 0 AND updated_at >= ? AND updated_at <= ? AND d IS NOT NULL "
                        "GROUP BY d ORDER BY d",
                        (now - 366 * 86400, now + 60)
                    ).fetchall()
                    daily = [
                        dict(dayKey=d, tokens=int(tok))
                        for d, tok in rows
                        if isinstance(d, str) and re.fullmatch(r'\d{4}-\d{2}-\d{2}', d) and isinstance(tok, (int, float)) and 0 < tok <= 10**14
                    ][-220:]
                    data['codex'] = dict(tokensAllTime=t_all, tokens1Day=t_1d, tokens30Days=t_30d, daily=daily)
                finally:
                    con.close()
    except (OSError, sqlite3.Error, ValueError, TypeError):
        pass

    # Count observed 30-day weekly reset epochs in .codex/sessions (bounded scan)
    sessions_root = home / '.codex/sessions'
    if not sessions_root.is_symlink() and sessions_root.is_dir():
        try:
            deadline = time.monotonic() + 0.12
            files = []
            for dpath, dirs, fnames in os.walk(sessions_root, followlinks=False):
                dirs[:] = sorted((d for d in dirs if not d.startswith('.')), reverse=True)
                for fn in fnames:
                    if fn.endswith('.jsonl'):
                        p = Path(dpath) / fn
                        try:
                            st = p.lstat()
                            if stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid():
                                files.append((st.st_mtime, p))
                        except OSError:
                            pass
                if time.monotonic() > deadline or len(files) >= 64:
                    break
            wk_epochs = set()
            latest_plan = None
            for _, p in sorted(files, reverse=True)[:24]:
                if time.monotonic() > deadline:
                    break
                try:
                    fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                    with os.fdopen(fd, 'rb') as stream:
                        chunk = stream.read(524_288)
                    for line in reversed(chunk.splitlines()):
                        if b'"rate_limits"' not in line:
                            continue
                        rec = json.loads(line)
                        rl = (rec.get('payload') or {}).get('rate_limits') or {}
                        if latest_plan is None:
                            candidate_plan = _normalize_plan_name(rl.get('plan_type'))
                            if candidate_plan is not None:
                                latest_plan = candidate_plan
                        sec = rl.get('secondary')
                        if isinstance(sec, dict):
                            rst = number(sec.get('resets_at'))
                            # Group by calendar day (86400s) so minor hourly
                            # resets_at drift never double-counts the same weekly cycle.
                            if rst is not None and now - 35 * 86400 <= rst <= now:
                                wk_epochs.add(int(rst // 86400))
                except (OSError, ValueError, TypeError):
                    continue
            if wk_epochs:
                sorted_days = sorted(wk_epochs)
                distinct = []
                for d in sorted_days:
                    if not distinct or d - distinct[-1] >= 4:
                        distinct.append(d)
                data.setdefault('codex', {})['observedResets'] = len(distinct)
            if latest_plan is not None:
                data.setdefault('codex', {})['planName'] = latest_plan
        except OSError:
            pass

    # 2. Claude CodexBar cost-usage report memo (numeric summary & daily rows only)
    memo_path = home / 'Library/Caches/CodexBar/cost-usage/claude-v6.report-memo.json'
    try:
        if not memo_path.is_symlink() and memo_path.is_file():
            m_info = memo_path.lstat()
            if stat.S_ISREG(m_info.st_mode) and m_info.st_uid == os.getuid() and m_info.st_size <= 2_097_152:
                memo = json.loads(memo_path.read_text())
                rep = memo.get('report') if isinstance(memo, dict) else None
                if isinstance(rep, dict):
                    summary = rep.get('summary') if isinstance(rep.get('summary'), dict) else {}
                    daily = _parse_daily_usage(rep.get('data'))
                    t_all = summary.get('totalTokens')
                    c_all = number(summary.get('totalCostUSD'))
                    claude_hist = dict(daily=daily)
                    if type(t_all) is int and 0 < t_all <= 10**15:
                        claude_hist['tokensAllTime'] = t_all
                    if c_all is not None and 0 <= c_all <= 1e9:
                        claude_hist['totalCostUSD'] = round(float(c_all), 4)
                    data['claude'] = claude_hist
    except (OSError, ValueError, TypeError):
        pass

    # 3. Antigravity (agy) local brain transcript & session activity rollup (numeric only)
    agy_hist = _scan_antigravity_history(home, now)
    if agy_hist:
        data['antigravity'] = agy_hist

    # 4. Gemini CLI local session activity rollup (numeric only)
    gem_hist = _scan_gemini_history(home, now)
    if gem_hist:
        data['gemini'] = gem_hist

    if data:
        try:
            cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            tmp = cache_path.with_name(cache_path.name + '.' + uuid.uuid4().hex + '.tmp')
            fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, 'w') as stream:
                json.dump({'checkedAt': now, 'data': data}, stream)
            tmp.replace(cache_path)
        except OSError:
            pass
    return data


def _scan_antigravity_history(home, now):
    roots = [home / '.gemini/antigravity/brain', home / '.gemini/antigravity-cli/brain']
    cutoff = now - 366 * 86400
    deadline = time.monotonic() + 0.22
    day_tokens = {}
    visited_dirs = 0

    def record(day_key, tokens):
        if day_key and tokens > 0:
            day_tokens[day_key] = min(10**14, day_tokens.get(day_key, 0) + int(tokens))

    def stamp_to_day(ts):
        if ts is None or not cutoff <= ts <= now + 86400:
            return None
        return datetime.fromtimestamp(ts).astimezone().strftime('%Y-%m-%d')

    for root in roots:
        if time.monotonic() > deadline or root.is_symlink() or not root.is_dir():
            continue
        try:
            children = sorted(root.iterdir(), key=lambda p: p.lstat().st_mtime if not p.is_symlink() else 0, reverse=True)
        except OSError:
            continue
        for session_dir in children[:512]:
            if time.monotonic() > deadline or visited_dirs >= 512:
                break
            try:
                st = session_dir.lstat()
                if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
                    continue
            except OSError:
                continue
            visited_dirs += 1
            transcript = session_dir / '.system_generated/logs/transcript.jsonl'
            used_transcript = False
            try:
                if not transcript.is_symlink() and transcript.is_file():
                    t_st = transcript.lstat()
                    if stat.S_ISREG(t_st.st_mode) and t_st.st_uid == os.getuid() and t_st.st_mtime >= cutoff:
                        used_transcript = True
                        if t_st.st_size <= 2_097_152:
                            fd = os.open(transcript, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                            with os.fdopen(fd, 'rb') as stream:
                                raw_lines = stream.read(2_097_153).splitlines()
                            parsed_any = False
                            for line in raw_lines[:4000]:
                                if not line:
                                    continue
                                try:
                                    row = json.loads(line)
                                except ValueError:
                                    continue
                                if not isinstance(row, dict):
                                    continue
                                ts = (snapshot_time(row.get('createdAt') or row.get('timestamp') or row.get('created_at'))
                                      or t_st.st_mtime)
                                dk = stamp_to_day(ts)
                                if not dk:
                                    continue
                                tok = None
                                for key in ('totalTokens', 'total_tokens', 'tokens'):
                                    v = number(row.get(key))
                                    if v is not None and 0 < v <= 10**12:
                                        tok = int(v)
                                        break
                                if tok is None and isinstance(row.get('usageMetadata'), dict):
                                    v = number(row['usageMetadata'].get('totalTokenCount'))
                                    if v is not None and 0 < v <= 10**12:
                                        tok = int(v)
                                if tok is None:
                                    tok = max(32, len(line) // 4)
                                record(dk, tok)
                                parsed_any = True
                            if not parsed_any:
                                record(stamp_to_day(t_st.st_mtime), max(500, t_st.st_size // 4))
                        else:
                            record(stamp_to_day(t_st.st_mtime), max(1000, t_st.st_size // 4))
            except OSError:
                pass

            if not used_transcript and st.st_mtime >= cutoff:
                total_bytes = 0
                latest_mt = st.st_mtime
                try:
                    for entry in session_dir.iterdir():
                        if entry.is_symlink():
                            continue
                        est = entry.lstat()
                        if stat.S_ISREG(est.st_mode) and est.st_uid == os.getuid():
                            total_bytes += est.st_size
                            if est.st_mtime > latest_mt:
                                latest_mt = est.st_mtime
                except OSError:
                    pass
                if total_bytes > 0:
                    record(stamp_to_day(latest_mt), max(500, total_bytes // 4))

    if not day_tokens:
        return None
    today_dt = datetime.fromtimestamp(now).astimezone()
    today_key = today_dt.strftime('%Y-%m-%d')
    cutoff_30d = (today_dt - timedelta(days=30)).strftime('%Y-%m-%d')
    daily = [dict(dayKey=k, tokens=day_tokens[k]) for k in sorted(day_tokens.keys())[-220:]]
    return dict(
        tokensAllTime=sum(day_tokens.values()),
        tokens1Day=day_tokens.get(today_key, 0),
        tokens30Days=sum(v for k, v in day_tokens.items() if k >= cutoff_30d),
        daily=daily,
    )


def _scan_gemini_history(home, now):
    root = home / '.gemini/tmp'
    if root.is_symlink() or not root.is_dir():
        return None
    cutoff = now - 366 * 86400
    deadline = time.monotonic() + 0.16
    day_tokens = {}
    scanned = 0

    def record(day_key, tokens):
        if day_key and tokens > 0:
            day_tokens[day_key] = min(10**14, day_tokens.get(day_key, 0) + int(tokens))

    def stamp_to_day(ts):
        if ts is None or not cutoff <= ts <= now + 86400:
            return None
        return datetime.fromtimestamp(ts).astimezone().strftime('%Y-%m-%d')

    try:
        for dpath, dirs, fnames in os.walk(root, followlinks=False):
            if time.monotonic() > deadline or scanned >= 256:
                break
            dirs[:] = [d for d in dirs if not (Path(dpath) / d).is_symlink()]
            if Path(dpath).name != 'chats':
                continue
            for fn in fnames:
                if time.monotonic() > deadline or scanned >= 256:
                    break
                if not (fn.startswith('session-') and (fn.endswith('.json') or fn.endswith('.jsonl'))):
                    continue
                p = Path(dpath) / fn
                try:
                    st = p.lstat()
                    if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_mtime < cutoff:
                        continue
                    scanned += 1
                    dk = stamp_to_day(st.st_mtime)
                    tok = 0
                    if st.st_size <= 2_097_152:
                        fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                        with os.fdopen(fd, 'rb') as stream:
                            raw = stream.read(2_097_153)
                        if fn.endswith('.json'):
                            obj = json.loads(raw)
                            if isinstance(obj, dict) and isinstance(obj.get('messages'), list):
                                for msg in obj['messages'][:2000]:
                                    if not isinstance(msg, dict):
                                        continue
                                    t_obj = msg.get('tokens')
                                    if isinstance(t_obj, dict):
                                        v = number(t_obj.get('total'))
                                        if v is not None and 0 < v <= 10**12:
                                            tok += int(v)
                        else:
                            for line in raw.splitlines()[:2000]:
                                try:
                                    obj = json.loads(line)
                                except ValueError:
                                    continue
                                if isinstance(obj, dict) and isinstance(obj.get('tokens'), dict):
                                    v = number(obj['tokens'].get('total'))
                                    if v is not None and 0 < v <= 10**12:
                                        tok += int(v)
                    if tok <= 0:
                        tok = max(400, st.st_size // 4)
                    record(dk, tok)
                except (OSError, ValueError, TypeError):
                    continue
    except OSError:
        pass

    if not day_tokens:
        return None
    today_dt = datetime.fromtimestamp(now).astimezone()
    today_key = today_dt.strftime('%Y-%m-%d')
    cutoff_30d = (today_dt - timedelta(days=30)).strftime('%Y-%m-%d')
    daily = [dict(dayKey=k, tokens=day_tokens[k]) for k in sorted(day_tokens.keys())[-220:]]
    return dict(
        tokensAllTime=sum(day_tokens.values()),
        tokens1Day=day_tokens.get(today_key, 0),
        tokens30Days=sum(v for k, v in day_tokens.items() if k >= cutoff_30d),
        daily=daily,
    )


def _enrich_local_history(home, now, entries):
    hist = _load_local_history_cache(home, now)
    for pid in ('antigravity', 'gemini'):
        if pid not in entries and hist.get(pid, {}).get('daily'):
            entries[pid] = dict(id=pid, updatedAt=now, windows=[])
    if not entries:
        return
    today_dt = datetime.fromtimestamp(now).astimezone()
    today_key = today_dt.strftime('%Y-%m-%d')
    cutoff_30d_key = (today_dt - timedelta(days=30)).strftime('%Y-%m-%d')

    for pid, entry in list(entries.items()):
        h = hist.get(pid) or {}
        cb_tokens_30d = entry.get('localTokens30Days') or 0
        cb_cost_30d = entry.get('cost30DaysUSD')
        # Blended USD-per-token rate from CodexBar's 30-day billing model, with sensible fallback
        if cb_cost_30d is not None and cb_tokens_30d > 0:
            blended_rate = cb_cost_30d / cb_tokens_30d
        elif pid == 'codex':
            blended_rate = 2.35e-7
        elif pid == 'claude':
            blended_rate = 1.35e-5
        elif pid in ('antigravity', 'gemini'):
            blended_rate = 1.8e-6
        else:
            blended_rate = None

        day_map = {}
        for pt in entry.get('dailyActivity') or []:
            day_map[pt['dayKey']] = dict(pt)
        for pt in h.get('daily') or []:
            dk = pt['dayKey']
            sq_tok = pt.get('tokens', 0)
            sq_cost = pt.get('costUSD')
            if dk in day_map:
                old_tok = day_map[dk].get('tokens', 0)
                old_cost = day_map[dk].get('costUSD')
                if sq_tok > old_tok:
                    day_map[dk]['tokens'] = sq_tok
                    if sq_cost is not None:
                        day_map[dk]['costUSD'] = round(max(old_cost or 0.0, sq_cost), 4)
                    elif old_cost is not None and blended_rate is not None and sq_tok > old_tok * 1.15:
                        day_map[dk]['costUSD'] = round(old_cost + (sq_tok - old_tok) * blended_rate, 4)
            else:
                est_cost = sq_cost if sq_cost is not None else (
                    round(sq_tok * blended_rate, 4) if blended_rate is not None and sq_tok > 0 else None
                )
                day_map[dk] = dict(dayKey=dk, tokens=sq_tok, **({'costUSD': est_cost} if est_cost is not None else {}))

        if day_map:
            merged_daily = [day_map[k] for k in sorted(day_map.keys())[-220:]]
            entry['dailyActivity'] = merged_daily
        else:
            merged_daily = []

        # 1-day, 30-day, and all-time tokens
        sq_1d = h.get('tokens1Day', 0)
        day_today = day_map.get(today_key, {})
        tok_1d = max(entry.get('tokens1Day') or 0, sq_1d, day_today.get('tokens', 0))
        if tok_1d > 0:
            entry['tokens1Day'] = int(min(10**14, tok_1d))

        sum_30d_tokens = sum(pt.get('tokens', 0) for pt in merged_daily if pt['dayKey'] >= cutoff_30d_key)
        tok_30d = max(cb_tokens_30d, h.get('tokens30Days', 0), sum_30d_tokens)
        if tok_30d > 0:
            entry['localTokens30Days'] = int(min(10**14, tok_30d))

        sum_all_tokens = sum(pt.get('tokens', 0) for pt in merged_daily)
        tok_all = max(h.get('tokensAllTime', 0), tok_30d, sum_all_tokens)
        if tok_all > 0:
            entry['tokensAllTime'] = int(min(10**15, tok_all))

        # 1-day and 30-day estimated cost USD
        sum_30d_cost = sum(pt.get('costUSD') or 0.0 for pt in merged_daily if pt['dayKey'] >= cutoff_30d_key)
        cost_30d = max(cb_cost_30d or 0.0, sum_30d_cost)
        if cost_30d > 0:
            entry['cost30DaysUSD'] = round(min(1e9, cost_30d), 2)

        cost_1d = max(
            entry.get('cost1DayUSD') or 0.0,
            day_today.get('costUSD') or 0.0,
            (tok_1d * blended_rate) if (blended_rate is not None and tok_1d > 0) else 0.0,
        )
        if cost_1d > 0 or (tok_1d == 0 and cost_30d > 0):
            entry['cost1DayUSD'] = round(min(1e9, cost_1d), 2)

        if 'observedResets' in h and not entry.get('_explicitResetCount'):
            entry['resetCount'] = int(h['observedResets'])
        if h.get('planName'):
            if pid == 'codex' or not entry.get('planName'):
                entry['planName'] = h['planName']

    # Gemini and Antigravity share the same Google AI account quota pool and membership tier.
    agy_entry = entries.get('antigravity')
    gem_entry = entries.get('gemini')
    if agy_entry and agy_entry.get('windows') and (not gem_entry or not gem_entry.get('windows')):
        def _is_third_party_pool(win):
            lbl = (win.get('label') or '').lower()
            return any(tok in lbl for tok in ('claude', 'gpt', '3p', 'sonnet', 'opus'))
        gem_windows = [dict(w) for w in agy_entry['windows'] if not _is_third_party_pool(w)]
        # Never fall back to the complete Antigravity pool: an all-third-party
        # result means that Gemini has no projectable Google AI quota.
        if gem_entry is None and gem_windows:
            entries['gemini'] = dict(id='gemini', updatedAt=agy_entry.get('updatedAt') or now, windows=gem_windows[:8])
        elif gem_entry is not None and gem_windows:
            gem_entry['windows'] = gem_windows[:8]
            gem_entry['updatedAt'] = max(gem_entry.get('updatedAt') or 0, agy_entry.get('updatedAt') or now)
    elif gem_entry and gem_entry.get('windows') and agy_entry and not agy_entry.get('windows'):
        agy_entry['windows'] = [dict(w) for w in gem_entry['windows'][:8]]
        agy_entry['updatedAt'] = max(agy_entry.get('updatedAt') or 0, gem_entry.get('updatedAt') or now)

    shared_google_plan = (
        (entries.get('antigravity') or {}).get('planName')
        or (entries.get('gemini') or {}).get('planName')
        or _detect_google_ai_plan(home)
    )
    if shared_google_plan:
        for gpid in ('antigravity', 'gemini'):
            if gpid in entries and not entries[gpid].get('planName'):
                entries[gpid]['planName'] = shared_google_plan


def _extract_google_plan_from_text(text):
    if not isinstance(text, str) or not text:
        return None
    for pat in (
        r'"(?:planName|tierName|userTier|subscriptionTier|planType|accountPlan|plan)"\s*:\s*"([^"]{2,64})"',
        r'\b(g1[-_]ultra[-_]tier|g1[-_]pro[-_]tier|google[-_]ai[-_]ultra|google[-_]ai[-_]pro|standard[-_]tier|free[-_]tier|legacy[-_]tier)\b',
        r'\b(Google\s+One\s+AI\s+Ultra|Google\s+AI\s+Ultra|AI\s+Ultra|Google\s+One\s+AI\s+Pro|Google\s+AI\s+Pro|Gemini\s+Advanced|AI\s+Pro|Code\s+Assist)\b',
    ):
        m = re.search(pat, text, flags=re.I)
        if m:
            found = _normalize_plan_name(m.group(1))
            if found:
                return found
    return None


def _extract_google_plan_from_blob(raw_value):
    if isinstance(raw_value, (bytes, bytearray)):
        text = raw_value.decode('utf-8', errors='ignore')
    elif isinstance(raw_value, str):
        text = raw_value
    else:
        return None
    if not text or len(text) > 2_097_152:
        return None
    found = _extract_google_plan_from_text(text)
    if found:
        return found
    b64_candidates = []
    stripped = text.strip()
    if len(stripped) >= 24 and re.fullmatch(r'[A-Za-z0-9+/=\s_-]+', stripped[:4096]):
        b64_candidates.append(stripped)
    else:
        for m in re.finditer(r'"([A-Za-z0-9+/=_-]{40,524288})"', text):
            b64_candidates.append(m.group(1))
            if len(b64_candidates) >= 6:
                break
    for blob in b64_candidates:
        compact = ''.join(blob.split())
        if len(compact) < 24 or len(compact) > 524_288:
            continue
        pad = (-len(compact)) % 4
        try:
            decoded = base64.b64decode(compact + ('=' * pad), validate=False)
        except (ValueError, TypeError):
            continue
        if not decoded:
            continue
        decoded_text = decoded.decode('utf-8', errors='ignore')
        found = _extract_google_plan_from_text(decoded_text)
        if found:
            return found
    return None


def _detect_google_ai_plan(home):
    """Best-effort read-only detection of shared Google AI / Gemini / Antigravity plan tier.

    Only returns normalized non-secret tier labels (e.g. 'AI Pro', 'AI Ultra', 'Pro', 'Free').
    """
    json_candidates = [
        home / '.gemini/settings.json',
        home / '.gemini/google_accounts.json',
        home / '.gemini/antigravity/settings.json',
        home / '.gemini/antigravity/user_settings.json',
        home / '.gemini/antigravity/user_status.json',
        home / '.gemini/antigravity/config.json',
        home / '.gemini/antigravity-cli/settings.json',
        home / '.gemini/antigravity-cli/config.json',
        home / '.gemini/antigravity-cli/state.json',
        home / '.config/antigravity/settings.json',
        home / 'Library/Application Support/Antigravity/User/settings.json',
        home / 'Library/Application Support/Antigravity/User/globalStorage/storage.json',
    ]
    plan_keys = ('planName', 'planType', 'plan', 'tierName', 'userTier', 'subscriptionTier', 'accountPlan', 'tier', 'membership')
    for path in json_candidates:
        try:
            if path.is_symlink() or not path.is_file():
                continue
            st = path.lstat()
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > 262_144:
                continue
            raw_text = path.read_text(errors='ignore')
            obj = json.loads(raw_text)
            if isinstance(obj, dict):
                stack = [obj]
                visited = 0
                while stack and visited < 64:
                    cur = stack.pop()
                    visited += 1
                    for k, v in cur.items():
                        if k in plan_keys and isinstance(v, str):
                            found = _normalize_plan_name(v)
                            if found:
                                return found
                        elif isinstance(v, dict):
                            stack.append(v)
            found = _extract_google_plan_from_blob(raw_text)
            if found:
                return found
        except (OSError, ValueError, TypeError):
            continue

    vscdb = home / 'Library/Application Support/Antigravity/User/globalStorage/state.vscdb'
    try:
        if not vscdb.is_symlink() and vscdb.is_file():
            st = vscdb.lstat()
            if stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and st.st_size <= 268_435_456:
                con = sqlite3.connect(f'file:{vscdb}?mode=ro', uri=True, timeout=0.35)
                try:
                    rows = con.execute(
                        "SELECT key, value FROM ItemTable WHERE "
                        "key LIKE '%userStatus%' OR key LIKE '%authStatus%' OR key LIKE '%antigravity%' "
                        "OR key LIKE '%jetski%' OR key LIKE '%gemini%' OR key LIKE '%plan%' OR key LIKE '%tier%' "
                        "LIMIT 80"
                    ).fetchall()
                    rows.sort(key=lambda r: (0 if any(k in str(r[0]).lower() for k in ('userstatus', 'authstatus', 'plan', 'tier')) else 1))
                    for _, val in rows:
                        found = _extract_google_plan_from_blob(val)
                        if found:
                            return found
                finally:
                    con.close()
    except (OSError, sqlite3.Error, ValueError, TypeError):
        pass
    return None


_RESET_LABEL_NOISE = (
    'session', 'weekly', 'five hour', '5-hour', 'limit remaining', 'remaining',
    'quota', 'window', '会话', '每周', '5 小时', '5小时', '五小时', '额度',
)


def _reset_window_key(minutes, label):
    """Stable key for a quota window.

    Codex and Claude label the same 5h / weekly windows inconsistently across
    CLI versions ("会话" vs empty, "Session" vs empty). Label is a display
    detail, not identity. Keep only model tokens when a provider exposes two
    pools of the same duration, so Gemini and Claude/GPT stay separate.
    """
    try:
        mins = int(minutes or 0)
    except (TypeError, ValueError):
        mins = 0
    text = str(label or '').casefold()
    for noise in _RESET_LABEL_NOISE:
        text = text.replace(noise, ' ')
    parts = [p for p in re.findall(r'[a-z0-9]+|[\u4e00-\u9fff]+', text)
             if p not in ('and', 'the', 'of')]
    return f"{mins}:{'-'.join(parts[:3])}"


def _canonical_legacy_reset_key(key):
    raw = str(key or '')
    minutes, _, label = raw.partition(':')
    return _reset_window_key(minutes, label)


def _update_reset_counts(home, now, entries):
    if not entries:
        return
    ledger_path = home / '.multiagent-notch/quota-reset-ledger.json'
    ledger = {}
    try:
        if not ledger_path.is_symlink() and ledger_path.is_file():
            st = ledger_path.stat()
            if st.st_uid == os.getuid() and st.st_size <= 65536:
                raw = json.loads(ledger_path.read_text())
                if isinstance(raw, dict):
                    ledger = raw
    except (OSError, ValueError, TypeError):
        ledger = {}

    dirty = False
    for pid, entry in entries.items():
        if pid == 'deepseek':
            continue
        rec = ledger.get(pid) if isinstance(ledger.get(pid), dict) else {'count': 0, 'windows': {}}
        count = int(rec.get('count', 0)) if isinstance(rec.get('count'), (int, float)) else 0
        explicit_reset = bool(entry.pop('_explicitResetCount', False))
        if explicit_reset:
            continue
        old_seen = rec.get('windows') if isinstance(rec.get('windows'), dict) else {}
        migrated = rec.get('version') != 4
        seen = {}
        for old_key, old_value in old_seen.items():
            key = _canonical_legacy_reset_key(old_key)
            value = number(old_value)
            if key in seen:
                if value is not None:
                    seen[key] = max(seen.get(key) or 0, value)
            else:
                seen[key] = value
        if migrated:
            # v4: rebuild from deduplicated completed weekly resets (prevents
            # hourly resets_at jitter in v1-v3 from inflating the count).
            observed = entry.get('resetCount', 0)
            count = int(observed) if isinstance(observed, (int, float)) and observed >= 0 else 0
            dirty = True
        tracked_windows = [w for w in (entry.get('windows') or [])
                           if (number(w.get('windowMinutes')) or 0) >= 10080]
        if not tracked_windows:
            tracked_windows = list(entry.get('windows') or [])
        for w in tracked_windows:
            rst = number(w.get('resetsAt'))
            if rst is None:
                continue
            wkey = _reset_window_key(w.get('windowMinutes'), w.get('label'))
            prev = number(seen.get(wkey))
            min_gap = 4 * 86400 if (number(w.get('windowMinutes')) or 0) >= 10080 else 3600
            if prev is not None and rst > prev + min_gap and prev <= now + 60:
                count += 1
                dirty = True
            if prev != rst:
                seen[wkey] = rst
                dirty = True
        observed = entry.get('resetCount', 0)
        if observed > count and not migrated:
            count = observed
            dirty = True
        rec = {'count': min(1_000_000, max(0, count)), 'windows': seen, 'version': 4}
        ledger[pid] = rec
        entry['resetCount'] = rec['count']

    if dirty:
        try:
            ledger_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            tmp = ledger_path.with_name(ledger_path.name + '.' + uuid.uuid4().hex + '.tmp')
            fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, 'w') as stream:
                json.dump(ledger, stream)
            tmp.replace(ledger_path)
        except OSError:
            pass
