"""Agent Notch's bounded local token_count.rate_limits reader, adapted for the
existing read-only bridge. Apache-2.0 source: Services/Usage/UsageLimitMonitor.swift.
No credential files, network requests, prompts or transcript content are emitted.
"""
import base64
import fcntl
import hashlib
import select
import shutil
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
HISTORY_CACHE_VERSION = 10
HISTORY_DAYS = 365
CODEX_SESSION_CACHE_VERSION = 2
CODEX_READ_BUDGET = 512 * 1024 * 1024
# Single pass over large tool outputs. Only decode records that may affect
# token counters, plan selection or pricing, regardless of JSON field order.
_CODEX_USAGE_MARKER = re.compile(br'"(?:token_count|rate_limits|model)"')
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


def remaining_resets(source):
    if not isinstance(source, dict):
        return None
    for key in ('rateLimitResetCredits', 'rate_limit_reset_credits'):
        summary = source.get(key)
        if isinstance(summary, dict):
            for name in ('availableCount', 'available_count'):
                value = summary.get(name)
                if type(value) is int and 0 <= value <= 1_000_000:
                    return value
    for key in ('availableResets', 'resetCredits'):
        value = source.get(key)
        if type(value) is int and 0 <= value <= 1_000_000:
            return value
    return None


def _valid_expiry_epoch(raw, now=None):
    epoch = snapshot_time(raw)
    if epoch is None or not math.isfinite(epoch) or epoch <= 86400:
        return None
    limit_hi = (now if now is not None else time.time()) + 732 * 86400
    if epoch > limit_hi:
        return None
    return float(epoch)


def remaining_reset_expiry(source, now=None):
    if not isinstance(source, dict):
        return None
    for key in ('rateLimitResetCredits', 'rate_limit_reset_credits'):
        summary = source.get(key)
        if isinstance(summary, dict):
            for name in (
                'expiresAt', 'expires_at',
                'resetAt', 'reset_at',
                'resetsAt', 'resets_at',
                'nextGrantAt', 'next_grant_at',
                'creditExpiresAt', 'credit_expires_at',
            ):
                epoch = _valid_expiry_epoch(summary.get(name), now=now)
                if epoch is not None:
                    return epoch
    for key in ('resetCreditsExpiresAt', 'reset_credits_expires_at'):
        epoch = _valid_expiry_epoch(source.get(key), now=now)
        if epoch is not None:
            return epoch
    return None


def _recent_quota_lines(stream, size):
    # Most polls find the limit in the last few KiB. Keep the old 1 MiB
    # horizon, and reassemble records spanning reads before offering them.
    minimum = max(0, size - 1_048_576)
    end, chunk, fragment = size, 8192, b''
    while end > minimum:
        start = max(minimum, end - chunk)
        stream.seek(start)
        block = stream.read(end - start) + fragment
        if b'"rate_limits"' in block:
            lines = block.splitlines(keepends=True)
            fragment = lines.pop(0) if start and lines else b''
            yield from reversed(lines)
        elif start > minimum:
            # Tool-only spans need no line allocations. Carry just the
            # unfinished record so a split key or JSON value is still found.
            delimiter = re.search(rb'[\r\n]', block)
            fragment = block[:delimiter.end()] if delimiter else block
        end, chunk = start, 2 * chunk


def read_snapshot(path, now):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                return None
            for line in _recent_quota_lines(stream, info.st_size):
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
                    result = dict(planType=plan, primary=primary, secondary=secondary, updatedAt=updated)
                    count = remaining_resets(limits)
                    if count is not None:
                        result['resetCount'] = count
                    reset_exp = remaining_reset_expiry(limits, now=now)
                    if reset_exp is not None:
                        result['resetExpiresAt'] = reset_exp
                    return result
                except (ValueError, TypeError, AttributeError, OverflowError, RecursionError):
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
    if type(value.get('resetCount')) is int and 0 <= value['resetCount'] <= 1_000_000:
        result['resetCount'] = value['resetCount']
    reset_exp = _valid_expiry_epoch(value.get('resetExpiresAt'), now=now)
    if reset_exp is not None:
        result['resetExpiresAt'] = reset_exp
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


def _clean_email(value):
    cleaned = clean_label(value, 160)
    if cleaned and '@' in cleaned and ' ' not in cleaned and 3 <= len(cleaned) <= 160:
        return cleaned
    return None


def _clean_avatar_url(value):
    cleaned = clean_label(value, 512)
    if cleaned and (cleaned.startswith('https://') or cleaned.startswith('http://')) and ' ' not in cleaned:
        return cleaned
    return None


def _decode_jwt_profile(token):
    """Extract non-secret display profile (name, email, picture) from a local OIDC id_token JWT."""
    if not isinstance(token, str):
        return {}
    parts = token.split('.')
    if len(parts) < 2:
        return {}
    payload_b64 = parts[1]
    if not payload_b64 or len(payload_b64) > 32768:
        return {}
    pad = (-len(payload_b64)) % 4
    try:
        raw = base64.urlsafe_b64decode(payload_b64 + ('=' * pad))
        claims = json.loads(raw.decode('utf-8', errors='ignore'))
    except (ValueError, TypeError):
        return {}
    if not isinstance(claims, dict):
        return {}
    out = {}
    name = clean_label(claims.get('name') or claims.get('given_name') or claims.get('nickname'), 120)
    email = _clean_email(claims.get('email'))
    avatar = _clean_avatar_url(claims.get('picture') or claims.get('avatar_url'))
    if name:
        out['accountName'] = name
    if email:
        out['accountEmail'] = email
    if avatar:
        out['accountAvatarURL'] = avatar
    return out


def _merge_profile(target, source):
    if not isinstance(target, dict) or not isinstance(source, dict):
        return
    for key in ('accountName', 'accountEmail', 'accountAvatarURL'):
        if not target.get(key) and source.get(key):
            target[key] = source[key]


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
    credits = number(entry.get('creditsRemaining'))
    if credits is None and isinstance(usage_body, dict):
        credits = number(usage_body.get('creditsRemaining'))
    if credits is not None and 0 <= credits <= 1e12:
        result['creditsRemaining'] = round(float(credits), 2)
    for source in (usage_body, entry):
        count = remaining_resets(source)
        if count is not None:
            result['resetCount'] = count
            break
    for source in (usage_body, entry):
        reset_exp = remaining_reset_expiry(source, now=now)
        if reset_exp is not None:
            result['resetExpiresAt'] = reset_exp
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
        tokens = int(raw_tokens) if number(raw_tokens) is not None and 0 <= raw_tokens <= 10**14 else 0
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
    return [merged[k] for k in sorted(merged.keys())[-HISTORY_DAYS:]]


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


def _codexbar_antigravity(home, now):
    bundled = Path('/Applications/Notch Harbor.app/Contents/Helpers/CodexBarCLI')
    local = home / 'Library/Application Support/Notch Harbor/Helpers/CodexBarCLI'
    binary = bundled if bundled.is_file() else local
    if not binary.is_file():
        return None
    profile = AGY_NO_BROWSER_PROFILE
    if binary == bundled:
        profile = profile.replace('(subpath "/Applications")',
                                  '(require-all (subpath "/Applications") (require-not (literal '
                                  + json.dumps(str(binary)) + ')))')
    env = _system_proxy_env()
    env['BROWSER'] = '/usr/bin/false'
    env['PATH'] = '/opt/homebrew/bin:/usr/local/bin:' + env.get('PATH', os.defpath)
    result = subprocess.run(['/usr/bin/sandbox-exec', '-p', profile, str(binary), 'usage',
                             '--provider', 'antigravity', '--source', 'cli', '--json'],
                            capture_output=True, timeout=45, env=env)
    if result.returncode or len(result.stdout) > 262144:
        return None
    for item in json.loads(result.stdout):
        if item.get('provider') == 'antigravity' and item.get('source') == 'cli':
            received = time.time()
            entry = widget_provider(item, received)
            if entry and entry['windows'] and received - entry['updatedAt'] < 1800:
                return entry
    return None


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
                        plan_info.get('planDisplayName'),
                        plan_info.get('displayName'),
                        plan_info.get('planName'),
                        plan_info.get('teamsTier'),
                        user_tier.get('displayName'),
                        user_tier.get('name'),
                        user_tier.get('id'),
                        plan_status.get('planName'),
                        user_status.get('subscriptionTier'),
                        user_status.get('tierName'),
                        user_status.get('planName'),
                    ) if (p := _normalize_plan_name(raw_plan)) is not None),
                    None
                )
                if plan_name is None:
                    for sub in (plan_status, user_tier):
                        if sub:
                            plan_name = _extract_google_plan_from_text(json.dumps(sub, ensure_ascii=False))
                            if plan_name:
                                break

                # Extract non-secret user display profile (name, email, avatar)
                user_info = user_status.get('userInfo') if isinstance(user_status.get('userInfo'), dict) else {}
                acc_name = clean_label(user_status.get('name') or user_info.get('name') or user_info.get('displayName'), 120)
                acc_email = _clean_email(user_status.get('email') or user_info.get('email'))
                acc_avatar = _clean_avatar_url(
                    user_status.get('profilePictureUrl') or user_status.get('avatarUrl')
                    or user_info.get('profilePictureUrl') or user_info.get('picture') or user_info.get('avatarUrl')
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
                    elif 'gemini' in lower_lbl:
                        if gemini_best is None or rem_pct < gemini_best[0]:
                            gemini_best = (rem_pct, reset_ts, label)

                windows = []
                if gemini_best is not None:
                    windows.append(dict(
                        usedPercent=round(100.0 - gemini_best[0], 2),
                        resetsAt=gemini_best[1],
                        label='Gemini',
                    ))
                if claude_best is not None:
                    windows.append(dict(
                        usedPercent=round(100.0 - claude_best[0], 2),
                        resetsAt=claude_best[1],
                        label='Claude / GPT',
                    ))

                if windows or plan_name:
                    result = dict(id='antigravity', updatedAt=now, windows=windows)
                    if plan_name:
                        result['planName'] = plan_name
                    if acc_name:
                        result['accountName'] = acc_name
                    if acc_email:
                        result['accountEmail'] = acc_email
                    if acc_avatar:
                        result['accountAvatarURL'] = acc_avatar
                    return [result]
    return []


def _quota_json(url, token, payload=None, extra_header=None):
    # Pass the bearer only on stdin. Do not follow redirects or start a browser.
    if not isinstance(token, str) or not re.fullmatch(r'[A-Za-z0-9._~+/=-]+', token):
        return None
    args = ['/usr/bin/curl', '-qsSf', '--max-time', '12', '--max-filesize', '262144',
            '--config', '-', '--header', 'Content-Type: application/json']
    if extra_header:
        args.extend(['--header', extra_header])
    if payload is not None:
        args.extend(['--data-binary', json.dumps(payload)])
    res = subprocess.run(args + [url], input=f'header = "Authorization: Bearer {token}"\n',
                         capture_output=True, text=True, env=_system_proxy_env(), timeout=14)
    return json.loads(res.stdout) if res.returncode == 0 else None


def _claude_subscription(home, now):
    settings = home / '.claude/settings.json'
    overrides = json.loads(settings.read_text()).get('env', {}) if settings.is_file() else {}
    base = os.environ.get('ANTHROPIC_BASE_URL') or overrides.get('ANTHROPIC_BASE_URL', '')
    if base.rstrip('/') in ('https://api.deepseek.com', 'https://api.deepseek.com/anthropic'):
        # DeepSeek balance is already tracked by its own dedicated DeepSeek card;
        # do not mirror it onto the Claude card.
        return None
    if base and base.rstrip('/') != 'https://api.anthropic.com':
        return None
    # Restrict Keychain lookup to this provider and disallow background prompts.
    import ctypes as ct
    sec = ct.CDLL('/System/Library/Frameworks/Security.framework/Security')
    previous = ct.c_ubyte()
    if sec.SecKeychainGetUserInteractionAllowed(ct.byref(previous)) or sec.SecKeychainSetUserInteractionAllowed(0):
        return None
    ptr = ct.c_void_p()
    size = ct.c_uint32()
    service = b'Claude Code-credentials'
    try:
        status = sec.SecKeychainFindGenericPassword(None, len(service), service, 0, None,
                                                    ct.byref(size), ct.byref(ptr), None)
        if status or not 0 < size.value <= 65536:
            return None
        creds = json.loads(ct.string_at(ptr, size.value)).get('claudeAiOauth') or {}
    finally:
        if ptr.value:
            sec.SecKeychainItemFreeContent(None, ptr)
        sec.SecKeychainSetUserInteractionAllowed(previous.value)
    result = _quota_json('https://api.anthropic.com/api/oauth/usage', creds.get('accessToken'),
                         extra_header='anthropic-beta: oauth-2025-04-20')
    if not isinstance(result, dict):
        return None
    windows = []
    for key, minutes in [('five_hour', 300), ('seven_day', 10080)]:
        item = result.get(key) or {}
        used = number(item.get('utilization'))
        if used is not None and 0 <= used <= 100:
            windows.append(dict(usedPercent=used, windowMinutes=minutes, resetsAt=snapshot_time(item.get('resets_at'))))
    if windows:
        entry = dict(id='claude', updatedAt=now, windows=windows)
        plan = _normalize_plan_name(creds.get('subscriptionType'))
        if plan:
            entry['planName'] = plan
        return entry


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
            if cached.get('version') == 2 and 0 <= now - checked and (now < retry_after or now - checked < 90):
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

    plan_name = None
    project_id = None
    windows = []

    try:
        project_id = os.environ.get('GOOGLE_CLOUD_PROJECT') or os.environ.get('GOOGLE_CLOUD_PROJECT_ID')
        metadata = dict(ideType='IDE_UNSPECIFIED', platform='PLATFORM_UNSPECIFIED', pluginType='GEMINI')
        registration = dict(metadata=metadata)
        if project_id:
            registration['cloudaicompanionProject'] = metadata['duetProject'] = project_id
        body1 = _quota_json('https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist', token,
                            registration)
        if isinstance(body1, dict):
            project_id = body1.get('cloudaicompanionProject') or project_id
            tier = body1.get('paidTier') or body1.get('currentTier') or {}
            plan_name = _normalize_plan_name(tier.get('name')) or _normalize_plan_name(tier.get('id'))
            if plan_name is None and isinstance(body1.get('paidTier'), dict):
                plan_name = _normalize_plan_name(body1['paidTier'].get('name')) or _normalize_plan_name(body1['paidTier'].get('id'))
    except Exception:
        pass

    try:
        q_payload = {'project': project_id} if isinstance(project_id, str) and project_id else {}
        body2 = _quota_json('https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota', token, q_payload)
        if isinstance(body2, dict):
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
                elif 'pro' in mid:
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
        _merge_profile(entry, _decode_jwt_profile(creds.get('id_token') if isinstance(creds, dict) else None))

    try:
        cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = cache_path.with_name(cache_path.name + '.' + uuid.uuid4().hex + '.tmp')
        fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, 'w') as stream:
            json.dump({'version': 2, 'checkedAt': now, 'retryAfter': now + (90 if entry else 300), 'entry': entry}, stream)
        tmp.replace(cache_path)
    except OSError:
        pass
    return entry


