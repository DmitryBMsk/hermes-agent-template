from __future__ import annotations

import asyncio
from unittest.mock import AsyncMock

import starlette.testclient

import server


class _FakeProc:
    def __init__(self, pid: int) -> None:
        self.pid = pid
        self.returncode: int | None = None
        self.terminated = False

    def terminate(self) -> None:
        self.terminated = True
        self.returncode = 0

    def kill(self) -> None:
        self.returncode = -9

    async def wait(self) -> int:
        return self.returncode if self.returncode is not None else 0


def test_dashboard_restart_stops_increments_and_respawns() -> None:
    dash = server.Dashboard()
    procs = [_FakeProc(101), _FakeProc(202)]
    calls: list[str] = []

    async def fake_start() -> None:
        calls.append("start")
        dash.proc = procs[len(calls) - 1]

    dash.start = fake_start  # type: ignore[method-assign]

    async def _exercise() -> None:
        await dash.start()
        assert dash.status() == {"state": "running", "pid": 101, "restarts": 0}
        await dash.restart()
        assert procs[0].terminated is True
        assert dash.status() == {"state": "running", "pid": 202, "restarts": 1}

    asyncio.run(_exercise())


def test_dashboard_restart_endpoint_requires_auth_and_dispatches_restart(monkeypatch) -> None:
    restarted = AsyncMock()
    monkeypatch.setattr(server.dash, "restart", restarted)

    with starlette.testclient.TestClient(server.app) as client:
        unauth = client.post("/setup/api/dashboard/restart")
        assert unauth.status_code == 401
        assert restarted.await_count == 0

    monkeypatch.setattr(server, "guard", lambda _req: None)
    with starlette.testclient.TestClient(server.app) as client:
        ok = client.post("/setup/api/dashboard/restart")
        assert ok.status_code == 200
        assert ok.json() == {"ok": True}
    assert restarted.await_count == 1
