"""The installer must not replace JOAT under a running JOAT."""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "build_app.sh"


@pytest.mark.parametrize(("running", "message"), [(True, "JOAT is running"), (False, "xcodegen missing")])
def test_install_stops_first_while_joat_runs(tmp_path: Path, running: bool, message: str) -> None:
    # An empty PATH apart from these: the script can never reach a real build.
    pgrep = tmp_path / "pgrep"
    pgrep.write_text(f"#!/bin/sh\nexit {0 if running else 1}\n")
    pgrep.chmod(0o755)
    for tool in ("dirname", "sed", "tail"):
        os.symlink(f"/usr/bin/{tool}", tmp_path / tool)
    done = subprocess.run(
        ["/bin/bash", str(SCRIPT), "--install"],
        env={"PATH": str(tmp_path), "JOAT_TEAM_ID": "TEAMID"}, capture_output=True, text=True, timeout=20,
    )
    assert done.returncode == 1
    assert message in done.stderr