def _read_codex_account_limits(home):
    env = _system_proxy_env()
    env['PATH'] = '/opt/homebrew/bin:/usr/local/bin:' + env.get('PATH', os.defpath)
    binary = shutil.which('codex', path=env['PATH'])
    if not binary:
        return None
    proc = subprocess.Popen([binary, 'app-server', '--listen', 'stdio://'], cwd=home,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, env=env)
    def send(message):
        proc.stdin.write(json.dumps(message).encode() + b'\n')
        proc.stdin.flush()
    try:
        send(dict(id=1, method='initialize', params=dict(
            clientInfo=dict(name='notch_harbor', title='Notch Harbor', version='1'),
            capabilities=dict(experimentalApi=True))))
        pending = b''
        deadline = time.monotonic() + 24
        while time.monotonic() < deadline:
            if not select.select([proc.stdout], [], [], max(0, deadline-time.monotonic()))[0]:
                break
            chunk = os.read(proc.stdout.fileno(), 65536)
            if not chunk or len(pending) > 1048576:
                break
            pending += chunk
            while b'\n' in pending:
                line, pending = pending.split(b'\n', 1)
                msg = json.loads(line)
                if msg.get('id') == 1 and 'result' in msg:
                    send(dict(method='initialized'))
                    send(dict(id=2, method='account/rateLimits/read', params={}))
                elif msg.get('id') == 2:
                    return (msg.get('result') or {}).get('rateLimits')
    finally:
        proc.stdin.close()
        proc.stdout.close()
        proc.terminate()
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def _decode_jwt_claims(token):
    """Decode local OIDC JWT claims without network calls or secret leakage."""
    if not isinstance(token, str):
        return {}
    parts = token.split('.')
    if len(parts) < 2:
        return {}
    payload_b64 = parts[1]
    if not payload_b64 or len(payload_b64) > 32768:
        return {}
    pad = (-len(payload_b64)) % 4
    try:
        raw = base64.urlsafe_b64decode(payload_b64 + ('=' * pad))
        claims = json.loads(raw.decode('utf-8', errors='ignore'))
    except (ValueError, TypeError):
        return {}
    return claims if isinstance(claims, dict) else {}


def _codex_subscription_expiry(tokens, account_id, account_header, now):
    """Resolve Codex subscription renewal/expiry timestamp as the reset credit expiration."""
    if isinstance(tokens, dict):
        claims = _decode_jwt_claims(tokens.get('id_token'))
        auth_claim = claims.get('https://api.openai.com/auth')
        if isinstance(auth_claim, dict):
            epoch = _valid_expiry_epoch(auth_claim.get('chatgpt_subscription_active_until'), now=now)
            if epoch is not None and epoch > now:
                return epoch
        access_token = tokens.get('access_token')
        if isinstance(access_token, str) and access_token:
            query = ('?account_id=' + account_id) if re.fullmatch(r'[A-Za-z0-9_-]{1,128}', account_id or '') else ''
            sub = _quota_json(
                'https://chatgpt.com/backend-api/subscriptions' + query,
                access_token,
                extra_header=account_header,
            )
            if isinstance(sub, dict):
                ent = sub.get('entitlement') if isinstance(sub.get('entitlement'), dict) else {}
                for cand in (sub.get('active_until'), ent.get('renews_at'), ent.get('expires_at')):
                    epoch = _valid_expiry_epoch(cand, now=now)
                    if epoch is not None:
                        return epoch
    return None


def _codex_account_snapshot(home, now):
    # The account endpoint also returns reset credits that older app-server versions omit.
    try:
        auth_path = home / '.codex/auth.json'
        if auth_path.is_file() and not auth_path.is_symlink():
            auth = json.loads(auth_path.read_bytes())
            tokens = auth.get('tokens') or {}
            jwt_profile = _decode_jwt_profile(tokens.get('id_token'))
            account = tokens.get('account_id') or ''
            account_header = 'ChatGPT-Account-Id: ' + account if re.fullmatch(r'[A-Za-z0-9_-]{1,128}', account) else None
            body = _quota_json('https://chatgpt.com/backend-api/wham/usage',
                               tokens.get('access_token'), extra_header=account_header)
            if isinstance(body, dict):
                limits = body.get('rate_limit') or {}
                result = dict(updatedAt=now, planType=body.get('plan_type'))
                _merge_profile(result, jwt_profile)
                if 'accountEmail' not in result:
                    email = _clean_email(body.get('email'))
                    if email:
                        result['accountEmail'] = email
                for name in ('primary', 'secondary'):
                    bucket = limits.get(name + '_window') or {}
                    seconds = number(bucket.get('limit_window_seconds'))
                    result[name] = window(dict(used_percent=bucket.get('used_percent'),
                                               window_minutes=seconds / 60 if seconds else None,
                                               resets_at=bucket.get('reset_at')))
                if result['primary'] or result['secondary']:
                    count = remaining_resets(body)
                    if count is not None:
                        result['resetCount'] = count
                    reset_exp = remaining_reset_expiry(body, now=now)
                    if reset_exp is None and (count or 0) > 0:
                        reset_exp = _codex_subscription_expiry(tokens, account, account_header, now)
                    if reset_exp is not None:
                        result['resetExpiresAt'] = reset_exp
                    return result
    except (OSError, ValueError, TypeError, AttributeError, subprocess.TimeoutExpired):
        pass
    raw = _read_codex_account_limits(home) or {}
    entry = dict(updatedAt=now, planType=raw.get('planType'))
    for name in ('primary', 'secondary'):
        w = raw.get(name) or {}
        entry[name] = window(dict(used_percent=w.get('usedPercent'),
                                  window_minutes=w.get('windowDurationMins'),
                                  resets_at=w.get('resetsAt')))
    if not (entry['primary'] or entry['secondary']):
        entry = None
    elif remaining_resets(raw) is not None:
        entry['resetCount'] = remaining_resets(raw)
        reset_exp = remaining_reset_expiry(raw, now=now)
        if reset_exp is not None:
            entry['resetExpiresAt'] = reset_exp
    return entry


