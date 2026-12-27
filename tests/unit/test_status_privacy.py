from __future__ import annotations

import asyncio
import os
import json
from pathlib import Path

import pytest

from joat.services.status import StatusPublisher


def test_status_projection_and_directory_are_owner_only(tmp_path: Path) -> None:
    directory = tmp_path / "support"
    path = directory / "status.json"

    status = StatusPublisher(path=path)
    status.set(last_transcript="private words")

    assert os.stat(directory).st_mode & 0o777 == 0o700
    assert os.stat(path).st_mode & 0o777 == 0o600
    assert "private words" in path.read_text()


def test_personal_data_status_is_fixed_and_rejects_diagnostic_text(tmp_path: Path) -> None:
    path = tmp_path / "status.json"
    status = StatusPublisher(path=path)

    status.set_personal_data(state="unavailable")

    snapshot = json.loads(path.read_text())
    assert snapshot["personal_data"] == {"state": "unavailable"}
    with pytest.raises(ValueError, match="personal-data bridge state"):
        status.set_personal_data(state="socket /private/path: leaked reminder")


def test_disconnected_glasses_projection_clears_the_stale_device_identity(tmp_path: Path) -> None:
    """A prior G2 serial must not make a disconnected link look live."""

    path = tmp_path / "status.json"
    status = StatusPublisher(path=path)
    status.set(glasses="connected", device="g2 / S2001234567890", mic="streaming")

    status.set(glasses="disconnected", device="", mic="off")

    snapshot = json.loads(path.read_text())
    assert snapshot["glasses"] == "disconnected"
    assert snapshot["device"] == ""
    assert snapshot["mic"] == "off"


def test_phone_services_are_fixed_states_without_account_details(tmp_path: Path) -> None:
    path = tmp_path / "status.json"
    status = StatusPublisher(path=path)
    assert json.loads(path.read_text())["phone"] == {
        "last_seen": 0.0, "messages": "off", "agents": [],
    }

    status.mark_phone_seen()
    status.set_phone_services(messages="ready", agents=[
        {"provider": "claude", "state": "ready", "model": "default"},
        {"provider": "codex", "state": "signed_out", "model": "someone@example.com private"},
    ])
    status.flush()

    phone = json.loads(path.read_text())["phone"]
    assert phone["last_seen"] > 0
    assert phone["messages"] == "ready"
    assert phone["agents"] == [
        {"provider": "claude", "state": "ready", "model": "default"},
        {"provider": "codex", "state": "signed_out", "model": ""},
    ]
    with pytest.raises(ValueError):
        status.set_phone_services(messages="text from Sam", agents=[])
    with pytest.raises(ValueError):
        status.set_phone_services(messages="ready", agents=[{"provider": "claude", "state": "oops"}])
    with pytest.raises(ValueError):
        status.set(phone={"messages": "raw"})


async def test_heartbeat_survives_a_failing_refresh(tmp_path: Path) -> None:
    path = tmp_path / "status.json"
    status = StatusPublisher(path=path)
    first = json.loads(path.read_text())["at"]

    def broken() -> None:
        raise RuntimeError("no")

    beat = asyncio.create_task(status.heartbeat(0.01, refresh=broken))
    await asyncio.sleep(0.05)
    assert not beat.done()
    beat.cancel()
    assert json.loads(path.read_text())["at"] > first
