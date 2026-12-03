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
from datetime import datetime, timezone

PROVIDERS = ("Claude", "ChatGPT", "Antigravity")
AGY_POOLS = ("Gemini Models", "Claude and GPT models")
AGY_WINDOWS = {"Weekly Limit Remaining": "weekly", "Five Hour Limit Remaining": "five hour"}
AGY_COMMAND_ENV = "AI_USAGE_METER_AGY_COMMAND"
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


def read_claude(path, now):
    with path.open(encoding="utf-8") as file:
        data = json.load(file)
    if not isinstance(data, dict):
        raise ValueError("Expected a Claude usage object")
    as_of = epoch(data.get("at"))
    rows = []
    for field, window in (("seven_day", "weekly"), ("five_hour", "five hour")):
        try:
            used = data.get(field)
            if used is not None:
                used = percent(used)
            reset = data.get(field + "_resets_at")
            if reset is not None:
                reset = epoch(reset)
            note = None if used is not None else f"{field} is missing or null"
            rows.append(pool_row("Claude", "Claude", window, now, used=used,
                                 reset=reset, as_of=as_of, note=note))
        except ValueError as error:
            rows.append(pool_row("Claude", "Claude", window, now, as_of=as_of,
                                 note=f"{field}: {error}"))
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


def run_antigravity(home):
    path = os.pathsep.join((os.environ.get("PATH", os.defpath), str(home / ".local/bin"),
                            "/opt/homebrew/bin", "/usr/local/bin"))
    name = os.environ.get(AGY_COMMAND_ENV, "agy")
    command = shutil.which(name, path=path)
    if not command:
        raise ValueError(f"Executable not found: {name}")
    result = subprocess.run([os.path.abspath(command), "-p", "/usage", "--print-timeout", "40s"],
                            cwd="/", stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=45, encoding="utf-8")
    if result.returncode:
        raise ValueError(f"Command exited with status {result.returncode}")
    return result.stdout


def age_text(seconds):
    minutes = max(0, int(seconds)) // 60
    hours, minutes = divmod(minutes, 60)
    if hours:
        return f"{hours} h {minutes:02} min"
    return f"{minutes} min" if minutes else "<1 min"


def write_cache(path, at, output):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=".antigravity-", delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump({"at": at, "output": output}, file)
            file.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def refresh_antigravity(home, now, path, refresh):
    cached = None
    cache_error = None
    if path is not None:
        try:
            with path.open(encoding="utf-8") as file:
                data = json.load(file)
            if not isinstance(data, dict) or not isinstance(data.get("output"), str):
                raise ValueError("invalid cache format")
            at = epoch(data.get("at"))
            cached = parse_antigravity(data["output"], at, now)
            if not refresh and 0 <= now - at < CACHE_SECONDS:
                return cached
        except FileNotFoundError:
            pass
        except (OSError, ValueError, RecursionError) as error:
            cache_error = f"Cache unreadable: {error}"

    try:
        output = run_antigravity(home)
        observed = time.time()
        rows = parse_antigravity(output, observed, observed)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        message = ("Command timed out after 45 seconds" if isinstance(error, subprocess.TimeoutExpired)
                   else str(error))
        if cached is None:
            rows = source_error("Antigravity", now, message)
        else:
            failed_at = time.time()
            rows = parse_antigravity(data["output"], at, failed_at)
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