def _cached_native_snapshot(home, now, provider, collect):
    if home != Path.home() or os.environ.get('NOTCH_HARBOR_DISABLE_CLI_POLL') == '1':
        return None
    path = home / '.multiagent-notch' / (provider + '-account-usage.json')
    try:
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd = os.open(path.with_suffix('.lock'), os.O_NOFOLLOW | os.O_CREAT | os.O_RDWR, 0o600)
        with os.fdopen(fd, 'r+') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                # Cache replacement is atomic. Other readers can keep showing
                # the last observation while this provider is refreshing.
                try:
                    previous = json.loads(path.read_bytes()).get('entry') or {}
                    if 0 <= now - previous.get('updatedAt', 0) < 1800:
                        return previous
                except (OSError, ValueError, TypeError, AttributeError, OverflowError, RecursionError):
                    pass
                return None
            cached = {}
            try:
                cached = json.loads(path.read_text())
                if 0 <= now - cached['checkedAt'] < 120:
                    return cached.get('entry')
            except (OSError, ValueError, KeyError, TypeError):
                pass
            try:
                entry = collect(home, now)
            except (OSError, ValueError, subprocess.TimeoutExpired):
                entry = None
            if entry is None and isinstance(cached, dict):
                previous = cached.get('entry') or {}
                if 0 <= now - previous.get('updatedAt', 0) < 1800:
                    entry = previous
            temp = path.with_suffix('.' + uuid.uuid4().hex)
            with os.fdopen(os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), 'w') as out:
                json.dump(dict(checkedAt=now, entry=entry), out)
            temp.replace(path)
            return entry
    except (OSError, ValueError, TypeError, AttributeError):
        return None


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
                        if parsed is not None and now - parsed['updatedAt'] <= 86400 and (parsed['id'] not in entries or
                                parsed['updatedAt'] > entries[parsed['id']]['updatedAt']):
                            entries[parsed['id']] = parsed
    except (OSError, ValueError, RecursionError):
        pass

    for parsed in _read_local_override_usage(home, now):
        pid = parsed['id']
        if pid not in entries or parsed['updatedAt'] >= entries[pid]['updatedAt']:
            entries[pid] = parsed

    cli = _cached_native_snapshot(home, now, 'antigravity-cli', _codexbar_antigravity)
    if cli and cli['updatedAt'] >= entries.get('antigravity', {}).get('updatedAt', 0):
        entries['antigravity'] = dict(entries.get('antigravity', {}), **cli)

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
                _merge_profile(existing, parsed)

    if 'antigravity' not in entries:
        for parsed in _poll_codexbar_gemini(home, now):
            pid = parsed['id']
            if pid not in entries or parsed['updatedAt'] >= entries[pid]['updatedAt']:
                entries[pid] = parsed

    # A selected web account has its own windows, tier and freshness.
    web_path = home / '.multiagent-notch/gemini-web.json'
    web_selected = web_path.is_file()
    # Probe user-authorized Gemini CLI OAuth credentials (~/.gemini/oauth_creds.json)
    if not web_selected and (home == Path.home() or 'gemini' not in entries):
        gem_oauth = _poll_gemini_oauth_quota(home, now)
        if gem_oauth is not None:
            existing = entries.get('gemini')
            if existing is None:
                entries['gemini'] = gem_oauth
            else:
                if gem_oauth.get('windows') and gem_oauth['updatedAt'] >= existing.get('updatedAt', 0):
                    existing['windows'] = gem_oauth['windows']
                    existing['updatedAt'] = max(existing.get('updatedAt', 0), gem_oauth['updatedAt'])
                if gem_oauth.get('planName') and gem_oauth['updatedAt'] >= existing.get('updatedAt', 0):
                    existing['planName'] = gem_oauth['planName']

    claude = _cached_native_snapshot(home, now, "claude", _claude_subscription)
    if claude and claude["updatedAt"] >= entries.get("claude", {}).get("updatedAt", 0):
        entries['claude'] = claude if claude.get('billing') else dict(entries.get('claude', {}), **claude)

    live_codex = _cached_native_snapshot(home, now, "codex", _codex_account_snapshot)
    if live_codex and (not codex_snapshot or live_codex["updatedAt"] >= codex_snapshot["updatedAt"]):
        codex_snapshot = live_codex
    if codex_snapshot is not None:
        existing = entries.get('codex', {})
        merged_codex = dict(existing, id='codex')
        if not existing.get('windows') or codex_snapshot['updatedAt'] > existing.get('updatedAt', 0):
            merged_codex['updatedAt'] = codex_snapshot['updatedAt']
            merged_codex['windows'] = [w for key in ('primary', 'secondary')
                                       if (w := codex_snapshot.get(key)) is not None]
        if 'resetCount' in codex_snapshot and codex_snapshot['updatedAt'] >= existing.get('updatedAt', 0):
            merged_codex['resetCount'] = codex_snapshot['resetCount']
        if 'resetExpiresAt' in codex_snapshot and codex_snapshot['updatedAt'] >= existing.get('updatedAt', 0):
            merged_codex['resetExpiresAt'] = codex_snapshot['resetExpiresAt']
        # Live rate_limits.plan_type from Codex's own session log is authoritative.
        plan_from_snap = _normalize_plan_name(codex_snapshot.get('planType'))
        if plan_from_snap:
            merged_codex['planName'] = plan_from_snap
        _merge_profile(merged_codex, codex_snapshot)
        entries['codex'] = merged_codex

    if web_selected:
        entries.pop('gemini', None)
        try:
            if not web_path.is_symlink() and web_path.stat().st_size <= 4096:
                web = json.loads(web_path.read_bytes())
                if web.get('id') == 'gemini' and web.get('windows') and 0 <= now - web['updatedAt'] <= 900:
                    entries['gemini'] = web
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            pass
    _enrich_local_history(home, now, entries)
    # DeepSeek balance is queried directly by the app with its own Keychain credential.
    # Only forward local token / estimated cost / daily activity stats from the bridge.
    result = []
    for key, entry in entries.items():
        if key == 'deepseek':
            sanitized = {k: v for k, v in entry.items() if k != 'billing'}
            sanitized['windows'] = []
            if any(sanitized.get(k) for k in ('localTokens30Days', 'tokens1Day', 'tokensAllTime', 'dailyActivity')):
                result.append(sanitized)
        else:
            result.append(entry)
    return result


def _load_local_history_cache(home, now):
    cache_path = home / '.multiagent-notch/token-history-cache.json'
    projects = {}
    agy_memo = {}
    today = datetime.fromtimestamp(now).date().isoformat()
    zone = [*time.tzname, time.timezone, time.altzone]
    try:
        if not cache_path.is_symlink() and cache_path.is_file():
            info = cache_path.stat()
            if info.st_uid == os.getuid() and info.st_size <= 1_048_576:
                cached = json.loads(cache_path.read_text())
                if (isinstance(cached, dict) and cached.get('version') == HISTORY_CACHE_VERSION
                        and cached.get('day') == today and cached.get('zone') == zone):
                    if isinstance(cached.get('projects'), dict):
                        projects = cached['projects']
                    if isinstance(cached.get('antigravitySources'), dict):
                        agy_memo = cached['antigravitySources']
                    stamp = number(cached.get('checkedAt'))
                    data = cached.get('data')
                    if stamp is not None and 0 <= now - stamp < HISTORY_CACHE_SECONDS and isinstance(data, dict):
                        return data
    except (OSError, ValueError, TypeError, RecursionError):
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
                    # Thread totals have no daily attribution. A new turn updates the
                    # thread timestamp but must not move its entire lifetime usage to today.
                    data['codex'] = dict(tokensAllTime=t_all)
                finally:
                    con.close()
    except (OSError, sqlite3.Error, ValueError, TypeError):
        pass

    def _merge_daily_hist(base, extra):
        if not extra:
            return base
        if not base:
            return dict(extra)
        merged = dict(base)
        merged_days = {pt['dayKey']: dict(pt) for pt in merged.get('daily') or []}
        for pt in extra.get('daily') or []:
            dk = pt['dayKey']
            if dk not in merged_days or pt.get('tokens', 0) > merged_days[dk].get('tokens', 0):
                merged_days[dk] = dict(pt)
            elif pt.get('costUSD') and not merged_days[dk].get('costUSD'):
                merged_days[dk]['costUSD'] = pt['costUSD']
        if merged_days:
            merged['daily'] = [merged_days[k] for k in sorted(merged_days.keys())[-HISTORY_DAYS:]]
        for k in ('tokensAllTime', 'tokens1Day', 'tokens30Days'):
            if k in extra:
                merged[k] = max(int(merged.get(k) or 0), int(extra.get(k) or 0))
        if extra.get('planName') and not merged.get('planName'):
            merged['planName'] = extra['planName']
        return merged

    def _read_codexbar_memo(prefix):
        memo_dir = home / 'Library/Caches/CodexBar/cost-usage'
        if memo_dir.is_symlink() or not memo_dir.is_dir():
            return None
        try:
            candidates = sorted(
                (p for p in memo_dir.iterdir() if p.name.startswith(prefix) and p.name.endswith('.report-memo.json') and not p.is_symlink()),
                key=lambda p: p.lstat().st_mtime,
                reverse=True,
            )
        except OSError:
            return None
        for memo_path in candidates[:2]:
            try:
                m_info = memo_path.lstat()
                if stat.S_ISREG(m_info.st_mode) and m_info.st_uid == os.getuid() and m_info.st_size <= 4_194_304:
                    memo = json.loads(memo_path.read_text())
                    rep = memo.get('report') if isinstance(memo, dict) else None
                    if isinstance(rep, dict):
                        summary = rep.get('summary') if isinstance(rep.get('summary'), dict) else {}
                        daily = _parse_daily_usage(rep.get('data'))
                        res = dict(daily=daily)
                        t_all = summary.get('totalTokens')
                        c_all = number(summary.get('totalCostUSD'))
                        if type(t_all) is int and 0 < t_all <= 10**15:
                            res['tokensAllTime'] = t_all
                        if c_all is not None and 0 <= c_all <= 1e9:
                            res['totalCostUSD'] = round(float(c_all), 4)
                        if daily or 'tokensAllTime' in res:
                            return res
            except (OSError, ValueError, TypeError):
                continue
        return None

    # 1b. Codex local ~/.codex/sessions + archived_sessions daily token & cost rollup + CodexBar memo
    codex_memo = _read_codexbar_memo('codex-')
    codex_sessions = _scan_codex_history(home, now)
    codex_merged = _merge_daily_hist(data.get('codex'), codex_memo)
    codex_merged = _merge_daily_hist(codex_merged, codex_sessions)
    if codex_merged:
        data['codex'] = codex_merged

    # 2. Claude CodexBar cost-usage report memo + local ~/.claude/projects jsonl & stats-cache rollup
    claude_hist = _read_codexbar_memo('claude-')
    local_claude_hist, local_deepseek_hist = _scan_claude_history(home, now, memo=projects)
    claude_hist = _merge_daily_hist(claude_hist, local_claude_hist)
    if claude_hist:
        data['claude'] = claude_hist
    if local_deepseek_hist:
        data['deepseek'] = local_deepseek_hist

    # 3. Antigravity (agy) local brain transcript & session activity rollup (numeric only)
    agy_hist = _scan_antigravity_history(home, now, memo=agy_memo)

    # 4. Gemini CLI local session activity rollup (numeric only)
    gem_hist = _scan_gemini_history(home, now)
    if gem_hist:
        data['gemini'] = gem_hist
        # 将 Gemini CLI 历史按天合并到 Antigravity（统一 Google/AGY 标签页）热力图，避免历史缺失
        if agy_hist:
            merged_days = {pt['dayKey']: dict(pt) for pt in agy_hist.get('daily') or []}
            for pt in gem_hist.get('daily') or []:
                dk = pt['dayKey']
                if dk in merged_days:
                    merged_days[dk]['tokens'] = min(10**14, merged_days[dk].get('tokens', 0) + pt.get('tokens', 0))
                    if pt.get('costUSD'):
                        merged_days[dk]['costUSD'] = round((merged_days[dk].get('costUSD') or 0.0) + pt['costUSD'], 4)
                else:
                    merged_days[dk] = dict(pt)
            agy_hist = dict(agy_hist)
            agy_hist['daily'] = [merged_days[k] for k in sorted(merged_days.keys())[-HISTORY_DAYS:]]
        else:
            agy_hist = dict(gem_hist)
    if agy_hist:
        data['antigravity'] = agy_hist

    if data:
        try:
            cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            tmp = cache_path.with_name(cache_path.name + '.' + uuid.uuid4().hex + '.tmp')
            fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, 'w') as stream:
                json.dump({'version': HISTORY_CACHE_VERSION, 'checkedAt': now, 'day': today, 'zone': zone,
                           'projects': projects, 'antigravitySources': agy_memo, 'data': data}, stream, separators=(',', ':'))
            tmp.replace(cache_path)
        except OSError:
            pass
    return data


