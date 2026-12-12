#!/usr/bin/env node
/**
 * Single-Source-of-Truth Golden Contract Extractor & Live-Seam Wire Verifier.
 *
 * Loads the canonical `apps/hub-plugin/src/*.ts` layout builders AND the official
 * `@evenrealities/pretext` LVGL font measurement engine to verify the ACTUAL
 * BLE wire commands emitted by Swift's `EnterpriseGlassesLink`.
 *
 * Usage:
 *   node tests/ios/hub_plugin_golden.mjs --verify-trace <trace.json> [--out-report <report.json>]
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const WORKSPACE_ROOT = path.resolve(__dirname, '../..');
const HUB_SRC = path.join(WORKSPACE_ROOT, 'apps/hub-plugin/src');

function resolveHubNodeModules() {
  const candidates = [
    path.join(WORKSPACE_ROOT, 'apps/hub-plugin/node_modules'),
    path.resolve(WORKSPACE_ROOT, '../apps/hub-plugin/node_modules'),
  ];
  for (const c of candidates) {
    if (fs.existsSync(path.join(c, '@evenrealities/pretext/dist/font_measure.js'))) {
      return c;
    }
  }
  throw new Error(`Could not locate apps/hub-plugin/node_modules in: ${candidates.join(', ')}`);
}

const HUB_NM = resolveHubNodeModules();
const { createServer } = await import(path.join(HUB_NM, 'vite/dist/node/index.js'));
const pretext = await import(path.join(HUB_NM, '@evenrealities/pretext/dist/font_measure.js'));

const { getTextWidth, measureTextWrap } = pretext;
const FIRMWARE_LINE_HEIGHT = 27;

function utf8Bytes(str) {
  return Buffer.byteLength(String(str ?? ''), 'utf8');
}

function containerLineCapacity(height, padding = 0, border = 0) {
  return Math.max(0, Math.floor((height - 2 * (padding + border)) / FIRMWARE_LINE_HEIGHT));
}

function rectsOverlap(a, b) {
  return a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
}

function rectContains(outer, inner) {
  return (
    inner.x >= outer.x &&
    inner.y >= outer.y &&
    inner.x + inner.w <= outer.x + outer.w &&
    inner.y + inner.h <= outer.y + outer.h
  );
}

// Allowed intentional container overlaps (stacked dim/bright layers, bordered frames + children, clipped underlays).
const ALLOWED_FRAME_CHILDREN = new Map([
  ['note-frame', new Set(['note-head', 'note-meta', 'note-body'])],
  ['conversation', new Set(['wearer-turns', 'joat-turns', 'generation'])],
  ['tk-frame', new Set(['tk-dim', 'tk-bright'])],
  ['nav-pod', new Set(['nav-lbl', 'nav-val'])],
  ['terminal-card', new Set(['terminal-dim', 'terminal-bright'])],
  ['terminal-pod-dm', new Set(['terminal-pod-br'])],
]);

const ALLOWED_SAME_SLOT_PAIRS = new Set([
  'joat-turns|wearer-turns',
  'tk-bright|tk-dim',
  'terminal-bright|terminal-dim',
]);

// Underlay image containers whose pixel buffers are vertically clipped around floating cards.
const CLIPPABLE_UNDERLAY_IMAGES = new Set(['home-top', 'home-bot', 'rem-card', 'nav-turn', 'nav-map']);
const FLOATING_CARD_CONTAINERS = new Set([
  'note-frame', 'note-head', 'note-meta', 'note-body',
  'conversation', 'wearer-turns', 'joat-turns', 'generation',
]);

// Scrollable text containers (only full-page reader/QuickNotes `main` may exceed single-screen height if paginated/scrolled).
function isScrollableContainer(pageContainers, container) {
  if (container.containerName !== 'main') return false;
  // Navigation `main` (204x89) and Confirmation `main` (576x144) MUST NEVER overflow!
  const hasNavPod = pageContainers.some((c) => c.containerName === 'nav-pod');
  const hasConfirmContext = pageContainers.some((c) => c.containerName === 'context');
  if (hasNavPod || hasConfirmContext) return false;
  return true;
}

async function loadHubModules() {
  const srv = await createServer({
    configFile: false,
    root: path.join(WORKSPACE_ROOT, 'apps/hub-plugin'),
    logLevel: 'silent',
    server: { middlewareMode: true },
    resolve: {
      alias: [
        { find: '@evenrealities/even_hub_sdk', replacement: path.join(HUB_NM, '@evenrealities/even_hub_sdk/dist/index.js') },
        { find: '@evenrealities/pretext', replacement: path.join(HUB_NM, '@evenrealities/pretext/dist/font_measure.js') },
        { find: '@phosphor-icons/core', replacement: path.join(HUB_NM, '@phosphor-icons/core/assets') },
      ],
    },
  });
  const load = (file) => srv.ssrLoadModule(path.join(HUB_SRC, file));
  const [
    NotificationCard,
    AssistantConversationSurface,
    ConversationOverlay,
    HudPageBuilderMod,
    OverviewText,
    HomeImages,
    ReminderCard,
    TimekeepingCard,
    NavigationCard,
    NativeTerminalSurface,
    FirmwareText,
  ] = await Promise.all([
    load('NotificationCard.ts'),
    load('AssistantConversationSurface.ts'),
    load('ConversationOverlay.ts'),
    load('HudPageBuilder.ts'),
    load('OverviewText.ts'),
    load('HomeImages.ts'),
    load('ReminderCard.ts'),
    load('TimekeepingCard.ts'),
    load('NavigationCard.ts'),
    load('NativeTerminalSurface.ts'),
    load('FirmwareText.ts'),
  ]);
  return {
    srv,
    NotificationCard,
    AssistantConversationSurface,
    ConversationOverlay,
    HudPageBuilderMod,
    OverviewText,
    HomeImages,
    ReminderCard,
    TimekeepingCard,
    NavigationCard,
    NativeTerminalSurface,
    FirmwareText,
  };
}

function buildGoldenContracts(hub) {
  const builder = new hub.HudPageBuilderMod.HudPageBuilder(true);
  const ov = hub.OverviewText.OVERVIEW_TEXT_GEOMETRY;
  const nc = hub.NotificationCard.NOTIFICATION_CARD;
  const ac = hub.HudPageBuilderMod.ASSISTANT_CONVERSATION_GEOMETRY;
  const tk = hub.TimekeepingCard.TIMEKEEPING_CARD;
  const nav = hub.NavigationCard;
  const term = hub.NativeTerminalSurface.NATIVE_TERMINAL_GEOMETRY;
  const remCard = hub.ReminderCard.REMINDER_CARD;
  const remList = hub.ReminderCard.REMINDER_LIST;
  const reader = hub.HudPageBuilderMod.READER_TEXT_PAGE;

  // Canonical reference layouts built directly by apps/hub-plugin:
  const sampleCard1 = { id: 'n1', app: 'Messages', sender: 'Alex', body: 'On my way now.', at: 1_700_000_000_000, urgent: false };
  const sampleCard3 = {
    id: 'n2', app: 'Mail', sender: 'Sarah Chen',
    body: 'Quarterly design review moved to 3:30 PM in Conference Room B. Please bring the updated prototype notes.',
    at: 1_700_000_000_000, urgent: false,
  };
  const goldenNotif1 = hub.NotificationCard.notificationCardLayout(sampleCard1, { index: 0, count: 3 }, 1_700_000_000_000, '9:41');
  const goldenNotif3 = hub.NotificationCard.notificationCardLayout(sampleCard3, { index: 1, count: 3 }, 1_700_000_000_000, '9:41');

  const goldenConvThinking = hub.AssistantConversationSurface.conversationViewport(
    {
      conversationId: 'c1', revision: 1, state: 'thinking', continueAfterMs: 120_000, earlierTurnsOmitted: false,
      turns: [{ role: 'user', text: 'What is on my schedule today?' }],
    },
    0, 0, false,
  );
  const goldenConvReady = hub.AssistantConversationSurface.conversationViewport(
    {
      conversationId: 'c1', revision: 2, state: 'ready', continueAfterMs: 120_000, earlierTurnsOmitted: false,
      turns: [
        { role: 'user', text: 'What is on my schedule today?' },
        { role: 'assistant', text: 'You have standup at 10 AM and dentist at 3 PM.' },
      ],
    },
    0, 0, false,
  );
  const goldenReplyStage1 = hub.AssistantConversationSurface.replyDraftView(
    [{ role: 'assistant', text: 'What do you want to say to Alex Rivera?' }],
    0,
    hub.AssistantConversationSurface.REPLY_LISTENING_HINT,
  );
  const goldenReplyStage2 = hub.AssistantConversationSurface.replyDraftView(
    [
      { role: 'assistant', text: 'What do you want to say to Alex Rivera?' },
      { role: 'user', text: 'Running 5 minutes late, see you soon.' },
    ],
    undefined,
    hub.AssistantConversationSurface.REPLY_REVIEW_HINT,
  );

  const goldenList = builder.listLayout(['Item 1', 'Item 2'], { title: 'MESSAGES', hint: 'tap: open' });
  const goldenReader = builder.textPageLayout('Hello body', { status: '9:41 · MAIL', hint: '2x tap: back' }, { inset: true });
  const goldenConfirm = builder.confirmationLayout('Delete draft?', '9:41 · CONFIRM');

  const goldenTkPomodoro = hub.TimekeepingCard.composeTimekeepingCard({
    mode: 'pomodoro', phase: 'focus', running: true, lengthMs: 25 * 60_000, remainingMs: 18 * 60_000, completed: 1, blocksPerSet: 4,
  }, 1_700_000_000_000);
  const goldenTkTimer = hub.TimekeepingCard.composeTimekeepingCard({
    mode: 'timer', phase: 'idle', running: false, lengthMs: 25 * 60_000, remainingMs: 25 * 60_000, completed: 0, blocksPerSet: 4,
    timer: { active: true, running: true, lengthMs: 5 * 60_000, remainingMs: 3 * 60_000 + 20_000 },
  }, 1_700_000_000_000);
  const goldenTkStopwatch = hub.TimekeepingCard.composeTimekeepingCard({
    mode: 'stopwatch', phase: 'idle', running: false, lengthMs: 25 * 60_000, remainingMs: 25 * 60_000, completed: 0, blocksPerSet: 4,
    stopwatch: { active: true, running: true, elapsedMs: 74_000, lapsMs: [32_000], lapCount: 1 },
  }, 1_700_000_000_000);

  return {
    home: {
      rule: { x: ov.rule.x, y: ov.rule.y, width: ov.rule.width, height: ov.rule.height, borderWidth: 1, borderColor: 6 },
      paneLabels: { id: 16, x: ov.paneLabels.x, y: ov.paneLabels.y, width: ov.paneLabels.width, height: ov.paneLabels.height, textColor: 2, paddingLength: 2 },
      pane: { id: 1, x: ov.pane.x, y: ov.pane.y, width: ov.pane.width, height: ov.pane.height, textColor: 4, paddingLength: 2, isEventCapture: true },
      hint: { id: 4, x: ov.hint.x, y: ov.hint.y, width: ov.hint.width, height: ov.hint.height, paddingLength: 2 },
    },
    notificationCard: {
      left: nc.left, width: nc.width, top: nc.top, inset: nc.inset, topInset: nc.topInset, maxBottom: nc.maxBottom, gap: nc.gap,
      sample1FrameHeight: goldenNotif1.textObject.find((t) => t.containerName === 'note-frame').height,
      sample3FrameHeight: goldenNotif3.textObject.find((t) => t.containerName === 'note-frame').height,
      frameBorder: { borderWidth: 1, borderColor: 12, borderRadius: 4 },
      ids: { frame: 21, head: 22, meta: 23, body: 24 },
    },
    assistantConversation: {
      cardLeft: ac.cardLeft, cardWidth: ac.cardWidth, cardBottom: ac.cardBottom,
      transcriptLeft: ac.transcriptLeft, transcriptWidth: ac.transcriptWidth,
      frameBorder: { borderWidth: 1, borderColor: 12, borderRadius: 4 },
      ids: { frame: 11, wearer: 12, joat: 13, generation: 15 },
      thinkingHasNoFooter: goldenConvThinking.footerText.trim() === '',
      readyHasNoFooter: goldenConvReady.footerText.trim() === '',
      stage1Footer: goldenReplyStage1.footerText.trim(),
      stage2Footer: goldenReplyStage2.footerText.trim(),
    },
    listPage: {
      list: {
        x: goldenList.listObject[0].xPosition, y: goldenList.listObject[0].yPosition,
        width: goldenList.listObject[0].width, height: goldenList.listObject[0].height,
        paddingLength: goldenList.listObject[0].paddingLength,
      },
      hint: { x: 0, y: 253, width: 576, height: 35, paddingLength: 4 },
      fullRowTextWidth: 576 - 2 * 8 - 2 * 12 - 12, // 524
    },
    remindersSplit: {
      card: { id: 19, x: remCard.x, y: remCard.y, width: remCard.width, height: remCard.height },
      list: { x: remList.x, y: 35, width: remList.width, height: 216, itemWidth: remList.width - 16 },
      halfRowTextWidth: hub.HudPageBuilderMod.REMINDER_LIST_ROW_TEXT_WIDTH, // 236
    },
    timekeepingSplit: {
      frame: { id: 25, x: tk.x, y: tk.y, width: tk.width, height: tk.height, borderWidth: 1, borderColor: 6, borderRadius: 4 },
      dim: { id: 26, x: tk.textX, y: tk.dimY, width: tk.textWidth, height: tk.dimHeight, textColor: 2 },
      bright: { id: 27, x: tk.textX, y: tk.brightY, width: tk.textWidth, height: tk.brightHeight, textColor: 4 },
      samples: { pomodoro: goldenTkPomodoro, timer: goldenTkTimer, stopwatch: goldenTkStopwatch },
    },
    readerPage: {
      main: { id: 1, x: reader.x, y: 35, width: reader.width, height: 218, paddingLength: 4, textColor: 4 },
      hint: { id: 4, x: reader.x, y: 253, width: reader.width, height: 35, paddingLength: 4, textColor: 1 },
    },
    confirmationPage: {
      main: { id: 1, x: 0, y: 35, width: 576, height: 144, paddingLength: 4, textColor: 4 },
      context: { id: 2, x: 0, y: 183, width: 576, height: 35, paddingLength: 4, textColor: 3 },
      tray: { id: 3, x: 0, y: 218, width: 576, height: 35, paddingLength: 4 },
      hint: { id: 4, x: 0, y: 253, width: 576, height: 35, paddingLength: 4, textColor: 1 },
      defaultTitle: goldenConfirm.textObject.find((t) => t.containerName === 'main').content.split('\n')[0],
    },
    navigationActive: {
      turn: { id: 25, ...nav.NAVIGATION_TURN_BADGE },
      main: { id: 1, x: nav.NAVIGATION_GUIDANCE_MAIN.x, y: nav.NAVIGATION_GUIDANCE_MAIN.y, width: nav.NAVIGATION_GUIDANCE_MAIN.width, height: nav.NAVIGATION_GUIDANCE_MAIN.height },
      pod: { id: 26, ...nav.NAVIGATION_POD_FRAME, borderWidth: 1, borderColor: 6, borderRadius: 4 },
      labels: { id: 27, ...nav.NAVIGATION_POD_LABELS, textColor: 2 },
      values: { id: 28, ...nav.NAVIGATION_POD_VALUES, textColor: 4 },
      map: { id: 20, ...nav.NAVIGATION_SCHEMATIC_CARD },
    },
    agentTerminal: {
      roster: { id: 8, x: term.rosterX, y: term.rosterY, width: term.rosterWidth, height: term.rosterHeight, paddingLength: term.rosterPadding, borderWidth: term.rosterBorderWidth, borderColor: term.rosterBorderColor },
      podDim: { id: 9, x: term.podX, y: term.podY, width: term.podWidth, paddingLength: term.podPadding, borderRadius: term.podBorderRadius },
      card: { id: 12, x: term.cardX, width: term.cardWidth, borderWidth: term.cardBorderWidth, borderColor: term.cardBorderColor },
      dim: { id: 13, x: term.bodyX, width: term.bodyWidth, textColor: 2 },
      bright: { id: 14, x: term.bodyX, width: term.bodyWidth, textColor: 4 },
      foot: { id: 4, x: term.footX, y: term.footY, width: term.footWidth, height: term.footHeight, paddingLength: term.footPadding },
    },
  };
}

function verifyTrace(trace, golden, hub) {
  const failures = [];
  const warnings = [];
  const counts = {
    pretextWidthProbes: 0,
    pretextWrapProbes: 0,
    wireCommandsChecked: 0,
    containerWireChecks: 0,
    pretextOverflowChecks: 0,
    listRowChecks: 0,
    overlapPairChecks: 0,
    goldenGeometryChecks: 0,
    behavioralChecks: 0,
  };

  function assert(cond, msg, category = 'behavioralChecks') {
    counts[category] = (counts[category] ?? 0) + 1;
    if (!cond) failures.push(msg);
  }

  // ---------------------------------------------------------------------------
  // 1. Pretext Parity Audit (Swift G2FirmwareText vs REAL @evenrealities/pretext)
  // ---------------------------------------------------------------------------
  const probes = trace.pretextProbes ?? [];
  assert(probes.length >= 100, `Expected >= 100 pretext probes, got ${probes.length}`, 'pretextWidthProbes');
  for (const p of probes) {
    const realWidth = getTextWidth(p.text);
    counts.pretextWidthProbes += 1;
    // Underestimating width vs @evenrealities/pretext is DANGEROUS (causes LVGL wrap + scrollbar!).
    if (p.swiftWidth < realWidth) {
      failures.push(
        `PRETEXT UNDERESTIMATE: "${p.text}" -> Swift=${p.swiftWidth}px < pretext=${realWidth}px (delta=${p.swiftWidth - realWidth}px)`
      );
    }
    if (p.wrapWidth && p.swiftWrappedLines !== undefined) {
      const realLines = measureTextWrap(p.text, p.wrapWidth).lineCount;
      counts.pretextWrapProbes += 1;
      if (p.swiftWrappedLines < realLines) {
        failures.push(
          `PRETEXT WRAP UNDERCOUNT (w=${p.wrapWidth}): "${p.text}" -> Swift=${p.swiftWrappedLines} lines < pretext=${realLines} lines`
        );
      }
    }
    if (p.fittedOneLine !== undefined && p.fitWidth) {
      const realFitW = getTextWidth(p.fittedOneLine);
      counts.pretextWrapProbes += 1;
      if (realFitW > p.fitWidth) {
        failures.push(
          `PRETEXT fitOneLine OVERFLOW (max=${p.fitWidth}px): input="${p.text}" -> fitted="${p.fittedOneLine}" pretextWidth=${realFitW}px`
        );
      }
    }
  }

  // ---------------------------------------------------------------------------
  // 2. Full Command-Stream Replay: Wire Contract + Real Pretext Overflow + Overlap Audit
  // ---------------------------------------------------------------------------
  let activePage = null; // { texts: Map<id, obj>, lists: Map<id, obj>, images: Map<id, obj> }
  const checkpointStates = new Map();
  const commands = trace.commands ?? [];
  assert(commands.length >= 40, `Expected >= 40 emitted BLE commands, got ${commands.length}`, 'wireCommandsChecked');

  function auditActivePage(label, cmdIndex) {
    if (!activePage) return;
    const texts = Array.from(activePage.texts.values());
    const lists = Array.from(activePage.lists.values());
    const images = Array.from(activePage.images.values());
    const all = [
      ...texts.map((c) => ({ kind: 'text', c })),
      ...lists.map((c) => ({ kind: 'list', c })),
      ...images.map((c) => ({ kind: 'image', c })),
    ];

    assert(texts.length <= 8, `[${label} #${cmdIndex}] textObjects ${texts.length} > 8`, 'containerWireChecks');
    assert(lists.length <= 4, `[${label} #${cmdIndex}] listObjects ${lists.length} > 4`, 'containerWireChecks');
    assert(texts.length + lists.length <= 8, `[${label} #${cmdIndex}] text+list ${texts.length + lists.length} > 8`, 'containerWireChecks');
    assert(images.length <= 4, `[${label} #${cmdIndex}] imageObjects ${images.length} > 4`, 'containerWireChecks');
    assert(all.length >= 1 && all.length <= 12, `[${label} #${cmdIndex}] total containers ${all.length} not in 1..12`, 'containerWireChecks');

    // Unique IDs + event capture + all-or-nothing unique zOrderIndex
    const seenIds = new Set();
    let captureCount = 0;
    let zPresent = 0;
    const seenZ = new Set();
    for (const { kind, c } of all) {
      counts.containerWireChecks += 1;
      if (seenIds.has(c.containerId)) {
        failures.push(`[${label} #${cmdIndex}] duplicate containerId ${c.containerId} (${c.containerName})`);
      }
      seenIds.add(c.containerId);
      if (c.isEventCapture === true) captureCount += 1;
      if (c.zOrderIndex !== undefined && c.zOrderIndex !== null) {
        zPresent += 1;
        if (seenZ.has(c.zOrderIndex)) {
          failures.push(`[${label} #${cmdIndex}] duplicate zOrderIndex ${c.zOrderIndex} on ${c.containerName}`);
        }
        seenZ.add(c.zOrderIndex);
      }
      // Canvas bounds
      const x = c.xPosition ?? 0;
      const y = c.yPosition ?? 0;
      const w = c.width ?? 0;
      const h = c.height ?? 0;
      if (x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > 576 || y + h > 288) {
        failures.push(`[${label} #${cmdIndex}] ${kind} '${c.containerName}' out of 576x288 bounds: (${x},${y},${w}x${h})`);
      }
      if (utf8Bytes(c.containerName) < 1 || utf8Bytes(c.containerName) > 15) {
        failures.push(`[${label} #${cmdIndex}] containerName '${c.containerName}' > 15B`);
      }
    }
    assert(captureCount <= 1, `[${label} #${cmdIndex}] isEventCapture count=${captureCount} > 1`, 'containerWireChecks');
    assert(
      zPresent === 0 || zPresent === all.length,
      `[${label} #${cmdIndex}] partial zOrderIndex violation: ${zPresent}/${all.length} containers have zOrderIndex`,
      'containerWireChecks',
    );

    // Real @evenrealities/pretext LVGL wrap overflow check on EVERY non-scrolling text container!
    for (const t of texts) {
      const content = String(t.content ?? '');
      const pad = t.paddingLength ?? 0;
      const border = t.borderWidth ?? 0;
      const innerW = (t.width ?? 0) - 2 * (pad + border);
      const cap = containerLineCapacity(t.height ?? 0, pad, border);
      const drawsText = content.trim().length > 0;
      counts.pretextOverflowChecks += 1;
      if (!drawsText) continue;
      if (isScrollableContainer(texts, t)) {
        // Still verify byte cap
        if (utf8Bytes(content) > 1999) {
          failures.push(`[${label} #${cmdIndex}] scrollable '${t.containerName}' exceeds 1999B (${utf8Bytes(content)}B)`);
        }
        continue;
      }
      if (innerW <= 0 || cap < 1) {
        failures.push(
          `[${label} #${cmdIndex}] LVGL OVERFLOW '${t.containerName}': height=${t.height} pad=${pad} border=${border} -> capacity=${cap} lines (< 1) with text="${content.slice(0, 40)}"`
        );
        continue;
      }
      const measured = measureTextWrap(content, innerW);
      if (measured.lineCount > cap) {
        failures.push(
          `[${label} #${cmdIndex}] LVGL SCROLLBAR OVERFLOW '${t.containerName}' (id=${t.containerId}, ${t.width}x${t.height} pad=${pad} bw=${border} innerW=${innerW} cap=${cap}L): pretext wrapped to ${measured.lineCount}L! text=${JSON.stringify(content)}`
        );
      }
    }

    // List row pixel-width & UTF-8 byte checks (using REAL @evenrealities/pretext)
    for (const l of lists) {
      const items = l.itemContainer?.itemNames ?? [];
      const pad = l.paddingLength ?? 8;
      // Same rule as HudPageBuilder.ts: width - 2*pad - 2*12 (firmware row pad) - 12 (selection border reserve)
      const maxRowPx = (l.width ?? 576) - 2 * pad - 24 - 12;
      for (let i = 0; i < items.length; i++) {
        const row = String(items[i] ?? '');
        counts.listRowChecks += 1;
        if (utf8Bytes(row) > 63) {
          failures.push(`[${label} #${cmdIndex}] list '${l.containerName}' row[${i}] > 63B (${utf8Bytes(row)}B): ${JSON.stringify(row)}`);
        }
        if (row.includes('\n')) {
          failures.push(`[${label} #${cmdIndex}] list '${l.containerName}' row[${i}] contains newline: ${JSON.stringify(row)}`);
        }
        const rowPx = getTextWidth(row);
        if (rowPx > maxRowPx) {
          failures.push(
            `[${label} #${cmdIndex}] LIST ROW WRAP OVERFLOW '${l.containerName}' (w=${l.width}, maxRowPx=${maxRowPx}) row[${i}] pretext=${rowPx}px: ${JSON.stringify(row)}`
          );
        }
      }
    }

    // Illegal bounding-box overlap check
    const boxes = all.map(({ kind, c }) => ({
      kind,
      name: c.containerName,
      id: c.containerId,
      content: String(c.content ?? ''),
      x: c.xPosition ?? 0,
      y: c.yPosition ?? 0,
      w: c.width ?? 0,
      h: c.height ?? 0,
    }));
    const hasFloatingCard = boxes.some((b) => FLOATING_CARD_CONTAINERS.has(b.name));
    for (let i = 0; i < boxes.length; i++) {
      for (let j = i + 1; j < boxes.length; j++) {
        const a = boxes[i];
        const b = boxes[j];
        counts.overlapPairChecks += 1;
        if (!rectsOverlap(a, b)) continue;

        const pairKey = [a.name, b.name].sort().join('|');
        if (ALLOWED_SAME_SLOT_PAIRS.has(pairKey)) continue;
        if (ALLOWED_FRAME_CHILDREN.get(a.name)?.has(b.name) && rectContains(a, b)) continue;
        if (ALLOWED_FRAME_CHILDREN.get(b.name)?.has(a.name) && rectContains(b, a)) continue;
        // Floating card over vertically clipped underlay image tiles (`home-top`, `home-bot`, `rem-card`, `nav-turn`, `nav-map`)
        if (
          hasFloatingCard &&
          ((a.kind === 'image' && CLIPPABLE_UNDERLAY_IMAGES.has(a.name) && FLOATING_CARD_CONTAINERS.has(b.name)) ||
           (b.kind === 'image' && CLIPPABLE_UNDERLAY_IMAGES.has(b.name) && FLOATING_CARD_CONTAINERS.has(a.name)))
        ) {
          continue;
        }
        // `generation` footer on non-footer AssistantConversation sits at cardBottom - 13 with empty space `" "`
        // (matching AssistantConversationSurface.ts:371); non-empty footers MUST NOT overlap turns!
        if ((a.name === 'conversation' && b.name === 'generation') || (b.name === 'conversation' && a.name === 'generation')) {
          continue;
        }
        if (
          ((a.name === 'generation' && a.content.trim() === '' && (b.name === 'wearer-turns' || b.name === 'joat-turns')) ||
           (b.name === 'generation' && b.content.trim() === '' && (a.name === 'wearer-turns' || a.name === 'joat-turns')))
        ) {
          continue;
        }
        // `terminal-pod-dm` (12,61,552,58|84) + `terminal-pod-br` inside it
        if ((a.name === 'terminal-pod-dm' && b.name === 'terminal-pod-br') || (b.name === 'terminal-pod-dm' && a.name === 'terminal-pod-br')) {
          continue;
        }
        failures.push(
          `[${label} #${cmdIndex}] ILLEGAL OVERLAP: '${a.name}' (${a.x},${a.y},${a.w}x${a.h}) overlaps '${b.name}' (${b.x},${b.y},${b.w}x${b.h})`
        );
      }
    }
  }

  for (let idx = 0; idx < commands.length; idx++) {
    const cmd = commands[idx];
    const cpName = cmd.checkpoint ?? 'boot';
    counts.wireCommandsChecked += 1;
    if (cmd.name === 'createPage' || cmd.name === 'rebuildPage') {
      const p = cmd.parameters ?? {};
      activePage = {
        texts: new Map((p.textObjects ?? []).map((t) => [t.containerId, { ...t }])),
        lists: new Map((p.listObjects ?? []).map((l) => [l.containerId, { ...l }])),
        images: new Map((p.imageObjects ?? []).map((im) => [im.containerId, { ...im }])),
        menu: p.menu ?? null,
      };
      for (const t of activePage.texts.values()) {
        if (utf8Bytes(t.content) > 999) {
          failures.push(`[${cpName} #${idx}] ${cmd.name} '${t.containerName}' content ${utf8Bytes(t.content)}B > 999B`);
        }
      }
      auditActivePage(cpName, idx);
    } else if (cmd.name === 'updateText') {
      const p = cmd.parameters ?? {};
      if (!activePage || !activePage.texts.has(p.containerId)) {
        failures.push(`[${cpName} #${idx}] updateText targets unknown containerId=${p.containerId} ('${p.containerName}')`);
      } else {
        const cur = activePage.texts.get(p.containerId);
        cur.content = p.content ?? '';
        if (p.textColor !== undefined) cur.textColor = p.textColor;
        if (utf8Bytes(cur.content) > 1999) {
          failures.push(`[${cpName} #${idx}] updateText '${cur.containerName}' > 1999B`);
        }
        auditActivePage(cpName, idx);
      }
    } else if (cmd.name === 'updateImage') {
      const p = cmd.parameters ?? {};
      if (!activePage || !activePage.images.has(p.containerId)) {
        failures.push(`[${cpName} #${idx}] updateImage targets unknown containerId=${p.containerId} ('${p.containerName}')`);
      }
    }
    if (cmd.checkpointEnd) {
      checkpointStates.set(cmd.checkpointEnd, {
        texts: activePage ? Array.from(activePage.texts.values()).map((x) => ({ ...x })) : [],
        lists: activePage ? Array.from(activePage.lists.values()).map((x) => ({ ...x })) : [],
        images: activePage ? Array.from(activePage.images.values()).map((x) => ({ ...x })) : [],
        menu: activePage?.menu ?? null,
      });
    }
  }

  // Also capture checkpoint states directly from trace.checkpoints metadata
  const cpList = trace.checkpoints ?? [];
  const cpMap = new Map(cpList.map((c) => [c.name, c]));

  function checkBoxMatch(cpName, container, expected, fields) {
    assert(Boolean(container), `[golden:${cpName}] missing expected container`, 'goldenGeometryChecks');
    if (!container) return;
    const keyMap = { x: 'xPosition', y: 'yPosition', width: 'width', height: 'height', borderWidth: 'borderWidth', borderColor: 'borderColor', borderRadius: 'borderRadius', paddingLength: 'paddingLength', textColor: 'textColor', isEventCapture: 'isEventCapture', id: 'containerId' };
    for (const f of fields) {
      const wireKey = keyMap[f] ?? f;
      const got = container[wireKey];
      const exp = expected[f];
      assert(got === exp, `[golden:${cpName}] '${container.containerName}'.${wireKey} = ${got}, expected ${exp} (from apps/hub-plugin)`, 'goldenGeometryChecks');
    }
  }

  function pageAt(cpName) {
    const cp = cpMap.get(cpName);
    if (!cp) {
      failures.push(`Missing required checkpoint '${cpName}' in live trace`);
      return null;
    }
    return cp.page;
  }

  function findByName(page, kind, name) {
    if (!page) return null;
    const arr = kind === 'text' ? page.textObjects : (kind === 'list' ? page.listObjects : page.imageObjects);
    return (arr ?? []).find((c) => c.containerName === name) ?? null;
  }

  // ---------------------------------------------------------------------------
  // 3. Golden Geometry & Contract Diffs Against apps/hub-plugin (Single Source of Truth)
  // ---------------------------------------------------------------------------

  // 3a. Home Overview (All 5 tabs via real swipe!)
  const homeTabs = [
    { cp: '01_home_notifications', row: 0, cursor: '>\n \n \n \n ' },
    { cp: '02_home_reminders', row: 1, cursor: ' \n>\n \n \n ' },
    { cp: '03_home_news', row: 2, cursor: ' \n \n>\n \n ' },
    { cp: '04_home_pomodoro', row: 3, cursor: ' \n \n \n>\n ' },
    { cp: '05_home_quicknotes', row: 4, cursor: ' \n \n \n \n>' },
  ];
  const homePaneContents = [];
  for (const ht of homeTabs) {
    const p = pageAt(ht.cp);
    if (!p) continue;
    checkBoxMatch(ht.cp, findByName(p, 'text', 'rule'), golden.home.rule, ['x', 'y', 'width', 'height', 'borderWidth', 'borderColor']);
    checkBoxMatch(ht.cp, findByName(p, 'text', 'pane-l'), golden.home.paneLabels, ['id', 'x', 'y', 'width', 'height', 'textColor', 'paddingLength']);
    checkBoxMatch(ht.cp, findByName(p, 'text', 'pane'), golden.home.pane, ['id', 'x', 'y', 'width', 'height', 'textColor', 'paddingLength', 'isEventCapture']);
    checkBoxMatch(ht.cp, findByName(p, 'text', 'hint'), golden.home.hint, ['id', 'x', 'y', 'width', 'height', 'paddingLength']);
    const cursor = findByName(p, 'text', 'tab-cursor');
    assert(cursor?.content === ht.cursor, `[${ht.cp}] tab-cursor expected ${JSON.stringify(ht.cursor)}, got ${JSON.stringify(cursor?.content)}`);
    assert(Boolean(findByName(p, 'image', 'hdr-left')) && Boolean(findByName(p, 'image', 'hdr-right')), `[${ht.cp}] missing 24px raster spine`);
    assert(Boolean(findByName(p, 'image', 'home-top')) && Boolean(findByName(p, 'image', 'home-bot')), `[${ht.cp}] missing static home-top/home-bot tiles`);
    const paneText = findByName(p, 'text', 'pane')?.content ?? '';
    homePaneContents.push(paneText);
    if (ht.row !== 0) {
      // Zero notification bleed onto Reminders / News / Pomodoro / QuickNotes!
      assert(!paneText.includes('Alex Rivera: Gate changed'), `[${ht.cp}] NOTIFICATION BLEED detected in non-Notifications right pane: ${JSON.stringify(paneText)}`);
    }
    // Verify ZERO updateImage commands occurred during swipes 02..05!
    if (ht.row > 0) {
      const cpMeta = cpMap.get(ht.cp);
      assert(
        (cpMeta.deltaImageCommands ?? 0) === 0,
        `[${ht.cp}] Home swipe emitted ${cpMeta.deltaImageCommands} updateImage commands (MUST be 0!)`,
      );
      assert(
        (cpMeta.deltaRebuildCommands ?? 0) === 0,
        `[${ht.cp}] Home swipe emitted ${cpMeta.deltaRebuildCommands} rebuildPage commands (MUST be 0!)`,
      );
    }
  }
  assert(new Set(homePaneContents).size === 5, `Expected 5 distinct Home tab right-pane contents, got ${new Set(homePaneContents).size}`);

  // 3b. Idempotency check (duplicate downlinks must emit 0 rebuildPage and 0 updateImage!)
  const idemCp = cpMap.get('06_home_idempotency');
  if (idemCp) {
    assert(
      (idemCp.deltaRebuildCommands ?? 0) === 0 && (idemCp.deltaImageCommands ?? 0) === 0 && (idemCp.deltaTextCommands ?? 0) === 0,
      `[06_home_idempotency] Duplicate identical downlinks emitted redundant BLE writes: rebuild=${idemCp.deltaRebuildCommands} text=${idemCp.deltaTextCommands} image=${idemCp.deltaImageCommands}`,
    );
  } else {
    failures.push('Missing checkpoint 06_home_idempotency');
  }

  // 3c. Floating NotificationCard over Home (tap browse + step 1/3 -> 2/2 + dimmed underlay below card!)
  for (const cpName of ['07_notif_browse_1_of_3', '08_notif_browse_2_of_2', '10_notif_over_reminders', '12_notif_over_navigation', '22_quicknotes_ai_cue_popup']) {
    const p = pageAt(cpName);
    if (!p) continue;
    const frame = findByName(p, 'text', 'note-frame');
    const head = findByName(p, 'text', 'note-head');
    const meta = findByName(p, 'text', 'note-meta');
    const body = findByName(p, 'text', 'note-body');
    checkBoxMatch(cpName, frame, golden.notificationCard.frameBorder, ['borderWidth', 'borderColor', 'borderRadius']);
    assert(frame?.xPosition === golden.notificationCard.left && frame?.width === golden.notificationCard.width && frame?.yPosition === golden.notificationCard.top,
      `[golden:${cpName}] note-frame box (${frame?.xPosition},${frame?.yPosition},${frame?.width}) != (${golden.notificationCard.left},${golden.notificationCard.top},${golden.notificationCard.width})`, 'goldenGeometryChecks');
    assert(Boolean(head) && Boolean(meta) && Boolean(body), `[golden:${cpName}] missing note-head/note-meta/note-body`, 'goldenGeometryChecks');
    assert(body?.isEventCapture === true, `[golden:${cpName}] note-body must hold isEventCapture`, 'goldenGeometryChecks');
    assert(head?.yPosition === meta?.yPosition, `[golden:${cpName}] note-head and note-meta must share same row`, 'goldenGeometryChecks');
    assert(!body?.content?.includes('tap: dismiss') && !body?.content?.includes('2x tap:'), `[${cpName}] NotificationCard must NOT put gesture footer inside body`);
    // Verify dimmed underlay exists BELOW cardBottom + 6!
    const cardBottom = (frame?.yPosition ?? 0) + (frame?.height ?? 0);
    const underItems = [
      ...(p.textObjects ?? []).filter((t) => !['note-frame', 'note-head', 'note-meta', 'note-body'].includes(t.containerName)),
      ...(p.listObjects ?? []),
    ];
    for (const u of underItems) {
      assert(
        (u.yPosition ?? 0) >= cardBottom + golden.notificationCard.gap,
        `[${cpName}] underlay '${u.containerName}' y=${u.yPosition} intrudes above cardBottom+6 (${cardBottom + 6})`,
      );
      if (u.textColor !== undefined) {
        assert(u.textColor <= 1, `[${cpName}] underlay '${u.containerName}' textColor=${u.textColor} not dimmed (<= 1)`);
      }
    }
    if (cpName === '07_notif_browse_1_of_3') {
      assert(meta?.content?.includes('1/3'), `[07_notif_browse_1_of_3] note-meta expected '1/3', got ${JSON.stringify(meta?.content)}`);
      // With a 7-line Home pane beneath a short notification, right-pane dimmed rows MUST survive below the card!
      assert(underItems.some((u) => u.containerName === 'pane'), `[07_notif_browse_1_of_3] expected dimmed Home 'pane' rows visible below short NotificationCard`);
    }
    if (cpName === '08_notif_browse_2_of_2') {
      assert(meta?.content?.includes('1/2') || meta?.content?.includes('2/2'), `[08_notif_browse_2_of_2] expected updated count in note-meta, got ${JSON.stringify(meta?.content)}`);
    }
  }

  // 3d. JOAT Assistant Conversation (thinking, ready, long-scroll clamp check, dismiss restores Home!)
  for (const cpName of ['13_joat_thinking_over_home', '14_joat_reply_over_home', '15_joat_long_scroll_up', '16_joat_long_scroll_down_1']) {
    const p = pageAt(cpName);
    if (!p) continue;
    const conv = findByName(p, 'text', 'conversation');
    const wearer = findByName(p, 'text', 'wearer-turns');
    const joat = findByName(p, 'text', 'joat-turns');
    const gen = findByName(p, 'text', 'generation');
    checkBoxMatch(cpName, conv, golden.assistantConversation.frameBorder, ['borderWidth', 'borderColor', 'borderRadius']);
    assert(conv?.xPosition === golden.assistantConversation.cardLeft && conv?.width === golden.assistantConversation.cardWidth,
      `[golden:${cpName}] conversation card x/w mismatch`, 'goldenGeometryChecks');
    assert((conv?.yPosition ?? 0) + (conv?.height ?? 0) === golden.assistantConversation.cardBottom,
      `[golden:${cpName}] conversation cardBottom=${(conv?.yPosition ?? 0) + (conv?.height ?? 0)} != ${golden.assistantConversation.cardBottom}`, 'goldenGeometryChecks');
    assert(conv?.isEventCapture === true, `[golden:${cpName}] conversation frame must hold isEventCapture`, 'goldenGeometryChecks');
    assert(wearer?.textColor === 2 && joat?.textColor === 4, `[golden:${cpName}] wearer(2)/joat(4) brightness mismatch`, 'goldenGeometryChecks');
    // Normal replies carry ZERO gesture footer in `generation`!
    assert((gen?.content ?? '').trim() === '', `[${cpName}] normal JOAT box must have EMPTY generation footer, got ${JSON.stringify(gen?.content)}`);
    if (cpName === '13_joat_thinking_over_home') {
      assert((joat?.content ?? '').includes('■ □'), `[13_joat_thinking_over_home] JOAT working glyph '■ □' missing from joat-turns`);
    }
    // Underlay text/list above cardTop - 6 must NOT intrude into card
    const cardTop = conv?.yPosition ?? 0;
    const underItems = [
      ...(p.textObjects ?? []).filter((t) => !['conversation', 'wearer-turns', 'joat-turns', 'generation'].includes(t.containerName)),
      ...(p.listObjects ?? []),
    ];
    for (const u of underItems) {
      assert(
        (u.yPosition ?? 0) + (u.height ?? 0) <= cardTop - golden.assistantConversation.cardBottom + golden.assistantConversation.cardBottom - 6,
        `[${cpName}] underlay '${u.containerName}' bottom=${(u.yPosition ?? 0) + (u.height ?? 0)} intrudes past cardTop-6 (${cardTop - 6})`,
      );
    }
  }
  // Crucial scroll-clamp property check: after 12 scrollUp swipes on a 10-line reply (maxScroll = 3),
  // a SINGLE scrollDown MUST immediately advance toward tail (text MUST change)!
  const upJoat = findByName(pageAt('15_joat_long_scroll_up'), 'text', 'joat-turns')?.content ?? '';
  const downJoat = findByName(pageAt('16_joat_long_scroll_down_1'), 'text', 'joat-turns')?.content ?? '';
  assert(
    upJoat !== downJoat,
    `[SCROLL CLAMP BUG] After over-scrolling up (12x) on long JOAT reply, 1x scrollDown did NOT move the viewport! conversationScrollFromTail is unbounded!`,
  );

  // 3e. Messages 2-Stage Reply Draft (Stage 1 prompt + Stage 2 review in JOAT's box over Messages reader)
  const msgStage1 = pageAt('19_messages_stage1_prompt');
  if (msgStage1) {
    const gen = findByName(msgStage1, 'text', 'generation');
    const wearer = findByName(msgStage1, 'text', 'wearer-turns');
    assert(gen?.content?.trim() === golden.assistantConversation.stage1Footer, `[19_messages_stage1_prompt] footer expected '${golden.assistantConversation.stage1Footer}', got ${JSON.stringify(gen?.content?.trim())}`);
    assert((wearer?.content ?? '').includes('■ □'), `[19_messages_stage1_prompt] listening glyph '■ □' missing on wearer row`);
  }
  const msgStage2 = pageAt('20_messages_stage2_review');
  if (msgStage2) {
    const gen = findByName(msgStage2, 'text', 'generation');
    const joat = findByName(msgStage2, 'text', 'joat-turns');
    const wearer = findByName(msgStage2, 'text', 'wearer-turns');
    assert(gen?.content?.trim() === golden.assistantConversation.stage2Footer, `[20_messages_stage2_review] footer expected '${golden.assistantConversation.stage2Footer}', got ${JSON.stringify(gen?.content?.trim())}`);
    assert((joat?.content ?? '').includes('Alex Rivera'), `[20_messages_stage2_review] missing recipient in joat-turns`);
    assert((wearer?.content ?? '').includes('Running 5 minutes late'), `[20_messages_stage2_review] missing spoken draft in wearer-turns`);
    assert(cpMap.get('20_messages_stage2_review')?.state?.modalActive === true, `[20_messages_stage2_review] modalActive must be true`);
  }

  // 3f. Reminders Split Card
  const remPage = pageAt('09_reminders_split');
  if (remPage) {
    checkBoxMatch('09_reminders_split', findByName(remPage, 'image', 'rem-card'), golden.remindersSplit.card, ['id', 'x', 'y', 'width', 'height']);
    checkBoxMatch('09_reminders_split', findByName(remPage, 'list', 'list'), golden.remindersSplit.list, ['x', 'y', 'width', 'height']);
  }

  // 3g. Timekeeping Split Card (Pomodoro, Timer, AND Stopwatch modes!)
  for (const tkCase of [
    { cp: '23_timekeeping_pomodoro', expectDim: '● Pomo', expectSub: 'FOCUS' },
    { cp: '24_timekeeping_timer', expectDim: '● Timer', expectSub: 'COUNTDOWN' },
    { cp: '25_timekeeping_stopwatch', expectDim: '● Watch', expectSub: 'STOPWATCH' },
  ]) {
    const p = pageAt(tkCase.cp);
    if (!p) continue;
    checkBoxMatch(tkCase.cp, findByName(p, 'text', 'tk-frame'), golden.timekeepingSplit.frame, ['id', 'x', 'y', 'width', 'height', 'borderWidth', 'borderColor', 'borderRadius']);
    checkBoxMatch(tkCase.cp, findByName(p, 'text', 'tk-dim'), golden.timekeepingSplit.dim, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    checkBoxMatch(tkCase.cp, findByName(p, 'text', 'tk-bright'), golden.timekeepingSplit.bright, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    const dim = findByName(p, 'text', 'tk-dim')?.content ?? '';
    const bright = findByName(p, 'text', 'tk-bright')?.content ?? '';
    assert(dim.includes(tkCase.expectDim), `[${tkCase.cp}] tk-dim missing active mode dot '${tkCase.expectDim}': ${JSON.stringify(dim)}`);
    assert(dim.includes(tkCase.expectSub), `[${tkCase.cp}] tk-dim missing canonical TimekeepingCard.ts status '${tkCase.expectSub}': ${JSON.stringify(dim)}`);
    if (tkCase.cp === '24_timekeeping_timer') {
      assert(bright.startsWith('03:20'), `[24_timekeeping_timer] Timer countdown expected '03:20', got ${JSON.stringify(bright)}`);
    }
    if (tkCase.cp === '25_timekeeping_stopwatch') {
      assert(bright.startsWith('01:14'), `[25_timekeeping_stopwatch] Stopwatch elapsed expected '01:14', got ${JSON.stringify(bright)}`);
    }
  }

  // 3h. Navigation Active HUD
  const navPage = pageAt('11_navigation_active');
  if (navPage) {
    checkBoxMatch('11_navigation_active', findByName(navPage, 'image', 'nav-turn'), golden.navigationActive.turn, ['id', 'x', 'y', 'width', 'height']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'main'), golden.navigationActive.main, ['id', 'x', 'y', 'width', 'height']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'nav-pod'), golden.navigationActive.pod, ['id', 'x', 'y', 'width', 'height', 'borderWidth', 'borderColor', 'borderRadius']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'nav-lbl'), golden.navigationActive.labels, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'nav-val'), golden.navigationActive.values, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'image', 'nav-map'), golden.navigationActive.map, ['id', 'x', 'y', 'width', 'height']);
  }

  // 3i. Confirmation Generic Gate
  const confPage = pageAt('26_confirmation_generic');
  if (confPage) {
    checkBoxMatch('26_confirmation_generic', findByName(confPage, 'text', 'main'), golden.confirmationPage.main, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'textColor']);
    checkBoxMatch('26_confirmation_generic', findByName(confPage, 'text', 'context'), golden.confirmationPage.context, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'textColor']);
    checkBoxMatch('26_confirmation_generic', findByName(confPage, 'text', 'tray'), golden.confirmationPage.tray, ['id', 'x', 'y', 'width', 'height', 'paddingLength']);
    checkBoxMatch('26_confirmation_generic', findByName(confPage, 'text', 'hint'), golden.confirmationPage.hint, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'textColor']);
  }

  // 3j. Agent Terminal (Ready, Working, Approval)
  for (const cpName of ['27_terminal_working', '28_terminal_approval']) {
    const p = pageAt(cpName);
    if (!p) continue;
    checkBoxMatch(cpName, findByName(p, 'text', 'terminal-roster'), golden.agentTerminal.roster, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'borderWidth', 'borderColor']);
    checkBoxMatch(cpName, findByName(p, 'text', 'terminal-pod-dm'), golden.agentTerminal.podDim, ['id', 'x', 'y', 'width', 'paddingLength', 'borderRadius']);
    checkBoxMatch(cpName, findByName(p, 'text', 'terminal-card'), golden.agentTerminal.card, ['id', 'x', 'width', 'borderWidth', 'borderColor']);
    checkBoxMatch(cpName, findByName(p, 'text', 'terminal-dim'), golden.agentTerminal.dim, ['id', 'x', 'width', 'textColor']);
    checkBoxMatch(cpName, findByName(p, 'text', 'terminal-bright'), golden.agentTerminal.bright, ['id', 'x', 'width', 'textColor']);
    checkBoxMatch(cpName, findByName(p, 'text', 'terminal-foot'), golden.agentTerminal.foot, ['id', 'x', 'y', 'width', 'height', 'paddingLength']);
  }

  // 3k. Overlay Cleanup & Restoration Checks
  for (const cleanCp of ['17_home_restored_after_joat', '21_messages_restored_after_confirm', '29_clean_final_home']) {
    const meta = cpMap.get(cleanCp);
    if (!meta) {
      failures.push(`Missing restoration checkpoint '${cleanCp}'`);
      continue;
    }
    const st = meta.state ?? {};
    assert(!st.modalActive, `[${cleanCp}] leaked modalActive == true`);
    assert(!st.hasActivePrompt, `[${cleanCp}] leaked activePrompt != nil`);
    assert(!st.hasActiveConfirm, `[${cleanCp}] leaked activeConfirm != nil`);
    assert(!st.hasActiveNotificationPopup, `[${cleanCp}] leaked activeNotificationPopup != nil`);
    assert(!st.activeConversationOverlay, `[${cleanCp}] leaked activeConversationOverlay == true`);
  }

  return { failures, warnings, counts, golden };
}

// CLI entrypoint
const args = process.argv.slice(2);
const verifyIdx = args.indexOf('--verify-trace');
const emitIdx = args.indexOf('--emit-golden');
const reportIdx = args.indexOf('--out-report');

const hub = await loadHubModules();
try {
  const golden = buildGoldenContracts(hub);
  if (emitIdx !== -1 && args[emitIdx + 1]) {
    fs.writeFileSync(args[emitIdx + 1], JSON.stringify(golden, null, 2));
    console.log(`Wrote canonical hub-plugin golden contracts to ${args[emitIdx + 1]}`);
  }
  if (verifyIdx !== -1 && args[verifyIdx + 1]) {
    const trace = JSON.parse(fs.readFileSync(args[verifyIdx + 1], 'utf8'));
    const result = verifyTrace(trace, golden, hub);
    const totalChecks = Object.values(result.counts).reduce((a, b) => a + b, 0);
    const summary = {
      passed: result.failures.length === 0,
      totalChecks,
      failureCount: result.failures.length,
      counts: result.counts,
      failures: result.failures,
      warnings: result.warnings,
    };
    if (reportIdx !== -1 && args[reportIdx + 1]) {
      fs.writeFileSync(args[reportIdx + 1], JSON.stringify(summary, null, 2));
    }
    console.log(`GOLDEN + PRETEXT AUDIT: ${totalChecks} checks executed, ${result.failures.length} failures`);
    for (const [k, v] of Object.entries(result.counts)) {
      console.log(`  - ${k}: ${v}`);
    }
    if (result.failures.length > 0) {
      console.error('\nFAILURES DETECTED:');
      for (const f of result.failures) console.error(`  [FAIL] ${f}`);
      process.exitCode = 1;
    }
  }
} finally {
  await hub.srv.close();
}
