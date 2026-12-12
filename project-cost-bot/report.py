"""Query and format one project's GCP spend from the per-project billing summary table.

The summary table is partitioned by export day and clustered by project, so one
project over two invoice months reads about 1 GB. Everything is pulled in a single
GROUP BY and pivoted here, so each request is one table scan.
"""

from __future__ import annotations

import calendar
import re
from dataclasses import dataclass, field
from datetime import date, timedelta

PROJECT_ID_RE = re.compile(r"[a-z][a-z0-9-]{4,28}[a-z0-9]")
TOP_N = 10
NOT_GKE = "Outside GKE (no cluster)"
UNDER, OVER, WAY_OVER = "🟢", "🟠", "🔴"
LEGEND = f"{UNDER} under  {OVER} over <50%  {WAY_OVER} over ≥50%"

QUERY = """
SELECT
  invoice_month AS month,
  service,
  IFNULL(gke_cluster, '') AS cluster,
  usage_date BETWEEN @rr_start AND @rr_end AS in_rr,
  SUM(cost) AS gross,
  SUM(cost + credits_total) AS net,
  SUM(credit_cud) AS cud,
  SUM(credit_fee_offset) AS fee_offset,
  SUM(credit_promotion) AS promotion,
  SUM(credit_discount + credit_other) AS other_credit,
  MAX(usage_date) AS last_day
FROM `{table}`
WHERE project_id = @project
  AND export_date >= DATE_SUB(@start, INTERVAL 7 DAY)
  AND invoice_month IN UNNEST(@months)
GROUP BY 1, 2, 3, 4
"""


@dataclass
class Window:
    prev: str
    cur: str
    start: date
    rr_start: date
    rr_end: date

    @classmethod
    def for_today(cls, today: date) -> "Window":
        first = today.replace(day=1)
        prev_first = (first - timedelta(days=1)).replace(day=1)
        return cls(
            prev=prev_first.strftime("%Y%m"),
            cur=first.strftime("%Y%m"),
            start=prev_first,
            rr_start=today - timedelta(days=8),
            rr_end=today - timedelta(days=2),
        )


@dataclass
class Totals:
    prev: float = 0.0
    cur: float = 0.0
    rr: float = 0.0

    def add(self, month: str, w: Window, net: float, in_rr: bool) -> None:
        if month == w.prev:
            self.prev += net
        elif month == w.cur:
            self.cur += net
        if in_rr:
            self.rr += net / 7 * 30


@dataclass
class Report:
    project: str
    window: Window
    gross_prev: float = 0.0
    total: Totals = field(default_factory=Totals)
    credits_prev: dict[str, float] = field(default_factory=dict)
    services: dict[str, Totals] = field(default_factory=dict)
    clusters: dict[str, Totals] = field(default_factory=dict)
    last_day: date | None = None
    bytes_billed: int = 0

    @property
    def empty(self) -> bool:
        return not self.services


def valid_project_id(value: str) -> bool:
    return bool(PROJECT_ID_RE.fullmatch(value or ""))


def summarise(project: str, w: Window, rows: list[dict]) -> Report:
    r = Report(project=project, window=w)
    for row in rows:
        net = float(row["net"] or 0)
        month, in_rr = row["month"], bool(row["in_rr"])
        r.total.add(month, w, net, in_rr)
        r.services.setdefault(row["service"] or "-", Totals()).add(month, w, net, in_rr)
        r.clusters.setdefault(row["cluster"] or NOT_GKE, Totals()).add(month, w, net, in_rr)
        if month == w.prev:
            r.gross_prev += float(row["gross"] or 0)
            for k in ("cud", "fee_offset", "promotion", "other_credit"):
                r.credits_prev[k] = r.credits_prev.get(k, 0.0) + float(row[k] or 0)
        if month == w.cur and row["last_day"] and (r.last_day is None or row["last_day"] > r.last_day):
            r.last_day = row["last_day"]
    return r


def usd(x: float) -> str:
    if abs(x) >= 1000:
        return f"${x / 1000:,.1f}K"
    return f"${x:,.0f}"


def month_label(yyyymm: str) -> str:
    return date(int(yyyymm[:4]), int(yyyymm[4:]), 1).strftime("%b %Y")


def month_days(yyyymm: str) -> int:
    return calendar.monthrange(int(yyyymm[:4]), int(yyyymm[4:]))[1]


def change_pct(t: Totals, w: Window, days_so_far: int) -> float | None:
    """This month's daily average so far against last month's, in percent. inf if new, None if n/a."""
    if not days_so_far:
        return None
    prev_daily = t.prev / month_days(w.prev)
    cur_daily = t.cur / days_so_far
    if prev_daily <= 0:
        return float("inf") if cur_daily > 0.5 / days_so_far else None
    return (cur_daily - prev_daily) / prev_daily * 100


def vs_prev(t: Totals, w: Window, days_so_far: int) -> str:
    pct = change_pct(t, w, days_so_far)
    if pct is None:
        return "-"
    if pct == float("inf"):
        return f"{WAY_OVER} new"
    pct = round(pct)
    dot = UNDER if pct <= 0 else OVER if pct < 50 else WAY_OVER
    return f"{dot} {pct:+d}%" if pct else f"{dot} 0%"


def by_change(rows: list[tuple[str, Totals]], w: Window, days_so_far: int) -> list[tuple[str, Totals]]:
    """Highest increase first; rows with no comparison, then the 'N others' row, go last."""
    others = [r for r in rows if r[0].endswith(" others")]
    ranked = [r for r in rows if r not in others]

    def key(kv: tuple[str, Totals]) -> float:
        pct = change_pct(kv[1], w, days_so_far)
        return float("inf") if pct is None else -pct

    return sorted(ranked, key=key) + others