def _pb_read_varint(buf, i):
    v = 0
    s = 0
    n = len(buf)
    while i < n:
        b = buf[i]
        i += 1
        v |= (b & 0x7F) << s
        if not (b & 0x80):
            return v, i
        s += 7
        if s > 63:
            return None, n
    return None, n


def _pb_parse_fields(buf, max_fields=256):
    if not buf:
        return []
    i = 0
    n = len(buf)
    out = []
    while i < n and len(out) < max_fields:
        key, i = _pb_read_varint(buf, i)
        if key is None:
            return None
        field = key >> 3
        wire = key & 7
        if field == 0:
            return None
        if wire == 0:
            val, i = _pb_read_varint(buf, i)
            if val is None:
                return None
            out.append((field, 0, val))
        elif wire == 1:
            if i + 8 > n:
                return None
            out.append((field, 1, buf[i:i + 8]))
            i += 8
        elif wire == 2:
            ln, i = _pb_read_varint(buf, i)
            if ln is None or i + ln > n:
                return None
            out.append((field, 2, buf[i:i + ln]))
            i += ln
        elif wire == 5:
            if i + 4 > n:
                return None
            out.append((field, 5, buf[i:i + 4]))
            i += 4
        else:
            return None
    return out


def _pb_extract_timestamp(blob):
    fields = _pb_parse_fields(blob)
    if not fields:
        return None
    for f, w, v in fields:
        if f == 1 and w == 0 and 1_500_000_000 <= v <= 2_500_000_000:
            return float(v)
    return None


def _pb_extract_gen_model_mapping(blob):
    """Extract only (model_enum -> model_id) from Antigravity gen_metadata without reading prompt text."""
    out = {}
    if not blob:
        return out
    i = 0
    n = len(blob)
    while i < n:
        key, i = _pb_read_varint(blob, i)
        if key is None:
            break
        f, w = key >> 3, key & 7
        if f == 0:
            break
        if w == 0:
            _, i = _pb_read_varint(blob, i)
        elif w == 1:
            i += 8
        elif w == 5:
            i += 4
        elif w == 2:
            ln, i = _pb_read_varint(blob, i)
            if ln is None or i + ln > n:
                break
            sub = blob[i:i + ln]
            i += ln
            if f == 3:
                sf_list = _pb_parse_fields(sub) or []
                me = None
                mn = None
                for sf, sw, sv in sf_list:
                    if sf == 1 and sw == 0:
                        me = sv
                    elif sf == 28 and sw == 2:
                        s = sv.decode('utf-8', 'ignore').strip()
                        if s and len(s) <= 80 and all(32 <= ord(c) < 127 for c in s):
                            mn = s
                if me is not None and mn:
                    out[me] = mn
            elif f == 1 and ln > 0:
                # Tail slice of f1 holds f17 (usage with model_enum) and f19/f21 (model string)
                tail = sub[-min(len(sub), 4096):]
                m_str = re.search(rb'\x9a\x01[\x01-\x50]([a-z0-9._-]{4,64})', tail)
                m_enum = None
                for em in re.finditer(rb'\x8a\x01.{2,64}\x12.{1,8}\x08([\x80-\xff]{1,3}[\x00-\x7f])', tail, re.S):
                    val, _ = _pb_read_varint(em.group(1), 0)
                    if val and 100 <= val <= 100_000:
                        m_enum = val
                        break
                if m_enum is not None and m_str:
                    mn = m_str.group(1).decode('utf-8', 'ignore')
                    if mn and all(32 <= ord(c) < 127 for c in mn):
                        out.setdefault(m_enum, mn)
        else:
            break
    return out


# Store the public pricing category only, never a raw model or a conversation.
_PRICE_USD = {
    'claude-opus': (5.00, 25.00, 0.50, 6.25),
    'claude-haiku': (0.80, 4.00, 0.08, 1.00),
    'claude-sonnet': (3.00, 15.00, 0.30, 3.75),
    'flash-lite': (0.10, 0.40, 0.025, 0.125),
    'flash': (0.30, 2.50, 0.075, 0.375),
    'deepseek-reasoner': (0.55, 2.19, 0.14, 0.55),
    'deepseek-chat': (0.27, 1.10, 0.07, 0.27),
    'gemini': (1.25, 10.00, 0.3125, 1.5625),
    'gpt-5': (2.50, 10.00, 0.25, 2.50),
}


def _price_key(model_name):
    m = model_name.strip().lower() if isinstance(model_name, str) else ''
    if not m or m.startswith('enum:'):
        return None
    if 'claude' in m:
        return 'claude-opus' if 'opus' in m else ('claude-haiku' if 'haiku' in m else 'claude-sonnet')
    if 'flash-lite' in m or (m.startswith('gemini') and m.endswith('-low')):
        return 'flash-lite'
    if 'flash' in m:
        return 'flash'
    if 'deepseek' in m:
        return 'deepseek-reasoner' if 'reasoner' in m or 'r1' in m else 'deepseek-chat'
    if 'gemini' in m:
        return 'gemini'
    return 'gpt-5' if m.startswith(('gpt-5', 'o3', 'o4')) else None


def _estimate_model_cost_usd(model_name, input_tokens, output_tokens, cache_read_tokens=0, cache_write_tokens=0):
    """Reference USD per million tokens, unknown model prices stay unknown."""
    rates = _PRICE_USD.get(_price_key(model_name))
    if rates is None:
        return None
    in_r, out_r, cr_r, cw_r = rates
    cost = (
        max(0, int(input_tokens)) * in_r
        + max(0, int(output_tokens)) * out_r
        + max(0, int(cache_read_tokens)) * cr_r
        + max(0, int(cache_write_tokens)) * cw_r
    ) / 1_000_000.0
    return cost if math.isfinite(cost) and cost >= 0 else None


def _history_revision(st):
    return [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns]


