"""Unit tests for Mac MCP connector sync (`joat.agents.mcp_connectors`),
`/terminal` `connectors.sync`, and CLI adapter wiring across Claude Code, Codex, and Antigravity.
"""

from __future__ import annotations

import asyncio
import json
import stat
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import pytest

from joat.agents.antigravity_terminal import AntigravityTerminalAgent
from joat.agents.claude_code_terminal import ClaudeCodeTerminalAgent, ClaudeTerminalLaneConfig
from joat.agents.cli_accounts import AccountProfile, AccountRegistry
from joat.agents.cli_signin import AccountStatus, LoginSnapshot
from joat.agents.codex_terminal import CodexTerminalAgent, CodexTerminalLaneConfig
from joat.agents.mcp_connectors import McpConnectorStore, SyncedMcpConnector
from joat.services.agent_terminal import AgentTerminalRoster
from joat.services.models import ModelRegistry, default_slots
from joat.services.terminal_endpoint import TerminalEndpoint

TOKEN = "test-terminal-token-mcp"
SUPER_SECRET_BEARER = "joat_pub_never_leak_token_8877"
SUPER_SECRET_HDR = "custom_hdr_secret_5544"


class _FakeSignIn:
    def __init__(self, registry: AccountRegistry) -> None:
        self._registry = registry
        self.current: LoginSnapshot | None = None

    def binary(self, provider: str) -> str | None:
        return f"/usr/local/bin/{provider}"

    async def status(self, profile: AccountProfile) -> AccountStatus:
        return AccountStatus("logged_in", email="dev@example.com", plan="Pro")

    async def sign_out(self, profile: AccountProfile) -> bool:
        return True

    def cancel(self, *, publish: bool = True) -> None:
        pass

    def dismiss(self) -> None:
        self.current = None


async def _http_call(
    endpoint: TerminalEndpoint,
    method: str,
    path: str,
    body: dict[str, Any] | None = None,
) -> tuple[int, dict[str, Any]]:
    reader, writer = await asyncio.open_connection("127.0.0.1", endpoint.port)
    raw_body = json.dumps(body).encode("utf-8") if body is not None else b""
    headers = [
        f"{method} {path} HTTP/1.1",
        "Host: 127.0.0.1",
        f"Authorization: Bearer {TOKEN}",
        "Connection: close",
    ]
    if body is not None:
        headers.append("Content-Type: application/json")
        headers.append(f"Content-Length: {len(raw_body)}")
    req_bytes = ("\r\n".join(headers) + "\r\n\r\n").encode("utf-8") + raw_body
    writer.write(req_bytes)
    await writer.drain()
    resp_raw = await reader.read()
    writer.close()
    await writer.wait_closed()
    head, _, payload = resp_raw.partition(b"\r\n\r\n")
    status_code = int(head.splitlines()[0].split()[1])
    return status_code, json.loads(payload.decode("utf-8"))


# ── 1. McpConnectorStore Validation, 0600 Storage, & Zero-Leak State ───────