def read_antigravity(home, refresh):
    directory = home / ".cache/ai-usage-meter"
    try:
        directory.mkdir(parents=True, exist_ok=True)
        with (directory / "antigravity.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            return refresh_antigravity(home, time.time(), directory / "antigravity.json", refresh)
    except OSError as error:
        rows = refresh_antigravity(home, time.time(), None, refresh)
        for row in rows:
            add_note(row, f"Cache unavailable: {error}")
        return rows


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
            pool = bars.get(row["provider"], {}).get(row["pool"], {})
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
        return history_series(db, cutoff if full else utc_iso(now - RATE_WINDOW), provider)


def recent_rate(row, samples, now, reset):
    """Use distinct source times in the latest uninterrupted segment."""
    used, stamp = row["used_percent"], row["as_of"]
    if used is None or not stamp:
        return "unknown", None
    latest = timestamp(stamp)
    if not 0 <= now - latest <= MAX_READING_AGE or (reset is not None and reset <= now):
        return "stale", None
    if not samples or (samples[-1]["as_of"], samples[-1]["used_percent"]) != (stamp, used):
        return "insufficient_data", None

    cutoff = utc_iso(now - RATE_WINDOW)
    # Walking backward selects the final correction at the oldest timestamp.
    first = samples[-1]
    for sample in reversed(samples):
        if sample["segment"] != first["segment"] or sample["as_of"] < cutoff:
            break
        if sample["as_of"] < first["as_of"]:
            first = sample
    span = latest - timestamp(first["as_of"])
    if span < MIN_RATE_SPAN:
        return "insufficient_data", None
    return "measured", (used - first["used_percent"]) * 3600 / span


def apply_burn(row, samples, now):
    reset = timestamp(row["resets_at"]) if row["resets_at"] else None
    if reset is not None:
        row["resets_in_seconds"] = max(0, math.ceil(reset - now))
    status, rate = recent_rate(row, samples, now, reset)
    eta = risk = None
    if row["state"] == "out":
        eta = 0
        risk = reset > now if reset is not None else None
    elif rate is not None:
        if reset is not None:
            risk = False
        if rate > 0:
            depletion = timestamp(row["as_of"]) + (100 - row["used_percent"]) * 3600 / rate
            if math.isfinite(depletion):
                eta = max(0, math.ceil(depletion - now))
            if reset is not None:
                risk = depletion < reset
    row.update(burn_status=status, burn_rate_pph=rate, runs_out_in_seconds=eta,
               runs_out_before_reset=risk)


def collect_snapshot(provider=None, refresh=False, home=None, full_history=True):
    home = Path.home() if home is None else home
    now = time.time()
    readers = {
        "Claude": lambda: read_claude(home / ".claude/usage-meter.json", now),
        "ChatGPT": lambda: read_codex(home / ".codex/sessions", now),
        "Antigravity": lambda: read_antigravity(home, refresh),
    }
    rows = []
    selected = provider_name(provider) if provider is not None else None
    for name in (selected,) if selected else PROVIDERS:
        try:
            rows.extend(readers[name]())
        except (OSError, ValueError, RecursionError) as error:
            rows.extend(source_error(name, now, str(error)))
    apply_bars(rows, home / ".config/ai-usage-meter/config.json")
    now = time.time()
    try:
        groups = record_history(home, rows, now, full_history, selected)
    except (OSError, sqlite3.Error) as error:
        groups = {}
        for row in rows:
            add_note(row, f"History unavailable: {error}")
    for row in rows:
        apply_burn(row, groups.get(tuple(row[k] for k in ALLOWANCE_KEY), []), now)
    return {"refreshed_at": utc_iso(now), "pools": rows, "history": export_history(groups)}


def collect_usage(provider=None, refresh=False, home=None):
    return collect_snapshot(provider, refresh, home, full_history=False)["pools"]


def burn_text(row):
    rate = row["burn_rate_pph"]
    label = {"unknown": "reading unknown", "stale": "reading stale",
             "insufficient_data": "too little data"}.get(row["burn_status"])
    parts = [f"burn rate unavailable ({label})" if rate is None else f"{rate:.2f} pp/h"]
    eta = row["runs_out_in_seconds"]
    if row["state"] == "out":
        parts.append("already out")
    elif eta is not None:
        parts.append("runs out " + ("now" if eta == 0 else f"in {age_text(eta)}"))
        if row["runs_out_before_reset"]:
            parts.append("before reset")
    elif rate == 0:
        parts.append("no depletion at this rate")
    return ", ".join(parts)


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
    values = [("Provider", "Pool", "Window", "Used", "Left", "Reset", "Reading", "State", "Note")]
    for row in rows:
        values.append((row["provider"], row["pool"], row["window"],
                       percent_text(row["used_percent"]), percent_text(row["remaining_percent"]),
                       reset_text(row), row_age(row, now), row["state"], row["note"] or ""))
    widths = [max(map(len, column)) for column in zip(*values)]
    return "\n".join("  ".join(value.ljust(width) for value, width in zip(line, widths)).rstrip()
                     for line in values)


def menu_title(rows):
    segments = []
    for provider in PROVIDERS:
        candidates = [row for row in rows if row["provider"] == provider]
        if not candidates:
            continue
        worst = max(candidates, key=lambda row: (row["state"] == "out",
                    -1 if row["used_percent"] is None else row["used_percent"]))
        label = {"Gemini Models": "Gemini", "Claude and GPT models": "Claude/GPT"}.get(
            worst["pool"], provider)
        segments.append(f"{label} {percent_text(worst['used_percent'])}")
    return " · ".join(segments)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    formats = parser.add_mutually_exclusive_group()
    formats.add_argument("--json", action="store_true")
    formats.add_argument("--history", action="store_true", help="export retained history without polling")
    formats.add_argument("--snapshot", action="store_true", help="refresh pools and include chart history")
    formats.add_argument("--menubar", action="store_true")
    parser.add_argument("--refresh", action="store_true", help="bypass the Antigravity cache")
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
