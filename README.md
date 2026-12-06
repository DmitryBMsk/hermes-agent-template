# Hermes Agent — Railway Template

Deploy [Hermes Agent](https://github.com/NousResearch/hermes-agent) on [Railway](https://railway.app) with a web-based admin dashboard for configuration, gateway management, and user pairing.

[![Deploy on Railway](https://railway.com/button.svg)](https://railway.com/deploy/hermes-agent-ai?referralCode=QXdhdr&utm_medium=integration&utm_source=template&utm_campaign=generic)

> Hermes Agent is an autonomous AI agent by [Nous Research](https://nousresearch.com/) that lives on your server, connects to your messaging channels (Telegram, Discord, Slack, etc.), and gets more capable the longer it runs.

<!-- TODO: Add dashboard screenshot -->
<!-- ![Dashboard](docs/dashboard.png) -->

## Features

- **Admin Dashboard** — dark-themed UI to configure providers, channels, tools, and manage the gateway
- **One-Page Setup** — provider dropdown, checkbox-based channel/tool toggles — no config files to edit
- **Gateway Management** — start, stop, restart the Hermes gateway from the browser
- **Live Status** — stat cards for gateway state, uptime, model, and pending pairing requests
- **Live Logs** — streaming gateway log viewer
- **User Pairing** — approve or deny users who message your bot, revoke access anytime
- **Basic Auth** — password-protected admin panel
- **Reset Config** — one-click reset to start fresh

## Persistent volume ownership

The container runs as `hermes` (UID and GID 1000). An empty Docker named volume
inherits ownership from the image. Railway mounts storage after the image has
been built, so verify the mounted path before starting Hermes. A fresh Railway
volume may require the same preparation as a volume from a root deployment.

1. Rehearse with a separate Railway service and a new volume or an isolated
   snapshot copy. Because `server.py` auto-starts `hermes gateway` as soon as
   `.env` / `config.yaml` is complete, isolate the snapshot copy **before** its
   first boot with `hermes`: in the temporary `sleep infinity` maintenance pod
   below (before deploying Hermes against the copy), remove or replace
   production channel credentials in `/data/.hermes/.env` (such as
   `TELEGRAM_BOT_TOKEN`), disable or replace live entries in
   `/data/.hermes/cron/jobs.json`, and disable outbound production hooks so the
   rehearsal service cannot start a second Telegram consumer or repeat live
   cron actions. Use dedicated test credentials and a harmless cron job for
   smoke testing.
2. For volume preparation, use a temporary Railway deployment from a neutral
   Debian image with no repository configuration or public domain. Set
   `RAILWAY_RUN_UID=0`, `sleep infinity` and no HTTP health check. Verify
   the effective start command before attaching the intended volume at
   `/data`. The Hermes repository's `railway.toml` takes precedence over
   dashboard commands, so use the neutral image as the deployment source.
   For an existing service, stop the old writer and take a recoverable
   snapshot before replacing the deployment.
3. In a shell on that idle deployment, verify the device and path before
   changing ownership. Keep file modes and symlink targets intact.

   ```sh
   set -eu
   mountpoint -q /data
   test "$(id -u)" -eq 0
   find /data -xdev -exec chown -h 1000:1000 {} +
   mismatch=$(find /data -xdev \( ! -uid 1000 -o ! -gid 1000 \) -print -quit)
   test -z "$mismatch" || { printf "%s\n" "$mismatch" >&2; exit 1; }
   ```

4. Explicitly restore the Hermes repository/image deployment source (and normal
   start command / health check), remove `RAILWAY_RUN_UID`, and deploy the
   candidate. Verify the live gateway and a terminal tool call run as UID 1000.
   Check SQLite writes, a harmless cron run, the dashboard and the test channel.
   An HTTP `/health` 200 alone can also mean the gateway failed or is stopped.
5. For rollback, restore the previous image together with the pre-change volume
   snapshot. Note that restoring a pre-cutover snapshot discards state written
   after cutover unless exported first; roll-forward after running a root
   image requires checking ownership again. Rehearse both directions on an
   isolated copy before changing production.

[Railway volume reference](https://docs.railway.com/volumes/reference#caveats)
· [Railway configuration precedence](https://docs.railway.com/config-as-code/reference)

## Getting Started

The easiest way to get started:

### 1. Get an LLM Provider Key (free)

1. Register for free at [OpenRouter](https://openrouter.ai/)
2. Create an API key from your [OpenRouter dashboard](https://openrouter.ai/keys)
3. Pick a free model from the [model list sorted by price](https://openrouter.ai/models?order=pricing-low-to-high) (e.g. `google/gemma-3-1b-it:free`, `meta-llama/llama-3.1-8b-instruct:free`)

### 2. Set Up a Telegram Bot (fastest channel)

Hermes Agent interacts entirely through messaging channels — there is no chat UI like ChatGPT. Telegram is the quickest to set up:

1. Open Telegram and message [@BotFather](https://t.me/BotFather)
2. Send `/newbot`, follow the prompts, and copy the **Bot Token**
3. Send a message to your new bot — it will appear as a pairing request in the admin dashboard
4. To find your Telegram user ID, message [@userinfobot](https://t.me/userinfobot)

### 3. Deploy to Railway

1. Click the **Deploy on Railway** button above
2. Set the `ADMIN_PASSWORD` environment variable (or a random one will be generated and printed to deploy logs)
3. Attach a **volume** mounted at `/data` (persists config across redeploys)
4. Open your app URL — log in with username `admin` and your password

### 4. Configure in the Admin Dashboard

1. **LLM Provider** — select OpenRouter from the dropdown, paste your API key, enter the model name
2. **Messaging Channel** — check Telegram, paste the Bot Token from BotFather
3. Click **Save & Start** — the gateway will start and your bot goes live

### 5. Start Chatting

Message your Telegram bot. If you're a new user, a pairing request will appear in the admin dashboard under **Users** — click **Approve**, and you're in.

<!-- TODO: Add Telegram chat screenshot -->
<!-- ![Telegram Example](docs/telegram-example.png) -->

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `PORT` | `8080` | Web server port (set automatically by Railway) |
| `ADMIN_USERNAME` | `admin` | Basic auth username |
| `ADMIN_PASSWORD` | *(auto-generated)* | Basic auth password — if unset, a random password is printed to logs |

All other configuration (LLM provider, model, channels, tools) is managed through the admin dashboard.

## Supported Providers

OpenRouter, DeepSeek, DashScope, GLM / Z.AI, Kimi, MiniMax, HuggingFace

## Supported Channels

Telegram, Discord, Slack, WhatsApp, Email, Mattermost, Matrix

## Supported Tool Integrations

Parallel (search), Firecrawl (scraping), Tavily (search), FAL (image gen), Browserbase, GitHub, OpenAI Voice (Whisper/TTS), Honcho (memory)

## Architecture

```
Railway Container
├── Python Admin Server (Starlette + Uvicorn)
│   ├── /            — Admin dashboard (Basic Auth)
│   ├── /health      — Health check (no auth)
│   └── /api/*       — Config, status, logs, gateway, pairing
└── hermes gateway   — Managed as async subprocess
```

The admin server runs on `$PORT` and manages the Hermes gateway as a child process. Config is stored in `/data/.hermes/.env` and `/data/.hermes/config.yaml`. Gateway stdout/stderr is captured into a ring buffer and streamed to the Logs panel.

## Running Locally

```bash
docker build -t hermes-agent .
docker run --rm -it -p 8080:8080 -e PORT=8080 -e ADMIN_PASSWORD=changeme -v hermes-data:/data hermes-agent
```

Open `http://localhost:8080` and log in with `admin` / `changeme`.

## Credits

- [Hermes Agent](https://github.com/NousResearch/hermes-agent) by [Nous Research](https://nousresearch.com/)
- UI inspired by [OpenClaw](https://github.com/praveen-ks-2001/openclaw-railway) admin template