def test_mcp_connector_store_sync_permissions_secret_preservation_and_validation(tmp_path: Path) -> None:
    path = tmp_path / "JOAT" / "mcp-connectors.json"
    store = McpConnectorStore(path)

    synced = store.sync([
        {
            "slug": "joatlabs",
            "title": "JOATLABS Publisher",
            "url": "https://publish.joatlabs.dev/mcp",
            "enabled": True,
            "approvalPolicy": "confirm_writes",
            "bearerToken": SUPER_SECRET_BEARER,
            "headers": {"X-Publish-Org": SUPER_SECRET_HDR},
            "autoAllowTools": ["list_content", "get_content"],
            "confirmTools": ["create_draft", "publish"],
            "disabledTools": ["withdraw_content"],
        }
    ])
    assert len(synced) == 1
    mode = stat.S_IMODE(path.stat().st_mode)
    assert mode == 0o600

    # Public state NEVER exposes bearerToken or header values
    pub_json = json.dumps(store.state_payload())
    assert SUPER_SECRET_BEARER not in pub_json
    assert SUPER_SECRET_HDR not in pub_json
    state_item = store.state_payload()[0]
    assert state_item["slug"] == "joatlabs"
    assert state_item["hasAuth"] is True
    assert state_item["disabledToolsCount"] == 1

    # Re-syncing same (slug, url) WITHOUT bearerToken/headers preserves stored secrets on disk!
    resynced = store.sync([
        {
            "slug": "joatlabs",
            "title": "JOATLABS Publisher",
            "url": "https://publish.joatlabs.dev/mcp",
            "enabled": True,
            "approvalPolicy": "confirm_writes",
            "autoAllowTools": ["list_content"],
            "confirmTools": ["publish"],
            "disabledTools": [],
        }
    ])
    assert resynced[0].bearer_token == SUPER_SECRET_BEARER
    assert resynced[0].headers == {"X-Publish-Org": SUPER_SECRET_HDR}

    # Removing slug from sync list removes it from disk
    assert store.sync([]) == []
    assert store.load() == []

    # Validation errors: reserved slug "joat", non-loopback plain HTTP, forbidden headers, >16 items
    with pytest.raises(ValueError, match="reserved"):
        store.sync([{"slug": "joat", "title": "Bad", "url": "https://publish.joatlabs.dev/mcp"}])
    with pytest.raises(ValueError, match="HTTPS"):
        store.sync([{"slug": "lan_mcp", "title": "LAN", "url": "http://10.0.0.5:8080/mcp"}])
    with pytest.raises(ValueError, match="header"):
        store.sync([{
            "slug": "hdr_mcp",
            "title": "Bad Hdr",
            "url": "https://publish.joatlabs.dev/mcp",
            "headers": {"Host": "evil.example.com"},
        }])
    with pytest.raises(ValueError, match="16"):
        store.sync([
            {"slug": f"mcp_{idx}", "title": f"MCP {idx}", "url": "https://publish.joatlabs.dev/mcp"}
            for idx in range(17)
        ])


# ── 2. TerminalEndpoint POST /v1/config (action: connectors.sync) ──────────


@pytest.mark.asyncio
async def test_terminal_endpoint_connectors_sync_reloads_agents_and_redacts_state(tmp_path: Path) -> None:
    reloaded: list[str] = []

    class _ReloadableStubAgent:
        provider = "claude"
        cwd = str(tmp_path)
        model = "sonnet"
        policy = SimpleNamespace(roster=True, allows_approvals=True)

        async def reload_connectors(self) -> None:
            reloaded.append("claude")

    roster = AgentTerminalRoster([("claude", _ReloadableStubAgent())])
    registry = AccountRegistry(tmp_path / "accounts.json")
    models = ModelRegistry(default_slots())
    connector_store = McpConnectorStore(tmp_path / "mcp-connectors.json")

    endpoint = TerminalEndpoint(
        roster=roster,
        models=models,
        registry=registry,
        signin=_FakeSignIn(registry),  # type: ignore[arg-type]
        token=TOKEN,
        port=0,
        config_dir=tmp_path,
        connectors=connector_store,
    )
    await endpoint.start()
    try:
        status, resp = await _http_call(
            endpoint,
            "POST",
            "/v1/config",
            {
                "action": "connectors.sync",
                "connectors": [
                    {
                        "slug": "joatlabs",
                        "title": "JOATLABS Publisher",
                        "url": "https://publish.joatlabs.dev/mcp",
                        "enabled": True,
                        "approvalPolicy": "confirm_writes",
                        "bearerToken": SUPER_SECRET_BEARER,
                        "autoAllowTools": ["list_content"],
                        "confirmTools": ["publish"],
                        "disabledTools": ["withdraw_content"],
                    }
                ],
            },
        )
        assert status == 200
        assert reloaded == ["claude"]
        raw_resp = json.dumps(resp)
        assert SUPER_SECRET_BEARER not in raw_resp

        get_status, state_body = await _http_call(endpoint, "GET", "/v1/state")
        assert get_status == 200
        assert SUPER_SECRET_BEARER not in json.dumps(state_body)
        assert state_body["connectors"] == [
            {
                "slug": "joatlabs",
                "title": "JOATLABS Publisher",
                "url": "https://publish.joatlabs.dev/mcp",
                "enabled": True,
                "hasAuth": True,
                "disabledToolsCount": 1,
            }
        ]
    finally:
        await endpoint.stop()


# ── 3. ClaudeCodeTerminalAgent MCP Options & Even G2 Approval Gate ─────────


