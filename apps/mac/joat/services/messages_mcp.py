"""Private in-process MCP for the authenticated JOAT phone relay.

No network listener, model or terminal tool registration. Subscriptions carry
only a change hint. The phone owns the durable cursor and chat.db owns replay.
"""
from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager
from typing import Any

from mcp import Client
from mcp.server import MCPServer
from mcp.server.subscriptions import InMemorySubscriptionBus, ResourceUpdated

FEED = "joat://messages/incoming"
Result = tuple[int, dict[str, Any]]


class MessagesMCP:
    """One shared watcher, only while the phone is waiting for incoming texts."""

    def __init__(
        self, *, baseline: Callable[[], int], interval: float,
        events: Callable[[int | None], Awaitable[Result]],
        threads: Callable[[dict[str, list[str]]], Awaitable[Result]],
        history: Callable[[str, dict[str, list[str]]], Awaitable[Result]],
        mark_read: Callable[[dict[str, Any]], Awaitable[Result]],
        send: Callable[[dict[str, Any]], Awaitable[Result]],
        invalid: type[ValueError], clock: Callable[[], float],
    ) -> None:
        self._clock = clock
        self._baseline = baseline
        self._interval = max(interval, 0.01)
        self._watcher: asyncio.Task[None] | None = None
        self._listeners = 0
        self._bus = InMemorySubscriptionBus()
        self._server = MCPServer("joat-messages", subscriptions=self._bus)

        async def reply(work: Awaitable[Result]) -> dict[str, Any]:
            try:
                status, data = await work
            except invalid as exc:
                status, data = 400, {"error": {"type": "bad_request", "message": str(exc)}}
            return {"status": status, "data": data}

        @self._server.resource(FEED)
        async def incoming() -> str:
            """Current database position. Use changes_since for catch-up."""
            return str(await asyncio.to_thread(baseline))

        @self._server.tool()
        async def changes_since(after: int | None = None) -> dict[str, Any]:
            """Fetch one page after the saved position. Omit it for initial sync."""
            return await reply(events(after))

        @self._server.tool()
        async def list_threads(query: dict[str, list[str]]) -> dict[str, Any]:
            """Search recent conversations and issue opaque reply targets."""
            return await reply(threads(query))

        @self._server.tool()
        async def read_history(thread: str, query: dict[str, list[str]]) -> dict[str, Any]:
            """Read a page without marking the conversation read."""
            return await reply(history(thread, query))

        @self._server.tool()
        async def mark_thread_read(request: dict[str, Any]) -> dict[str, Any]:
            """Apply an explicit read action from the paired phone."""
            return await reply(mark_read(request))

        @self._server.tool()
        async def submit_confirmed_message(request: dict[str, Any]) -> dict[str, Any]:
            """Submit the paired phone's confirmed send once, retaining its client ID."""
            return await reply(send(request))

    async def _watch(self) -> None:
        last = None
        refresh = 0.0
        while True:
            try:
                current = await asyncio.to_thread(self._baseline)
            except Exception:
                # Wake readers to report a store failure instead of a false empty inbox.
                current = None
            # Recheck late content even when SQLite's high watermark is unchanged.
            if current is None or current != last or self._clock() >= refresh:
                refresh = self._clock() + 3
                await self._bus.publish(ResourceUpdated(uri=FEED))
                last = current
            await asyncio.sleep(self._interval)

    async def stop(self) -> None:
        task, self._watcher = self._watcher, None
        if task is not None:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    @asynccontextmanager
    async def _watching(self) -> AsyncIterator[None]:
        self._listeners += 1
        if self._watcher is None or self._watcher.done():
            self._watcher = asyncio.create_task(self._watch())
        try:
            yield
        finally:
            self._listeners -= 1
            if not self._listeners:
                await self.stop()

    @staticmethod
    async def _invoke(client: Client, name: str, args: dict[str, Any]) -> Result:
        result = await client.call_tool(name, args)
        obj = result.structured_content
        if result.is_error or not obj or not isinstance(obj.get("data"), dict):
            raise RuntimeError("Messages MCP request failed")
        return int(obj["status"]), obj["data"]

    async def call(self, name: str, **args: Any) -> Result:
        async with Client(self._server) as client:
            return await self._invoke(client, name, args)

    async def changes(self, after: int | None, wait: float) -> Result:
        if after is None or wait <= 0:
            return await self.call("changes_since", after=after)
        async with Client(self._server) as client:
            # Subscribe before reading. Notifications can coalesce, but a reconnect
            # or timeout always queries the database again from the original cursor.
            deadline = self._clock() + wait
            async with client.listen(resource_subscriptions=[FEED]) as stream, self._watching():
                updates = aiter(stream)
                while True:
                    status, page = await self._invoke(client, "changes_since", {"after": after})
                    if status != 200 or page["texts"] or page["more"] or page["after"] != after:
                        return status, page
                    remaining = deadline - self._clock()
                    if remaining <= 0:
                        return status, page
                    try:
                        await asyncio.wait_for(anext(updates), remaining)
                    except (TimeoutError, StopAsyncIteration):
                        return await self._invoke(client, "changes_since", {"after": after})
