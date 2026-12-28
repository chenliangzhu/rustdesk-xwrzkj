#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
XWRZ Remote (星网远控) Account, Registration & Cloud Device List API Server
Compatible with RustDesk Flutter / Rust Client HTTP API (port 21114).
Zero external dependencies — uses Python 3 standard library + SQLite WAL mode.
"""

from __future__ import annotations

import base64
import gzip
import hashlib
import hmac
import io
import json
import os
import secrets
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import urllib.parse
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DB_PATH = os.environ.get("XWRZ_API_DB", "/opt/rustdesk-server/data/xwrz_api.db")
BIND_HOST = os.environ.get("XWRZ_API_HOST", "0.0.0.0")
BIND_PORT = int(os.environ.get("XWRZ_API_PORT", "21114"))

_db_lock = threading.Lock()


def transcode_pdf_b64_to_xps_b64(pdf_b64: str, opts: dict) -> str:
    """Server-side PDF -> XPS transcoder via Ghostscript so Windows clients print via native C++ StartXpsPrintJob without spawning PowerShell."""
    gs_bin = shutil.which("gs")
    if not gs_bin:
        raise RuntimeError("云端未安装 Ghostscript PDF->XPS 转码组件")
    raw_pdf = base64.b64decode(pdf_b64)
    work_dir = tempfile.mkdtemp(prefix="xwrz_pdf2xps_")
    try:
        in_pdf = os.path.join(work_dir, "in.pdf")
        src_pdf = in_pdf
        with open(in_pdf, "wb") as f:
            f.write(raw_pdf)

        p_start = max(1, int(opts.get("page_start") or 1))
        p_end = max(0, int(opts.get("page_end") or 0))
        copies = max(1, min(99, int(opts.get("copies") or 1)))
        is_mono = str(opts.get("color_mode") or "mono").lower() == "mono"
        orient = str(opts.get("orientation") or "portrait").lower()
        fit_to_page = opts.get("fit_to_page") is not False

        if p_start > 1 or p_end > 0:
            sliced_pdf = os.path.join(work_dir, "sliced.pdf")
            slice_cmd = [
                gs_bin,
                "-dNOPAUSE",
                "-dBATCH",
                "-dSAFER",
                "-dQUIET",
                "-sDEVICE=pdfwrite",
                f"-dFirstPage={p_start}",
            ]
            if p_end >= p_start:
                slice_cmd.append(f"-dLastPage={p_end}")
            slice_cmd.extend([f"-sOutputFile={sliced_pdf}", in_pdf])
            subprocess.run(slice_cmd, check=True, timeout=45)
            src_pdf = sliced_pdf

        out_xps = os.path.join(work_dir, "out.xps")
        dpi = "-r200" if len(raw_pdf) > 1_800_000 else "-r300"
        xps_cmd = [
            gs_bin,
            "-dNOPAUSE",
            "-dBATCH",
            "-dSAFER",
            "-dQUIET",
            "-sDEVICE=xpswrite",
            dpi,
        ]
        if fit_to_page:
            if orient == "landscape":
                xps_cmd.extend(
                    [
                        "-dDEVICEWIDTHPOINTS=842",
                        "-dDEVICEHEIGHTPOINTS=595",
                        "-dFIXEDMEDIA",
                        "-dPDFFitPage",
                    ]
                )
            elif orient == "portrait":
                xps_cmd.extend(
                    [
                        "-dDEVICEWIDTHPOINTS=595",
                        "-dDEVICEHEIGHTPOINTS=842",
                        "-dFIXEDMEDIA",
                        "-dPDFFitPage",
                    ]
                )
        if is_mono:
            xps_cmd.extend(
                [
                    "-sColorConversionStrategy=Gray",
                    "-dProcessColorModel=/DeviceGray",
                ]
            )
        xps_cmd.append(f"-sOutputFile={out_xps}")
        xps_cmd.extend([src_pdf] * copies)
        subprocess.run(xps_cmd, check=True, timeout=90)
        with open(out_xps, "rb") as f:
            return base64.b64encode(f.read()).decode("ascii")
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)


def split_oversized_job_for_legacy_client(
    payload_b64: str, fmt: str, target_gz_bytes: int = 1_350_000
) -> list[str]:
    """Split an oversized multi-page XPS or PDF job into sequential page batches (< ~1.4 MB gzipped each)
    so legacy 12-second-timeout Windows clients download and print large 20+ page documents over 3 Mbps
    without timing out."""
    raw = base64.b64decode(payload_b64)
    gz_total = len(gzip.compress(payload_b64.encode("ascii"), compresslevel=5))
    if gz_total <= 1_850_000:
        return [payload_b64]

    work_dir = tempfile.mkdtemp(prefix="xwrz_split_")
    try:
        if fmt == "xps":
            gxps_bin = shutil.which("gxps")
            if not gxps_bin:
                return [payload_b64]
            try:
                with zipfile.ZipFile(io.BytesIO(raw), "r") as zf:
                    num_pages = sum(
                        1 for n in zf.namelist() if n.lower().endswith(".fpage")
                    )
            except Exception:
                num_pages = 0
            if num_pages < 2:
                return [payload_b64]
            in_xps = os.path.join(work_dir, "in.xps")
            with open(in_xps, "wb") as f:
                f.write(raw)
            num_batches = min(
                num_pages, max(2, (gz_total + target_gz_bytes - 1) // target_gz_bytes)
            )
            step = max(1, (num_pages + num_batches - 1) // num_batches)
            parts: list[str] = []
            p = 1
            idx = 0
            while p <= num_pages:
                p_end = min(num_pages, p + step - 1)
                idx += 1
                part_path = os.path.join(work_dir, f"part_{idx}.xps")
                subprocess.run(
                    [
                        gxps_bin,
                        "-dNOPAUSE",
                        "-dBATCH",
                        "-dSAFER",
                        "-dQUIET",
                        "-sDEVICE=xpswrite",
                        "-r200",
                        f"-dFirstPage={p}",
                        f"-dLastPage={p_end}",
                        f"-sOutputFile={part_path}",
                        in_xps,
                    ],
                    check=True,
                    timeout=90,
                )
                with open(part_path, "rb") as pf:
                    parts.append(base64.b64encode(pf.read()).decode("ascii"))
                p = p_end + 1
            return parts if len(parts) >= 2 else [payload_b64]

        if fmt == "pdf":
            gs_bin = shutil.which("gs")
            if not gs_bin:
                return [payload_b64]
            in_pdf = os.path.join(work_dir, "in.pdf")
            with open(in_pdf, "wb") as f:
                f.write(raw)
            cnt_proc = subprocess.run(
                [
                    gs_bin,
                    "-q",
                    "-dNODISPLAY",
                    "-dNOSAFER",
                    "-c",
                    f"({in_pdf}) (r) file runpdfbegin pdfpagecount = quit",
                ],
                capture_output=True,
                text=True,
                timeout=20,
            )
            try:
                num_pages = int((cnt_proc.stdout or "").strip().splitlines()[-1])
            except Exception:
                num_pages = 0
            if num_pages < 2:
                return [payload_b64]
            num_batches = min(
                num_pages, max(2, (gz_total + target_gz_bytes - 1) // target_gz_bytes)
            )
            step = max(1, (num_pages + num_batches - 1) // num_batches)
            parts = []
            p = 1
            idx = 0
            while p <= num_pages:
                p_end = min(num_pages, p + step - 1)
                idx += 1
                part_path = os.path.join(work_dir, f"part_{idx}.pdf")
                subprocess.run(
                    [
                        gs_bin,
                        "-dNOPAUSE",
                        "-dBATCH",
                        "-dSAFER",
                        "-dQUIET",
                        "-sDEVICE=pdfwrite",
                        f"-dFirstPage={p}",
                        f"-dLastPage={p_end}",
                        f"-sOutputFile={part_path}",
                        in_pdf,
                    ],
                    check=True,
                    timeout=60,
                )
                with open(part_path, "rb") as pf:
                    parts.append(base64.b64encode(pf.read()).decode("ascii"))
                p = p_end + 1
            return parts if len(parts) >= 2 else [payload_b64]
    except Exception:
        return [payload_b64]
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)
    return [payload_b64]


def get_conn() -> sqlite3.Connection:
    Path(DB_PATH).parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(DB_PATH, timeout=15, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA foreign_keys=ON;")
    return conn


def init_db() -> None:
    with _db_lock:
        conn = get_conn()
        try:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS users (
                    username TEXT PRIMARY KEY COLLATE NOCASE,
                    display_name TEXT NOT NULL,
                    pwd_salt TEXT NOT NULL,
                    pwd_hash TEXT NOT NULL,
                    ab_guid TEXT NOT NULL UNIQUE,
                    status INTEGER NOT NULL DEFAULT 1,
                    is_admin INTEGER NOT NULL DEFAULT 0,
                    created_at INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS tokens (
                    token TEXT PRIMARY KEY,
                    username TEXT NOT NULL,
                    device_id TEXT NOT NULL DEFAULT '',
                    device_uuid TEXT NOT NULL DEFAULT '',
                    created_at INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS devices (
                    device_id TEXT NOT NULL,
                    username TEXT NOT NULL,
                    os TEXT NOT NULL DEFAULT '',
                    device_name TEXT NOT NULL DEFAULT '',
                    os_username TEXT NOT NULL DEFAULT '',
                    last_seen INTEGER NOT NULL,
                    PRIMARY KEY (device_id, username)
                );

                CREATE TABLE IF NOT EXISTS ab_peers (
                    ab_guid TEXT NOT NULL,
                    peer_id TEXT NOT NULL,
                    username TEXT NOT NULL DEFAULT '',
                    hostname TEXT NOT NULL DEFAULT '',
                    alias TEXT NOT NULL DEFAULT '',
                    platform TEXT NOT NULL DEFAULT '',
                    tags_json TEXT NOT NULL DEFAULT '[]',
                    hash TEXT NOT NULL DEFAULT '',
                    force_always_relay INTEGER NOT NULL DEFAULT 0,
                    rdp_port TEXT NOT NULL DEFAULT '',
                    rdp_username TEXT NOT NULL DEFAULT '',
                    login_name TEXT NOT NULL DEFAULT '',
                    device_group_name TEXT NOT NULL DEFAULT '',
                    note TEXT NOT NULL DEFAULT '',
                    updated_at INTEGER NOT NULL,
                    PRIMARY KEY (ab_guid, peer_id)
                );

                CREATE TABLE IF NOT EXISTS ab_tags (
                    ab_guid TEXT NOT NULL,
                    name TEXT NOT NULL,
                    color INTEGER NOT NULL DEFAULT 4278212052,
                    PRIMARY KEY (ab_guid, name)
                );

                CREATE TABLE IF NOT EXISTS print_jobs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    username TEXT NOT NULL,
                    target_id TEXT NOT NULL,
                    source_id TEXT NOT NULL DEFAULT '',
                    source_name TEXT NOT NULL DEFAULT '',
                    file_name TEXT NOT NULL DEFAULT '',
                    format TEXT NOT NULL DEFAULT 'xps',
                    printer_name TEXT NOT NULL DEFAULT '',
                    options_json TEXT NOT NULL DEFAULT '{}',
                    status TEXT NOT NULL DEFAULT 'queued',
                    error_msg TEXT NOT NULL DEFAULT '',
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    data TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_print_jobs_target ON print_jobs (username, target_id, id);
                """
            )
            dev_cols = {
                r["name"]
                for r in conn.execute("PRAGMA table_info(devices)").fetchall()
            }
            for col_def in [
                ("printers_json", "TEXT NOT NULL DEFAULT '[]'"),
                ("default_printer", "TEXT NOT NULL DEFAULT ''"),
                ("print_ready", "INTEGER NOT NULL DEFAULT 1"),
                ("print_last_seen", "INTEGER NOT NULL DEFAULT 0"),
            ]:
                if col_def[0] not in dev_cols:
                    conn.execute(
                        f"ALTER TABLE devices ADD COLUMN {col_def[0]} {col_def[1]}"
                    )

            job_cols = {
                r["name"]
                for r in conn.execute("PRAGMA table_info(print_jobs)").fetchall()
            }
            for col_def in [
                ("file_name", "TEXT NOT NULL DEFAULT ''"),
                ("format", "TEXT NOT NULL DEFAULT 'xps'"),
                ("printer_name", "TEXT NOT NULL DEFAULT ''"),
                ("options_json", "TEXT NOT NULL DEFAULT '{}'"),
                ("status", "TEXT NOT NULL DEFAULT 'queued'"),
                ("error_msg", "TEXT NOT NULL DEFAULT ''"),
                ("updated_at", "INTEGER NOT NULL DEFAULT 0"),
                ("attempts", "INTEGER NOT NULL DEFAULT 0"),
            ]:
                if col_def[0] not in job_cols:
                    conn.execute(
                        f"ALTER TABLE print_jobs ADD COLUMN {col_def[0]} {col_def[1]}"
                    )

            conn.commit()
        finally:
            conn.close()