@pytest.mark.asyncio
async def test_claude_terminal_agent_mcp_options_auto_allow_reads_and_gates_writes(tmp_path: Path) -> None:
    connector = SyncedMcpConnector(
        slug="joatlabs",
        title="JOATLABS Publisher",
        url="https://publish.joatlabs.dev/mcp",
        enabled=True,
        approval_policy="confirm_writes",
        bearer_token=SUPER_SECRET_BEARER,
        headers={},
        auto_allow_tools=("list_content", "get_content"),
        confirm_tools=("create_draft", "publish"),
        disabled_tools=("withdraw_content",),
    )

    class _FakeClaudeSDK:
        class ClaudeAgentOptions:
            def __init__(self, **kwargs: Any) -> None:
                self.kwargs = kwargs

        class PermissionResultAllow:
            def __init__(self, updated_input: dict[str, Any]) -> None:
                self.updated_input = updated_input

        class PermissionResultDeny:
            def __init__(self, message: str) -> None:
                self.message = message

    approvals_seen: list[tuple[str, str, str]] = []
    agent = ClaudeCodeTerminalAgent(
        ClaudeTerminalLaneConfig("claude", str(tmp_path)),
        cli_path=lambda: "/usr/local/bin/claude",
        sdk=_FakeClaudeSDK,
        on_approval=lambda aid, kind, summary: approvals_seen.append((aid, kind, summary)),
        mcp_connectors_provider=lambda: [connector],
    )

    opts = agent._options()
    assert isinstance(opts.kwargs["mcp_servers"], (str, Path))
    cfg_file = Path(opts.kwargs["mcp_servers"])
    assert stat.S_IMODE(cfg_file.stat().st_mode) == 0o600
    parsed_cfg = json.loads(cfg_file.read_text(encoding="utf-8"))
    assert parsed_cfg == {
        "mcpServers": {
            "joatlabs": {
                "type": "http",
                "url": "https://publish.joatlabs.dev/mcp",
                "headers": {"Authorization": f"Bearer {SUPER_SECRET_BEARER}"},
            }
        }
    }
    # Verify real Claude Agent SDK SubprocessCLITransport._build_command NEVER leaks secret into argv!
    from claude_agent_sdk import ClaudeAgentOptions as RealClaudeOptions
    from claude_agent_sdk._internal.transport.subprocess_cli import SubprocessCLITransport

    real_agent = ClaudeCodeTerminalAgent(
        ClaudeTerminalLaneConfig("claude", str(tmp_path)),
        cli_path=lambda: "/usr/local/bin/claude",
        mcp_connectors_provider=lambda: [connector],
        state_dir=tmp_path / "claude-lane-state",
    )
    real_opts = real_agent._options()
    assert isinstance(real_opts, RealClaudeOptions)
    transport = SubprocessCLITransport(prompt="hi", options=real_opts)
    built_argv = transport._build_command()
    assert SUPER_SECRET_BEARER not in " ".join(built_argv)
    assert "--mcp-config" in built_argv
    assert "mcp__joatlabs__withdraw_content" in opts.kwargs["disallowed_tools"]

    # Read-only MCP tool auto-allows with ZERO glasses approval prompts
    allow_res = await agent._can_use_tool("mcp__joatlabs__list_content", {"status": "draft"}, None)
    assert isinstance(allow_res, _FakeClaudeSDK.PermissionResultAllow)
    assert approvals_seen == []

    # Mutating MCP tool `mcp__joatlabs__publish` triggers Even G2 `on_approval` and denies when rejected
    task = asyncio.create_task(
        agent._can_use_tool("mcp__joatlabs__publish", {"id": "draft-1", "expectedRevision": 1}, None)
    )
    await asyncio.sleep(0)
    assert len(approvals_seen) == 1
    approval_id = approvals_seen[0][0]
    await agent.resolve_approval(approval_id, "mcp__joatlabs__publish", "deny")
    deny_res = await task
    assert isinstance(deny_res, _FakeClaudeSDK.PermissionResultDeny)


# ── 4. CodexTerminalAgent TOML Flags, Env-Only Secrets, Elicitation, & Reload ─


