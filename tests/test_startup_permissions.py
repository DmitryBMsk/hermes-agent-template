"""Startup permission and privacy tests for Railway volume mounts (#421, #423)."""
from __future__ import annotations

import os
import stat
import subprocess
from pathlib import Path

import server

ROOT = Path(__file__).resolve().parents[1]
START_SH = ROOT / "start.sh"


def _run_preflight(data_dir: Path, example_cfg: Path | None = None) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env["HERMES_DATA_DIR"] = str(data_dir)
    env["HERMES_HOME"] = str(data_dir / ".hermes")
    env["HERMES_START_PREFLIGHT_ONLY"] = "1"
    env["HERMES_AUTH_JSON_BOOTSTRAP"] = ""
    if example_cfg is not None:
        env["CLI_CONFIG_EXAMPLE"] = str(example_cfg)
    else:
        env["CLI_CONFIG_EXAMPLE"] = str(data_dir / "missing-cli-config.yaml")
    return subprocess.run(
        ["bash", str(START_SH)],
        capture_output=True,
        text=True,
        env=env,
        check=False,
    )


def test_empty_volume_creates_private_state_dir_and_secret_files(tmp_path: Path) -> None:
    """Empty writable mount must create .hermes mode 0700 and .env/config.yaml mode 0600 (#423)."""
    data_dir = tmp_path / "data"
    data_dir.mkdir(mode=0o755)
    sample_cfg = tmp_path / "cli-config.yaml.example"
    sample_cfg.write_text("model:\n  default: test\n", encoding="utf-8")

    proc = _run_preflight(data_dir, example_cfg=sample_cfg)
    assert proc.returncode == 0, proc.stderr

    hermes_dir = data_dir / ".hermes"
    env_file = hermes_dir / ".env"
    cfg_file = hermes_dir / "config.yaml"

    assert stat.S_IMODE(hermes_dir.stat().st_mode) == 0o700
    assert stat.S_IMODE(env_file.stat().st_mode) == 0o600
    assert stat.S_IMODE(cfg_file.stat().st_mode) == 0o600


def test_partially_migrated_unwritable_state_fails_closed_with_path(tmp_path: Path) -> None:
    """Writable .hermes with an unwritable config.yaml or subdir must fail before server start (#421)."""
    if os.geteuid() == 0:
        # Root ignores DAC write bits; test runs under unprivileged user in CI/local.
        return

    data_dir = tmp_path / "data"
    hermes_dir = data_dir / ".hermes"
    hermes_dir.mkdir(parents=True, mode=0o700)
    cfg = hermes_dir / "config.yaml"
    cfg.write_text("model:\n  default: x\n", encoding="utf-8")
    cfg.chmod(0o444)

    proc = _run_preflight(data_dir)
    cfg.chmod(0o600)
    assert proc.returncode != 0
    assert str(cfg) in proc.stderr

    cron_dir = hermes_dir / "cron"
    cron_dir.mkdir(mode=0o555)
    proc_dir = _run_preflight(data_dir)
    cron_dir.chmod(0o700)
    assert proc_dir.returncode != 0
    assert str(cron_dir) in proc_dir.stderr

    logs_dir = hermes_dir / "logs"
    logs_dir.mkdir(mode=0o700)
    agent_log = logs_dir / "agent.log"
    agent_log.write_text("boot\n", encoding="utf-8")
    agent_log.chmod(0o444)
    proc_log = _run_preflight(data_dir)
    agent_log.chmod(0o600)
    assert proc_log.returncode != 0
    assert str(agent_log) in proc_log.stderr

    # Nested 0555 directory fails closed, while read-only Git objects and symlinks pass (#416).
    nested_dir = hermes_dir / "memories" / "sub"
    nested_dir.mkdir(parents=True, mode=0o700)
    nested_dir.chmod(0o555)
    proc_nested = _run_preflight(data_dir)
    nested_dir.chmod(0o700)
    assert proc_nested.returncode != 0
    assert str(nested_dir) in proc_nested.stderr

    git_obj = hermes_dir / "workspace" / ".git" / "objects" / "ab" / "1234"
    git_obj.parent.mkdir(parents=True, mode=0o700)
    git_obj.write_bytes(b"obj")
    git_obj.chmod(0o444)
    ckpt_idx = hermes_dir / "checkpoints" / "pack-abc.idx"
    ckpt_idx.parent.mkdir(parents=True, mode=0o700)
    ckpt_idx.write_bytes(b"idx")
    ckpt_idx.chmod(0o444)
    dangling = hermes_dir / "workspace" / "dangling-link"
    dangling.symlink_to("/nonexistent/target")
    proc_ro = _run_preflight(data_dir)
    assert proc_ro.returncode == 0, proc_ro.stderr


def test_write_env_enforces_private_modes(tmp_path: Path) -> None:
    hermes_dir = tmp_path / "nested" / ".hermes"
    env_path = hermes_dir / ".env"
    server.write_env(env_path, {"LLM_MODEL": "gpt-test", "TELEGRAM_BOT_TOKEN": "tok"})
    assert stat.S_IMODE(hermes_dir.stat().st_mode) == 0o700
    assert stat.S_IMODE(env_path.stat().st_mode) == 0o600
