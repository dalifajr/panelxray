#!/bin/bash
# PanelXray License Verification & Encrypted Release Helper (Opsi P2)
# Installed at: /usr/local/lib/panelxray/license.sh

PANELXRAY_LICENSE_DIR="${PANELXRAY_LICENSE_DIR:-/etc/panelxray}"
PANELXRAY_ENV_FILE="${PANELXRAY_LICENSE_DIR}/license.env"
PANELXRAY_PUB_FILE="${PANELXRAY_LICENSE_DIR}/license_pub.pem"
PANELXRAY_LEASE_B64="${PANELXRAY_LICENSE_DIR}/lease.b64"
PANELXRAY_LEASE_SIG="${PANELXRAY_LICENSE_DIR}/lease.sig"
PANELXRAY_MANIFEST_B64="${PANELXRAY_LICENSE_DIR}/manifest.b64"
PANELXRAY_MANIFEST_SIG="${PANELXRAY_LICENSE_DIR}/manifest.sig"
PANELXRAY_REVOKED_FLAG="${PANELXRAY_LICENSE_DIR}/lease.revoked"
PANELXRAY_HARDLOCK_FLAG="${PANELXRAY_LICENSE_DIR}/.hard_locked"
PANELXRAY_BUILD_META="${PANELXRAY_LICENSE_DIR}/build.meta"
PANELXRAY_PUSH_SECRET_FILE="${PANELXRAY_LICENSE_DIR}/push.secret"
PANELXRAY_AGENT_SCRIPT="/usr/local/lib/panelxray/panelxray-sync-agent.py"
PANELXRAY_DEFAULT_API_BASE="${PANELXRAY_DEFAULT_API_BASE:-https://belajaridn.id}"

panelxray_sha256_file() {
  local f="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$f" | awk '{print tolower($1)}'
  else
    openssl dgst -sha256 "$f" | awk '{print tolower($NF)}'
  fi
}

panelxray_machine_id() {
  local mid="" dmi="" raw=""
  if [[ -r /etc/machine-id ]]; then
    mid="$(tr -d ' \t\r\n' < /etc/machine-id 2>/dev/null || true)"
  fi
  if [[ -r /sys/class/dmi/id/product_uuid ]]; then
    dmi="$(tr -d ' \t\r\n' < /sys/class/dmi/id/product_uuid 2>/dev/null || true)"
  fi
  raw="${mid}:${dmi}"
  if [[ "$raw" == ":" ]]; then
    raw="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo unknown-vps)"
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$raw" | sha256sum | awk '{print tolower($1)}'
  else
    printf '%s' "$raw" | openssl dgst -sha256 | awk '{print tolower($NF)}'
  fi
}

