#!/usr/bin/env bash
# remote-provision.sh — runs INSIDE the guest. Native build: real
# Python/Flask services managed by systemd, no Docker. The app itself
# is unchanged -- app.py (0.0.0.0:5000, published) and diag.py
# (127.0.0.1:5001, loopback-only -- reachable only via app.py's own
# SSRF-vulnerable /preview, exactly as faithfully as the Docker version
# where it was simply never published) both still read CTF_SECRET from
# the environment. Entirely self-contained; idempotent.
set -euo pipefail

: "${RELEASE_SECRET:?RELEASE_SECRET must be passed in (never hardcode it here -- this script is public)}"
DOCKWORKER_PASSWORD="H@rb0rNight92"   # only ever disclosed via the pcap (flag 8)

echo "== Python venv + deps =="
sudo mkdir -p /opt/venv
sudo python3 -m venv /opt/venv
sudo /opt/venv/bin/pip install -q --no-cache-dir --retries 10 --timeout 120 \
    flask==3.1.0 pyjwt==2.9.0 requests==2.32.3 scapy==2.6.1

echo "== Service account for app.py/diag.py (neither should run as root) =="
# Both services have no-sanitization raw file reads (reports LFI,
# config/secrets.txt) and diag.py's /run is a deliberate RCE backdoor
# behind the app.py SSRF -- the flag7/flag10 chain is built around that
# RCE landing as a low-privilege foothold, then needing the separate
# setcap cap_setuid+ep misconfig on python3 (flag10) to actually reach
# root. Running the services as root themselves skips that second step
# entirely.
sudo id -u svc >/dev/null 2>&1 || sudo useradd -r -M -s /usr/sbin/nologin svc

echo "== Laying out the app under /opt/portside/app =="
sudo mkdir -p /opt/portside/app /opt/portside/app/static /opt/portside/reports /opt/portside/config

