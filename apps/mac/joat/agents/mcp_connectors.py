"""Owner-only (`0600`) storage and validation for Streamable HTTP MCP connectors
synced from `JOAT Brain` on iPhone (`/terminal/v1/config` `action: "connectors.sync"`).

Shared across `ClaudeCodeTerminalAgent`, `CodexTerminalAgent`, and
`AntigravityTerminalAgent`. Raw bearer tokens and custom header values are
stored at `0600` on disk and NEVER serialized in `/terminal/v1/state` or passed
on subprocess CLI `argv`.
"""

from __future__ import annotations

import json
import logging
import re
import stat
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Mapping
from urllib.parse import urlparse

from .antigravity_terminal import JOAT_DIR, _write_private

log = logging.getLogger(__name__)

DEFAULT_CONNECTORS_PATH = JOAT_DIR / "mcp-connectors.json"
MAX_SYNCED_CONNECTORS = 16
MAX_TOOLS_PER_CONNECTOR = 64

_SLUG_RE = re.compile(r"^[a-z][a-z0-9_-]{1,23}$")
_TOOL_RE = re.compile(r"^[A-Za-z0-9_.-]{1,128}$")
_HEADER_NAME_RE = re.compile(r"^[A-Za-z0-9-]{1,64}$")
_RESERVED_SLUGS = frozenset({"joat", "all", "coordinator"})
_FORBIDDEN_HEADERS = frozenset({
    "host",
    "content-length",
    "transfer-encoding",
    "connection",
    "keep-alive",
    "upgrade",
    "te",
    "trailer",
    "proxy-authorization",
})
_APPROVAL_POLICIES = frozenset({"confirm_writes", "always_confirm", "auto_allow"})


def _validate_slug(raw: Any) -> str:
    slug = str(raw or "").strip().lower()
    if slug in _RESERVED_SLUGS:
        raise ValueError(f"Connector slug '{slug}' is reserved by JOAT")
    if not _SLUG_RE.fullmatch(slug):
        raise ValueError(f"Invalid connector slug '{raw}': expected 2-24 lowercase [a-z0-9_-]")
    return slug


def _validate_url(raw: Any) -> str:
    url = str(raw or "").strip()
    parsed = urlparse(url)
    scheme = (parsed.scheme or "").lower()
    host = (parsed.hostname or "").lower()
    if not scheme or not host:
        raise ValueError("Connector URL must be a valid HTTPS URL")
    if scheme == "https":
        return url
    if scheme == "http" and host in ("127.0.0.1", "localhost", "::1"):
        return url
    raise ValueError("Remote MCP connectors must use HTTPS (plain HTTP allowed only on loopback)")


def _normalize_token(raw: Any) -> str | None:
    if raw is None or isinstance(raw, bool):
        return None
    val = str(raw).strip()
    if val.lower().startswith("bearer "):
        val = val[7:].strip()
    if "\r" in val or "\n" in val or "\x00" in val:
        raise ValueError("Bearer token must not contain control newlines")
    return val or None


def _validate_headers(raw: Any) -> dict[str, str]:
    if raw is None:
        return {}
    if not isinstance(raw, Mapping):
        raise ValueError("Connector headers must be an object")
    cleaned: dict[str, str] = {}
    for k, v in raw.items():
        name = str(k or "").strip()
        if not _HEADER_NAME_RE.fullmatch(name):
            raise ValueError(f"Invalid HTTP header name '{name}'")
        if name.lower() in _FORBIDDEN_HEADERS:
            raise ValueError(f"Forbidden HTTP header '{name}'")
        if v is None or isinstance(v, bool):
            continue
        val = str(v).strip()
        if "\r" in val or "\n" in val or "\x00" in val:
            raise ValueError(f"HTTP header '{name}' value contains invalid newline characters")
        if val:
            cleaned[name] = val
    return cleaned


def _clean_tool_list(raw: Any) -> tuple[str, ...]:
    if not isinstance(raw, list):
        return ()
    out: list[str] = []
    seen: set[str] = set()
    for item in raw:
        if not isinstance(item, str):
            continue
        t = item.strip()
        if t and _TOOL_RE.fullmatch(t) and t not in seen:
            seen.add(t)
            out.append(t)
            if len(out) >= MAX_TOOLS_PER_CONNECTOR:
                break
    return tuple(out)


