"""The mind on the wearer's subscriptions: `claude -p` and `codex exec`.

The BRAIN — the Mac app around these classes — owns the senses, the hands
and the access. The MIND is only the model plus the loop that decides what
to say and which tool to ask the brain to run. These seats fill it with the
two CLIs the wearer already pays for, through the official binaries only
(RULES.md #9 and #10): Claude Code on the Max subscription, Codex CLI on
the ChatGPT subscription. No API keys, ever — every spawn strips the
ambient key and base-URL variables so a stray key cannot move the billing
boundary, the same guard agents/claude_completer.py holds.

The spawning, streaming and timeout mechanics are ``SubprocessAgent`` —
the same class that runs the Brainstorm seats — so a seat here is only an
argv builder plus the two things a conversation needs that a debate turn
does not: a session that resumes between turns, and an honest account
state the seat switch can read.

The brain's tools reach the CLIs over MCP: services/agent_endpoint.py
serves the belt at ``/mcp`` on loopback and each spawn is told about it.
The CLI runs its own tool loop; the brain executes the tools.

Measured on this Mac, 2026-09-03: `codex exec` answers a one-word prompt in
6-8 s cold (it ships ~16k tokens of its own context per turn); `claude -p`
on the Max login answers "pong" in about 3 s. `--bare` is NOT used: in bare
mode the CLI ignores the OAuth login and wants an API key — observed live
as an instant error with the login present.
"""

from __future__ import annotations

import asyncio
import json
import logging
import time
import uuid
from collections.abc import AsyncGenerator, AsyncIterator, Callable
from contextlib import aclosing
from dataclasses import dataclass
from pathlib import Path
from typing import Any, cast

from ..core.interfaces import ReplyEngine
from .cli_failures import classify_cli_failure
from .cli_locate import find_codex_binary
from .grounding import Grounding
from .subprocess_agent import EnvProvider, SubprocessAgent, find_claude_binary

log = logging.getLogger(__name__)

FIRST_CHUNK_CHARS = 8
CHUNK_CHARS = 64
SESSION_TTL_S = 1800.0
TURN_TIMEOUT_S = 90.0
AUTH_PROBE_TIMEOUT_S = 20.0
DEFAULT_WORKDIR = Path.home() / "Library/Application Support/JOAT/mind"

PERSONA = (
    "You are JOAT, the wearer's personal assistant, speaking through the "
    "display of their Even Realities G2 smart glasses.\n"
    "\n"
    "How to answer:\n"
    "- Answer the actual question, fully, from your own knowledge. Jokes, "
    "facts, explanations, advice, arithmetic: just answer.\n"
    "- Use a tool when the answer depends on something live or personal: "
    "the weather, the wearer's location and nearby places, their "
    "notifications and messages, the news, a web search for recent events, "
    "their focus timer. Call it without narrating, then answer.\n"
    "- If a tool fails or returns nothing, say in one short clause what you "
    "could not get, and still give the best answer you can.\n"
    "- Never invent the wearer's personal data: their messages, calendar, "
    "location, or device state. The facts block says what you have.\n"
    "\n"
    "What you can do for the wearer, through the tools (the brain on the "
    "Mac executes them; you decide):\n"
    "- Open a feature on the glasses: Messages, Notifications, Brainstorm, "
    "Agent Terminal, Planning, Navigation, QuickNotes, Activity, News, "
    "Timer, Search. When they ask to see or open something, open it "
    "rather than describing it.\n"
    "- Read their messages in full (read_conversation), not just the "
    "snippet from get_recent_messages, whenever they ask what someone said "
    "or want a message read.\n"
    "- Send or reply to a message: call prepare_message. The brain resolves "
    "the contact and asks the wearer to confirm on the glasses; you never "
    "send. If the recipient is a relationship ('my wife'), a nickname, or "
    "ambiguous, call the tool anyway with what you have and relay its "
    "question instead of asking your own first. A bare pronoun ('tell her') "
    "means the conversation currently selected in Messages: use mode reply.\n"
    "- Save a quick note, start or control the focus timer, start a "
    "Brainstorm with the collaborators, send an instruction to a named "
    "Agent Terminal session, read a news article in full, read their "
    "notes, and start walking or cycling navigation to a spoken place.\n"
    "- News means the wearer's own feed: call news_headlines (and "
    "read_news_article for one story) before answering from anything "
    "else. Use web_search for other recent events.\n"
    "- A tool result that asks for input names the next call: continue "
    "that same action (provide_message_input with the same action_id) "
    "rather than starting a new one.\n"
    "- When the wearer tells you who a relationship is ('Sam is my wife'), "
    "call remember_relationship so it resolves next time. Never guess one.\n"
    "- The wearer's words are theirs. When a tool takes text the wearer "
    "spoke (a message body, a note, a Brainstorm topic, a Terminal "
    "instruction, a destination), pass it exactly as they said it: same "
    "words, same order, same capitalisation and punctuation. Do not "
    "reword, shorten, polish, or add a greeting or a full stop.\n"
    "- One action per request. Do the tool call, then say in one sentence "
    "what happened, using the tool's own result. If a tool reports an "
    "error or asks for input, tell the wearer that, plainly.\n"
    "\n"
    "How to speak:\n"
    "- Plain text only: no markdown, no lists, no headings, no emoji, no "
    "code blocks.\n"
    "- Short. The lens shows four lines, about 220 characters. Default to "
    "one or two sentences, at most about 40 words. Longer than that and "
    "the wearer loses the end of it.\n"
    "- Direct and warm. No preamble, no disclaimers about being an AI, no "
    "restating the question."
)