def _open_history_database(path, revision, wal_stamp):
    """Read active WAL files normally. An isolated snapshot handles closed WAL archives."""
    uri = path.absolute().as_uri()
    con = None
    try:
        con = sqlite3.connect(uri + '?mode=ro', uri=True, timeout=0.4)
        # Sidecars are often opened lazily, on the first query.
        con.execute('SELECT 1 FROM sqlite_master LIMIT 1').fetchone()
    except sqlite3.OperationalError as error:
        if con is not None:
            con.close()
        if wal_stamp is not None or 'unable to open database file' not in str(error).lower():
            raise
    except BaseException:
        if con is not None:
            con.close()
        raise
    else:
        return con

    def standalone():
        if _history_revision(path.lstat()) != revision:
            return False
        for ext in ('-wal', '-shm', '-journal'):
            try:
                os.lstat(str(path) + ext)
            except FileNotFoundError:
                continue
            return False
        return True

    if not standalone():
        raise OSError("Conversation database in transition")
    # A read-only SQLite connection may still need to create missing WAL files.
    # Never mark a live, writable source immutable. Clone to a private 0700
    # directory on macOS and unlink the clone as soon as SQLite holds its fd.
    import tempfile
    with tempfile.TemporaryDirectory(prefix='notchharbor-stats-') as folder:
        copy = Path(folder) / 'snapshot.db'
        subprocess.run(['/bin/cp', '-c', str(path), str(copy)], check=True, timeout=3,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if not standalone() or copy.is_symlink() or copy.stat().st_size != revision[2]:
            raise OSError("Conversation database changed during snapshot")
        con = sqlite3.connect(copy.as_uri() + '?mode=ro&immutable=1', uri=True, timeout=0.4)
        try:
            copy.unlink()
        except BaseException:
            con.close()
            raise
        return con


def _antigravity_sources(home, cutoff, now):
    """Only reuse totals if *both* sources (including WAL) are unchanged."""
    db_paths = []
    transcripts = []
    deadline = time.monotonic() + 2.0
    complete = True
    uid = os.getuid()
    for name in ('antigravity', 'antigravity-cli', 'antigravity-ide'):
        root = home / '.gemini' / name
        if root.is_symlink():
            continue
        directory = root / 'conversations'
        if not directory.is_symlink() and directory.is_dir():
            try:
                with os.scandir(directory) as children:
                    for item in children:
                        if time.monotonic() > deadline:
                            complete = False
                            break
                        if not item.name.endswith('.db'):
                            continue
                        st = item.stat(follow_symlinks=False)
                        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid or st.st_size > 268_435_456:
                            continue
                        try:
                            wal = os.lstat(item.path + '-wal')
                            if not stat.S_ISREG(wal.st_mode) or wal.st_uid != uid:
                                continue
                            wal_stamp = _history_revision(wal)
                        except FileNotFoundError:
                            wal_stamp = None
                        db_paths.append((Path(item.path), _history_revision(st), wal_stamp))
            except OSError:
                complete = False
        if name == 'antigravity-ide':
            continue
        brain = root / 'brain'
        if brain.is_symlink() or not brain.is_dir():
            continue
        try:
            with os.scandir(brain) as entries:
                for item in entries:
                    if time.monotonic() > deadline:
                        complete = False
                        break
                    if not item.is_dir(follow_symlinks=False):
                        continue
                    try:
                        transcript = Path(item.path) / '.system_generated/logs/transcript.jsonl'
                        st = transcript.lstat()
                    except FileNotFoundError:
                        continue
                    if (stat.S_ISREG(st.st_mode) and st.st_uid == uid
                            and st.st_mtime >= cutoff and st.st_size <= 33_554_432):
                        transcripts.append((transcript, _history_revision(st)))
        except OSError:
            complete = False
    db_paths.sort(key=lambda item: (-item[1][3], item[0]))
    transcripts.sort(key=lambda item: (-item[1][3], item[0]))
    db_paths, transcripts = db_paths[:1024], transcripts[:1024]
    digest = hashlib.blake2b(digest_size=16)
    digest.update(str((datetime.fromtimestamp(now).date(), time.tzname, time.timezone, time.altzone)).encode())
    for path, *stamps in db_paths + transcripts:
        # Hash names and metadata only. Keep all source paths and messages out
        # of the aggregate checkpoint.
        digest.update(os.fsencode(path))
        digest.update(str(stamps).encode())
    return db_paths, transcripts, digest.hexdigest() if complete else None


def _scan_antigravity_history(home, now, *, memo=None):
    cutoff = now - 366 * 86400
    db_paths, transcripts, signature = _antigravity_sources(home, cutoff, now)
    if memo is not None and signature and memo.get('signature') == signature:
        cached = memo.get('summary')
        if isinstance(cached, dict) and _parse_daily_usage(cached.get('daily')) == cached.get('daily'):
            if all(type(cached.get(k)) is int and cached[k] >= 0
                   for k in ('tokensAllTime', 'tokens1Day', 'tokens30Days')):
                return cached
    if memo is not None:
        memo.clear()
    day_tokens = {}
    day_costs = {}
    seen_resp_ids = set()

    def record(day_key, tokens, cost_usd=None):
        if day_key and tokens > 0:
            day_tokens[day_key] = min(10**14, day_tokens.get(day_key, 0) + int(tokens))
        if day_key and cost_usd is not None and cost_usd >= 0:
            day_costs[day_key] = min(1e9, day_costs.get(day_key, 0.0) + float(cost_usd))

    def stamp_to_day(ts):
        if ts is None or not cutoff <= ts <= now + 86400:
            return None
        return datetime.fromtimestamp(ts).astimezone().strftime('%Y-%m-%d')

    # 1) Primary source: Antigravity Desktop / CLI / IDE SQLite conversation DBs
    db_cache_path = home / '.multiagent-notch/antigravity-db-usage-cache.json'
    db_cache_files = {}
    db_cache_stamp = 0
    zone = [*time.tzname, time.timezone, time.altzone]
    try:
        if not db_cache_path.is_symlink() and db_cache_path.is_file():
            st_c = db_cache_path.lstat()
            if stat.S_ISREG(st_c.st_mode) and st_c.st_uid == os.getuid() and st_c.st_size <= 4_194_304:
                loaded_c = json.loads(db_cache_path.read_text())
                if (isinstance(loaded_c, dict) and loaded_c.get('version') == 1
                        and loaded_c.get('zone', zone) == zone and isinstance(loaded_c.get('files'), dict)):
                    db_cache_files = loaded_c['files']
                    db_cache_stamp = number(loaded_c.get('updatedAt')) or 0
    except (OSError, ValueError, TypeError, RecursionError):
        db_cache_files = {}

    new_db_cache_files = {}
    cache_dirty = False
    global_enum_map = {}

    # Seed enum_to_model from cached DBs first
    for p, _, _ in db_paths:
        c_entry = db_cache_files.get(str(p))
        if isinstance(c_entry, dict) and isinstance(c_entry.get('enumMap'), dict):
            for k, v in c_entry['enumMap'].items():
                try:
                    global_enum_map[int(k)] = str(v)
                except (ValueError, TypeError):
                    pass

    parse_deadline = time.monotonic() + 4.0
    oldest_key = datetime.fromtimestamp(cutoff).date().isoformat()
    tomorrow_key = datetime.fromtimestamp(now + 86400).date().isoformat()
    for dbp, revision, wal_signature in db_paths:
        key = str(dbp)
        mtime_ns = revision[3]
        cached_item = db_cache_files.get(key)
        # Migrate v1 entries in place only if the file and its write-ahead log
        # predate the saved observation. Keep legacy metadata for rollback.
        metadata = dict(mtimeNs=mtime_ns, size=revision[2],
                        wal=[wal_signature[1], wal_signature[3], wal_signature[2]] if wal_signature else None)
        valid = isinstance(cached_item, dict) and isinstance(cached_item.get('records'), list)
        legacy = (valid and 'revision' not in cached_item and 0 < db_cache_stamp <= now + 60
                  and all(cached_item.get(k) == v for k, v in metadata.items())
                  and revision[4] <= db_cache_stamp * 1e9
                  and (not wal_signature or wal_signature[4] <= db_cache_stamp * 1e9))
        metadata.update(revision=revision, walRevision=wal_signature)
        if legacy or (valid and all(cached_item.get(k) == v for k, v in metadata.items())):
            if legacy:
                cached_item = dict(cached_item, **metadata)
                cache_dirty = True
            new_db_cache_files[key] = cached_item
            records = cached_item['records']
        else:
            if time.monotonic() > parse_deadline:
                signature = None
                if isinstance(cached_item, dict) and isinstance(cached_item.get('records'), list):
                    new_db_cache_files[key] = cached_item
                    records = cached_item['records']
                else:
                    continue
            else:
                cache_dirty = True
                records = []
                local_enum_map = {}
                try:
                    con = _open_history_database(dbp, revision, wal_signature)
                    try:
                        # Scan steps.metadata for ModelUsage (f9) + timestamp (f1/f7) + model_enum (f11) + gen_idx (f20.f3)
                        pending_rows = []
                        needed_gen_indices = []
                        for (mb,) in con.execute('SELECT metadata FROM steps WHERE metadata IS NOT NULL'):
                            pf = _pb_parse_fields(mb)
                            if not pf:
                                continue
                            ts = None
                            ublob = None
                            step_enum = None
                            gen_idx = None
                            for f, w, v in pf:
                                if f == 1 and w == 2 and ts is None:
                                    ts = _pb_extract_timestamp(v)
                                elif f == 7 and w == 2:
                                    ts7 = _pb_extract_timestamp(v)
                                    if ts7 is not None:
                                        ts = ts7
                                elif f == 9 and w == 2:
                                    ublob = v
                                elif f == 11 and w == 0:
                                    step_enum = v
                                elif f == 20 and w == 2:
                                    for sf, sw, sv in (_pb_parse_fields(v) or []):
                                        if sf == 3 and sw == 0:
                                            gen_idx = sv
                            if not ublob:
                                continue
                            upf = _pb_parse_fields(ublob)
                            if not upf:
                                continue
                            u = {}
                            resp_id = None
                            for uf, uw, uv in upf:
                                if uw == 0:
                                    u[uf] = uv
                                elif uw == 2 and uf in (7, 11) and not resp_id:
                                    cand_id = uv.decode('utf-8', 'ignore').strip()
                                    if cand_id:
                                        resp_id = cand_id
                            inp = int(u.get(2, 0))
                            out = int(u.get(3, 0))
                            cw = int(u.get(4, 0))
                            cr = int(u.get(5, 0))
                            if inp + out + cw + cr <= 0:
                                continue
                            me = u.get(1) or step_enum
                            dk = stamp_to_day(ts or (mtime_ns / 1e9))
                            if not dk:
                                continue
                            if me is not None and me not in global_enum_map and me not in local_enum_map and gen_idx is not None:
                                needed_gen_indices.append(gen_idx)
                            pending_rows.append((resp_id, dk, me, inp, out, cw, cr))

                        # Only read gen_metadata rows needed for unmapped model enums (first 64KB + tail)
                        if needed_gen_indices:
                            for gidx in set(needed_gen_indices[:32]):
                                grow = con.execute(
                                    'SELECT substr(data, 1, 65536) FROM gen_metadata WHERE idx = ?',
                                    (gidx,),
                                ).fetchone()
                                if grow and grow[0]:
                                    mapped = _pb_extract_gen_model_mapping(grow[0])
                                    local_enum_map.update(mapped)
                                    global_enum_map.update(mapped)
                        elif pending_rows:
                            # Peek latest gen_metadata row cheaply to harvest recent enum names
                            grow = con.execute(
                                'SELECT substr(data, 1, 65536) FROM gen_metadata ORDER BY idx DESC LIMIT 1'
                            ).fetchone()
                            if grow and grow[0]:
                                mapped = _pb_extract_gen_model_mapping(grow[0])
                                local_enum_map.update(mapped)
                                global_enum_map.update(mapped)

                        for resp_id, dk, me, inp, out, cw, cr in pending_rows:
                            m_name = global_enum_map.get(me) or local_enum_map.get(me) or ''
                            records.append([resp_id or '', dk, m_name, inp, out, cw, cr])
                    finally:
                        con.close()
                except (OSError, sqlite3.Error, ValueError, TypeError, OverflowError, RecursionError, subprocess.SubprocessError):
                    signature = None
                    continue

                new_db_cache_files[key] = {
                    **metadata,
                    'enumMap': {str(k): v for k, v in local_enum_map.items()},
                    'records': records,
                }

        for rec in records:
            if not isinstance(rec, list) or len(rec) < 7:
                continue
            resp_id, dk, m_name, inp, out, cw, cr = rec[:7]
            if (not isinstance(resp_id, str) or not isinstance(dk, str) or not oldest_key <= dk <= tomorrow_key
                    or not all(type(v) is int and 0 <= v <= 10**14 for v in (inp, out, cw, cr))):
                continue
            if resp_id:
                if resp_id in seen_resp_ids:
                    continue
                seen_resp_ids.add(resp_id)
            tot = inp + out + cw + cr
            est_cost = _estimate_model_cost_usd(m_name, inp, out, cache_read_tokens=cr, cache_write_tokens=cw)
            record(dk, tot, est_cost)

    if cache_dirty and new_db_cache_files:
        try:
            db_cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            tmp = db_cache_path.with_name(db_cache_path.name + '.' + uuid.uuid4().hex + '.tmp')
            fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, 'w') as stream:
                json.dump({'version': 1, 'updatedAt': now, 'zone': zone, 'files': new_db_cache_files},
                          stream, separators=(',', ':'))
            tmp.replace(db_cache_path)
        except OSError:
            pass

    # 2) Lightweight sessions may have only a transcript. Reconcile request
    # identifiers with the DB, but never put conversation content in the memo.
    deadline = time.monotonic() + 2.0
    for path, revision in transcripts:
        if time.monotonic() > deadline:
            signature = None
            break
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, 'rb') as stream:
                st = os.fstat(fd)
                if (not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid()
                        or revision != _history_revision(st)):
                    signature = None
                    continue
                for line in _snapshot_lines(stream, st.st_size):
                    # Most records are chat or tool output, without usage fields.
                    if b'token' not in line and b'Token' not in line and b'\\u' not in line:
                        continue
                    try:
                        row = json.loads(line)
                    except (ValueError, RecursionError):
                        continue
                    if not isinstance(row, dict):
                        continue
                    tok = None
                    for k in ('totalTokens', 'total_tokens', 'tokens'):
                        v = number(row.get(k))
                        if v is not None and 0 < v <= 10**12:
                            tok = int(v)
                            break
                    if tok is None and isinstance(row.get('usageMetadata'), dict):
                        v = number(row['usageMetadata'].get('totalTokenCount'))
                        if v is not None and 0 < v <= 10**12:
                            tok = int(v)
                    if tok is None:
                        continue
                    rid = row.get('requestId') or row.get('responseId') or row.get('id')
                    if isinstance(rid, str) and rid in seen_resp_ids:
                        continue
                    ts = (snapshot_time(row.get('createdAt') or row.get('timestamp') or row.get('created_at'))
                          or st.st_mtime)
                    dk = stamp_to_day(ts)
                    if dk:
                        if isinstance(rid, str) and rid:
                            seen_resp_ids.add(rid)
                        record(dk, tok)
                if revision != _history_revision(os.fstat(fd)):
                    signature = None
        except OSError:
            signature = None

    result = _daily_token_summary(day_tokens, day_costs, now)
    if signature and result and memo is not None:
        memo.update(signature=signature, summary=result)
    return result