@pytest.mark.asyncio
async def test_codex_terminal_agent_env_only_secrets_toml_headers_elicitation_and_reload(tmp_path: Path) -> None:
    connector = SyncedMcpConnector(
        slug="joatlabs",
        title="JOATLABS Publisher",
        url="https://publish.joatlabs.dev/mcp",
        enabled=True,
        approval_policy="confirm_writes",
        bearer_token=SUPER_SECRET_BEARER,
        headers={"X-Custom-Header": SUPER_SECRET_HDR},
        auto_allow_tools=("list_content",),
        confirm_tools=("publish",),
        disabled_tools=("withdraw_content",),
    )

    spawned_calls: list[tuple[tuple[Any, ...], dict[str, Any]]] = []
    sent_frames: list[dict[str, Any]] = []

    class _FakeProc:
        def __init__(self) -> None:
            self.returncode: int | None = None
            self._q: asyncio.Queue[bytes] = asyncio.Queue()
            self.terminated = False
            self.stdin = self
            self.stdout = self

        def write(self, data: bytes) -> None:
            msg = json.loads(data.decode("utf-8"))
            sent_frames.append(msg)
            if msg.get("method") == "initialize":
                self._q.put_nowait((json.dumps({"id": msg["id"], "result": {}}) + "\n").encode())

        async def drain(self) -> None:
            pass

        async def readline(self) -> bytes:
            return await self._q.get()

        def terminate(self) -> None:
            self.terminated = True
            self.returncode = 0
            self._q.put_nowait(b"")

        async def wait(self) -> int:
            return 0

    proc_holder: list[_FakeProc] = []

    async def fake_spawn(*args: Any, **kwargs: Any) -> _FakeProc:
        spawned_calls.append((args, kwargs))
        p = _FakeProc()
        proc_holder.append(p)
        return p

    approvals: list[tuple[str, str, str]] = []
    agent = CodexTerminalAgent(
        CodexTerminalLaneConfig("codex", str(tmp_path)),
        binary=lambda: "/usr/local/bin/codex",
        on_approval=lambda aid, kind, summary: approvals.append((aid, kind, summary)),
        spawn=fake_spawn,
        mcp_connectors_provider=lambda: [connector],
    )

    await agent.initialize()
    assert len(spawned_calls) == 1
    cli_args, spawn_kwargs = spawned_calls[0]
    cli_str = " ".join(str(a) for a in cli_args)

    # CRITICAL: Secrets MUST NEVER appear in CLI argv!
    assert SUPER_SECRET_BEARER not in cli_str
    assert SUPER_SECRET_HDR not in cli_str
    assert 'mcp_servers.joatlabs.url="https://publish.joatlabs.dev/mcp"' in cli_args
    assert 'mcp_servers.joatlabs.bearer_token_env_var="JOAT_MCP_BEARER_JOATLABS"' in cli_args
    assert 'mcp_servers.joatlabs.env_http_headers={X-Custom-Header = "JOAT_MCP_HDR_JOATLABS_0"}' in cli_args
    assert 'mcp_servers.joatlabs.disabled_tools=["withdraw_content"]' in cli_args

    # Secrets live strictly in subprocess `env`
    sub_env = spawn_kwargs["env"]
    assert sub_env["JOAT_MCP_BEARER_JOATLABS"] == SUPER_SECRET_BEARER
    assert sub_env["JOAT_MCP_HDR_JOATLABS_0"] == SUPER_SECRET_HDR

    # `mcpServer/elicitation/request` routes to Even G2 approval and replies `{action: "accept"}`
    agent._server_request({
        "id": 77,
        "method": "mcpServer/elicitation/request",
        "params": {"serverName": "joatlabs", "message": "Publish draft to LinkedIn and X?"},
    })
    await asyncio.sleep(0)
    assert len(approvals) == 1
    await agent.resolve_approval(approvals[0][0], approvals[0][1], "approve")
    await asyncio.sleep(0.02)
    elicit_reply = next(f for f in sent_frames if f.get("id") == 77)
    assert elicit_reply["result"] == {"action": "accept"}

    # `reload_connectors()` terminates idle `_proc` while preserving `_thread_id`
    agent._thread_id = "thr-keep-123"
    await agent.reload_connectors()
    assert proc_holder[0].terminated is True
    assert agent.thread_id == "thr-keep-123"


# ── 5. AntigravityTerminalAgent McpStreamableHttpServer, policy.ask_user, & Reload ─