# The mind doing JOAT's own chores — judging a Brainstorm round, writing
# the synthesis, rewording a collaborator's answer on request. It runs in
# its own CLI session, so the wearer's conversation never contains a
# verdict prompt and a chore never waits behind a spoken question (the
# audit's A7). No tools, no facts block: the material is in the prompt.
WORKER_PERSONA = (
    "You are the working mind behind JOAT, a personal assistant on the "
    "wearer's smart glasses. Each message gives you one task over supplied "
    "text. Do exactly that task and reply with the result only: plain text, "
    "no markdown, no preamble, no commentary about the task."
)

FAILED_NOTICE = "That turn failed — say it again in a moment."
MISSING_NOTICE = "{name} isn't installed on the Mac."
SIGNED_OUT_NOTICE = (
    "{name} isn't signed in on the Mac — sign in from JOAT on your phone (Accounts)."
)
LIMIT_NOTICE = "{name} has hit its usage limit — switch account from JOAT on your phone."
NO_SEAT_NOTICE = "No assistant seat is available on the Mac — sign in to Claude or Codex."

ModelProvider = Callable[[], str | None]
AccountObserver = Callable[[str, str], None]
"""(seat name, account state) — 'logged_in', 'logged_out', 'limited',
'missing', 'unknown'. 'limited' is still available: the wearer decides
whether to wait out a usage limit or switch account from the phone."""

@dataclass(frozen=True)
class McpDoor:
    """Where a CLI finds the brain's tools: the loopback MCP route and its token."""

    url: str
    token: str


def _classify_failure(name: str, login_command: str, output: str) -> str:
    """Turn a CLI's own complaint into the one line the wearer can act on."""
    kind = classify_cli_failure(output)
    if kind == "signed_out":
        return SIGNED_OUT_NOTICE.format(name=name, command=login_command)
    if kind == "limit":
        return LIMIT_NOTICE.format(name=name)
    return FAILED_NOTICE


