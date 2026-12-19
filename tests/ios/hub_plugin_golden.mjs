#!/usr/bin/env node
/**
 * Visual regression fixtures for the native Enterprise layout.
 *
 * Loads the legacy `apps/hub-plugin/src/*.ts` layout builders AND the official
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
  ['tp-frame', new Set(['tp-dim', 'tp-bright'])],
  ['nav-pod', new Set(['nav-lbl', 'nav-val'])],
  ['terminal-card', new Set(['terminal-dim', 'terminal-bright'])],
  ['terminal-pod-dm', new Set(['terminal-pod-br'])],
]);

const ALLOWED_SAME_SLOT_PAIRS = new Set([
  'joat-turns|wearer-turns',
  'tk-bright|tk-dim',
  'tp-bright|tp-dim',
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
    NavigationHud,
    TerminalPickerCard,
    NativeTerminalSurface,
    FirmwareText,
    HeaderImage,
    NavigationProgress,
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
    load('NavigationHud.ts'),
    load('TerminalPickerCard.ts'),
    load('NativeTerminalSurface.ts'),
    load('FirmwareText.ts'),
    load('HeaderImage.ts'),
    load('NavigationProgress.ts'),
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
    NavigationHud,
    TerminalPickerCard,
    NativeTerminalSurface,
    FirmwareText,
    HeaderImage,
    NavigationProgress,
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
      // Moved up to line up with the turn arrow and make room for the next direction below it.
      map: { id: 20, ...nav.NAVIGATION_SCHEMATIC_CARD, y: nav.NAVIGATION_TURN_BADGE.y },
      next: { id: 30, x: 296, y: 192, width: 264, height: 54, textColor: 3 },
    },
    agentTerminal: {
      roster: { id: 8, x: term.rosterX, y: term.rosterY, width: term.rosterWidth, height: term.rosterHeight, paddingLength: term.rosterPadding, borderWidth: term.rosterBorderWidth, borderColor: term.rosterBorderColor },
      podDim: { id: 9, x: term.podX, y: term.podY, width: term.podWidth, paddingLength: term.podPadding, borderRadius: term.podBorderRadius },
      card: { id: 12, x: term.cardX, width: term.cardWidth, borderWidth: term.cardBorderWidth, borderColor: term.cardBorderColor },
      dim: { id: 13, x: term.bodyX, width: term.bodyWidth, textColor: 2 },
      bright: { id: 14, x: term.bodyX, width: term.bodyWidth, textColor: 4 },
      foot: { id: 4, x: term.footX, y: term.footY, width: term.footWidth, height: term.footHeight, paddingLength: term.footPadding },
    },
    terminalPicker: {
      frame: { id: 35, x: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.x, y: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.y, width: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.width, height: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.height, borderWidth: 1, borderColor: 6, borderRadius: 4 },
      dim: { id: 36, x: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.textX, y: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.textY, width: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.textWidth, height: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.textHeight, textColor: 2 },
      bright: { id: 37, x: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.textX, y: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.textY, width: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.textWidth, height: hub.TerminalPickerCard.TERMINAL_PICKER_CARD.textHeight, textColor: 4 },
      list: { x: remList.x, y: 35, width: remList.width, height: 216 },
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
    const infoBox = findByName(p, 'text', 'info');
    assert(Boolean(infoBox) && infoBox.containerId === 2 && (infoBox.content ?? '').trim().length > 0, `[${ht.cp}] missing firmware-font top-left 'info' container (Date/Weather/Unread)`);
    assert(!findByName(p, 'image', 'home-top'), `[${ht.cp}] 'home-top' image container must be replaced by firmware-font 'info'`);
    const cursor = findByName(p, 'text', 'tab-cursor');
    assert(cursor?.content === ht.cursor, `[${ht.cp}] tab-cursor expected ${JSON.stringify(ht.cursor)}, got ${JSON.stringify(cursor?.content)}`);
    assert(Boolean(findByName(p, 'image', 'hdr-left')) && Boolean(findByName(p, 'image', 'hdr-right')), `[${ht.cp}] missing raster header spine`);
    assert(Boolean(findByName(p, 'image', 'home-bot')), `[${ht.cp}] missing static home-bot tabs tile`);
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
  const msgStage1Reopened = pageAt('19c_messages_stage1_reopened_after_cancel');
  if (msgStage1Reopened) {
    const wearer = findByName(msgStage1Reopened, 'text', 'wearer-turns')?.content ?? '';
    assert(
      wearer.includes('■ □') && !wearer.includes('Running 5 minutes late'),
      `[19c_messages_stage1_reopened_after_cancel] cancelled draft leaked onto reopened Stage 1 Reply: ${JSON.stringify(wearer)}`,
    );
  }
  const msgStage2 = pageAt('20_messages_stage2_review');
  if (msgStage2) {
    const gen = findByName(msgStage2, 'text', 'generation');
    const joat = findByName(msgStage2, 'text', 'joat-turns');
    const wearer = findByName(msgStage2, 'text', 'wearer-turns');
    const underMain = findByName(msgStage2, 'text', 'main');
    assert(gen?.content?.trim() === golden.assistantConversation.stage2Footer, `[20_messages_stage2_review] footer expected '${golden.assistantConversation.stage2Footer}', got ${JSON.stringify(gen?.content?.trim())}`);
    assert((joat?.content ?? '').includes('Alex Rivera'), `[20_messages_stage2_review] missing recipient in joat-turns`);
    assert((wearer?.content ?? '').includes('Running 5 minutes late'), `[20_messages_stage2_review] missing spoken draft in wearer-turns`);
    assert(cpMap.get('20_messages_stage2_review')?.state?.modalActive === true, `[20_messages_stage2_review] modalActive must be true`);
    const underLines = (underMain?.content ?? '').split('\n');
    const contLine = underLines.find((l) => l.includes('starts in 12 minutes'));
    assert(contLine !== undefined && /^\s{4,}starts in 12 minutes/.test(contLine), `[20_messages_stage2_review] cutTextAbove MUST preserve hanging indent on continuation line, got ${JSON.stringify(contLine)}`);
  }

  // 3f. Reminders: List without card, Split Card with card, Detail text page, Productivity due/saved
  const remNoCard = pageAt('09a_reminders_list_no_card');
  if (remNoCard) {
    assert(!findByName(remNoCard, 'image', 'rem-card'), '[09a_reminders_list_no_card] MUST NOT draw bogus empty rem-card when reminderCard is absent!');
    checkBoxMatch('09a_reminders_list_no_card', findByName(remNoCard, 'list', 'list'), golden.listPage.list, ['x', 'y', 'width', 'height']);
    const hint = findByName(remNoCard, 'text', 'hint')?.content ?? '';
    assert(hint.includes('2x tap: home') && !hint.includes('left x2'), `[09a_reminders_list_no_card] hint not normalized by formatHint: ${JSON.stringify(hint)}`);
  }
  const remDetail = pageAt('09b_reminders_detail');
  if (remDetail) {
    assert((remDetail.listObjects ?? []).length === 0, '[09b_reminders_detail] REMINDERS · DETAIL MUST render as text page, NOT ListContainer!');
    checkBoxMatch('09b_reminders_detail', findByName(remDetail, 'text', 'main'), golden.readerPage.main, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'textColor']);
    const hint = findByName(remDetail, 'text', 'hint')?.content ?? '';
    assert(hint.includes('2x tap: back') && !hint.includes('left x2'), `[09b_reminders_detail] hint not normalized: ${JSON.stringify(hint)}`);
  }
  const remProdDue = pageAt('09c_reminders_productivity_due');
  if (remProdDue) {
    const main = findByName(remProdDue, 'text', 'main');
    const hint = findByName(remProdDue, 'text', 'hint');
    assert(main?.xPosition === 0 && main?.width === 576, `[09c_reminders_productivity_due] productivity due page must be inset:false (x=0,w=576), got (${main?.xPosition},${main?.width})`);
    assert((main?.content ?? '').startsWith('Reminders · DUE NOW'), `[09c_reminders_productivity_due] expected 'Reminders · DUE NOW', got ${JSON.stringify(main?.content)}`);
    assert((hint?.content ?? '').includes('tap: complete') && (hint?.content ?? '').includes('2x tap: Reminders'), `[09c_reminders_productivity_due] unexpected hint ${JSON.stringify(hint?.content)}`);
  }
  const remProdSaved = pageAt('09d_reminders_productivity_saved');
  if (remProdSaved) {
    const main = findByName(remProdSaved, 'text', 'main');
    const hint = findByName(remProdSaved, 'text', 'hint');
    assert(main?.xPosition === 0 && main?.width === 576, `[09d_reminders_productivity_saved] receipt overlay must be inset:false (x=0,w=576)`);
    assert((main?.content ?? '').startsWith('SAVED · Pick up espresso beans'), `[09d_reminders_productivity_saved] unexpected receipt ${JSON.stringify(main?.content)}`);
    assert((hint?.content ?? '').trim() === 'tap: dismiss', `[09d_reminders_productivity_saved] expected 'tap: dismiss', got ${JSON.stringify(hint?.content)}`);
  }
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

  // 3h. Navigation: FULL flow (saved places + ALL pre-route views + REAL NavigationMaps.swift active HUD + off_route + arrived + uplinks!)
  const navSaved = pageAt('11a_nav_saved_places');
  if (navSaved) {
    checkBoxMatch('11a_nav_saved_places', findByName(navSaved, 'list', 'list'), golden.listPage.list, ['x', 'y', 'width', 'height']);
    const hint = findByName(navSaved, 'text', 'hint')?.content ?? '';
    assert(hint === 'tap: choose · 2x tap: back', `[11a_nav_saved_places] expected formatted hint 'tap: choose · 2x tap: back', got ${JSON.stringify(hint)}`);
  }
  const navDest = pageAt('11b_nav_destination');
  if (navDest) {
    assert((navDest.listObjects ?? []).length === 0, '[11b_nav_destination] destination view must be text page');
    checkBoxMatch('11b_nav_destination', findByName(navDest, 'text', 'main'), golden.readerPage.main, ['id', 'x', 'y', 'width', 'height']);
    const body = findByName(navDest, 'text', 'main')?.content ?? '';
    const hint = findByName(navDest, 'text', 'hint')?.content ?? '';
    assert(body.startsWith('CONFIRM DESTINATION\nCorner Bakery'), `[11b_nav_destination] body mismatch: ${JSON.stringify(body)}`);
    assert(!/\bsay\b/i.test(hint), `[11b_nav_destination] voice prompt 'say' was not stripped from hint: ${JSON.stringify(hint)}`);
  }
  const navRepair = pageAt('11c_nav_repair');
  if (navRepair) {
    assert((navRepair.listObjects ?? []).length === 0, '[11c_nav_repair] repair view MUST be 16px-inset text page with inline ▶ cursor, NOT ListContainer!');
    checkBoxMatch('11c_nav_repair', findByName(navRepair, 'text', 'main'), golden.readerPage.main, ['id', 'x', 'y', 'width', 'height']);
    const body = findByName(navRepair, 'text', 'main')?.content ?? '';
    const hint = findByName(navRepair, 'text', 'hint')?.content ?? '';
    assert(body.startsWith('REPAIR DESTINATION\nWhich Corner Bakery?'), `[11c_nav_repair] heading/primary mismatch: ${JSON.stringify(body)}`);
    assert(body.includes('▶ 2301 N Lincoln Ave · 0.8 mi'), `[11c_nav_repair] missing inline ▶ cursor on option 0: ${JSON.stringify(body)}`);
    assert(!/\bsay\b/i.test(hint), `[11c_nav_repair] 'say first' not stripped from hint: ${JSON.stringify(hint)}`);
  }
  const navRepairMoved = pageAt('11c2_nav_repair_cursor_moved');
  if (navRepairMoved) {
    const body = findByName(navRepairMoved, 'text', 'main')?.content ?? '';
    assert(body.includes('▶ W Chicago Ave · 3.0 mi') && !body.includes('▶ 2301 N Lincoln Ave'), `[11c2_nav_repair_cursor_moved] swipeDown did not advance inline ▶ cursor: ${JSON.stringify(body)}`);
  }
  const navMode = pageAt('11d_nav_mode');
  if (navMode) {
    assert((navMode.listObjects ?? []).length === 0, '[11d_nav_mode] mode view MUST be 16px-inset text page with inline ▶ cursor, NOT ListContainer!');
    const body = findByName(navMode, 'text', 'main')?.content ?? '';
    assert(body.startsWith('TRAVEL MODE\nChoose travel mode') && body.includes('▶ Walk · 18 min'), `[11d_nav_mode] body mismatch: ${JSON.stringify(body)}`);
  }
  const navPreview = pageAt('11e_nav_preview');
  if (navPreview) {
    const body = findByName(navPreview, 'text', 'main')?.content ?? '';
    assert(body.startsWith('WALK · ROUTE PREVIEW\nCorner Bakery'), `[11e_nav_preview] body mismatch: ${JSON.stringify(body)}`);
  }
  const navPage = pageAt('11_navigation_active');
  if (navPage) {
    checkBoxMatch('11_navigation_active', findByName(navPage, 'image', 'nav-turn'), golden.navigationActive.turn, ['id', 'x', 'y', 'width', 'height']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'main'), golden.navigationActive.main, ['id', 'x', 'y', 'width', 'height']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'nav-pod'), golden.navigationActive.pod, ['id', 'x', 'y', 'width', 'height', 'borderWidth', 'borderColor', 'borderRadius']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'nav-lbl'), golden.navigationActive.labels, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'nav-val'), golden.navigationActive.values, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'image', 'nav-map'), golden.navigationActive.map, ['id', 'x', 'y', 'width', 'height']);
    checkBoxMatch('11_navigation_active', findByName(navPage, 'text', 'nav-next'), golden.navigationActive.next, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    const navMain = findByName(navPage, 'text', 'main')?.content ?? '';
    const navNext = findByName(navPage, 'text', 'nav-next')?.content ?? '';
    const navVal = findByName(navPage, 'text', 'nav-val')?.content ?? '';
    const navHint = findByName(navPage, 'text', 'hint')?.content ?? '';
    assert(navMain.includes('Turn right') && navMain.includes('W Fullerton Ave') && navNext.includes('Then ← N Halsted St') && !`${navMain}${navNext}`.includes('…'), `[11_navigation_active] direction missing or cut off: ${JSON.stringify([navMain, navNext])}`);
    assert(navVal.includes('3 mph · Walking'), `[11_navigation_active] SPD row missing '· Walking': ${JSON.stringify(navVal)}`);
    const barRow = navVal.split('\n')[3] ?? '';
    assert(barRow.length === 9 && /^[━─]+$/.test(barRow), `[11_navigation_active] expected 9-cell progress bar (width=188), got len=${barRow.length} ${JSON.stringify(barRow)}`);
    assert(navHint === '2x tap: stop' || navHint === '2x tap: menu', `[11_navigation_active] unexpected guidance hint: ${JSON.stringify(navHint)}`);
    const navHintBox = findByName(navPage, 'text', 'hint');
    assert(navHintBox?.xPosition === 12 && navHintBox?.width === 552, `[11_navigation_active] hint must match inset x=12, width=552, got ${navHintBox?.xPosition}/${navHintBox?.width}`);
  }
  const navOff = pageAt('11g_nav_off_route');
  if (navOff) {
    const body = findByName(navOff, 'text', 'main')?.content ?? '';
    assert(body.startsWith('OFF ROUTE\nOff route\nStop when safe') && body.includes('Cycling · '), `[11g_nav_off_route] missing OFF ROUTE heading/facts: ${JSON.stringify(body)}`);
  }
  const navArr = pageAt('11h_nav_arrived');
  if (navArr) {
    const body = findByName(navArr, 'text', 'main')?.content ?? '';
    const hint = findByName(navArr, 'text', 'hint')?.content ?? '';
    assert(body.startsWith('ARRIVED\nYou have arrived'), `[11h_nav_arrived] body mismatch: ${JSON.stringify(body)}`);
    assert(hint === 'tap: finish', `[11h_nav_arrived] hint expected 'tap: finish', got ${JSON.stringify(hint)}`);
  }
  const uplinks = trace.uplinks ?? [];
  assert(
    uplinks.some((u) => u.kind === 'navigation.view.ack' && u.payload?.outcome === 'bridge_acknowledged'),
    '[navigation.view.ack] MUST send outcome="bridge_acknowledged" (real Navigation.swift schema)!',
  );
  assert(
    uplinks.some((u) => u.kind === 'navigation.state' && u.payload?.state === 'guidance' && u.payload?.stepId === 'step-1' && u.payload?.maneuverDistanceM !== undefined),
    '[navigation.state] MUST send real Navigation.swift schema (state="guidance", stepId, maneuverDistanceM)!',
  );
  assert(
    uplinks.some((u) => u.kind === 'navigation.action' && u.payload?.action === 'finish'),
    '[11h_nav_arrived] tap on arrived view MUST emit navigation.action "finish"!',
  );

  // 3h2. Assistant Overlay, Messages/Mail ScrollBox & No Duplicate contextLabel, Mail Setup, News Article ScrollBox
  const ovAns = pageAt('17b_assistant_overlay_answer');
  if (ovAns) {
    const main = findByName(ovAns, 'text', 'main');
    const hint = findByName(ovAns, 'text', 'hint');
    assert(main?.xPosition === 0 && main?.width === 576, `[17b_assistant_overlay_answer] answer overlay must be inset:false (x=0,w=576)`);
    assert((hint?.content ?? '').trim() === 'tap: dismiss', `[17b_assistant_overlay_answer] expected 'tap: dismiss', got ${JSON.stringify(hint?.content)}`);
  }
  const sendNewStage1 = pageAt('18a2_messages_send_new_stage1');
  if (sendNewStage1) {
    const joat = findByName(sendNewStage1, 'text', 'joat-turns');
    const wearer = findByName(sendNewStage1, 'text', 'wearer-turns');
    const gen = findByName(sendNewStage1, 'text', 'generation');
    const underList = findByName(sendNewStage1, 'list', 'list');
    assert((joat?.content ?? '').includes('Who should I text?'), `[18a2_messages_send_new_stage1] missing recipient question, got ${JSON.stringify(joat?.content)}`);
    assert((wearer?.content ?? '').includes('■ □'), `[18a2_messages_send_new_stage1] listening glyph '■ □' missing`);
    assert(gen?.content?.trim() === golden.assistantConversation.stage1Footer, `[18a2_messages_send_new_stage1] unexpected footer ${JSON.stringify(gen?.content)}`);
    if (underList) {
      const cap = Math.floor(((underList.height ?? 0) - 2 * (underList.paddingLength ?? 0)) / 40);
      const count = (underList.itemContainer?.itemNames ?? []).length;
      assert(count <= cap, `[18a2_messages_send_new_stage1] cutListAbove left ${count} rows in ${underList.height}px (cap=${cap}) — would vertically slice row ${cap}!`);
    }
  }
  const sendNewBody = pageAt('18a4_messages_send_new_body_stage1');
  if (sendNewBody) {
    const joat = findByName(sendNewBody, 'text', 'joat-turns');
    assert((joat?.content ?? '').includes('What should I say to +15550104242?'), `[18a4_messages_send_new_body_stage1] missing body question, got ${JSON.stringify(joat?.content)}`);
  }
  const sendNewReceipt = pageAt('18a5_messages_send_new_sent_receipt');
  if (sendNewReceipt) {
    const main = findByName(sendNewReceipt, 'text', 'main');
    const hint = findByName(sendNewReceipt, 'text', 'hint');
    assert((main?.content ?? '').includes('Sent to +15550104242'), `[18a5_messages_send_new_sent_receipt] Send New receipt was wiped or missing! got ${JSON.stringify(main?.content)}`);
    assert((hint?.content ?? '').trim() === 'tap: dismiss', `[18a5_messages_send_new_sent_receipt] expected 'tap: dismiss', got ${JSON.stringify(hint?.content)}`);
  }
  const msgRestored = pageAt('21_messages_restored_after_confirm');
  if (msgRestored) {
    const main = findByName(msgRestored, 'text', 'main');
    const hint = findByName(msgRestored, 'text', 'hint');
    const body = main?.content ?? '';
    assert(body.includes('Alex Rivera') && body.includes('You: Running 5 minutes late, see you soon.'), `[21_messages_restored_after_confirm] expected restored Alex Rivera thread with newly sent reply, got ${JSON.stringify(body)}`);
    assert((hint?.content ?? '').includes('tap: reply') && (hint?.content ?? '').includes('2x tap: back'), `[21_messages_restored_after_confirm] expected conversation hint, got ${JSON.stringify(hint?.content)}`);
    assert(!cpMap.get('21_messages_restored_after_confirm')?.state?.hasActiveAssistantOverlay, `[21_messages_restored_after_confirm] unexpected error/receipt overlay covering restored conversation`);
  }
  const msgConv = pageAt('18b_messages_reader');
  if (msgConv) {
    const main = findByName(msgConv, 'text', 'main');
    const hint = findByName(msgConv, 'text', 'hint');
    assert(main?.xPosition === 12 && main?.width === 552 && main?.height === 197, `[18b_messages_reader] MESSAGES · CONVERSATION must be 7-line ScrollBox (12,35,552x197), got (${main?.xPosition},${main?.yPosition},${main?.width}x${main?.height})`);
    const nonEmptyLines = (main?.content ?? '').split('\n').map((l) => l.trim()).filter(Boolean);
    assert(nonEmptyLines[0] === 'Alex Rivera' && nonEmptyLines[1] !== 'Alex Rivera', `[18b_messages_reader] contextLabel duplicated at top of conversation: ${JSON.stringify(nonEmptyLines.slice(0, 3))}`);
    assert((hint?.content ?? '').includes('swipe: scroll') && (hint?.content ?? '').includes('2x tap: back'), `[18b_messages_reader] unexpected ScrollBox hint: ${JSON.stringify(hint?.content)}`);
  }
  const mailSetup = pageAt('18c_mail_setup');
  if (mailSetup) {
    assert((mailSetup.listObjects ?? []).length === 0, '[18c_mail_setup] MAIL · SETUP must render as 16px-inset text page, NOT ListContainer!');
    checkBoxMatch('18c_mail_setup', findByName(mailSetup, 'text', 'main'), golden.readerPage.main, ['id', 'x', 'y', 'width', 'height']);
  }
  const newsArt = pageAt('21b_news_article');
  if (newsArt) {
    const main = findByName(newsArt, 'text', 'main');
    const hint = findByName(newsArt, 'text', 'hint');
    assert(main?.xPosition === 12 && main?.width === 552 && main?.height === 197, `[21b_news_article] NEWS · ARTICLE must be 7-line ScrollBox (12,35,552x197)`);
    assert((hint?.content ?? '') === 'swipe: scroll · 2x tap: back', `[21b_news_article] unexpected ScrollBox hint: ${JSON.stringify(hint?.content)}`);
  }

  // 3i. Confirmation Generic Gate + Terminal Input Gate
  const confPage = pageAt('26_confirmation_generic');
  if (confPage) {
    checkBoxMatch('26_confirmation_generic', findByName(confPage, 'text', 'main'), golden.confirmationPage.main, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'textColor']);
    checkBoxMatch('26_confirmation_generic', findByName(confPage, 'text', 'context'), golden.confirmationPage.context, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'textColor']);
    checkBoxMatch('26_confirmation_generic', findByName(confPage, 'text', 'tray'), golden.confirmationPage.tray, ['id', 'x', 'y', 'width', 'height', 'paddingLength']);
    checkBoxMatch('26_confirmation_generic', findByName(confPage, 'text', 'hint'), golden.confirmationPage.hint, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'textColor']);
    const ctx = findByName(confPage, 'text', 'context')?.content ?? '';
    assert(ctx === 'TAP · confirm   SWIPE · cancel', `[26_confirmation_generic] expected 'TAP · confirm   SWIPE · cancel', got ${JSON.stringify(ctx)}`);
  }
  const confTerm = pageAt('26b_confirmation_terminal_input');
  if (confTerm) {
    const main = findByName(confTerm, 'text', 'main')?.content ?? '';
    const ctx = findByName(confTerm, 'text', 'context')?.content ?? '';
    assert(main.startsWith('CHECK WHAT WAS HEARD'), `[26b_confirmation_terminal_input] expected 'CHECK WHAT WAS HEARD', got ${JSON.stringify(main)}`);
    assert(ctx === 'TAP · send   SWIPE · say it again', `[26b_confirmation_terminal_input] expected 'TAP · send   SWIPE · say it again', got ${JSON.stringify(ctx)}`);
  }

  // 3j. Agent Terminal: ALL 3 LEVELS (Fleet Picker + Session Picker + Compact/Working/Approval/InlinePrompt!)
  for (const tpName of ['27a_terminal_fleet_picker', '27b_terminal_session_picker']) {
    const p = pageAt(tpName);
    if (!p) continue;
    checkBoxMatch(tpName, findByName(p, 'text', 'tp-frame'), golden.terminalPicker.frame, ['id', 'x', 'y', 'width', 'height', 'borderWidth', 'borderColor', 'borderRadius']);
    checkBoxMatch(tpName, findByName(p, 'text', 'tp-dim'), golden.terminalPicker.dim, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    checkBoxMatch(tpName, findByName(p, 'text', 'tp-bright'), golden.terminalPicker.bright, ['id', 'x', 'y', 'width', 'height', 'textColor']);
    checkBoxMatch(tpName, findByName(p, 'list', 'list'), golden.terminalPicker.list, ['x', 'y', 'width', 'height']);
  }
  const termTiers = [
    { cp: '27c_terminal_compact_ready', podH: 31, podBw: 1, podBc: 5, cardY: 95, bodyH: 135, expectRoster: '● CLAUDE ○ Codex', expectPodDim: '● READY' },
    { cp: '27_terminal_working', podH: 58, podBw: 1, podBc: 12, cardY: 122, bodyH: 108, expectRoster: '● CLAUDE ○ Codex', expectPodBright: 'WORKING ·' },
    { cp: '28_terminal_approval', podH: 87, podBw: 2, podBc: 15, cardY: 150, bodyH: 81, expectRoster: '● CLAUDE ○ Codex', expectPodBright: '◆ APPROVE TOOL' },
    { cp: '28b_terminal_inline_prompt', podH: 85, podBw: 1, podBc: 12, cardY: 150, bodyH: 81, expectRoster: '● CLAUDE ○ Codex', expectPodBright: '● LISTENING' },
  ];
  for (const t of termTiers) {
    const p = pageAt(t.cp);
    if (!p) continue;
    checkBoxMatch(t.cp, findByName(p, 'text', 'terminal-roster'), golden.agentTerminal.roster, ['id', 'x', 'y', 'width', 'height', 'paddingLength', 'borderWidth', 'borderColor']);
    checkBoxMatch(t.cp, findByName(p, 'text', 'terminal-pod-dm'), { ...golden.agentTerminal.podDim, height: t.podH, borderWidth: t.podBw, borderColor: t.podBc }, ['id', 'x', 'y', 'width', 'height', 'borderWidth', 'borderColor', 'paddingLength', 'borderRadius']);
    checkBoxMatch(t.cp, findByName(p, 'text', 'terminal-card'), { ...golden.agentTerminal.card, y: t.cardY }, ['id', 'x', 'y', 'width', 'borderWidth', 'borderColor']);
    checkBoxMatch(t.cp, findByName(p, 'text', 'terminal-dim'), { ...golden.agentTerminal.dim, height: t.bodyH }, ['id', 'x', 'width', 'height', 'textColor']);
    checkBoxMatch(t.cp, findByName(p, 'text', 'terminal-bright'), { ...golden.agentTerminal.bright, height: t.bodyH }, ['id', 'x', 'width', 'height', 'textColor']);
    checkBoxMatch(t.cp, findByName(p, 'text', 'terminal-foot'), golden.agentTerminal.foot, ['id', 'x', 'y', 'width', 'height', 'paddingLength']);
    const roster = findByName(p, 'text', 'terminal-roster')?.content ?? '';
    const podDim = findByName(p, 'text', 'terminal-pod-dm')?.content ?? '';
    const podBr = findByName(p, 'text', 'terminal-pod-br')?.content ?? '';
    assert(roster.includes(t.expectRoster) && roster.includes('[joatGlass]'), `[${t.cp}] roster mismatch: ${JSON.stringify(roster)}`);
    if (t.expectPodDim) assert(podDim.includes(t.expectPodDim), `[${t.cp}] podDim missing '${t.expectPodDim}': ${JSON.stringify(podDim)}`);
    if (t.expectPodBright) assert(podBr.includes(t.expectPodBright), `[${t.cp}] podBright missing '${t.expectPodBright}': ${JSON.stringify(podBr)}`);
  }
  assert(
    uplinks.some((u) => u.kind === 'input' && u.payload?.event?.selectedName === 'terminal-sessions') &&
    uplinks.some((u) => u.kind === 'input' && u.payload?.event?.selectedName === 'terminal-agents') &&
    uplinks.some((u) => u.kind === 'input' && u.payload?.event?.selectedName === 'terminal-home'),
    '[Agent Terminal Back] 3x doubleClick must emit terminal-sessions -> terminal-agents -> terminal-home!',
  );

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

  // 3l. Contextual Menu Wire & Surface Parity Checks (guards against item-0 drop & missing Messages/QuickNotes actions)
  for (const cp of cpMap.values()) {
    const items = cp.page?.menu?.items ?? [];
    if (items.length === 0) continue;
    assert(items.length <= 10, `[${cp.name}] menu has ${items.length} items (>10 firmware cap)`);
    const ids = new Set(items.map((it) => it.itemId));
    assert(ids.size === items.length, `[${cp.name}] duplicate menu itemId values`);
    const anyPos = items.some((it) => it.position !== undefined);
    assert(!anyPos, `[${cp.name}] menu items MUST omit 'position' so G2 firmware never drops item 0 ("Messages"/"Add to note"/"Undo last input")`);
  }
  const menuNamesAt = (name) => (pageAt(name)?.menu?.items ?? []).map((it) => it.itemName);
  for (const generalCp of ['01_home_notifications', '18a_messages_list', '21c_quicknotes_list', '21d_quicknotes_prep_picker', '22c_quicknotes_finish']) {
    const names = menuNamesAt(generalCp);
    assert(names[0] === 'Messages', `[${generalCp}] menu MUST put 'Messages' at index 0 (got ${JSON.stringify(names)})`);
  }
  {
    const savedNames = menuNamesAt('21e_quicknotes_saved_note');
    assert(
      savedNames[0] === 'Add to note' && savedNames[1] === 'Create reminders'
      && savedNames.includes('Messages') && !savedNames.includes('QuickNotes'),
      `[21e_quicknotes_saved_note] menu mismatch: ${JSON.stringify(savedNames)}`,
    );
    const liveNames = menuNamesAt('22a_quicknotes_live');
    assert(
      liveNames[0] === 'Undo last input' && liveNames[1] === 'AI cues' && liveNames[2] === 'Prep notes'
      && liveNames.includes('Messages') && !liveNames.includes('QuickNotes'),
      `[22a_quicknotes_live] menu mismatch: ${JSON.stringify(liveNames)}`,
    );
    const tkNames = menuNamesAt('23_timekeeping_pomodoro');
    assert(
      tkNames[0] === 'Pomodoro' && tkNames[1] === 'Timer' && tkNames[2] === 'Stopwatch'
      && tkNames.filter((n) => n === 'Pomodoro').length === 1 && tkNames.includes('Messages'),
      `[23_timekeeping_pomodoro] menu mismatch: ${JSON.stringify(tkNames)}`,
    );
    const navNames = menuNamesAt('11_navigation_active');
    assert(
      navNames[0] === 'Stop navigation' && navNames.includes('Messages') && !navNames.includes('Navigation'),
      `[11_navigation_active] menu mismatch: ${JSON.stringify(navNames)}`,
    );
    const termNames = menuNamesAt('27_terminal_working');
    assert(
      termNames[0] === 'Switch: Codex' && termNames[1] === 'Switch: Antigravity' && termNames[2] === '+ New session'
      && termNames.includes('Messages') && !termNames.includes('Agent Terminal'),
      `[27_terminal_working] menu mismatch: ${JSON.stringify(termNames)}`,
    );
  }

  return { failures, warnings, counts, golden };
}

function sdkPageToWirePage(sdkPage) {
  return {
    textObjects: (sdkPage.textObject ?? []).map((t) => ({
      containerId: t.containerID,
      containerName: t.containerName,
      xPosition: t.xPosition,
      yPosition: t.yPosition,
      width: t.width,
      height: t.height,
      borderWidth: t.borderWidth ?? 0,
      borderColor: t.borderColor ?? 0,
      borderRadius: t.borderRadius ?? 0,
      paddingLength: t.paddingLength ?? 0,
      content: t.content ?? '',
      isEventCapture: t.isEventCapture === 1,
      ...(t.textColor !== undefined ? { textColor: t.textColor } : {}),
      ...(t.zOrderIndex !== undefined ? { zOrderIndex: t.zOrderIndex } : {}),
    })),
    listObjects: (sdkPage.listObject ?? []).map((l) => ({
      containerId: l.containerID,
      containerName: l.containerName,
      xPosition: l.xPosition,
      yPosition: l.yPosition,
      width: l.width,
      height: l.height,
      borderWidth: l.borderWidth ?? 0,
      borderColor: l.borderColor ?? 0,
      borderRadius: l.borderRadius ?? 0,
      paddingLength: l.paddingLength ?? 0,
      isEventCapture: l.isEventCapture === 1,
      ...(l.zOrderIndex !== undefined ? { zOrderIndex: l.zOrderIndex } : {}),
      itemContainer: {
        itemNames: l.itemContainer?.itemName ?? [],
        itemWidth: l.itemContainer?.itemWidth ?? 0,
        isItemSelectBorderEnabled: l.itemContainer?.isItemSelectBorderEn === 1,
      },
    })),
    imageObjects: (sdkPage.imageObject ?? []).map((i) => ({
      containerId: i.containerID,
      containerName: i.containerName,
      xPosition: i.xPosition,
      yPosition: i.yPosition,
      width: i.width,
      height: i.height,
      ...(i.zOrderIndex !== undefined ? { zOrderIndex: i.zOrderIndex } : {}),
    })),
  };
}

/**
 * Generates legacy `apps/hub-plugin` layout reference pages keyed by checkpoint name
 * so `verify_enterprise_golden_and_sim.py` renders side-by-side optical PNG comparisons
 * (LEFT = apps/hub-plugin | RIGHT = EnterpriseGlassesLink) in real `evenhub-simulator`.
 */