panelxray_load_env() {
  if [[ -r "$PANELXRAY_ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$PANELXRAY_ENV_FILE"
  fi
  PANELXRAY_API_BASE="${PANELXRAY_API_BASE:-$PANELXRAY_DEFAULT_API_BASE}"
  PANELXRAY_API_BASE="${PANELXRAY_API_BASE%/}"
  PANELXRAY_LICENSE_KEY="${PANELXRAY_LICENSE_KEY:-}"
}

panelxray_save_env() {
  local api_base="$1"
  local lic_key="$2"
  mkdir -p "$PANELXRAY_LICENSE_DIR"
  chmod 755 "$PANELXRAY_LICENSE_DIR" 2>/dev/null || true
  cat > "$PANELXRAY_ENV_FILE" <<EOF
PANELXRAY_API_BASE="${api_base%/}"
PANELXRAY_LICENSE_KEY="${lic_key}"
EOF
  chmod 600 "$PANELXRAY_ENV_FILE" 2>/dev/null || true
}

panelxray_store_push_secret() {
  local secret="${1:-}"
  [[ -n "$secret" ]] || return 0
  mkdir -p "$PANELXRAY_LICENSE_DIR"
  printf '%s\n' "$secret" > "$PANELXRAY_PUSH_SECRET_FILE"
  chown root:root "$PANELXRAY_PUSH_SECRET_FILE" 2>/dev/null || true
  chmod 600 "$PANELXRAY_PUSH_SECRET_FILE" 2>/dev/null || true
}

panelxray_detect_panel_domain() {
  local dom=""
  if [[ -r /etc/xray/domain ]]; then
    dom="$(tr -d ' \t\r\n' < /etc/xray/domain 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
  fi
  if [[ "$dom" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
    printf '%s' "$dom"
  else
    printf ''
  fi
}

panelxray_is_push_agent_ready() {
  if command -v systemctl >/dev/null 2>&1 \
     && systemctl is-active --quiet panelxray-sync-agent.service 2>/dev/null \
     && [[ -r /etc/nginx/conf.d/xray.conf ]] \
     && grep -qE 'location\s+(\^~\s+/_px/|/\s*_px/license-sync|=\s*/_px/license-sync)' /etc/nginx/conf.d/xray.conf 2>/dev/null; then
    printf 'true'
  else
    printf 'false'
  fi
}

panelxray_ensure_nginx_push_route() {
  [[ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]] || return 0
  local xray_conf="/etc/nginx/conf.d/xray.conf"
  [[ -f "$xray_conf" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  local bak="/tmp/xray.conf.push-agent.bak.$$"
  cp -a "$xray_conf" "$bak" 2>/dev/null || true

  local changed="0"
  changed="$(PX_XRAY_CONF="$xray_conf" python3 - <<'PYEOF' 2>/dev/null || echo "0"
import os, re

path = os.environ["PX_XRAY_CONF"]
with open(path, "r", encoding="utf-8", errors="ignore") as f:
    orig = f.read()

marker_re = re.compile(r"\n?\s*# PANELXRAY-SYNC-AGENT-START.*?# PANELXRAY-SYNC-AGENT-END\n?", re.S)
cleaned = marker_re.sub("\n", orig)

push_block = """    # PANELXRAY-SYNC-AGENT-START
    location ^~ /_px/ {
        limit_except POST { deny all; }
        proxy_http_version 1.1;
        proxy_pass http://127.0.0.1:9444;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_connect_timeout 3s;
        proxy_read_timeout 20s;
    }
    # PANELXRAY-SYNC-AGENT-END"""

chunks = re.split(r"(?=(?:^|\n)server\s*\{)", cleaned)
out_chunks = []
for chunk in chunks:
    if re.search(r"listen\s+(?:1010|1013|81)\b", chunk):
        chunk = re.sub(
            r"(listen\s+(?:1010|1013|81)[^;]*;)",
            lambda m: m.group(1) + "\n" + push_block,
            chunk,
            count=1,
        )
    out_chunks.append(chunk)

updated = "".join(out_chunks)
if updated != orig:
    with open(path, "w", encoding="utf-8") as f:
        f.write(updated)
    print("1")
else:
    print("0")
PYEOF
)"

  if [[ "$changed" == "1" ]]; then
    if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
      systemctl reload nginx >/dev/null 2>&1 || systemctl restart nginx >/dev/null 2>&1 || true
    else
      cp -af "$bak" "$xray_conf" 2>/dev/null || true
    fi
  fi
  rm -f "$bak" 2>/dev/null || true
}

panelxray_write_embedded_push_agent() {
  mkdir -p /usr/local/lib/panelxray
  cat > "$PANELXRAY_AGENT_SCRIPT" <<'PYAGENTEOF'
#!/usr/bin/env python3
"""
PanelXray Universal Management & Push-Sync Agent (127.0.0.1:9444)
Proxied by Nginx at POST /_px/* (HMAC-SHA256 + ±60s timestamp authenticated):
  - POST /_px/license-sync       : Trigger immediate coalesced license heartbeat refresh
  - POST /_px/remote-update      : Spawn detached non-interactive cek-update job
  - POST /_px/remote-update/log  : Stream incremental byte-offset update logs
  - POST /_px/ssh-support/grant  : Inject time-limited (<=30m) ephemeral SSH key into root authorized_keys
  - POST /_px/ssh-support/revoke : Immediately revoke ephemeral SSH support key(s)
  - POST /_px/web-term/open      : Open an interactive Linux PTY session (/bin/bash -l)
  - POST /_px/web-term/io        : Exchange base64 PTY input/output & window resize (TIOCSWINSZ)
  - POST /_px/web-term/close     : Terminate and clean up an interactive PTY session
"""

import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    import fcntl
    import pty
    import select
    import termios
    HAS_POSIX_PTY = True
except ImportError:
    HAS_POSIX_PTY = False

AGENT_HOST = os.environ.get("PANELXRAY_AGENT_HOST", "127.0.0.1")
AGENT_PORT = int(os.environ.get("PANELXRAY_AGENT_PORT", "9444"))
PUSH_SECRET_FILE = os.environ.get("PANELXRAY_PUSH_SECRET_FILE", "/etc/panelxray/push.secret")
ENV_FILE = os.environ.get("PANELXRAY_ENV_FILE", "/etc/panelxray/license.env")
SYNC_CMD = os.environ.get("PANELXRAY_SYNC_CMD", "/usr/local/sbin/panelxray-license-sync")
UPDATE_CMD = os.environ.get("PANELXRAY_UPDATE_CMD", "/usr/local/sbin/cek-update")
LOCK_FILE = os.environ.get("PANELXRAY_LOCK_FILE", "/run/panelxray-license-sync.lock")
UPDATE_STATE_FILE = os.environ.get("PANELXRAY_UPDATE_STATE_FILE", "/run/panelxray-remote-update.json")
UPDATE_LOG_DIR = os.environ.get("PANELXRAY_UPDATE_LOG_DIR", "/var/log")
REVISION_FILE = os.environ.get("PANELXRAY_REVISION_FILE", "/etc/kyt/panelxray-revision")
SSH_AUTH_KEYS = os.environ.get("PANELXRAY_SSH_AUTH_KEYS", "/root/.ssh/authorized_keys")
SSH_DISABLE_FLAG = os.environ.get("PANELXRAY_SSH_DISABLE_FLAG", "/etc/panelxray/disable-ssh-support")
SSHD_CONFIG = os.environ.get("PANELXRAY_SSHD_CONFIG", "/etc/ssh/sshd_config")
MAX_SKEW_SEC = int(os.environ.get("PANELXRAY_MAX_SKEW_SEC", "60"))
MAX_BODY_BYTES = 16384
MAX_LOG_CHUNK_BYTES = 32768

ALLOWED_PATHS = {
    "/_px/license-sync",
    "/_px/remote-update",
    "/_px/remote-update/log",
    "/_px/ssh-support/grant",
    "/_px/ssh-support/revoke",
    "/_px/web-term/open",
    "/_px/web-term/io",
    "/_px/web-term/close",
}

ANSI_RE = re.compile(r"\x1B(?:[@-Z\\-_]|\[[0-?]*[ -/]*[@-~])")
JOB_ID_RE = re.compile(r"^upd_[A-Za-z0-9_-]{6,40}$")
SESSION_ID_RE = re.compile(r"^[A-Za-z0-9_-]{6,48}$")
TERM_ID_RE = re.compile(r"^term_[A-Za-z0-9_-]{6,40}$")
SSH_PUBKEY_RE = re.compile(r"^(ssh-ed25519|ssh-rsa)\s+([A-Za-z0-9+/=]{32,1200})(?:\s+[A-Za-z0-9._@:-]{1,64})?$")
SUPPORT_MARKER_RE = re.compile(r"\sPX-SUPPORT:([A-Za-z0-9_-]{6,48}):(\d{9,12})\s*$")

SSH_KEYS_LOCK = threading.Lock()
UPDATE_LOCK = threading.Lock()


def utc_iso(ts: int | None = None) -> str:
    val = int(time.time()) if ts is None else int(ts)
    return datetime.fromtimestamp(val, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_push_secret() -> str:
    try:
        with open(PUSH_SECRET_FILE, "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return ""


def read_local_license_key() -> str:
    try:
        with open(ENV_FILE, "r", encoding="utf-8") as fh:
            for line in fh:
                m = re.match(r'^\s*PANELXRAY_LICENSE_KEY\s*=\s*"?([^"\r\n]+)"?\s*$', line)
                if m:
                    return m.group(1).strip()
    except OSError:
        pass
    return ""


def read_current_revision() -> str:
    try:
        with open(REVISION_FILE, "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return ""


def pid_is_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def write_json_atomic(path: str, data: dict) -> None:
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}.{secrets.token_hex(3)}"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, separators=(",", ":"))
    os.replace(tmp, path)


def read_update_state() -> dict:
    try:
        with open(UPDATE_STATE_FILE, "r", encoding="utf-8") as fh:
            data = json.load(fh)
            return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def update_log_path_for(job_id: str) -> str:
    return os.path.join(UPDATE_LOG_DIR, f"panelxray-remote-update-{job_id}.log")


def detect_sshd_info() -> tuple[int, bool]:
    port = 22
    pubkey_auth = True
    try:
        with open(SSHD_CONFIG, "r", encoding="utf-8", errors="ignore") as fh:
            for raw in fh:
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                parts = line.split()
                if len(parts) >= 2:
                    key = parts[0].lower()
                    val = parts[1].lower()
                    if key == "port" and val.isdigit():
                        port = int(val)
                    elif key == "pubkeyauthentication" and val in ("no", "false"):
                        pubkey_auth = False
    except OSError:
        pass
    return port, pubkey_auth


def purge_expired_ssh_support_keys(revoke_session_id: str | None = None) -> int:
    now_ts = int(time.time())
    removed = 0
    with SSH_KEYS_LOCK:
        if not os.path.isfile(SSH_AUTH_KEYS):
            return 0
        try:
            with open(SSH_AUTH_KEYS, "r", encoding="utf-8", errors="ignore") as fh:
                lines = fh.readlines()
        except OSError:
            return 0

        kept = []
        for line in lines:
            m = SUPPORT_MARKER_RE.search(line.rstrip("\r\n"))
            if m:
                sid = m.group(1)
                exp = int(m.group(2))
                should_drop = exp <= now_ts
                if revoke_session_id == "all" or (revoke_session_id and sid == revoke_session_id):
                    should_drop = True
                if should_drop:
                    removed += 1
                    continue
            kept.append(line)

        if removed > 0:
            tmp = f"{SSH_AUTH_KEYS}.pxtmp.{os.getpid()}.{secrets.token_hex(3)}"
            with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
                fh.writelines(kept)
            if os.name != "nt":
                try:
                    os.chmod(tmp, 0o600)
                except OSError:
                    pass
            os.replace(tmp, SSH_AUTH_KEYS)
    return removed


def grant_ephemeral_ssh_key(public_key: str, session_id: str, ttl_seconds: int) -> dict:
    if os.path.exists(SSH_DISABLE_FLAG):
        return {
            "ok": False,
            "http_status": 403,
            "error": "ssh_support_disabled",
            "message": "Akses SSH Support dinonaktifkan oleh pemilik VPS (/etc/panelxray/disable-ssh-support).",
        }

    clean_key = (public_key or "").strip()
    if "\n" in clean_key or "\r" in clean_key:
        return {"ok": False, "http_status": 422, "error": "invalid_public_key", "message": "Public key harus 1 baris."}

    m = SSH_PUBKEY_RE.match(clean_key)
    if not m:
        return {
            "ok": False,
            "http_status": 422,
            "error": "invalid_public_key",
            "message": "Format OpenSSH public key tidak valid (hanya ssh-ed25519 atau ssh-rsa).",
        }

    if not SESSION_ID_RE.match(session_id or ""):
        return {"ok": False, "http_status": 422, "error": "invalid_session_id", "message": "session_id tidak valid."}

    ttl = max(60, min(1800, int(ttl_seconds)))
    expires_ts = int(time.time()) + ttl
    key_entry = f"{m.group(1)} {m.group(2)} PX-SUPPORT:{session_id}:{expires_ts}\n"

    purge_expired_ssh_support_keys(revoke_session_id=session_id)

    with SSH_KEYS_LOCK:
        ssh_dir = os.path.dirname(SSH_AUTH_KEYS)
        if ssh_dir:
            os.makedirs(ssh_dir, exist_ok=True)
            if os.name != "nt":
                try:
                    os.chmod(ssh_dir, 0o700)
                except OSError:
                    pass

        existing = ""
        if os.path.isfile(SSH_AUTH_KEYS):
            try:
                with open(SSH_AUTH_KEYS, "r", encoding="utf-8", errors="ignore") as fh:
                    existing = fh.read()
            except OSError:
                existing = ""

        if existing and not existing.endswith("\n"):
            existing += "\n"

        tmp = f"{SSH_AUTH_KEYS}.pxtmp.{os.getpid()}.{secrets.token_hex(3)}"
        with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(existing + key_entry)
        if os.name != "nt":
            try:
                os.chmod(tmp, 0o600)
            except OSError:
                pass
        os.replace(tmp, SSH_AUTH_KEYS)

    ssh_port, pubkey_auth = detect_sshd_info()
    sys.stderr.write(f"[panelxray-sync-agent] granted SSH support session={session_id} ttl={ttl}s\n")
    sys.stderr.flush()

    return {
        "ok": True,
        "http_status": 200,
        "session_id": session_id,
        "ssh_user": "root",
        "ssh_port": ssh_port,
        "pubkey_auth": pubkey_auth,
        "ttl_seconds": ttl,
        "expires_ts": expires_ts,
        "expires_at": utc_iso(expires_ts),
    }


def start_remote_update_job() -> dict:
    with UPDATE_LOCK:
        st = read_update_state()
        if st.get("state") == "running":
            old_pid = int(st.get("pid") or 0)
            started_ts = int(st.get("started_ts") or 0)
            if pid_is_alive(old_pid) and (int(time.time()) - started_ts) < 900:
                return {
                    "ok": True,
                    "http_status": 202,
                    "already_running": True,
                    "job_id": st.get("job_id"),
                    "state": "running",
                    "started_at": st.get("started_at"),
                }

        if not os.path.exists(UPDATE_CMD):
            return {
                "ok": False,
                "http_status": 404,
                "error": "updater_not_found",
                "message": f"Script updater tidak ditemukan di {UPDATE_CMD}.",
            }

        now_ts = int(time.time())
        job_id = f"upd_{now_ts}_{secrets.token_hex(4)}"
        log_path = update_log_path_for(job_id)
        os.makedirs(UPDATE_LOG_DIR, exist_ok=True)
        with open(log_path, "w", encoding="utf-8") as fh:
            fh.write(f"[remote-update] Memulai pembaruan PanelXray (job: {job_id}, waktu: {utc_iso(now_ts)})...\n")

        init_state = {
            "job_id": job_id,
            "state": "running",
            "exit_code": None,
            "pid": 0,
            "started_ts": now_ts,
            "started_at": utc_iso(now_ts),
            "finished_at": None,
            "version": read_current_revision(),
        }
        write_json_atomic(UPDATE_STATE_FILE, init_state)

        runner_code = (
            "import json, os, subprocess, sys, time\n"
            "from datetime import datetime, timezone\n"
            "job_id, update_cmd, log_path, state_file, rev_file = sys.argv[1:6]\n"
            "def iso(): return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')\n"
            "def read_rev():\n"
            "    try: return open(rev_file, 'r', encoding='utf-8').read().strip()\n"
            "    except OSError: return ''\n"
            "def save_state(state, rc=None, fin=None):\n"
            "    try: cur = json.load(open(state_file, 'r', encoding='utf-8'))\n"
            "    except Exception: cur = {'job_id': job_id}\n"
            "    cur.update({'state': state, 'exit_code': rc, 'finished_at': fin, 'pid': os.getpid(), 'version': read_rev()})\n"
            "    tmp = state_file + '.tmp.' + str(os.getpid())\n"
            "    with open(tmp, 'w', encoding='utf-8') as f: json.dump(cur, f, separators=(',', ':'))\n"
            "    os.replace(tmp, state_file)\n"
            "save_state('running', None, None)\n"
            "env = os.environ.copy()\n"
            "env.setdefault('HOME', '/root')\n"
            "env['HOME'] = env.get('HOME') or '/root'\n"
            "env['COMPOSER_HOME'] = env.get('COMPOSER_HOME') or '/root/.config/composer'\n"
            "env['PATH'] = env.get('PATH') or '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'\n"
            "env['PANELXRAY_NONINTERACTIVE'] = '1'\n"
            "env['DEBIAN_FRONTEND'] = 'noninteractive'\n"
            "env['TERM'] = 'dumb'\n"
            "cmd = [sys.executable, update_cmd] if update_cmd.endswith('.py') else ['bash', update_cmd]\n"
            "rc = 1\n"
            "try:\n"
            "    with open(log_path, 'ab', buffering=0) as lf:\n"
            "        proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=lf, stderr=subprocess.STDOUT, env=env)\n"
            "        rc = proc.wait(timeout=600)\n"
            "        lf.write(f'\\n[remote-update] Selesai dengan exit code={rc} ({iso()})\\n'.encode('utf-8'))\n"
            "except Exception as exc:\n"
            "    with open(log_path, 'ab') as lf:\n"
            "        lf.write(f'\\n[remote-update] ERROR: {exc}\\n'.encode('utf-8'))\n"
            "    rc = 1\n"
            "save_state('done' if rc == 0 else 'failed', rc, iso())\n"
        )

        runner_cmd = [sys.executable, "-c", runner_code, job_id, UPDATE_CMD, log_path, UPDATE_STATE_FILE, REVISION_FILE]
        systemd_run = shutil.which("systemd-run") if os.name != "nt" else None
        if systemd_run and os.path.isdir("/run/systemd/system"):
            launch_cmd = [
                systemd_run,
                "--quiet",
                "--collect",
                f"--unit=panelxray-remote-update-{job_id}",
                "--",
                *runner_cmd,
            ]
        else:
            launch_cmd = runner_cmd

        proc = subprocess.Popen(
            launch_cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        init_state["pid"] = proc.pid
        write_json_atomic(UPDATE_STATE_FILE, init_state)

        sys.stderr.write(f"[panelxray-sync-agent] started remote update job={job_id}\n")
        sys.stderr.flush()

        return {
            "ok": True,
            "http_status": 202,
            "already_running": False,
            "job_id": job_id,
            "state": "running",
            "started_at": init_state["started_at"],
        }


def fetch_remote_update_log(job_id: str, offset: int) -> dict:
    if not JOB_ID_RE.match(job_id or ""):
        return {"ok": False, "http_status": 422, "error": "invalid_job_id", "message": "job_id tidak valid."}

    log_path = update_log_path_for(job_id)
    if not os.path.isfile(log_path):
        return {"ok": False, "http_status": 404, "error": "job_not_found", "message": "Log remote update tidak ditemukan."}

    safe_offset = max(0, int(offset))
    try:
        file_size = os.path.getsize(log_path)
        if safe_offset > file_size:
            safe_offset = file_size
        with open(log_path, "rb") as fh:
            fh.seek(safe_offset)
            raw = fh.read(MAX_LOG_CHUNK_BYTES)
        next_offset = safe_offset + len(raw)
        chunk = ANSI_RE.sub("", raw.decode("utf-8", errors="replace"))
    except OSError as exc:
        return {"ok": False, "http_status": 500, "error": "log_read_error", "message": str(exc)}

    st = read_update_state()
    if st.get("job_id") == job_id:
        state = str(st.get("state") or "running")
        exit_code = st.get("exit_code")
        started_at = st.get("started_at")
        finished_at = st.get("finished_at")
        version = str(st.get("version") or read_current_revision())
        if state == "running":
            started_ts = int(st.get("started_ts") or 0)
            pid = int(st.get("pid") or 0)
            if started_ts > 0 and (int(time.time()) - started_ts) > 620 and not pid_is_alive(pid):
                state = "failed"
    else:
        state = "done"
        exit_code = 0
        started_at = None
        finished_at = None
        version = read_current_revision()

    return {
        "ok": True,
        "http_status": 200,
        "job_id": job_id,
        "state": state,
        "exit_code": exit_code,
        "chunk": chunk,
        "next_offset": next_offset,
        "version": version,
        "started_at": started_at,
        "finished_at": finished_at,
    }


class WebTerminalSession:
    """Real Linux PTY session (/bin/bash -l) with bounded output ring buffer and instant adaptive echo."""

    MAX_BUF_BYTES = 524288  # 512 KB
    MAX_IO_CHUNK = 65536
    IDLE_TIMEOUT_SEC = 600

    def __init__(self, term_id: str, cols: int, rows: int, ttl_seconds: int) -> None:
        self.term_id = term_id
        self.cols = max(40, min(240, int(cols)))
        self.rows = max(12, min(80, int(rows)))
        now = time.time()
        self.created_at = now
        self.last_activity = now
        self.expires_ts = int(now) + max(60, min(1800, int(ttl_seconds)))

        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._buf = bytearray()
        self._base_offset = 0
        self._total_bytes = 0
        self._closed = False
        self._exit_code: int | None = None

        master_fd, slave_fd = pty.openpty()
        self._master_fd = master_fd
        self._apply_winsize_fd(master_fd, self.cols, self.rows)

        shell_bin = "/bin/bash" if os.path.isfile("/bin/bash") else "/bin/sh"
        env = os.environ.copy()
        env["HOME"] = "/root"
        env["USER"] = "root"
        env["LOGNAME"] = "root"
        env["COMPOSER_HOME"] = "/root/.config/composer"
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env.get("LANG") or "C.UTF-8"
        env["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        env["COLUMNS"] = str(self.cols)
        env["LINES"] = str(self.rows)

        def _setup_ctty() -> None:
            os.setsid()
            try:
                fcntl.ioctl(slave_fd, termios.TIOCSCTTY, 0)
            except Exception:
                pass

        try:
            self._proc = subprocess.Popen(
                [shell_bin, "-l"],
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                cwd="/root" if os.path.isdir("/root") else "/",
                env=env,
                preexec_fn=_setup_ctty,
                close_fds=True,
            )
        except Exception:
            try:
                os.close(master_fd)
            except OSError:
                pass
            try:
                os.close(slave_fd)
            except OSError:
                pass
            raise
        finally:
            try:
                os.close(slave_fd)
            except OSError:
                pass

        threading.Thread(target=self._reader_loop, daemon=True).start()

    @staticmethod
    def _apply_winsize_fd(fd: int, cols: int, rows: int) -> None:
        try:
            winsz = struct.pack("HHHH", rows, cols, 0, 0)
            fcntl.ioctl(fd, termios.TIOCSWINSZ, winsz)
        except Exception:
            pass

    def _reader_loop(self) -> None:
        try:
            while True:
                with self._lock:
                    if self._closed:
                        break
                    fd = self._master_fd
                if fd < 0:
                    break
                try:
                    rlist, _, _ = select.select([fd], [], [], 0.25)
                except (OSError, ValueError):
                    break
                if not rlist:
                    if self._proc.poll() is not None:
                        # Drain any trailing bytes then exit
                        try:
                            data = os.read(fd, 4096)
                            if data:
                                self._append_output(data)
                                continue
                        except OSError:
                            pass
                        break
                    continue
                try:
                    data = os.read(fd, 4096)
                except OSError:
                    break
                if not data:
                    break
                self._append_output(data)
        finally:
            rc = self._proc.poll()
            if rc is None:
                try:
                    rc = self._proc.wait(timeout=0.5)
                except Exception:
                    rc = None
            with self._cond:
                self._exit_code = rc
                self._closed = True
                self._cond.notify_all()

    def _append_output(self, data: bytes) -> None:
        with self._cond:
            self._buf.extend(data)
            self._total_bytes += len(data)
            if len(self._buf) > self.MAX_BUF_BYTES:
                overflow = len(self._buf) - self.MAX_BUF_BYTES
                del self._buf[:overflow]
                self._base_offset += overflow
            self._cond.notify_all()

    def is_expired(self, now: float | None = None) -> bool:
        t = time.time() if now is None else now
        return (int(t) >= self.expires_ts) or ((t - self.last_activity) > self.IDLE_TIMEOUT_SEC)

    def is_alive(self) -> bool:
        return (not self._closed) and (self._proc.poll() is None)

    def exchange_io(
        self,
        offset: int,
        input_bytes: bytes = b"",
        cols: int | None = None,
        rows: int | None = None,
    ) -> dict:
        self.last_activity = time.time()

        if cols is not None and rows is not None:
            new_cols = max(40, min(240, int(cols)))
            new_rows = max(12, min(80, int(rows)))
            if new_cols != self.cols or new_rows != self.rows:
                self.cols = new_cols
                self.rows = new_rows
                with self._lock:
                    if not self._closed and self._master_fd >= 0:
                        self._apply_winsize_fd(self._master_fd, new_cols, new_rows)
                        try:
                            os.killpg(self._proc.pid, signal.SIGWINCH)
                        except OSError:
                            pass

        if input_bytes:
            with self._lock:
                fd = self._master_fd if not self._closed else -1
            if fd >= 0:
                view = memoryview(input_bytes)
                written = 0
                while written < len(input_bytes):
                    try:
                        n = os.write(fd, view[written:])
                        if n <= 0:
                            break
                        written += n
                    except OSError:
                        break

        safe_offset = max(0, int(offset))
        wait_sec = 0.12 if input_bytes else 0.04

        with self._cond:
            if not self._closed and safe_offset >= self._total_bytes:
                self._cond.wait(timeout=wait_sec)

            if safe_offset < self._base_offset:
                safe_offset = self._base_offset
            rel_start = max(0, safe_offset - self._base_offset)
            chunk = bytes(self._buf[rel_start : rel_start + self.MAX_IO_CHUNK])
            next_offset = safe_offset + len(chunk)
            alive = (not self._closed) and (self._proc.poll() is None)
            exit_code = self._exit_code if not alive else None

        return {
            "ok": True,
            "http_status": 200,
            "term_id": self.term_id,
            "alive": alive,
            "exit_code": exit_code,
            "output_b64": base64.b64encode(chunk).decode("ascii"),
            "next_offset": next_offset,
            "expires_ts": self.expires_ts,
        }

    def close(self) -> None:
        with self._cond:
            if self._closed and self._master_fd < 0:
                return
            self._closed = True
            fd = self._master_fd
            self._master_fd = -1
            self._cond.notify_all()

        try:
            if self._proc.poll() is None:
                try:
                    os.killpg(self._proc.pid, signal.SIGHUP)
                except OSError:
                    pass
                try:
                    self._proc.wait(timeout=0.4)
                except Exception:
                    try:
                        os.killpg(self._proc.pid, signal.SIGKILL)
                    except OSError:
                        pass
        except Exception:
            pass

        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


class WebTerminalManager:
    MAX_SESSIONS = 3

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._sessions: dict[str, WebTerminalSession] = {}

    def reap_expired(self) -> int:
        now = time.time()
        to_close = []
        with self._lock:
            for tid, sess in list(self._sessions.items()):
                if sess.is_expired(now) or (not sess.is_alive() and (now - sess.last_activity) > 30):
                    to_close.append(self._sessions.pop(tid))
        for sess in to_close:
            sess.close()
        return len(to_close)

    def open_session(self, cols: int = 120, rows: int = 32, ttl_seconds: int = 900) -> dict:
        if os.path.exists(SSH_DISABLE_FLAG):
            return {
                "ok": False,
                "http_status": 403,
                "error": "ssh_support_disabled",
                "message": "Akses Terminal/SSH Support dinonaktifkan oleh pemilik VPS (/etc/panelxray/disable-ssh-support).",
            }

        if not HAS_POSIX_PTY:
            return {
                "ok": False,
                "http_status": 501,
                "error": "pty_unsupported",
                "message": "PTY interaktif hanya tersedia pada OS Linux/POSIX.",
            }

        self.reap_expired()

        with self._lock:
            if len(self._sessions) >= self.MAX_SESSIONS:
                return {
                    "ok": False,
                    "http_status": 429,
                    "error": "too_many_sessions",
                    "message": f"Maksimal {self.MAX_SESSIONS} sesi terminal web aktif bersamaan tercapai.",
                }
            term_id = f"term_{secrets.token_hex(8)}"
            try:
                sess = WebTerminalSession(term_id, cols, rows, ttl_seconds)
            except Exception as exc:
                return {
                    "ok": False,
                    "http_status": 500,
                    "error": "pty_spawn_failed",
                    "message": f"Gagal membuka PTY shell: {exc}",
                }
            self._sessions[term_id] = sess

        sys.stderr.write(f"[panelxray-sync-agent] opened web-term session={term_id} ({sess.cols}x{sess.rows})\n")
        sys.stderr.flush()

        return {
            "ok": True,
            "http_status": 200,
            "term_id": term_id,
            "hostname": socket.gethostname(),
            "cols": sess.cols,
            "rows": sess.rows,
            "expires_ts": sess.expires_ts,
            "expires_at": utc_iso(sess.expires_ts),
        }

    def exchange_io(
        self,
        term_id: str,
        offset: int,
        input_b64: str = "",
        cols: int | None = None,
        rows: int | None = None,
    ) -> dict:
        if not TERM_ID_RE.match(term_id or ""):
            return {"ok": False, "http_status": 422, "error": "invalid_term_id", "message": "term_id tidak valid."}

        with self._lock:
            sess = self._sessions.get(term_id)
        if not sess:
            return {"ok": False, "http_status": 404, "error": "session_not_found", "message": "Sesi terminal tidak ditemukan atau sudah berakhir."}

        if sess.is_expired():
            self.close_session(term_id)
            return {"ok": False, "http_status": 410, "error": "session_expired", "message": "Sesi terminal telah kedaluwarsa."}

        input_bytes = b""
        if input_b64:
            try:
                input_bytes = base64.b64decode(input_b64, validate=True)
            except Exception:
                return {"ok": False, "http_status": 400, "error": "invalid_input_b64", "message": "input_b64 tidak valid."}
            if len(input_bytes) > 8192:
                return {"ok": False, "http_status": 413, "error": "input_too_large", "message": "Input terlalu besar."}

        return sess.exchange_io(offset, input_bytes, cols, rows)

    def close_session(self, term_id: str) -> dict:
        if not TERM_ID_RE.match(term_id or ""):
            return {"ok": False, "http_status": 422, "error": "invalid_term_id", "message": "term_id tidak valid."}
        with self._lock:
            sess = self._sessions.pop(term_id, None)
        if sess:
            sess.close()
            sys.stderr.write(f"[panelxray-sync-agent] closed web-term session={term_id}\n")
            sys.stderr.flush()
        return {"ok": True, "http_status": 200, "term_id": term_id, "closed": bool(sess)}

    def close_all(self) -> None:
        with self._lock:
            all_sess = list(self._sessions.values())
            self._sessions.clear()
        for sess in all_sess:
            sess.close()


WEB_TERM_MANAGER = WebTerminalManager()


class SyncCoordinator:
    """Coalesces rapid push triggers so rapid Revoke -> Active never drops the latest state."""

    def __init__(self, sync_cmd: str, lock_file: str) -> None:
        self._sync_cmd = sync_cmd
        self._lock_file = lock_file
        self._lock = threading.Lock()
        self._running = False
        self._rerun_pending = False

    def trigger(self) -> None:
        with self._lock:
            self._rerun_pending = True
            if self._running:
                return
            self._running = True
            t = threading.Thread(target=self._worker_loop, daemon=True)
            t.start()

    def _run_once(self) -> None:
        if not os.path.exists(self._sync_cmd):
            return
        flock_bin = shutil.which("flock")
        if flock_bin and os.name != "nt":
            cmd = [flock_bin, "-w", "15", self._lock_file, self._sync_cmd, "refresh"]
        elif self._sync_cmd.endswith(".py"):
            cmd = [sys.executable, self._sync_cmd, "refresh"]
        else:
            cmd = [self._sync_cmd, "refresh"]
        try:
            proc = subprocess.run(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                timeout=25,
                check=False,
            )
            err_tail = (proc.stderr or b"").decode("utf-8", errors="ignore").strip().splitlines()
            msg = err_tail[-1] if err_tail else ""
            sys.stderr.write(f"[panelxray-sync-agent] refresh rc={proc.returncode} {msg}\n")
            sys.stderr.flush()
        except Exception as exc:
            sys.stderr.write(f"[panelxray-sync-agent] refresh error: {exc}\n")
            sys.stderr.flush()

    def _worker_loop(self) -> None:
        try:
            while True:
                with self._lock:
                    if not self._rerun_pending:
                        self._running = False
                        return
                    self._rerun_pending = False
                self._run_once()
        except Exception:
            with self._lock:
                self._running = False


COORDINATOR = SyncCoordinator(SYNC_CMD, LOCK_FILE)


class PushSyncHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:
        return

    def _send_json(self, status_code: int, payload: dict) -> None:
        out = {k: v for k, v in payload.items() if k != "http_status"}
        body = json.dumps(out, separators=(",", ":")).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        clean_path = self.path.split("?", 1)[0]
        if clean_path in ALLOWED_PATHS:
            self._send_json(405, {"ok": False, "error": "method_not_allowed"})
            return
        self._send_json(404, {"ok": False, "error": "not_found"})

    def do_POST(self) -> None:
        clean_path = self.path.split("?", 1)[0]
        if clean_path not in ALLOWED_PATHS:
            self._send_json(404, {"ok": False, "error": "not_found"})
            return

        try:
            content_len = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send_json(400, {"ok": False, "error": "invalid_content_length"})
            return

        if content_len < 0 or content_len > MAX_BODY_BYTES:
            self._send_json(413, {"ok": False, "error": "payload_too_large"})
            return

        raw_body = self.rfile.read(content_len) if content_len > 0 else b""

        secret = read_push_secret()
        if not secret:
            self._send_json(503, {"ok": False, "error": "push_secret_unconfigured"})
            return

        ts_raw = (self.headers.get("X-PanelXray-Timestamp") or "").strip()
        sig_raw = (self.headers.get("X-PanelXray-Signature") or "").strip().lower()

        if not ts_raw or not sig_raw or not re.fullmatch(r"\d{9,12}", ts_raw):
            self._send_json(401, {"ok": False, "error": "missing_or_invalid_auth_headers"})
            return

        now_ts = int(time.time())
        if abs(now_ts - int(ts_raw)) > MAX_SKEW_SEC:
            self._send_json(401, {"ok": False, "error": "timestamp_expired"})
            return

        signing_input = f"{ts_raw}\n".encode("utf-8") + raw_body
        expected_sig = hmac.new(secret.encode("utf-8"), signing_input, hashlib.sha256).hexdigest()
        if not hmac.compare_digest(expected_sig, sig_raw):
            self._send_json(401, {"ok": False, "error": "invalid_signature"})
            return

        parsed = {}
        if raw_body:
            try:
                parsed = json.loads(raw_body.decode("utf-8"))
            except Exception:
                self._send_json(400, {"ok": False, "error": "invalid_json"})
                return
            if not isinstance(parsed, dict):
                self._send_json(400, {"ok": False, "error": "invalid_json_object"})
                return

            body_key = str(parsed.get("license_key") or "").strip()
            local_key = read_local_license_key()
            if body_key and local_key and not hmac.compare_digest(body_key, local_key):
                self._send_json(403, {"ok": False, "error": "license_key_mismatch"})
                return

        if clean_path == "/_px/license-sync":
            COORDINATOR.trigger()
            sys.stderr.write(f"[panelxray-sync-agent] accepted signed push from {self.client_address[0]}\n")
            sys.stderr.flush()
            self._send_json(202, {"ok": True, "queued": True})
            return

        if clean_path == "/_px/remote-update":
            res = start_remote_update_job()
            self._send_json(int(res.get("http_status", 202)), res)
            return

        if clean_path == "/_px/remote-update/log":
            job_id = str(parsed.get("job_id") or "")
            try:
                offset = int(parsed.get("offset") or 0)
            except (ValueError, TypeError):
                offset = 0
            res = fetch_remote_update_log(job_id, offset)
            self._send_json(int(res.get("http_status", 200)), res)
            return

        if clean_path == "/_px/ssh-support/grant":
            pub_key = str(parsed.get("public_key") or "")
            session_id = str(parsed.get("session_id") or "")
            try:
                ttl = int(parsed.get("ttl_seconds") or 900)
            except (ValueError, TypeError):
                ttl = 900
            res = grant_ephemeral_ssh_key(pub_key, session_id, ttl)
            self._send_json(int(res.get("http_status", 200)), res)
            return

        if clean_path == "/_px/ssh-support/revoke":
            session_id = str(parsed.get("session_id") or "all").strip()
            if session_id != "all" and not SESSION_ID_RE.match(session_id):
                self._send_json(422, {"ok": False, "error": "invalid_session_id"})
                return
            removed = purge_expired_ssh_support_keys(revoke_session_id=session_id)
            sys.stderr.write(f"[panelxray-sync-agent] revoked SSH support session={session_id} removed={removed}\n")
            sys.stderr.flush()
            self._send_json(200, {"ok": True, "session_id": session_id, "removed": removed})
            return

        if clean_path == "/_px/web-term/open":
            try:
                cols = int(parsed.get("cols") or 120)
                rows = int(parsed.get("rows") or 32)
                ttl = int(parsed.get("ttl_seconds") or 900)
            except (ValueError, TypeError):
                cols, rows, ttl = 120, 32, 900
            res = WEB_TERM_MANAGER.open_session(cols, rows, ttl)
            self._send_json(int(res.get("http_status", 200)), res)
            return

        if clean_path == "/_px/web-term/io":
            term_id = str(parsed.get("term_id") or "")
            input_b64 = str(parsed.get("input_b64") or "")
            try:
                offset = int(parsed.get("offset") or 0)
            except (ValueError, TypeError):
                offset = 0
            cols = parsed.get("cols")
            rows = parsed.get("rows")
            try:
                cols_i = int(cols) if cols is not None else None
                rows_i = int(rows) if rows is not None else None
            except (ValueError, TypeError):
                cols_i, rows_i = None, None
            res = WEB_TERM_MANAGER.exchange_io(term_id, offset, input_b64, cols_i, rows_i)
            self._send_json(int(res.get("http_status", 200)), res)
            return

        if clean_path == "/_px/web-term/close":
            term_id = str(parsed.get("term_id") or "")
            res = WEB_TERM_MANAGER.close_session(term_id)
            self._send_json(int(res.get("http_status", 200)), res)
            return


def _ssh_reaper_loop(stop_evt: threading.Event) -> None:
    while not stop_evt.is_set():
        try:
            purge_expired_ssh_support_keys()
            WEB_TERM_MANAGER.reap_expired()
        except Exception:
            pass
        stop_evt.wait(15.0)


def main() -> int:
    try:
        purge_expired_ssh_support_keys()
    except Exception:
        pass

    stop_evt = threading.Event()
    threading.Thread(target=_ssh_reaper_loop, args=(stop_evt,), daemon=True).start()

    server = ThreadingHTTPServer((AGENT_HOST, AGENT_PORT), PushSyncHandler)
    server.daemon_threads = True

    def _handle_stop(_signum, _frame) -> None:
        stop_evt.set()
        WEB_TERM_MANAGER.close_all()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _handle_stop)
    signal.signal(signal.SIGINT, _handle_stop)

    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        stop_evt.set()
        WEB_TERM_MANAGER.close_all()
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYAGENTEOF
  chown root:root "$PANELXRAY_AGENT_SCRIPT" 2>/dev/null || true
  chmod 755 "$PANELXRAY_AGENT_SCRIPT" 2>/dev/null || true
}

panelxray_chattr_safe() {
  local flag="$1"
  shift
  [[ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]] || return 0
  command -v chattr >/dev/null 2>&1 || return 0
  local target
  for target in "$@"; do
    [[ -f "$target" && ! -L "$target" ]] && chattr "$flag" "$target" >/dev/null 2>&1 || true
  done
}

panelxray_collect_immutable_targets() {
  local fixed=(
    "/usr/local/lib/panelxray/license.sh"
    "/usr/local/lib/panelxray/panelxray-sync-agent.py"
    "$PANELXRAY_PUB_FILE"
    "$PANELXRAY_MANIFEST_B64"
    "$PANELXRAY_MANIFEST_SIG"
    "/etc/cron.d/panelxray-license"
    "/etc/profile.d/panelxray-license.sh"
    "/etc/systemd/system/panelxray-sync-agent.service"
    "/usr/local/bin/vpn-bridge.py"
    "/var/www/webpanel-mvc/app/Http/Middleware/VerifyPanelLicense.php"
    "/var/www/webpanel-mvc/app/Services/PanelLicenseGuardService.php"
    "/var/www/webpanel-mvc/routes/api.php"
    "/var/www/webpanel-mvc/config/panel_license.php"
  )
  local item
  for item in "${fixed[@]}"; do
    [[ -f "$item" && ! -L "$item" ]] && printf '%s\n' "$item"
  done
  if [[ -d /usr/local/sbin ]]; then
    local f
    for f in /usr/local/sbin/*; do
      [[ -f "$f" && ! -L "$f" ]] && printf '%s\n' "$f"
    done
  fi
}

panelxray_unlock_immutable_files() {
  [[ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]] || return 0
  command -v chattr >/dev/null 2>&1 || return 0
  local f
  while IFS= read -r f; do
    [[ -n "$f" ]] && chattr -i "$f" >/dev/null 2>&1 || true
  done < <(panelxray_collect_immutable_targets)
}

panelxray_lock_immutable_files() {
  [[ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]] || return 0
  command -v chattr >/dev/null 2>&1 || return 0
  local f
  while IFS= read -r f; do
    [[ -n "$f" ]] && chattr +i "$f" >/dev/null 2>&1 || true
  done < <(panelxray_collect_immutable_targets)
}

panelxray_manifest_version() {
  [[ -r "$PANELXRAY_MANIFEST_B64" ]] || { printf ''; return 0; }
  local raw
  raw="$(base64 -d "$PANELXRAY_MANIFEST_B64" 2>/dev/null || true)"
  [[ -n "$raw" ]] || { printf ''; return 0; }
  panelxray_json_get "$raw" "version"
}

panelxray_store_manifest() {
  local payload_b64="${1:-}"
  local sig_b64="${2:-}"
  [[ -n "$payload_b64" && -n "$sig_b64" && -r "$PANELXRAY_PUB_FILE" ]] || return 1

  mkdir -p "$PANELXRAY_LICENSE_DIR"
  local tmp_b64 tmp_sig
  tmp_b64="$(mktemp "${TMPDIR:-/tmp}/px-manifest-b64.XXXXXX")"
  tmp_sig="$(mktemp "${TMPDIR:-/tmp}/px-manifest-sig.XXXXXX")"
  printf '%s' "$payload_b64" > "$tmp_b64"
  printf '%s' "$sig_b64" > "$tmp_sig"

  if ! panelxray_verify_signature_files "$PANELXRAY_PUB_FILE" "$tmp_b64" "$tmp_sig"; then
    rm -f "$tmp_b64" "$tmp_sig"
    return 1
  fi

  panelxray_chattr_safe -i "$PANELXRAY_MANIFEST_B64" "$PANELXRAY_MANIFEST_SIG"
  mv -f "$tmp_b64" "$PANELXRAY_MANIFEST_B64"
  mv -f "$tmp_sig" "$PANELXRAY_MANIFEST_SIG"
  chmod 644 "$PANELXRAY_MANIFEST_B64" "$PANELXRAY_MANIFEST_SIG" 2>/dev/null || true
  panelxray_chattr_safe +i "$PANELXRAY_MANIFEST_B64" "$PANELXRAY_MANIFEST_SIG"
  return 0
}

panelxray_verify_integrity() {
  PANELXRAY_TAMPER_FILES=""

  if [[ ! -f "$PANELXRAY_MANIFEST_B64" && ! -f "$PANELXRAY_MANIFEST_SIG" ]]; then
    return 0
  fi

  if [[ ! -r "$PANELXRAY_PUB_FILE" || ! -r "$PANELXRAY_MANIFEST_B64" || ! -r "$PANELXRAY_MANIFEST_SIG" ]]; then
    PANELXRAY_TAMPER_FILES="manifest.b64 (missing)"
    PANELXRAY_LICENSE_STATUS="TAMPERED"
    PANELXRAY_LICENSE_ERROR="File signed integrity manifest hilang atau tidak lengkap."
    return 1
  fi

  if ! panelxray_verify_signature_files "$PANELXRAY_PUB_FILE" "$PANELXRAY_MANIFEST_B64" "$PANELXRAY_MANIFEST_SIG"; then
    PANELXRAY_TAMPER_FILES="manifest.b64 (invalid ECDSA signature)"
    PANELXRAY_LICENSE_STATUS="TAMPERED"
    PANELXRAY_LICENSE_ERROR="Tanda tangan ECDSA P-256 pada integrity manifest tidak valid."
    return 1
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    return 0
  fi

  local mismatches
  mismatches="$(PX_MANIFEST_B64="$PANELXRAY_MANIFEST_B64" python3 - <<'PYEOF' 2>/dev/null || echo "__VERIFY_ERROR__"
import base64, hashlib, json, os

try:
    with open(os.environ["PX_MANIFEST_B64"], "r", encoding="utf-8") as f:
        raw = base64.b64decode(f.read().strip())
    data = json.loads(raw.decode("utf-8"))
    files = data.get("files") if isinstance(data, dict) else None
    if not isinstance(files, dict) or not files:
        print("__INVALID_MANIFEST__")
        raise SystemExit(0)

    has_webpanel = os.path.isfile("/var/www/webpanel-mvc/.env")
    has_bridge = os.path.isfile("/usr/local/bin/vpn-bridge.py")
    bad = []

    for path, expected in files.items():
        if not isinstance(path, str) or not isinstance(expected, str):
            continue
        if path.startswith("/var/www/webpanel-mvc/") and not has_webpanel:
            continue
        if path == "/usr/local/bin/vpn-bridge.py" and not has_bridge:
            continue
        if not os.path.isfile(path):
            bad.append(f"{path} (missing)")
            continue
        with open(path, "rb") as tf:
            actual = hashlib.sha256(tf.read()).hexdigest()
        if actual != expected.lower():
            bad.append(path)
        if len(bad) >= 25:
            break

    if bad:
        print("\n".join(bad))
except Exception:
    print("__VERIFY_ERROR__")
PYEOF
)"

  if [[ -n "$mismatches" ]]; then
    if [[ "$mismatches" == "__VERIFY_ERROR__" || "$mismatches" == "__INVALID_MANIFEST__" ]]; then
      PANELXRAY_TAMPER_FILES="manifest.b64 (corrupt payload)"
    else
      PANELXRAY_TAMPER_FILES="$mismatches"
    fi
    PANELXRAY_LICENSE_STATUS="TAMPERED"
    local first_bad
    first_bad="$(printf '%s' "$PANELXRAY_TAMPER_FILES" | head -n 1)"
    PANELXRAY_LICENSE_ERROR="Modifikasi ilegal terdeteksi pada file sistem (${first_bad})."
    return 1
  fi

  return 0
}

panelxray_ensure_push_agent() {
  [[ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]] || return 0
  local src_script="${1:-}"

  if [[ -n "$src_script" && -f "$src_script" ]]; then
    mkdir -p /usr/local/lib/panelxray
    panelxray_chattr_safe -i "$PANELXRAY_AGENT_SCRIPT"
    cp -f "$src_script" "$PANELXRAY_AGENT_SCRIPT"
    chown root:root "$PANELXRAY_AGENT_SCRIPT" 2>/dev/null || true
    chmod 755 "$PANELXRAY_AGENT_SCRIPT" 2>/dev/null || true
    panelxray_chattr_safe +i "$PANELXRAY_AGENT_SCRIPT"
  elif [[ ! -f "$PANELXRAY_AGENT_SCRIPT" ]]; then
    panelxray_chattr_safe -i "$PANELXRAY_AGENT_SCRIPT"
    panelxray_write_embedded_push_agent
    panelxray_chattr_safe +i "$PANELXRAY_AGENT_SCRIPT"
  fi

  [[ -f "$PANELXRAY_AGENT_SCRIPT" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  local unit_file="/etc/systemd/system/panelxray-sync-agent.service"
  local unit_content
  unit_content="[Unit]
Description=PanelXray Universal License Push-Sync Agent (127.0.0.1:9444)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment="HOME=/root"
Environment="COMPOSER_HOME=/root/.config/composer"
ExecStart=/usr/bin/python3 ${PANELXRAY_AGENT_SCRIPT}
KillMode=process
Restart=always
RestartSec=3
NoNewPrivileges=false

[Install]
WantedBy=multi-user.target
"

  local unit_changed=0
  if [[ ! -f "$unit_file" ]] || [[ "$(cat "$unit_file" 2>/dev/null)" != "${unit_content%$'\n'}" ]]; then
    panelxray_chattr_safe -i "$unit_file"
    printf '%s' "$unit_content" > "$unit_file"
    chown root:root "$unit_file" 2>/dev/null || true
    chmod 644 "$unit_file" 2>/dev/null || true
    panelxray_chattr_safe +i "$unit_file"
    unit_changed=1
  fi

  if command -v systemctl >/dev/null 2>&1; then
    if [[ "$unit_changed" -eq 1 ]]; then
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    systemctl enable panelxray-sync-agent.service >/dev/null 2>&1 || true
    if [[ "$unit_changed" -eq 1 || -n "$src_script" ]]; then
      systemctl restart panelxray-sync-agent.service >/dev/null 2>&1 || true
    elif ! systemctl is-active --quiet panelxray-sync-agent.service 2>/dev/null; then
      systemctl start panelxray-sync-agent.service >/dev/null 2>&1 || true
    fi
  fi

  panelxray_ensure_nginx_push_route
}

panelxray_json_get() {
  local json_str="$1"
  local dot_path="$2"
  local out=""
  if command -v python3 >/dev/null 2>&1 && python3 -c "import json" >/dev/null 2>&1; then
    out="$(PX_JSON="$json_str" PX_PATH="$dot_path" python3 - <<'PYEOF' 2>/dev/null || true
import json, os
try:
    data = json.loads(os.environ.get("PX_JSON", ""))
    cur = data
    for part in os.environ.get("PX_PATH", "").split("."):
        if isinstance(cur, dict) and part in cur:
            cur = cur[part]
        else:
            cur = ""
            break
    if isinstance(cur, bool):
        print("true" if cur else "false")
    elif cur is None:
        print("")
    else:
        print(str(cur))
except Exception:
    print("")
PYEOF
)"
    printf '%s' "$out"
    return 0
  fi
  if command -v php >/dev/null 2>&1; then
    out="$(PX_JSON="$json_str" PX_PATH="$dot_path" php -r '
      $d = json_decode(getenv("PX_JSON"), true);
      $cur = $d;
      foreach (explode(".", getenv("PX_PATH")) as $p) {
        if (is_array($cur) && array_key_exists($p, $cur)) { $cur = $cur[$p]; }
        else { $cur = ""; break; }
      }
      if (is_bool($cur)) echo $cur ? "true" : "false";
      elseif ($cur === null) echo "";
      else echo (string) $cur;
    ' 2>/dev/null || true)"
    printf '%s' "$out"
    return 0
  fi
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json_str" | jq -r ".${dot_path} // empty" 2>/dev/null || true
    return 0
  fi
}

panelxray_verify_signature_files() {
  local pub_file="$1"
  local b64_file="$2"
  local sig_file="$3"
  [[ -r "$pub_file" && -r "$b64_file" && -r "$sig_file" ]] || return 1

  local tmp_dir tmp_json tmp_sig rc=1
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/px-verify.XXXXXX")"
  tmp_json="${tmp_dir}/payload.json"
  tmp_sig="${tmp_dir}/payload.sig"

  if base64 -d "$b64_file" > "$tmp_json" 2>/dev/null && base64 -d "$sig_file" > "$tmp_sig" 2>/dev/null; then
    if openssl dgst -sha256 -verify "$pub_file" -signature "$tmp_sig" "$tmp_json" >/dev/null 2>&1; then
      rc=0
    fi
  fi

  rm -rf "$tmp_dir" 2>/dev/null || true
  return "$rc"
}

panelxray_store_lease() {
  local payload_b64="$1"
  local sig_b64="$2"
  local pub_pem="${3:-}"

  mkdir -p "$PANELXRAY_LICENSE_DIR"
  if [[ -n "$pub_pem" ]]; then
    panelxray_chattr_safe -i "$PANELXRAY_PUB_FILE"
    printf '%s\n' "$pub_pem" > "$PANELXRAY_PUB_FILE"
    chmod 644 "$PANELXRAY_PUB_FILE" 2>/dev/null || true
    panelxray_chattr_safe +i "$PANELXRAY_PUB_FILE"
  fi

  local tmp_b64 tmp_sig
  tmp_b64="$(mktemp "${TMPDIR:-/tmp}/px-lease-b64.XXXXXX")"
  tmp_sig="$(mktemp "${TMPDIR:-/tmp}/px-lease-sig.XXXXXX")"
  printf '%s' "$payload_b64" > "$tmp_b64"
  printf '%s' "$sig_b64" > "$tmp_sig"

  if ! panelxray_verify_signature_files "$PANELXRAY_PUB_FILE" "$tmp_b64" "$tmp_sig"; then
    rm -f "$tmp_b64" "$tmp_sig"
    return 1
  fi

  mv -f "$tmp_b64" "$PANELXRAY_LEASE_B64"
  mv -f "$tmp_sig" "$PANELXRAY_LEASE_SIG"
  chmod 644 "$PANELXRAY_LEASE_B64" "$PANELXRAY_LEASE_SIG" 2>/dev/null || true
  rm -f "$PANELXRAY_REVOKED_FLAG" 2>/dev/null || true
  return 0
}

panelxray_verify_lease() {
  PANELXRAY_LICENSE_STATUS="INVALID"
  PANELXRAY_LICENSE_LABEL="Unknown"
  PANELXRAY_LICENSE_EXPIRY="Unknown"
  PANELXRAY_LICENSE_WATERMARK=""
  PANELXRAY_LICENSE_DAYS_LEFT="0"
  PANELXRAY_LICENSE_ERROR=""

  if [[ -f "$PANELXRAY_REVOKED_FLAG" ]]; then
    PANELXRAY_LICENSE_STATUS="REVOKED"
    PANELXRAY_LICENSE_ERROR="$(cat "$PANELXRAY_REVOKED_FLAG" 2>/dev/null || echo 'Lisensi dicabut atau kadaluarsa.')"
    return 1
  fi

  if [[ ! -r "$PANELXRAY_PUB_FILE" || ! -r "$PANELXRAY_LEASE_B64" || ! -r "$PANELXRAY_LEASE_SIG" ]]; then
    PANELXRAY_LICENSE_STATUS="MISSING"
    PANELXRAY_LICENSE_ERROR="File lisensi ECDSA tidak ditemukan. Jalankan: panelxray-license-sync activate"
    return 1
  fi

  if ! panelxray_verify_signature_files "$PANELXRAY_PUB_FILE" "$PANELXRAY_LEASE_B64" "$PANELXRAY_LEASE_SIG"; then
    PANELXRAY_LICENSE_STATUS="TAMPERED"
    PANELXRAY_LICENSE_ERROR="Tanda tangan kriptografi ECDSA P-256 lisensi tidak valid."
    return 1
  fi

  local payload_json
  payload_json="$(base64 -d "$PANELXRAY_LEASE_B64" 2>/dev/null || true)"
  if [[ -z "$payload_json" ]]; then
    PANELXRAY_LICENSE_STATUS="INVALID"
    PANELXRAY_LICENSE_ERROR="Payload lease kosong."
    return 1
  fi

  local lease_machine local_machine lease_status lease_until_ts expires_ts now_ts
  lease_machine="$(panelxray_json_get "$payload_json" "machine_id_hash")"
  local_machine="$(panelxray_machine_id)"
  lease_status="$(panelxray_json_get "$payload_json" "status")"
  lease_until_ts="$(panelxray_json_get "$payload_json" "lease_until_ts")"
  expires_ts="$(panelxray_json_get "$payload_json" "expires_ts")"
  PANELXRAY_LICENSE_LABEL="$(panelxray_json_get "$payload_json" "label")"
  PANELXRAY_LICENSE_EXPIRY="$(panelxray_json_get "$payload_json" "expires_at")"
  PANELXRAY_LICENSE_WATERMARK="$(panelxray_json_get "$payload_json" "watermark_code")"
  now_ts="$(date -u +%s)"

  if [[ "$lease_status" != "active" ]]; then
    PANELXRAY_LICENSE_STATUS="REVOKED"
    PANELXRAY_LICENSE_ERROR="Status lisensi: ${lease_status}"
    return 1
  fi

  if [[ -n "$lease_machine" && "$lease_machine" != "$local_machine" ]]; then
    PANELXRAY_LICENSE_STATUS="MACHINE_MISMATCH"
    PANELXRAY_LICENSE_ERROR="Identitas mesin VPS tidak cocok dengan lisensi."
    return 1
  fi

  if [[ -n "$expires_ts" && "$expires_ts" != "0" && "$now_ts" -gt "$expires_ts" ]]; then
    PANELXRAY_LICENSE_STATUS="EXPIRED"
    PANELXRAY_LICENSE_ERROR="Masa aktif lisensi sudah habis."
    return 1
  fi

  if [[ -z "$lease_until_ts" || "$now_ts" -gt "$lease_until_ts" ]]; then
    PANELXRAY_LICENSE_STATUS="LEASE_EXPIRED"
    PANELXRAY_LICENSE_ERROR="Grace period offline 72 jam habis. Jalankan: panelxray-license-sync refresh"
    return 1
  fi

  PANELXRAY_LICENSE_STATUS="ACTIVE"
  if [[ -z "$expires_ts" || "$expires_ts" == "0" ]]; then
    PANELXRAY_LICENSE_EXPIRY="Lifetime"
    PANELXRAY_LICENSE_DAYS_LEFT="Lifetime"
  else
    PANELXRAY_LICENSE_EXPIRY="${PANELXRAY_LICENSE_EXPIRY%%T*}"
    PANELXRAY_LICENSE_DAYS_LEFT="$(((expires_ts - now_ts) / 86400))"
  fi

  return 0
}

panelxray_require_license() {
  if panelxray_verify_lease; then
    return 0
  fi

  local red='\033[0;31m'
  local nc='\033[0m'
  echo -e "${red}==========================================================${nc}" >&2
  echo -e "${red}       AKSES DITOLAK — LISENSI PANELXRAY TIDAK AKTIF      ${nc}" >&2
  echo -e "${red}==========================================================${nc}" >&2
  echo -e "  Status : ${PANELXRAY_LICENSE_STATUS:-INVALID}" >&2
  echo -e "  Detail : ${PANELXRAY_LICENSE_ERROR:-Lisensi tidak valid atau telah dicabut.}" >&2
  echo -e "" >&2
  echo -e "  Untuk menyegarkan atau mengaktifkan ulang lisensi:" >&2
  echo -e "    panelxray-license-sync refresh" >&2
  echo -e "    panelxray-license-sync activate" >&2
  echo -e "${red}==========================================================${nc}" >&2
  exit 1
}

panelxray_enforce_hard_lock() {
  local reason="${1:-Lisensi PanelXray dicabut atau kadaluarsa.}"
  mkdir -p "$PANELXRAY_LICENSE_DIR"
  printf '%s\n' "$reason" > "$PANELXRAY_REVOKED_FLAG"
  chmod 644 "$PANELXRAY_REVOKED_FLAG" 2>/dev/null || true
  date -u +%Y-%m-%dT%H:%M:%SZ > "$PANELXRAY_HARDLOCK_FLAG" 2>/dev/null || true
  chmod 644 "$PANELXRAY_HARDLOCK_FLAG" 2>/dev/null || true

  if command -v systemctl >/dev/null 2>&1; then
    local svc
    # Stop tunnel & bot services immediately; keep sshd, nginx, php-fpm, and vpn-bridge alive for recovery UI
    for svc in xray kyt ws dropbear panelxray-dns-mux slowdns-hc dnstt-server vmip vlip trip ssip sship; do
      systemctl stop "${svc}.service" >/dev/null 2>&1 || true
    done
  fi
}

panelxray_release_hard_lock() {
  rm -f "$PANELXRAY_REVOKED_FLAG" 2>/dev/null || true
  if [[ -f "$PANELXRAY_HARDLOCK_FLAG" ]]; then
    rm -f "$PANELXRAY_HARDLOCK_FLAG" 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
      local svc
      for svc in xray ws dropbear vmip vlip trip ssip sship; do
        if [[ -f "/etc/systemd/system/${svc}.service" || -f "/lib/systemd/system/${svc}.service" || -f "/usr/lib/systemd/system/${svc}.service" ]]; then
          systemctl reset-failed "${svc}.service" >/dev/null 2>&1 || true
          systemctl start "${svc}.service" >/dev/null 2>&1 || true
        fi
      done
      if [[ -s /usr/bin/kyt/var.txt ]] && [[ -f /etc/systemd/system/kyt.service || -f /lib/systemd/system/kyt.service ]]; then
        systemctl reset-failed kyt.service >/dev/null 2>&1 || true
        systemctl start kyt.service >/dev/null 2>&1 || true
      fi
      for svc in dnstt-server slowdns-hc panelxray-dns-mux; do
        if [[ -f "/etc/systemd/system/${svc}.service" || -f "/lib/systemd/system/${svc}.service" ]] && systemctl is-enabled --quiet "${svc}.service" 2>/dev/null; then
          systemctl reset-failed "${svc}.service" >/dev/null 2>&1 || true
          systemctl start "${svc}.service" >/dev/null 2>&1 || true
        fi
      done
    fi
  fi
}

panelxray_ensure_license_cron() {
  [[ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]] || return 0
  local cron_file="/etc/cron.d/panelxray-license"
  local expected_line='* * * * * root flock -n /run/panelxray-license-sync.lock /usr/local/sbin/panelxray-license-sync refresh >/dev/null 2>&1'
  local changed=0

  if [[ ! -f "$cron_file" ]] || ! grep -Fq "$expected_line" "$cron_file" 2>/dev/null; then
    mkdir -p /etc/cron.d 2>/dev/null || true
    panelxray_chattr_safe -i "$cron_file"
    cat > "$cron_file" <<'CRONEOF'
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
* * * * * root flock -n /run/panelxray-license-sync.lock /usr/local/sbin/panelxray-license-sync refresh >/dev/null 2>&1
CRONEOF
    chown root:root "$cron_file" 2>/dev/null || true
    chmod 644 "$cron_file" 2>/dev/null || true
    panelxray_chattr_safe +i "$cron_file"
    changed=1
  fi

  if command -v systemctl >/dev/null 2>&1; then
    local cron_svc=""
    if systemctl list-unit-files cron.service >/dev/null 2>&1 && systemctl status cron.service >/dev/null 2>&1 || [[ -f /lib/systemd/system/cron.service || -f /usr/lib/systemd/system/cron.service ]]; then
      cron_svc="cron"
    elif [[ -f /lib/systemd/system/crond.service || -f /usr/lib/systemd/system/crond.service ]]; then
      cron_svc="crond"
    fi
    if [[ -n "$cron_svc" ]]; then
      if ! systemctl is-active --quiet "$cron_svc" 2>/dev/null; then
        systemctl enable --now "$cron_svc" >/dev/null 2>&1 || true
      elif [[ "$changed" -eq 1 ]]; then
        systemctl reload "$cron_svc" >/dev/null 2>&1 || systemctl restart "$cron_svc" >/dev/null 2>&1 || true
      fi
    fi
  fi

  # Also self-heal push-sync agent on first upgrade from older cek-update releases
  if [[ ! -f /etc/systemd/system/panelxray-sync-agent.service ]] || ! systemctl is-active --quiet panelxray-sync-agent.service 2>/dev/null; then
    panelxray_ensure_push_agent >/dev/null 2>&1 || true
  fi
}

panelxray_install_ssh_profile_hook() {
  [[ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]] || return 0
  mkdir -p /etc/profile.d 2>/dev/null || true
  panelxray_chattr_safe -i /etc/profile.d/panelxray-license.sh
  cat > /etc/profile.d/panelxray-license.sh <<'PROFEOF'
# PanelXray Interactive SSH Login License Checker (never exits SSH shell so root recovery always works)
case "$-" in
  *i*) ;;
  *) return 0 2>/dev/null || exit 0 ;;
esac

if [ -r /usr/local/lib/panelxray/license.sh ]; then
  # shellcheck disable=SC1091
  . /usr/local/lib/panelxray/license.sh
  if [ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]; then
    panelxray_ensure_license_cron >/dev/null 2>&1 || true
    panelxray_live_check_fast >/dev/null 2>&1 || true
  fi
  if ! panelxray_verify_lease; then
    export PANELXRAY_SSH_LOCKED=1
    printf '\033[0;31m==========================================================\033[0m\n'
    printf '\033[0;31m       LISENSI PANELXRAY TIDAK AKTIF / HARD-LOCK          \033[0m\n'
    printf '\033[0;31m==========================================================\033[0m\n'
    printf '  Status : %s\n' "${PANELXRAY_LICENSE_STATUS:-INVALID}"
    printf '  Detail : %s\n' "${PANELXRAY_LICENSE_ERROR:-Lisensi tidak aktif.}"
    printf '\n'
    printf '  Jalankan perintah berikut untuk menyegarkan / aktivasi ulang:\n'
    printf '    panelxray-license-sync refresh\n'
    printf '    panelxray-license-sync activate\n'
    printf '\033[0;31m==========================================================\033[0m\n'
  else
    export PANELXRAY_SSH_LOCKED=0
  fi
fi
PROFEOF
  chown root:root /etc/profile.d/panelxray-license.sh 2>/dev/null || true
  chmod 644 /etc/profile.d/panelxray-license.sh 2>/dev/null || true
  panelxray_chattr_safe +i /etc/profile.d/panelxray-license.sh
}

panelxray_live_check_fast() {
  [[ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]] || return 0
  panelxray_load_env
  [[ -n "${PANELXRAY_LICENSE_KEY:-}" ]] || return 0

  local cur_ver rc=0
  cur_ver="$(cat /etc/kyt/panelxray-revision 2>/dev/null || echo '')"
  if command -v flock >/dev/null 2>&1; then
    (
      flock -n 9 || exit 0
      PANELXRAY_CURL_MAX_TIME=4 panelxray_heartbeat "$cur_ver" >/dev/null 2>&1
    ) 9>/run/panelxray-license-sync.lock || rc=$?
  else
    PANELXRAY_CURL_MAX_TIME=4 panelxray_heartbeat "$cur_ver" >/dev/null 2>&1 || rc=$?
  fi
  return "$rc"
}

panelxray_api_post() {
  local endpoint="$1"
  local json_body="$2"
  panelxray_load_env
  local url="${PANELXRAY_API_BASE}${endpoint}"
  local max_t="${PANELXRAY_CURL_MAX_TIME:-15}"
  curl -sS --connect-timeout 3 --max-time "$max_t" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    -X POST \
    -d "$json_body" \
    "$url" 2>/dev/null || true
}

panelxray_activate() {
  local api_base="${1:-}"
  local lic_key="${2:-}"
  local panel_ver="${3:-2.0}"

  panelxray_load_env
  [[ -n "$api_base" ]] && PANELXRAY_API_BASE="${api_base%/}"
  [[ -n "$lic_key" ]] && PANELXRAY_LICENSE_KEY="$lic_key"

  if [[ -z "$PANELXRAY_LICENSE_KEY" ]]; then
    PANELXRAY_LAST_ERROR="License key kosong."
    return 1
  fi

  local mid body resp ok msg p_b64 s_b64 pub_pem p_dom p_ready p_sec
  mid="$(panelxray_machine_id)"
  p_dom="$(panelxray_detect_panel_domain)"
  p_ready="$(panelxray_is_push_agent_ready)"
  body="{\"license_key\":\"${PANELXRAY_LICENSE_KEY}\",\"machine_id_hash\":\"${mid}\",\"panel_version\":\"${panel_ver}\",\"panel_domain\":\"${p_dom}\",\"push_agent_ready\":${p_ready}}"
  resp="$(panelxray_api_post "/api/v1/panel-license/activate" "$body")"
  ok="$(panelxray_json_get "$resp" "ok")"

  if [[ "$ok" != "true" ]]; then
    msg="$(panelxray_json_get "$resp" "message")"
    PANELXRAY_LAST_ERROR="${msg:-Gagal terhubung ke server lisensi (${PANELXRAY_API_BASE}).}"
    return 1
  fi

  p_b64="$(panelxray_json_get "$resp" "lease.payload_b64")"
  s_b64="$(panelxray_json_get "$resp" "lease.signature_b64")"
  pub_pem="$(panelxray_json_get "$resp" "public_key_pem")"
  p_sec="$(panelxray_json_get "$resp" "push_secret")"

  panelxray_save_env "$PANELXRAY_API_BASE" "$PANELXRAY_LICENSE_KEY"
  if ! panelxray_store_lease "$p_b64" "$s_b64" "$pub_pem"; then
    PANELXRAY_LAST_ERROR="Verifikasi tanda tangan ECDSA P-256 gagal."
    return 1
  fi
  [[ -n "$p_sec" ]] && panelxray_store_push_secret "$p_sec"
  panelxray_release_hard_lock

  PANELXRAY_WATERMARK="$(panelxray_json_get "$resp" "license.watermark_code")"
  PANELXRAY_LABEL="$(panelxray_json_get "$resp" "license.label")"
  PANELXRAY_EXPIRY="$(panelxray_json_get "$resp" "license.expires_at")"
  PANELXRAY_REL_VERSION="$(panelxray_json_get "$resp" "release.version")"
  PANELXRAY_REL_URL="$(panelxray_json_get "$resp" "release.download_url")"
  PANELXRAY_REL_ENC_SHA256="$(panelxray_json_get "$resp" "release.enc_sha256")"
  PANELXRAY_REL_PLAIN_SHA256="$(panelxray_json_get "$resp" "release.plain_sha256")"
  PANELXRAY_REL_DECRYPT_KEY="$(panelxray_json_get "$resp" "release.decrypt_key")"
  PANELXRAY_REL_MANIFEST_B64="$(panelxray_json_get "$resp" "release.manifest.payload_b64")"
  PANELXRAY_REL_MANIFEST_SIG="$(panelxray_json_get "$resp" "release.manifest.signature_b64")"

  echo "$PANELXRAY_LABEL" >/usr/bin/user 2>/dev/null || true
  echo "$PANELXRAY_EXPIRY" >/usr/bin/e 2>/dev/null || true
  chmod 644 /usr/bin/user /usr/bin/e 2>/dev/null || true
  return 0
}

panelxray_heartbeat() {
  local panel_ver="${1:-}"
  local tamper_list="${2:-}"
  panelxray_load_env
  if [[ -z "$PANELXRAY_LICENSE_KEY" ]]; then
    return 1
  fi

  local mid body resp ok code msg p_b64 s_b64 p_dom p_ready p_sec m_ver m_b64 m_sig tamper_json
  mid="$(panelxray_machine_id)"
  p_dom="$(panelxray_detect_panel_domain)"
  p_ready="$(panelxray_is_push_agent_ready)"
  m_ver="$(panelxray_manifest_version)"
  tamper_json="[]"
  if [[ -n "$tamper_list" ]] && command -v python3 >/dev/null 2>&1; then
    tamper_json="$(PX_TAMP="$tamper_list" python3 - <<'PYEOF' 2>/dev/null || echo '[]'
import json, os
items = [ln.strip() for ln in os.environ.get("PX_TAMP", "").splitlines() if ln.strip()][:25]
print(json.dumps(items))
PYEOF
)"
  fi
  body="{\"license_key\":\"${PANELXRAY_LICENSE_KEY}\",\"machine_id_hash\":\"${mid}\",\"panel_version\":\"${panel_ver}\",\"panel_domain\":\"${p_dom}\",\"push_agent_ready\":${p_ready},\"manifest_version\":\"${m_ver}\",\"tamper_files\":${tamper_json}}"
  resp="$(panelxray_api_post "/api/v1/panel-license/heartbeat" "$body")"
  if [[ -z "$resp" ]]; then
    # Server unreachable — keep offline grace period intact
    return 2
  fi

  ok="$(panelxray_json_get "$resp" "ok")"
  if [[ "$ok" == "true" ]]; then
    p_b64="$(panelxray_json_get "$resp" "lease.payload_b64")"
    s_b64="$(panelxray_json_get "$resp" "lease.signature_b64")"
    p_sec="$(panelxray_json_get "$resp" "push_secret")"
    m_b64="$(panelxray_json_get "$resp" "manifest.payload_b64")"
    m_sig="$(panelxray_json_get "$resp" "manifest.signature_b64")"
    panelxray_store_lease "$p_b64" "$s_b64" "" || return 1
    [[ -n "$p_sec" ]] && panelxray_store_push_secret "$p_sec"
    if [[ -n "$m_b64" && -n "$m_sig" ]]; then
      if panelxray_store_manifest "$m_b64" "$m_sig"; then
        panelxray_lock_immutable_files >/dev/null 2>&1 || true
      fi
    fi
    if [[ -z "$tamper_list" ]]; then
      panelxray_release_hard_lock
    fi
    return 0
  fi

  code="$(panelxray_json_get "$resp" "code")"
  msg="$(panelxray_json_get "$resp" "message")"
  if [[ -z "$code" ]]; then
    # Non-JSON / 5xx maintenance response — preserve offline grace period
    return 2
  fi

  case "$code" in
    license_revoked|license_suspended|license_expired|ip_mismatch|machine_mismatch|license_not_found)
      panelxray_enforce_hard_lock "${msg:-Lisensi tidak aktif (${code})}"
      ;;
  esac
  PANELXRAY_LAST_ERROR="${msg:-Heartbeat gagal (${code})}"
  return 1
}

panelxray_inject_watermark() {
  local extract_dir="$1"
  local wm_code="${2:-}"
  local rel_ver="${3:-unknown}"
  [[ -z "$wm_code" ]] && return 0

  mkdir -p "$PANELXRAY_LICENSE_DIR"
  cat > "$PANELXRAY_BUILD_META" <<EOF
WATERMARK=${wm_code}
VERSION=${rel_ver}
INSTALLED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
  chmod 644 "$PANELXRAY_BUILD_META" 2>/dev/null || true

  if [[ -d "${extract_dir}/limit/webpanel-mvc/config" ]]; then
    cat > "${extract_dir}/limit/webpanel-mvc/config/panel_build.php" <<EOF
<?php

return [
    'version' => '${rel_ver}',
    'watermark' => '${wm_code}',
    'installed_at' => '$(date -u +%Y-%m-%dT%H:%M:%SZ)',
];
EOF
  fi
}

panelxray_fetch_and_decrypt_release() {
  local target_dir="$1"
  local requested_version="${2:-}"

  panelxray_load_env
  if [[ -z "$PANELXRAY_LICENSE_KEY" ]]; then
    PANELXRAY_LAST_ERROR="License key belum dikonfigurasi di ${PANELXRAY_ENV_FILE}."
    return 1
  fi

  local rel_url="${PANELXRAY_REL_URL:-}"
  local rel_ver="${PANELXRAY_REL_VERSION:-}"
  local enc_sha="${PANELXRAY_REL_ENC_SHA256:-}"
  local plain_sha="${PANELXRAY_REL_PLAIN_SHA256:-}"
  local dec_key="${PANELXRAY_REL_DECRYPT_KEY:-}"
  local wm_code="${PANELXRAY_WATERMARK:-}"

  if [[ -z "$rel_url" || -z "$dec_key" || -n "$requested_version" ]]; then
    local mid body resp ok msg p_b64 s_b64
    mid="$(panelxray_machine_id)"
    body="{\"license_key\":\"${PANELXRAY_LICENSE_KEY}\",\"machine_id_hash\":\"${mid}\",\"version\":\"${requested_version}\"}"
    resp="$(panelxray_api_post "/api/v1/panel-license/release-key" "$body")"
    ok="$(panelxray_json_get "$resp" "ok")"
    if [[ "$ok" != "true" ]]; then
      msg="$(panelxray_json_get "$resp" "message")"
      PANELXRAY_LAST_ERROR="${msg:-Gagal meminta kunci dekripsi rilis dari server lisensi.}"
      return 1
    fi
    p_b64="$(panelxray_json_get "$resp" "lease.payload_b64")"
    s_b64="$(panelxray_json_get "$resp" "lease.signature_b64")"
    [[ -n "$p_b64" && -n "$s_b64" && -r "$PANELXRAY_PUB_FILE" ]] && panelxray_store_lease "$p_b64" "$s_b64" "" || true
    rel_ver="$(panelxray_json_get "$resp" "release.version")"
    rel_url="$(panelxray_json_get "$resp" "release.download_url")"
    enc_sha="$(panelxray_json_get "$resp" "release.enc_sha256")"
    plain_sha="$(panelxray_json_get "$resp" "release.plain_sha256")"
    dec_key="$(panelxray_json_get "$resp" "release.decrypt_key")"
    wm_code="$(panelxray_json_get "$resp" "license.watermark_code")"
    PANELXRAY_REL_MANIFEST_B64="$(panelxray_json_get "$resp" "release.manifest.payload_b64")"
    PANELXRAY_REL_MANIFEST_SIG="$(panelxray_json_get "$resp" "release.manifest.signature_b64")"
  fi

  if [[ -z "$rel_url" || -z "$dec_key" ]]; then
    PANELXRAY_LAST_ERROR="Metadata rilis terenkripsi belum lengkap di server lisensi."
    return 1
  fi

  local work_dir enc_file tar_file actual_enc_sha actual_plain_sha
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/panelxray-dec.XXXXXX")"
  enc_file="${work_dir}/release.tar.gz.enc"
  tar_file="${work_dir}/release.tar.gz"

  if ! curl -fsSL --max-time 180 -o "$enc_file" "$rel_url"; then
    rm -rf "$work_dir"
    unset dec_key PANELXRAY_REL_DECRYPT_KEY
    PANELXRAY_LAST_ERROR="Gagal mengunduh paket terenkripsi dari ${rel_url}"
    return 1
  fi

  if [[ -n "$enc_sha" ]]; then
    actual_enc_sha="$(panelxray_sha256_file "$enc_file")"
    if [[ "${actual_enc_sha,,}" != "${enc_sha,,}" ]]; then
      rm -rf "$work_dir"
      unset dec_key PANELXRAY_REL_DECRYPT_KEY
      PANELXRAY_LAST_ERROR="SHA-256 paket .enc tidak cocok (expected ${enc_sha}, got ${actual_enc_sha})."
      return 1
    fi
  fi

  if ! PANELXRAY_DEC_KEY="$dec_key" openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -salt \
    -in "$enc_file" -out "$tar_file" -pass env:PANELXRAY_DEC_KEY 2>/dev/null; then
    rm -rf "$work_dir"
    unset dec_key PANELXRAY_REL_DECRYPT_KEY
    PANELXRAY_LAST_ERROR="Dekripsi paket rilis AES-256 gagal (kunci tidak cocok atau file rusak)."
    return 1
  fi
  unset dec_key PANELXRAY_REL_DECRYPT_KEY

  if [[ -n "$plain_sha" ]]; then
    actual_plain_sha="$(panelxray_sha256_file "$tar_file")"
    if [[ "${actual_plain_sha,,}" != "${plain_sha,,}" ]]; then
      rm -rf "$work_dir"
      PANELXRAY_LAST_ERROR="SHA-256 arsip hasil dekripsi tidak cocok."
      return 1
    fi
  fi

  mkdir -p "$target_dir"
  if ! tar -xzf "$tar_file" -C "$target_dir"; then
    rm -rf "$work_dir"
    PANELXRAY_LAST_ERROR="Gagal mengekstrak arsip rilis."
    return 1
  fi

  rm -rf "$work_dir"
  panelxray_inject_watermark "$target_dir" "$wm_code" "$rel_ver"
  PANELXRAY_DECRYPTED_VERSION="$rel_ver"
  # Unlock immutable files early so even older in-memory cek-update scripts can overwrite cleanly
  panelxray_unlock_immutable_files >/dev/null 2>&1 || true
  return 0
}