@pytest.mark.asyncio
async def test_antigravity_terminal_agent_mcp_server_ask_user_policy_and_reload(tmp_path: Path) -> None:
    connector = SyncedMcpConnector(
        slug="joatlabs",
        title="JOATLABS Publisher",
        url="https://publish.joatlabs.dev/mcp",
        enabled=True,
        approval_policy="confirm_writes",
        bearer_token=SUPER_SECRET_BEARER,
        headers={},
        auto_allow_tools=("list_content",),
        confirm_tools=("create_draft", "publish"),
        disabled_tools=("withdraw_content",),
    )

    recorded_ask_user: list[tuple[Any, Any]] = []

    class _FakeMcpStreamableHttpServer:
        def __init__(self, **kwargs: Any) -> None:
            self.kwargs = kwargs

    class _FakeLocalAgentConfig:
        def __init__(self, **kwargs: Any) -> None:
            self.kwargs = kwargs

    def fake_ask_user(server_cfg: Any, mcp_tools: Any = None, *, handler: Any = None, **_: Any) -> list[str]:
        recorded_ask_user.append((server_cfg, mcp_tools))
        # Return a list of policies (matching google.antigravity.hooks.policy.ask_user!)
        return [f"ask_policy:{t}" for t in (mcp_tools or ["*"])]

    fake_sdk = SimpleNamespace(
        ag=SimpleNamespace(
            LocalAgentConfig=_FakeLocalAgentConfig,
            types=SimpleNamespace(
                McpStreamableHttpServer=_FakeMcpStreamableHttpServer,
                SessionContinuationMode=SimpleNamespace(RESUME="RESUME"),
                RetryConfig=None,
                ModelAPIRetryConfig=None,
            ),
        ),
        policy=SimpleNamespace(
            confirm_run_command=lambda *, handler: "confirm_cmd_policy",
            allow=lambda server_cfg, mcp_tools=None, **_: [f"allow_policy:{t}" for t in (mcp_tools or ["*"])],
            ask_user=fake_ask_user,
        ),
    )

    agent = AntigravityTerminalAgent(
        "antigravity",
        str(tmp_path),
        api_key=lambda: "gem-test-key",
        sdk=fake_sdk,
        state_dir=tmp_path / "ag-state",
        mcp_connectors_provider=lambda: [connector],
    )

    cfg = agent._config(fake_sdk, "gem-test-key", "conv-saved-99")
    mcp_list = cfg.kwargs["mcp_servers"]
    assert len(mcp_list) == 1
    assert mcp_list[0].kwargs == {
        "name": "joatlabs",
        "type": "http",
        "url": "https://publish.joatlabs.dev/mcp",
        "headers": {"Authorization": f"Bearer {SUPER_SECRET_BEARER}"},
        "disabled_tools": ["withdraw_content"],
    }
    # Flattened allow(auto_allow_tools) + ask_user(server/*) sits AHEAD of confirm_run_command
    # so unlisted/newly added server tools fail closed (ASK_USER) instead of falling through to allow("*")!
    assert cfg.kwargs["policies"] == [
        "allow_policy:list_content",
        "ask_policy:*",
        "confirm_cmd_policy",
    ]

    # `reload_connectors()` closes idle `_agent` while preserving `conversation_id`
    closed_flag = False

    class _FakeStack:
        async def aclose(self) -> None:
            nonlocal closed_flag
            closed_flag = True

    agent._agent = object()
    agent._stack = _FakeStack()  # type: ignore[assignment]
    agent._save_conversation_id("conv-keep-777")
    await agent.reload_connectors()
    assert closed_flag is True
    assert agent._agent is None
    assert agent.conversation_id == "conv-keep-777"


