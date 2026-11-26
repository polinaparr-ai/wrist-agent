#!/usr/bin/env python3
"""One-time Gmail sign-in for Wrist Agent.

Usage:  python3 google_auth.py CLIENT_ID CLIENT_SECRET [path/to/backend]

Opens Google sign-in in your browser, captures the result on 127.0.0.1, and
prints a refresh token. If you pass the backend folder, it also stores the three
GOOGLE_* secrets on your Cloudflare Worker with `npx wrangler secret put`.
Scopes: read Gmail + send Gmail (nothing else).
"""
import http.server
import json
import secrets
import ssl
import subprocess
import sys
import urllib.parse
import urllib.request
import webbrowser

SCOPES = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.send"


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    client_id, client_secret = sys.argv[1], sys.argv[2]
    backend = sys.argv[3] if len(sys.argv) > 3 else None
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
    redirect = f"http://127.0.0.1:{server.server_port}"
    url = "https://accounts.google.com/o/oauth2/v2/auth?" + urllib.parse.urlencode({
        "client_id": client_id, "redirect_uri": redirect, "response_type": "code", "scope": SCOPES,
        "access_type": "offline", "prompt": "consent", "state": state})
    print("Opening Google sign-in… if nothing opens, visit:\n" + url)
    webbrowser.open(url)
    while "code" not in result and "error" not in result:
        server.handle_request()
    if "error" in result:
        sys.exit("Google returned an error: " + result["error"])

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
        for name, value in [("GOOGLE_CLIENT_ID", client_id), ("GOOGLE_CLIENT_SECRET", client_secret), ("GOOGLE_REFRESH_TOKEN", refresh)]:
            print("Setting", name, "…")
            subprocess.run(["npx", "wrangler", "secret", "put", name], input=value, text=True, cwd=backend, check=True)
        print("✅ Gmail connected to your Worker.")
    else:
        print("\nRefresh token (keep it private):\n" + refresh)
        print("\nStore it with:  npx wrangler secret put GOOGLE_REFRESH_TOKEN   (and the client id/secret)")


if __name__ == "__main__":
    main()
