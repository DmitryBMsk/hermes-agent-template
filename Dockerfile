# Hermes v2026.9.21 requires a SQLite build without the upstream WAL-reset
# corruption bug. Debian Bookworm's 3.40.1 is affected and also makes Hermes'
# new FTS write-health probe fail with a generic "SQL logic error" on every
# freshly-created state.db. Build the same pinned SQLite release and feature
# set as Hermes' official image, but on Bookworm so the shared library remains
# compatible with this template's Python 3.12 Bookworm runtime.
FROM debian:bookworm-slim AS sqlite_build
ARG SQLITE_AUTOCONF_VERSION=3530400
ARG SQLITE_SHA256=0e9483900e92cd5de8fd48d16bf9200145a61f7fd5be542a5ac81d8a9516eb9c
RUN apt-get -o Acquire::Retries=3 update && \
    apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
        build-essential ca-certificates curl && \
    rm -rf /var/lib/apt/lists/* && \
    (curl -fsSL --retry 1 --retry-all-errors --connect-timeout 15 --max-time 60 \
        -o /tmp/sqlite.tar.gz \
        "https://sqlite.org/2026/sqlite-autoconf-${SQLITE_AUTOCONF_VERSION}.tar.gz" || \
     curl -fsSL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 120 \
        -o /tmp/sqlite.tar.gz \
        "https://sources.buildroot.net/sqlite/sqlite-autoconf-${SQLITE_AUTOCONF_VERSION}.tar.gz") && \
    printf '%s  %s\n' "${SQLITE_SHA256}" /tmp/sqlite.tar.gz > /tmp/sqlite.sha256 && \
    sha256sum -c /tmp/sqlite.sha256 && \
    tar -xzf /tmp/sqlite.tar.gz -C /tmp && \
    cd "/tmp/sqlite-autoconf-${SQLITE_AUTOCONF_VERSION}" && \
    CFLAGS="-O2 \
        -DSQLITE_ENABLE_FTS3 \
        -DSQLITE_ENABLE_FTS3_PARENTHESIS \
        -DSQLITE_ENABLE_FTS4 \
        -DSQLITE_ENABLE_FTS5 \
        -DSQLITE_ENABLE_RTREE \
        -DSQLITE_ENABLE_GEOPOLY \
        -DSQLITE_ENABLE_COLUMN_METADATA \
        -DSQLITE_ENABLE_UNLOCK_NOTIFY \
        -DSQLITE_ENABLE_DBSTAT_VTAB \
        -DSQLITE_ENABLE_DBPAGE_VTAB \
        -DSQLITE_ENABLE_MATH_FUNCTIONS \
        -DSQLITE_ENABLE_PREUPDATE_HOOK \
        -DSQLITE_ENABLE_SESSION \
        -DSQLITE_SECURE_DELETE \
        -DSQLITE_THREADSAFE=1 \
        -DSQLITE_MAX_VARIABLE_NUMBER=250000" \
        ./configure --prefix=/opt/sqlite-fixed --disable-static && \
    make -j"$(nproc)" && \
    make install

# Hermes v0.21.6+ gates every core dependency behind `; python_version >= '3.14'`
# (pyproject.toml: "we *only* support 3.14"). On 3.12 `uv pip install` still
# succeeds - it silently skips openai/rich/fire/croniter/... - and the gateway
# dies on its first import. Stay on Bookworm so the sqlite_build stage above
# keeps the same glibc and the SQLite self-test below stays meaningful.
FROM ghcr.io/astral-sh/uv:python3.14-bookworm-slim


# Prefer the fixed SQLite over Bookworm's vulnerable libsqlite3.so.0. Verify
# both the version and the trigram tokenizer during the image build so a loader
# path or compile-option regression fails here rather than against user data.
COPY --from=sqlite_build /opt/sqlite-fixed/lib/libsqlite3.so.3.53.4 /usr/local/lib/
RUN ln -sf libsqlite3.so.3.53.4 /usr/local/lib/libsqlite3.so.0 && \
    ln -sf libsqlite3.so.3.53.4 /usr/local/lib/libsqlite3.so && \
    printf '/usr/local/lib\n' > /etc/ld.so.conf.d/000-sqlite-fixed.conf && \
    ldconfig && \
    python3 -c "import sqlite3, sys; \
v = sqlite3.sqlite_version_info; \
sys.exit(f'linked SQLite {sqlite3.sqlite_version} still has the WAL-reset bug') if v < (3, 51, 3) else None; \
db = sqlite3.connect(':memory:'); \
db.execute(\"CREATE VIRTUAL TABLE docs USING fts5(content, tokenize='trigram')\"); \
db.execute(\"INSERT INTO docs VALUES ('hermes')\"); \
sys.exit('SQLite FTS5 trigram self-test failed') if db.execute(\"SELECT count(*) FROM docs WHERE docs MATCH 'erm'\").fetchone()[0] != 1 else None; \
db.close()"

# Which hermes-agent revision to install. Accepts any git ref the upstream
# repo publishes — a release tag (recommended for reproducibility) or a
# branch name (`main`) for bleeding edge.
#
# To bump: check https://github.com/NousResearch/hermes-agent/releases for the
# newest stable tag. Since v0.21.6 (2026-10-08) tags are `vX.Y.Z`; the date
# tags (`vYYYY.M.D`) stopped at v2026.9.24. Never use `vX.Y.Z+canary.*`.
# Use `main` only if you accept that every rebuild can pull arbitrary new
# upstream commits.
ARG HERMES_REF=v0.23.6

# tini = tiny init that we run as PID 1. Without it, hermes's grandchild
# processes (MCP stdio servers, git, bun, browser daemons spawned by tools)
# reparent to PID 1 when their parents exit and pile up as zombies. After
# weeks of uptime that exhausts the kernel's PID table → "fork: cannot
# allocate memory" and the container dies. tini reaps zombies in the
# background and forwards SIGTERM/SIGINT to our entrypoint so Railway's
# stop signal still triggers our graceful shutdown. Standard container init
# (same as Docker's `--init` flag and Kubernetes' pause container).
#
# Node.js builds the dashboard and runs the prebuilt TUI (dashboard Chat tab).
# Node 26: hermes-agent package.json needs node >=26 with engine-strict=true.
# We strip the source + apt lists afterwards to keep the image lean.
RUN apt-get update && \
    apt-get install -y --no-install-recommends curl ca-certificates git tini && \
    curl -fsSL https://deb.nodesource.com/setup_26.x | bash - && \
    apt-get install -y --no-install-recommends nodejs && \
    rm -rf /var/lib/apt/lists/*

# Install hermes-agent (provides the `hermes` CLI) and pre-build its React
# dashboard so `hermes dashboard` has nothing to build at runtime.
#
# [all] in v0.23.6 (unchanged since v0.21.7): cron, pty, mcp, uvloop, sms, acp,
# google, web, youtube. v0.22.0 dropped the `langfuse` extra (catalog plugin);
# v0.23.6 dropped `dingtalk`, `google-meet` and `wecom` (Labs platforms left
# core). None of them is used here.
# Messaging platforms, TTS, and other heavy backends are still lazy-installed
# by hermes at first use. We pre-install the ones this template actually uses
# so first-message latency is instant. Extra `exa` stays mandatory: it is not
# in [all], and lazy uv install in this image (no venv) still fail-closes.
# `hindsight` (v2026.9.24) and `honcho` (v0.21.6) were dropped upstream when
# memory providers left core; uv would only warn, and memory.provider is empty.
# When bumping HERMES_REF, re-check hermes-agent's pyproject.toml [all] and
# the extras below against the new release's pyproject.toml.
# v0.22.0 [tool.uv] sets exclude-newer = "3 days" with no per-package exemptions,
# and uv applies it here because it reads pyproject.toml from this cwd. Release
# tags are safe by construction (upstream locks only pins >= 3 days old); it can
# fail only with HERMES_REF=main or an index without upload times. Emergency
# escape hatch: add --exclude-newer "$(date -u +%Y-%m-%dT%H:%M:%SZ)".
# Frontend since v0.23.0: npm is refused at the repo root (engines.npm), the
# workspaces install with the pnpm pinned in pm/lock.json, and the TUI and web
# products are built by scripts/build/{node-deps,tui,web}.mjs exactly as the
# upstream Dockerfile's frontend_build stage does. The TUI product is
# self-contained (dist/entry.js, no node_modules) and replaces ui-tui/ in place.
RUN git clone --depth 1 --branch ${HERMES_REF} https://github.com/NousResearch/hermes-agent.git /opt/hermes-agent && \
    cd /opt/hermes-agent && \
    uv pip install --system --no-cache -e ".[all,messaging,tts-premium,bedrock,anthropic,edge-tts,exa]" && \
    python3 -c "import openai, rich, fire, croniter, telegram, exa_py, mcp; assert openai.__version__ == '2.54.0', openai.__version__" && \
    python3 -c 'from pathlib import Path; from pm import ensure, installed_package; ensure("pnpm", explicit=True); Path("/usr/local/bin/pnpm").symlink_to(installed_package("pnpm").binary)' && \
    pnpm --version && \
    node scripts/build/node-deps.mjs --source /opt/hermes-agent --workspace ui-tui --workspace web && \
    python3 -I scripts/generate_icons.py --source /opt/hermes-agent --out /tmp/hermes-icons && \
    node scripts/build/tui.mjs --source /opt/hermes-agent --out /opt/products/tui && \
    node scripts/build/web.mjs --source /opt/hermes-agent --icons /tmp/hermes-icons --out /opt/products/web && \
    rm -rf /opt/hermes-agent/ui-tui /opt/hermes-agent/hermes_cli/web_dist && \
    mv /opt/products/tui /opt/hermes-agent/ui-tui && \
    mv /opt/products/web /opt/hermes-agent/hermes_cli/web_dist && \
    test -f /opt/hermes-agent/ui-tui/dist/entry.js && \
    test -f /opt/hermes-agent/hermes_cli/web_dist/index.html && \
    rm -rf /opt/hermes-agent/web /opt/hermes-agent/node_modules /opt/hermes-agent/.git /opt/products /tmp/hermes-icons /root/.npm /root/.cache /root/.local/share/pnpm && \
    rm -f /usr/local/bin/pnpm && \
    test ! -e /opt/hermes-agent/install-stamp.json

# Keep the install unidentifiable on purpose: no .git, no install-stamp.json.
# v0.21.6+ runs maybe_run_boot_bootstrap on every `hermes` start; with an
# identity its migrate_config step would move config.yaml from
# _config_version 23 to 50 on the first boot of each new revision
# (delegation 50->250 / 3->10, SOUL.md rewrite in step 41). Side effect:
# `hermes --version` prints "vunknown (2026.9.24)" - verify by code markers.

# Why pre-build ui-tui (and why we don't delete it after):
# - The dashboard's embedded Chat tab spawns `node ui-tui/dist/entry.js`
#   on every WebSocket connect to /api/pty.
# - Without HERMES_TUI_DIR, hermes's _make_tui_argv falls through to the
#   npm install + build path (since git-editable installs don't have the
#   bundled tui_dist/ that PyPI wheels include), adding 30-60s to the
#   first chat-open and blocking the asyncio event loop.
# - Pre-building at image time surfaces build failures here rather than
#   at user request time, and makes first-chat-open instant.
# - Since v0.23.0 ui-tui/ holds the built TUI product (dist/entry.js), so
#   HERMES_TUI_DIR can point at it (see below).

COPY requirements.txt /app/requirements.txt
RUN uv pip install --system --no-cache -r /app/requirements.txt && \
    python3 -c "import yaml, starlette, uvicorn, jinja2, multipart, httpx, websockets"

RUN groupadd --gid 1000 hermes && \
    useradd --uid 1000 --gid hermes --home-dir /data --no-create-home hermes && \
    install -d -m 0755 -o hermes -g hermes /data && \
    install -d -m 0700 -o hermes -g hermes /data/.hermes

COPY server.py /app/server.py
COPY templates/ /app/templates/
COPY start.sh /app/start.sh
RUN chmod +x /app/start.sh

ENV HOME=/data
ENV HERMES_HOME=/data/.hermes

# Since v2026.9.24 Hermes points TMPDIR/TMP/TEMP at $HERMES_HOME/cache/scratch (the Railway
# volume) unless TMPDIR is already set. Keep disposable temp files on the
# container's ephemeral disk, like the upstream template does since v2026.9.21.
ENV TMPDIR=/tmp

# Points hermes at our pre-built TUI bundle. hermes's _make_tui_argv checks
# HERMES_TUI_DIR first: if dist/entry.js exists there, it skips the npm
# install/build entirely. This is the official packager path (Nix uses it too)
# and avoids the 30-60s npm bootstrap that git-editable installs would otherwise
# trigger on first /chat connection.
ENV HERMES_TUI_DIR=/opt/hermes-agent/ui-tui

# tini wraps start.sh so it runs as PID 1's child instead of as PID 1 itself.
# `-g` propagates signals to the whole process group so `docker stop` /
# Railway's SIGTERM cleanly terminates the entire tree, not just start.sh.
USER hermes:hermes
ENTRYPOINT ["/usr/bin/tini", "-g", "--"]
CMD ["/app/start.sh"]