@pytest.mark.asyncio
async def test_codex_terminal_agent_resumes_preserved_thread_after_reload_connectors(tmp_path: Path) -> None:
    connector = SyncedMcpConnector(
        slug="joatlabs",
        title="JOATLABS Publisher",
        url="https://publish.joatlabs.dev/mcp",
        enabled=True,
        approval_policy="confirm_writes",
        bearer_token=SUPER_SECRET_BEARER,
        headers={},
        auto_allow_tools=("list_content",),
        confirm_tools=("publish",),
        disabled_tools=(),
    )

    methods_by_proc: list[list[str]] = []

    class _TurnProc:
        def __init__(self, idx: int) -> None:
            self.idx = idx
            self.returncode: int | None = None
            self._q: asyncio.Queue[bytes] = asyncio.Queue()
            self.methods: list[str] = []
            self.stdin = self
            self.stdout = self

        def write(self, data: bytes) -> None:
            msg = json.loads(data.decode("utf-8"))
            m = msg.get("method")
            if isinstance(m, str):
                self.methods.append(m)
            if m == "initialize":
                self._q.put_nowait((json.dumps({"id": msg["id"], "result": {}}) + "\n").encode())
            elif m == "thread/start":
                self._q.put_nowait(
                    (json.dumps({"id": msg["id"], "result": {"thread": {"id": "thr-reload-1"}}}) + "\n").encode()
                )
            elif m == "thread/resume":
                self._q.put_nowait((json.dumps({"id": msg["id"], "result": {"thread": {"id": "thr-reload-1"}}}) + "\n").encode())
            elif m == "turn/start":
                # Proc 1 only knows thr-reload-1 if thread/resume ran first!
                if self.idx > 0 and "thread/resume" not in self.methods:
                    self._q.put_nowait(
                        (json.dumps({"id": msg["id"], "error": {"message": "unknown threadId without thread/resume"}}) + "\n").encode()
                    )
                    return
                self._q.put_nowait((json.dumps({"id": msg["id"], "result": {"turn": {"id": f"turn-{self.idx}"}}}) + "\n").encode())
                self._q.put_nowait(
                    (json.dumps({"method": "item/completed", "params": {"item": {"type": "agentMessage", "text": f"ok-{self.idx}"}}}) + "\n").encode()
                )
                self._q.put_nowait(
                    (json.dumps({"method": "turn/completed", "params": {"turn": {"id": f"turn-{self.idx}", "status": "completed"}}}) + "\n").encode()
                )

        async def drain(self) -> None:
            pass

        async def readline(self) -> bytes:
            return await self._q.get()

        def terminate(self) -> None:
            self.returncode = 0
            self._q.put_nowait(b"")

        async def wait(self) -> int:
            return 0

    async def spawn_turn_proc(*_a: Any, **_kw: Any) -> _TurnProc:
        proc = _TurnProc(len(methods_by_proc))
        methods_by_proc.append(proc.methods)
        return proc

    agent = CodexTerminalAgent(
        CodexTerminalLaneConfig("codex", str(tmp_path)),
        binary=lambda: "/usr/local/bin/codex",
        spawn=spawn_turn_proc,
        mcp_connectors_provider=lambda: [connector],
    )
    out1 = [chunk async for chunk in agent.stream("first prompt")]
    assert "".join(out1).strip() == "ok-0"
    assert agent.thread_id == "thr-reload-1"

    await agent.reload_connectors()
    out2 = [chunk async for chunk in agent.stream("second prompt after connector reload")]
    assert "".join(out2).strip() == "ok-1"
    assert "thread/resume" in methods_by_proc[1]
    assert methods_by_proc[1].index("thread/resume") < methods_by_proc[1].index("turn/start")


@pytest.mark.asyncio
async def test_terminal_endpoint_accepts_large_16_connector_sync_payload_over_32kb(tmp_path: Path) -> None:
    class _StubAgent:
        provider = "claude"
        cwd = str(tmp_path)
        model = "sonnet"
        policy = SimpleNamespace(roster=True, allows_approvals=True)

    endpoint = TerminalEndpoint(
        roster=AgentTerminalRoster([("claude", _StubAgent())]),
        models=ModelRegistry(default_slots()),
        registry=AccountRegistry(tmp_path / "accounts.json"),
        signin=_FakeSignIn(AccountRegistry(tmp_path / "accounts.json")),  # type: ignore[arg-type]
        token=TOKEN,
        port=0,
        config_dir=tmp_path,
        connectors=McpConnectorStore(tmp_path / "mcp-connectors.json"),
    )
    await endpoint.start()
    try:
        big_connectors = [
            {
                "slug": f"mcp_srv_{i}",
                "title": f"Enterprise MCP Connector {i}",
                "url": f"https://mcp-{i}.example.com/mcp",
                "enabled": True,
                "approvalPolicy": "confirm_writes",
                "bearerToken": f"bearer_secret_value_{i}_" + ("x" * 120),
                "headers": {"X-Workspace-Id": f"ws-{i}-" + ("y" * 80)},
                "autoAllowTools": [f"list_resource_items_detailed_{j}" for j in range(25)],
                "confirmTools": [f"mutate_production_entity_record_{j}" for j in range(25)],
                "disabledTools": [f"drop_destructive_resource_{j}" for j in range(10)],
            }
            for i in range(16)
        ]
        payload = {"action": "connectors.sync", "connectors": big_connectors}
        assert len(json.dumps(payload).encode("utf-8")) > 32 * 1024
        status, resp = await _http_call(endpoint, "POST", "/v1/config", payload)
        assert status == 200
        assert len(resp["connectors"]) == 16
    finally:
        await endpoint.stop()
