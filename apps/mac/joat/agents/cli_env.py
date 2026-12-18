"""The environment the subscription CLIs are launched with (RULES.md #9, #10).

Every launch of the official ``claude`` and ``codex`` binaries runs on the
wearer's subscription login: the assistant seats, the Brainstorm seats, the
QuickNote completer and the phone's sign-in. A credential, provider switch
or endpoint the brain inherited from its shell would move a turn off that
login, onto a metered bill or another server, without anyone choosing it.
Every launch therefore drops the same list, and no path can narrow it.
"""

from __future__ import annotations

import os
import socket
from collections.abc import Iterable, MutableMapping
from urllib.parse import urlsplit

STRIP_ENV: tuple[str, ...] = (
    # Claude Code ranks each of these above a /login subscription
    # (code.claude.com/docs/en/authentication, "Authentication precedence"):
    # a cloud provider, a bearer token, an API key — always used under -p —
    # and an Anthropic profile or federation credential.
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
    "CLAUDE_CODE_USE_ANTHROPIC_AWS",
    "ANTHROPIC_AUTH_TOKEN",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_PROFILE",
    "ANTHROPIC_FEDERATION_RULE_ID",
    "ANTHROPIC_ORGANIZATION_ID",
    # Sends every request, the login with it, to another server.
    "ANTHROPIC_BASE_URL",
    # `codex exec` takes CODEX_API_KEY over the ChatGPT login ("API key via
    # env var takes precedence over any other auth method",
    # openai/codex codex-rs/login/src/auth/manager.rs), and OPENAI_API_KEY is
    # the key every OpenAI client reads.
    "CODEX_API_KEY",
    "OPENAI_API_KEY",
)
"""Never inherited by any subscription CLI launch."""


_PROXY_ENV = ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy")
_CA_ENV = (
    "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE", "NODE_EXTRA_CA_CERTS", "AWS_CA_BUNDLE",
    "PIP_CERT", "GIT_SSL_CAINFO", "GRPC_DEFAULT_SSL_ROOTS_FILE_PATH", "npm_config_cafile",
)


def _is_dead_local_proxy(value: str) -> bool:
    """A proxy on this Mac that nothing is listening on."""
    try:
        parts = urlsplit(value if "://" in value else f"http://{value}")
        host, port = parts.hostname, parts.port
    except ValueError:
        return False
    if host not in ("127.0.0.1", "localhost", "::1") or port is None:
        return False
    try:
        with socket.create_connection((host, port), timeout=0.5):
            return False
    except OSError:
        return True


def drop_dead_proxy(env: MutableMapping[str, str]) -> list[str]:
    """Remove a finished sandbox's proxy and certificates; return the names removed.

    JOAT opened from a coding agent's shell inherits that agent's private proxy. Once the
    agent exits, every request from the brain and its CLIs is refused: 2026-12-18, Claude
    retried for 90 s per question and every news feed failed.
    """
    dead = [name for name in _PROXY_ENV if _is_dead_local_proxy(env.get(name, ""))]
    dead += [name for name in _CA_ENV if env.get(name) and not os.path.exists(env[name])]
    for name in dead:
        del env[name]
    return dead


def cli_env(extra: Iterable[str] = ()) -> dict[str, str]:
    """The brain's environment for one CLI launch: everything but
    `STRIP_ENV` and `extra`, with the CLIs' telemetry off."""
    dropped = frozenset((*STRIP_ENV, *extra))
    env = {key: value for key, value in os.environ.items() if key not in dropped}
    env["OTEL_SDK_DISABLED"] = "true"
    drop_dead_proxy(env)
    return env


__all__ = ["STRIP_ENV", "cli_env", "drop_dead_proxy"]
