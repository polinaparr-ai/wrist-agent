#!/usr/bin/env python3
"""One-time Google sign-in for Wrist Agent (Gmail, Calendar, Tasks, Drive).

Usage:  python3 google_auth.py CLIENT_ID CLIENT_SECRET [path/to/backend]
   or:  python3 google_auth.py path/to/client_secret_….json [path/to/backend]

Opens Google sign-in in your browser, captures the result on 127.0.0.1, and
prints a refresh token. If you pass the backend folder, it also stores the three
GOOGLE_* secrets on your Cloudflare Worker with `npx wrangler secret put`.
Scopes: read + send Gmail, Google Calendar, Google Tasks and Google Drive.
Enable the Calendar, Tasks and Drive APIs in your Google Cloud project first
(APIs & Services › Library). Run it again any time to upgrade an older,
Gmail-only sign-in: the Worker uses Calendar, Tasks and Drive only once granted.
"""
import http.server
import json
import os
import secrets
import ssl
import subprocess
import sys
import time
import urllib.parse
import urllib.request
import webbrowser

SCOPES = " ".join("https://www.googleapis.com/auth/" + s for s in
                  ["gmail.readonly", "gmail.send", "calendar", "tasks", "drive"])
WAIT_SECONDS = 300

ACCESS_HELP = """
If Google showed "Error 403: access_denied", your Google app is in Testing and
your address isn't a test user yet. In Google Cloud Console open
Google Auth Platform › Audience › Test users › Add users, add your Gmail
address, click Save, check it appears in the list, then run this again."""


def read_client(args):
    """Returns (client_id, client_secret, rest_of_args)."""
    if args and args[0].endswith(".json") and os.path.isfile(args[0]):
        with open(args[0]) as f:
            data = json.load(f)
        info = data.get("installed") or data.get("web") or {}
        if "web" in data:
            print("! This is a Web application client. Create a Desktop app client instead "
                  "(Google Auth Platform › Clients › Create client › Desktop app).")
        return info.get("client_id", ""), info.get("client_secret", ""), args[1:]
    if len(args) < 2:
        sys.exit(__doc__)
    return args[0].strip(), args[1].strip(), args[2:]


def store_secrets(backend, values):
    for name, value in values:
        print("  Saving", name, "…")
        r = subprocess.run(["npx", "--yes", "wrangler@4", "secret", "put", name],
                           input=value, text=True, cwd=backend, capture_output=True)
        if r.returncode != 0:
            sys.exit(f"Couldn't save {name} on your Worker:\n{(r.stderr or r.stdout).strip()[-800:]}")


def main():
    client_id, client_secret, rest = read_client(sys.argv[1:])
    backend = rest[0] if rest else None
    if not client_id.endswith(".apps.googleusercontent.com"):
        sys.exit("That doesn't look like a Google client ID (it should end in .apps.googleusercontent.com).\n"
                 "See README › Gmail for where to find it.")
    if not client_secret:
        sys.exit("The client secret is empty.")

    state = secrets.token_urlsafe(16)
    result = {}

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            params = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(self.path).query))
            if params.get("state") == state:
                result.update(params)
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.end_headers()
            self.wfile.write(b"<h2>Done - you can close this tab and go back to Terminal.</h2>")

        def log_message(self, *a):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    server.timeout = 5
    redirect = f"http://127.0.0.1:{server.server_port}"
    url = "https://accounts.google.com/o/oauth2/v2/auth?" + urllib.parse.urlencode({
        "client_id": client_id, "redirect_uri": redirect, "response_type": "code", "scope": SCOPES,
        "access_type": "offline", "prompt": "consent", "state": state})
    print("Opening Google sign-in… if nothing opens, visit:\n" + url)
    print('When Google says "hasn\'t verified this app", click Continue: it\'s your own app.')
    webbrowser.open(url)
    deadline = time.time() + WAIT_SECONDS
    while "code" not in result and "error" not in result:
        if time.time() > deadline:
            sys.exit("Gave up waiting for Google after 5 minutes." + ACCESS_HELP)
        server.handle_request()
    if "error" in result:
        sys.exit("Google returned an error: " + result["error"] + (ACCESS_HELP if result["error"] == "access_denied" else ""))

    try:
        import certifi
        ctx = ssl.create_default_context(cafile=certifi.where())
    except Exception:
        ctx = ssl.create_default_context()
    body = urllib.parse.urlencode({"code": result["code"], "client_id": client_id, "client_secret": client_secret,
                                   "redirect_uri": redirect, "grant_type": "authorization_code"}).encode()
    with urllib.request.urlopen("https://oauth2.googleapis.com/token", data=body, context=ctx) as r:
        tokens = json.loads(r.read())
    refresh = tokens.get("refresh_token")
    if not refresh:
        sys.exit("No refresh token returned. Remove Wrist Agent at myaccount.google.com/permissions and try again.")

    if backend:
        store_secrets(backend, [("GOOGLE_CLIENT_ID", client_id), ("GOOGLE_CLIENT_SECRET", client_secret),
                                ("GOOGLE_REFRESH_TOKEN", refresh)])
        print("✅ Google (Gmail, Calendar, Tasks, Drive) connected to your Worker.")
    else:
        print("\nRefresh token (keep it private):\n" + refresh)
        print("\nStore it with:  npx wrangler secret put GOOGLE_REFRESH_TOKEN   (and the client id/secret)")


if __name__ == "__main__":
    main()
