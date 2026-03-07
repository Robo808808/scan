from __future__ import annotations

import json
import os
import sqlite3
from datetime import datetime
from pathlib import Path
from typing import Any

from fastapi import Depends, FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse
from fastapi.templating import Jinja2Templates
from pydantic import BaseModel, Field
from starlette.requests import Request

BASE_DIR = Path(__file__).resolve().parent.parent
DB_PATH = Path(os.getenv("DRIFT_DB_PATH", BASE_DIR / "oracle_drift.db"))
API_TOKEN = os.getenv("API_TOKEN", "")
TEMPLATES = Jinja2Templates(directory=str(BASE_DIR / "templates"))

app = FastAPI(title="Oracle Drift Demo", version="0.1.0")


class SnapshotIn(BaseModel):
    snapshot_id: str | None = None
    host: str
    label: str
    captured_at: str
    os_name: str | None = None
    os_release: str | None = None
    facts: list[str] = Field(default_factory=list)


class CompareResult(BaseModel):
    status: str
    fact: str


class CompareIn(BaseModel):
    compare_id: str | None = None
    host: str
    pre_label: str
    post_label: str
    summary: dict[str, int]
    results: list[CompareResult] = Field(default_factory=list)


def get_conn() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    conn = get_conn()
    cur = conn.cursor()
    cur.executescript(
        """
        CREATE TABLE IF NOT EXISTS snapshots (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            snapshot_id TEXT,
            host TEXT NOT NULL,
            label TEXT NOT NULL,
            captured_at TEXT NOT NULL,
            os_name TEXT,
            os_release TEXT,
            payload_json TEXT NOT NULL,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS snapshot_facts (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            snapshot_row_id INTEGER NOT NULL,
            fact TEXT NOT NULL,
            FOREIGN KEY(snapshot_row_id) REFERENCES snapshots(id)
        );

        CREATE TABLE IF NOT EXISTS compares (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            compare_id TEXT,
            host TEXT NOT NULL,
            pre_label TEXT NOT NULL,
            post_label TEXT NOT NULL,
            same_count INTEGER NOT NULL DEFAULT 0,
            missing_in_post_count INTEGER NOT NULL DEFAULT 0,
            new_in_post_count INTEGER NOT NULL DEFAULT 0,
            payload_json TEXT NOT NULL,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS compare_results (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            compare_row_id INTEGER NOT NULL,
            status TEXT NOT NULL,
            fact TEXT NOT NULL,
            FOREIGN KEY(compare_row_id) REFERENCES compares(id)
        );

        CREATE INDEX IF NOT EXISTS idx_snapshots_host ON snapshots(host);
        CREATE INDEX IF NOT EXISTS idx_snapshots_host_label ON snapshots(host, label);
        CREATE INDEX IF NOT EXISTS idx_compares_host ON compares(host);
        CREATE INDEX IF NOT EXISTS idx_compare_results_compare_row_id ON compare_results(compare_row_id);
        """
    )
    conn.commit()
    conn.close()


@app.on_event("startup")
def startup() -> None:
    init_db()


def auth_check(authorization: str | None = Header(default=None)) -> None:
    if not API_TOKEN:
        return
    expected = f"Bearer {API_TOKEN}"
    if authorization != expected:
        raise HTTPException(status_code=401, detail="Unauthorized")


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok", "time": datetime.utcnow().isoformat()}


