# Python Date, Time & Timezones: Conversions, Formats & Libraries

> **Level:** SDE-II · **Area:** Python · **Prereqs:** Core Python

## TL;DR

- **Always store and compute in UTC, convert to local timezone only at the UI/API edge.**
- **Never create naive datetimes in production:** `datetime.utcnow()` is **deprecated** (returns a naive `datetime`!). Always use **`datetime.now(timezone.utc)`**.
- **Use `zoneinfo.ZoneInfo` (stdlib, Python 3.9+)** instead of `pytz` for IANA timezones like `"Asia/Kolkata"` or `"America/New_York"`.
- **Two different clocks:** `datetime.now(timezone.utc)` / `time.time()` for **wall-clock timestamps** (logs, DB rows, JWT `exp`); `time.monotonic()` for **durations/rate limiters/timeouts** (never jumps backwards on NTP).
- **ISO-8601 everywhere in APIs:** `dt.isoformat()` to serialize, `datetime.fromisoformat(s)` to parse (Python 3.11+ natively parses trailing `"Z"`!).

---

## 1. The 4 Core Objects (`datetime` module)

| Type | Represents | Example | Aware vs Naive? |
|---|---|---|---|
| `date` | Calendar day only | `date(2026, 12, 12)` | Always naive |
| `time` | Time of day only | `time(14, 30, 0)` | Can carry `tzinfo` |
| `datetime` | Date + time (+ optional `tzinfo`) | `datetime(2026, 12, 12, 9, 0, tzinfo=timezone.utc)` | **Aware** if `tzinfo` is set, else **Naive** |
| `timedelta` | Duration / difference between two points | `timedelta(days=2, hours=3)` | Duration (no tz) |

**Rule:** Comparing or subtracting a **naive** `datetime` and an **aware** `datetime` raises `TypeError: can't compare offset-naive and offset-aware datetimes`. Never mix them.

---

## 2. Creating, Converting & Timezones (`timezone.utc` + `zoneinfo`)

### 2.1 Getting "Now"
```python
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

now_utc = datetime.now(timezone.utc)                 # ✅ aware UTC (always do this)
now_ist = datetime.now(ZoneInfo("Asia/Kolkata"))     # ✅ aware IST (+05:30)
now_naive = datetime.now()                           # ⚠️ naive local machine time (avoid in backends)
# datetime.utcnow()                                  # ❌ deprecated in 3.12+, returns naive!
```

### 2.2 Converting Between Timezones
* **Aware → Another Timezone:** `dt.astimezone(ZoneInfo("America/New_York"))` (changes clock hour, **same instant** in time).
* **Naive → Attach Timezone (only when you KNOW what zone a legacy string was in):** `naive_dt.replace(tzinfo=ZoneInfo("Asia/Kolkata"))`.
  *(Warning: `.replace(tzinfo=...)` does **not** shift the hour — it just stamps a label on! Never use `.replace(tzinfo=...)` to convert an already-aware datetime from UTC to IST; use `.astimezone(...)`.)*

