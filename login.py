"""Browser OAuth login against ServiceNow (authorization_code grant).

    uv run --env-file .env login.py            # prints an export line
    eval "$(uv run --env-file .env login.py)"  # sets SERVICENOW_TOKEN

Opens the instance login page, you authenticate and consent there, and the code is exchanged
for a token here. No password ever touches this machine.

One-time setup: on the mcp-client record in Application Registry, set
Redirect URL = http://localhost:8765/callback
"""

import http.server
import json
import os
import secrets
import sys
import urllib.parse
import urllib.request
import webbrowser

PORT = 8765
REDIRECT = f"http://localhost:{PORT}/callback"
INSTANCE = os.environ["SERVICENOW_INSTANCE_URL"].rstrip("/")
CLIENT_ID = os.environ["SN_CLIENT_ID"]
CLIENT_SECRET = os.environ["SN_CLIENT_SECRET"]

state = secrets.token_urlsafe(16)
code = None


class Callback(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        global code
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        if "code" not in q:
            self.send_error(404)  # favicon and friends
            return
        self.send_response(200 if q.get("state") == [state] else 400)
        self.end_headers()
        if q.get("state") != [state]:
            self.wfile.write(b"state mismatch")
            raise SystemExit("state mismatch -- possible CSRF, aborting")
        code = q["code"][0]
        self.wfile.write(b"Authorized. You can close this tab.")

    def log_message(self, *a):
        pass


auth_url = f"{INSTANCE}/oauth_auth.do?" + urllib.parse.urlencode(
    {"response_type": "code", "client_id": CLIENT_ID, "redirect_uri": REDIRECT, "state": state})
print(f"Opening {auth_url}", file=sys.stderr)
webbrowser.open(auth_url)

server = http.server.HTTPServer(("127.0.0.1", PORT), Callback)
while code is None:
    server.handle_request()

body = urllib.parse.urlencode({
    "grant_type": "authorization_code", "code": code, "redirect_uri": REDIRECT,
    "client_id": CLIENT_ID, "client_secret": CLIENT_SECRET}).encode()
with urllib.request.urlopen(f"{INSTANCE}/oauth_token.do", body) as r:
    token = json.load(r)

print(f"# expires in {token.get('expires_in')}s", file=sys.stderr)
print(f"export SERVICENOW_TOKEN={token['access_token']}")