def _daily_token_summary(day_tokens, day_costs, now):
    if not day_tokens:
        return None
    today_dt = datetime.fromtimestamp(now).astimezone()
    today_key = today_dt.strftime('%Y-%m-%d')
    cutoff_30d = (today_dt - timedelta(days=29)).strftime('%Y-%m-%d')
    daily = []
    for k in sorted(day_tokens.keys())[-HISTORY_DAYS:]:
        pt = dict(dayKey=k, tokens=day_tokens[k])
        if k in day_costs and day_costs[k] > 0:
            pt['costUSD'] = round(day_costs[k], 4)
        daily.append(pt)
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
    deadline = time.monotonic() + 0.25
    day_tokens = {}
    day_costs = {}
    scanned = 0

    def record(day_key, tokens, cost_usd=None):
        if day_key and tokens > 0:
            day_tokens[day_key] = min(10**14, day_tokens.get(day_key, 0) + int(tokens))
        if day_key and cost_usd is not None and cost_usd >= 0:
            day_costs[day_key] = min(1e9, day_costs.get(day_key, 0.0) + float(cost_usd))

    def stamp_to_day(ts):
        if ts is None or not cutoff <= ts <= now + 86400:
            return None
        return datetime.fromtimestamp(ts).astimezone().strftime('%Y-%m-%d')

    def consume_message(msg, fallback_dk, seen_ids):
        if not isinstance(msg, dict):
            return
        mid = msg.get('id')
        t_obj = msg.get('tokens')
        if not isinstance(t_obj, dict):
            return
        inp = number(t_obj.get('input')) or 0
        out = number(t_obj.get('output')) or 0
        cached = number(t_obj.get('cached')) or 0
        thoughts = number(t_obj.get('thoughts')) or 0
        tool_tok = number(t_obj.get('tool')) or 0
        tot = number(t_obj.get('total'))
        if tot is None or tot <= 0:
            tot = inp + out + thoughts + tool_tok
        if tot <= 0 or tot > 10**12:
            return
        if isinstance(mid, str) and mid:
            if mid in seen_ids:
                return
            seen_ids.add(mid)
        msg_ts = snapshot_time(msg.get('timestamp') or msg.get('createdAt'))
        dk = stamp_to_day(msg_ts) or fallback_dk
        model = msg.get('model')
        est_cost = _estimate_model_cost_usd(
            model,
            max(0, inp - cached),
            out + thoughts + tool_tok,
            cache_read_tokens=cached,
        )
        record(dk, int(tot), est_cost)

    deadline = time.monotonic() + 2.0
    try:
        for dpath, dirs, fnames in os.walk(root, followlinks=False):
            if time.monotonic() > deadline or scanned >= 1024:
                break
            dirs[:] = [d for d in dirs if not (Path(dpath) / d).is_symlink()]
            if Path(dpath).name != 'chats':
                continue
            for fn in fnames:
                if time.monotonic() > deadline or scanned >= 1024:
                    break
                if not (fn.endswith('.json') or fn.endswith('.jsonl')):
                    continue
                p = Path(dpath) / fn
                try:
                    st = p.lstat()
                    if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_mtime < cutoff:
                        continue
                    scanned += 1
                    fallback_dk = stamp_to_day(st.st_mtime)
                    seen_ids = set()
                    if st.st_size <= 33_554_432:
                        fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                        with os.fdopen(fd, 'rb') as stream:
                            raw = stream.read(33_554_433)
                        if fn.endswith('.json'):
                            obj = json.loads(raw)
                            if isinstance(obj, dict) and isinstance(obj.get('messages'), list):
                                for msg in obj['messages'][:4000]:
                                    consume_message(msg, fallback_dk, seen_ids)
                        else:
                            for line in raw.splitlines()[:4000]:
                                try:
                                    obj = json.loads(line)
                                except ValueError:
                                    continue
                                if not isinstance(obj, dict):
                                    continue
                                if isinstance(obj.get('messages'), list):
                                    for msg in obj['messages'][:4000]:
                                        consume_message(msg, fallback_dk, seen_ids)
                                if isinstance(obj.get('$set'), dict) and isinstance(obj['$set'].get('messages'), list):
                                    for msg in obj['$set']['messages'][:4000]:
                                        consume_message(msg, fallback_dk, seen_ids)
                                consume_message(obj, fallback_dk, seen_ids)
                except (OSError, ValueError, TypeError):
                    continue
    except OSError:
        pass

    return _daily_token_summary(day_tokens, day_costs, now)


