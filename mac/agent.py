#!/usr/bin/env python3
"""Wrist Agent — Mac side.

Polls the Cloudflare gateway for jobs and runs them on this Mac:
  code             -> Claude Code (or Codex) in a project folder you've allowed
  play_music       -> opens the song on YouTube in your default browser
  calendar_*       -> Calendar via a small EventKit helper (iCloud calendars sync to your phone)
  reminder*        -> Reminders via the same helper
  chats_*/chat_*   -> Messages and WhatsApp (messaging.py)
  titan_*          -> Titan email over IMAP/SMTP (messaging.py)

Standard library only. Config lives in ~/.wrist-agent/config.json (see config.example.json).
Run `python3 agent.py --check` to test the setup; install.sh runs it under launchd.
"""
import json
import os
import re
import ssl
import subprocess
import sys
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import messaging  # noqa: E402

HOME = Path.home()
WA_DIR = HOME / ".wrist-agent"
CONFIG_PATH = WA_DIR / "config.json"
HELPER = WA_DIR / "wa-eventkit"
# Cloudflare blocks requests that look like bare scripts (error 1010), so look like a normal Mac client.
USER_AGENT = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) WristAgentMac/2"
EXTRA_PATH = ["/opt/homebrew/bin", "/usr/local/bin", str(HOME / ".local/bin"), str(HOME / ".claude/local"),
              str(HOME / ".npm-global/bin"), "/usr/bin", "/bin", "/usr/sbin", "/sbin"]


def log(*parts):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), *parts, flush=True)


def load_config():
    cfg = json.loads(CONFIG_PATH.read_text())
    cfg["worker_url"] = cfg["worker_url"].rstrip("/")
    if len(cfg.get("mac_token", "")) < 32:
        raise SystemExit("mac_token in config.json must be at least 32 characters.")
    cfg.setdefault("projects", {})
    cfg.setdefault("coder", "claude")
    cfg.setdefault("claude_path", "claude")
    cfg.setdefault("claude_args", ["--permission-mode", "acceptEdits"])
    cfg.setdefault("codex_path", "codex")
    cfg.setdefault("codex_args", ["--full-auto"])
    cfg.setdefault("code_timeout_minutes", 30)
    cfg.setdefault("poll_seconds", 3)
    return cfg


def ssl_context():
    try:
        import certifi  # present in conda/python.org installs
        return ssl.create_default_context(cafile=certifi.where())
    except Exception:
        return ssl.create_default_context()


SSL = ssl_context()


