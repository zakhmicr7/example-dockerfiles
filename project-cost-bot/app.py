"""Slack /project-cost: opens a modal for a GCP project ID and posts its spend table.

Slack needs an answer within 3 seconds, so the handlers only verify, validate and
acknowledge; the BigQuery work runs on a background thread and the result goes back
through the command's response_url (valid 30 minutes). Cloud Run must be deployed
with --no-cpu-throttling or that thread is starved once the response is sent.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import threading
import time
import urllib.request
from datetime import datetime, timezone

from flask import Flask, Response, jsonify, request
from google.cloud import bigquery

import report

SIGNING_SECRET = os.environ["SLACK_SIGNING_SECRET"].encode()
BOT_TOKEN = os.environ["SLACK_BOT_TOKEN"]
ALLOWED_CHANNELS = {c.strip().lstrip("#") for c in os.environ["ALLOWED_CHANNELS"].split(",") if c.strip()}
SOURCE_TABLE = os.environ.get("SOURCE_TABLE", "prod-prod0-3966.finops_cost_analysis.project_daily_cost")
JOB_PROJECT = os.environ.get("BQ_JOB_PROJECT") or None
MAX_BYTES_BILLED = int(os.environ.get("MAX_BYTES_BILLED", str(20 * 10**9)))
CACHE_TTL_S = int(os.environ.get("CACHE_TTL_S", "1800"))

app = Flask(__name__)
bq = bigquery.Client(project=JOB_PROJECT)
_cache: dict[str, tuple[float, report.Report]] = {}
_cache_lock = threading.Lock()


def log(severity: str, message: str, **fields) -> None:
    print(json.dumps({"severity": severity, "message": message, **fields}), flush=True)


def verified() -> bool:
    ts = request.headers.get("X-Slack-Request-Timestamp", "")
    sig = request.headers.get("X-Slack-Signature", "")
    if not ts.isdigit() or abs(time.time() - int(ts)) > 300:
        return False
    base = b"v0:" + ts.encode() + b":" + request.get_data()
    expected = "v0=" + hmac.new(SIGNING_SECRET, base, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, sig)


def channel_allowed(channel_id: str | None, channel_name: str | None) -> bool:
    return bool({channel_id, channel_name} & ALLOWED_CHANNELS)


def slack_post(url: str, payload: dict, token: str | None = None) -> dict:
    headers = {"Content-Type": "application/json; charset=utf-8"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers)
    with urllib.request.urlopen(req, timeout=10) as r:
        body = r.read().decode()
    try:
        return json.loads(body)
    except ValueError:
        return {"ok": body == "ok", "body": body}


def modal(private_metadata: str, initial: str = "") -> dict:
    element = {"type": "plain_text_input", "action_id": "project_id",
               "placeholder": {"type": "plain_text", "text": "e.g. cd-play"}}
    if initial:
        element["initial_value"] = initial
    return {
        "type": "modal",
        "callback_id": "project_cost",
        "private_metadata": private_metadata,
        "title": {"type": "plain_text", "text": "Project cost"},
        "submit": {"type": "plain_text", "text": "Analyse"},
        "close": {"type": "plain_text", "text": "Cancel"},
        "blocks": [
            {"type": "input", "block_id": "project", "element": element,
             "label": {"type": "plain_text", "text": "GCP project ID"},
             "hint": {"type": "plain_text", "text": "The project ID, not the display name. Last full month "
                                                   "and this month, by service and GKE cluster."}},
        ],
    }


def run_report(project: str) -> report.Report:
    with _cache_lock:
        hit = _cache.get(project)
    if hit and time.time() - hit[0] < CACHE_TTL_S:
        return hit[1]

    w = report.Window.for_today(datetime.now(timezone.utc).date())
    job = bq.query(
        report.QUERY.format(table=SOURCE_TABLE),
        job_config=bigquery.QueryJobConfig(
            maximum_bytes_billed=MAX_BYTES_BILLED,
            labels={"app": "project-cost-bot"},
            query_parameters=[
                bigquery.ScalarQueryParameter("project", "STRING", project),
                bigquery.ScalarQueryParameter("start", "DATE", w.start),
                bigquery.ScalarQueryParameter("rr_start", "DATE", w.rr_start),
                bigquery.ScalarQueryParameter("rr_end", "DATE", w.rr_end),
                bigquery.ArrayQueryParameter("months", "STRING", [w.prev, w.cur]),
            ],
        ),
    )
    rows = [dict(r) for r in job.result(timeout=120)]
    rep = report.summarise(project, w, rows)
    rep.bytes_billed = job.total_bytes_billed or 0
    with _cache_lock:
        _cache[project] = (time.time(), rep)
    return rep


def analyse_and_reply(project: str, user_id: str, user_name: str, channel_id: str, response_url: str) -> None:
    started = time.time()
    try:
        slack_post(response_url, {"response_type": "ephemeral", "text": f"Analysing `{project}`, about 15 seconds..."})
        rep = run_report(project)
        msg = report.slack_message(rep, user_id, SOURCE_TABLE)
        resp = slack_post(response_url, msg)
        if not resp.get("ok"):
            log("ERROR", "slack rejected report", project=project, response=resp)
            slack_post(response_url, {"response_type": "ephemeral",
                                      "text": f"Slack rejected the table for `{project}`: {resp}"})
        log("INFO", "report posted", project=project, user_id=user_id, user_name=user_name,
            channel_id=channel_id, bytes_billed=rep.bytes_billed, empty=rep.empty,
            seconds=round(time.time() - started, 1))
    except Exception as e:  # noqa: BLE001 - every failure must reach the user, not just the log
        log("ERROR", "report failed", project=project, user_id=user_id, error=repr(e))
        try:
            slack_post(response_url, {"response_type": "ephemeral",
                                      "text": f"Could not analyse `{project}`: {type(e).__name__}: {str(e)[:300]}"})
        except Exception as e2:  # noqa: BLE001
            log("ERROR", "could not report failure to slack", error=repr(e2))


def start(project: str, user_id: str, user_name: str, channel_id: str, response_url: str) -> None:
    threading.Thread(target=analyse_and_reply, daemon=True,
                     args=(project, user_id, user_name, channel_id, response_url)).start()


@app.get("/health")
def health():
    return "ok"


@app.post("/slack/commands")
def command():
    if not verified():
        return Response("invalid signature", status=401)
    f = request.form
    log("INFO", "command", user_id=f.get("user_id"), user_name=f.get("user_name"),
        channel_id=f.get("channel_id"), channel_name=f.get("channel_name"), text=f.get("text"))
    if not channel_allowed(f.get("channel_id"), f.get("channel_name")):
        allowed = ", ".join(f"#{c}" for c in sorted(ALLOWED_CHANNELS))
        return jsonify(response_type="ephemeral", text=f"/project-cost only runs in {allowed}.")

    text = (f.get("text") or "").strip().lower()
    if report.valid_project_id(text):
        start(text, f["user_id"], f.get("user_name", ""), f["channel_id"], f["response_url"])
        return Response("", status=200)

    meta = json.dumps({"response_url": f["response_url"], "channel_id": f["channel_id"],
                       "channel_name": f.get("channel_name")})
    resp = slack_post("https://slack.com/api/views.open",
                      {"trigger_id": f["trigger_id"], "view": modal(meta, text)}, token=BOT_TOKEN)
    if not resp.get("ok"):
        log("ERROR", "views.open failed", response=resp)
        return jsonify(response_type="ephemeral", text=f"Could not open the form ({resp.get('error')}). "
                                                       "Try `/project-cost <project-id>`.")
    return Response("", status=200)


@app.post("/slack/interactions")
def interactions():
    if not verified():
        return Response("invalid signature", status=401)
    payload = json.loads(request.form["payload"])
    view = payload.get("view") or {}
    if payload.get("type") != "view_submission" or view.get("callback_id") != "project_cost":
        return Response("", status=200)

    project = (view["state"]["values"]["project"]["project_id"]["value"] or "").strip().lower()
    if not report.valid_project_id(project):
        return jsonify(response_action="errors",
                       errors={"project": "6 to 30 characters: lowercase letters, digits and hyphens, "
                                          "starting with a letter."})
    meta = json.loads(view["private_metadata"])
    if not channel_allowed(meta["channel_id"], meta.get("channel_name")):
        return Response("", status=200)
    user = payload["user"]
    start(project, user["id"], user.get("username", ""), meta["channel_id"], meta["response_url"])
    return Response("", status=200)


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))
