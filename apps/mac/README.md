# apps/mac — the brain

Python 3.12+ package. Receives audio/IMU/input from the Hub plugin, runs STT and reasoning, renders replies to the HUD.

## Run the tests

From the repo root (not this directory — `pyproject.toml` sets `pythonpath`):

```bash
pip install -e ".[dev]"
PYTHONPATH=.:apps/mac pytest tests/unit -q
```

Covers protocol parsing/serialization, VAD segmentation, orchestrator & wake flows, iMessage `chat.db` unnamed-group labeling and thread scan, `/messages` + `/terminal` + `/agent` endpoints, Verifier Gate, and WebSocket integration round-trips.

## What exists

| Module | Status |
|---|---|
| `joat/core/protocol.py` | Mirror of `types.ts`, with explicit `parse_uplink` and `to_wire` |
| `joat/core/interfaces.py` | `GlassesTransport`, `SttEngine`, `Confirmer`, and channel/agent ABCs |
| `joat/ble/hub_gateway.py` | `HubGatewayTransport`, WebSocket server for Even Hub (`ws://` / Tailscale `wss://`) |
| `joat/audio/` | `whisperkit.py`, `whisper_serve.py` (resident STT), adaptive `vad.py`, `lc3` decode |
| `joat/channels/imessage.py` | macOS `chat.db` reader with `chat_handle_join` unnamed-group labels, `GROUP BY` thread fallback, and read-sync markers |
| `joat/services/messages_endpoint.py` | Private `/messages` HTTPS relay (`/v1/threads`, `?q=` search, `/v1/send`, `/v1/read` watermark + Mac/iCloud read sync) |
| `joat/services/terminal_endpoint.py` | Private `/terminal` HTTPS relay for **Claude**, **Codex**, and **Antigravity** sessions & approvals |
| `joat/services/agent_endpoint.py` | Private `/agent` HTTPS relay for subscription CLI mind fallback & MCP tool belt |
| `joat/services/orchestrator.py` | Voice orchestration, HUD surfaces, navigation, productivity, and capability routing |
| `joat/agents/`, `verifier/`, `display/`, `computeruse/` | CLI agent adapters, live-web Verifier Gate, 576×288 canvas renderer, sandboxed drivers |

## Protocol drift is the main hazard

`joat/core/protocol.py` and `apps/hub-plugin/src/types.ts` describe the same wire format in two languages. **Change them in the same commit.** `tests/unit/test_protocol.py` uses the exact JSON the plugin emits, so drift fails there rather than in the field — but only if the TS side is the thing you updated first.

Naming convention across the boundary: the wire is **camelCase** (`actionId`, `containerId`, `paceMs`), Python is **snake_case**. Every `to_wire()` and every `parse_uplink` branch does that translation explicitly. Don't add a generic auto-converter — the explicit mapping is what makes a missing field a loud parse error instead of a silent `None`.

## Design notes worth knowing before you extend it

**Audio sequence gaps are meaningful.** `MacLink` on the plugin side sheds the *oldest* queued frames when the socket is down, so a `seq` jump means real audio is missing. `HubGatewayTransport` logs it; the STT layer should call `reset()` rather than splice across the hole and hallucinate a sentence that was never spoken.

**Confirms fail closed.** `request_confirm()` returns `False` on timeout. Silence is not consent — the wearer may not even be looking at the HUD. Tested in `test_timeout_fails_closed` and `test_answer_for_a_different_action_does_not_resolve`.

**One plugin connection at a time.** The newest wins and the previous is closed. Reconnect-after-sleep is common; two genuinely concurrent plugins are not a real scenario.

**Unparseable messages are dropped, not fatal.** A newer plugin talking to an older brain is normal deploy skew. Logged and ignored.

## Next

The `Orchestrator` in `joat/services/`: subscribe to transport audio, feed `SttEngine`, route transcripts to a reply, and send `HudText` back. That closes Phase 0.

## Deploying the core engine to a new Mac (mini, Studio, anything)

One command, idempotent — no manual reconfiguration of the Python voice/G2
engine:

```bash
git clone <this repo> && cd joatGlass
./scripts/setup_brain.sh --service --warm
```

The script installs Python ≥3.12 and `whisperkit-cli` (via Homebrew) if missing,
creates the venv, installs the package, runs the test suite, pre-downloads the
Whisper model (`--warm`), and installs a launchd agent (`--service`) so the
core brain starts at login and restarts if it dies. Logs:
`~/Library/Logs/joat/brain.log`.

This raw service is deliberately **not** a complete Agent Terminal deployment.
It has no `JOAT.app` native bridge, so it cannot use the Keychain-backed
OpenClaw device identity/token; the engine reports Agent Terminal as
`native_credentials_unavailable` instead of silently attempting Hermes with a
weaker credential. For Brainstorm/Agent Terminal on a home Mac mini, run
`./scripts/setup_brain.sh --warm` **without** `--service`, then install and
launch `/Applications/JOAT.app` under that mini's logged-in user. Do not leave
the raw `com.joat.brain` service running alongside JOAT.app: both own the
same engine port, and the app is the supported owner for Agent Terminal. The
app discovers the conventional `~/joatGlass` clone, starts the same Python
child, owns the native bridge, and can be enabled once as a Login Item. Daily
glasses use does not require opening the Mac app.

For the private Tailnet home-Mini topology, enable **Private Tailnet home
brain** in the app's Settings once and restart it. The engine then listens only
on `127.0.0.1:8787` while still requiring Hub pairing; configure the Mini's
private Tailscale Serve HTTPS proxy to that loopback address and build the
plugin with the port-443 `wss://<mini>.ts.net/glasses` candidate listed in
`JOAT_RELEASE_WS_URLS`. This is not a public Funnel and does
not make loopback an authentication exemption.

Each home brain has one-time setup: its `openclaw.json` contains only the
approved Gateway origin and `hermes` agent ID; JOAT.app keeps the resulting
device identity/token in that Mac's Keychain and the OpenClaw host approves
that device. See [the Mac app deployment contract](../../docs/MAC_APP.md#home-mac-mini-brain-contract)
before treating a new mini as an Agent Terminal failover.

The one step it will not automate: adding the new Mac's Tailscale URL to
`JOAT_RELEASE_WS_URLS` in `apps/hub-plugin/.env` and repacking the plugin.
That is a deliberate security decision — the script detects the mismatch and
tells you what to add, but you make the change.

Model choice: `JOAT_STT_MODEL=<name>` overrides the default `large-v3_turbo`
(e.g. `base` on a low-RAM machine).
