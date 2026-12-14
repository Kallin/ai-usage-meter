"""Read the three local usage sources and normalize their allowance windows."""

import argparse
import fcntl
import json
import math
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import tempfile
import time
from contextlib import closing
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

PROVIDERS = ("Claude", "ChatGPT", "Antigravity")
AGY_POOLS = ("Gemini Models", "Claude and GPT models")
AGY_WINDOWS = {"Weekly Limit Remaining": "weekly", "Five Hour Limit Remaining": "five hour"}
AGY_COMMAND_ENV = "AI_USAGE_METER_AGY_COMMAND"
CLAUDE_COMMAND_ENV = "AI_USAGE_METER_CLAUDE_COMMAND"
ALL_MODELS = "All models"
CACHE_SECONDS = 300
RATE_LIMIT_KEY = re.compile(rb'(?<!\\)"rate_limits"')
SCAN_BLOCK = 64 * 1024


def utc_iso(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def epoch(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value < 0:
        raise ValueError("expected epoch seconds")
    try:
        utc_iso(value)
    except (ValueError, OverflowError, OSError):
        raise ValueError("expected valid epoch seconds") from None
    return value


def percent(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0 <= value <= 100:
        raise ValueError("expected a percentage from 0 to 100")
    return value


def add_note(row, message):
    row["note"] = " · ".join(filter(None, (row["note"], message)))


def pool_row(provider, pool, window, now, *, used=None, reset=None, as_of=None,
             note=None, reached=False):
    if reached or used == 100:
        state = "out"
    elif used is None:
        state = "unknown"
    else:
        state = "low" if used >= 80 else "ok"
    return {
        "provider": provider,
        "pool": pool,
        "window": window,
        "used_percent": used,
        "remaining_percent": None if used is None else round(100 - used, 10),
        "resets_at": None if reset is None else utc_iso(reset),
        "resets_in_seconds": None if reset is None else max(0, math.ceil(reset - now)),
        "as_of": None if as_of is None else utc_iso(as_of),
        "state": state,
        "note": note,
    }


def source_error(provider, now, message):
    return [pool_row(provider, provider, "unknown", now, note=message)]


def read_claude_hook(path, now):
    with path.open(encoding="utf-8") as file:
        data = json.load(file)
    if not isinstance(data, dict):
        raise ValueError("Expected a Claude usage object")
    as_of = epoch(data.get("at"))
    rows = []
    for field, window in (("seven_day", "weekly"), ("five_hour", "five hour")):
        try:
            used = data.get(field)
            if field == "five_hour" and used is None:
                continue
            if used is not None:
                used = percent(used)
            reset = data.get(field + "_resets_at")
            if reset is not None:
                reset = epoch(reset)
            note = None if used is not None else f"{field} is missing or null"
            rows.append(pool_row("Claude", ALL_MODELS, window, now, used=used,
                                 reset=reset, as_of=as_of, note=note))
        except ValueError as error:
            rows.append(pool_row("Claude", ALL_MODELS, window, now, as_of=as_of,
                                 note=f"{field}: {error}"))
    return rows


FIVE_HOUR = r"(?:five|5)[\s‑-]*(?:hours?|h)(?:\s+(?:window|limit|session))?"
CLAUDE_WINDOW = re.compile(
    rf"Current\s+(week|session|{FIVE_HOUR})\b", re.I)
CLAUDE_USAGE = re.compile(
    r"(?:\s*\((?P<pool>[^()]+)\))?\s*:\s*(?P<used>\d+(?:\.\d+)?)%\s+used"
    r"(?:\s*·\s*[^·]+)*?\s*·\s*resets\s+(?P<reset>[^·]+?)(?:\s*·.*)?",
    re.I,
)
CLAUDE_RESET = re.compile(
    r"(?:(?:(?P<month>[A-Za-z]+)\s+(?P<day>\d{1,2})|(?P<relative>today|tomorrow))\s+at\s+)?"
    r"(?P<hour>\d{1,2})(?::(?P<minute>\d{2}))?\s*(?P<period>am|pm)\s*\((?P<zone>[^()]+)\)", re.I)


def claude_reset(text, as_of):
    match = CLAUDE_RESET.fullmatch(text)
    if not match:
        raise ValueError("Unrecognized Claude reset time")
    try:
        zone = ZoneInfo(match["zone"].strip())
    except ZoneInfoNotFoundError as error:
        raise ValueError("Unknown Claude reset time zone") from error
    local = datetime.fromtimestamp(as_of, zone)
    hour = int(match["hour"])
    if not 1 <= hour <= 12:
        raise ValueError("Invalid Claude reset hour")
    hour = hour % 12 + (12 if match["period"].lower() == "pm" else 0)
    reset = local.replace(hour=hour, minute=int(match["minute"] or 0), second=0, microsecond=0, fold=0)
    if match["month"]:
        name = match["month"]
        month = datetime.strptime(name, "%b" if len(name) == 3 else "%B").month
        # A weekly reset near New Year may be in the adjacent calendar year.
        year = local.year
        if local.month == 12 and month == 1:
            year += 1
        elif local.month == 1 and month == 12:
            year -= 1
        reset = reset.replace(year=year, month=month, day=int(match["day"]))
    elif (match["relative"] or "").lower() == "tomorrow":
        reset += timedelta(days=1)
    # An hour occurs twice when daylight saving time ends. Use its next occurrence.
    if reset.timestamp() < as_of <= reset.replace(fold=1).timestamp():
        reset = reset.replace(fold=1)
    elif not match["month"] and not match["relative"] and reset.timestamp() < as_of:
        reset += timedelta(days=1)
    return reset.timestamp()


def parse_claude(output, as_of, now):
    rows = []
    seen = set()
    for line in output.splitlines():
        line = line.strip()
        if not line:
            continue
        if re.match(r"(?:usage\s+)?tips\b", line, re.I):
            break
        label = CLAUDE_WINDOW.match(line)
        if not label:
            if rows:
                break
            continue
        reading = CLAUDE_USAGE.fullmatch(line[label.end():])
        if not reading:
            raise ValueError("Invalid Claude usage row")
        window = "weekly" if label[1].lower() == "week" else "five hour"
        pool = (reading["pool"] or ALL_MODELS).strip()
        if pool.casefold() == ALL_MODELS.casefold() or (
                window == "five hour" and re.fullmatch(FIVE_HOUR, pool, re.I)):
            pool = ALL_MODELS
        key = (pool.casefold(), window)
        if key in seen:
            raise ValueError(f"Duplicate Claude usage row for {pool} ({window})")
        seen.add(key)
        rows.append(pool_row("Claude", pool, window, now, used=percent(float(reading["used"])),
                             reset=claude_reset(reading["reset"], as_of), as_of=as_of))
    if not rows:
        raise ValueError("No current allowances in Claude usage report")
    return rows


def read_rate_limit_object(file, offset):
    """Read and decode just the object following a candidate key on this line."""
    file.seek(offset)
    for expected in (b":", b"{"):
        char = file.read(1)
        while char in (b" ", b"\t", b"\r"):
            char = file.read(1)
        if char != expected:
            return None

    raw = bytearray(b"{")
    depth = 1
    in_string = escaped = False
    while depth:
        char = file.read(1)
        if char in (b"", b"\n"):
            return None
        raw.extend(char)
        if in_string:
            if escaped:
                escaped = False
            elif char == b"\\":
                escaped = True
            elif char == b'"':
                in_string = False
        elif char == b'"':
            in_string = True
        elif char == b"{":
            depth += 1
        elif char == b"}":
            depth -= 1
    try:
        return json.loads(raw)
    except (ValueError, RecursionError):
        return None


def last_rate_limits(path):
    """Scan backward in bounded byte blocks without decoding conversation records."""
    with path.open("rb") as file:
        end = file.seek(0, os.SEEK_END)
        while end:
            start = max(0, end - SCAN_BLOCK)
            scan_start = max(0, start - 1)
            file.seek(scan_start)
            # The extra bytes cover a preceding escape and a key split at a block edge.
            chunk = file.read(end - scan_start + len(b'"rate_limits"') - 1)
            matches = list(RATE_LIMIT_KEY.finditer(chunk))
            for match in reversed(matches):
                offset = scan_start + match.start()
                if start <= offset < end:
                    limits = read_rate_limit_object(file, scan_start + match.end())
                    if limits is not None:
                        return limits
            end = start
    return None


def window_name(minutes):
    if minutes is None:
        return "unknown"
    if isinstance(minutes, bool) or not isinstance(minutes, int) or minutes <= 0:
        raise ValueError("expected positive window_minutes")
    return {10080: "weekly", 300: "five hour"}.get(minutes, f"{minutes} min")


def codex_rows(limits, modified_at, now):
    name = limits.get("limit_id") or "Codex"
    if not isinstance(name, str):
        raise ValueError("Expected a ChatGPT limit_id string")
    if name.casefold() == "codex":
        name = "Codex"
    reached = bool(limits.get("rate_limit_reached_type"))
    rows = []
    for field in ("primary", "secondary"):
        limit = limits.get(field)
        if limit is None:
            continue
        window = "unknown"
        try:
            if not isinstance(limit, dict):
                raise ValueError("expected a window object")
            window = window_name(limit.get("window_minutes"))
            used = limit.get("used_percent")
            if used is not None:
                used = percent(used)
            reset = limit.get("resets_at")
            if reset is not None:
                reset = epoch(reset)
            note = "Provider reports a limit was reached" if reached else None
            if used is None and not reached:
                note = "used_percent is missing or null"
            rows.append(pool_row("ChatGPT", name, window, now, used=used, reset=reset,
                                 as_of=modified_at, reached=reached, note=note))
        except ValueError as error:
            rows.append(pool_row("ChatGPT", name, window, now, as_of=modified_at,
                                 note=f"{field}: {error}"))
    if rows:
        return rows
    note = "Provider reports a limit was reached" if reached else "No allowance windows in rate_limits"
    return [pool_row("ChatGPT", name, "unknown", now, as_of=modified_at, reached=reached, note=note)]


def raise_walk_error(error):
    raise error


def read_codex(sessions, now):
    logs = []
    for directory, _, names in os.walk(sessions, onerror=raise_walk_error):
        for name in names:
            if name.endswith(".jsonl"):
                path = Path(directory) / name
                if not path.is_symlink() and path.is_file():
                    logs.append((path.stat().st_mtime_ns, path))
    for modified_ns, path in sorted(logs, reverse=True)[:15]:
        try:
            limits = last_rate_limits(path)
        except OSError as error:
            raise ValueError(f"Session log unreadable: {error.strerror}") from None
        if limits is not None:
            return codex_rows(limits, modified_ns / 1_000_000_000, now)
    raise ValueError("No rate_limits object in the newest 15 session logs")


def parse_antigravity(output, as_of, now):
    observations = {}
    for line in output.splitlines():
        columns = [column.strip() for column in line.split("\t")]
        if columns[0] not in AGY_POOLS:
            continue
        if len(columns) == 1 or columns[1] not in AGY_WINDOWS:
            continue
        pool, label = columns[:2]
        window = AGY_WINDOWS[label]
        key = (pool, window)
        if key in observations:
            raise ValueError(f"{pool} {window}: duplicate usage rows")
        if len(columns) != 4 or not columns[2].endswith("%"):
            raise ValueError(f"{pool} {window}: expected a percentage and reset time")
        try:
            used = round(100 - percent(float(columns[2][:-1])), 10)
            reset_time = datetime.fromisoformat(columns[3].replace("Z", "+00:00"))
            if reset_time.tzinfo is None:
                raise ValueError("expected a reset time with a UTC offset")
            reset = epoch(reset_time.timestamp())
        except (ValueError, OverflowError) as error:
            raise ValueError(f"{pool} {window}: invalid usage percentage or reset time") from error
        note = None if reset else "Window has not started"
        observations[key] = pool_row("Antigravity", pool, window, now, used=used,
                                     reset=reset or None, as_of=as_of, note=note)
    rows = []
    for pool in AGY_POOLS:
        for window in AGY_WINDOWS.values():
            if (pool, window) not in observations:
                raise ValueError(f"{pool} {window}: usage row is missing")
            rows.append(observations[pool, window])
    return rows


class CommandFailed(ValueError):
    """The usage command ran and exited with a nonzero status."""


def run_usage_command(home, name, arguments, timeout):
    path = os.pathsep.join((os.environ.get("PATH", os.defpath), str(home / ".local/bin"),
                            "/opt/homebrew/bin", "/usr/local/bin"))
    command = shutil.which(name, path=path)
    if not command:
        raise ValueError(f"Executable not found: {name}")
    # The menu-bar app starts with only the system PATH. A script CLI ("#!/usr/bin/env node")
    # must find its interpreter in the same directories the command was found in.
    result = subprocess.run([os.path.abspath(command), "-p", "/usage", *arguments],
                            cwd="/", stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=timeout, encoding="utf-8",
                            env={**os.environ, "PATH": path})
    if result.returncode:
        raise CommandFailed(f"Command exited with status {result.returncode}")
    return result.stdout


def run_antigravity(home):
    return run_usage_command(home, os.environ.get(AGY_COMMAND_ENV, "agy"), ["--print-timeout", "40s"], 45)


def run_claude(home):
    name = os.environ.get(CLAUDE_COMMAND_ENV, "claude")
    arguments = ["--output-format", "text"]
    try:
        # Otherwise every poll leaves a session transcript under ~/.claude/projects.
        return run_usage_command(home, name, [*arguments, "--no-session-persistence"], 30)
    except CommandFailed:
        # A Claude Code release that predates the flag rejects it.
        return run_usage_command(home, name, arguments, 30)


def age_text(seconds):
    minutes = max(0, int(seconds)) // 60
    hours, minutes = divmod(minutes, 60)
    if hours:
        return f"{hours} h {minutes:02} min"
    return f"{minutes} min" if minutes else "<1 min"


def write_cache(path, at, output):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=f".{path.stem}-", delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump({"at": at, "output": output}, file)
            file.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def refresh_command(home, provider, run, parse, path, refresh):
    now = time.time()
    cached = None
    cache_error = None
    if path is not None:
        try:
            with path.open(encoding="utf-8") as file:
                data = json.load(file)
            if not isinstance(data, dict) or not isinstance(data.get("output"), str):
                raise ValueError("invalid cache format")
            at = epoch(data.get("at"))
            cached = parse(data["output"], at, now)
            if not refresh and 0 <= now - at < CACHE_SECONDS:
                return cached
        except FileNotFoundError:
            pass
        except (OSError, ValueError, RecursionError) as error:
            cache_error = f"Cache unreadable: {error}"

    try:
        output = run(home)
        observed = time.time()
        rows = parse(output, observed, observed)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        message = (f"Command timed out after {error.timeout} seconds" if isinstance(error, subprocess.TimeoutExpired)
                   else str(error))
        if cached is None:
            rows = source_error(provider, now, message)
        else:
            failed_at = time.time()
            rows = cached
            for row in rows:
                add_note(row, f"Refresh failed: {message}. Cached reading is {age_text(failed_at - at)} old")
        if cache_error:
            for row in rows:
                add_note(row, cache_error)
        return rows

    if path is not None:
        try:
            write_cache(path, observed, output)
        except OSError as error:
            for row in rows:
                add_note(row, f"Cache write failed: {error}")
    return rows


def cached_command(home, provider, run, parse, refresh):
    directory = home / ".cache/ai-usage-meter"
    stem = provider.lower()
    try:
        directory.mkdir(parents=True, exist_ok=True)
        with (directory / f"{stem}.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            return refresh_command(home, provider, run, parse, directory / f"{stem}.json", refresh)
    except OSError as error:
        rows = refresh_command(home, provider, run, parse, None, refresh)
        for row in rows:
            add_note(row, f"Cache unavailable: {error}")
        return rows


def read_claude(home, refresh):
    rows = cached_command(home, "Claude", run_claude, parse_claude, refresh)
    reported = {(r["pool"], r["window"]): r for r in rows if r["as_of"] is not None}
    try:
        hook = read_claude_hook(home / ".claude/usage-meter.json", time.time())
    except FileNotFoundError:
        # The hook file is optional. Reporting its absence would also make the app take a
        # failed Claude command for a missing one, which it tells apart by "No such file".
        return rows
    except (OSError, ValueError, RecursionError) as error:
        if not reported:
            add_note(rows[0], f"Hook unavailable: {error}")
        return rows

    if not reported:
        for row in hook:
            add_note(row, f"Hook fallback. Claude /usage unavailable: {rows[0]['note']}")
        return hook

    for row in hook:
        if row["used_percent"] is None:
            continue
        primary = reported.get((ALL_MODELS, row["window"]))
        if primary is None:
            add_note(row, "From Claude usage hook")
            rows.append(row)
        elif row["window"] == "weekly" and primary["used_percent"] != row["used_percent"]:
            add_note(primary, f"Hook reported {percent_text(row['used_percent'])} at {row['as_of']}")
    return rows


def configured_providers(config_path):
    try:
        with config_path.open(encoding="utf-8") as file:
            config = json.load(file)
    except (FileNotFoundError, OSError, ValueError, RecursionError):
        return PROVIDERS
    if not isinstance(config, dict) or "providers" not in config:
        return PROVIDERS
    raw = config.get("providers")
    if not isinstance(raw, list) or not raw:
        return PROVIDERS
    names = []
    for item in raw:
        if not isinstance(item, str):
            continue
        try:
            name = provider_name(item)
        except ValueError:
            continue
        if name not in names:
            names.append(name)
    return tuple(names) if names else PROVIDERS


def apply_bars(rows, config_path):
    try:
        with config_path.open(encoding="utf-8") as file:
            config = json.load(file)
        bars = config.get("bars", {})
        if not isinstance(bars, dict):
            raise ValueError("expected a bars object")
    except FileNotFoundError:
        return
    except (AttributeError, OSError, ValueError, RecursionError) as error:
        for row in rows:
            add_note(row, f"Configuration unreadable: {error}")
        return
    for row in rows:
        if row["state"] not in ("ok", "low"):
            continue
        try:
            provider_bars = bars.get(row["provider"], {})
            pool = provider_bars.get(row["pool"], {})
            # Version 2 keyed the all-models threshold by the provider name.
            if (row["provider"] == "Claude" and row["pool"] == ALL_MODELS
                    and isinstance(pool, dict) and row["window"] not in pool):
                pool = provider_bars.get("Claude", {})
            bar = percent(pool.get(row["window"], 80))
            row["state"] = "low" if row["used_percent"] >= bar else "ok"
        except (AttributeError, ValueError) as error:
            add_note(row, f"Invalid configured bar: {error}")


def provider_name(name):
    for provider in PROVIDERS:
        if provider.casefold() == name.strip().casefold():
            return provider
    raise ValueError(f"Unknown provider {name!r}. Choose {', '.join(PROVIDERS)}")


ALLOWANCE_KEY = ("provider", "pool", "window")
RETENTION = 14 * 86400
RATE_WINDOW = 3600
WEEKLY_MIN_SPAN = 6 * 3600
WEEKLY_LOOKBACK = 24 * RATE_WINDOW
MIN_RATE_SPAN = 300
MAX_READING_AGE = 900
CREATE_SAMPLES = """
    CREATE TABLE IF NOT EXISTS samples (
        id INTEGER PRIMARY KEY, provider TEXT NOT NULL, pool TEXT NOT NULL,
        window TEXT NOT NULL, as_of TEXT NOT NULL, used_percent REAL
    )
"""


def timestamp(stamp):
    return datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()


def history_path(home):
    return home / "Library/Application Support/ai-usage-meter/history.sqlite3"


def history_series(connection, cutoff, provider=None):
    query = "SELECT provider, pool, window, as_of, used_percent FROM samples WHERE as_of >= ?"
    params = [cutoff]
    if provider:
        query += " AND provider = ?"
        params.append(provider)
    groups = {}
    for name, pool, window, stamp, used in connection.execute(query + " ORDER BY as_of, id", params):
        samples = groups.setdefault((name, pool, window), [])
        segment = samples[-1]["segment"] if samples else 0
        if samples and used is not None:
            previous = samples[-1]["used_percent"]
            if previous is None or used < previous:
                segment += 1
        samples.append({"as_of": stamp, "used_percent": used, "segment": segment})
    return groups


def export_history(groups):
    return [dict(zip(ALLOWANCE_KEY, key), samples=samples) for key, samples in groups.items()]


def read_history(home, now):
    path = history_path(home)
    if not path.exists():
        return []
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        # A simultaneous first refresh may still be creating the table.
        if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='samples'").fetchone():
            return []
        return export_history(history_series(db, utc_iso(now - RETENTION)))


def record_history(home, rows, now, full, provider):
    path = history_path(home)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    cutoff = utc_iso(now - RETENTION)
    current = utc_iso(now)
    with closing(sqlite3.connect(path, timeout=10)) as db, db:
        # Serialize the duplicate check and insert across menu, CLI and MCP refreshes.
        db.execute("BEGIN IMMEDIATE")
        db.execute(CREATE_SAMPLES)
        db.execute("CREATE INDEX IF NOT EXISTS by_reading ON samples(provider, pool, window, as_of)")
        db.execute("CREATE INDEX IF NOT EXISTS by_time ON samples(as_of)")
        if db.execute("PRAGMA user_version").fetchone()[0] == 0:
            db.execute("UPDATE samples SET pool=? WHERE provider='Claude' AND pool='Claude'", (ALL_MODELS,))
            db.execute("PRAGMA user_version=1")
        db.execute("DELETE FROM samples WHERE as_of < ?", (cutoff,))
        for row in rows:
            stamp = row["as_of"]
            if stamp is None or stamp < cutoff or stamp > current:
                continue
            identity = tuple(row[k] for k in ALLOWANCE_KEY) + (stamp,)
            last = db.execute("""SELECT used_percent FROM samples
                WHERE provider=? AND pool=? AND window=? AND as_of=? ORDER BY id DESC LIMIT 1""",
                              identity).fetchone()
            if last != (row["used_percent"],):
                db.execute("INSERT INTO samples(provider,pool,window,as_of,used_percent) VALUES(?,?,?,?,?)",
                           identity + (row["used_percent"],))
        return history_series(db, cutoff if full else utc_iso(now - WEEKLY_LOOKBACK), provider)


def recent_rate(row, samples, now, reset, lookback=RATE_WINDOW, min_span=MIN_RATE_SPAN):
    """Use distinct source times in the latest uninterrupted segment."""
    used, stamp = row["used_percent"], row["as_of"]
    if used is None or not stamp:
        return "unknown", None
    latest = timestamp(stamp)
    if not 0 <= now - latest <= MAX_READING_AGE or (reset is not None and reset <= now):
        return "stale", None
    if not samples or (samples[-1]["as_of"], samples[-1]["used_percent"]) != (stamp, used):
        return "insufficient_data", None

    cutoff = utc_iso(now - lookback)
    # Walking backward selects the final correction at the oldest timestamp.
    first = samples[-1]
    for sample in reversed(samples):
        if sample["segment"] != first["segment"] or sample["as_of"] < cutoff:
            break
        if sample["as_of"] < first["as_of"]:
            first = sample
    span = latest - timestamp(first["as_of"])
    if span < min_span:
        return "insufficient_data", None
    return "measured", (used - first["used_percent"]) * 3600 / span


def forecast_duration(seconds):
    if seconds == 0:
        return "now"
    if seconds < 60:
        return "in under a minute"
    unit, scale = ("min", 60) if seconds < 3600 else ("h", 3600)
    if seconds >= 48 * 3600:
        unit, scale = "days", 86400
    return f"in about {int(seconds / scale + 0.5)} {unit}"


def reset_since_reading(row):
    """Whether the reading predates a reset that has since passed, so describes an old window."""
    return bool(row["resets_at"] and row["as_of"] and row["resets_in_seconds"] == 0
                and timestamp(row["as_of"]) < timestamp(row["resets_at"]))


def assess_risk(row):
    """Return the decision and the same snapshot-time explanation for every client."""
    reset = row["resets_at"]
    if reset:
        local = datetime.fromtimestamp(timestamp(reset))
        when = local.strftime("%A at %H:%M")
        reset_note = ("reset was " if row["resets_in_seconds"] == 0 else "resets ") + when
        if reset_since_reading(row):
            return False, f"reset since last reading ({reset_note})"
    else:
        reset_note = "reset unknown"
    if row["state"] == "out":
        return False, f"already out, {reset_note}"

    eta = row["runs_out_in_seconds"]
    if row["runs_out_before_reset"]:
        return True, (f"at this pace, out {forecast_duration(eta)}, "
                      f"before {local:%A}’s {local:%H:%M} reset")

    high = row["used_percent"] is not None and row["used_percent"] >= 90
    if eta is not None:
        pace = f"at this pace, out {forecast_duration(eta)}"
    elif row["projection_rate_pph"] == 0:
        pace = "holding steady"
    else:
        pace = {"stale": "reading stale", "unknown": "usage unknown"}.get(
            row["burn_status"], "too little history")
    reason = f"{pace}, {reset_note}"
    if high:
        reason = f"{percent_text(row['used_percent'])} used, {reason}"
    return high, reason


def apply_burn(row, samples, now):
    reset = timestamp(row["resets_at"]) if row["resets_at"] else None
    if reset is not None:
        row["resets_in_seconds"] = max(0, math.ceil(reset - now))
    status, rate = recent_rate(row, samples, now, reset)
    pace = rate
    hours = 1 if rate is not None else None
    if row["window"] == "weekly":
        # One busy hour says nothing about a week: no weekly projection until the
        # readings span WEEKLY_MIN_SPAN. The hourly burn rate is still reported.
        _, pace = recent_rate(row, samples, now, reset, WEEKLY_LOOKBACK, WEEKLY_MIN_SPAN)
        hours = 24 if pace is not None else None
    eta = before_reset = None
    if row["state"] == "out":
        eta = 0
        before_reset = reset > now if reset is not None else None
    elif pace is not None:
        if reset is not None:
            before_reset = False
        if pace > 0:
            depletion = timestamp(row["as_of"]) + (100 - row["used_percent"]) * 3600 / pace
            if math.isfinite(depletion):
                eta = max(0, math.ceil(depletion - now))
            if reset is not None:
                before_reset = depletion < reset
    row.update(burn_status=status, burn_rate_pph=rate, runs_out_in_seconds=eta,
               runs_out_before_reset=before_reset, projection_rate_pph=pace,
               projection_window_hours=hours)
    row["at_risk"], row["at_risk_reason"] = assess_risk(row)


def collect_snapshot(provider=None, refresh=False, home=None, full_history=True):
    home = Path.home() if home is None else home
    now = time.time()
    readers = {
        "Claude": lambda: read_claude(home, refresh),
        "ChatGPT": lambda: read_codex(home / ".codex/sessions", now),
        "Antigravity": lambda: cached_command(home, "Antigravity", run_antigravity, parse_antigravity, refresh),
    }
    rows = []
    config_path = home / ".config/ai-usage-meter/config.json"
    selected = provider_name(provider) if provider is not None else None
    for name in (selected,) if selected else configured_providers(config_path):
        try:
            rows.extend(readers[name]())
        except (OSError, ValueError, RecursionError) as error:
            rows.extend(source_error(name, now, str(error)))
    apply_bars(rows, config_path)
    now = time.time()
    try:
        groups = record_history(home, rows, now, full_history, selected)
    except (OSError, sqlite3.Error) as error:
        groups = {}
        for row in rows:
            add_note(row, f"History unavailable: {error}")
    for row in rows:
        apply_burn(row, groups.get(tuple(row[k] for k in ALLOWANCE_KEY), []), now)
    assign_menu_slots(rows)
    return {"refreshed_at": utc_iso(now), "pools": rows, "history": export_history(groups)}


def collect_usage(provider=None, refresh=False, home=None):
    return collect_snapshot(provider, refresh, home, full_history=False)["pools"]


def burn_text(row):
    rate = row["burn_rate_pph"]
    recent = "hourly rate unavailable" if rate is None else f"{rate:.2f} points per hour over the last hour"
    return f"{recent}, {row['at_risk_reason']}"


def percent_text(value):
    return "?" if value is None else f"{value:g}%"


def reset_text(row):
    seconds = row["resets_in_seconds"]
    if seconds is None:
        return "reset unknown"
    if seconds == 0:
        return "reported reset time passed"
    return f"resets in {age_text(seconds)}"


def row_age(row, now):
    stamp = row["as_of"]
    if stamp is None:
        return "age unknown"
    observed = datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
    return f"{age_text(now - observed)} ago"


def format_table(rows):
    now = time.time()
    values = [("Provider", "Pool", "Window", "Used", "Left", "Reset", "Reading", "State", "Forecast", "Note")]
    for row in rows:
        values.append((row["provider"], row["pool"], row["window"],
                       percent_text(row["used_percent"]), percent_text(row["remaining_percent"]),
                       reset_text(row), row_age(row, now), row["state"],
                       ("At risk · " if row["at_risk"] else "") + row["at_risk_reason"], row["note"] or ""))
    widths = [max(map(len, column)) for column in zip(*values)]
    return "\n".join("  ".join(value.ljust(width) for value, width in zip(line, widths)).rstrip()
                     for line in values)


def assign_menu_slots(rows):
    def priority(row):
        projected = row["at_risk"] and row["runs_out_before_reset"]
        return (row["at_risk"], row["state"] == "out",
                -row["runs_out_in_seconds"] if projected else -math.inf,
                row["used_percent"] if row["used_percent"] is not None else -1)

    for row in rows:
        row["menu_slot"] = None
    for provider in PROVIDERS:
        candidates = [row for row in rows if row["provider"] == provider]
        if not candidates:
            continue
        weekly = [r for r in candidates if r["window"] == "weekly"]
        if provider == "Claude" and weekly:
            groups = [[r for r in weekly if r["pool"] == ALL_MODELS],
                      [r for r in weekly if r["pool"] != ALL_MODELS]]
        else:
            groups = [candidates]
        for slot, group in enumerate(groups, 1):
            if group:
                max(group, key=priority)["menu_slot"] = slot


def menu_title(rows):
    segments = []
    for provider in PROVIDERS:
        gauges = sorted((r for r in rows if r["provider"] == provider and r["menu_slot"]),
                        key=lambda r: r["menu_slot"])
        if not gauges:
            continue
        worst = gauges[0]
        label = {"Gemini Models": "Gemini", "Claude and GPT models": "Claude/GPT"}.get(
            worst["pool"], provider)
        values = []
        for row in gauges:
            name = row["pool"] + " " if provider == "Claude" and row["window"] == "weekly" else ""
            mark = " out" if row["state"] == "out" else " !" if row["at_risk"] else ""
            values.append(f"{name}{percent_text(row['used_percent'])}{mark}")
        if provider == "Claude" and not any(r["at_risk"] for r in gauges):
            hidden = [r for r in rows if r["provider"] == provider and r["at_risk"]]
            values.extend(f"{r['pool']} ({r['window']}) !" for r in hidden)
        segments.append(label + " " + " / ".join(values))
    return " · ".join(segments)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    formats = parser.add_mutually_exclusive_group()
    formats.add_argument("--json", action="store_true")
    formats.add_argument("--history", action="store_true", help="export retained history without polling")
    formats.add_argument("--snapshot", action="store_true", help="refresh pools and include chart history")
    formats.add_argument("--menubar", action="store_true")
    parser.add_argument("--refresh", action="store_true", help="bypass the Claude and Antigravity caches")
    args = parser.parse_args()
    if args.history:
        try:
            print(json.dumps(read_history(Path.home(), time.time()), allow_nan=False))
        except (sqlite3.Error, OSError) as error:
            parser.exit(1, f"History unavailable: {error}\n")
        return
    if args.snapshot:
        print(json.dumps(collect_snapshot(refresh=args.refresh), allow_nan=False))
        return
    rows = collect_usage(refresh=args.refresh)
    if args.json:
        print(json.dumps(rows, ensure_ascii=False, allow_nan=False))
    elif args.menubar:
        print(menu_title(rows))
    else:
        print(format_table(rows))


if __name__ == "__main__":
    main()
