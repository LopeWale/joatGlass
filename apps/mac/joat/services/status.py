"""Engine → shell status channel.

The Mac app needs to render what the assistant is DOING (glasses link, mic,
notification channel, last exchange) — not a log tail. The engine publishes
a small JSON snapshot; the app polls it.

A file, not a socket: it needs no second port, survives either side
restarting independently, and a stale file is self-evidently stale via its
`at` timestamp. Writes are atomic (tmp + replace) so the reader can never
observe a half-written snapshot.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import tempfile
import time
from collections.abc import Callable, Mapping, Sequence
from pathlib import Path
from typing import Any

log = logging.getLogger(__name__)

DEFAULT_PATH = Path(
    "~/Library/Application Support/JOAT/status.json"
).expanduser()

_RESERVED_SAFE_PROJECTIONS = frozenset({
    "openclaw", "agent_terminal", "personal_data", "a2a_connections", "phone",
})
_OPENCLAW_STATES = frozenset({
    "not_configured",
    "checking",
    "approval_required",
    "connected_read_only",
    "connected_operator",
    "disconnected",
    "failed",
})
_AGENT_TERMINAL_STATES = frozenset({
    "unavailable",
    "approval_required",
    "ready",
    "running",
    "blocked",
})
_PERSONAL_DATA_STATES = frozenset({
    "checking",
    "not_configured",
    "authorization_required",
    "ready",
    "unavailable",
    "protocol_error",
})
_SAFE_REASONS = frozenset({
    "",
    "endpoint_missing",
    "checking_pairing",
    "device_approval_required",
    "write_scope_required",
    "gateway_not_ready",
    # The dial classifier's split of "gateway_not_ready" (2026-09-06): the
    # host refused the port (its Serve front is down; the gateway behind
    # it may be alive), versus the host cannot be reached at all.
    "endpoint_refused",
    "host_unreachable",
    "dedicated_session_not_proven",
    "tools_enabled",
    "history_recovery_required",
    "connection_closed",
    "protocol_rejected",
    "native_credentials_unavailable",
})
_PHONE_MESSAGES_STATES = frozenset({
    "off", "unreadable", "checking", "not_responding", "read_only", "ready",
})
_AGENT_PROVIDERS = frozenset({"claude", "codex", "antigravity"})
_AGENT_STATES = frozenset({
    "not_installed", "signed_out", "checking", "ready", "running", "approval_required",
})
_MODEL_PATTERN = re.compile(r"[A-Za-z0-9._-]{1,80}")
_HOST_PATTERN = re.compile(
    r"^(?=.{1,253}$)[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$"
)


class StatusPublisher:
    """Mutable snapshot of engine state, flushed on every change."""

    def __init__(self, path: Path = DEFAULT_PATH) -> None:
        self._path = path
        self._state: dict[str, Any] = {
            "at": time.time(),
            "glasses": "disconnected",
            "device": "",
            "mic": "off",
            "notifications": "off",
            "stt": "off",
            "llm": "off",
            "openclaw": {
                "state": "not_configured",
                "endpoint_host": "",
                "scopes": [],
                "reason": "endpoint_missing",
            },
            "agent_terminal": {
                "state": "unavailable",
                "reason": "gateway_not_ready",
            },
            # EventKit TCC and the app-owned engine bridge are independent
            # facts. This fixed-state projection deliberately carries no
            # socket path, error string, calendar/list identity, or content.
            "personal_data": {"state": "checking"},
            "a2a_connections": {},
            # JOAT Brain on the wearer's iPhone, which owns the glasses. The
            # Mac knows only when that phone last asked it for something, and
            # what it can offer; never addresses, accounts or content.
            "phone": {"last_seen": 0.0, "messages": "off", "agents": []},
            "last_transcript": "",
            "last_reply": "",
            "last_card": "",
            # "session" and counts.debates were dead schema — written into
            # every snapshot, decoded by the shell, displayed by nothing,
            # and updated by nothing.
            "counts": {"utterances": 0, "cards": 0},
        }
        self._path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self._path.parent, 0o700)
        self.flush()

    def get(self, key: str, default: str = "") -> str:
        """Read one snapshot field (the sysmenu 'repeat' action needs
        last_reply back)."""
        value = self._state.get(key, default)
        return value if isinstance(value, str) else default

    def set(self, **fields: Any) -> None:
        if _RESERVED_SAFE_PROJECTIONS.intersection(fields):
            raise ValueError("OpenClaw fields require dedicated status methods")
        self._state.update(fields)
        self.flush()

    def set_openclaw(
        self,
        *,
        state: str,
        endpoint_host: str,
        scopes: Sequence[str],
        reason: str,
    ) -> None:
        """Publish connection proof without accepting secret-bearing text."""

        normalized_host = endpoint_host.lower().rstrip(".")
        safe_scopes = list(scopes)
        if state not in _OPENCLAW_STATES:
            raise ValueError("invalid OpenClaw state")
        if normalized_host and not _HOST_PATTERN.fullmatch(normalized_host):
            raise ValueError("invalid OpenClaw endpoint host")
        if (
            len(set(safe_scopes)) != len(safe_scopes)
            or any(scope not in {"operator.read", "operator.write"} for scope in safe_scopes)
        ):
            raise ValueError("invalid OpenClaw scopes")
        if reason not in _SAFE_REASONS:
            raise ValueError("invalid OpenClaw reason")
        self._state["openclaw"] = {
            "state": state,
            "endpoint_host": normalized_host,
            "scopes": safe_scopes,
            "reason": reason,
        }
        self.flush()

    def set_agent_terminal(self, *, state: str, reason: str) -> None:
        """Publish capability state using fixed, non-sensitive reason codes."""

        if state not in _AGENT_TERMINAL_STATES:
            raise ValueError("invalid Agent Terminal state")
        if reason not in _SAFE_REASONS:
            raise ValueError("invalid Agent Terminal reason")
        self._state["agent_terminal"] = {"state": state, "reason": reason}
        self.flush()

    def set_a2a_connection(self, profile_id: str, *, state: str, reason: str = "") -> None:
        """Fixed connection metadata only; never peer secrets or remote text."""
        if not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", profile_id):
            raise ValueError("invalid A2A profile identity")
        if state not in {"unprepared", "checking", "ready", "running", "input_required",
                         "auth_required", "failed", "unknown", "cancelled", "closed"}:
            raise ValueError("invalid A2A state")
        # Unknown adapter reasons degrade to a fixed code. A future adapter
        # cannot accidentally persist a provider payload as status text.
        allowed = {"", "credentials_missing", "authentication_failed", "input_required",
                   "auth_required", "outcome_unknown", "cancel_unconfirmed", "cancelled",
                   "task_failed", "task_rejected", "protocol_error", "unreachable",
                   "timeout", "unsupported", "context_changed", "configuration_invalid"}
        safe_reason = reason if reason in allowed else "protocol_error"
        connections = dict(self._state["a2a_connections"])
        connections[profile_id] = {"state": state, "reason": safe_reason}
        self._state["a2a_connections"] = connections
        self.flush()

    def set_personal_data(self, *, state: str) -> None:
        """Publish only the EventKit bridge state needed by the Mac shell.

        ``full access`` is reported by the signed Mac app itself. This state
        is the separate answer to whether the app-launched engine can reach
        that owner-only bridge right now, so the wearer is never told to
        reconnect a permission that is already granted.
        """

        if state not in _PERSONAL_DATA_STATES:
            raise ValueError("invalid personal-data bridge state")
        self._state["personal_data"] = {"state": state}
        self.flush()

    def mark_phone_seen(self) -> None:
        """The paired iPhone just made an authorized request. The heartbeat
        writes it out, so a polling phone never costs a file write each time."""
        self._state["phone"] = {**self._state["phone"], "last_seen": time.time()}

    def set_phone_services(
        self, *, messages: str, agents: Sequence[Mapping[str, str]],
    ) -> None:
        """What this Mac can do for the iPhone, as fixed states only."""
        if messages not in _PHONE_MESSAGES_STATES:
            raise ValueError("invalid phone Messages state")
        safe_agents: list[dict[str, str]] = []
        for agent in agents:
            provider, state = agent["provider"], agent["state"]
            if provider not in _AGENT_PROVIDERS:
                raise ValueError("invalid agent provider")
            if state not in _AGENT_STATES:
                raise ValueError("invalid agent state")
            model = agent.get("model", "")
            safe_agents.append({
                "provider": provider,
                "state": state,
                "model": model if _MODEL_PATTERN.fullmatch(model) else "",
            })
        self._state["phone"] = {
            **self._state["phone"], "messages": messages, "agents": safe_agents,
        }

    def agent_terminal_projection(self) -> dict[str, str | bool]:
        """The only terminal data permitted to leave the Mac status model."""
        terminal = dict(self._state["agent_terminal"])
        openclaw = dict(self._state["openclaw"])
        state = str(terminal["state"])
        return {
            "state": state,
            "reason": str(terminal["reason"]),
            "endpoint_host": str(openclaw["endpoint_host"]),
            # This means the local session preflight was clean, not that the
            # remote gateway remains tool-free for the full later run.
            "no_tools_checked": state in {"ready", "running"}
            and str(terminal["reason"]) == "",
        }

    def bump(self, counter: str) -> None:
        counts = dict(self._state["counts"])
        counts[counter] = counts.get(counter, 0) + 1
        self._state["counts"] = counts
        self.flush()

    async def heartbeat(
        self, interval_s: float = 5.0, refresh: Callable[[], None] | None = None,
    ) -> None:
        """Re-stamp the snapshot on a timer.

        set()/bump() fire only on EVENTS, but the shell declares a snapshot
        stale after 15s and blanks every field — so a healthy idle engine
        looked identical to a dead one within 15 seconds of the last
        utterance, while the (ungated) counters kept ticking. Interval must
        stay well under that window.
        """
        while True:
            if refresh is not None:
                try:
                    refresh()
                except Exception:
                    # Liveness must outlast one bad projection.
                    log.exception("status refresh failed")
            self.flush()
            await asyncio.sleep(interval_s)

    def flush(self) -> None:
        self._state["at"] = time.time()
        try:
            fd, tmp = tempfile.mkstemp(dir=self._path.parent, suffix=".tmp")
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w") as fh:
                json.dump(self._state, fh)
            os.replace(tmp, self._path)  # atomic for the reader
            os.chmod(self._path, 0o600)
        except OSError:
            pass  # status is best-effort; never take the engine down for it