async function buildHubPluginReferencePages(hub, trace) {
  const builder = new hub.HudPageBuilderMod.HudPageBuilder(true);
  const nowMs = trace.timekeepingNowMs ?? Date.now();
  const cpMap = new Map((trace.checkpoints ?? []).map((c) => [c.name, c.page]));

  // Use apps/hub-plugin's REAL `HeaderImage.withImageHeader` (unique zOrderIndex guaranteed!),
  // then populate matching raster slots and add the native live fields below.
  function finalizeHubPage(sdkPage, cpName) {
    const ent = cpMap.get(cpName);
    const hasHdr = (ent?.imageObjects ?? []).some((im) => im.containerName === 'hdr-left');
    const finalSdkPage = hasHdr ? hub.HeaderImage.withImageHeader(sdkPage) : sdkPage;
    const wirePage = sdkPageToWirePage(finalSdkPage);
    if (!ent) return wirePage;
    const entByName = new Map((ent.imageObjects ?? []).map((im) => [im.containerName, im]));
    for (const im of wirePage.imageObjects) {
      const src = entByName.get(im.containerName);
      if (src?.bmp4Base64) {
        im.bmp4Base64 = src.bmp4Base64;
        if (typeof src.xPosition === 'number') im.xPosition = src.xPosition;
        if (typeof src.yPosition === 'number') im.yPosition = src.yPosition;
        if (typeof src.width === 'number') im.width = src.width;
        if (typeof src.height === 'number') im.height = src.height;
      }
    }
    // The legacy layout fixture has no firmware clock or activity fields.
    // Reconstruct their expected geometry independently, using only the
    // dynamic strings from the native page. Keep the full pixel comparison.
    const texts = ent.textObjects ?? [];
    if (texts.some(t => t.containerName === 'hdr-clock')) {
      const all = [...wirePage.textObjects, ...wirePage.listObjects, ...wirePage.imageObjects];
      let z = Math.max(0, ...all.map(c => c.zOrderIndex ?? 0));
      for (const [id, name, x, width] of [[91, 'hdr-clock', 24, 64], [92, 'hdr-activity', 296, 180]]) {
        const field = texts.find(t => t.containerName === name);
        if (!field || field.containerId !== id || field.isEventCapture ||
            field.xPosition !== x || field.yPosition !== 0 || field.width !== width || field.height !== 27) {
          throw new Error(`Invalid live header geometry on ${cpName} for ${name}`);
        }
        wirePage.textObjects.push({
          containerId: id, containerName: name, content: field.content,
          xPosition: x, yPosition: 0, width, height: 27, textColor: 3,
          isEventCapture: false, paddingLength: 0, zOrderIndex: ++z,
        });
      }
    }
    return wirePage;
  }

  const out = {};

  // 1. Navigation Pre-route & Active views (directly from `NavigationHud.navigationNativeBody` + `NavigationCard.withNavigationSchematic`!)
  const navSpecs = [
    ['11b_nav_destination', { view: 'destination', primary: 'Corner Bakery', secondary: '2301 N Lincoln Ave, Chicago', hint: 'tap / say confirm · swipe: retry', interaction: 'stationary', options: [], selectedIndex: 0 }],
    ['11c_nav_repair', { view: 'repair', primary: 'Which Corner Bakery?', secondary: 'We heard “Corner Bakery.”', hint: 'swipe: choose · tap: confirm · say first', interaction: 'stationary', options: ['2301 N Lincoln Ave · 0.8 mi', 'W Chicago Ave · 3.0 mi', 'None of these · retry'], selectedIndex: 0 }],
    ['11d_nav_mode', { view: 'mode', primary: 'Choose travel mode', secondary: 'Corner Bakery · 0.8 mi', hint: 'swipe: choose · tap: continue', interaction: 'stationary', options: ['Walk · 18 min', 'Cycle · 7 min', 'Drive · 4 min'], selectedIndex: 0 }],
    ['11e_nav_preview', { view: 'preview', primary: 'Corner Bakery', secondary: '0.8 mi · 18 min · via Lincoln Ave', hint: 'tap: start · up: mode · down: place', interaction: 'stationary', options: [], selectedIndex: 0, mode: 'walking' }],
    ['11g_nav_off_route', { view: 'off_route', primary: 'Off route', secondary: 'Stop when safe', hint: 'Checking a new route…', interaction: 'none', options: [], selectedIndex: 0, mode: 'cycling', remainingDistanceM: 1180, etaMinutes: 9 }],
    ['11h_nav_arrived', { view: 'arrived', primary: 'You have arrived', secondary: 'Corner Bakery · on your right', hint: 'tap: finish', interaction: 'stationary', options: [], selectedIndex: 0, mode: 'walking' }],
  ];
  for (const [cpName, model] of navSpecs) {
    const native = hub.NavigationHud.navigationNativeBody(model, { schematic: false, nowMs });
    const layout = builder.textPageLayout(native.body, { status: 'NAVIGATION', hint: native.hint }, { inset: true });
    out[cpName] = finalizeHubPage(layout, cpName);
  }

  // Active Navigation driven by REAL `NavigationProgressTracker` on the EXACT same route + fix as `run_enterprise_live_seam.swift`!
  const navRoutePlan = {
    mode: 'walking',
    geometry: [
      { latitude: 41.92350, longitude: -87.64620 },
      { latitude: 41.92420, longitude: -87.64620 },
      { latitude: 41.92490, longitude: -87.64620 },
      { latitude: 41.92541, longitude: -87.64620 },
      { latitude: 41.92541, longitude: -87.64473 },
      { latitude: 41.92541, longitude: -87.64331 },
      { latitude: 41.92610, longitude: -87.64331 },
    ],
    steps: [
      { id: 'step-1', maneuver: 'turn_right', instruction: 'Turn right onto W Fullerton Ave', distanceAlongRouteM: 212.0 },
      { id: 'step-2', maneuver: 'turn_left', instruction: 'Turn left onto N Halsted St', distanceAlongRouteM: 450.0 },
      { id: 'step-3', maneuver: 'arrive', instruction: 'Arrive at Corner Bakery', distanceAlongRouteM: 530.0 },
    ],
    policy: {
      maxAccuracyM: 45.0, staleAfterMs: 15_000.0, corridorRadiusM: 25.0,
      ambiguityMarginM: 8.0, ambiguityProgressDeltaM: 40.0, searchBackM: 80.0,
      searchForwardM: 250.0, minCourseDisplacementM: 4.0, wrongWayAngleDeg: 120.0,
      wrongWayMinBacktrackM: 25.0, wrongWaySamples: 3, offRouteSamples: 3,
      arrivalRadiusM: 25.0, arrivalSamples: 2, uTurnSuppressionM: 30.0,
    },
  };
  const tracker = new hub.NavigationProgress.NavigationProgressTracker(navRoutePlan);
  const trackedState = tracker.accept({ latitude: 41.92490, longitude: -87.64620, accuracy: 8.0, heading: 0.0, speed: 1.34, timestamp: nowMs }, nowMs);
  const totalNavM = Math.max(1, (trackedState.progressM ?? 0) + (trackedState.remainingDistanceM ?? 375));
  const navActiveModel = {
    view: 'guidance',
    primary: 'Turn right',
    secondary: trackedState.instruction ?? 'Turn right onto W Fullerton Ave',
    hint: 'Then ← N Halsted St · 780 ft · double-left stops',
    interaction: 'none',
    options: [],
    selectedIndex: 0,
    mode: 'walking',
    maneuver: trackedState.maneuver ?? 'turn_right',
    maneuverDistanceM: trackedState.maneuverDistanceM ?? 56,
    remainingDistanceM: trackedState.remainingDistanceM ?? 374,
    etaMinutes: Math.max(1, Math.round(13.0 * (trackedState.remainingDistanceM ?? 374) / totalNavM)),
    progress: (trackedState.progressM ?? 0) / totalNavM,
    speedMps: 1.34,
    map: { geometry: navRoutePlan.geometry },
  };
  const navActiveNative = hub.NavigationHud.navigationNativeBody(navActiveModel, { schematic: true, nowMs });
  const navBaseLayout = builder.textPageLayout(navActiveNative.body, { status: 'NAVIGATION', hint: navActiveNative.hint }, { inset: true });
  const navActiveLayout = hub.NavigationCard.withNavigationSchematic(navBaseLayout, {
    podLabels: navActiveNative.podLabels,
    podValues: navActiveNative.podValues,
  });
  out['11_navigation_active'] = finalizeHubPage(navActiveLayout, '11_navigation_active');

  // 2. Agent Terminal Fleet Picker + Session Picker (directly from `TerminalPickerCard.ts`!)
  const fleetCard = hub.TerminalPickerCard.composeTerminalPickerCard('AGENT TERMINAL', ['● Claude · Ready', '○ Codex · Ready', '○ Antigravity · Ready']);
  const fleetBase = builder.listLayout(['● Claude · Ready', '○ Codex · Ready', '○ Antigravity · Ready'], { title: 'AGENT TERMINAL', hint: 'tap: sessions · left x2: home' });
  out['27a_terminal_fleet_picker'] = finalizeHubPage(hub.TerminalPickerCard.withTerminalPickerCard(fleetBase, fleetCard), '27a_terminal_fleet_picker');

  const sessCard = hub.TerminalPickerCard.composeTerminalPickerCard('AGENT TERMINAL · CLAUDE', ['+ New session', 'Active · joatGlass parity audit', 'Yesterday · BLE scheduler fix']);
  const sessBase = builder.listLayout(['+ New session', 'Active · joatGlass parity audit', 'Yesterday · BLE scheduler fix'], { title: 'AGENT TERMINAL · CLAUDE', hint: 'tap: open · left x2: agents' });
  out['27b_terminal_session_picker'] = finalizeHubPage(hub.TerminalPickerCard.withTerminalPickerCard(sessBase, sessCard), '27b_terminal_session_picker');

  // 3. Agent Terminal Level 3 — driven directly by REAL `hub.NativeTerminalSurface.NativeTerminalSurface`!
  async function renderRealTerminalSurface(model, inlinePrompt = null) {
    let lastPage = null;
    const fakeClient = {
      require: () => ({
        textContainerUpgrade: async (u) => {
          if (lastPage?.textObject) {
            const match = lastPage.textObject.find((t) => t.containerID === u.containerID);
            if (match) match.content = u.content;
          }
          return true;
        },
      }),
    };
    const surf = new hub.NativeTerminalSurface.NativeTerminalSurface(
      fakeClient,
      (page) => builder.nativeTerminalLayout(page),
      async (page) => { lastPage = page; return true; },
      { imageHeader: () => true },
    );
    await surf.present(model);
    if (inlinePrompt) {
      await surf.showPrompt(inlinePrompt.id, inlinePrompt.question);
      if (inlinePrompt.partial) await surf.showPromptPartial(inlinePrompt.id, inlinePrompt.partial);
    }
    return lastPage;
  }

  out['27c_terminal_compact_ready'] = finalizeHubPage(await renderRealTerminalSurface({
    conversationId: 'conv-claude-1',
    focus: 'Claude',
    workspace: '/Users/joatakinwale/Developer/joatGlass',
    state: 'ready',
    activity: 'Ready',
    approvals: 0,
    toolCount: 2,
    supportsSessionMenu: true,
    lanes: ['Claude: ready', 'Codex: ready', 'Antigravity: ready'],
    lanesDetail: [
      { key: 'claude', label: 'Claude', state: 'ready', approvals: 0 },
      { key: 'codex', label: 'Codex', state: 'ready', approvals: 0 },
      { key: 'antigravity', label: 'Antigravity', state: 'ready', approvals: 0 },
    ],
    messages: [
      { id: 'm1', role: 'user', text: 'Audit EnterpriseGlassesLink against hub-plugin' },
      { id: 'm2', role: 'assistant', text: '⏺ Read(NavigationHud.ts)\nFound the latitude/longitude schema mismatch and restored full parity.' },
    ],
  }), '27c_terminal_compact_ready');

  out['27_terminal_working'] = finalizeHubPage(await renderRealTerminalSurface({
    conversationId: 'conv-claude-1',
    focus: 'Claude',
    workspace: '/Users/joatakinwale/Developer/joatGlass',
    state: 'running',
    activity: '⏺ Bash(swift test --filter EnterpriseG2HMITests)',
    approvals: 0,
    toolCount: 3,
    supportsSessionMenu: true,
    lanes: ['Claude: running', 'Codex: ready', 'Antigravity: ready'],
    lanesDetail: [
      { key: 'claude', label: 'Claude', state: 'running', approvals: 0 },
      { key: 'codex', label: 'Codex', state: 'ready', approvals: 0 },
      { key: 'antigravity', label: 'Antigravity', state: 'ready', approvals: 0 },
    ],
    messages: [
      { id: 'm1', role: 'user', text: 'Audit EnterpriseGlassesLink layout against hub-plugin golden contracts' },
      { id: 'm2', role: 'assistant', text: '⏺ Bash(node tests/ios/hub_plugin_golden.mjs)\nInspecting GlassHMI.swift, EnterpriseGlassesLink.swift, and G2HudRasterizer.swift for LVGL wrap limits.' },
    ],
  }), '27_terminal_working');

  out['28_terminal_approval'] = finalizeHubPage(await renderRealTerminalSurface({
    conversationId: 'conv-claude-1',
    focus: 'Claude',
    workspace: '/Users/joatakinwale/Developer/joatGlass',
    state: 'ready',
    activity: '[approval] Bash: git push origin main',
    approvals: 1,
    toolCount: 3,
    supportsSessionMenu: true,
    lanes: ['Claude: approval', 'Codex: ready', 'Antigravity: ready'],
    lanesDetail: [
      { key: 'claude', label: 'Claude', state: 'approval', approvals: 1 },
      { key: 'codex', label: 'Codex', state: 'ready', approvals: 0 },
      { key: 'antigravity', label: 'Antigravity', state: 'ready', approvals: 0 },
    ],
    messages: [
      { id: 'm1', role: 'user', text: 'Push verified fixes and build TestFlight release' },
      { id: 'm2', role: 'status', text: '[approval] Bash: git push origin main — say terminal approve' },
      { id: 'm3', role: 'assistant', text: 'Waiting for temple tap to approve execution.' },
    ],
  }), '28_terminal_approval');

  out['28b_terminal_inline_prompt'] = finalizeHubPage(await renderRealTerminalSurface({
    conversationId: 'conv-claude-1',
    focus: 'Claude',
    workspace: '/Users/joatakinwale/Developer/joatGlass',
    state: 'ready',
    activity: 'Ready',
    approvals: 0,
    toolCount: 3,
    supportsSessionMenu: true,
    lanes: ['Claude: ready', 'Codex: ready', 'Antigravity: ready'],
    lanesDetail: [
      { key: 'claude', label: 'Claude', state: 'ready', approvals: 0 },
      { key: 'codex', label: 'Codex', state: 'ready', approvals: 0 },
      { key: 'antigravity', label: 'Antigravity', state: 'ready', approvals: 0 },
    ],
    messages: [
      { id: 'm1', role: 'user', text: 'Push verified fixes' },
      { id: 'm2', role: 'assistant', text: 'All checks passed.' },
    ],
  }, { id: 'p-term-1', question: 'What should Claude do?', partial: 'Run the full TestFlight upload' }), '28b_terminal_inline_prompt');

  // 4. Reminders without card, Reminders Detail, Timekeeping Pomodoro, Messages ScrollBox, Confirmation Generic & Terminal, QuickNotes Live
  const remNoCardLayout = builder.listLayout(
    ['[10:00 AM] Architecture Review with Hardware Team', '[2:30 PM] Review iOS TestFlight crash logs', '[5:30 PM] Pick up prescription at Walgreens'],
    { title: 'REMINDERS · 3 OPEN', hint: 'tap: actions · left x2: home' },
  );
  out['09a_reminders_list_no_card'] = finalizeHubPage(remNoCardLayout, '09a_reminders_list_no_card');

  const remDetailLayout = builder.textPageLayout(
    'Architecture Review with Hardware Team\nDue: Today at 10:00 AM\nList: Engineering\nNotes: Review Even G2 Enterprise BLE packet timing and golden parity suite.',
    { status: 'REMINDERS', hint: 'left x2: back' },
    { inset: true },
  );
  out['09b_reminders_detail'] = finalizeHubPage(remDetailLayout, '09b_reminders_detail');

  const pomoBase = builder.listLayout(['Pause focus', 'Skip break', 'Reset block', 'Switch to Timer', 'Switch to Stopwatch'], { title: 'POMODORO', hint: 'tap: choose · 2x tap: home' });
  const pomoSplit = hub.TimekeepingCard.withTimekeepingCard(pomoBase, {
    mode: 'pomodoro', phase: 'focus', running: true, lengthMs: 25 * 60_000, remainingMs: 18 * 60_000, completed: 1, blocksPerSet: 4, endsAtUnixMs: nowMs + 18 * 60_000,
  }, nowMs);
  out['23_timekeeping_pomodoro'] = finalizeHubPage(pomoSplit, '23_timekeeping_pomodoro');

  const msgBodyLines = hub.FirmwareText.hangingLines(
    'Alex Rivera: Gate changed from B14 to C22. Boarding group 2 starts in 12 minutes.',
    544,
  );
  const msgConvLayout = builder.textPageLayout(
    `Alex Rivera\n\n${msgBodyLines.join('\n')}`,
    { status: 'MESSAGES', hint: 'tap: reply · swipe: scroll · left x2: back' },
    { inset: true, scrollLines: 7 },
  );
  out['18b_messages_reader'] = finalizeHubPage(msgConvLayout, '18b_messages_reader');

  const confGenLayout = builder.confirmationLayout(
    'Delete all 14 archived quick notes from March 2026 permanently? This action cannot be undone from the glasses or the iPhone app, and all linked audio recordings will be removed.',
    'JOAT',
  );
  out['26_confirmation_generic'] = finalizeHubPage(confGenLayout, '26_confirmation_generic');

  const confTermLayout = builder.confirmationLayout(
    'Run swift test on EnterpriseG2HMITests?',
    'JOAT',
    'terminal_input',
  );
  out['26b_confirmation_terminal_input'] = finalizeHubPage(confTermLayout, '26b_confirmation_terminal_input');

  const qnLiveBody = hub.FirmwareText.paginateFromEnd(
    'We should ship the Enterprise SDK verification harness before Friday and make sure every surface matches the golden hub-plugin geometry.',
    544,
    7,
  )[0] ?? ' ';
  const qnLiveLayout = builder.textPageLayout(
    qnLiveBody,
    { status: 'QUICKNOTES', hint: 'tap: record · hold: talk · menu: options' },
    { inset: true },
  );
  out['22a_quicknotes_live'] = finalizeHubPage(qnLiveLayout, '22a_quicknotes_live');

  return out;
}

// CLI entrypoint
const args = process.argv.slice(2);
const verifyIdx = args.indexOf('--verify-trace');
const emitIdx = args.indexOf('--emit-golden');
const emitHubIdx = args.indexOf('--emit-hub-pages');
const reportIdx = args.indexOf('--out-report');

const hub = await loadHubModules();
try {
  const golden = buildGoldenContracts(hub);
  if (emitIdx !== -1 && args[emitIdx + 1]) {
    fs.writeFileSync(args[emitIdx + 1], JSON.stringify(golden, null, 2));
    console.log(`Wrote legacy layout golden contracts to ${args[emitIdx + 1]}`);
  }
  if (verifyIdx !== -1 && args[verifyIdx + 1]) {
    const trace = JSON.parse(fs.readFileSync(args[verifyIdx + 1], 'utf8'));
    if (emitHubIdx !== -1 && args[emitHubIdx + 1]) {
      const hubPages = await buildHubPluginReferencePages(hub, trace);
      fs.writeFileSync(args[emitHubIdx + 1], JSON.stringify(hubPages));
      console.log(`Wrote ${Object.keys(hubPages).length} legacy layout simulator reference pages to ${args[emitHubIdx + 1]}`);
    }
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
