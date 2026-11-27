<img src="media/icon.png" width="96" alt="Wrist Agent icon: a friendly little watch" align="right">

# Wrist Agent

**A voice AI agent for Apple Watch.** Tap, speak, and it answers or does the thing: it checks your calendar, replies to email, adds reminders, plays a song, or has Claude Code edit a project on your Mac.

It's inspired by AI voice gadgets, but runs on the watch you already wear. You host it yourself on free tiers, and your data stays in your own accounts.


## What it does

| On your watch | What happens |
|---|---|
| **Make a note** | Records as long as you talk, transcribes it, and saves it. You can search it in the iPhone app. |
| **Tap the orb** (Ask) | An AI agent (OpenAI, Claude or another model you choose) with long-term memory answers (and can read the answer aloud) or acts using its tools. |
| Watch-face buttons | One-tap **Ask**, **Note** or **Open** buttons on your watch face. |

**What the agent can do:**
- **Web search**
- **Gmail:** read and search your inbox; send and reply *(only after you tap ✓ Confirm)*
- **Calendar and Reminders:** read events, add events and reminders
- **Music:** play a song or artist from YouTube on your Mac
- **Code:** run **Claude Code** or **Codex** in a project on your Mac *(only after you tap ✓ Confirm)*
- **Memory:** remember facts about you, and import what ChatGPT already knows
- **Plugins:** anything with a remote MCP server (Notion, Linear, Home Assistant and more). See [Plugins](#plugins-mcp-servers).

## How it works

```
 Apple Watch ──▶ Cloudflare Worker  (always on, free tier)
   iPhone          speech-to-text · agent + tools · memory · notes · Gmail · MCP
                        ▲   │  job queue (D1)
                        │   ▼
                  Mac agent  (runs whenever your Mac is awake)
                     Claude Code / Codex · YouTube · Calendar · Reminders
```

- **The watch stays simple:** it records audio and shows replies. Your API keys never go onto the watch or phone.
- **The Mac only makes outgoing requests:** it checks the queue over HTTPS, so there's no port forwarding or tunnel to set up. If the Mac is asleep, reminders and new events wait in the queue, and the agent tells you when it can't reach your Mac.
- **Safety:** sending email, running code and plugin actions that change things wait for your Confirm tap. Claude Code can only work in folders you list.

## What you need

- A **Mac with Xcode** and **Homebrew**
- An **iPhone** and **Apple Watch** (watchOS 10 or later)
- A free **Cloudflare** account
- An **OpenAI API key** with billing set up (for speech-to-text, and the agent unless you pick Claude or another model). Typical personal use costs a few cents a day.
- Optional: an **Anthropic API key** to run the agent on Claude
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
4. **Asks which AI to use** (OpenAI, Claude, or another OpenAI-compatible API) and for its key.
5. **Installs the Mac agent** as a background service, and asks which project folders Claude Code may use.
6. **Generates and opens the Xcode project.**
7. **Shows a QR code.** Scan it with your iPhone camera to connect the app. There are no tokens to copy.

Then in Xcode:
1. Choose your **iPhone** at the top and press ▶ (Run).
2. Switch the scheme to **WristAgentWatch**, choose your **Apple Watch**, and press ▶ again.
3. Scan the QR code. Then open Wrist Agent on your watch and tap the orb.

You can re-run `bash setup.sh` at any time. It skips finished steps and shows the QR code again. If you only need to rebuild the Xcode project, run `bash setup.sh --xcode`.

### Apple ID note

A free Apple ID works, but apps you install from Xcode stop working after 7 days until you run them again from Xcode. A paid Apple Developer account ($99 a year) removes that limit.

### Add it to your watch face

1. Touch and hold the watch face, then tap **Edit**.
2. Open the complications screen and tap a slot.
3. Choose **Wrist Agent**, then **Ask agent**, **Make a note** or **Wrist Agent**.

### Gmail (optional)

Takes about 5 minutes in [Google Cloud Console](https://console.cloud.google.com), signed in with the Gmail account you want to use:

1. **Turn on the Gmail API:** open [Gmail API](https://console.cloud.google.com/apis/library/gmail.googleapis.com) and click **Enable**.
2. **Set up sign-in:** open **Google Auth Platform** and click **Get started**. Enter an app name (e.g. Wrist Agent) and your email, choose **External**, add your email as the contact, tick the policy box and click **Create**.
3. **Add yourself as a test user:** go to **Audience › Test users › Add users**, type your Gmail address, press Enter, click **Save**, and **check it appears in the list**. Without this, Google shows *Error 403: access_denied*.
4. **Create the client:** go to **Clients › Create client**, choose **Desktop app**, click **Create**, then **Download JSON**.
5. Run `bash setup.sh` and answer **y** to Gmail. It finds the downloaded file in your Downloads folder by itself.

When Google says *"Google hasn't verified this app"*, click **Continue**: it's your own app.

The agent asks only for *read* and *send* access to Gmail. It never deletes anything.

**Signed out after a week?** Apps in Google's *Testing* mode get signed out every 7 days. Run `bash setup.sh` and answer **y** to Gmail again. To stop that, publish the app under **Audience › Publish app**, which needs a home page and privacy policy link on the **Branding** page. An unverified app is fine for personal use.

## Choosing a model

`setup.sh` asks once. To switch later, edit `backend/wrangler.toml`, add the key with `npx wrangler secret put <NAME>` in `backend/`, then run `npm run deploy` there.

| `MODEL_PROVIDER` | Key (secret) | `MODEL` default | Web search |
|---|---|---|---|
| `openai` | `OPENAI_API_KEY` | `gpt-5-mini` | yes |
| `anthropic` | `ANTHROPIC_API_KEY` | `claude-haiku-5-5` (try `claude-sonnet-5-5` for harder tasks) | yes |
| `openai-compatible` | `MODEL_API_KEY` (if needed) + `MODEL_BASE_URL` var | none: set it | no |

`openai-compatible` covers OpenRouter (`https://openrouter.ai/api/v1`), Groq (`https://api.groq.com/openai/v1`), Gemini (`https://generativelanguage.googleapis.com/v1beta/openai`) and Ollama or LM Studio. A local model must be reachable from the internet (for example through a Cloudflare Tunnel), because the agent runs on Cloudflare, not on your Mac. Pick a model that supports tool calling.

**Speech-to-text** still uses OpenAI by default. To avoid needing OpenAI at all, use Groq's Whisper: set `TRANSCRIPTION_BASE_URL = "https://api.groq.com/openai/v1"` and `TRANSCRIPTION_MODEL = "whisper-large-v3-turbo"` in `wrangler.toml`, and add the `TRANSCRIPTION_API_KEY` secret.

Open `https://<your-worker>/health` to check which model is live and whether anything is missing.

## Plugins (MCP servers)

Wrist Agent can use tools from any **remote MCP server** (Streamable HTTP), so your watch can reach Notion, Linear, GitHub, Home Assistant, or something you build yourself. Add the servers as one secret:

```bash
cd backend
npx wrangler secret put MCP_SERVERS
# paste, then press Enter:
[{"name": "notion", "url": "https://example.com/mcp", "token": "YOUR_TOKEN"},
 {"name": "home", "url": "https://your-ha.example.com/api/mcp", "token": "LONG_LIVED_TOKEN", "confirm": "none"}]
```

Secrets go live straight away, with no redeploy. Then ask things like "search Notion for the launch plan" or "turn off the kitchen lights".

| Option | Meaning |
|---|---|
| `name` | Short id. Tools appear to the agent as `name__tool`. |
| `url` | The server's MCP endpoint (must be `https`). |
| `token` | Sent as `Authorization: Bearer …`. Use `headers` for anything else, e.g. `{"X-API-Key": "…"}`. |
| `tools` | Only expose these tools, e.g. `["search", "get-page"]`. Fewer tools means faster, cheaper, more accurate answers. |
| `confirm` | `"writes"` (default): tools not marked read-only by the server wait for your **Confirm** tap. `"all"`: every tool waits. `"none"`: nothing waits. Use `"none"` only for servers you fully trust. |
| `auto_approve` | Tool names that never wait, e.g. `["turn_on_light"]`. |
| `timeout_ms` | Per-request timeout (default 15000). |

Open `https://<your-worker>/mcp` with your gateway token (`curl -H "Authorization: Bearer $(cat ~/.wrist-agent/gateway_token)" …/mcp`) to see the connected tools and any errors. A server that's down never breaks the agent: it just tells you that service isn't available. Servers that only support OAuth sign-in (no token) aren't supported yet. PRs welcome.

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
| `backend/wrangler.toml` | `MODEL_PROVIDER`, `MODEL`, `MODEL_BASE_URL`, `TRANSCRIPTION_MODEL`, `USER_NAME`, `TIMEZONE` (`WEB_SEARCH = "off"` disables web search) |
| `MCP_SERVERS` secret | Plugins: see [Plugins](#plugins-mcp-servers) |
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
| Google shows *Error 403: access_denied* | Add your Gmail address as a test user (README › Gmail, step 3), check it's in the list, then run `bash setup.sh` again. |
| Gmail stopped working after a week | Run `bash setup.sh` and answer **y** to Gmail (Testing-mode apps get signed out every 7 days). |
| No QR code / it doesn't fit in Terminal | setup.sh also opens it as a picture. If it said it kept the existing password, run it again and answer **y** to making a new one. |
| Two Wrist Agent apps on your phone | Your App ID changed. Keep the new one (it has an **Activity** tab), delete the old one, and scan the QR code. |
| Watch says "Route not found" | The watch is running an older build. Run the **WristAgentWatch** scheme from Xcode. |
| "Transcription failed" | Check your OpenAI billing. Try `TRANSCRIPTION_MODEL = "whisper-1"` in `wrangler.toml`, then run `npm run deploy` in `backend/`. |
| Mac jobs stuck on *queued* | Run `tail ~/.wrist-agent/agent.log` and `python3 ~/.wrist-agent/agent.py --check`. |
| Calendar says "No access" | System Settings › Privacy & Security › Calendars (and Reminders): allow **wa-eventkit**. |
| Mac agent shows `403 error code: 1010` | Update to the latest version. Cloudflare was blocking the default Python user agent. |

## Development

```bash
cd backend && npm test      # 21 tests; uses Node's built-in SQLite in place of D1
```

The code is laid out as follows:
- `Watch/`, `Phone/`, `Shared/` and `Widget/`: the SwiftUI apps and watch-face buttons (`Shared/Theme.swift` holds the colours and the animated orb)
- `backend/worker.mjs`: the Cloudflare Worker (routes, tools, agent loop)
- `backend/providers.mjs`: model providers. Add a new one by returning `{ start, next }` from a function here.
- `backend/mcp.mjs`: the MCP client for plugins
- `mac/agent.py`: the Mac agent (Python standard library only)
- `mac/eventkit_helper.swift`: the Calendar and Reminders bridge

Pull requests are welcome.

## License

MIT. See [LICENSE](LICENSE).