### 2.3 Unix Epoch (`float` / `int` seconds) ↔ `datetime`
```python
ts: float = now_utc.timestamp()                              # aware datetime -> epoch seconds
dt_back = datetime.fromtimestamp(ts, tz=timezone.utc)        # epoch seconds -> aware UTC datetime
ts_ms: int = int(now_utc.timestamp() * 1000)                 # milliseconds (common in JS/Stripe/Slack APIs)
```
*(Trap: `datetime.fromtimestamp(ts)` without `tz=` returns a **naive** datetime in the OS's local timezone!)*

---

## 3. String ↔ `datetime` Parsing & Formatting

| Direction | Function | Use When | Notes |
|---|---|---|---|
| `datetime` → ISO str | `dt.isoformat()` | JSON APIs, DBs, logs | `timespec="seconds"` strips microseconds |
| ISO str → `datetime` | `datetime.fromisoformat(s)` | Parsing API payloads | **3.11+** natively accepts `"2026-12-12T09:00:00Z"` |
| `datetime` → custom str | `dt.strftime(fmt)` | Human UI, filenames, reports | `dt.strftime("%Y-%m-%d %H:%M")` |
| custom str → `datetime` | `datetime.strptime(s, fmt)` | Fixed non-ISO input | Often returns **naive** unless `%z` is in input |
| HTTP header → `datetime` | `email.utils.parsedate_to_datetime(s)` | `Date` / `Retry-After` headers | Parses RFC 2822 (`"Sat, 12 Dec 2026 09:00:00 GMT"`) |

### Essential `strftime` / `strptime` Codes

| Code | Meaning | Example |
|---|---|---|
| `%Y` / `%y` | 4-digit / 2-digit year | `2026` / `26` |
| `%m` | Zero-padded month (`01`–`12`) | `12` |
| `%b` / `%B` | Abbreviated / full month | `Dec` / `December` |
| `%d` | Zero-padded day (`01`–`31`) | `12` |
| `%H` / `%I` | 24-hour / 12-hour (`%p` for AM/PM) | `14` / `02 PM` |
| `%M` / `%S` / `%f` | Minute / Second / Microseconds | `30` / `05` / `123456` |
| `%z` / `%Z` | UTC offset / TZ name | `+0530` / `IST` |

---

## 4. Arithmetic, Truncation & Calendar Math

* **Fixed durations (`timedelta`):**
  `deadline = now_utc + timedelta(days=7, hours=2)`
  `diff_seconds = (end_dt - start_dt).total_seconds()` *(Beware: `td.seconds` is ONLY the remainder modulo 1 day `0..86399`! Always use `.total_seconds()`!)*
* **Start of day / truncation:**
  `start_of_day = now_utc.replace(hour=0, minute=0, second=0, microsecond=0)`
* **Month / Year arithmetic:** `timedelta` has **no `months=` or `years=`** (months have 28–31 days).
  * Stdlib: `calendar.monthrange(year, month)` gives `(first_weekday, days_in_month)`.
  * Third-party: `dateutil.relativedelta(months=1)` handles end-of-month clamping (`Jan 31 + 1 month = Feb 28`).

---

## 5. Standard Library vs Third-Party Libraries

| Library | Best For | Interview Note |
|---|---|---|
| **`datetime` + `zoneinfo`** (stdlib) | 95% of backend work | Zero deps, fast, IANA TZ built in (install `tzdata` package on minimal Windows/Docker images if needed) |
| **`time`** (stdlib) | `time.monotonic()`, `time.perf_counter()`, `time.sleep()` | Use `monotonic()` for timeouts/rate limiters, `perf_counter()` for micro-benchmarks |
| **`python-dateutil`** | `relativedelta(months=1)`, `parser.isoparse`, `rrule` (recurring schedules) | Standard answer when asked how to add calendar months or expand cron-like rules |
| **`pydantic` v2** | Validating incoming API date strings (`AwareDatetime`, `PastDatetime`) | Rejects naive timestamps automatically at the FastAPI boundary |
| **`freezegun` / `time-machine`** | Freezing wall-clock `datetime.now()` in `pytest` | Good for legacy code; **prefer injecting a `Clock` Protocol** in clean LLD |

---

## 6. Common Interview Traps

1. **The `td.seconds` bug:** `timedelta(days=2, hours=1).seconds` returns `3600` (1 hour), **not** `176400`! Always use `.total_seconds()`.
2. **Naive `datetime.utcnow()`:** Deprecated in 3.12+; returns a naive datetime that blows up when compared to `datetime.now(timezone.utc)`.
3. **`.replace(tzinfo=...)` vs `.astimezone(...)`:** `.replace` keeps the wall clock numbers unchanged and re-labels them; `.astimezone` converts the instant across zones.
4. **Windows `tzdata` gotcha:** On Windows (and stripped Alpine Linux Docker containers), `ZoneInfo("Asia/Kolkata")` requires the `tzdata` PyPI package (`pip install tzdata`) because the OS doesn't ship an IANA tzdb file in `/usr/share/zoneinfo`.
5. **Wall clock for rate limits/locks:** Using `datetime.now()` for elapsed-time math breaks if NTP steps the clock back; use `time.monotonic()`.

---

## 7. Runnable Cheat-Sheet Script

```python
# Run: datetime_cheatsheet.py
from datetime import date, datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
import time
from zoneinfo import ZoneInfo

# 1. Create aware UTC & convert to IST / NY
utc_now = datetime(2026, 12, 12, 9, 15, 0, tzinfo=timezone.utc)
ist_now = utc_now.astimezone(ZoneInfo("Asia/Kolkata"))
ny_now = utc_now.astimezone(ZoneInfo("America/New_York"))
print("UTC:", utc_now.isoformat())
print("IST:", ist_now.isoformat())
print("NY :", ny_now.isoformat())

# 2. ISO-8601 parsing (Python 3.11+ handles trailing 'Z')
parsed_iso = datetime.fromisoformat("2026-12-12T09:15:00Z")
assert parsed_iso == utc_now

# 3. Custom format parsing & formatting
custom = datetime.strptime("12-Dec-2026 14:45 +0530", "%d-%b-%Y %H:%M %z")
print("Custom -> UTC:", custom.astimezone(timezone.utc).strftime("%Y/%m/%d %H:%M:%S %Z"))

# 4. Epoch seconds <-> aware UTC
epoch = utc_now.timestamp()
from_epoch = datetime.fromtimestamp(epoch, tz=timezone.utc)
assert from_epoch == utc_now

# 5. HTTP Retry-After / Date header parsing
http_dt = parsedate_to_datetime("Sat, 12 Dec 2026 09:15:00 GMT")
print("HTTP header:", http_dt.isoformat())

# 6. timedelta trap: .seconds vs .total_seconds()
delta = timedelta(days=2, hours=1)
print("delta.seconds (trap):", delta.seconds, "| total_seconds:", delta.total_seconds())

# 7. Monotonic duration measurement
t0 = time.monotonic()
time.sleep(0.01)
elapsed_ms = (time.monotonic() - t0) * 1000
print(f"monotonic elapsed >= 10ms: {elapsed_ms >= 9.0}")