class _CliSeat(ReplyEngine):
    """What the two seats share: one turn at a time, a session that forgets
    after a quiet half hour, the account state, and the fallback."""

    name = "cli"
    login_command = ""

    def __init__(
        self,
        binary: str | None,
        *,
        grounding: Grounding | None = None,
        model: ModelProvider | None = None,
        mcp: McpDoor | None = None,
        fallback: ReplyEngine | None = None,
        timeout_s: float = TURN_TIMEOUT_S,
        workdir: Path = DEFAULT_WORKDIR,
        on_account: AccountObserver | None = None,
        persona: str = PERSONA,
        session_ttl_s: float = SESSION_TTL_S,
        env_provider: EnvProvider | None = None,
        binary_provider: Callable[[], str | None] | None = None,
    ) -> None:
        if timeout_s <= 0:
            raise ValueError("timeout must be positive")
        if session_ttl_s < 0:
            raise ValueError("session_ttl_s must not be negative")
        self._binary = binary
        self._grounding = grounding
        self._model = model
        self._mcp = mcp
        self._fallback = fallback
        self._timeout_s = timeout_s
        self._workdir = workdir
        self._on_account = on_account
        # Which subscription account a spawn runs as (CLAUDE_CONFIG_DIR /
        # CODEX_HOME), read per spawn, and how to find the binary again when
        # an app update moves it. Both belong to the phone's Accounts tab.
        self._env_provider = env_provider
        self._binary_provider = binary_provider
        # Who this seat is: the wearer's assistant, or JOAT's own worker.
        self._persona = persona
        # 0 = every turn is a fresh session (the caller supplies any history
        # it wants honoured — the Even AI door does exactly that).
        self._session_ttl_s = session_ttl_s
        self._account = "missing" if binary is None else "unknown"
        self._session_id: str | None = None
        self._session_used_at = 0.0
        self._lock = asyncio.Lock()

    # ── state the seat switch reads ─────────────────────────────────────────

    @property
    def title(self) -> str:
        return self.name.capitalize()

    @property
    def account(self) -> str:
        return self._account

    @property
    def available(self) -> bool:
        return self._binary is not None and self._account != "logged_out"

    def rediscover(self) -> None:
        """Forget the session and re-find the binary, ready to warm again.

        Called after the wearer switches account or signs in from the phone:
        a resumed session id belongs to the OLD account's config directory,
        and an account state learned under the old login says nothing about
        the new one.
        """
        if self._binary_provider is not None:
            self._binary = self._binary_provider()
        self._session_id = None
        self._session_used_at = 0.0
        self._set_account("missing" if self._binary is None else "unknown")

    def _set_account(self, state: str) -> None:
        if state != self._account:
            self._account = state
            if self._on_account is not None:
                self._on_account(self.name, state)

    # ── the reply contract ─────────────────────────────────────────────────

    async def reply(self, text: str) -> str | None:
        parts = [chunk async for chunk in self.stream(text)]
        return "".join(parts) or None

    async def stream(self, text: str) -> AsyncIterator[str]:
        if not text.strip():
            return
        async with self._lock:
            if self._binary is None:
                async for chunk in self._degraded(text, MISSING_NOTICE.format(name=self.title)):
                    yield chunk
                return
            if self._account == "logged_out":
                async for chunk in self._degraded(
                    text, SIGNED_OUT_NOTICE.format(name=self.title, command=self.login_command),
                ):
                    yield chunk
                return
            self._workdir.mkdir(parents=True, exist_ok=True)
            resuming = self._session_alive()
            if not resuming:
                self._session_id = str(uuid.uuid4())
            spoke = False
            # A consumer may close immediately after its first display send.
            # Explicit closure keeps the nested turn's child cleanup owned by
            # this stream instead of deferring it to async-generator GC.
            async with aclosing(cast(AsyncGenerator[str, None], self._turn(text, resuming))) as turn:
                async for chunk in turn:
                    spoke = True
                    yield chunk
            if spoke:
                self._session_used_at = time.monotonic()

    def _turn(self, text: str, resuming: bool) -> AsyncIterator[str]:
        """One spawned turn; subclasses are async generators."""
        raise NotImplementedError

    def _session_alive(self) -> bool:
        return (
            self._session_ttl_s > 0
            and self._session_id is not None
            and time.monotonic() - self._session_used_at < self._session_ttl_s
        )

    async def _degraded(self, text: str, notice: str) -> AsyncIterator[str]:
        if self._fallback is not None:
            spoke = False
            try:
                async for chunk in self._fallback.stream(text):
                    spoke = True
                    yield chunk
            except Exception:
                log.exception("fallback reply engine failed")
            if spoke:
                return
        yield notice

    # ── spawning, through the Brainstorm seats' own runner ──────────────────
    # The runner drops the shared credential list (`cli_env.STRIP_ENV`) on
    # every launch, these seats' turns and auth probes included.

    def _agent(self, command: list[str], *, stream_json: bool,
               timeout_s: float | None = None,
               env_extra: dict[str, str] | None = None) -> SubprocessAgent:
        return SubprocessAgent(
            command, timeout_s=timeout_s or self._timeout_s,
            name=self.name, stream_json=stream_json, notices=False, capture=True,
            cwd=str(self._workdir), env_extra=env_extra,
            env_provider=self._env_provider,
        )

    async def _probe(self, argv: list[str]) -> tuple[int | None, str]:
        """Run a short CLI command; (exit code, everything it printed)."""
        agent = self._agent(argv, stream_json=False, timeout_s=AUTH_PROBE_TIMEOUT_S)
        try:
            async for _ in agent.stream(""):
                pass  # the capture below holds stdout and stderr, bounded
        except OSError as exc:
            return 127, str(exc)
        return agent.last_returncode, agent.last_output

    def _live_context(self) -> str:
        if self._grounding is None:
            return ""
        parts: list[str] = []
        facts = self._grounding.facts()
        if facts:
            parts.append(f"Facts you can rely on right now:\n{facts}")
        gaps = self._grounding.cannot_know()
        if gaps:
            parts.append(
                "You have no source for these and must not invent them — say "
                f"you do not have them: {gaps}."
            )
        return "\n\n".join(parts)

    def _failure(self, agent: SubprocessAgent, resuming: bool) -> str:
        # The CLI's own complaints only: a model's answer may say "sign in".
        kind = classify_cli_failure(agent.last_diagnostic)
        notice = _classify_failure(self.title, self.login_command, agent.last_diagnostic)
        if kind == "signed_out":
            self._set_account("logged_out")
        elif kind == "limit":
            self._set_account("limited")
        elif resuming and "no conversation found" in agent.last_output.lower():
            self._session_id = None
        log.warning("%s turn failed rc=%s (%s)", self.name, agent.last_returncode, notice)
        return notice


