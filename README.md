# Wrist Agent ⌚️✨

**A voice AI agent for Apple Watch.** Tap, speak, and it answers or does the thing: it checks your calendar, replies to email, adds reminders, plays a song, or has Claude Code edit a project on your Mac.

It's inspired by AI voice rings, but runs on the watch you already wear. You host it yourself on free tiers, and your data stays in your own accounts.

> 🎥 *Demo video coming soon*

## What it does

| On your watch | What happens |
|---|---|
| **Make a note** | Records as long as you talk, transcribes it, and saves it. You can search it in the iPhone app. |
| **Ask agent** | An OpenAI agent with long-term memory answers (and can read the answer aloud) or acts using its tools. |
| Watch-face buttons | One-tap **Ask**, **Note** or **Open** buttons on your watch face. |

**What the agent can do:**
- **Web search**
- **Gmail:** read and search your inbox; send and reply *(only after you tap ✓ Confirm)*
- **Calendar and Reminders:** read events, add events and reminders
- **Music:** play a song or artist from YouTube on your Mac
- **Code:** run **Claude Code** or **Codex** in a project on your Mac *(only after you tap ✓ Confirm)*
- **Memory:** remember facts about you, and import what ChatGPT already knows

## How it works

```
 Apple Watch ──▶ Cloudflare Worker  (always on, free tier)
   iPhone          speech-to-text · OpenAI agent + tools · memory · notes · Gmail
                        ▲   │  job queue (D1)
                        │   ▼
                  Mac agent  (runs whenever your Mac is awake)
                     Claude Code / Codex · YouTube · Calendar · Reminders
```

- **The watch stays simple:** it records audio and shows replies. Your API keys never go onto the watch or phone.
- **The Mac only makes outgoing requests:** it checks the queue over HTTPS, so there's no port forwarding or tunnel to set up. If the Mac is asleep, reminders and new events wait in the queue, and the agent tells you when it can't reach your Mac.
- **Safety:** sending email and running code always wait for your Confirm tap. Claude Code can only work in folders you list.

## What you need

- A **Mac with Xcode** and **Homebrew**
- An **iPhone** and **Apple Watch** (watchOS 10 or later)
- A free **Cloudflare** account
- An **OpenAI API key** with billing set up. Typical personal use costs a few cents a day.
- Optional: **Claude Code** or **Codex** on your Mac, and a **Google Cloud** OAuth client for Gmail

## Install (about 15 minutes)

```bash
git clone https://github.com/polinaparr-ai/wrist-agent.git
cd wrist-agent
bash setup.sh
```

The script:
1. **Installs missing tools:** Node, XcodeGen and qrencode.
2. **Asks a few questions:** your name and time zone, with an app ID and Apple team suggested for you.
3. **Connects to Cloudflare:** you click Allow in the browser. It then creates the database, sets the secrets and deploys the backend.
4. **Asks for your OpenAI key.**
5. **Installs the Mac agent** as a background service, and asks which project folders Claude Code may use.
6. **Generates and opens the Xcode project.**
7. **Shows a QR code.** Scan it with your iPhone camera to connect the app. There are no tokens to copy.

Then in Xcode:
1. Choose your **iPhone** at the top and press ▶ (Run).
2. Switch the scheme to **WristAgentWatch**, choose your **Apple Watch**, and press ▶ again.
3. Scan the QR code. Then open Wrist Agent on your watch and tap **Ask agent**.

You can re-run `bash setup.sh` at any time. It skips finished steps and shows the QR code again. If you only need to rebuild the Xcode project, run `bash setup.sh --xcode`.

### Apple ID note

A free Apple ID works, but apps you install from Xcode stop working after 7 days until you run them again from Xcode. A paid Apple Developer account ($99 a year) removes that limit.

### Add it to your watch face

1. Touch and hold the watch face, then tap **Edit**.
2. Open the complications screen and tap a slot.
3. Choose **Wrist Agent**, then **Ask agent**, **Make a note** or **Wrist Agent**.

### Gmail (optional)

1. In [Google Cloud Console](https://console.cloud.google.com), create a project and enable the **Gmail API**.
2. Open the **OAuth consent screen**, choose **External**, and add yourself as a test user. Then click **Publish app**. While an app is in *Testing*, Google expires its sign-in every 7 days. An unverified app is fine for personal use.
3. Open **Credentials › Create credentials › OAuth client ID › Desktop app**, and copy the client ID and secret.
4. Run `bash setup.sh` again and answer **y** when it asks about Gmail.

The agent asks only for *read* and *send* access to Gmail. It never deletes anything.

## Things to try

- "What's on my calendar tomorrow?"
- "Any unread emails from Sam?" then "Reply saying Friday works."
- "Remind me to call mum at 6."
- "Play Teardrop by Massive Attack."
- "In blog, fix the typo in the README title."
- "Remember that I'm vegetarian."

## Configuration

| Where | What |
|---|---|
| `backend/wrangler.toml` | `OPENAI_MODEL` (default `gpt-5-mini`), `TRANSCRIPTION_MODEL`, `USER_NAME`, `TIMEZONE` |
| `~/.wrist-agent/config.json` | Mac agent settings: the `projects` Claude Code may use, `coder` (`claude` or `codex`), and `claude_args` (e.g. add `"--allowedTools", "Bash(npm test:*)"`) |
| iPhone app › Memory | View or delete what the agent remembers; import from ChatGPT |

After editing `config.json`, run `bash mac/install.sh` to restart the Mac agent. Its log is at `~/.wrist-agent/agent.log`.

## Limitations

- **No booking:** the agent can't book restaurants or appointments, because most booking sites don't let outside apps book. It finds options and gives you the link or phone number.
- **Mac-only features:** Calendar, Reminders, music and code need your Mac to be awake.
- **Build it yourself:** there's no App Store version, so you build it with Xcode.

## Troubleshooting

| Problem | Fix |
|---|---|
| `brew: command not found` | Install Homebrew (the command is shown by setup.sh), then run it again. |
| Cloudflare sign-in keeps failing | setup.sh switches to an API token automatically. Follow its on-screen steps. |
| Watch says "Route not found" | The watch is running an older build. Run the **WristAgentWatch** scheme from Xcode. |
| "Transcription failed" | Check your OpenAI billing. Try `TRANSCRIPTION_MODEL = "whisper-1"` in `wrangler.toml`, then run `npm run deploy` in `backend/`. |
| Mac jobs stuck on *queued* | Run `tail ~/.wrist-agent/agent.log` and `python3 ~/.wrist-agent/agent.py --check`. |
| Calendar says "No access" | System Settings › Privacy & Security › Calendars (and Reminders): allow **wa-eventkit**. |
| Mac agent shows `403 error code: 1010` | Update to the latest version. Cloudflare was blocking the default Python user agent. |

## Development

```bash
cd backend && npm test      # 11 tests; uses Node's built-in SQLite in place of D1
```

The code is laid out as follows:
- `Watch/`, `Phone/`, `Shared/` and `Widget/`: the SwiftUI apps and watch-face buttons
- `backend/worker.mjs`: the Cloudflare Worker
- `mac/agent.py`: the Mac agent (Python standard library only)
- `mac/eventkit_helper.swift`: the Calendar and Reminders bridge

Pull requests are welcome.

## License

MIT. See [LICENSE](LICENSE).