sudo tee /opt/portside/app/static/style.css >/dev/null <<'CSS_EOF'
:root {
  --bg: #f3f4f6;
  --surface: #ffffff;
  --border: #d7dbe0;
  --text: #1f2733;
  --text-muted: #5b6472;
  --brand: #3b4f63;
  --brand-dark: #2a3847;
  --ok-bg: #e6f4ea; --ok-fg: #1e7a46;
  --warn-bg: #fdf3dc; --warn-fg: #8a6100;
  --err-bg: #fbe8e7; --err-fg: #a32f27;
  --radius: 6px;
}
* { box-sizing: border-box; }
body {
  margin: 0;
  background: var(--bg);
  color: var(--text);
  font-family: system-ui, -apple-system, "Segoe UI", Helvetica, Arial, sans-serif;
  font-size: 14px;
  line-height: 1.55;
}
a { color: var(--brand); text-decoration: none; }
a:hover { text-decoration: underline; }
header.site-header { background: var(--brand); color: #fff; padding: 14px 24px; }
header.site-header .header-inner { max-width: 880px; margin: 0 auto; display: flex; align-items: center; gap: 10px; }
header.site-header .brand { font-weight: 700; font-size: 16px; color: #fff; letter-spacing: 0.2px; }
header.site-header .brand::before {
  content: ""; display: inline-block; width: 18px; height: 18px; margin-right: 8px;
  border-radius: 4px; background: linear-gradient(135deg, #ffffff88, #ffffff22); vertical-align: -3px;
}
header.site-header .tag { font-size: 12px; color: #d8e1ea; margin-left: auto; }
main { max-width: 880px; margin: 32px auto; padding: 0 24px; }
h1 { font-size: 22px; margin: 0 0 6px; }
h2 { font-size: 15px; margin: 24px 0 8px; }
.meta { color: var(--text-muted); margin: 0 0 18px; }
.card { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); padding: 16px 20px; margin-bottom: 16px; }
table.ops-table { width: 100%; border-collapse: collapse; background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); overflow: hidden; }
table.ops-table th, table.ops-table td { text-align: left; padding: 10px 14px; border-bottom: 1px solid var(--border); font-size: 13px; }
table.ops-table th { color: var(--text-muted); font-weight: 600; background: #eef0f3; }
table.ops-table tr:last-child td { border-bottom: none; }
.pill { display: inline-block; padding: 2px 10px; border-radius: 999px; font-size: 12px; font-weight: 600; }
.pill-ok { background: var(--ok-bg); color: var(--ok-fg); }
.pill-warn { background: var(--warn-bg); color: var(--warn-fg); }
.pill-err { background: var(--err-bg); color: var(--err-fg); }
code { background: #eceff2; border-radius: 4px; padding: 2px 6px; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12.5px; }
pre { background: #eceff2; border: 1px solid var(--border); border-radius: var(--radius); padding: 12px 14px; overflow-x: auto; white-space: pre-wrap; word-break: break-word; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12.5px; }
ul.file-list, ul.link-list { list-style: none; margin: 0; padding: 0; }
ul.file-list li, ul.link-list li { display: flex; justify-content: space-between; align-items: center; padding: 10px 0; border-bottom: 1px solid var(--border); }
ul.file-list li:last-child, ul.link-list li:last-child { border-bottom: none; }
.desc { color: var(--text-muted); font-size: 13px; }

/* Portside-specific: API-docs sidebar layout */
.docs-layout { display: flex; gap: 24px; align-items: flex-start; }
.docs-sidebar {
  width: 160px; flex-shrink: 0; background: var(--surface); border: 1px solid var(--border);
  border-radius: var(--radius); padding: 14px 16px; font-size: 13px;
}
.docs-sidebar .sidebar-title { color: var(--text-muted); font-size: 11px; text-transform: uppercase; letter-spacing: 0.04em; margin-bottom: 8px; }
.docs-sidebar ul { list-style: none; margin: 0; padding: 0; }
.docs-sidebar li { padding: 4px 0; }
.docs-main { flex: 1; min-width: 0; }
table.ops-table td code { white-space: nowrap; }
CSS_EOF

sudo tee /opt/portside/app/generate_flags.py >/dev/null <<'PY_EOF'
import hmac
import hashlib

BOX_ID = "intermediate-portside"


def flag_for(secret: str, n: int) -> str:
    digest = hmac.new(secret.encode(), f"{BOX_ID}:{n}".encode(), hashlib.sha256).hexdigest()
    return f"HLC{{{digest[:10]}}}"
PY_EOF

sudo tee /opt/portside/app/app.py >/dev/null <<'PY_EOF'
import os
import jwt
import requests
from flask import Flask, request, jsonify, Response

from generate_flags import flag_for

SECRET = os.environ["CTF_SECRET"]
JWT_SECRET = "letmein"
INTERNAL_API_TOKEN = "diag-9f3a-internal"

app = Flask(__name__)
app.debug = True


def flag(n):
    return flag_for(SECRET, n)


def require_role(role):
    auth = request.headers.get("Authorization", "")
    if not auth.startswith("Bearer "):
        return None
    token = auth[len("Bearer "):]
    try:
        payload = jwt.decode(token, JWT_SECRET, algorithms=["HS256"])
    except Exception:
        return None
    if payload.get("role") != role:
        return None
    return payload


@app.route("/")
def index():
    return """<!DOCTYPE html><html><head><title>Portside</title>
    <link rel="stylesheet" href="/static/style.css"></head><body>
    <header class="site-header"><div class="header-inner">
      <span class="brand">Halcyon Dynamics</span>
      <span class="tag">Portside — Logistics Operations</span>
    </div></header>
    <main>
      <h1>Portside — Halcyon Logistics</h1>
      <p class="meta">Shipment tracking and manifest portal.</p>
      <div class="card">
        <p>See <a href="/docs">API docs</a>, or request a
        <a href="/guest-token">guest token</a> to explore the API.</p>
      </div>
      <h2>Containers in transit</h2>
      <table class="ops-table">
        <tr><th>Container</th><th>Status</th><th>ETA</th></tr>
        <tr><td><code>HLCU-440192</code></td><td><span class="pill pill-ok">In transit</span></td><td>2 days</td></tr>
        <tr><td><code>HLCU-440188</code></td><td><span class="pill pill-warn">Delayed</span></td><td>5 days</td></tr>
        <tr><td><code>HLCU-440201</code></td><td><span class="pill pill-ok">In transit</span></td><td>1 day</td></tr>
      </table>
    </main>
    </body></html>"""


@app.route("/docs")
def docs():
    return f"""<!DOCTYPE html><html><head><title>Portside API Docs</title>
    <link rel="stylesheet" href="/static/style.css"></head>
    <body>
    <!-- {flag("1")} -->
    <header class="site-header"><div class="header-inner">
      <span class="brand">Halcyon Dynamics</span>
      <span class="tag">Portside — Logistics Operations</span>
    </div></header>
    <main>
      <h1>Portside API (internal)</h1>
      <p class="meta">Undocumented, unversioned, and apparently load-bearing. Handle with care.</p>
      <div class="docs-layout">
        <nav class="docs-sidebar">
          <div class="sidebar-title">Endpoints</div>
          <ul>
            <li><a href="#guest-token">guest-token</a></li>
            <li><a href="#manifest">manifest</a></li>
            <li><a href="#reports">reports</a></li>
            <li><a href="#preview">preview</a></li>
            <li><a href="#admin">admin/dashboard</a></li>
          </ul>
        </nav>
        <div class="docs-main">
          <table class="ops-table">
            <tr><th>Method</th><th>Path</th><th>Description</th></tr>
            <tr id="guest-token"><td>GET</td><td><code>/guest-token</code></td><td class="desc">issue a guest JWT</td></tr>
            <tr id="manifest"><td>GET</td><td><code>/manifest/&lt;id&gt;</code></td><td class="desc">look up a shipment manifest by numeric id</td></tr>
            <tr id="reports"><td>GET</td><td><code>/reports?file=...</code></td><td class="desc">download a named report from the reports/ folder</td></tr>
            <tr id="preview"><td>GET</td><td><code>/preview?url=...</code></td><td class="desc">preview an external label image URL before attaching it to a manifest</td></tr>
            <tr id="admin"><td>GET</td><td><code>/admin/dashboard</code></td><td class="desc">admin only (Bearer JWT, role=admin)</td></tr>
          </table>
        </div>
      </div>
    </main>
    </body></html>"""


@app.route("/guest-token")
def guest_token():
    token = jwt.encode(
        {"role": "guest", "note": flag("3")},
        JWT_SECRET,
        algorithm="HS256",
    )
    return jsonify({"token": token})


@app.route("/manifest/<manifest_id>")
def manifest(manifest_id):
    numeric_id = int(manifest_id)  # flag2: FLAG2_PLACEHOLDER
    return jsonify({"manifest_id": numeric_id, "status": "in transit"})


@app.route("/reports")
def reports():
    reports_dir = "/opt/portside/reports"
    filename = request.args.get("file", "")
    path = os.path.join(reports_dir, filename)
    try:
        with open(path, "r", errors="replace") as f:
            return Response(f.read(), mimetype="text/plain")
    except Exception as e:
        return Response(f"Could not read report: {e}", status=404, mimetype="text/plain")


@app.route("/preview")
def preview():
    url = request.args.get("url", "")
    if "localhost" in url.lower():
        return Response("Blocked: internal URLs are not allowed.", status=400)
    try:
        # Generous timeout: the RUN command this proxies to (including
        # a `su` call, which carries real PAM session-setup overhead)
        # can legitimately take several seconds on slower hardware --
        # confirmed 18s+ for a single `su` under heavy VM emulation.
        resp = requests.get(url, timeout=25)
        return Response(resp.text[:4000], mimetype="text/plain")
    except Exception as e:
        return Response(f"Fetch failed: {e}", status=502, mimetype="text/plain")


@app.route("/admin/dashboard")
def admin_dashboard():
    if not require_role("admin"):
        return Response("403 — admin JWT required.", status=403)
    return f"""<!DOCTYPE html><html><head><title>Admin</title>
    <link rel="stylesheet" href="/static/style.css"></head><body>
    <header class="site-header"><div class="header-inner">
      <span class="brand">Halcyon Dynamics</span>
      <span class="tag">Portside — Logistics Operations</span>
    </div></header>
    <main>
      <h1>Admin Dashboard <span class="pill pill-ok">admin</span></h1>
      <div class="card">
        <p>{flag("4")}</p>
      </div>
      <p>See also: <a href="/incident-capture.pcap">incident-capture.pcap</a>
      (last week's flagged traffic, forwarded by the SOC).</p>
    </main>
    </body></html>"""


@app.route("/incident-capture.pcap")
def incident_capture():
    if not require_role("admin"):
        return Response("403 — admin JWT required.", status=403)
    pcap_path = "/opt/portside/incident-capture.pcap"
    try:
        with open(pcap_path, "rb") as f:
            return Response(f.read(), mimetype="application/vnd.tcpdump.pcap")
    except Exception as e:
        return Response(f"Could not read capture: {e}", status=404)


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000)
PY_EOF

sudo tee /opt/portside/app/diag.py >/dev/null <<'PY_EOF'
import os
import subprocess

from flask import Flask, request, Response

from generate_flags import flag_for

SECRET = os.environ["CTF_SECRET"]
INTERNAL_API_TOKEN = "diag-9f3a-internal"

app = Flask(__name__)


@app.route("/status")
def status():
    return f"status: ok\nnote: {flag_for(SECRET, 6)}\n"


@app.route("/legacy")
def legacy():
    return "This endpoint was deprecated in 2021 and decommissioned. There's nothing here.\n"


@app.route("/run")
def run():
    token = request.args.get("token", "")
    if token != INTERNAL_API_TOKEN:
        return Response("403 — invalid internal token.", status=403)
    cmd = request.args.get("cmd", "echo no command given")
    try:
        out = subprocess.run(cmd, shell=True, capture_output=True, timeout=20, text=True)
        return Response(out.stdout + out.stderr, mimetype="text/plain")
    except Exception as e:
        return Response(f"error: {e}", status=500, mimetype="text/plain")


if __name__ == "__main__":
    app.run(host="127.0.0.1", port=5001)
PY_EOF

sudo tee /opt/portside/app/make_pcap.py >/dev/null <<'PY_EOF'
import sys

from scapy.all import Ether, IP, TCP, wrpcap
from generate_flags import flag_for


def build(secret: str, dockworker_password: str, out_path: str):
    flag8 = flag_for(secret, 8)
    body = (
        f"POST /internal/handoff HTTP/1.1\r\n"
        f"Host: portside-legacy.internal\r\n"
        f"Content-Type: application/x-www-form-urlencoded\r\n"
        f"\r\n"
        f"note={flag8}&dockworker_password={dockworker_password}\r\n"
    ).encode()

    pkt = (
        Ether(src="02:00:00:00:00:01", dst="02:00:00:00:00:02")
        / IP(src="10.40.0.21", dst="10.40.0.5")
        / TCP(sport=51514, dport=80, flags="PA", seq=1, ack=1)
        / body
    )
    wrpcap(out_path, [pkt])


if __name__ == "__main__":
    secret, pw, out = sys.argv[1], sys.argv[2], sys.argv[3]
    build(secret, pw, out)
    print(f"Wrote {out}")
PY_EOF

sudo tee /opt/portside/reports/manifest1.pdf >/dev/null <<'EOF'
(placeholder -- a real deployment would have an actual PDF here)
Shipment #1 manifest: 40 pallets, routed via Portside terminal 3.
EOF
sudo tee /opt/portside/reports/old_credentials.txt >/dev/null <<'EOF'
rotated out after the 2022 incident, do not bother -- these work nowhere:
ops_legacy / Sh1pment$2022
backup_svc / Portside_Backup!
EOF

echo "== Patching flag2 into app.py's own crash-line comment =="
getflag() { /opt/venv/bin/python3 -c "import sys; sys.path.insert(0,'/opt/portside/app'); from generate_flags import flag_for; print(flag_for('$RELEASE_SECRET', $1))"; }
F2=$(getflag 2)
sudo sed -i "s/FLAG2_PLACEHOLDER/$F2/" /opt/portside/app/app.py

echo "== Internal config (flag5 + the diag API token, LFI target) =="
F5=$(getflag 5)
sudo tee /opt/portside/config/secrets.txt >/dev/null <<EOF
# internal config -- not linked from anywhere, not meant to be web-reachable
INTERNAL_API_TOKEN=diag-9f3a-internal
NOTE=leftover from the 2023 migration, scheduled for deletion, nobody did
FLAG=$F5
EOF

echo "== flag7: reachable only through the diag API's command injection =="
getflag 7 | sudo tee /opt/portside/flag7.txt >/dev/null
sudo chmod 644 /opt/portside/flag7.txt

echo "== Building the incident-capture.pcap (flag8 + dockworker password) =="
sudo /opt/venv/bin/python3 /opt/portside/app/make_pcap.py "$RELEASE_SECRET" "$DOCKWORKER_PASSWORD" /opt/portside/incident-capture.pcap
sudo chmod 644 /opt/portside/incident-capture.pcap

echo "== dockworker account (flag9, credential reuse via the pcap) =="
sudo id -u dockworker >/dev/null 2>&1 || sudo useradd -m -s /bin/bash dockworker
echo "dockworker:$DOCKWORKER_PASSWORD" | sudo chpasswd
getflag 9 | sudo tee /home/dockworker/flag9.txt >/dev/null
sudo chown dockworker:dockworker /home/dockworker/flag9.txt
sudo chmod 600 /home/dockworker/flag9.txt

echo "== Linux capability misconfig -> root (flag10) =="
REAL_PY=$(readlink -f /usr/bin/python3)
sudo setcap cap_setuid+ep "$REAL_PY"
sudo getcap "$REAL_PY"
getflag 10 | sudo tee /root/flag10.txt >/dev/null
sudo chmod 600 /root/flag10.txt

sudo chown -R root:root /opt/portside
sudo find /opt/portside -type d -exec chmod 755 {} +
sudo find /opt/portside -type f -exec chmod 644 {} +

echo "== systemd units =="
sudo tee /etc/systemd/system/portside-app.service >/dev/null <<EOF
[Unit]
Description=Portside app (public, port 5000)
After=network.target

[Service]
Type=simple
User=svc
ExecStart=/opt/venv/bin/python3 /opt/portside/app/app.py
WorkingDirectory=/opt/portside/app
Environment=CTF_SECRET=$RELEASE_SECRET
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
# systemd reads Environment= as root before dropping to User=, but the
# unit file itself defaults to world-readable (644) -- lock it down so
# CTF_SECRET can't just be read straight off disk (directly, or via
# app.py's own /reports?file= LFI, which now runs as the unprivileged
# svc user and can only read what svc can read).
sudo chmod 640 /etc/systemd/system/portside-app.service

sudo tee /etc/systemd/system/portside-diag.service >/dev/null <<EOF
[Unit]
Description=Portside internal diagnostics API (loopback-only, port 5001)
After=network.target

[Service]
Type=simple
User=svc
ExecStart=/opt/venv/bin/python3 /opt/portside/app/diag.py
WorkingDirectory=/opt/portside/app
Environment=CTF_SECRET=$RELEASE_SECRET
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
sudo chmod 640 /etc/systemd/system/portside-diag.service

sudo systemctl daemon-reload
sudo systemctl enable portside-app portside-diag
sudo systemctl restart portside-app portside-diag

echo "== Restarting ssh (clearing any stray listeners first) =="
sudo pkill -9 -f 'sshd: /usr/sbin/sshd -D \[listener\]' 2>/dev/null || true
sleep 1
sudo systemctl restart ssh
sudo systemctl enable ssh

echo "Done."