def http_json(cfg, path, body):
    req = urllib.request.Request(
        cfg["worker_url"] + path, data=json.dumps(body).encode(), method="POST",
        headers={"Authorization": "Bearer " + cfg["mac_token"], "Content-Type": "application/json",
                 "User-Agent": USER_AGENT, "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=30, context=SSL) as r:
        return json.loads(r.read() or b"{}")


def report(cfg, job_id, status, result):
    for attempt in range(5):
        try:
            http_json(cfg, f"/mac/jobs/{job_id}", {"status": status, "result": result})
            return
        except Exception as e:
            log("report failed, retrying:", e)
            time.sleep(2 * (attempt + 1))


def env_with_path():
    env = dict(os.environ)
    env["PATH"] = ":".join(EXTRA_PATH + env.get("PATH", "").split(":"))
    return env


# ---------- jobs ----------
def find_project(cfg, name):
    projects = cfg["projects"]
    wanted = re.sub(r"[^a-z0-9]", "", name.lower())
    for key, path in projects.items():
        if re.sub(r"[^a-z0-9]", "", key.lower()) == wanted:
            return key, Path(os.path.expanduser(path))
    for key, path in projects.items():  # loose match for speech-to-text slips
        k = re.sub(r"[^a-z0-9]", "", key.lower())
        if wanted and (wanted in k or k in wanted):
            return key, Path(os.path.expanduser(path))
    raise RuntimeError(f"Unknown project '{name}'. Allowed: {', '.join(projects) or 'none'} (edit ~/.wrist-agent/config.json).")


def run_code(cfg, payload):
    key, folder = find_project(cfg, payload.get("project", ""))
    if not folder.is_dir():
        raise RuntimeError(f"Project folder {folder} doesn't exist.")
    instruction = payload["instruction"]
    timeout = int(cfg["code_timeout_minutes"]) * 60
    if cfg["coder"] == "codex":
        cmd = [cfg["codex_path"], "exec", *cfg["codex_args"], instruction]
    else:
        cmd = [cfg["claude_path"], "-p", instruction, "--output-format", "json", *cfg["claude_args"]]
    log("code:", key, "->", " ".join(cmd[:2]), "…")
    p = subprocess.run(cmd, cwd=folder, capture_output=True, text=True, timeout=timeout,
                       env=env_with_path(), stdin=subprocess.DEVNULL)
    summary = p.stdout.strip()
    if cfg["coder"] != "codex":
        try:
            data = json.loads(summary)
            summary = data.get("result") or summary
            if data.get("is_error"):
                raise RuntimeError("Claude Code reported an error: " + str(summary)[:2000])
        except json.JSONDecodeError:
            pass
    if p.returncode != 0 and not summary:
        raise RuntimeError(f"{cfg['coder']} exited with {p.returncode}: {p.stderr.strip()[-2000:]}")
    diff = ""
    if (folder / ".git").exists():
        d = subprocess.run(["git", "diff", "--stat"], cwd=folder, capture_output=True, text=True, env=env_with_path())
        diff = d.stdout.strip()
    text = f"[{key}] {summary.strip()[-6000:]}"
    if diff:
        text += "\n\nChanged files:\n" + diff[-2000:]
    return text


def youtube_video(cfg, query):
    if cfg.get("youtube_api_key"):
        url = "https://www.googleapis.com/youtube/v3/search?" + urllib.parse.urlencode(
            {"part": "snippet", "q": query, "type": "video", "maxResults": 1, "key": cfg["youtube_api_key"]})
        with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": USER_AGENT}), timeout=15, context=SSL) as r:
            items = json.loads(r.read()).get("items", [])
        if items:
            return items[0]["id"]["videoId"], items[0]["snippet"]["title"]
    url = "https://www.youtube.com/results?" + urllib.parse.urlencode({"search_query": query})
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept-Language": "en-GB"})
    with urllib.request.urlopen(req, timeout=15, context=SSL) as r:
        html = r.read().decode("utf-8", "ignore")
    m = re.search(r'"videoId":"([\w-]{11})"', html)
    if not m:
        return None, None
    title = re.search(r'"videoId":"%s".*?"title":\{"runs":\[\{"text":"(.*?)"' % m.group(1), html)
    return m.group(1), (title.group(1) if title else None)


def play_music(cfg, payload):
    query = payload["query"]
    vid, title = youtube_video(cfg, query)
    url = f"https://www.youtube.com/watch?v={vid}" if vid else \
        "https://www.youtube.com/results?" + urllib.parse.urlencode({"search_query": query})
    subprocess.run(["open", url], check=True)
    return {"playing": title or query, "url": url} if vid else {"opened_search": query, "url": url}


def eventkit(command, payload):
    if not HELPER.exists():
        raise RuntimeError("Calendar helper missing; re-run install.sh.")
    p = subprocess.run([str(HELPER), command, json.dumps(payload or {})], capture_output=True, text=True, timeout=60)
    try:
        data = json.loads(p.stdout)
    except json.JSONDecodeError:
        raise RuntimeError(f"Calendar helper failed: {p.stderr.strip()[-500:] or p.stdout[-500:]}")
    if isinstance(data, dict) and data.get("error"):
        raise RuntimeError(data["error"])
    return data


HANDLERS = {
    "code": run_code,
    "play_music": play_music,
    "calendar_events": lambda cfg, p: eventkit("events", p),
    "calendar_add": lambda cfg, p: eventkit("add-event", p),
    "reminders_list": lambda cfg, p: eventkit("reminders", p),
    "reminder_add": lambda cfg, p: eventkit("add-reminder", p),
    **messaging.handlers(SSL),
}


def handle(cfg, job):
    kind, job_id = job["kind"], job["id"]
    log("job", job_id[:8], kind, "-", job.get("summary", "")[:80].replace("\n", " "))
    try:
        result = HANDLERS[kind](cfg, job.get("payload") or {})
        report(cfg, job_id, "done", result)
        log("job", job_id[:8], "done")
    except subprocess.TimeoutExpired:
        report(cfg, job_id, "failed", "Timed out on the Mac.")
    except Exception as e:
        log("job", job_id[:8], "failed:", e)
        traceback.print_exc()
        report(cfg, job_id, "failed", str(e)[:4000])


def main_loop():
    cfg = load_config()
    log("Wrist Agent Mac started; projects:", ", ".join(cfg["projects"]) or "none")
    if HELPER.exists():  # first run under launchd triggers the Calendar/Reminders permission prompts
        try:
            log("eventkit access:", eventkit("access", {}))
        except Exception as e:
            log("eventkit access check failed:", e)
    feats, feats_at = messaging.features(cfg), time.time()
    log("messaging:", ", ".join(feats) or "none (see README › Messages, WhatsApp and Titan)")
    backoff = cfg["poll_seconds"]
    while True:
        if time.time() - feats_at > 300:  # pick up new permissions without a restart
            feats, feats_at = messaging.features(cfg), time.time()
        try:
            data = http_json(cfg, "/mac/poll", {"projects": sorted(cfg["projects"]), "coder": cfg["coder"], "features": feats})
            backoff = cfg["poll_seconds"]
            job = data.get("job")
            if job:
                threading.Thread(target=handle, args=(cfg, job), daemon=True).start()
                continue  # immediately check for another job
        except urllib.error.HTTPError as e:
            log("gateway HTTP", e.code, e.read()[:200])
            backoff = min(backoff * 2, 60)
        except Exception as e:
            log("gateway unreachable:", e)
            backoff = min(backoff * 2, 60)
        time.sleep(backoff)


def check():
    cfg = load_config()
    ok = True
    print("Config:", CONFIG_PATH)
    try:
        req = urllib.request.Request(cfg["worker_url"] + "/health", headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=15, context=SSL) as r:
            print("Gateway:", r.read().decode())
    except urllib.error.HTTPError as e:
        print("Gateway:", e.code, e.read().decode()[:300])
    except Exception as e:
        ok = False
        print("Gateway unreachable:", e)
    coder = cfg["claude_path"] if cfg["coder"] == "claude" else cfg["codex_path"]
    found = subprocess.run(["/bin/bash", "-lc", f"command -v '{coder}'"], capture_output=True, text=True, env=env_with_path())
    print(f"{cfg['coder']}:", found.stdout.strip() or "NOT FOUND — set claude_path/codex_path in config.json")
    ok = ok and bool(found.stdout.strip())
    for name, path in cfg["projects"].items():
        exists = Path(os.path.expanduser(path)).is_dir()
        print(f"Project {name}: {path} {'ok' if exists else 'MISSING'}")
        ok = ok and exists
    print("Calendar helper:", "ok" if HELPER.exists() else "missing")
    feats = messaging.features(cfg)
    for name in ("messages", "whatsapp"):
        print(f"{name.capitalize()}:", "ok" if name in feats else "off (needs Full Disk Access, or not on this Mac)")
    if (cfg.get("titan") or {}).get("email"):
        try:
            messaging._imap(cfg, SSL).logout()
            print("Titan:", "ok")
        except Exception as e:
            ok = False
            print("Titan:", e)
    return 0 if ok else 1


if __name__ == "__main__":
    if "--check" in sys.argv:
        sys.exit(check())
    main_loop()