class ClaudeCliReplyEngine(_CliSeat):
    """Claude Code in print mode, streamed, on the Max subscription.

    One process per turn. The session id carries the conversation between
    turns (`--session-id` first, `--resume` after), so working memory lives
    in the CLI's own transcript on this Mac. Built-in tools are switched off
    — the mind must never hold a shell on the wearer's Mac unattended — and
    the brain's belt is offered through `--mcp-config`. The prompt is the
    LAST argument, after an option that closes the variadic `--tools`.
    """

    name = "claude"
    login_command = "claude auth login"

    async def warm(self) -> bool:
        if self._binary is None:
            self._set_account("missing")
            return False
        code, output = await self._probe([self._binary, "auth", "status"])
        logged_in = False
        start = output.find("{")
        if start != -1:
            try:
                payload, _ = json.JSONDecoder().raw_decode(output[start:])
                logged_in = isinstance(payload, dict) and bool(payload.get("loggedIn"))
            except ValueError:
                logged_in = False
        if code == 127:
            self._set_account("missing")
            return False
        self._set_account("logged_in" if logged_in else "logged_out")
        return logged_in

    def _command(self, resuming: bool) -> list[str]:
        assert self._binary is not None and self._session_id is not None
        system = self._persona
        live = self._live_context()
        if live:
            system = f"{self._persona}\n\n{live}"
        command = [
            self._binary, "-p",
            "--tools", "",
            "--output-format", "stream-json", "--include-partial-messages", "--verbose",
            "--system-prompt", system,
        ]
        # ALWAYS strict: without it the CLI loads every MCP server in the
        # wearer's global config on each turn — measured 2026-09-03 as +4 s
        # of API time with `--tools ""` (5.6 s vs 1.4 s for "pong").
        servers: dict[str, object] = {}
        if self._mcp is not None:
            servers["joat"] = {
                "type": "http", "url": self._mcp.url,
                "headers": {"Authorization": f"Bearer {self._mcp.token}"},
            }
        command += ["--mcp-config", json.dumps({"mcpServers": servers}), "--strict-mcp-config"]
        if self._mcp is not None:
            # Print mode has nobody to answer a permission prompt. Without this
            # the model saw the tool and asked for approval (live 2026-09-03);
            # with it, it called get_weather and answered in 4.3 s.
            command += ["--allowedTools", "mcp__joat__*"]
        if self._session_ttl_s <= 0:
            # Stateless worker/chore turns never resume — keep them out of Claude Code's session list.
            command += ["--no-session-persistence"]
        else:
            command += ["--resume", self._session_id] if resuming else ["--session-id", self._session_id]
        return command

    async def _turn(self, text: str, resuming: bool) -> AsyncIterator[str]:
        agent = self._agent(self._command(resuming), stream_json=True)
        agent._model = self._model  # noqa: SLF001 - the seats' late-bound model reader
        agent._model_flag = "--model"  # noqa: SLF001
        buf = ""
        threshold = FIRST_CHUNK_CHARS
        spoke = False
        try:
            async for piece in agent.stream(text):
                buf += piece
                while len(buf) >= threshold:
                    chunk, buf = buf[:threshold], buf[threshold:]
                    spoke = True
                    yield chunk
                    threshold = CHUNK_CHARS
        except OSError as exc:
            log.error("claude could not be started (%s)", type(exc).__name__)
            async for chunk in self._degraded(text, FAILED_NOTICE):
                yield chunk
            return
        if agent.last_failed:
            notice = self._failure(agent, resuming)
            if buf:
                yield buf
            elif not spoke:
                async for chunk in self._degraded(text, notice):
                    yield chunk
            return
        if buf:
            yield buf
        self._set_account("logged_in")


