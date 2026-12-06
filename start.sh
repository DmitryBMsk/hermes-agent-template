#!/bin/bash
set -e

HERMES_DATA_DIR="${HERMES_DATA_DIR:-/data}"
HERMES_HOME="${HERMES_HOME:-$HERMES_DATA_DIR/.hermes}"
CLI_CONFIG_EXAMPLE="${CLI_CONFIG_EXAMPLE:-/opt/hermes-agent/cli-config.yaml.example}"

if [ "$(id -u)" -eq 0 ]; then
    echo "[start.sh] Refusing to start Hermes as root. Remove the runtime UID override." >&2
    exit 1
fi

fail_unwritable() {
    echo "[start.sh] Hermes cannot access required mutable path as $(id -u):$(id -g): $1" >&2
    exit 1
}

if [ ! -d "$HERMES_DATA_DIR" ] || [ ! -r "$HERMES_DATA_DIR" ] || [ ! -w "$HERMES_DATA_DIR" ] || [ ! -x "$HERMES_DATA_DIR" ]; then
    fail_unwritable "$HERMES_DATA_DIR"
fi

if [ -e "$HERMES_HOME" ] || [ -L "$HERMES_HOME" ]; then
    if [ ! -d "$HERMES_HOME" ] || [ ! -r "$HERMES_HOME" ] || [ ! -w "$HERMES_HOME" ] || [ ! -x "$HERMES_HOME" ]; then
        fail_unwritable "$HERMES_HOME"
    fi
fi

MUTABLE_DIRS=(
    "$HERMES_HOME/cron"
    "$HERMES_HOME/sessions"
    "$HERMES_HOME/logs"
    "$HERMES_HOME/memories"
    "$HERMES_HOME/skills"
    "$HERMES_HOME/pairing"
    "$HERMES_HOME/hooks"
    "$HERMES_HOME/image_cache"
    "$HERMES_HOME/audio_cache"
    "$HERMES_HOME/workspace"
    "$HERMES_HOME/skins"
    "$HERMES_HOME/plans"
    "$HERMES_HOME/home"
    "$HERMES_HOME/jev"
    "$HERMES_HOME/secrets"
    "$HERMES_HOME/scripts"
)
MUTABLE_FILES=(
    "$HERMES_HOME/config.yaml"
    "$HERMES_HOME/.env"
    "$HERMES_HOME/auth.json"
    "$HERMES_HOME/gateway.pid"
    "$HERMES_HOME/state.db"
    "$HERMES_HOME/state.db-wal"
    "$HERMES_HOME/state.db-shm"
    "$HERMES_HOME/sessions/sessions.json"
    "$HERMES_HOME/cron/jobs.json"
    "$HERMES_HOME/jev/routing.json"
    "$HERMES_HOME/jev/state.json"
)

# Verify existing mutable directories and files on partially migrated volumes
# before starting server.py, which otherwise catches write failures in the
# background while /health continues returning HTTP 200 (#421).
if [ -d "$HERMES_HOME" ]; then
    for d in "${MUTABLE_DIRS[@]}"; do
        if [ -e "$d" ] || [ -L "$d" ]; then
            if [ ! -d "$d" ] || [ ! -r "$d" ] || [ ! -w "$d" ] || [ ! -x "$d" ]; then
                fail_unwritable "$d"
            fi
        fi
    done
    for f in "${MUTABLE_FILES[@]}"; do
        if [ -e "$f" ] || [ -L "$f" ]; then
            if [ ! -r "$f" ] || [ ! -w "$f" ]; then
                fail_unwritable "$f"
            fi
        fi
    done
    # Verify writable append/update state files in active runtime directories without
    # rejecting intentionally read-only Git objects (checkpoints/, workspace/.git) or symlinks.
    for rt_dir in "$HERMES_HOME/logs" "$HERMES_HOME/sessions" "$HERMES_HOME/cron" "$HERMES_HOME/pairing" "$HERMES_HOME/jev"; do
        if [ -d "$rt_dir" ]; then
            while IFS= read -r -d '' rt_file; do
                if [ ! -r "$rt_file" ] || [ ! -w "$rt_file" ]; then
                    fail_unwritable "$rt_file"
                fi
            done < <(find "$rt_dir" -mindepth 1 -maxdepth 2 -type f -print0)
        fi
    done
    bad_owned="$(find "$HERMES_HOME" -mindepth 1 -xdev \( ! -user "$(id -u)" -o \( -type d ! -perm -0700 \) \) -print -quit)"
    [ -z "$bad_owned" ] || fail_unwritable "$bad_owned"
fi

# Create the private state root before seeding subdirs/secrets so an empty
# mounted /data volume never leaves .hermes mode 0755 or .env mode 0644 (#423).
if [ ! -e "$HERMES_HOME" ]; then
    mkdir -m 0700 "$HERMES_HOME"
fi
if ! chmod 0700 "$HERMES_HOME" 2>/dev/null; then
    fail_unwritable "$HERMES_HOME"
fi

