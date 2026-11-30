"""Next run times for five-field cron expressions (naive datetimes, no time zones or DST).

Fields: minute 0-59, hour 0-23, day of month 1-31, month 1-12, day of week 0-7 (0 and 7 are Sunday, 1 Monday).
Each field is a comma-separated list of items: `*`, `a`, `a-b`, or any of those with a step `/n` (`*/n` from the
field's lowest, `a-b/n` = a, a+n, ... <= b, `a/n` = a, a+n, ... <= the field's highest). Month names jan-dec
and day names sun-sat (any case) may stand wherever a month or day-of-week number may, ranges included
(`mon-fri`, `jun-aug/2`); a step is always a number. In day of month, an item may also be `L` (the month's last
day) or `L-n` (n days before it, n 0-30; a day before the 1st never matches); these take no step or range, and
mix with other items (`1,15,L`). In day of week, `D#n` is the n-th such weekday of the month (n 1-5; `fri#2`,
`5#2`, `7#1` = first Sunday) and `DL` is the month's last such weekday (`1L`, `sunL`); these too take no step or
range, and they count as a restriction for the day rule.

Day rule: if both day of month and day of week are restricted (neither is `*`), a day matches when either does;
otherwise it must match both.

next_run(expr, after): the first matching minute strictly after `after` (its seconds dropped first).
next_runs(expr, after, n): the next n, each strictly after the one before.
ValueError: an out-of-range value, a > b, a step of 0, not five fields, or an expression that can never match.
"""
from __future__ import annotations

from datetime import datetime, timedelta

RANGES = [(0, 59), (0, 23), (1, 31), (1, 12), (0, 7)]
SEARCH_DAYS = 366 * 8  # every (day of month, month, day of week) combination recurs within 28 years; 8 covers leap days


NAMES = {3: "jan feb mar apr may jun jul aug sep oct nov dec".split(), 4: "sun mon tue wed thu fri sat".split()}


def _num(text: str, lo: int, hi: int, names: list | None = None) -> int:
    if names and text.lower() in names:
        return names.index(text.lower()) + lo
    if not text.isdigit():
        raise ValueError(f"not a number: {text!r}")
    v = int(text)
    if not lo <= v <= hi:
        raise ValueError(f"{v} outside {lo}-{hi}")
    return v


def parse_field(text: str, lo: int, hi: int, names: list | None = None) -> tuple[set[int], bool]:
    """(values, restricted): restricted is False only for a bare `*`."""
    values: set[int] = set()
    for item in text.split(","):
        if lo == 1 and hi == 31 and item.startswith("L"):
            back = _num(item[2:], 0, 30) if item.startswith("L-") else (0 if item == "L" else _num("x", 0, 0))
            values.add(-1 - back)  # counted from the month's end
            continue
        if lo == 0 and hi == 7 and ("#" in item or (item.endswith(("L", "l")) and len(item) > 1)):
            if "#" in item:
                day, _, nth = item.partition("#")
                values.add((_num(day, lo, hi, names) % 7, _num(nth, 1, 5)))
            else:
                values.add((_num(item[:-1], lo, hi, names) % 7, "L"))
            continue
        base, _, step_text = item.partition("/")
        step = _num(step_text, 1, hi - lo + 1) if step_text else 1
        if base == "*":
            a, b = lo, hi
        elif "-" in base:
            left, _, right = base.partition("-")
            a, b = _num(left, lo, hi, names), _num(right, lo, hi, names)
            if a > b:
                raise ValueError(f"range {a}-{b} runs backward")
        else:
            a = _num(base, lo, hi, names)
            b = hi if step_text else a
        values.update(range(a, b + 1, step))
    return values, text != "*"


class Cron:
    def __init__(self, expr: str):
        parts = expr.split()
        if len(parts) != 5:
            raise ValueError(f"want five fields, got {len(parts)}")
        fields = [parse_field(p, lo, hi, NAMES.get(i)) for i, (p, (lo, hi)) in enumerate(zip(parts, RANGES))]
        (self.minutes, _), (self.hours, _), (self.mdays, self.mday_set), (self.months, _), (dows, self.dow_set) = fields
        self.dows = {d if isinstance(d, tuple) else d % 7 for d in dows}

    def day_matches(self, d: datetime) -> bool:
        if d.month not in self.months:
            return False
        last = ((d.replace(day=28) + timedelta(days=4)).replace(day=1) - timedelta(days=1)).day
        mday = d.day in self.mdays or d.day - last - 1 in self.mdays
        wd = (d.weekday() + 1) % 7
        dow = wd in self.dows or (wd, (d.day - 1) // 7 + 1) in self.dows or (d.day + 7 > last and (wd, "L") in self.dows)
        if self.mday_set and self.dow_set:
            return mday or dow
        return mday and dow

    def next_after(self, after: datetime) -> datetime:
        start = after.replace(second=0, microsecond=0) + timedelta(minutes=1)
        day = start.replace(hour=0, minute=0)
        for _ in range(SEARCH_DAYS):
            if self.day_matches(day):
                for h in sorted(self.hours):
                    for m in sorted(self.minutes):
                        t = day.replace(hour=h, minute=m)
                        if t >= start:
                            return t
            day += timedelta(days=1)
        raise ValueError("expression never matches")


def next_run(expr: str, after: datetime) -> datetime:
    return Cron(expr).next_after(after)


def next_runs(expr: str, after: datetime, n: int) -> list[datetime]:
    cron, out = Cron(expr), []
    for _ in range(n):
        after = cron.next_after(after)
        out.append(after)
    return out