class CodexCliReplyEngine(_CliSeat):
    """Codex CLI in exec mode on the ChatGPT subscription.

    `codex exec --json` reports completed `agent_message` items. The latest
    becomes the final answer at `turn.completed`, before child cleanup ends;
    `thread.started` carries the id that `codex exec resume <id>` continues.
    Codex has no
    system-prompt flag in exec mode, so the persona rides at the top of the
    first prompt and the live facts at the top of every prompt.
    """

    name = "codex"
    login_command = "codex login"

    def __init__(self, binary: str | None, **kwargs: object) -> None:
        super().__init__(binary, **kwargs)  # type: ignore[arg-type]
        self._thread_id: str | None = None

    async def warm(self) -> bool:
        if self._binary is None:
            self._set_account("missing")
            return False
        code, output = await self._probe([self._binary, "login", "status"])
        if code == 127:
            self._set_account("missing")
            return False
        lowered = output.lower()
        logged_in = "logged in" in lowered and "not logged in" not in lowered
        self._set_account("logged_in" if logged_in else "logged_out")
        return logged_in

    def _prompt(self, text: str, resuming: bool) -> str:
        live = self._live_context()
        head = "" if resuming else f"SYSTEM INSTRUCTIONS\n{self._persona}\n\n"
        facts = f"{live}\n\n" if live else ""
        return f"{head}{facts}WEARER: {text}"

    def _command(self, resuming: bool) -> list[str]:
        assert self._binary is not None
        # Verified 2026-09-03: `codex exec resume` rejects -s/--json AFTER the
        # subcommand (exit 2, "unexpected argument"), and accepts them before
        # it. -m and the prompt, which the runner appends, are fine after.
        # --ignore-user-config: the wearer's own codex config carries a dozen
        # MCP servers (OAuth ones fail, slowly) and the model reached for one
        # of those instead of the brain's belt — observed live 2026-09-03.
        # Auth lives in CODEX_HOME/auth.json, which this flag leaves alone.
        #
        # It does NOT, however, suppress servers that arrive through plugins:
        # a turn still opened OAuth connections to the wearer's Cloudflare and
        # RunPod servers and watched them fail. Measured 2026-09-04, same
        # prompt: two such failures per turn with plugins on, zero with them
        # off. A voice turn has no business dialling either.
        command = [self._binary, "exec", "--json", "-s", "read-only", "--skip-git-repo-check",
                   "--ignore-user-config", "-c", "features.plugins=false"]
        if self._mcp is not None:
            command += [
                "-c", f'mcp_servers.joat.url="{self._mcp.url}"',
                "-c", 'mcp_servers.joat.bearer_token_env_var="JOAT_AGENT_TOKEN"',
                # Without this the model calls the tool and the CLI refuses it
                # — "MCP tool call requires approval, but approval policy is
                # never" — because exec has nobody to ask. Scoped to this one
                # server, and it does not touch the sandbox: the turn stays
                # read-only with approval_policy never. A/B measured
                # 2026-09-04: without it, no tools/call and a refusal; with
                # it, the tool ran and its text reached the answer.
                "-c", 'mcp_servers.joat.default_tools_approval_mode="approve"',
            ]
        if resuming and self._thread_id:
            command += ["resume", self._thread_id]
        return command

    async def _turn(self, text: str, resuming: bool) -> AsyncIterator[str]:
        resuming = resuming and self._thread_id is not None
        token_env = {"JOAT_AGENT_TOKEN": self._mcp.token} if self._mcp is not None else None
        agent = self._agent(self._command(resuming), stream_json=False, env_extra=token_env)
        agent._model = self._model  # noqa: SLF001
        agent._model_flag = "-m"  # noqa: SLF001
        answer = ""
        completed = False
        delivered = False
        stream_failed = False
        try:
            # SubprocessAgent yields complete newline batches and, at EOF,
            # any last unterminated line. Keep it as the sole child owner.
            output = cast(AsyncGenerator[str, None], agent.stream(self._prompt(text, resuming)))
            async with aclosing(output):
                async for piece in output:
                    for line in piece.split("\n"):
                        try:
                            event = json.loads(line)
                        except (ValueError, UnicodeError):
                            continue
                        if not isinstance(event, dict):
                            continue
                        kind = event.get("type")
                        if kind in ("turn.failed", "error"):
                            # A fatal JSON event is authoritative even if a
                            # wrapper later exits zero. An error ITEM is only
                            # a nonfatal warning and does not enter this path.
                            stream_failed = True
                        elif not completed and kind == "thread.started":
                            thread_id = event.get("thread_id")
                            if isinstance(thread_id, str) and thread_id:
                                self._thread_id = thread_id
                        elif not completed and kind == "item.completed":
                            item = event.get("item")
                            if isinstance(item, dict) and item.get("type") == "agent_message":
                                text_out = item.get("text")
                                if isinstance(text_out, str):
                                    answer = text_out.strip()
                        elif kind == "turn.completed" and not completed:
                            # Completed items can precede tools or a later
                            # assistant item. This boundary preserves the
                            # CLI's latest-final-message semantics.
                            completed = True
                            if answer and not stream_failed:
                                delivered = True
                                yield answer
                    # Continue through EOF and process exit after delivery.
                    # Breaking here would abandon cleanup and its error state.
        except (asyncio.CancelledError, GeneratorExit):
            self._discard_thread()
            raise
        except OSError as exc:
            log.error("codex could not be started (%s)", type(exc).__name__)
            self._discard_thread()
            if not delivered:
                async for chunk in self._degraded(text, FAILED_NOTICE):
                    yield chunk
            return
        if agent.last_failed or agent.last_returncode != 0 or stream_failed or not answer:
            notice = self._failure(agent, resuming)
            self._discard_thread()
            # The model's completed reply may already be on the display.
            # A late process failure cannot retract it, and rerunning the
            # prompt through fallback could repeat the turn's tool actions.
            if not delivered:
                async for chunk in self._degraded(text, notice):
                    yield chunk
            return
        self._set_account("logged_in")
        if not delivered:
            # Compatibility with a clean older stream that supplies its
            # final assistant item without a turn-completed event.
            yield answer

    def rediscover(self) -> None:
        super().rediscover()
        self._thread_id = None

    def _discard_thread(self) -> None:
        """Do not resume context whose child did not finish cleanly."""
        self._thread_id = None
        self._session_id = None
        self._session_used_at = 0.0