@app.post("/api/snapshots")
def create_snapshot(payload: SnapshotIn, _: None = Depends(auth_check)) -> dict[str, Any]:
    conn = get_conn()
    cur = conn.cursor()
    created_at = datetime.utcnow().isoformat()
    cur.execute(
        """
        INSERT INTO snapshots (snapshot_id, host, label, captured_at, os_name, os_release, payload_json, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (
            payload.snapshot_id,
            payload.host,
            payload.label,
            payload.captured_at,
            payload.os_name,
            payload.os_release,
            payload.model_dump_json(),
            created_at,
        ),
    )
    snapshot_row_id = cur.lastrowid
    cur.executemany(
        "INSERT INTO snapshot_facts (snapshot_row_id, fact) VALUES (?, ?)",
        [(snapshot_row_id, fact) for fact in payload.facts],
    )
    conn.commit()
    conn.close()
    return {
        "status": "stored",
        "snapshot_row_id": snapshot_row_id,
        "host": payload.host,
        "label": payload.label,
        "fact_count": len(payload.facts),
    }


@app.post("/api/compares")
def create_compare(payload: CompareIn, _: None = Depends(auth_check)) -> dict[str, Any]:
    conn = get_conn()
    cur = conn.cursor()
    created_at = datetime.utcnow().isoformat()
    cur.execute(
        """
        INSERT INTO compares (
            compare_id, host, pre_label, post_label,
            same_count, missing_in_post_count, new_in_post_count,
            payload_json, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (
            payload.compare_id,
            payload.host,
            payload.pre_label,
            payload.post_label,
            int(payload.summary.get("same", 0)),
            int(payload.summary.get("missing_in_post", 0)),
            int(payload.summary.get("new_in_post", 0)),
            payload.model_dump_json(),
            created_at,
        ),
    )
    compare_row_id = cur.lastrowid
    cur.executemany(
        "INSERT INTO compare_results (compare_row_id, status, fact) VALUES (?, ?, ?)",
        [(compare_row_id, row.status, row.fact) for row in payload.results],
    )
    conn.commit()
    conn.close()
    return {
        "status": "stored",
        "compare_row_id": compare_row_id,
        "host": payload.host,
        "pre_label": payload.pre_label,
        "post_label": payload.post_label,
        "result_count": len(payload.results),
    }


@app.get("/api/dashboard/summary")
def dashboard_summary(_: None = Depends(auth_check)) -> dict[str, Any]:
    conn = get_conn()
    cur = conn.cursor()

    snapshots = cur.execute("SELECT COUNT(*) AS c FROM snapshots").fetchone()["c"]
    compares = cur.execute("SELECT COUNT(*) AS c FROM compares").fetchone()["c"]
    latest_compares = cur.execute(
        """
        SELECT host, pre_label, post_label, same_count, missing_in_post_count, new_in_post_count, created_at
        FROM compares
        ORDER BY id DESC
        LIMIT 20
        """
    ).fetchall()

    latest_snapshot_per_host = cur.execute(
        """
        SELECT s.host, s.label, s.captured_at, s.created_at
        FROM snapshots s
        JOIN (
            SELECT host, MAX(id) AS max_id
            FROM snapshots
            GROUP BY host
        ) x ON s.id = x.max_id
        ORDER BY s.host
        """
    ).fetchall()

    conn.close()
    return {
        "snapshot_count": snapshots,
        "compare_count": compares,
        "latest_snapshots": [dict(r) for r in latest_snapshot_per_host],
        "latest_compares": [dict(r) for r in latest_compares],
    }


@app.get("/api/compares/{compare_row_id}")
def get_compare(compare_row_id: int, _: None = Depends(auth_check)) -> dict[str, Any]:
    conn = get_conn()
    cur = conn.cursor()
    header = cur.execute("SELECT * FROM compares WHERE id = ?", (compare_row_id,)).fetchone()
    if not header:
        conn.close()
        raise HTTPException(status_code=404, detail="Compare not found")

    rows = cur.execute(
        "SELECT status, fact FROM compare_results WHERE compare_row_id = ? ORDER BY status, fact",
        (compare_row_id,),
    ).fetchall()
    conn.close()
    return {"compare": dict(header), "results": [dict(r) for r in rows]}


@app.get("/", response_class=HTMLResponse)
def dashboard(request: Request) -> HTMLResponse:
    conn = get_conn()
    cur = conn.cursor()

    latest_compares = cur.execute(
        """
        SELECT id, host, pre_label, post_label, same_count, missing_in_post_count, new_in_post_count, created_at
        FROM compares
        ORDER BY id DESC
        LIMIT 20
        """
    ).fetchall()

    latest_snapshots = cur.execute(
        """
        SELECT id, host, label, captured_at, created_at
        FROM snapshots
        ORDER BY id DESC
        LIMIT 20
        """
    ).fetchall()

    summary = {
        "snapshot_count": cur.execute("SELECT COUNT(*) FROM snapshots").fetchone()[0],
        "compare_count": cur.execute("SELECT COUNT(*) FROM compares").fetchone()[0],
        "open_drift_count": cur.execute(
            "SELECT COUNT(*) FROM compares WHERE missing_in_post_count > 0 OR new_in_post_count > 0"
        ).fetchone()[0],
    }

    conn.close()
    return TEMPLATES.TemplateResponse(
        request,
        "dashboard.html",
        {
            "summary": summary,
            "latest_compares": latest_compares,
            "latest_snapshots": latest_snapshots,
        },
    )