def hash_password(password: str, salt_hex: str) -> str:
    dk = hashlib.pbkdf2_hmac(
        "sha256",
        password.encode("utf-8"),
        bytes.fromhex(salt_hex),
        120_000,
    )
    return dk.hex()


def normalize_platform(os_str: str) -> str:
    low = (os_str or "").lower()
    if "windows" in low:
        return "Windows"
    if "macos" in low or "mac os" in low or "os x" in low:
        return "Mac OS"
    if "android" in low:
        return "Android"
    if "ios" in low or "iphone" in low or "ipad" in low:
        return "iOS"
    if "linux" in low or "ubuntu" in low or "debian" in low:
        return "Linux"
    return ""


def bind_device_on_auth(
    conn: sqlite3.Connection,
    username: str,
    ab_guid: str,
    device_id: str,
    device_info: dict,
) -> None:
    clean_id = (device_id or "").strip()
    if not clean_id:
        return
    os_raw = str(device_info.get("os") or device_info.get("type") or "")
    dev_name = str(device_info.get("device_name") or device_info.get("name") or "")
    os_user = str(device_info.get("username") or "")
    plat = normalize_platform(os_raw)
    now = int(time.time())

    # Skip binding mobile controller itself as a controlled desktop host if iOS
    if plat == "iOS":
        return

    conn.execute(
        """
        INSERT INTO devices (device_id, username, os, device_name, os_username, last_seen)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(device_id, username) DO UPDATE SET
            os = CASE WHEN excluded.os != '' THEN excluded.os ELSE devices.os END,
            device_name = CASE WHEN excluded.device_name != '' THEN excluded.device_name ELSE devices.device_name END,
            os_username = CASE WHEN excluded.os_username != '' THEN excluded.os_username ELSE devices.os_username END,
            last_seen = excluded.last_seen
        """,
        (clean_id, username, plat or os_raw or "Windows", dev_name, os_user, now),
    )

    # Automatically ensure this desktop computer appears in the user's personal cloud device list!
    conn.execute(
        """
        INSERT INTO ab_peers (ab_guid, peer_id, username, hostname, alias, platform, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(ab_guid, peer_id) DO UPDATE SET
            username = CASE WHEN excluded.username != '' THEN excluded.username ELSE ab_peers.username END,
            hostname = CASE WHEN excluded.hostname != '' THEN excluded.hostname ELSE ab_peers.hostname END,
            platform = CASE WHEN excluded.platform != '' THEN excluded.platform ELSE ab_peers.platform END,
            updated_at = excluded.updated_at
        """,
        (
            ab_guid,
            clean_id,
            os_user,
            dev_name,
            dev_name if dev_name else f"电脑 {clean_id}",
            plat or "Windows",
            now,
        ),
    )