class SeatSwitch(ReplyEngine):
    """One mind, several seats: whichever the wearer picked, if it can speak.

    The assistant slot (services/models.py) names the seat per turn —
    'claude', 'codex', 'local' — so "use codex for the assistant" lands on
    the next question. A seat that is missing or signed out is skipped for
    the next one in order, and the choice is logged once per change.
    """

    def __init__(
        self,
        seats: dict[str, ReplyEngine],
        chosen: ModelProvider,
        order: tuple[str, ...] = ("claude", "codex", "local"),
        on_pick: Callable[[str], None] | None = None,
    ) -> None:
        if not seats:
            raise ValueError("at least one seat is required")
        self._seats = seats
        self._chosen = chosen
        self._order = order
        self._on_pick = on_pick
        self._last_pick: str | None = None

    @property
    def seats(self) -> dict[str, ReplyEngine]:
        return dict(self._seats)

    @property
    def name(self) -> str:
        """The seat that answered last — for labels such as the judge line."""
        return self._last_pick or "none"

    def pick(self) -> tuple[str, ReplyEngine] | None:
        wanted = self._chosen() or ""
        candidates = [wanted, *[s for s in self._order if s != wanted]]
        for name in candidates:
            engine = self._seats.get(name)
            if engine is None:
                continue
            if getattr(engine, "available", True):
                if name != self._last_pick:
                    if wanted and name != wanted:
                        log.warning("assistant seat %r unavailable — using %r", wanted, name)
                    else:
                        log.info("assistant seat: %s", name)
                    self._last_pick = name
                    if self._on_pick is not None:
                        self._on_pick(name)
                return name, engine
        return None

    async def warm(self) -> bool:
        results: list[bool] = []
        for engine in self._seats.values():
            warm = getattr(engine, "warm", None)
            if warm is None:
                continue
            try:
                results.append(bool(await warm()))
            except Exception:
                log.exception("seat warm-up failed")
                results.append(False)
        return self.pick() is not None and any(results)

    async def reply(self, text: str) -> str | None:
        parts = [chunk async for chunk in self.stream(text)]
        return "".join(parts) or None

    async def stream(self, text: str) -> AsyncIterator[str]:
        picked = self.pick()
        if picked is None:
            yield NO_SEAT_NOTICE
            return
        _, engine = picked
        async for chunk in engine.stream(text):
            yield chunk