def top_rows(groups: dict[str, Totals], keep: set[str] = frozenset()) -> list[tuple[str, Totals]]:
    ranked = sorted(groups.items(), key=lambda kv: -(kv[1].prev + kv[1].cur))
    ranked = [(k, t) for k, t in ranked if abs(t.prev) + abs(t.cur) + abs(t.rr) >= 0.5]
    head = ranked[:TOP_N]
    head += [(k, t) for k, t in ranked[TOP_N:] if k in keep]
    rest = [t for k, t in ranked[TOP_N:] if k not in keep]
    if rest:
        other = Totals(sum(t.prev for t in rest), sum(t.cur for t in rest), sum(t.rr for t in rest))
        head.append((f"{len(rest)} others", other))
    return head


def _cell(text: str, bold: bool = False, code: bool = False) -> dict:
    text = str(text) if str(text).strip() else " "
    if not bold and not code:
        return {"type": "raw_text", "text": text}
    style = {"bold": True} if bold else {}
    if code:
        style["code"] = True
    return {"type": "rich_text", "elements": [{"type": "rich_text_section",
            "elements": [{"type": "text", "text": text, "style": style}]}]}


def _row(label: str, t: Totals | None = None, bold: bool = False, vs: str = "",
         highlight: bool = False) -> list[dict]:
    if t is None:
        return [_cell(label, True, highlight)] + [_cell("")] * 3
    cur = f"{usd(t.cur)} ({vs})" if vs and vs != "-" else usd(t.cur)
    return [_cell(label, bold, highlight), _cell(usd(t.prev), bold), _cell(cur, bold), _cell(usd(t.rr), bold)]


def slack_message(r: Report, user_id: str, source_table: str) -> dict:
    w = r.window
    if r.empty:
        return {"response_type": "ephemeral",
                "text": f"No billing rows for `{r.project}` in {month_label(w.prev)} or {month_label(w.cur)}. "
                        "Check that you entered the project ID, not the display name."}

    days = r.last_day.day if r.last_day else 0
    prev_short = date(int(w.prev[:4]), int(w.prev[4:]), 1).strftime("%b")
    cur_first = date(int(w.cur[:4]), int(w.cur[4:]), 1)
    if r.last_day:
        period = (f":date: *{cur_first:%-d %b} – {r.last_day:%-d %b %Y}* "
                  f"(Day {days}/{month_days(w.cur)})  |  {LEGEND}")
    else:
        period = f":date: *{month_label(w.cur)}*: no spend yet  |  {LEGEND}"
    credits = sum(r.credits_prev.values())
    if days:
        so_far = (f"*{usd(r.total.cur)}* so far this month, {vs_prev(r.total, w, days)} vs {prev_short} "
                  f"by daily average.")
    else:
        so_far = f"No billing data for {cur_first:%b} yet."
    summary = (f"{so_far} {month_label(w.prev)}: *{usd(r.total.prev)}* net "
               f"({usd(r.gross_prev)} gross, {usd(-credits)} credits). "
               f"Last 7 full days run at about *{usd(r.total.rr)}* per 30 days.")

    header = [_cell("", True), _cell(f"{month_label(w.prev)} net", True),
              _cell(f"{month_label(w.cur)} so far (vs {prev_short})", True), _cell("30-day run rate", True)]
    rows = [header, _row("Total", r.total, bold=True, vs=vs_prev(r.total, w, days), highlight=True),
            _row("By service", highlight=True)]
    rows += [_row(k, t, vs=vs_prev(t, w, days)) for k, t in by_change(top_rows(r.services), w, days)]
    gke = {k: t for k, t in r.clusters.items() if k != NOT_GKE}
    rows.append(_row("By GKE cluster", highlight=True))
    if gke:
        rows += [_row(k, t, vs=vs_prev(t, w, days)) for k, t in by_change(top_rows(gke), w, days)]
    else:
        rows.append([_cell("No GKE clusters")] + [_cell("N/A")] * 3)
    if NOT_GKE in r.clusters:
        t = r.clusters[NOT_GKE]
        rows.append(_row(NOT_GKE, t, bold=True, vs=vs_prev(t, w, days), highlight=True))

    gb = r.bytes_billed / 1e9
    if days:
        compare = (f"vs {prev_short} = ({cur_first:%b} total ÷ {days} days) compared with "
                   f"({prev_short} total ÷ {month_days(w.prev)} days).")
    else:
        compare = (f"vs {prev_short} shows - until {cur_first:%b} has billing data, "
                   f"normally from the 2nd or 3rd.")
    context = (f"Requested by <@{user_id}>.\n"
               f"Net = cost − credits.\n"
               f"{compare}\n"
               f"Source `{source_table}`, refreshed daily at 03:00 UTC, so the current month lags "
               f"by about a day. Query billed {gb:.1f} GB.")
    return {
        "response_type": "in_channel",
        "text": f"GCP spend for {r.project}: {usd(r.total.prev)} net in {month_label(w.prev)}",
        "blocks": [
            {"type": "header", "text": {"type": "plain_text", "text": f"GCP spend: {r.project}"[:150]}},
            {"type": "section", "text": {"type": "mrkdwn", "text": period}},
            {"type": "divider"},
            {"type": "section", "text": {"type": "mrkdwn", "text": summary}},
            {"type": "table", "column_settings": [{"is_wrapped": True}] + [{"align": "right"}] * 3, "rows": rows},
            {"type": "context", "elements": [{"type": "mrkdwn", "text": context}]},
        ],
    }