# Mirror dashboard-ref-only's startup: create every directory hermes expects
# and seed a default config.yaml if the volume is empty. Without these,
# `hermes dashboard` endpoints that hit logs/, sessions/, cron/, etc. can fail
# with opaque errors even though no auth is actually involved.
old_umask=$(umask)
umask 077
mkdir -p "$HERMES_HOME/cron" "$HERMES_HOME/sessions" "$HERMES_HOME/logs" \
         "$HERMES_HOME/memories" "$HERMES_HOME/skills" "$HERMES_HOME/pairing" \
         "$HERMES_HOME/hooks" "$HERMES_HOME/image_cache" "$HERMES_HOME/audio_cache" \
         "$HERMES_HOME/workspace" "$HERMES_HOME/skins" "$HERMES_HOME/plans" \
         "$HERMES_HOME/home"

if [ ! -f "$HERMES_HOME/config.yaml" ] && [ -f "$CLI_CONFIG_EXAMPLE" ]; then
  cp "$CLI_CONFIG_EXAMPLE" "$HERMES_HOME/config.yaml"
  chmod 0600 "$HERMES_HOME/config.yaml"
fi

if [ ! -f "$HERMES_HOME/.env" ]; then
  : > "$HERMES_HOME/.env"
  chmod 0600 "$HERMES_HOME/.env"
fi

# Bootstrap OAuth tokens from env var (e.g. xAI Grok SuperGrok).
# Set HERMES_AUTH_JSON_BOOTSTRAP to the contents of a locally-generated
# ~/.hermes/auth.json. Written only once — subsequent token refreshes update
# the file in place on the persistent volume.
if [ ! -f "$HERMES_HOME/auth.json" ] && [ -n "${HERMES_AUTH_JSON_BOOTSTRAP}" ]; then
  printf '%s' "${HERMES_AUTH_JSON_BOOTSTRAP}" > "$HERMES_HOME/auth.json"
  chmod 0600 "$HERMES_HOME/auth.json"
fi
umask "$old_umask"

# Clear any stale gateway PID file left over from the previous container.
# `hermes gateway` writes /data/.hermes/gateway.pid on start but does not
# remove it on SIGTERM. Since /data is a persistent volume, the file
# survives container restarts and causes every subsequent boot to exit with
# "ERROR gateway.run: PID file race lost to another gateway instance".
# No hermes process can be running at this point (we're pre-exec in a fresh
# container), so removing the file unconditionally is safe.
rm -f "$HERMES_HOME/gateway.pid"

# One-shot recovery from a corrupted /data/.hermes layout left by ad-hoc
# diagnostics on 2026-05-13: the sessions index was archived without restoring
# sessions.json. Hook quarantine below now validates hook syntax generically, so
# do not disable named hooks here; telegram-noreply-filter is an active
# production hook.
if [ ! -f "$HERMES_HOME/sessions/sessions.json" ] && \
   [ -f "$HERMES_HOME/sessions/_archive_20260513/sessions.json.bak" ]; then
  cp "$HERMES_HOME/sessions/_archive_20260513/sessions.json.bak" \
     "$HERMES_HOME/sessions/sessions.json"
fi

# Safety net for user hooks: a syntactically broken handler.py crashes
# gateway:startup and (depending on Hermes loader version) can block boot.
# Quarantine any handler.py that fails py_compile before Hermes loads it.
QUARANTINE="$HERMES_HOME/hooks/_failed_validation_$(date +%Y%m%d%H%M%S)"
for hook_dir in "$HERMES_HOME"/hooks/*/; do
  [ -d "$hook_dir" ] || continue
  case "$(basename "$hook_dir")" in
    _disabled_*|_failed_validation_*) continue ;;
  esac
  handler="$hook_dir/handler.py"
  if [ -f "$handler" ]; then
    if ! python3 -c "import py_compile,sys; py_compile.compile('$handler', doraise=True)" >/dev/null 2>&1; then
      mkdir -p "$QUARANTINE"
      mv "$hook_dir" "$QUARANTINE/" 2>/dev/null || true
      echo "[start.sh] quarantined broken hook: $(basename "$hook_dir") -> $QUARANTINE" >&2
    fi
  fi
done

if [ "${HERMES_START_PREFLIGHT_ONLY:-0}" = "1" ]; then
  exit 0
fi

# Dashboard watchdog: server.py's lifespan() is supposed to spawn `hermes dashboard`
# as a managed subprocess on 127.0.0.1:9119, but this has been observed to silently
# fail on some boot paths (no [dashboard] log lines, port 9119 never binds — leaving
# the reverse-proxy `/` returning 503 even after admin login). This safety net waits
# 30s for server.py to start, then if 9119 still isn't listening, spawns the
# subprocess ourselves. Idempotent: if server.py succeeded, the port check passes
# and we skip the spawn. Logs go to /data/.hermes/logs/dashboard.log for diagnostics.
(
  sleep 30
  if ! python3 -c "import socket; s=socket.socket(); s.settimeout(1); s.connect(('127.0.0.1', 9119))" 2>/dev/null; then
    echo "[start.sh watchdog] dashboard not listening on 9119 after 30s; spawning hermes dashboard" >&2
    mkdir -p "$HERMES_HOME/logs"
    nohup hermes dashboard --host 127.0.0.1 --port 9119 --no-open --skip-build </dev/null >>"$HERMES_HOME/logs/dashboard.log" 2>&1 &
    disown
  else
    echo "[start.sh watchdog] dashboard already listening on 9119; no-op" >&2
  fi
) &

exec python /app/server.py