def row_to_ab_peer(row: sqlite3.Row) -> dict:
    try:
        tags = json.loads(row["tags_json"] or "[]")
    except Exception:
        tags = []
    return {
        "id": row["peer_id"],
        "username": row["username"],
        "hostname": row["hostname"],
        "alias": row["alias"],
        "platform": row["platform"],
        "tags": tags,
        "hash": row["hash"],
        "forceAlwaysRelay": bool(row["force_always_relay"]),
        "rdpPort": row["rdp_port"],
        "rdpUsername": row["rdp_username"],
        "loginName": row["login_name"],
        "device_group_name": row["device_group_name"],
        "note": row["note"],
    }


class ApiHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:
        pass

    def _send_empty(self, status: int = 200) -> None:
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", "0")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
        self.end_headers()

    def _send_json(self, status: int, payload) -> None:
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        accept_enc = (self.headers.get("Accept-Encoding") or "").lower()
        use_gzip = len(raw) >= 1024 and "gzip" in accept_enc
        if use_gzip:
            raw = gzip.compress(raw, compresslevel=6)
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        if use_gzip:
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self):
        length = int(self.headers.get("Content-Length") or "0")
        if length <= 0:
            return {}
        raw = self.rfile.read(length).decode("utf-8", errors="replace").strip()
        if not raw:
            return {}
        try:
            return json.loads(raw)
        except Exception:
            return {}

    def _auth_user(self, conn: sqlite3.Connection) -> sqlite3.Row | None:
        auth = self.headers.get("Authorization") or ""
        if not auth.startswith("Bearer "):
            return None
        token = auth[7:].strip()
        if not token:
            return None
        row = conn.execute(
            """
            SELECT u.* FROM tokens t
            JOIN users u ON u.username = t.username
            WHERE t.token = ? AND u.status = 1
            """,
            (token,),
        ).fetchone()
        return row

    def do_OPTIONS(self) -> None:
        self._send_empty(200)

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/")
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/api/health":
            self._send_json(
                200,
                {
                    "ok": True,
                    "service": "xwrz-api",
                    "print_v2": True,
                    "xps_transcode": bool(shutil.which("gs")),
                },
            )
            return

        if path == "/api/login-options":
            self._send_json(200, [])
            return

        pending_poll_job = None
        with _db_lock:
            conn = get_conn()
            try:
                user = self._auth_user(conn)
                if not user:
                    self._send_json(401, {"error": "登录已过期，请重新登录"})
                    return

                uname = user["username"]
                ab_guid = user["ab_guid"]

                if path == "/api/ab":
                    peers = [
                        row_to_ab_peer(r)
                        for r in conn.execute(
                            "SELECT * FROM ab_peers WHERE ab_guid = ? ORDER BY updated_at DESC",
                            (ab_guid,),
                        ).fetchall()
                    ]
                    tags_rows = conn.execute(
                        "SELECT name, color FROM ab_tags WHERE ab_guid = ?", (ab_guid,)
                    ).fetchall()
                    tags = [r["name"] for r in tags_rows]
                    tag_colors = {r["name"]: r["color"] for r in tags_rows}
                    data_str = json.dumps(
                        {"peers": peers, "tags": tags, "tag_colors": json.dumps(tag_colors)},
                        ensure_ascii=False,
                    )
                    self._send_json(200, {"data": data_str, "licensed_devices": 999})
                    return

                if path == "/api/device-group/accessible":
                    self._send_json(200, {"total": 1, "data": [{"name": "我的设备"}]})
                    return

                if path == "/api/users":
                    self._send_json(
                        200,
                        {
                            "total": 1,
                            "data": [
                                {
                                    "name": uname,
                                    "display_name": user["display_name"],
                                    "status": 1,
                                    "is_admin": bool(user["is_admin"]),
                                }
                            ],
                        },
                    )
                    return

                if path == "/api/peers":
                    rows = conn.execute(
                        "SELECT * FROM devices WHERE username = ? ORDER BY last_seen DESC",
                        (uname,),
                    ).fetchall()
                    data = [
                        {
                            "id": r["device_id"],
                            "status": 1,
                            "user": uname,
                            "user_name": uname,
                            "device_group_name": "我的设备",
                            "note": "",
                            "info": {
                                "os": r["os"] or "Windows",
                                "device_name": r["device_name"] or f"设备 {r['device_id']}",
                                "username": r["os_username"] or "",
                            },
                        }
                        for r in rows
                    ]
                    self._send_json(200, {"total": len(data), "data": data})
                    return

                if path == "/api/xwrz/print/targets":
                    now = int(time.time())
                    ab_aliases = {
                        r["peer_id"]: (r["alias"] or r["hostname"] or "")
                        for r in conn.execute(
                            "SELECT peer_id, alias, hostname FROM ab_peers WHERE ab_guid = ?",
                            (ab_guid,),
                        ).fetchall()
                    }
                    rows = conn.execute(
                        "SELECT * FROM devices WHERE username = ? ORDER BY last_seen DESC",
                        (uname,),
                    ).fetchall()
                    targets = []
                    for r in rows:
                        os_val = r["os"] or "Windows"
                        if os_val in ("iOS", "Android"):
                            continue
                        did = r["device_id"]
                        p_last = int(r["print_last_seen"] or 0)
                        d_last = int(r["last_seen"] or 0)
                        best_last = max(d_last, p_last)
                        p_ready = bool(r["print_ready"])
                        try:
                            printers = json.loads(r["printers_json"] or "[]")
                            if not isinstance(printers, list):
                                printers = []
                        except Exception:
                            printers = []
                        def_prn = r["default_printer"] or (printers[0] if printers else "")
                        disp = (
                            ab_aliases.get(did)
                            or r["device_name"]
                            or f"电脑 {did}"
                        )
                        targets.append(
                            {
                                "id": did,
                                "name": disp,
                                "hostname": r["device_name"] or disp,
                                "os": os_val,
                                "online": (now - best_last) <= 20,
                                "print_online": p_ready and ((now - (p_last or d_last)) <= 20),
                                "supports_pdf": bool(printers) or p_last > 0,
                                "last_seen": best_last,
                                "printers": printers,
                                "default_printer": def_prn,
                            }
                        )
                    targets.sort(
                        key=lambda x: (
                            1 if (x["print_online"] and x["printers"]) else 0,
                            1 if x["printers"] else 0,
                            1 if x["print_online"] else 0,
                            1 if x["online"] else 0,
                            x["last_seen"],
                        ),
                        reverse=True,
                    )
                    self._send_json(200, {"targets": targets})
                    return

                if path == "/api/xwrz/print/jobs":
                    dev_names = {
                        r["device_id"]: (r["device_name"] or f"电脑 {r['device_id']}")
                        for r in conn.execute(
                            "SELECT device_id, device_name FROM devices WHERE username = ?",
                            (uname,),
                        ).fetchall()
                    }
                    jid = (qs.get("job_id") or [""])[0].strip()
                    if jid.isdigit():
                        jrows = conn.execute(
                            """
                            SELECT id, target_id, source_id, source_name, file_name, format,
                                   printer_name, options_json, status, error_msg, created_at, updated_at
                            FROM print_jobs
                            WHERE username = ? AND id = ?
                            """,
                            (uname, int(jid)),
                        ).fetchall()
                    else:
                        jrows = conn.execute(
                            """
                            SELECT id, target_id, source_id, source_name, file_name, format,
                                   printer_name, options_json, status, error_msg, created_at, updated_at
                            FROM print_jobs
                            WHERE username = ?
                            ORDER BY id DESC
                            LIMIT 30
                            """,
                            (uname,),
                        ).fetchall()
                    jobs_out = []
                    for jr in jrows:
                        try:
                            opts = json.loads(jr["options_json"] or "{}")
                        except Exception:
                            opts = {}
                        tid = jr["target_id"]
                        jobs_out.append(
                            {
                                "id": jr["id"],
                                "target_id": tid,
                                "target_name": dev_names.get(tid, f"电脑 {tid}"),
                                "source_id": jr["source_id"],
                                "source_name": jr["source_name"],
                                "file_name": jr["file_name"] or "打印文档",
                                "format": jr["format"] or "xps",
                                "printer_name": jr["printer_name"] or "",
                                "options": opts,
                                "status": jr["status"] or "queued",
                                "error_msg": jr["error_msg"] or "",
                                "created_at": jr["created_at"],
                                "updated_at": jr["updated_at"] or jr["created_at"],
                            }
                        )
                    self._send_json(200, {"jobs": jobs_out})
                    return

                self._send_json(404, {"error": "Not found"})
            finally:
                conn.close()

    def do_POST(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/")
        qs = urllib.parse.parse_qs(parsed.query)
        body = self._read_json()

        if path == "/api/heartbeat":
            dev_id = str((body or {}).get("id") or "").strip()
            if dev_id:
                with _db_lock:
                    conn = get_conn()
                    try:
                        conn.execute(
                            "UPDATE devices SET last_seen = ? WHERE device_id = ?",
                            (int(time.time()), dev_id),
                        )
                        conn.commit()
                    finally:
                        conn.close()
            self._send_json(200, {"modified_at": int(time.time())})
            return

        if path.startswith("/api/audit"):
            self._send_empty(200)
            return

        if path == "/api/register":
            uname = str((body or {}).get("username") or "").strip()
            pwd = str((body or {}).get("password") or "")
            dev_id = str((body or {}).get("id") or "").strip()
            dev_uuid = str((body or {}).get("uuid") or "").strip()
            dev_info = (body or {}).get("deviceInfo") or {}
            if len(uname) < 2:
                self._send_json(400, {"error": "账号名称至少需要 2 个字符"})
                return
            if len(pwd) < 4:
                self._send_json(400, {"error": "密码长度至少需要 4 位"})
                return

            with _db_lock:
                conn = get_conn()
                try:
                    exists = conn.execute(
                        "SELECT username FROM users WHERE username = ?", (uname,)
                    ).fetchone()
                    if exists:
                        self._send_json(400, {"error": "该账号已注册，请直接切换至「登录」"})
                        return

                    salt = secrets.token_hex(16)
                    phash = hash_password(pwd, salt)
                    ab_guid = secrets.token_hex(16)
                    now = int(time.time())
                    conn.execute(
                        """
                        INSERT INTO users (username, display_name, pwd_salt, pwd_hash, ab_guid, status, is_admin, created_at)
                        VALUES (?, ?, ?, ?, ?, 1, 0, ?)
                        """,
                        (uname, uname, salt, phash, ab_guid, now),
                    )
                    token = secrets.token_urlsafe(32)
                    conn.execute(
                        "INSERT INTO tokens (token, username, device_id, device_uuid, created_at) VALUES (?, ?, ?, ?, ?)",
                        (token, uname, dev_id, dev_uuid, now),
                    )
                    if isinstance(dev_info, dict):
                        bind_device_on_auth(conn, uname, ab_guid, dev_id, dev_info)
                    conn.commit()
                    self._send_json(
                        200,
                        {
                            "access_token": token,
                            "type": "access_token",
                            "user": {
                                "name": uname,
                                "display_name": uname,
                                "status": 1,
                                "is_admin": False,
                            },
                        },
                    )
                finally:
                    conn.close()
            return

        if path == "/api/login":
            uname = str((body or {}).get("username") or "").strip()
            pwd = str((body or {}).get("password") or "")
            dev_id = str((body or {}).get("id") or "").strip()
            dev_uuid = str((body or {}).get("uuid") or "").strip()
            dev_info = (body or {}).get("deviceInfo") or {}
            if not uname or not pwd:
                self._send_json(400, {"error": "请输入账号和密码"})
                return

            with _db_lock:
                conn = get_conn()
                try:
                    user = conn.execute(
                        "SELECT * FROM users WHERE username = ?", (uname,)
                    ).fetchone()
                    if not user:
                        self._send_json(
                            400, {"error": "该账号尚未注册，请先点击上方「注册账号」创建"}
                        )
                        return

                    expected = user["pwd_hash"]
                    actual = hash_password(pwd, user["pwd_salt"])
                    if not hmac.compare_digest(expected, actual):
                        self._send_json(400, {"error": "密码错误，请重新输入"})
                        return

                    canonical_name = user["username"]
                    ab_guid = user["ab_guid"]
                    now = int(time.time())
                    token = secrets.token_urlsafe(32)
                    conn.execute(
                        "INSERT INTO tokens (token, username, device_id, device_uuid, created_at) VALUES (?, ?, ?, ?, ?)",
                        (token, canonical_name, dev_id, dev_uuid, now),
                    )
                    if isinstance(dev_info, dict):
                        bind_device_on_auth(conn, canonical_name, ab_guid, dev_id, dev_info)
                    conn.commit()
                    self._send_json(
                        200,
                        {
                            "access_token": token,
                            "type": "access_token",
                            "user": {
                                "name": canonical_name,
                                "display_name": user["display_name"],
                                "status": 1,
                                "is_admin": bool(user["is_admin"]),
                            },
                        },
                    )
                finally:
                    conn.close()
            return

        pending_poll_job = None
        with _db_lock:
            conn = get_conn()
            try:
                if path == "/api/logout":
                    auth = self.headers.get("Authorization") or ""
                    if auth.startswith("Bearer "):
                        conn.execute("DELETE FROM tokens WHERE token = ?", (auth[7:].strip(),))
                        conn.commit()
                    self._send_json(200, {"data": "ok"})
                    return

                user = self._auth_user(conn)
                if not user:
                    self._send_json(401, {"error": "登录已过期，请重新登录"})
                    return

                uname = user["username"]
                ab_guid = user["ab_guid"]

                if path == "/api/currentUser":
                    dev_id = str((body or {}).get("id") or "").strip()
                    if dev_id:
                        conn.execute(
                            "UPDATE devices SET last_seen = ? WHERE device_id = ? AND username = ?",
                            (int(time.time()), dev_id, uname),
                        )
                        conn.commit()
                    self._send_json(
                        200,
                        {
                            "name": uname,
                            "display_name": user["display_name"],
                            "status": 1,
                            "is_admin": bool(user["is_admin"]),
                        },
                    )
                    return

                if path == "/api/xwrz/print/submit":
                    target_id = str((body or {}).get("target_id") or "").replace(" ", "").strip()
                    data = str((body or {}).get("data") or "")
                    if not target_id or not data:
                        self._send_json(400, {"error": "缺少目标设备或打印数据"})
                        return
                    if len(data) > 80 * 1024 * 1024:
                        self._send_json(413, {"error": "打印文件太大（上限 60MB）"})
                        return
                    owned = conn.execute(
                        "SELECT 1 FROM devices WHERE device_id = ? AND username = ?",
                        (target_id, uname),
                    ).fetchone()
                    if not owned:
                        self._send_json(404, {"error": "目标电脑未登录同一个星网账号"})
                        return
                    fmt = str((body or {}).get("format") or "xps").lower().strip()
                    if fmt not in ("xps", "pdf"):
                        fmt = "pdf"
                    file_name = str((body or {}).get("file_name") or "").strip()[:180]
                    printer_name = str((body or {}).get("printer_name") or "").strip()[:180]
                    raw_opts = (body or {}).get("options")
                    opts_json = (
                        json.dumps(raw_opts, ensure_ascii=False)
                        if isinstance(raw_opts, dict)
                        else "{}"
                    )
                    now = int(time.time())
                    conn.execute(
                        "DELETE FROM print_jobs WHERE (status IN ('done', 'error') AND created_at < ?) OR created_at < ?",
                        (now - 7 * 86400, now - 86400),
                    )
                    cur = conn.execute(
                        """
                        INSERT INTO print_jobs (
                            username, target_id, source_id, source_name, file_name,
                            format, printer_name, options_json, status, error_msg,
                            created_at, updated_at, data
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'queued', '', ?, ?, ?)
                        """,
                        (
                            uname,
                            target_id,
                            str((body or {}).get("source_id") or ""),
                            str((body or {}).get("source_name") or "")[:64],
                            file_name,
                            fmt,
                            printer_name,
                            opts_json,
                            now,
                            now,
                            data,
                        ),
                    )
                    conn.commit()
                    self._send_json(200, {"job_id": cur.lastrowid, "status": "queued"})
                    return

                if path == "/api/xwrz/print/poll":
                    my_id = str((body or {}).get("id") or "").replace(" ", "").strip()
                    if not my_id:
                        self._send_json(400, {"error": "缺少设备 ID"})
                        return
                    now = int(time.time())
                    supports_pdf = bool((body or {}).get("supports_pdf"))
                    native_pdf_v2 = bool((body or {}).get("native_pdf_v2"))
                    long_timeout = bool((body or {}).get("long_timeout"))
                    printers_in = (body or {}).get("printers")
                    def_prn_in = (body or {}).get("default_printer")
                    hostname_in = str((body or {}).get("hostname") or "").strip()[:64]

                    existing_dev = conn.execute(
                        "SELECT device_id FROM devices WHERE device_id = ? AND username = ?",
                        (my_id, uname),
                    ).fetchone()
                    if not existing_dev:
                        conn.execute(
                            """
                            INSERT INTO devices (device_id, username, os, device_name, os_username, last_seen, print_last_seen, print_ready)
                            VALUES (?, ?, 'Windows', ?, '', ?, ?, 1)
                            """,
                            (my_id, uname, hostname_in or f"电脑 {my_id}", now, now),
                        )
                    if isinstance(printers_in, list):
                        clean_prns = [
                            str(p).strip()
                            for p in printers_in
                            if str(p).strip()
                        ][:64]
                        def_prn_val = (
                            str(def_prn_in).strip()
                            if def_prn_in is not None
                            else (clean_prns[0] if clean_prns else "")
                        )
                        conn.execute(
                            """
                            UPDATE devices
                            SET last_seen = ?,
                                print_last_seen = ?,
                                print_ready = 1,
                                printers_json = ?,
                                default_printer = ?,
                                device_name = CASE WHEN device_name = '' AND ? != '' THEN ? ELSE device_name END
                            WHERE device_id = ? AND username = ?
                            """,
                            (
                                now,
                                now,
                                json.dumps(clean_prns, ensure_ascii=False),
                                def_prn_val,
                                hostname_in,
                                hostname_in,
                                my_id,
                                uname,
                            ),
                        )
                    else:
                        conn.execute(
                            "UPDATE devices SET last_seen = ?, print_last_seen = ? WHERE device_id = ? AND username = ?",
                            (now, now, my_id, uname),
                        )

                    # Recover any stale 'printing' jobs that timed out mid-download before ACK
                    stale_rows = conn.execute(
                        """
                        SELECT id, attempts, length(data) AS data_len
                        FROM print_jobs
                        WHERE username = ? AND target_id = ? AND status = 'printing' AND updated_at < ?
                        """,
                        (uname, my_id, now - 60),
                    ).fetchall()
                    for sr in stale_rows:
                        if (sr["data_len"] or 0) == 0:
                            conn.execute(
                                "UPDATE print_jobs SET status = 'error', error_msg = '旧任务传输超时中断（服务端已升级 Gzip 加速与自动分片，请重新发送一次打印）', updated_at = ? WHERE id = ?",
                                (now, sr["id"]),
                            )
                        elif (sr["attempts"] or 0) < 2:
                            conn.execute(
                                "UPDATE print_jobs SET status = 'queued', updated_at = ? WHERE id = ?",
                                (now, sr["id"]),
                            )
                        else:
                            conn.execute(
                                "UPDATE print_jobs SET status = 'error', error_msg = '目标电脑接收打印数据超时未响应', data = '', updated_at = ? WHERE id = ?",
                                (now, sr["id"]),
                            )

                    can_server_xps = bool(shutil.which("gs"))
                    if supports_pdf or can_server_xps:
                        row = conn.execute(
                            """
                            SELECT * FROM print_jobs
                            WHERE username = ? AND target_id = ? AND status = 'queued'
                            ORDER BY id LIMIT 1
                            """,
                            (uname, my_id),
                        ).fetchone()
                    else:
                        row = conn.execute(
                            """
                            SELECT * FROM print_jobs
                            WHERE username = ? AND target_id = ? AND status = 'queued' AND format = 'xps'
                            ORDER BY id LIMIT 1
                            """,
                            (uname, my_id),
                        ).fetchone()

                    if not row:
                        conn.commit()
                        self._send_json(200, {"job": None})
                        return

                    job_dict = dict(row)
                    attempts_now = int(job_dict.get("attempts") or 0) + 1
                    # Keep `data` intact in DB until `/api/xwrz/print/ack` confirms completion!
                    conn.execute(
                        "UPDATE print_jobs SET status = 'printing', attempts = ?, updated_at = ? WHERE id = ?",
                        (attempts_now, now, job_dict["id"]),
                    )
                    conn.commit()
                    pending_poll_job = (
                        uname,
                        my_id,
                        job_dict,
                        attempts_now,
                        supports_pdf,
                        native_pdf_v2,
                        long_timeout,
                        can_server_xps,
                    )

                if pending_poll_job is None:
                    if path == "/api/xwrz/print/ack":
                        jid = (body or {}).get("job_id")
                        st = str((body or {}).get("status") or "done").lower().strip()
                        if st not in ("done", "error"):
                            st = "done"
                        err_msg = str((body or {}).get("error") or "").strip()[:300]
                        now = int(time.time())
                        if jid is not None:
                            conn.execute(
                                """
                                UPDATE print_jobs
                                SET status = ?, error_msg = ?, data = '', updated_at = ?
                                WHERE id = ? AND username = ?
                                """,
                                (st, err_msg, now, int(jid), uname),
                            )
                            conn.commit()
                        self._send_json(200, {"ok": True})
                        return

                    if path == "/api/ab/settings":
                        self._send_json(200, {"max_peer_one_ab": 1000})
                        return

                    if path == "/api/ab/personal":
                        self._send_json(200, {"guid": ab_guid, "rule": 3})
                        return

                    if path == "/api/ab/shared/profiles":
                        self._send_json(200, {"total": 0, "data": []})
                        return

                    if path == "/api/ab/peers":
                        target_guid = (qs.get("ab") or [ab_guid])[0]
                        if target_guid != ab_guid:
                            self._send_json(403, {"error": "Forbidden"})
                            return
                        rows = conn.execute(
                            "SELECT * FROM ab_peers WHERE ab_guid = ? ORDER BY updated_at DESC",
                            (ab_guid,),
                        ).fetchall()
                        data = [row_to_ab_peer(r) for r in rows]
                        self._send_json(200, {"total": len(data), "data": data})
                        return

                    if path.startswith("/api/ab/tags/"):
                        rows = conn.execute(
                            "SELECT name, color FROM ab_tags WHERE ab_guid = ?", (ab_guid,)
                        ).fetchall()
                        self._send_json(
                            200, [{"name": r["name"], "color": r["color"]} for r in rows]
                        )
                        return

                    if path.startswith("/api/ab/peer/add/"):
                        p = body if isinstance(body, dict) else {}
                        pid = str(p.get("id") or "").strip()
                        if not pid:
                            self._send_json(400, {"error": "缺少设备 ID"})
                            return
                        tags_json = json.dumps(p.get("tags") or [], ensure_ascii=False)
                        conn.execute(
                            """
                            INSERT INTO ab_peers (
                                ab_guid, peer_id, username, hostname, alias, platform,
                                tags_json, hash, force_always_relay, rdp_port, rdp_username,
                                login_name, device_group_name, note, updated_at
                            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            ON CONFLICT(ab_guid, peer_id) DO UPDATE SET
                                username = excluded.username,
                                hostname = excluded.hostname,
                                alias = excluded.alias,
                                platform = excluded.platform,
                                tags_json = excluded.tags_json,
                                hash = CASE WHEN excluded.hash != '' THEN excluded.hash ELSE ab_peers.hash END,
                                note = excluded.note,
                                updated_at = excluded.updated_at
                            """,
                            (
                                ab_guid,
                                pid,
                                str(p.get("username") or ""),
                                str(p.get("hostname") or ""),
                                str(p.get("alias") or ""),
                                str(p.get("platform") or ""),
                                tags_json,
                                str(p.get("hash") or ""),
                                1 if p.get("forceAlwaysRelay") else 0,
                                str(p.get("rdpPort") or ""),
                                str(p.get("rdpUsername") or ""),
                                str(p.get("loginName") or ""),
                                str(p.get("device_group_name") or ""),
                                str(p.get("note") or ""),
                                int(time.time()),
                            ),
                        )
                        conn.commit()
                        self._send_empty(200)
                        return

                    if path.startswith("/api/ab/tag/add/"):
                        p = body if isinstance(body, dict) else {}
                        tname = str(p.get("name") or "").strip()
                        tcolor = int(p.get("color") or 4278212052)
                        if tname:
                            conn.execute(
                                "INSERT OR REPLACE INTO ab_tags (ab_guid, name, color) VALUES (?, ?, ?)",
                                (ab_guid, tname, tcolor),
                            )
                            conn.commit()
                        self._send_empty(200)
                        return

                    self._send_empty(200)
            finally:
                conn.close()

        if pending_poll_job is not None:
            (
                uname,
                my_id,
                job_dict,
                attempts_now,
                supports_pdf,
                native_pdf_v2,
                long_timeout,
                can_server_xps,
            ) = pending_poll_job
            jid = job_dict["id"]
            try:
                opts_obj = json.loads(job_dict.get("options_json") or "{}")
            except Exception:
                opts_obj = {}

            payload_data = job_dict["data"]
            out_format = job_dict.get("format") or "xps"
            file_name_out = job_dict.get("file_name") or ""

            def _persist_split_parts(parts_list: list[str], part_fmt: str) -> str:
                base_title = file_name_out or "打印文档"
                now_ts = int(time.time())
                with _db_lock:
                    c2 = get_conn()
                    try:
                        c2.execute(
                            "UPDATE print_jobs SET file_name = ?, format = ?, data = ?, updated_at = ? WHERE id = ?",
                            (
                                f"{base_title} (1/{len(parts_list)})"[:180],
                                part_fmt,
                                parts_list[0],
                                now_ts,
                                jid,
                            ),
                        )
                        for idx_p, part_b64 in enumerate(parts_list[1:], start=2):
                            c2.execute(
                                """
                                INSERT INTO print_jobs (
                                    username, target_id, source_id, source_name, file_name,
                                    format, printer_name, options_json, status, error_msg,
                                    created_at, updated_at, attempts, data
                                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'queued', '', ?, ?, 0, ?)
                                """,
                                (
                                    uname,
                                    my_id,
                                    job_dict.get("source_id") or "",
                                    job_dict.get("source_name") or "",
                                    f"{base_title} ({idx_p}/{len(parts_list)})"[:180],
                                    part_fmt,
                                    job_dict.get("printer_name") or "",
                                    job_dict.get("options_json") or "{}",
                                    now_ts,
                                    now_ts,
                                    part_b64,
                                ),
                            )
                        c2.commit()
                    finally:
                        c2.close()
                return parts_list[0]

            # 1) If legacy 12s client polls a large multi-page PDF, split PDF first so each chunk transcodes & downloads fast
            if not long_timeout and out_format == "pdf":
                pdf_parts = split_oversized_job_for_legacy_client(payload_data, "pdf")
                if len(pdf_parts) >= 2:
                    payload_data = _persist_split_parts(pdf_parts, "pdf")
                    file_name_out = f"{file_name_out or '打印文档'} (1/{len(pdf_parts)})"[:180]

            # 2) Any client without in-process C++ PDF printing (`native_pdf_v2`) receives native Windows XPS
            if not native_pdf_v2 and out_format == "pdf" and can_server_xps:
                try:
                    payload_data = transcode_pdf_b64_to_xps_b64(payload_data, opts_obj)
                    out_format = "xps"
                except Exception as exc:
                    if not supports_pdf:
                        with _db_lock:
                            c2 = get_conn()
                            try:
                                c2.execute(
                                    "UPDATE print_jobs SET status = 'error', error_msg = ?, data = '', updated_at = ? WHERE id = ?",
                                    (f"云端兼容转码失败: {exc}"[:300], int(time.time()), jid),
                                )
                                c2.commit()
                            finally:
                                c2.close()
                        self._send_json(200, {"job": None})
                        return

            # 3) If legacy 12s client polls a large multi-page XPS (e.g. 24-page WPS XPS), split XPS into sequential <1.4 MB batches
            if not long_timeout and out_format == "xps":
                xps_parts = split_oversized_job_for_legacy_client(payload_data, "xps")
                if len(xps_parts) >= 2:
                    payload_data = _persist_split_parts(xps_parts, "xps")
                    file_name_out = f"{file_name_out or '打印文档'} (1/{len(xps_parts)})"[:180]

            try:
                self._send_json(
                    200,
                    {
                        "job": {
                            "id": jid,
                            "source_id": job_dict.get("source_id") or "",
                            "source_name": job_dict.get("source_name") or "",
                            "file_name": file_name_out,
                            "format": out_format,
                            "printer_name": job_dict.get("printer_name") or "",
                            "options": opts_obj,
                            "created_at": job_dict.get("created_at") or int(time.time()),
                            "data": payload_data,
                        }
                    },
                )
            except (BrokenPipeError, ConnectionResetError, TimeoutError, OSError):
                with _db_lock:
                    c2 = get_conn()
                    try:
                        if attempts_now < 2:
                            c2.execute(
                                "UPDATE print_jobs SET status = 'queued', updated_at = ? WHERE id = ? AND status = 'printing'",
                                (int(time.time()), jid),
                            )
                        else:
                            c2.execute(
                                "UPDATE print_jobs SET status = 'error', error_msg = '目标电脑下载大文件超时中断', data = '', updated_at = ? WHERE id = ? AND status = 'printing'",
                                (int(time.time()), jid),
                            )
                        c2.commit()
                    finally:
                        c2.close()
                return

            if not supports_pdf:
                with _db_lock:
                    c2 = get_conn()
                    try:
                        c2.execute(
                            "UPDATE print_jobs SET status = 'done', data = '', updated_at = ? WHERE id = ?",
                            (int(time.time()), jid),
                        )
                        c2.commit()
                    finally:
                        c2.close()
            return

    def do_PUT(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/")
        body = self._read_json()

        with _db_lock:
            conn = get_conn()
            try:
                user = self._auth_user(conn)
                if not user:
                    self._send_json(401, {"error": "登录已过期，请重新登录"})
                    return
                ab_guid = user["ab_guid"]

                if path.startswith("/api/ab/peer/update/"):
                    p = body if isinstance(body, dict) else {}
                    pid = str(p.get("id") or "").strip()
                    if not pid:
                        self._send_json(400, {"error": "缺少设备 ID"})
                        return
                    existing = conn.execute(
                        "SELECT * FROM ab_peers WHERE ab_guid = ? AND peer_id = ?",
                        (ab_guid, pid),
                    ).fetchone()
                    now = int(time.time())
                    if not existing:
                        conn.execute(
                            "INSERT INTO ab_peers (ab_guid, peer_id, updated_at) VALUES (?, ?, ?)",
                            (ab_guid, pid, now),
                        )
                    fields = []
                    vals = []
                    mapping = {
                        "username": "username",
                        "hostname": "hostname",
                        "alias": "alias",
                        "platform": "platform",
                        "hash": "hash",
                        "rdpPort": "rdp_port",
                        "rdpUsername": "rdp_username",
                        "loginName": "login_name",
                        "note": "note",
                    }
                    for js_k, col_k in mapping.items():
                        if js_k in p and p[js_k] is not None:
                            fields.append(f"{col_k} = ?")
                            vals.append(str(p[js_k]))
                    if "tags" in p and isinstance(p["tags"], list):
                        fields.append("tags_json = ?")
                        vals.append(json.dumps(p["tags"], ensure_ascii=False))
                    if "forceAlwaysRelay" in p:
                        fields.append("force_always_relay = ?")
                        vals.append(1 if p["forceAlwaysRelay"] else 0)
                    fields.append("updated_at = ?")
                    vals.append(now)
                    vals.extend([ab_guid, pid])
                    conn.execute(
                        f"UPDATE ab_peers SET {', '.join(fields)} WHERE ab_guid = ? AND peer_id = ?",
                        vals,
                    )
                    conn.commit()
                    self._send_empty(200)
                    return

                if path.startswith("/api/ab/tag/rename/"):
                    old_n = str((body or {}).get("old") or "").strip()
                    new_n = str((body or {}).get("new") or "").strip()
                    if old_n and new_n:
                        conn.execute(
                            "UPDATE ab_tags SET name = ? WHERE ab_guid = ? AND name = ?",
                            (new_n, ab_guid, old_n),
                        )
                        conn.commit()
                    self._send_empty(200)
                    return

                if path.startswith("/api/ab/tag/update/"):
                    tname = str((body or {}).get("name") or "").strip()
                    tcolor = int((body or {}).get("color") or 4278212052)
                    if tname:
                        conn.execute(
                            "UPDATE ab_tags SET color = ? WHERE ab_guid = ? AND name = ?",
                            (tcolor, ab_guid, tname),
                        )
                        conn.commit()
                    self._send_empty(200)
                    return

                self._send_empty(200)
            finally:
                conn.close()

    def do_DELETE(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/")
        body = self._read_json()

        with _db_lock:
            conn = get_conn()
            try:
                user = self._auth_user(conn)
                if not user:
                    self._send_json(401, {"error": "登录已过期，请重新登录"})
                    return
                ab_guid = user["ab_guid"]

                if path.startswith("/api/ab/peer/"):
                    ids = body if isinstance(body, list) else []
                    for pid in ids:
                        conn.execute(
                            "DELETE FROM ab_peers WHERE ab_guid = ? AND peer_id = ?",
                            (ab_guid, str(pid)),
                        )
                    conn.commit()
                    self._send_empty(200)
                    return

                if path.startswith("/api/ab/tag/"):
                    names = body if isinstance(body, list) else []
                    for n in names:
                        conn.execute(
                            "DELETE FROM ab_tags WHERE ab_guid = ? AND name = ?",
                            (ab_guid, str(n)),
                        )
                    conn.commit()
                    self._send_empty(200)
                    return

                self._send_empty(200)
            finally:
                conn.close()


def main() -> None:
    init_db()
    server = ThreadingHTTPServer((BIND_HOST, BIND_PORT), ApiHandler)
    print(f"[xwrz-api] Listening on http://{BIND_HOST}:{BIND_PORT} (db={DB_PATH})", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