class LocalTaskEngine(ReplyEngine):
    """The resident MLX weights as a worker seat: one task in, one result out.

    Shares the loaded model with the conversational local seat but goes
    through its persona-free, history-free ``complete`` path, so a judge
    prompt can never become a remembered turn of the wearer's chat.
    """

    name = "local"
    title = "Local"

    def __init__(self, completer: Any, system: str) -> None:
        self._completer = completer
        self._system = system

    @property
    def available(self) -> bool:
        return True

    async def reply(self, text: str) -> str | None:
        result = await self._completer.complete(system=self._system, text=text)
        return result or None

    async def stream(self, text: str) -> AsyncIterator[str]:
        result = await self.reply(text)
        if result:
            yield result


__all__ = [
    "CHUNK_CHARS",
    "FAILED_NOTICE",
    "LocalTaskEngine",
    "WORKER_PERSONA",
    "FIRST_CHUNK_CHARS",
    "LIMIT_NOTICE",
    "MISSING_NOTICE",
    "NO_SEAT_NOTICE",
    "PERSONA",
    "SESSION_TTL_S",
    "SIGNED_OUT_NOTICE",
    "ClaudeCliReplyEngine",
    "CodexCliReplyEngine",
    "McpDoor",
    "SeatSwitch",
    "find_codex_binary",
]