def _find_zstd_binary():
    found = shutil.which('zstd')
    if found:
        return found
    for candidate in ('/opt/homebrew/bin/zstd', '/usr/local/bin/zstd', '/usr/bin/zstd'):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def _codex_prefix_signature(stream, size):
    """Bounded change/rotation guard. Never retain raw session bytes."""
    digest = hashlib.blake2b(digest_size=16)
    block = 4096
    for pos in sorted({0, max(0, (size - block) // 2), max(0, size - block)}):
        digest.update(os.pread(stream.fileno(), min(block, size - pos), pos))
    return digest.hexdigest()


def _codex_snapshot_end(stream, size):
    """Cap a cold read, not the lifetime of a growing session. Split at LF."""
    limit = stream.tell() + CODEX_READ_BUDGET
    if size <= limit:
        return size
    # Large session, possibly including a long image/tool output. Back up to a
    # complete record so a later poll can resume without counting it twice.
    pos = limit
    while pos > stream.tell():
        length = min(65536, pos - stream.tell())
        pos -= length
        index = os.pread(stream.fileno(), length, pos).rfind(b'\n')
        if index >= 0:
            return pos + index + 1
    raise OSError("No complete session record in read budget")


def _snapshot_lines(stream, end):
    # An unbounded file iterator can read into the next turn while the current
    # scan is still running. Pin the end, leaving new bytes for the next poll.
    left = end - stream.tell()
    while left > 0:
        line = stream.readline(left)
        if not line:
            raise OSError("Session truncated during scan")
        left -= len(line)
        yield line


def _codex_resume(stream, entry, info, cutoff, now):
    """Only append on the same growing file, at a completed record boundary."""
    if not isinstance(entry, dict) or not isinstance(entry.get('resume'), dict):
        return None
    cursor, size, days = entry['resume'], entry.get('size'), entry.get('days')
    if (type(size) is not int or not 0 < size < info.st_size
            or entry.get('device') != info.st_dev or entry.get('inode') != info.st_ino
            or type(entry.get('mtimeNs')) is not int or entry['mtimeNs'] > info.st_mtime_ns
            or not isinstance(days, dict) or not isinstance(cursor.get('costs'), dict)
            or cursor.get('day') != datetime.fromtimestamp(now).date().isoformat()
            or 'pricing' not in cursor
            or (cursor['pricing'] is not None and (not isinstance(cursor['pricing'], str)
                                                   or cursor['pricing'] not in _PRICE_USD))
            or type(cursor.get('accounted')) is not int or not 0 <= cursor['accounted'] <= 2**64
            or cursor.get('previous') not in (None, cursor['accounted'])
            or (number(cursor.get('oldest')) or 0) < cutoff
            or cursor.get('signature') != _codex_prefix_signature(stream, size)):
        return None
    if not all(isinstance(v, list) and len(v) == 2 and type(v[0]) is int and 0 < v[0] <= 10**14
               for v in days.values()):
        return None
    if not all(k in days and number(v) is not None and 0 <= v <= 1e9 for k, v in cursor['costs'].items()):
        return None
    stream.seek(size)
    return entry


def _parse_codex_stream(stream, fallback_mtime, cutoff, now, *, previous=None, progress=None, end=None):
    # Keep the unrounded day costs for subsequent increments: rounding each
    # small turn would silently discard dozens of sub-cent charges.
    resume = previous['resume'] if previous else {}
    file_days = {k: v[0] for k, v in previous['days'].items()} if previous else {}
    file_costs = dict(resume.get('costs', {}))
    file_plan = previous.get('planName') if previous else None
    session_model = resume.get('pricing', 'gpt-5-codex')
    previous_total = resume.get('previous')
    accounted_total = resume.get('accounted', 0)
    oldest = resume.get('oldest', now)
    can_resume = True
    terminated = True
    lines = stream if end is None else _snapshot_lines(stream, end)
    for line in lines:
        terminated = line.endswith(b'\n')
        if not _CODEX_USAGE_MARKER.search(line):
            continue
        try:
            rec = json.loads(line)
        except (ValueError, UnicodeError, RecursionError):
            continue
        if not isinstance(rec, dict):
            continue
        payload = rec.get('payload') if isinstance(rec.get('payload'), dict) else {}
        m = payload.get('model') or rec.get('model')
        if isinstance(m, str) and m.strip():
            session_model = m.strip()
        rl = payload.get('rate_limits')
        if isinstance(rl, dict):
            cand = _normalize_plan_name(rl.get('plan_type'))
            if cand is not None:
                file_plan = cand
        if payload.get('type') != 'token_count':
            continue
        info = payload.get('info')
        if not isinstance(info, dict):
            continue
        last_u = info.get('last_token_usage') if isinstance(info.get('last_token_usage'), dict) else None
        tot_u = info.get('total_token_usage') if isinstance(info.get('total_token_usage'), dict) else None
        total = tot_u.get('total_tokens') if tot_u else None
        total = total if type(total) is int and 0 <= total <= 2**63 - 1 else None
        # A rate-limit refresh can replay the last increment with a new timestamp.
        # Equal per-request amounts alone cannot identify replays.
        if total is not None and total == previous_total:
            continue
        inp = out = cached = 0
        delta = 0
        if last_u:
            inp = int(number(last_u.get('input_tokens')) or 0)
            cached = int(number(last_u.get('cached_input_tokens')) or 0)
            # Codex copies reasoning_output_tokens from output_tokens_details:
            # it is already part of output_tokens when that total is available.
            output = number(last_u.get('output_tokens'))
            out = int(output if output is not None else number(last_u.get('reasoning_output_tokens')) or 0)
            delta = int(number(last_u.get('total_tokens')) or (inp + out))
        elif total is not None:
            # A decrease with no explicit increment only establishes a new baseline.
            delta = max(0, total - accounted_total)
            inp = delta
        if total is not None:
            previous_total = accounted_total = total
        elif 0 < delta <= 10**12:
            previous_total = None
            accounted_total += delta
        if delta <= 0 or delta > 10**12:
            continue
        ts = snapshot_time(rec.get('timestamp'))
        if not ts:
            ts = fallback_mtime
            can_resume = False  # Later appends change mtime attribution.
        if not cutoff <= ts <= now + 86400:
            if ts > now + 86400:
                can_resume = False
            continue
        oldest = min(ts, oldest)
        dk = datetime.fromtimestamp(ts).astimezone().strftime('%Y-%m-%d')
        file_days[dk] = min(10**14, file_days.get(dk, 0) + delta)
        cost = _estimate_model_cost_usd(session_model, max(0, inp - cached), out, cache_read_tokens=cached)
        if cost is not None and cost >= 0:
            file_costs[dk] = min(1e9, file_costs.get(dk, 0.0) + cost)
    if progress is not None and can_resume and terminated:
        progress.update(day=datetime.fromtimestamp(now).date().isoformat(), oldest=oldest,
                        pricing=_price_key(session_model), costs=file_costs,
                        previous=previous_total, accounted=accounted_total)
    days_out = {}
    for dk, tok in file_days.items():
        days_out[dk] = [tok, round(file_costs.get(dk, 0.0), 4)]
    return days_out, file_plan


def _scan_codex_history(home, now):
    """Scan ~/.codex/sessions & archived_sessions (.jsonl and .jsonl.zst) with per-file incremental cache."""
    roots = [home / '.codex/sessions', home / '.codex/archived_sessions']
    cutoff = now - 366 * 86400
    zstd_bin = _find_zstd_binary()

    cache_path = home / '.multiagent-notch/codex-session-usage-cache.json'
    zone = [*time.tzname, time.timezone, time.altzone]
    cached_files = {}
    try:
        if not cache_path.is_symlink() and cache_path.is_file():
            st_c = cache_path.lstat()
            if stat.S_ISREG(st_c.st_mode) and st_c.st_uid == os.getuid() and st_c.st_size <= 8_388_608:
                loaded = json.loads(cache_path.read_text())
                if (isinstance(loaded, dict) and loaded.get('version') == CODEX_SESSION_CACHE_VERSION
                        and loaded.get('zone', zone) == zone and isinstance(loaded.get('files'), dict)):
                    cached_files = loaded['files']
    except (OSError, ValueError, TypeError, RecursionError):
        cached_files = {}

    files = []
    walk_deadline = time.monotonic() + 1.5
    for root in roots:
        if root.is_symlink() or not root.is_dir():
            continue
        try:
            for dpath, dirs, fnames in os.walk(root, followlinks=False):
                if time.monotonic() > walk_deadline or len(files) >= 2500:
                    break
                dirs[:] = sorted((d for d in dirs if not d.startswith('.') and not (Path(dpath) / d).is_symlink()), reverse=True)
                for fn in fnames:
                    is_zst = fn.endswith('.jsonl.zst')
                    if not (fn.endswith('.jsonl') or (is_zst and zstd_bin)):
                        continue
                    p = Path(dpath) / fn
                    try:
                        st = p.lstat()
                        if (stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and st.st_mtime >= cutoff
                                and (not is_zst or st.st_size <= CODEX_READ_BUDGET)):
                            files.append((st.st_mtime, st, is_zst, p))
                    except OSError:
                        continue
        except OSError:
            continue
    if not files:
        return None
    files.sort(key=lambda item: item[0], reverse=True)

    day_tokens = {}
    day_costs = {}
    latest_plan = None
    new_cache_files = {}
    cache_dirty = False
    parse_deadline = time.monotonic() + 8.0

    oldest_key = datetime.fromtimestamp(cutoff).date().isoformat()
    today_key = datetime.fromtimestamp(now).date().isoformat()
    for mtime, info, is_zst, p in files[:2000]:
        mtime_ns, fsize = info.st_mtime_ns, info.st_size
        key = str(p)
        c_item = cached_files.get(key)
        # Replaced (including same-length) files must not inherit earlier totals.
        if isinstance(c_item, dict) and (c_item.get('device', info.st_dev) != info.st_dev
                                        or c_item.get('inode', info.st_ino) != info.st_ino):
            c_item = None
        if (
            isinstance(c_item, dict)
            and c_item.get('mtimeNs') == mtime_ns
            and c_item.get('size') == fsize
            and c_item.get('ctimeNs', info.st_ctime_ns) == info.st_ctime_ns
            and isinstance(c_item.get('days'), dict)
        ):
            days_map = c_item['days']
            file_plan = c_item.get('planName')
            new_cache_files[key] = c_item
        elif time.monotonic() <= parse_deadline:
            days_map = {}
            file_plan = None
            parsed_ok = False
            progress = {}
            if is_zst:
                proc = None
                try:
                    proc = subprocess.Popen(
                        [zstd_bin, '-dc', '--', key],
                        stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL,
                    )
                    if proc.stdout is not None:
                        days_map, file_plan = _parse_codex_stream(proc.stdout, mtime, cutoff, now)
                        parsed_ok = proc.wait(timeout=1.5) == 0
                except (OSError, subprocess.TimeoutExpired):
                    parsed_ok = False
                finally:
                    if proc is not None:
                        try:
                            if proc.stdout:
                                proc.stdout.close()
                            proc.wait(timeout=1.5)
                        except Exception:
                            proc.kill()
                            proc.wait()
            else:
                try:
                    fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                    with os.fdopen(fd, 'rb') as stream:
                        current = os.fstat(fd)
                        if (not os.path.samestat(info, current) or not stat.S_ISREG(current.st_mode)
                                or current.st_uid != os.getuid()):
                            continue
                        previous = _codex_resume(stream, c_item, current, cutoff, now)
                        end = _codex_snapshot_end(stream, current.st_size)
                        signature = _codex_prefix_signature(stream, end)
                        days_map, file_plan = _parse_codex_stream(
                            stream, current.st_mtime, cutoff, now, previous=previous, progress=progress, end=end)
                        after = os.fstat(fd)
                        unchanged = (after.st_size, after.st_mtime_ns, after.st_ctime_ns) == (
                            current.st_size, current.st_mtime_ns, current.st_ctime_ns)
                        # A live append is safe only at a complete, unchanged prefix.
                        # Do not use the new EOF: the extra records have not been read.
                        appended = (after.st_size > current.st_size and bool(progress)
                                    and signature == _codex_prefix_signature(stream, end))
                        parsed_ok = (unchanged or appended) and os.path.samestat(after, p.lstat())
                        if progress:
                            progress['signature'] = signature
                        elif end < current.st_size:
                            parsed_ok = False
                        info, mtime_ns, fsize = current, current.st_mtime_ns, end
                except OSError:
                    parsed_ok = False
            if parsed_ok:
                entry_c = dict(mtimeNs=mtime_ns, size=fsize, days=days_map,
                               device=info.st_dev, inode=info.st_ino, ctimeNs=info.st_ctime_ns)
                if progress:
                    entry_c['resume'] = progress
                if file_plan:
                    entry_c['planName'] = file_plan
                new_cache_files[key] = entry_c
                cache_dirty = True
            elif isinstance(c_item, dict) and isinstance(c_item.get('days'), dict):
                days_map = c_item['days']
                file_plan = c_item.get('planName')
                new_cache_files[key] = c_item
            else:
                continue
        else:
            if isinstance(c_item, dict) and isinstance(c_item.get('days'), dict):
                days_map = c_item['days']
                file_plan = c_item.get('planName')
                new_cache_files[key] = c_item
            else:
                continue

        if latest_plan is None and isinstance(file_plan, str) and file_plan:
            latest_plan = file_plan
        for dk, pair in days_map.items():
            if not isinstance(dk, str) or not oldest_key <= dk <= today_key:
                continue
            if isinstance(pair, list) and len(pair) >= 1:
                tok = int(number(pair[0]) or 0)
                cost = float(number(pair[1]) or 0.0) if len(pair) >= 2 else 0.0
                if tok > 0:
                    day_tokens[dk] = min(10**14, day_tokens.get(dk, 0) + tok)
                if cost > 0:
                    day_costs[dk] = min(1e9, day_costs.get(dk, 0.0) + cost)

    if cache_dirty:
        try:
            cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            tmp = cache_path.with_name(cache_path.name + '.' + uuid.uuid4().hex + '.tmp')
            fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, 'w') as stream:
                json.dump({'version': CODEX_SESSION_CACHE_VERSION, 'zone': zone,
                           'files': new_cache_files}, stream, separators=(',', ':'))
            tmp.replace(cache_path)
        except OSError:
            pass

    res = _daily_token_summary(day_tokens, day_costs, now) or {}
    if latest_plan is not None:
        res['planName'] = latest_plan
    return res or None


def _scan_claude_history(home, now, *, memo=None):
    """Scan local ~/.claude/projects/**/*.jsonl and ~/.claude/stats-cache.json for full daily token & cost rollup.

    Splits records by model so deepseek* calls routed through Claude Code are attributed
    to 'deepseek' while pure Claude models stay in 'claude' without double counting.
    """
    cutoff = now - 366 * 86400
    buckets = {'claude': ({}, {}), 'deepseek': ({}, {})}
    root = home / '.claude/projects'
    stats_path = home / '.claude/stats-cache.json'
    signature = None
    complete = True
    if not root.is_symlink() and root.is_dir():
        deadline = time.monotonic() + 3.0
        candidates = []
        try:
            for dpath, dirs, fnames in os.walk(root, followlinks=False):
                if time.monotonic() > deadline or len(candidates) >= 2000:
                    complete = False
                    break
                dirs[:] = [d for d in dirs if not (Path(dpath) / d).is_symlink()]
                for fn in fnames:
                    if not fn.endswith('.jsonl'):
                        continue
                    p = Path(dpath) / fn
                    try:
                        st = p.lstat()
                        if stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and st.st_mtime >= cutoff and st.st_size <= 67_108_864:
                            candidates.append((st.st_mtime, p, st))
                    except OSError:
                        complete = False
        except OSError:
            complete = False
        candidates.sort(key=lambda item: item[0], reverse=True)
        candidates = candidates[:1500]
        # A request may be present in two project logs. Cache the deduplicated
        # *set*, not individual file totals. No IDs, paths, or text are saved.
        if complete and memo is not None:
            digest = hashlib.blake2b(digest_size=16)
            for _, path, info in candidates:
                digest.update(os.fsencode(path))
                digest.update(str((info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)).encode())
            try:
                st = stats_path.lstat()
                digest.update(str((st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)).encode())
            except FileNotFoundError:
                pass
            except OSError:
                complete = False
            signature = digest.hexdigest()
            if complete and memo.get('signature') == signature:
                cached = memo.get('summaries')
                if isinstance(cached, list) and len(cached) == 2 and all(
                    x is None or (isinstance(x, dict) and isinstance(x.get('daily'), list)) for x in cached
                ):
                    return tuple(cached)
        seen_ids = set()
        for mtime, p, info in candidates:
            if time.monotonic() > deadline:
                complete = False
                break
            try:
                fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                with os.fdopen(fd, 'rb') as stream:
                    current = os.fstat(fd)
                    if (not os.path.samestat(info, current) or current.st_ctime_ns != info.st_ctime_ns
                            or current.st_uid != os.getuid() or not stat.S_ISREG(current.st_mode)):
                        complete = False
                        continue
                    for line in stream:
                        if b'"usage"' not in line:
                            continue
                        try:
                            row = json.loads(line)
                        except (ValueError, UnicodeError, RecursionError):
                            continue
                        if not isinstance(row, dict):
                            continue
                        msg = row.get('message') if isinstance(row.get('message'), dict) else row
                        usage = (msg.get('usage') if isinstance(msg, dict) else None) or row.get('usage')
                        if not isinstance(usage, dict):
                            continue
                        rid = row.get('requestId') or (msg.get('id') if isinstance(msg, dict) else None)
                        if isinstance(rid, str) and rid:
                            if rid in seen_ids:
                                continue
                            seen_ids.add(rid)
                        inp = int(number(usage.get('input_tokens') or usage.get('prompt_tokens')) or 0)
                        out = int(number(usage.get('output_tokens') or usage.get('completion_tokens')) or 0)
                        cr = int(number(usage.get('cache_read_input_tokens') or usage.get('prompt_cache_hit_tokens')) or 0)
                        cw = int(number(usage.get('cache_creation_input_tokens')) or 0)
                        tot = inp + out + cr + cw
                        if tot <= 0:
                            tot = int(number(usage.get('total_tokens')) or 0)
                        if tot <= 0 or tot > 10**12:
                            continue
                        ts = snapshot_time(row.get('timestamp')) or mtime
                        if not cutoff <= ts <= now + 86400:
                            continue
                        dk = datetime.fromtimestamp(ts).astimezone().strftime('%Y-%m-%d')
                        model = msg.get('model') if isinstance(msg, dict) else None
                        model_lower = model.strip().lower() if isinstance(model, str) else ''
                        target = 'deepseek' if 'deepseek' in model_lower else 'claude'
                        day_tokens, day_costs = buckets[target]
                        day_tokens[dk] = min(10**14, day_tokens.get(dk, 0) + tot)
                        cost = _estimate_model_cost_usd(model if target == 'deepseek' else (model or 'claude-sonnet'), inp, out, cache_read_tokens=cr, cache_write_tokens=cw)
                        if cost is not None and cost >= 0:
                            day_costs[dk] = min(1e9, day_costs.get(dk, 0.0) + cost)
            except OSError:
                complete = False

    # 补充读取 ~/.claude/stats-cache.json 中的历史每日模型用量（补齐已被清理的旧 JSONL 日期）
    try:
        if not stats_path.is_symlink() and stats_path.is_file():
            s_st = stats_path.lstat()
            if stat.S_ISREG(s_st.st_mode) and s_st.st_uid == os.getuid() and s_st.st_size <= 8_388_608:
                sc = json.loads(stats_path.read_text())
                rows = sc.get('dailyModelTokens') if isinstance(sc, dict) else None
                if isinstance(rows, list):
                    for item in rows:
                        if not isinstance(item, dict):
                            continue
                        dk = item.get('date')
                        by_model = item.get('tokensByModel')
                        if not isinstance(dk, str) or len(dk) != 10 or not isinstance(by_model, dict):
                            continue
                        c_sum = d_sum = 0
                        for mname, val in by_model.items():
                            v = int(number(val) or 0)
                            if v <= 0:
                                continue
                            if 'deepseek' in str(mname).lower():
                                d_sum += v
                            else:
                                c_sum += v
                        if c_sum > 0:
                            buckets['claude'][0][dk] = max(buckets['claude'][0].get(dk, 0), c_sum)
                        if d_sum > 0:
                            buckets['deepseek'][0][dk] = max(buckets['deepseek'][0].get(dk, 0), d_sum)
    except (OSError, ValueError, TypeError, RecursionError):
        complete = False

    summaries = [_daily_token_summary(*buckets[k], now) for k in ('claude', 'deepseek')]
    if memo is not None:
        memo.clear()
        if complete and signature:
            memo.update(signature=signature, summaries=summaries)
    return tuple(summaries)


def _enrich_local_history(home, now, entries):
    hist = _load_local_history_cache(home, now)
    for pid in ('antigravity', 'gemini', 'claude', 'deepseek'):
        if pid not in entries and hist.get(pid, {}).get('daily'):
            entries[pid] = dict(id=pid, updatedAt=now, windows=[])
    # Project Antigravity's Claude/GPT model pool onto Claude when no separate Anthropic subscription window exists.
    agy_entry = entries.get('antigravity')
    if agy_entry and agy_entry.get('windows'):
        claude_pool = [
            dict(w) for w in agy_entry['windows']
            if isinstance(w, dict) and any(
                tok in (w.get('label') or '').lower() for tok in ('claude', 'gpt', 'sonnet', 'opus', '3p')
            )
        ]
        if claude_pool:
            c_entry = entries.get('claude')
            if c_entry is None:
                c_entry = dict(id='claude', updatedAt=agy_entry.get('updatedAt', now), windows=claude_pool)
                if agy_entry.get('planName'):
                    c_entry['planName'] = agy_entry['planName']
                entries['claude'] = c_entry
            elif not c_entry.get('windows'):
                c_entry['windows'] = claude_pool
                if not c_entry.get('planName') and agy_entry.get('planName'):
                    c_entry['planName'] = agy_entry['planName']
    if not entries:
        return
    today_dt = datetime.fromtimestamp(now).astimezone()
    today_key = today_dt.strftime('%Y-%m-%d')
    cutoff_30d_key = (today_dt - timedelta(days=29)).strftime('%Y-%m-%d')

    for pid, entry in list(entries.items()):
        h = hist.get(pid) or {}
        cb_tokens_30d = entry.get('localTokens30Days') or 0
        cb_cost_30d = entry.get('cost30DaysUSD')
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
            else:
                day_map[dk] = dict(dayKey=dk, tokens=sq_tok)
                if sq_cost is not None:
                    day_map[dk]['costUSD'] = sq_cost

        if day_map:
            merged_daily = [day_map[k] for k in sorted(day_map.keys())[-HISTORY_DAYS:]]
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
        )
        if cost_1d > 0:
            entry['cost1DayUSD'] = round(min(1e9, cost_1d), 2)

        if h.get('planName') and not entry.get('planName'):
            entry['planName'] = h['planName']

    agy = entries.get('antigravity')
    gem = entries.get('gemini')
    web_selected = (home / '.multiagent-notch/gemini-web.json').is_file()
    if agy is not None:
        if not agy.get('planName') and not web_selected and isinstance(gem, dict) and gem.get('planName'):
            agy['planName'] = gem['planName']
        if not agy.get('planName'):
            plan = _detect_google_ai_plan(home)
            if plan:
                agy['planName'] = plan
        if not web_selected and isinstance(gem, dict):
            _merge_profile(agy, gem)
            _merge_profile(gem, agy)
    manual_plans = _read_manual_provider_plans(home)
    if manual_plans:
        for pid, entry in entries.items():
            if isinstance(entry, dict) and not entry.get('planName'):
                manual = manual_plans.get(pid) or manual_plans.get(pid.lower())
                if manual:
                    entry['planName'] = manual
    _enrich_local_profiles(home, entries)


def _read_manual_provider_plans(home):
    """Read optional user-configured provider membership tiers (~/.multiagent-notch/provider-plans.json)."""
    path = home / '.multiagent-notch/provider-plans.json'
    try:
        if path.is_symlink() or not path.is_file():
            return {}
        st = path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > 8192:
            return {}
        raw = json.loads(path.read_text(errors='ignore'))
        if not isinstance(raw, dict):
            return {}
        out = {}
        for k, v in raw.items():
            if isinstance(k, str) and isinstance(v, str):
                norm = _normalize_plan_name(v)
                if norm:
                    out[k.strip().lower()] = norm
        return out
    except (OSError, ValueError, TypeError):
        return {}


def _extract_google_plan_from_text(text):
    if not isinstance(text, str) or not text:
        return None
    for pat in (
        r'"(?:planName|tierName|userTier|subscriptionTier|planType|accountPlan|plan_tier|plan)"\s*:\s*"([^"]{2,64})"',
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
    plan_keys = ('planName', 'planType', 'plan', 'tierName', 'userTier', 'subscriptionTier', 'accountPlan', 'plan_tier', 'tier', 'membership')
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

    # Check cached Antigravity /usage output items for any detected planName
    agy_cache = home / '.multiagent-notch/antigravity-usage-cache.json'
    try:
        if not agy_cache.is_symlink() and agy_cache.is_file():
            st = agy_cache.lstat()
            if stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and st.st_size <= 65536:
                obj = json.loads(agy_cache.read_text(errors='ignore'))
                items = obj.get('items') if isinstance(obj, dict) else None
                if isinstance(items, list):
                    for item in items[:8]:
                        if isinstance(item, dict) and isinstance(item.get('planName'), str):
                            found = _normalize_plan_name(item['planName'])
                            if found:
                                return found
    except (OSError, ValueError, TypeError):
        pass

    # Fallback: ~/.gemini/antigravity-cli/cache/onboarding.json enterprise flag
    onboarding = home / '.gemini/antigravity-cli/cache/onboarding.json'
    try:
        if not onboarding.is_symlink() and onboarding.is_file():
            st = onboarding.lstat()
            if stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and st.st_size <= 16384:
                obj = json.loads(onboarding.read_text(errors='ignore'))
                if isinstance(obj, dict) and obj.get('enterpriseOnboardingComplete') is True:
                    return 'Enterprise'
    except (OSError, ValueError, TypeError):
        pass
    return None


def _enrich_local_profiles(home, entries):
    """Attach non-secret local display profile (name, email, avatar URL) for membership cards."""
    # 1. Codex (~/.codex/auth.json id_token JWT claims)
    codex = entries.get('codex')
    if isinstance(codex, dict) and not (codex.get('accountName') and codex.get('accountEmail')):
        try:
            p = home / '.codex/auth.json'
            if not p.is_symlink() and p.is_file() and p.lstat().st_size <= 65536:
                auth = json.loads(p.read_text(errors='ignore'))
                tokens = auth.get('tokens') if isinstance(auth, dict) else None
                if isinstance(tokens, dict):
                    _merge_profile(codex, _decode_jwt_profile(tokens.get('id_token')))
        except (OSError, ValueError, TypeError):
            pass

    # 2. Claude (~/.claude.json oauthAccount displayName / emailAddress)
    claude = entries.get('claude')
    if isinstance(claude, dict) and not (claude.get('accountName') and claude.get('accountEmail')):
        try:
            p = home / '.claude.json'
            if not p.is_symlink() and p.is_file() and p.lstat().st_size <= 2_097_152:
                obj = json.loads(p.read_text(errors='ignore'))
                acc = obj.get('oauthAccount') if isinstance(obj, dict) else None
                if isinstance(acc, dict):
                    _merge_profile(claude, {
                        'accountName': clean_label(acc.get('displayName') or acc.get('name'), 120),
                        'accountEmail': _clean_email(acc.get('emailAddress') or acc.get('email')),
                    })
        except (OSError, ValueError, TypeError):
            pass

    # 3. Antigravity & Gemini (~/.gemini/oauth_creds.json id_token + Antigravity state.vscdb authStatus)
    google_targets = [entries[k] for k in ('antigravity', 'gemini') if isinstance(entries.get(k), dict)]
    if google_targets and any(not (t.get('accountName') and t.get('accountEmail')) for t in google_targets):
        google_profile = {}
        try:
            p = home / '.gemini/oauth_creds.json'
            if not p.is_symlink() and p.is_file() and p.lstat().st_size <= 65536:
                creds = json.loads(p.read_text(errors='ignore'))
                if isinstance(creds, dict):
                    _merge_profile(google_profile, _decode_jwt_profile(creds.get('id_token')))
        except (OSError, ValueError, TypeError):
            pass
        if not (google_profile.get('accountName') and google_profile.get('accountEmail')):
            vscdb = home / 'Library/Application Support/Antigravity/User/globalStorage/state.vscdb'
            try:
                if not vscdb.is_symlink() and vscdb.is_file() and vscdb.lstat().st_size <= 268_435_456:
                    con = sqlite3.connect(f'file:{vscdb}?mode=ro', uri=True, timeout=0.35)
                    try:
                        rows = con.execute(
                            "SELECT value FROM ItemTable WHERE key LIKE '%authStatus%' OR key LIKE '%userStatus%' LIMIT 10"
                        ).fetchall()
                        for (val,) in rows:
                            if not isinstance(val, str) or len(val) > 524_288:
                                continue
                            try:
                                obj = json.loads(val)
                            except ValueError:
                                continue
                            if isinstance(obj, dict):
                                _merge_profile(google_profile, {
                                    'accountName': clean_label(obj.get('name') or obj.get('displayName'), 120),
                                    'accountEmail': _clean_email(obj.get('email')),
                                    'accountAvatarURL': _clean_avatar_url(obj.get('profilePictureUrl') or obj.get('picture') or obj.get('avatarUrl')),
                                })
                    finally:
                        con.close()
            except (OSError, sqlite3.Error, ValueError, TypeError):
                pass
        for target in google_targets:
            _merge_profile(target, google_profile)