@dataclass(frozen=True)
class SyncedMcpConnector:
    slug: str
    title: str
    url: str
    enabled: bool
    approval_policy: str = "confirm_writes"
    bearer_token: str | None = None
    headers: Mapping[str, str] = None  # type: ignore[assignment]
    auto_allow_tools: tuple[str, ...] = ()
    confirm_tools: tuple[str, ...] = ()
    disabled_tools: tuple[str, ...] = ()

    def __post_init__(self) -> None:
        if self.headers is None:
            object.__setattr__(self, "headers", {})
        else:
            object.__setattr__(self, "headers", dict(self.headers))

    @property
    def has_auth(self) -> bool:
        return bool(self.bearer_token or self.headers)

    @property
    def confirm_all(self) -> bool:
        return self.approval_policy == "always_confirm"

    def all_headers(self) -> dict[str, str]:
        merged = dict(self.headers)
        if self.bearer_token and "Authorization" not in merged and "authorization" not in merged:
            merged["Authorization"] = f"Bearer {self.bearer_token}"
        return merged

    def env_slug(self) -> str:
        return re.sub(r"[^A-Z0-9]", "_", self.slug.upper())

    def public_state(self) -> dict[str, Any]:
        return {
            "slug": self.slug,
            "title": self.title,
            "url": self.url,
            "enabled": self.enabled,
            "hasAuth": self.has_auth,
            "disabledToolsCount": len(self.disabled_tools),
        }

    def to_disk_dict(self) -> dict[str, Any]:
        data: dict[str, Any] = {
            "slug": self.slug,
            "title": self.title,
            "url": self.url,
            "enabled": self.enabled,
            "approvalPolicy": self.approval_policy,
            "autoAllowTools": list(self.auto_allow_tools),
            "confirmTools": list(self.confirm_tools),
            "disabledTools": list(self.disabled_tools),
        }
        if self.bearer_token:
            data["bearerToken"] = self.bearer_token
        if self.headers:
            data["headers"] = dict(self.headers)
        return data


class McpConnectorStore:
    """Owner-only (`0600`) persistence for synced Streamable HTTP MCP servers."""

    def __init__(self, path: Path = DEFAULT_CONNECTORS_PATH) -> None:
        self.path = path

    def load(self) -> list[SyncedMcpConnector]:
        try:
            info = self.path.stat()
        except OSError:
            return []
        if info.st_mode & (stat.S_IRWXG | stat.S_IRWXO):
            log.warning("%s is readable by others; ignoring until chmod 600", self.path.name)
            return []
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return []
        items = raw.get("connectors") if isinstance(raw, dict) else None
        if not isinstance(items, list):
            return []
        loaded: list[SyncedMcpConnector] = []
        for entry in items[:MAX_SYNCED_CONNECTORS]:
            if not isinstance(entry, Mapping):
                continue
            try:
                loaded.append(self._parse_entry(entry, existing=None))
            except ValueError:
                continue
        return loaded

    def enabled(self) -> list[SyncedMcpConnector]:
        return [c for c in self.load() if c.enabled]

    def state_payload(self) -> list[dict[str, Any]]:
        return [c.public_state() for c in self.load()]

    def sync(self, raw_list: Any) -> list[SyncedMcpConnector]:
        if not isinstance(raw_list, list):
            raise ValueError("'connectors' must be a list")
        if len(raw_list) > MAX_SYNCED_CONNECTORS:
            raise ValueError(f"At most {MAX_SYNCED_CONNECTORS} MCP connectors may be synced")

        existing_by_slug = {c.slug: c for c in self.load()}
        seen_slugs: set[str] = set()
        updated: list[SyncedMcpConnector] = []

        for entry in raw_list:
            if not isinstance(entry, Mapping):
                raise ValueError("Every connector entry must be an object")
            slug = _validate_slug(entry.get("slug"))
            if slug in seen_slugs:
                raise ValueError(f"Duplicate connector slug '{slug}'")
            seen_slugs.add(slug)
            prev = existing_by_slug.get(slug)
            parsed = self._parse_entry(entry, existing=prev)
            updated.append(parsed)

        payload = json.dumps(
            {"connectors": [c.to_disk_dict() for c in updated]},
            indent=2,
            sort_keys=True,
        ) + "\n"
        _write_private(self.path, payload)
        return updated

    @staticmethod
    def _parse_entry(
        entry: Mapping[str, Any],
        *,
        existing: SyncedMcpConnector | None,
    ) -> SyncedMcpConnector:
        slug = _validate_slug(entry.get("slug"))
        url = _validate_url(entry.get("url"))
        title = str(entry.get("title") or slug).strip()[:80] or slug
        enabled = bool(entry.get("enabled", True))
        raw_policy = str(entry.get("approvalPolicy") or "confirm_writes").strip().lower()
        policy = raw_policy if raw_policy in _APPROVAL_POLICIES else "confirm_writes"

        same_origin = existing is not None and existing.url == url
        if "bearerToken" in entry:
            bearer = _normalize_token(entry.get("bearerToken"))
        elif same_origin and existing is not None:
            bearer = existing.bearer_token
        else:
            bearer = None

        if "headers" in entry:
            headers = _validate_headers(entry.get("headers"))
        elif same_origin and existing is not None:
            headers = dict(existing.headers)
        else:
            headers = {}

        auto_allow = _clean_tool_list(entry.get("autoAllowTools"))
        confirm = _clean_tool_list(entry.get("confirmTools"))
        disabled = _clean_tool_list(entry.get("disabledTools"))

        return SyncedMcpConnector(
            slug=slug,
            title=title,
            url=url,
            enabled=enabled,
            approval_policy=policy,
            bearer_token=bearer,
            headers=headers,
            auto_allow_tools=auto_allow,
            confirm_tools=confirm,
            disabled_tools=disabled,
        )
