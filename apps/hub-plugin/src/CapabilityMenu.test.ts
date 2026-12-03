import {
  describe, expect, it, vi,
} from 'vitest';
import { OsEventTypeList, type RebuildPageContainer } from '@evenrealities/even_hub_sdk';
import { CapabilityMenu, isActionLifecycleTitle } from './CapabilityMenu';
import { TerminalController } from './TerminalController';
import { Settings } from './Settings';
import { HudPresenter } from './HudPresenter';
import { HudPageBuilder } from './HudPageBuilder';
import type { BridgeClient } from './BridgeClient';
import type { HudVisualFrame } from './HudVisualSurface';
import { readerRows } from './EvenFont';
import type { MacLink } from './MacLink';
import { CAPABILITIES, type ProductivityHudModel } from './types';

/**
 * The wearer's report from hardware: double-tap opened "a menu modal, but
 * not the one we designed", and there was no back gesture. These tests pin
 * the designed control-center: capability rows first, settings one level
 * down, and double-tap ALWAYS means back once anything is open.
 */

type PaintResult = boolean | Promise<boolean>;

function rig(
  listResult: PaintResult | PaintResult[] = true,
  productivityResult: PaintResult | PaintResult[] = true,
  productivityVisible = true,
) {
  const lists: string[][] = [];
  const listOptions: Array<{ title?: string; hint?: string; selectable?: boolean } | undefined> = [];
  const statuses: string[] = [];
  const operations: string[] = [];
  const productivities: ProductivityHudModel[] = [];
  const deferredProductivityVisibleCallbacks: Array<(() => void) | undefined> = [];
  const sent: Array<Record<string, unknown>> = [];
  const surfaceEvents: Array<Record<string, unknown>> = [];
  let defaults = 0;
  let listCall = 0;
  let visibleSelection = 0;
  let productivityCall = 0;
  type PageOptions = {
    title?: string; hint?: string; selectable?: boolean;
    nativeFirmwareList?: boolean; nativeTextPage?: boolean; initialSelectedIndex?: number;
  };
  const hud = {
    showList: vi.fn(async (items: string[], options?: PageOptions) => {
      operations.push('list');
      // HudPresenter.initialListSelection: a raster list opens on the
      // requested row; a firmware list always starts on row one (the
      // firmware has no cursor-setting API).
      visibleSelection = options?.nativeFirmwareList ? 0 : (options?.initialSelectedIndex ?? 0);
      lists.push(items);
      listOptions.push(options);
      const result = Array.isArray(listResult)
        ? (listResult[listCall] ?? true)
        : listResult;
      listCall += 1;
      return result;
    }),
    setStatus: vi.fn(async (t: string) => {
      operations.push('status');
      statuses.push(t);
      return true;
    }),
    showProductivity: vi.fn(async (
      productivity: ProductivityHudModel,
      _status?: string,
      onDeferredProductivityVisible?: () => void,
    ) => {
      operations.push('productivity');
      productivities.push(productivity);
      deferredProductivityVisibleCallbacks.push(onDeferredProductivityVisible);
      const result = Array.isArray(productivityResult)
        ? (productivityResult[productivityCall] ?? true)
        : productivityResult;
      productivityCall += 1;
      return result;
    }),
    isProductivityVisible: vi.fn(() => productivityVisible),
    showDefault: vi.fn(async () => { defaults += 1; return true; }),
  } as unknown as HudPresenter;
  const link = { send: (m: Record<string, unknown>) => {
    const event = m.event as { containerName?: string; selectedName?: string } | undefined;
    if (event?.containerName === 'capability-lifecycle' && event.selectedName?.startsWith('surface-')) {
      operations.push(event.selectedName);
      surfaceEvents.push(m);
    } else sent.push(m);
  } } as unknown as MacLink;
  const menu = new CapabilityMenu(hud, new Settings(), link);
  return {
    menu, hud, lists, listOptions, operations, productivities,
    deferredProductivityVisibleCallbacks, statuses, sent, surfaceEvents,
    defaultsCount: () => defaults,
    visibleSelection: () => visibleSelection,
  };
}

const click = (index: number) =>
  ({ eventType: OsEventTypeList.CLICK_EVENT, currentSelectItemIndex: index }) as never;
const clickRow0 = () => ({ eventType: undefined, currentSelectItemIndex: undefined }) as never;
const scroll = (eventType: number, index?: number) =>
  ({ eventType, currentSelectItemIndex: index }) as never;

function latestRequestId(sent: Array<Record<string, unknown>>): string {
  const request = [...sent].reverse().find((message) => {
    const event = message.event as { containerName?: string } | undefined;
    return message.kind === 'input' && event?.containerName === 'capmenu';
  });
  return ((request?.event as { requestId?: string } | undefined)?.requestId) ?? '';
}

const rows = (count: number) => Array.from({ length: count }, (_, index) => `Row ${index + 1}`);

describe('Terminal surface ownership & 3-level Agent Terminal navigation', () => {
  it('retires active TerminalController focus before Settings finishes painting', async () => {
    let finish!: (value: boolean) => void;
    const { menu, surfaceEvents, operations } = rig(new Promise<boolean>((resolve) => { finish = resolve; }));
    const controller = new TerminalController({ sendTerminal: () => true });
    controller.present({ state: 'running', focus: 'Claude · running', lanes: ['Claude · running'], activity: 'Working' });
    menu.onSurfaceDeparture = () => controller.clear();
    const opening = menu.openSettings();
    expect(controller.isActive()).toBe(false);
    expect(operations.slice(0, 2)).toEqual(['surface-settings', 'list']);
    expect(surfaceEvents).toEqual([{ kind: 'input', event: {
      containerName: 'capability-lifecycle', selectedName: 'surface-settings',
    } }]);
    finish(true);
    await opening;
  });

  it('publishes contextual menu open/close lifecycle events cleanly', async () => {
    const { menu, surfaceEvents } = rig();
    menu.setContextualMenuOpen(true);
    menu.setContextualMenuOpen(false);
    menu.setContextualMenuOpen(true);
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Messages'));
    menu.setContextualMenuOpen(false);
    expect(surfaceEvents.map((message) => (message.event as { selectedName: string }).selectedName)).toEqual([
      'surface-context-menu-open', 'surface-context-menu-closed',
      'surface-context-menu-open', 'surface-feature', 'surface-context-menu-closed',
    ]);
  });

  it('walks 3-level Agent Terminal navigation cleanly: Agent Picker -> Session Picker -> Live Session -> Session Picker -> Agent Picker -> Home', async () => {
    const { menu, hud, lists, listOptions, sent, defaultsCount } = rig();
    const controller = new TerminalController({ sendTerminal: () => true });
    menu.onSurfaceDeparture = () => controller.clear();
    const homeEvents: number[] = [];
    menu.onHome = () => homeEvents.push(1);
    hud.showTerminal = vi.fn(async () => true);

    // Level 1: Open Agent Terminal from firmware contextual menu -> Agent Picker
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Agent Terminal'));
    const requestId = latestRequestId(sent);
    expect(requestId).toMatch(/^hud-request-/);

    const agentRows = ['Claude · 2 sessions', 'Codex · idle', 'Antigravity · idle'];
    expect(await menu.presentList(
      'AGENT TERMINAL', agentRows, requestId, true, 'tap: open · 2x: close',
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({
      title: 'AGENT TERMINAL', selectable: true, nativeFirmwareList: true,
    });

    // Tap Claude -> Mac presents Level 2: Session Picker (`AGENT TERMINAL · CLAUDE`)
    expect(menu.handleList(click(0))).toBe(true);
    expect(sent[sent.length - 1]?.event).toMatchObject({
      containerName: 'capdata', selectedName: 'AGENT TERMINAL', selectedIndex: 0, requestId,
    });

    const sessionRows = ['+ New session', 'Auth refactor · settled', 'Fix flaky test · ready'];
    expect(await menu.presentList(
      'AGENT TERMINAL · CLAUDE', sessionRows, requestId, true, 'tap: open · 2x: agents',
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({
      title: 'AGENT TERMINAL · CLAUDE', selectable: true, nativeFirmwareList: true,
    });

    // Tap session row 1 -> Mac presents Level 3: Live Session
    expect(menu.handleList(click(1))).toBe(true);
    const sessionSelectEvent = sent[sent.length - 1]?.event as { traceId: string; requestId: string };
    expect(sessionSelectEvent).toMatchObject({
      containerName: 'capdata', selectedName: 'AGENT TERMINAL', selectedIndex: 1, requestId,
    });

    const liveModel = {
      state: 'ready' as const,
      focus: 'Claude · ready',
      lanes: ['Claude · ready'],
      activity: 'Ready',
      conversationId: 'claude-auth-refactor',
      messages: [{ id: 'a1', role: 'assistant' as const, text: 'Auth tests green.' }],
    };
    expect(await menu.presentTerminalOpening(
      liveModel,
      { requestId, selectionId: sessionSelectEvent.traceId },
      () => true,
    )).toBe(true);
    controller.present(liveModel);
    expect(controller.isActive()).toBe(true);
    expect(menu.isOpen()).toBe(false);

    // 1st `2x tap` from Live Session -> restores Session Picker (`AGENT TERMINAL · CLAUDE`) + `terminal-sessions`
    const beforeBack1 = sent.length;
    await menu.toggle();
    expect(controller.isActive()).toBe(false);
    expect(menu.isOpen()).toBe(true);
    expect(lists[lists.length - 1]).toEqual(sessionRows);
    expect(listOptions[listOptions.length - 1]).toMatchObject({
      title: 'AGENT TERMINAL · CLAUDE', selectable: true, nativeFirmwareList: true,
    });
    expect(sent.slice(beforeBack1)).toEqual([{
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'terminal-sessions',
        requestId,
      },
    }]);

    // Late frames from the exited session are rejected!
    expect(await menu.presentTerminalOpening(
      liveModel,
      { requestId, selectionId: sessionSelectEvent.traceId },
      () => true,
    )).toBe(false);

    // 2nd `2x tap` from Session Picker -> restores Agent Picker (`AGENT TERMINAL`) + `terminal-agents`
    const beforeBack2 = sent.length;
    await menu.toggle();
    expect(menu.isOpen()).toBe(true);
    expect(lists[lists.length - 1]).toEqual(agentRows);
    expect(listOptions[listOptions.length - 1]).toMatchObject({
      title: 'AGENT TERMINAL', selectable: true, nativeFirmwareList: true,
    });
    expect(sent.slice(beforeBack2)).toEqual([{
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'terminal-agents',
        requestId,
      },
    }]);

    // 3rd `2x tap` from Agent Picker -> closes to Home (`showDefault` + `onHome`)
    await menu.toggle();
    expect(menu.isOpen()).toBe(false);
    expect(defaultsCount()).toBe(1);
    expect(homeEvents).toHaveLength(1);
  });

  it('rejects an in-flight session opening if the wearer backs out from Session Picker to Agent Picker first', async () => {
    const { menu, hud, sent } = rig();
    hud.showTerminal = vi.fn(async () => true);
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Agent Terminal'));
    const requestId = latestRequestId(sent);
    await menu.presentList('AGENT TERMINAL', ['Claude · idle'], requestId, true);
    menu.handleList(click(0));
    await menu.presentList('AGENT TERMINAL · CLAUDE', ['+ New session'], requestId, true);
    menu.handleList(click(0));
    const abortedSelectionId = (sent[sent.length - 1]?.event as { traceId: string }).traceId;

    // Back out to Agent Picker before Mac responds with session opening
    await menu.toggle();
    expect(await menu.presentTerminalOpening(
      { state: 'ready', focus: 'Claude · ready', lanes: ['Claude · ready'], activity: 'Ready' },
      { requestId, selectionId: abortedSelectionId },
      () => true,
    )).toBe(false);
    expect(hud.showTerminal).not.toHaveBeenCalled();
  });

  it('the Reminders page carries its next-up card to the presenter, and a tap names REMINDERS', async () => {
    const { menu, listOptions, sent } = rig();
    const card = { title: 'Pick up cake', dueUnixMs: 1_800_000_000_000, allDay: false,
      late: 1, today: 2, tomorrow: 0, later: 0, undated: 0 };
    expect(await menu.presentList(
      'REMINDERS · 3 OPEN', ['[Late] Pay the bill', '[3:00 PM] Pick up cake', '[Today] Gym'],
      'voice-reminders-1', true, 'tap: done · 2x tap: back', card,
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ nativeFirmwareList: true, reminderCard: card });
    menu.handleList(click(1));
    expect(sent[sent.length - 1]?.event).toMatchObject({
      containerName: 'capdata', selectedName: 'REMINDERS', selectedIndex: 1, requestId: 'voice-reminders-1',
    });
  });

  it('adopts a Mac brain voice page titled PLANNING as the Reminders visit', async () => {
    const { menu, listOptions } = rig();
    expect(await menu.presentList(
      'PLANNING · PLAN · OCTOBER 2026', ['Week 1', 'Week 2'], 'voice-planning-1', true,
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: 'PLANNING · PLAN · OCTOBER 2026', nativeFirmwareList: true });
  });

  it('does not retire active TerminalController focus for a rejected stale list', async () => {
    const { menu } = rig();
    const controller = new TerminalController({ sendTerminal: () => true });
    controller.present({ state: 'ready', focus: 'Claude · ready', lanes: ['Claude · ready'], activity: 'Ready' });
    menu.onSurfaceDeparture = () => controller.clear();
    expect(await menu.presentList('MESSAGES', ['Old conversation'], 'old-request', true)).toBe(false);
    expect(controller.isActive()).toBe(true);
  });
});

/** The Mac's thread (2026-10-06): one reader it pages itself, a counter row
 * then "Speaker: words" lines, with `readerPage` naming it. */
const THREAD_TITLE = 'MESSAGES · CONVERSATION';
const THREAD_ID = 'thread-trace-evan';
const threadPage = (index: number, count = 2) => ({ id: THREAD_ID, index, count });
const threadRows = (index: number, count = 2) => [
  `${index + 1}/${count} · Casey`, `Casey: page ${index + 1} words`, 'You: on my way',
];

async function openThread(r: ReturnType<typeof rig>) {
  await r.menu.openFromContextualMenu(0); // Messages
  await vi.waitFor(() => expect(r.sent).toHaveLength(1));
  const requestId = latestRequestId(r.sent);
  expect(await r.menu.presentList('MESSAGES', ['New message', 'Casey · Preview'], requestId, true)).toBe(true);
  expect(r.menu.handleList(click(1))).toBe(true);
  const selectionId = (r.sent[r.sent.length - 1]!.event as { traceId: string }).traceId;
  return { requestId, selectionId };
}

function showThread(
  menu: CapabilityMenu, requestId: string, index: number, count = 2,
  hint = 'down more · tap: reply · 2x tap: back', selectable = true,
  pageControls?: { newerIndex?: number; olderIndex?: number },
) {
  return menu.presentList(
    THREAD_TITLE, threadRows(index, count), requestId, selectable, hint,
    undefined, 'Casey', undefined, undefined, undefined, threadPage(index, count), undefined, pageControls,
  );
}

describe('CapabilityMenu', () => {
  it('recognizes only the explicit safe-action lifecycle namespace', () => {
    expect(isActionLifecycleTitle('ACTION · VERIFYING')).toBe(true);
    expect(isActionLifecycleTitle('ACTION · DONE')).toBe(true);
    expect(isActionLifecycleTitle('ACTIVITY')).toBe(false);
  });

  it('left double-tap at home is a no-op — the firmware menu is the only menu', async () => {
    const { menu, lists, operations, defaultsCount } = rig();
    await menu.toggle();
    expect(menu.isOpen()).toBe(false);
    expect(lists).toHaveLength(0);
    expect(operations).toEqual([]);
    expect(defaultsCount()).toBe(0);
  });

  it('picking Messages opens a full-focus loading screen before asking the Mac', async () => {
    const { menu, lists, listOptions, operations, sent } = rig();
    await menu.openFromContextualMenu(0); // Messages, via the firmware menu
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    expect(lists[0]).toEqual(['Loading recent messages…']);
    expect(listOptions[0]).toEqual({ title: 'MESSAGES', hint: '2x tap: back', nativeFirmwareList: true });
    // Ownership is announced BEFORE the loading frame paints: the Mac must
    // know Home no longer owns the glass before any response can arrive.
    expect(operations).toEqual(['surface-feature', 'list']);
    expect(sent[0]).toMatchObject({
      kind: 'input',
      event: { containerName: 'capmenu', eventType: 0, selectedIndex: 0, selectedName: 'Messages' },
    });
    expect(latestRequestId(sent)).toMatch(/^hud-request-/);
    // The loading data view owns firmware list events, but no row can activate
    // until a matching Mac response explicitly marks the rows selectable.
    expect(menu.handleList(click(1))).toBe(true);
    expect(sent).toHaveLength(1);
  });

  it('replaces a missing Planning response with retry guidance, then accepts its late matching response', async () => {
    vi.useFakeTimers();
    try {
      const { menu, lists, listOptions, sent } = rig();
      await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders
      await vi.advanceTimersByTimeAsync(0);
      const requestId = latestRequestId(sent);
      expect(requestId).toMatch(/^hud-request-/);

      await vi.advanceTimersByTimeAsync(12_000);
      expect(lists[1]).toEqual([
        'No response from JOAT yet.',
        'Return to Overview, then open Reminders to retry.',
      ]);
      expect(listOptions[1]).toMatchObject({
        title: 'REMINDERS · RETRY', hint: '2x tap: back',
      });

      expect(await menu.presentList(
        'PLANNING · PLAN · AUGUST 2026', rows(2), requestId, true,
      )).toBe(true);
      expect(lists[2]).toEqual(rows(2));
    } finally {
      vi.useRealTimers();
    }
  });

  it('replaces a missing Messages response with a working tap-to-retry action', async () => {
    vi.useFakeTimers();
    try {
      const { menu, lists, listOptions, sent } = rig();
      await menu.openFromContextualMenu(0); // Messages
      await vi.advanceTimersByTimeAsync(0);
      const firstRequestId = latestRequestId(sent);

      await vi.advanceTimersByTimeAsync(12_000);
      expect(lists[1]).toEqual(['JOAT did not answer. Tap to retry Messages.']);
      expect(listOptions[1]).toMatchObject({
        title: 'MESSAGES · RETRY', hint: 'tap: retry · 2x tap: back', selectable: true,
      });

      expect(menu.handleClick()).toBe(true);
      await vi.advanceTimersByTimeAsync(0);
      expect(sent).toHaveLength(2);
      expect(sent[1]).toMatchObject({
        kind: 'input',
        event: { containerName: 'capmenu', selectedIndex: 0, selectedName: 'Messages' },
      });
      expect(latestRequestId(sent)).not.toBe(firstRequestId);
    } finally {
      vi.useRealTimers();
    }
  });

  it('turns Messages access guidance into a real retry action after Mac recovery', async () => {
    const { menu, sent, listOptions } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const firstRequestId = latestRequestId(sent);

    expect(await menu.presentList(
      'MESSAGES · ACCESS',
      [
        'Messages access is blocked on this Mac.',
        'Allow Full Disk Access for JOAT, then tap retry.',
      ],
      firstRequestId,
      false,
      '2x tap: back',
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({
      selectable: true, hint: 'tap: retry · 2x tap: back',
    });
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);

    expect(menu.handleClick()).toBe(true);
    await vi.waitFor(() => expect(sent).toHaveLength(2));
    expect(sent[1]).toMatchObject({
      kind: 'input',
      event: { containerName: 'capmenu', selectedName: 'Messages', selectedIndex: 0 },
    });
    expect(latestRequestId(sent)).not.toBe(firstRequestId);
  });

  it.each([
    ['conversation', async (menu: CapabilityMenu, requestId: string) => {
      expect(menu.handleList(click(1))).toBe(true);
      return requestId;
    }],
    ['full message', async (menu: CapabilityMenu, requestId: string) => {
      expect(menu.handleList(click(1))).toBe(true);
      expect(await menu.presentList(
        'MESSAGES · CONVERSATION',
        ['Latest messages', 'Evan · Opening words', 'Say reply'],
        requestId,
        true,
        'tap read · say reply · 2x tap: back',
      )).toBe(true);
      expect(menu.handleList(click(1))).toBe(true);
      return requestId;
    }],
  ])('turns a dropped Messages %s selection response into a tap-to-retry frame', async (
    _kind,
    select,
  ) => {
    vi.useFakeTimers();
    try {
      const { menu, lists, listOptions, sent } = rig();
      await menu.openFromContextualMenu(0); // Messages
      await vi.advanceTimersByTimeAsync(0);
      const firstRequestId = latestRequestId(sent);
      expect(await menu.presentList('MESSAGES', rows(2), firstRequestId, true)).toBe(true);

      await select(menu, firstRequestId);
      expect(sent[sent.length - 1]).toMatchObject({
        kind: 'input',
        event: { requestId: firstRequestId },
      });

      await vi.advanceTimersByTimeAsync(12_000);
      expect(lists[lists.length - 1]).toEqual(['JOAT did not answer. Tap to retry Messages.']);
      expect(listOptions[listOptions.length - 1]).toMatchObject({
        title: 'MESSAGES · RETRY',
        hint: 'tap: retry · 2x tap: back',
        selectable: true,
      });

      expect(menu.handleClick()).toBe(true);
      await vi.advanceTimersByTimeAsync(0);
      expect(sent[sent.length - 1]).toMatchObject({
        kind: 'input',
        event: { containerName: 'capmenu', selectedName: 'Messages' },
      });
      expect(latestRequestId(sent)).not.toBe(firstRequestId);
    } finally {
      vi.useRealTimers();
    }
  });

  it('does not discard a matching Planning response while the retry frame is still painting', async () => {
    vi.useFakeTimers();
    try {
      let finishRetryPaint: ((shown: boolean) => void) | undefined;
      const retryPaint = new Promise<boolean>((resolve) => { finishRetryPaint = resolve; });
      const { menu, sent } = rig([true, retryPaint, true]);
      await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders
      await vi.advanceTimersByTimeAsync(0);
      const requestId = latestRequestId(sent);

      await vi.advanceTimersByTimeAsync(12_000);
      const response = menu.presentList(
        'PLANNING · PLAN · AUGUST 2026', rows(2), requestId, true,
      );
      finishRetryPaint?.(true);

      expect(await response).toBe(true);
    } finally {
      vi.useRealTimers();
    }
  });

  it('cancels the retry timer once the current Planning frame arrives', async () => {
    vi.useFakeTimers();
    try {
      const { menu, lists, sent } = rig();
      await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders
      await vi.advanceTimersByTimeAsync(0);
      expect(await menu.presentList(
        'PLANNING · PLAN · AUGUST 2026', rows(2), latestRequestId(sent), true,
      )).toBe(true);

      await vi.advanceTimersByTimeAsync(12_000);
      expect(lists).toEqual([
        ['Loading recent reminders…'],
        rows(2),
      ]);
    } finally {
      vi.useRealTimers();
    }
  });

  it('replaces a missing response with retry guidance for every capability, not just Planning and Messages', async () => {
    vi.useFakeTimers();
    try {
      const { menu, lists, listOptions } = rig();
      await menu.openQuickNotes(); // via the overview's QuickNotes tab
      await vi.advanceTimersByTimeAsync(0);
      expect(listOptions[0]?.title).toBe('QUICKNOTES');

      await vi.advanceTimersByTimeAsync(12_000);
      // The guidance names the row exactly as the sidebar prints it —
      // 'QuickNotes', not a case-folded 'Quicknotes'.
      expect(lists[1]).toEqual([
        'No response from JOAT yet.',
        'Return to Overview, then open QuickNotes to retry.',
      ]);
      expect(listOptions[1]).toMatchObject({
        title: 'QUICKNOTES · RETRY', hint: '2x tap: back',
      });
    } finally {
      vi.useRealTimers();
    }
  });

  it('recovers a dropped Planning drill-down tap instead of leaving the month tap-dead', async () => {
    vi.useFakeTimers();
    try {
      const { menu, lists, listOptions, sent } = rig();
      await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders, via the firmware menu
      await vi.advanceTimersByTimeAsync(0);
      const requestId = latestRequestId(sent);
      expect(await menu.presentList(
        'PLANNING · PLAN · AUGUST 2026', rows(3), requestId, true,
      )).toBe(true);

      // Week-row tap: the selection is sent, then the Mac response is lost.
      expect(menu.handleList(click(1))).toBe(true);
      expect(sent[sent.length - 1]).toMatchObject({
        kind: 'input',
        event: { containerName: 'capdata', selectedName: 'REMINDERS', requestId },
      });
      await vi.advanceTimersByTimeAsync(12_000);
      expect(listOptions[listOptions.length - 1]).toMatchObject({
        title: 'REMINDERS · RETRY', hint: '2x tap: back',
      });

      // A late matching week frame still lands, and — because the timeout
      // cleared the pending-selection latch — its rows accept a new tap.
      expect(await menu.presentList(
        'PLANNING · PLAN · AUG 3–9', rows(2), requestId, true,
      )).toBe(true);
      expect(lists[lists.length - 1]).toEqual(rows(2));
      const before = sent.length;
      expect(menu.handleList(click(0))).toBe(true);
      expect(sent.length).toBe(before + 1);
      expect(sent[sent.length - 1]).toMatchObject({
        kind: 'input',
        event: { containerName: 'capdata', selectedName: 'REMINDERS' },
      });
    } finally {
      vi.useRealTimers();
    }
  });

  it('releaseToLiveSession clears the menu and its retry timer without painting over the live surface', async () => {
    vi.useFakeTimers();
    try {
      const { menu, lists, sent, defaultsCount } = rig();
      await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders, via the firmware menu
      await vi.advanceTimersByTimeAsync(0);
      expect(lists).toHaveLength(1);
      expect(menu.isOpen()).toBe(true);
      const paintedBefore = defaultsCount();

      menu.releaseToLiveSession();
      expect(menu.isOpen()).toBe(false);
      // No Overview or retry frame may race the live session's own paint.
      await vi.advanceTimersByTimeAsync(12_000);
      expect(lists).toHaveLength(1);
      expect(defaultsCount()).toBe(paintedBefore);
      // A stale response for the released request can no longer paint either.
      expect(await menu.presentList(
        'PLANNING · PLAN · AUGUST 2026', rows(2), latestRequestId(sent), true,
      )).toBe(false);
    } finally {
      vi.useRealTimers();
    }
  });

  it('releaseToLiveSession away from Messages retires the Mac-side reply consent', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    expect(await menu.presentList('MESSAGES', rows(2), latestRequestId(sent), true)).toBe(true);

    menu.releaseToLiveSession();
    expect(sent[sent.length - 1]).toMatchObject({
      kind: 'input',
      event: { containerName: 'capability-lifecycle', selectedName: 'messages-home' },
    });
  });

  it('Navigation opens as a selectable firmware list, disarms the 12 s timeout on capability prompt, and resets selection on cancel', async () => {
    vi.useFakeTimers();
    try {
      const { menu, lists, listOptions, sent } = rig();
      await menu.openFromContextualMenu(CAPABILITIES.indexOf('Navigation')); // Navigation
      await vi.waitFor(() => expect(sent).toHaveLength(1));
      const requestId = latestRequestId(sent);
      expect(lists[0]).toEqual(['Loading recent navigation…']);
      expect(listOptions[0]).toMatchObject({ title: 'NAVIGATION', nativeFirmwareList: true });
      expect(sent[0]).toMatchObject({
        kind: 'input',
        event: {
          containerName: 'capmenu',
          eventType: 0,
          selectedIndex: CAPABILITIES.indexOf('Navigation'),
          selectedName: 'Navigation',
        },
      });

      expect(await menu.presentList(
        'NAVIGATION', ['➤ Navigate to a place…', '➤ Home'], requestId, true, 'tap: choose · 2x tap: back',
      )).toBe(true);
      expect(listOptions[1]).toMatchObject({
        title: 'NAVIGATION',
        selectable: true,
        nativeFirmwareList: true,
      });
      expect((listOptions[1] as { nativeTextPage?: boolean } | undefined)?.nativeTextPage).toBeUndefined();

      // Tap row 0 ("➤ Navigate to a place…") -> opens capability prompt ("Where to?")
      expect(menu.handleList(click(0))).toBe(true);
      expect(sent[sent.length - 1]?.event).toMatchObject({
        containerName: 'capdata',
        selectedName: 'NAVIGATION',
        selectedIndex: 0,
        requestId,
      });

      menu.noteCapabilityPromptPresented();
      // Advance 15 s (past the 12 s capability response timeout): no NAVIGATION · RETRY page may appear!
      await vi.advanceTimersByTimeAsync(15_000);
      expect(lists).toHaveLength(2);

      // Cancel prompt via 2x tap -> tapping row 1 ("➤ Home") works immediately!
      menu.noteCapabilityPromptCancelled();
      expect(menu.handleList(click(1))).toBe(true);
      expect(sent[sent.length - 1]?.event).toMatchObject({
        containerName: 'capdata',
        selectedName: 'NAVIGATION',
        selectedIndex: 1,
        requestId,
      });
    } finally {
      vi.useRealTimers();
    }
  });

  it('Agent Terminal opens from the firmware menu without a More submenu', async () => {
    const { menu, lists, listOptions, sent } = rig();
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Agent Terminal')); // Agent Terminal
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    expect(lists[0]).toEqual(['Loading recent agent terminal…']);
    expect(listOptions[0]?.title).toBe('AGENT TERMINAL');
    expect(sent[0]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capmenu',
        eventType: 0,
        selectedIndex: CAPABILITIES.indexOf('Agent Terminal'),
        selectedName: 'Agent Terminal',
      },
    });
  });
  it('hands every list to the firmware list, a month-titled Reminders page included', async () => {
    const { menu, listOptions, sent } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    expect(listOptions[0]).toMatchObject({ title: 'MESSAGES', nativeFirmwareList: true });
    expect(await menu.presentList('MESSAGES', rows(3), latestRequestId(sent), true)).toBe(true);
    expect(listOptions[1]).toMatchObject({ title: 'MESSAGES', nativeFirmwareList: true });

    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Activity')); // Activity
    await vi.waitFor(() => expect(sent.filter((m) => (m.event as { containerName?: string }).containerName === 'capmenu')).toHaveLength(2));
    expect(listOptions[2]).toMatchObject({ title: 'ACTIVITY', nativeFirmwareList: true });
    expect(await menu.presentList('ACTIVITY', rows(2), latestRequestId(sent), true)).toBe(true);
    expect(listOptions[3]).toMatchObject({ title: 'ACTIVITY', nativeFirmwareList: true });

    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders
    await vi.waitFor(() => expect(sent.filter((m) => (m.event as { containerName?: string }).containerName === 'capmenu')).toHaveLength(3));
    // The loading page is a firmware list; so is the Mac's month page.
    expect(listOptions[4]).toMatchObject({ title: 'REMINDERS', nativeFirmwareList: true });
    expect(await menu.presentList('PLANNING · PLAN · AUGUST 2026', rows(2), latestRequestId(sent), true)).toBe(true);
    expect(listOptions[5]).toMatchObject({ title: 'PLANNING · PLAN · AUGUST 2026', nativeFirmwareList: true });
  });

  it('draws QuickNotes, Notifications and the readers natively, paging the archive by its rows', async () => {
    const { menu, listOptions, sent } = rig();
    await menu.openQuickNotes();
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const requestId = latestRequestId(sent);
    const page = [...rows(20), '▼ Older notes'];
    expect(await menu.presentList(
      'QUICKNOTES', page, requestId, true, 'down older · tap: open · 2x tap: back',
      undefined, undefined, undefined, undefined, { index: 0, count: 2 }, undefined, undefined, { olderIndex: 20 },
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: 'QUICKNOTES', nativeFirmwareList: true });

    // The paging row is the archive page request the edge swipe used to send.
    sent.length = 0;
    expect(menu.handleList(click(20))).toBe(true);
    expect(sent[sent.length - 1]).toMatchObject({
      kind: 'input',
      event: { containerName: 'cappage', selectedName: 'QUICKNOTES · LIST', selectedIndex: 0, eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT, requestId },
    });
    expect(await menu.presentList(
      'QUICKNOTES', ['Row 21', 'Row 22', '▲ Newer notes'], requestId, true, 'up newer · tap: open · 2x tap: back',
      undefined, undefined, undefined, undefined, { index: 1, count: 2 }, undefined, undefined, { newerIndex: 2 },
    )).toBe(true);
    sent.length = 0;
    expect(menu.handleList(click(2))).toBe(true);
    expect(sent[sent.length - 1]).toMatchObject({
      event: { containerName: 'cappage', selectedName: 'QUICKNOTES · LIST', selectedIndex: 1, eventType: OsEventTypeList.SCROLL_TOP_EVENT },
    });
    expect(await menu.presentList(
      'QUICKNOTES', page, requestId, true, 'down older · tap: open · 2x tap: back',
      undefined, undefined, undefined, undefined, { index: 0, count: 2 }, undefined, undefined, { olderIndex: 20 },
    )).toBe(true);

    // A note row opens its reader, which is a firmware text page.
    sent.length = 0;
    expect(menu.handleList(click(1))).toBe(true);
    expect(sent[sent.length - 1]).toMatchObject({ event: { containerName: 'capdata', selectedName: 'QUICKNOTES', selectedIndex: 1 } });
    expect(await menu.presentList(
      'QUICKNOTES · DETAIL', ['1/2 · Exact text', 'First page'], requestId, false, 'down more · 2x tap: back',
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: 'QUICKNOTES · DETAIL', nativeTextPage: true });
  });

  it('draws the Planning week and day pages as firmware lists and keeps Back with the Mac', async () => {
    const { menu, listOptions, sent } = rig();
    // As the presenter answers: the page about to be shown by its opt-in,
    // the page on the glass by what was shown last.
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders'));
    await vi.waitFor(() => expect(latestRequestId(sent)).not.toBe(''));
    const requestId = latestRequestId(sent);
    const week = [
      'MON OCT 5 · 2 events', 'TUE OCT 6 · free', 'WED OCT 7 · 1 reminder', 'THU OCT 8 · free',
      'FRI OCT 9 · free', 'SAT OCT 10 · free', 'SUN OCT 11 · free',
      '‹ SEP 28', 'OCT 12 ›', '○ VIEW · MONTH', '● VIEW · WEEK', '○ VIEW · DAY',
    ];
    expect(await menu.presentList(
      'PLANNING · PLAN · OCT 5–11', week, requestId, true, 'tap: open · 2x tap: back',
      undefined, 'Planning · OCT 5–11', 7, undefined, undefined, undefined, { canGoBack: true, selectedIndex: 0 },
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: 'PLANNING · PLAN · OCT 5–11', nativeFirmwareList: true });

    // The firmware reports the tapped row; the Mac resolves it by index.
    sent.length = 0;
    expect(menu.handleList(click(2))).toBe(true);
    expect(sent[sent.length - 1]).toMatchObject({
      kind: 'input', event: { containerName: 'capdata', selectedName: 'REMINDERS', selectedIndex: 2, requestId },
    });
    const day = ['[09:00] Standup', '[16:30] □ Call the dentist', '‹ TUE OCT 6', 'THU OCT 8 ›', '○ VIEW · MONTH', '○ VIEW · WEEK', '● VIEW · DAY'];
    expect(await menu.presentList(
      'PLANNING · PLAN · WED OCT 7', day, requestId, true, 'tap: open · 2x tap: back',
      undefined, 'Planning · WED OCT 7', 2,
      [{ time: 'Today, 09:00', kind: 'event', title: 'Standup' }, { time: 'Today, 16:30', kind: 'reminder', title: 'Call the dentist' }, null, null, null, null, null],
      undefined, undefined, { canGoBack: true, selectedIndex: 2 },
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: 'PLANNING · PLAN · WED OCT 7', nativeFirmwareList: true });

    // Back is the Mac's: one planning-back lifecycle, no local repaint.
    sent.length = 0;
    await menu.toggle();
    expect(sent[sent.length - 1]).toMatchObject({
      kind: 'input', event: { containerName: 'capability-lifecycle', selectedName: 'planning-back', requestId },
    });
  });

  it('draws Notifications and a Planning entry natively', async () => {
    const { menu, listOptions, sent } = rig();
    await menu.openNotifications();
    await vi.waitFor(() => expect(latestRequestId(sent)).not.toBe(''));
    expect(await menu.presentList(
      'NOTIFICATIONS', ['[2m] Evan · Call me', 'Clear JOAT notifications'], latestRequestId(sent), true,
      'tap: read · 2x tap: back', undefined, undefined, 1,
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: 'NOTIFICATIONS', nativeFirmwareList: true });
    expect(await menu.presentList(
      'NOTIFICATIONS · DETAIL', ['Evan · Messages', 'Call me when you arrive.'], latestRequestId(sent), false,
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: 'NOTIFICATIONS · DETAIL', nativeTextPage: true });

    await menu.toggle();
    sent.length = 0;
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders'));
    await vi.waitFor(() => expect(latestRequestId(sent)).not.toBe(''));
    const planning = latestRequestId(sent);
    expect(await menu.presentList('PLANNING', ['14:00 · Design review'], planning, true, 'tap: open')).toBe(true);
    // A read-only entry answers a row tap and is a firmware text page.
    expect(menu.handleList(click(0))).toBe(true);
    expect(await menu.presentList(
      'PLANNING · EVENT', ['Design review', '14:00 · Event'], planning, false, '2x tap: Planning',
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: 'PLANNING · EVENT', nativeTextPage: true });
  });

  it('draws the thread as a firmware text page, pages it locally, then asks the Mac past its edge by the reader id', async () => {
    const r = rig();
    const { menu, hud, listOptions, lists, sent } = r;
    let localPages = 1;
    hud.scrollTextPage = vi.fn((direction: 'up' | 'down') => {
      if (direction === 'down' && localPages > 0) { localPages -= 1; return true; }
      return false;
    });
    const { requestId } = await openThread(r);
    expect(await showThread(menu, requestId, 0)).toBe(true);
    // The rows go to the presenter untouched as Even's own text page.
    expect(lists[lists.length - 1]).toEqual(threadRows(0));
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: THREAD_TITLE, nativeTextPage: true });
    expect(listOptions[listOptions.length - 1]).not.toHaveProperty('nativeFirmwareList');

    sent.length = 0;
    // First swipe: the text page turns its own page; nothing goes to the Mac.
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(sent).toEqual([]);
    // Past the local edge the generic reader request names the thread.
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(sent).toEqual([{ kind: 'input', event: {
      containerName: 'cappage', selectedName: 'MESSAGES', selectedIndex: 0,
      eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT, requestId, traceId: THREAD_ID,
    } }]);
    // One page request at a time.
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(sent).toHaveLength(1);

    // The next page lands in place; a tap on it replies to the thread.
    expect(await showThread(menu, requestId, 1)).toBe(true);
    sent.length = 0;
    expect(menu.handleClick()).toBe(true);
    expect(sent).toHaveLength(1);
    expect(sent[0]?.event).toMatchObject({
      containerName: 'capmessage', selectedName: 'MESSAGES', selectedIndex: 0, requestId,
    });
  });

  it('draws the spoken-reply check as a text page and asks the Mac for its next page past the local edge', async () => {
    // Before, the check was not a text page title, so it drew as a firmware
    // list: five rows of the reply showed, a swipe only moved the highlight,
    // and a tap sent words the wearer had not reached.
    const { menu, hud, listOptions, sent } = rig();
    hud.scrollTextPage = vi.fn(() => false); // the local pages are all shown
    const requestId = 'voice-check-1';
    expect(await menu.presentList(
      'AGENT TERMINAL · CHECK', ['1/2 · To work', 'fix the login test and open a PR'], requestId, false,
      'down more · 2x tap: back', undefined, undefined, undefined, undefined, undefined,
      { id: 'review-abc', index: 0, count: 2 },
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({
      title: 'AGENT TERMINAL · CHECK', nativeTextPage: true, reviewTapOnLastPage: true,
    });
    expect(listOptions[listOptions.length - 1]).not.toHaveProperty('nativeFirmwareList');

    sent.length = 0;
    expect(menu.handleScroll(OsEventTypeList.SCROLL_TOP_EVENT)).toBe(true);
    expect(sent).toEqual([]); // there is no page before the first
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(sent).toEqual([{ kind: 'input', event: {
      containerName: 'cappage', selectedName: 'AGENT TERMINAL', selectedIndex: 0,
      eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT, requestId, traceId: 'review-abc',
    } }]);
    // One page request at a time.
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(sent).toHaveLength(1);
  });


  it.each([
    ['AGENT TERMINAL · CHECK', 'AGENT TERMINAL', 'voice-check-2'],
    ['MESSAGES · REVIEW', 'MESSAGES', 'voice-review-2'],
  ])('sends a %s only from the last firmware page of the last Mac page; an earlier tap reads on', async (title, family, requestId) => {
    // The last Mac page can span several firmware pages. Before, a tap on
    // its first one sent the reply or the message unread to the end.
    const { menu, hud, sent } = rig();
    let atEnd = false;
    hud.isTextPageAtEnd = vi.fn(() => atEnd);
    hud.scrollTextPage = vi.fn((direction: 'up' | 'down') => {
      if (direction !== 'down' || atEnd) return false;
      atEnd = true;
      return true;
    });
    expect(await menu.presentList(
      title, ['2/2 · To work', 'and ask Wendy to review it tomorrow'], requestId, true,
      'up previous · tap: confirm · 2x tap: back', undefined, undefined, undefined, undefined, undefined,
      { id: 'review-def', index: 1, count: 2 },
    )).toBe(true);
    sent.length = 0;
    expect(menu.handleClick()).toBe(true);
    expect(hud.scrollTextPage).toHaveBeenCalledWith('down');
    expect(sent).toEqual([]);

    expect(menu.handleClick()).toBe(true);
    expect(sent[sent.length - 1]?.event).toMatchObject({ containerName: 'capdata', selectedName: family, requestId });
  });

  it('turns an early tap on a review\'s earlier Mac page into the request for its next page', async () => {
    const { menu, hud, sent } = rig();
    hud.isTextPageAtEnd = vi.fn(() => true);
    hud.scrollTextPage = vi.fn(() => false);
    const requestId = 'voice-check-3';
    expect(await menu.presentList(
      'AGENT TERMINAL · CHECK', ['1/2 · To work', 'fix the login test'], requestId, false,
      'down more · 2x tap: back', undefined, undefined, undefined, undefined, undefined,
      { id: 'review-ghi', index: 0, count: 2 },
    )).toBe(true);
    sent.length = 0;
    expect(menu.handleClick()).toBe(true);
    expect(sent).toEqual([{ kind: 'input', event: {
      containerName: 'cappage', selectedName: 'AGENT TERMINAL', selectedIndex: 0,
      eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT, requestId, traceId: 'review-ghi',
    } }]);
  });

  it('never draws the thread as a firmware list: stray paging rows are ignored and a tap replies', async () => {
    const r = rig();
    const { menu, listOptions, sent } = r;
    const { requestId } = await openThread(r);
    expect(await showThread(
      menu, requestId, 0, 2, 'down more · tap: reply · 2x tap: back', true, { olderIndex: 2 },
    )).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({ title: THREAD_TITLE, nativeTextPage: true });
    expect(listOptions[listOptions.length - 1]).not.toHaveProperty('nativeFirmwareList');

    // A tap the firmware reports on the "older" index is still the reply,
    // never a page request: the thread pages by swipe through its reader.
    sent.length = 0;
    expect(menu.handleList(click(2))).toBe(true);
    expect(sent).toHaveLength(1);
    expect(sent[0]?.event).toMatchObject({ containerName: 'capmessage', selectedName: 'MESSAGES', requestId });
    expect(sent.some((m) => (m.event as { containerName?: string }).containerName === 'cappage')).toBe(false);
  });

  it('clicking a selected Messages row emits one traced reply-selection event', async () => {
    const { menu, sent } = rig();
    const info = vi.spyOn(console, 'info').mockImplementation(() => {});
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    expect(await menu.presentList(
      'MESSAGES', rows(3), latestRequestId(sent), true,
    )).toBe(true);
    // The firmware list moves its highlight and reports it; a temple tap
    // then selects the row the wearer sees.
    menu.handleList(scroll(OsEventTypeList.SCROLL_BOTTOM_EVENT, 1));

    expect(menu.handleClick()).toBe(true);
    expect(sent[1]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capdata',
        selectedIndex: 1,
        selectedName: 'MESSAGES',
      },
    });
    const traceId = (sent[1]?.event as { traceId?: string }).traceId;
    expect((sent[1]?.event as { requestId?: string }).requestId).toBe(latestRequestId(sent));
    expect(traceId).toMatch(/^hud-/);
    expect(info).toHaveBeenCalledWith(
      `[joat trace] trace=${traceId} stage=message-selected index=1`,
    );
    info.mockRestore();
  });

  it('routes a physical listEvent selection through the owned Messages request', async () => {
    const { menu, sent } = rig();
    const info = vi.spyOn(console, 'info').mockImplementation(() => {});
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const requestId = latestRequestId(sent);
    expect(await menu.presentList('MESSAGES', rows(3), requestId, true)).toBe(true);

    expect(menu.handleList(click(1))).toBe(true);
    expect(sent[1]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capdata',
        selectedIndex: 1,
        selectedName: 'MESSAGES',
        requestId,
      },
    });
    const traceId = (sent[1]?.event as { traceId?: string }).traceId;
    expect(traceId).toMatch(/^hud-/);
    expect(info).toHaveBeenCalledWith(
      `[joat trace] trace=${traceId} stage=message-selected index=1`,
    );
    info.mockRestore();
  });

  it('follows the row the firmware list reports, and reads an absent index as row one', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const requestId = latestRequestId(sent);
    expect(await menu.presentList('MESSAGES', rows(3), requestId, true)).toBe(true);

    expect(menu.handleList(scroll(OsEventTypeList.SCROLL_BOTTOM_EVENT, 1))).toBe(true);
    expect(menu.handleList(scroll(OsEventTypeList.SCROLL_BOTTOM_EVENT, 2))).toBe(true);
    expect(menu.handleList(click(2))).toBe(true);
    expect(sent[1]).toMatchObject({
      kind: 'input',
      event: { containerName: 'capdata', selectedIndex: 2, selectedName: 'MESSAGES', requestId },
    });
  });

  it('opens a firmware list with the cursor on row one, whatever row the Mac remembers', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const requestId = latestRequestId(sent);
    expect(await menu.presentList(
      'PLANNING · PLAN · WEEK', rows(4), requestId, true, 'tap: open · 2x tap: back',
      undefined, undefined, undefined, undefined, undefined, undefined,
      { canGoBack: true, selectedIndex: 2 },
    )).toBe(true);
    // The transport omits a zero index: a tap on the first row arrives bare.
    expect(menu.handleList(clickRow0())).toBe(true);
    expect(sent[sent.length - 1]).toMatchObject({
      kind: 'input', event: { containerName: 'capdata', selectedIndex: 0 },
    });
  });

  it('suppresses repeated physical message selections until the Mac replaces the frame', async () => {
    const { menu, sent } = rig();
    const info = vi.spyOn(console, 'info').mockImplementation(() => {});
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const requestId = latestRequestId(sent);
    expect(await menu.presentList('MESSAGES', rows(3), requestId, true)).toBe(true);

    expect(menu.handleList(click(1))).toBe(true);
    expect(menu.handleList(click(1))).toBe(true);
    expect(sent).toHaveLength(2);

    expect(await menu.presentList(
      'MESSAGES · REPLY', ['Ada · latest', 'Say “JOAT, reply saying …”'], requestId, false,
    )).toBe(true);
    expect(sent).toHaveLength(2);
    info.mockRestore();
  });

  it('turns a tap on the thread into one traced reply request until the Mac answers', async () => {
    const r = rig();
    const { menu, sent } = r;
    const info = vi.spyOn(console, 'info').mockImplementation(() => {});
    const { requestId, selectionId } = await openThread(r);
    expect(await showThread(menu, requestId, 0)).toBe(true);

    sent.length = 0;
    expect(menu.handleClick()).toBe(true);
    expect(menu.handleClick()).toBe(true);
    expect(sent).toHaveLength(1);
    expect(sent[0]).toMatchObject({
      kind: 'input',
      event: { containerName: 'capmessage', selectedName: 'MESSAGES', selectedIndex: 0, requestId },
    });
    const traceId = (sent[0]?.event as { traceId?: string }).traceId;
    expect(traceId).toMatch(/^hud-/);
    // Its own trace: the conversation's selection keeps owning the visit.
    expect(traceId).not.toBe(selectionId);
    expect(info).toHaveBeenCalledWith(
      `[joat trace] trace=${traceId} stage=message-reply-requested index=0`,
    );
    expect(info).not.toHaveBeenCalledWith(expect.stringContaining('stage=message-read-requested'));
    info.mockRestore();
  });

  it('keeps no page of the thread in Back history: Back from a later page lands on the picker', async () => {
    const r = rig();
    const { menu, lists, sent, visibleSelection } = r;
    const { requestId, selectionId } = await openThread(r);
    expect(await showThread(menu, requestId, 0)).toBe(true);
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(await showThread(menu, requestId, 1)).toBe(true);

    sent.length = 0;
    await menu.toggle();
    expect(lists[lists.length - 1]).toEqual(['New message', 'Casey · Preview']);
    // The picker is a firmware list: Back lands on row one.
    expect(visibleSelection()).toBe(0);
    expect(sent).toEqual([{
      kind: 'input',
      event: { containerName: 'capability-lifecycle', selectedName: 'messages-list', requestId, traceId: selectionId },
    }]);
  });

  it('asks the Mac to cancel discard before enabling refreshed QuickNotes controls', async () => {
    const { menu, lists, sent } = rig();
    const requestId = 'voice-notes-back';
    const recording = ['Save and finish', 'Pause recording', 'Discard recording'];
    await menu.presentList('QUICKNOTES · RECORDING', recording, requestId, true);
    menu.handleList(click(2));
    await menu.presentList('QUICKNOTES · DISCARD?', ['Confirm discard', 'Keep recording'], requestId, true);
    const paints = lists.length;
    await menu.toggle();
    expect(lists).toHaveLength(paints); // No stale Save label while the Mac still maps row zero to discard.
    expect(sent[sent.length - 1]).toEqual({kind: 'input', event: {
      containerName: 'capability-lifecycle', selectedName: 'quicknotes-back', requestId,
    }});
    const requests = sent.length;
    menu.handleList(click(0));
    expect(sent).toHaveLength(requests);
    await menu.presentList('QUICKNOTES · RECORDING', recording, requestId, true);
    menu.handleList(click(0));
    expect(sent[sent.length - 1]).toMatchObject({event: {
      containerName: 'capdata', selectedName: 'QUICKNOTES', selectedIndex: 0, requestId,
    }});
    await menu.toggle();
    expect(menu.isOpen()).toBe(false); // The abandoned discard dialog is not in Back history.
  });

  it('an open QuickNote updates its live page in place; 2x tap asks how to finish (FEAT-002)', async () => {
    const { menu, hud, lists, listOptions, sent } = rig();
    const updates: Array<{ items: string[]; hint?: string }> = [];
    Object.assign(hud, {
      updateLiveTextPage: vi.fn(async (items: string[], options: { hint?: string }) => {
        updates.push({ items, hint: options.hint });
        return true;
      }),
    });
    const requestId = 'voice-notes-live';
    await menu.presentList('QUICKNOTES · NEW NOTE', ['Listening — your words appear here.'], requestId,
      true, '● REC 00:00 · tap: pause · left x2: finish');
    // Drawn once as a firmware text page that opens on its newest words.
    expect(listOptions[listOptions.length - 1]).toMatchObject({
      title: 'QUICKNOTES · NEW NOTE', nativeTextPage: true, nativeTextPageFromEnd: true,
    });
    expect(menu.isQuickNotesLive()).toBe(true);
    const paints = lists.length;

    await menu.presentList('QUICKNOTES · NEW NOTE', ['We ship Friday.'], requestId,
      true, '● REC 00:05 · tap: pause · left x2: finish');
    expect(lists).toHaveLength(paints); // newer words never rebuild the page
    expect(updates).toEqual([
      { items: ['We ship Friday.'], hint: '● REC 00:05 · tap: pause · left x2: finish' },
    ]);

    // A tap is the note's own toggle: row zero of the live page.
    menu.handleClick();
    expect(sent[sent.length - 1]).toMatchObject({ event: {
      containerName: 'capdata', selectedName: 'QUICKNOTES', selectedIndex: 0, requestId,
    } });
    await menu.presentList('QUICKNOTES · NEW NOTE', ['We ship Friday.'], requestId,
      true, '00:05 · hold: talk · tap: record · left x2: finish');
    expect(lists).toHaveLength(paints);
    const taps = sent.length;
    menu.handleClick(); // the answer re-enabled the tap
    expect(sent).toHaveLength(taps + 1);
    await menu.presentList('QUICKNOTES · NEW NOTE', ['We ship Friday.'], requestId,
      true, '● REC 00:06 · tap: pause · left x2: finish');

    await menu.toggle();
    expect(sent[sent.length - 1]).toEqual({ kind: 'input', event: {
      containerName: 'capability-lifecycle', selectedName: 'quicknotes-finish', requestId,
    } });
    expect(menu.isOpen()).toBe(true); // 2x tap never leaves a recording unseen
    await menu.presentList('QUICKNOTES · FINISH', ['Save note', 'Keep recording', 'Discard note'],
      requestId, true);
    expect(menu.isQuickNotesLive()).toBe(false);
    await menu.toggle();
    expect(sent[sent.length - 1]).toEqual({ kind: 'input', event: {
      containerName: 'capability-lifecycle', selectedName: 'quicknotes-back', requestId,
    } });
  });

  it("an open note's AI cues, a cue and the prep notes go back through the brain (2026-10-30)", async () => {
    const { menu, sent } = rig();
    const requestId = 'voice-notes-cues';
    await menu.presentList('QUICKNOTES · NEW NOTE', ['We ship Friday.'], requestId,
      true, '00:05 · hold: talk · tap: AI cues');
    // The menu's AI cues and Prep notes: the brain opens them.
    expect(menu.sendQuickNotesMenu('cues')).toBe(true);
    expect(sent[sent.length - 1]).toEqual({ kind: 'input', event: {
      containerName: 'capability-lifecycle', selectedName: 'quicknotes-cues', requestId,
    } });
    expect(menu.sendQuickNotesMenu('prep')).toBe(true);
    expect(sent[sent.length - 1]).toMatchObject({ event: { selectedName: 'quicknotes-prep' } });

    // When AI cues are turned off on the phone, the glasses refuse the cues action while keeping Prep notes.
    const countBeforeOff = sent.length;
    await menu.presentList(
      'QUICKNOTES · NEW NOTE', ['We ship Friday.'], requestId,
      true, '00:05 · hold: talk', undefined, undefined, undefined, undefined,
      undefined, undefined, undefined, undefined, false,
    );
    expect(menu.sendQuickNotesMenu('cues')).toBe(false);
    expect(sent).toHaveLength(countBeforeOff);
    expect(menu.sendQuickNotesMenu('prep')).toBe(true);

    await menu.presentList('QUICKNOTES · AI CUES', ['Prep notes · Q3 review', 'Answer · Delivery date'],
      requestId, true, 'tap: open · left x2: back');
    expect(menu.sendQuickNotesMenu('cues')).toBe(false); // only on the note itself
    menu.handleList(click(1));
    expect(sent[sent.length - 1]).toMatchObject({ event: {
      containerName: 'capdata', selectedName: 'QUICKNOTES', selectedIndex: 1, requestId,
    } });
    await menu.presentList('QUICKNOTES · CUE', [], requestId, false, 'left x2: back');
    await menu.toggle();
    expect(sent[sent.length - 1]).toEqual({ kind: 'input', event: {
      containerName: 'capability-lifecycle', selectedName: 'quicknotes-back', requestId,
    } });
    expect(menu.isOpen()).toBe(true); // the note is still open: never Home
    await menu.presentList('QUICKNOTES · AI CUES', ['Prep notes · Q3 review', 'Answer · Delivery date'],
      requestId, true, 'tap: open · left x2: back');
    await menu.toggle();
    expect(sent[sent.length - 1]).toMatchObject({ event: { selectedName: 'quicknotes-back' } });
    expect(menu.isOpen()).toBe(true);
  });

  it('turns a held touchpad on the live note into hold events', async () => {
    const { menu, sent } = rig();
    const requestId = 'voice-notes-hold';
    await menu.presentList('QUICKNOTES · NEW NOTE', ['Hold the touchpad and speak.'], requestId,
      true, '00:00 · hold: talk · tap: record · left x2: finish');
    menu.sendQuickNotesHold('start');
    menu.sendQuickNotesHold('end');
    expect(sent.slice(-2)).toEqual([
      { kind: 'input', event: {
        containerName: 'capability-lifecycle', selectedName: 'quicknotes-hold-start', requestId,
      } },
      { kind: 'input', event: {
        containerName: 'capability-lifecycle', selectedName: 'quicknotes-hold-end', requestId,
      } },
    ]);
  });

  it('leaves QuickNotes retry after the Mac keep response is lost', async () => {
    vi.useFakeTimers();
    try {
      const { menu, listOptions, sent } = rig();
      const requestId = 'voice-notes-lost';
      await menu.presentList('QUICKNOTES · DISCARD?', ['Confirm discard', 'Keep recording'], requestId, true);
      await menu.toggle();
      const pending = sent.length;
      await menu.toggle();
      expect(sent).toHaveLength(pending); // Do not duplicate an in-flight keep.
      await vi.advanceTimersByTimeAsync(12_000);
      expect(listOptions[listOptions.length - 1]?.title).toBe('QUICKNOTES · RETRY');
      await menu.toggle();
      expect(menu.isOpen()).toBe(false);
    } finally {
      vi.useRealTimers();
    }
  });

  it.each(['text', 'native'] as const)('QuickNotes reader pages through %s input and restores the Back target', async (input) => {
    const { menu, hud, sent, lists, visibleSelection } = rig();
    // The reader is a firmware text page (2026-10-05): the presenter turns
    // its own local page first; past that edge the Mac's footer decides.
    // One local page here, consumed by the first swipe down.
    let localPages = 1;
    hud.scrollTextPage = vi.fn((direction: 'up' | 'down') => {
      if (direction === 'down' && localPages > 0) { localPages -= 1; return true; }
      return false;
    });
    await menu.openQuickNotes();
    const requestId = latestRequestId(sent);
    const picker = ['Other note', 'Long exact note'];
    await menu.presentList('QUICKNOTES', picker, requestId, true);
    menu.handleList(click(1));
    const selection = sent[sent.length - 1];
    if (!selection) throw new Error('No note selection was emitted');
    const traceId = (selection.event as { traceId: string }).traceId;
    await menu.presentList('QUICKNOTES · DETAIL', ['1/2 · Exact text', 'First page\n'], requestId, false, 'down more · 2x tap: back');
    const swipe = (event: number) => input === 'text'
      ? menu.handleScroll(event) : menu.handleList(scroll(event, 0));
    const before = sent.length;
    swipe(OsEventTypeList.SCROLL_BOTTOM_EVENT);
    swipe(OsEventTypeList.SCROLL_BOTTOM_EVENT);
    expect(sent).toHaveLength(before + 1);
    expect(sent[sent.length - 1]).toEqual({kind: 'input', event: {
      containerName: 'cappage', selectedName: 'QUICKNOTES', selectedIndex: 0,
      eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT, requestId, traceId,
    }});
    expect(await menu.presentList('QUICKNOTES · DETAIL', ['2/2 · Exact text', 'Wrong request'], 'old-request', false)).toBe(false);
    await menu.presentList('QUICKNOTES · DETAIL', ['2/2 · Exact text', 'Final page'], requestId, false, 'up previous · 2x tap: back');
    const lastPage = sent.length;
    swipe(OsEventTypeList.SCROLL_BOTTOM_EVENT);
    expect(sent).toHaveLength(lastPage);
    swipe(OsEventTypeList.SCROLL_TOP_EVENT);
    expect(sent[sent.length - 1]).toMatchObject({event: {selectedIndex: 1, traceId}});
    await menu.toggle();
    expect(lists[lists.length - 1]).toEqual(picker);
    // The archive is a firmware list: Back lands on row one (no
    // cursor-setting API), not on the note the wearer opened.
    expect(visibleSelection()).toBe(0);
    expect(sent[sent.length - 1]).toEqual({kind: 'input', event: {
      containerName: 'capability-lifecycle', selectedName: 'quicknotes-list', requestId,
    }});
    expect(await menu.presentList('QUICKNOTES · DETAIL', ['1/2 · Exact text', 'Late page'], requestId, false)).toBe(false);
    menu.handleList(click(0));
    expect(sent[sent.length - 1]).toMatchObject({event: {
      containerName: 'capdata', selectedName: 'QUICKNOTES', selectedIndex: 0, requestId,
    }});
    await menu.presentList('QUICKNOTES · NOTE', ['1/1 · Recording', 'Full transcript'], requestId, false, '2x tap: back');
    const complete = sent.length;
    swipe(OsEventTypeList.SCROLL_BOTTOM_EVENT);
    expect(sent).toHaveLength(complete);
    await menu.toggle();
    expect(lists[lists.length - 1]).toEqual(picker);
    expect(visibleSelection()).toBe(0);
  });

  it.each(['QUICKNOTES · NOTE', 'QUICKNOTES · DETAIL'])('asks the Mac nothing at the edges of a %s sent whole', async (title) => {
    // Sent whole (2026-10-15): the glasses scroll it in their own box, and
    // past its ends there is no page to ask for.
    const { menu, hud, sent } = rig();
    hud.scrollTextPage = vi.fn(() => false);
    await menu.openQuickNotes();
    const requestId = latestRequestId(sent);
    await menu.presentList('QUICKNOTES', ['Standup notes'], requestId, true);
    menu.handleList(click(0));
    const traceId = (sent[sent.length - 1]!.event as { traceId: string }).traceId;
    expect(await menu.presentList(
      title, readerRows([], 'Standup notes\nRecording · 2 transcript sections\n\nTRANSCRIPT\nWords.'),
      requestId, false, 'left x2: back', undefined, undefined, undefined, undefined, undefined,
      { id: traceId, index: 0, count: 1 },
    )).toBe(true);
    const before = sent.length;
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(menu.handleScroll(OsEventTypeList.SCROLL_TOP_EVENT)).toBe(true);
    expect(hud.scrollTextPage).toHaveBeenCalledWith('down');
    expect(sent).toHaveLength(before);
  });

  describe('the reminders list the Mac opens for a spoken request', () => {
    const list = (reminders: string) => readerRows(
      [], `Add 2 reminders from “Standup notes”\n\n${reminders}`,
    );
    const rows = '□ Email the release notes — Oct 19 at 09:00\n□ Book the retro room — Oct 23 at 09:00';
    const page = { id: 'review-abc', index: 0, count: 1 };

    it('is taken with no tap before it, and its tap reaches the Mac', async () => {
      // "create reminders from the last note", said from anywhere: no note
      // was opened by a row tap, so only a new voice generation can bring it.
      const { menu, listOptions, sent } = rig();
      const requestId = 'voice-reminders-1';
      expect(await menu.presentList(
        'QUICKNOTES · DETAIL', list(rows), requestId, true, 'tap: add 2 · left x2: back',
        undefined, undefined, undefined, undefined, undefined, page,
      )).toBe(true);
      expect(listOptions[listOptions.length - 1]).toMatchObject({
        title: 'QUICKNOTES · DETAIL', nativeTextPage: true,
      });
      menu.handleList(click(0));
      expect(sent[sent.length - 1]).toMatchObject({ event: {
        containerName: 'capdata', selectedName: 'QUICKNOTES', selectedIndex: 0, requestId,
      } });
    });

    it('tells the Mac when the wearer leaves it', async () => {
      const { menu, sent } = rig();
      const requestId = 'voice-reminders-2';
      await menu.presentList(
        'QUICKNOTES · DETAIL', list(rows), requestId, true, 'tap: add 2 · left x2: back',
        undefined, undefined, undefined, undefined, undefined, page,
      );
      await menu.toggle();
      expect(sent[sent.length - 1]).toMatchObject({ kind: 'input', event: {
        containerName: 'capability-lifecycle', requestId,
      } });
      expect(String((sent[sent.length - 1]!.event as { selectedName: string }).selectedName))
        .toMatch(/^quicknotes-(list|home)$/);
    });

    it('is still dropped when it is not a new spoken request', async () => {
      const { menu } = rig();
      // A page with no voice generation behind it answers a row tap or nothing.
      expect(await menu.presentList(
        'QUICKNOTES · DETAIL', list(rows), 'menu-request', true, 'tap: add 2 · left x2: back',
        undefined, undefined, undefined, undefined, undefined, page,
      )).toBe(false);
      // And a second frame of the spoken visit already open needs its tap too.
      expect(await menu.presentList(
        'QUICKNOTES · DETAIL', list(rows), 'voice-reminders-3', true, 'tap: add 2 · left x2: back',
        undefined, undefined, undefined, undefined, undefined, page,
      )).toBe(true);
      expect(await menu.presentList(
        'QUICKNOTES · DETAIL', list(rows), 'voice-reminders-3', true, 'tap: add 2 · left x2: back',
        undefined, undefined, undefined, undefined, undefined, page,
      )).toBe(false);
    });

    it('does not let a spoken request bring a note page', async () => {
      const { menu } = rig();
      expect(await menu.presentList(
        'QUICKNOTES · NOTE', readerRows([], 'Standup notes\n\nTRANSCRIPT\nWords.'),
        'voice-note-1', false, 'left x2: back', undefined, undefined, undefined, undefined,
        undefined, page,
      )).toBe(false);
    });
  });

  it('asks the Mac for a thread page only where its reader has one', async () => {
    const r = rig();
    const { menu, sent } = r;
    const { requestId } = await openThread(r);
    // The first page: nothing newer.
    expect(await showThread(menu, requestId, 0, 2)).toBe(true);
    sent.length = 0;
    expect(menu.handleScroll(OsEventTypeList.SCROLL_TOP_EVENT)).toBe(true);
    expect(sent).toEqual([]);
    // The last page: nothing older, whatever the footer says.
    expect(await showThread(menu, requestId, 1, 2, 'up previous · down more · tap: reply · 2x tap: back')).toBe(true);
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(sent).toEqual([]);
    // A thread frame without a reader is not paged from the old footer wording.
    expect(await menu.presentList(
      THREAD_TITLE, threadRows(0), requestId, true, 'down older · tap: reply · 2x tap: back',
    )).toBe(true);
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(menu.handleList(scroll(OsEventTypeList.SCROLL_BOTTOM_EVENT, 2))).toBe(true);
    expect(menu.handleList(scroll(OsEventTypeList.SCROLL_BOTTOM_EVENT, 2))).toBe(true);
    expect(sent).toEqual([]);
  });

  it('pages the thread back to newer messages and opens that page from its end', async () => {
    const r = rig();
    const { menu, listOptions, sent } = r;
    const { requestId } = await openThread(r);
    expect(await showThread(menu, requestId, 1, 3, 'up previous · down more · tap: reply · 2x tap: back')).toBe(true);
    expect(listOptions[listOptions.length - 1]).not.toHaveProperty('nativeTextPageFromEnd');
    sent.length = 0;
    expect(menu.handleScroll(OsEventTypeList.SCROLL_TOP_EVENT)).toBe(true);
    expect(sent).toEqual([{ kind: 'input', event: {
      containerName: 'cappage', selectedName: 'MESSAGES', selectedIndex: 1,
      eventType: OsEventTypeList.SCROLL_TOP_EVENT, requestId, traceId: THREAD_ID,
    } }]);
    // Swiping back reads on from the end of the newer page.
    expect(await showThread(menu, requestId, 0, 3)).toBe(true);
    expect(listOptions[listOptions.length - 1]).toMatchObject({
      title: THREAD_TITLE, nativeTextPage: true, nativeTextPageFromEnd: true,
    });
  });

  it('routes non-Messages data clicks as capability detail selections', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    expect(await menu.presentList(
      'PLANNING', rows(2), latestRequestId(sent), true,
    )).toBe(true);

    expect(menu.handleClick()).toBe(true);
    expect(sent[1]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capdata',
        selectedIndex: 0,
        selectedName: 'REMINDERS',
      },
    });
  });

  it('returns a Planning drill-down to the live planner instead of Home', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    await menu.presentList('PLANNING', rows(2), latestRequestId(sent), true);

    menu.handleClick();
    expect(sent[1]).toMatchObject({
      kind: 'input',
      event: { containerName: 'capdata', selectedName: 'REMINDERS', selectedIndex: 0 },
    });

    await menu.toggle();
    await vi.waitFor(() => expect(sent).toHaveLength(3));
    expect(sent[2]).toMatchObject({
      kind: 'input',
      event: { containerName: 'capmenu', selectedName: 'Reminders', selectedIndex: CAPABILITIES.indexOf('Reminders') },
    });
  });

  it('keeps setup and action lifecycle lists read-only', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    expect(await menu.presentList(
      'PLANNING · PLAN · SETUP', rows(2), latestRequestId(sent), false,
    )).toBe(true);
    expect(menu.handleClick()).toBe(true);
    expect(sent).toHaveLength(1);

    await menu.toggle();
    expect(await menu.presentLifecycle('ACTION · VERIFYING', rows(1))).toBe(true);
    expect(menu.handleClick()).toBe(true);
    expect(sent).toHaveLength(1);
  });

  it.each([
    { domain: 'calendar', phase: 'verifying', title: 'Design review', secondary: 'Checking native read-back' },
    { domain: 'calendar', phase: 'failed', title: 'Design review', secondary: 'No calendar item was changed.' },
    { domain: 'calendar', phase: 'check', title: 'Design review', secondary: 'It may have changed. Do not retry.' },
    { domain: 'calendar', phase: 'cancelled', title: 'Design review', secondary: 'No calendar item was changed.' },
    { domain: 'calendar', phase: 'not_saved', title: 'Design review', secondary: 'No calendar item was changed.' },
    { domain: 'reminders', phase: 'verifying', title: 'Buy filters', secondary: 'Checking native read-back' },
    { domain: 'reminders', phase: 'failed', title: 'Buy filters', secondary: 'No reminders item was changed.' },
    { domain: 'reminders', phase: 'check', title: 'Buy filters', secondary: 'It may have changed. Do not retry.' },
    { domain: 'reminders', phase: 'cancelled', title: 'Buy filters', secondary: 'No reminders item was changed.' },
    { domain: 'reminders', phase: 'not_saved', title: 'Buy filters', secondary: 'No reminders item was changed.' },
    { domain: 'reminders', phase: 'due', title: 'Buy filters', secondary: 'This reminder is still incomplete.' },
  ] satisfies ReadonlyArray<{
    domain: ProductivityHudModel['domain'];
    phase: ProductivityHudModel['phase'];
    title: string;
    secondary: string;
  }>)('returns $domain $phase lifecycle state to unified Planning', async (outcome) => {
    const { menu, lists, sent, operations } = rig();
    expect(await menu.presentProductivity({
      domain: outcome.domain,
      phase: outcome.phase,
      title: outcome.title,
      primary: 'Status',
      secondary: outcome.secondary,
      hint: '2x tap: Planning',
      planningAnchorUnixMs: 1_788_274_200_000,
    })).toBe(true);
    expect(operations).toEqual(['productivity']);
    expect(menu.handleClick()).toBe(true); // lifecycle pages never write

    await menu.toggle();
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    expect(lists[0]).toEqual(['Loading recent reminders…']);
    expect(sent[0]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capmenu', selectedIndex: CAPABILITIES.indexOf('Reminders'), selectedName: 'Reminders',
        planningAnchorUnixMs: 1_788_274_200_000,
      },
    });
  });

  it.each([
    { domain: 'calendar', phase: 'saved', title: 'Design review', secondary: 'Calendar read-back matched' },
    { domain: 'reminders', phase: 'saved', title: 'Buy filters', secondary: 'Native alarm set · JOAT monitoring armed.' },
    { domain: 'reminders', phase: 'monitoring', title: 'Buy filters', secondary: 'Native alarm is scheduled. JOAT will check at due time.' },
    { domain: 'reminders', phase: 'completed', title: 'Buy filters', secondary: 'Reminders read-back matched' },
  ] satisfies ReadonlyArray<{
    domain: ProductivityHudModel['domain'];
    phase: ProductivityHudModel['phase'];
    title: string;
    secondary: string;
  }>)('refreshes unified Planning at once after a verified $domain $phase outcome, keeping its receipt', async (outcome) => {
    // 2026-09-11: a saved native-model result refreshes the selected agenda
    // immediately while its receipt stays on the glass — no Loading page, no
    // wait for Back, and the anchor rides the request.
    const { menu, lists, listOptions, sent, operations } = rig();
    expect(await menu.presentProductivity({
      domain: outcome.domain,
      phase: outcome.phase,
      title: outcome.title,
      primary: 'Status',
      secondary: outcome.secondary,
      hint: '2x tap: Planning',
      planningAnchorUnixMs: 1_788_274_200_000,
    })).toBe(true);
    expect(operations).toEqual(['productivity', 'surface-feature']);
    expect(lists).toEqual([]);
    expect(sent).toHaveLength(1);
    expect(sent[0]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capmenu', selectedIndex: CAPABILITIES.indexOf('Reminders'), selectedName: 'Reminders',
        planningAnchorUnixMs: 1_788_274_200_000,
      },
    });
    expect(menu.handleClick()).toBe(true); // the retained receipt never writes
    expect(sent).toHaveLength(1);

    // The refreshed agenda lands over the receipt it was requested from.
    expect(await menu.presentList(
      'PLANNING · PLAN · AUGUST 2026', rows(2), latestRequestId(sent), true,
    )).toBe(true);
    expect(listOptions[0]).toMatchObject({
      title: 'PLANNING · PLAN · AUGUST 2026', retainProductivityReceipt: true,
    });
  });

  it('does not report a failed or superseded due paint as visible', async () => {
    const due: ProductivityHudModel = {
      domain: 'reminders', phase: 'due', title: 'Private reminder',
      primary: 'Due now', secondary: 'Still incomplete', hint: '2x tap: Planning',
      reminderDueId: '67ec97c5-a0fd-48ec-89cb-1b756ddaf87a',
      reminderDueAttemptId: 'a76b12f1-45e4-41fd-aed8-086f6b6b1954',
      reminderDueGeneration: 7,
    };
    expect(await rig(true, false).menu.presentProductivity(due)).toBe(false);

    let resolveFirst: (value: boolean) => void = () => undefined;
    const firstPaint = new Promise<boolean>((resolve) => { resolveFirst = resolve; });
    const { menu } = rig(true, [firstPaint, true]);
    const stale = menu.presentProductivity(due);
    await Promise.resolve();
    expect(await menu.presentProductivity({ ...due, reminderDueAttemptId: '9b38eafb-6fda-4d4c-bb6e-80b9365854b5' })).toBe(true);
    resolveFirst(true);
    expect(await stale).toBe(false);
  });

  it('a tap on the due page asks the Mac to complete that occurrence, once bound', async () => {
    const { menu, sent } = rig(true, true, true);
    const due: ProductivityHudModel = {
      domain: 'reminders', phase: 'due', title: 'Private reminder',
      primary: 'Due now', secondary: 'Still incomplete', hint: 'tap: complete',
      reminderDueId: '67ec97c5-a0fd-48ec-89cb-1b756ddaf87a',
      reminderDueAttemptId: 'a76b12f1-45e4-41fd-aed8-086f6b6b1954',
      reminderDueGeneration: 7,
    };
    expect(await menu.presentProductivity(due)).toBe(true);
    const before = sent.length;
    expect(menu.handleClick()).toBe(true);
    expect(sent.slice(before)).toEqual([{
      kind: 'reminder_due.complete',
      reminderDueId: due.reminderDueId,
      reminderDueAttemptId: due.reminderDueAttemptId,
      generation: 7,
    }]);
    expect(sent.slice(before).some((message) => JSON.stringify(message).includes('Private reminder'))).toBe(false);
  });

  it('a tap on any other productivity page sends nothing', async () => {
    const { menu, sent } = rig(true, true, true);
    expect(await menu.presentProductivity({
      domain: 'reminders', phase: 'failed', title: 'Buy filters',
      primary: 'Not saved', secondary: 'No reminders item was changed.', hint: '2x tap: Planning',
    })).toBe(true);
    const before = sent.length;
    expect(menu.handleClick()).toBe(true);
    expect(sent.slice(before)).toEqual([]);
  });

  it('hands a deferred due acknowledgement to the presenter without sending it early', async () => {
    const { menu, deferredProductivityVisibleCallbacks } = rig(true, true, false);
    const due: ProductivityHudModel = {
      domain: 'reminders', phase: 'due', title: 'Private reminder',
      primary: 'Due now', secondary: 'Still incomplete', hint: '2x tap: Planning',
      reminderDueId: '67ec97c5-a0fd-48ec-89cb-1b756ddaf87a',
      reminderDueAttemptId: 'a76b12f1-45e4-41fd-aed8-086f6b6b1954',
      reminderDueGeneration: 7,
    };
    let acknowledged = 0;
    expect(await menu.presentProductivity(due, () => { acknowledged += 1; })).toBe(false);
    expect(acknowledged).toBe(0);
    deferredProductivityVisibleCallbacks[0]?.();
    expect(acknowledged).toBe(1);
  });

  it('starts a deferred terminal return only after the outcome is actually visible', async () => {
    vi.useFakeTimers();
    try {
      const { menu, deferredProductivityVisibleCallbacks, sent } = rig(
        true, true, false,
      );
      expect(await menu.presentProductivity({
        domain: 'calendar',
        phase: 'not_saved',
        title: 'Unsaved Calendar probe',
        primary: 'Not saved',
        secondary: 'No calendar item was changed.',
        hint: 'Back to Planning: left x2 · auto in 5s',
        planningAnchorUnixMs: 1_788_274_200_000,
      })).toBe(false);

      await vi.advanceTimersByTimeAsync(10_000);
      expect(sent).toEqual([]);

      deferredProductivityVisibleCallbacks[0]?.();
      await vi.advanceTimersByTimeAsync(4_999);
      expect(sent).toEqual([]);
      await vi.advanceTimersByTimeAsync(1);
      expect(sent).toHaveLength(1);
      expect(sent[0]).toMatchObject({
        kind: 'input',
        event: {
          containerName: 'capmenu',
          selectedName: 'Reminders',
          planningAnchorUnixMs: 1_788_274_200_000,
        },
      });
    } finally {
      vi.useRealTimers();
    }
  });

  it.each([
    { domain: 'calendar', phase: 'saved' },
    { domain: 'reminders', phase: 'saved' },
    { domain: 'reminders', phase: 'monitoring' },
    { domain: 'reminders', phase: 'completed' },
  ] satisfies ReadonlyArray<{
    domain: ProductivityHudModel['domain'];
    phase: ProductivityHudModel['phase'];
  }>)('returns a verified $domain $phase to its anchored Planning day at once', async (outcome) => {
    // A verified outcome needs no reading time before the agenda: the
    // receipt stays while the anchored refresh is requested immediately,
    // and no second return fires behind it.
    vi.useFakeTimers();
    try {
      const { menu, sent } = rig();
      const planningAnchorUnixMs = 1_788_274_200_000;
      await menu.presentProductivity({
        ...outcome,
        title: 'Native-backed item',
        primary: 'Outcome recorded',
        secondary: 'Read-back complete',
        hint: '2x tap: Planning',
        planningAnchorUnixMs,
      });

      expect(sent).toHaveLength(1);
      expect(sent[0]).toMatchObject({
        kind: 'input',
        event: {
          containerName: 'capmenu',
          selectedIndex: CAPABILITIES.indexOf('Reminders'),
          selectedName: 'Reminders',
          planningAnchorUnixMs,
        },
      });

      await vi.advanceTimersByTimeAsync(5_000);
      expect(sent).toHaveLength(1);
    } finally {
      vi.useRealTimers();
    }
  });

  it.each([
    { domain: 'calendar', phase: 'failed' },
    { domain: 'calendar', phase: 'check' },
    { domain: 'calendar', phase: 'cancelled' },
    { domain: 'calendar', phase: 'not_saved' },
    { domain: 'reminders', phase: 'failed' },
    { domain: 'reminders', phase: 'check' },
    { domain: 'reminders', phase: 'cancelled' },
    { domain: 'reminders', phase: 'not_saved' },
  ] satisfies ReadonlyArray<{
    domain: ProductivityHudModel['domain'];
    phase: ProductivityHudModel['phase'];
  }>)('returns terminal $domain $phase to its anchored Planning day after a readable outcome', async (outcome) => {
    vi.useFakeTimers();
    try {
      const { menu, sent } = rig();
      const planningAnchorUnixMs = 1_788_274_200_000;
      await menu.presentProductivity({
        ...outcome,
        title: 'Native-backed item',
        primary: 'Outcome recorded',
        secondary: 'Read-back complete',
        hint: 'Planning in 5s · left x2 now',
        planningAnchorUnixMs,
      });

      await vi.advanceTimersByTimeAsync(4_999);
      expect(sent).toEqual([]);

      await vi.advanceTimersByTimeAsync(1);
      expect(sent).toHaveLength(1);
      expect(sent[0]).toMatchObject({
        kind: 'input',
        event: {
          containerName: 'capmenu',
          selectedIndex: CAPABILITIES.indexOf('Reminders'),
          selectedName: 'Reminders',
          planningAnchorUnixMs,
        },
      });
    } finally {
      vi.useRealTimers();
    }
  });

  it('contextual Planning preserves the current safe-write day anchor', async () => {
    // The anchored outcome still on the glass is what the contextual escape
    // must carry. A verified save no longer waits here (it refreshes Planning
    // at once, anchor included — pinned above); a write in flight does.
    const { menu, lists, sent } = rig();
    expect(await menu.presentProductivity({
      domain: 'reminders',
      phase: 'verifying',
      title: 'Prepare report',
      primary: 'Verifying',
      secondary: 'Checking native read-back',
      hint: 'Back: left x2 to Planning',
      planningAnchorUnixMs: 1_788_274_200_000,
    })).toBe(true);

    await menu.openPlanning();

    expect(lists).toEqual([['Loading recent reminders…']]);
    expect(sent).toHaveLength(1);
    expect(sent[0]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capmenu',
        selectedIndex: CAPABILITIES.indexOf('Reminders'),
        selectedName: 'Reminders',
        planningAnchorUnixMs: 1_788_274_200_000,
      },
    });
  });

  it('keeps an independently verified reminder visible as monitoring over the reloaded agenda', async () => {
    // 2026-09-11: the bridge verified the Reminder and the Mac persisted its
    // monitor, so Planning is reloaded now (anchor included, receipt kept)
    // and the monitoring fact is shown over that agenda once it lands.
    vi.useFakeTimers();
    try {
      const { menu, productivities, lists, listOptions, sent } = rig();
      const planningAnchorUnixMs = 1_788_274_200_000;
      await menu.presentProductivity({
        domain: 'reminders',
        phase: 'saved',
        title: 'Buy filters',
        primary: 'Saved and verified',
        secondary: 'Reminders read-back matched',
        hint: 'Monitoring next · 2x tap: Planning',
        planningAnchorUnixMs,
        monitoringArmed: true,
      });

      expect(productivities).toHaveLength(1);
      expect(lists).toEqual([]);
      expect(sent).toHaveLength(1);
      expect(sent[0]).toMatchObject({
        kind: 'input',
        event: { containerName: 'capmenu', selectedName: 'Reminders', planningAnchorUnixMs },
      });

      // The monitoring receipt waits for the agenda, not for a clock.
      await vi.advanceTimersByTimeAsync(5_000);
      expect(productivities).toHaveLength(1);

      expect(await menu.presentList(
        'PLANNING · PLAN · AUGUST 2026', rows(2), latestRequestId(sent), true,
      )).toBe(true);
      expect(listOptions[0]).toMatchObject({ retainProductivityReceipt: true });
      await vi.advanceTimersByTimeAsync(4_999);
      expect(productivities).toHaveLength(1);

      await vi.advanceTimersByTimeAsync(1);
      expect(productivities).toHaveLength(2);
      expect(productivities[1]).toMatchObject({
        domain: 'reminders',
        phase: 'monitoring',
        title: 'Buy filters',
        primary: 'Monitoring armed',
        secondary: 'Native alarm is scheduled. JOAT will check at due time.',
        hint: '2x tap: back',
        planningAnchorUnixMs,
      });

      // The receipt rides over the agenda already shown: nothing is
      // requested or reloaded again.
      await vi.advanceTimersByTimeAsync(5_000);
      expect(sent).toHaveLength(1);
      expect(lists).toHaveLength(1);
    } finally {
      vi.useRealTimers();
    }
  });

  it('cancels the local monitoring transition when the wearer returns to Planning early', async () => {
    vi.useFakeTimers();
    try {
      const { menu, productivities, sent } = rig();
      await menu.presentProductivity({
        domain: 'reminders',
        phase: 'saved',
        title: 'Buy filters',
        primary: 'Saved and verified',
        secondary: 'Native alarm set · JOAT monitoring armed.',
        hint: 'Monitoring next · 2x tap: Planning',
        planningAnchorUnixMs: 1_788_274_200_000,
        monitoringArmed: true,
      });

      await menu.toggle();
      expect(sent).toHaveLength(1);
      await vi.advanceTimersByTimeAsync(5_000);

      expect(productivities).toHaveLength(1);
      expect(sent).toHaveLength(1);
    } finally {
      vi.useRealTimers();
    }
  });

  it('does not abandon a newer due reminder when replacing a terminal outcome', async () => {
    vi.useFakeTimers();
    try {
      const { menu, sent } = rig();
      await menu.presentProductivity({
        domain: 'reminders',
        phase: 'saved',
        title: 'Buy filters',
        primary: 'Saved and verified',
        secondary: 'Native alarm set · JOAT monitoring armed.',
        hint: 'Planning in 5s · left x2 now',
        planningAnchorUnixMs: 1_788_274_200_000,
        monitoringArmed: true,
      });
      // The verified save asked for its anchored agenda at once.
      expect(sent).toHaveLength(1);
      const refresh = latestRequestId(sent);
      await menu.presentProductivity({
        domain: 'reminders',
        phase: 'due',
        title: 'Buy filters',
        primary: 'Due now',
        secondary: 'This reminder is still incomplete.',
        hint: '2x tap: Planning',
        planningAnchorUnixMs: 1_788_274_200_000,
      });

      // The due page stays: no return fires behind it, and the agenda the
      // save requested can no longer paint over it.
      await vi.advanceTimersByTimeAsync(5_000);
      expect(sent).toHaveLength(1);
      expect(await menu.presentList('PLANNING · PLAN · AUGUST 2026', rows(2), refresh, true)).toBe(false);
    } finally {
      vi.useRealTimers();
    }
  });

  it('falls back to generic Planning when a stale outcome has an invalid anchor', async () => {
    const { menu, sent } = rig();
    await menu.presentProductivity({
      domain: 'reminders',
      phase: 'due',
      title: 'Buy filters',
      primary: 'Due now',
      secondary: 'This reminder is still incomplete.',
      hint: '2x tap: Planning',
      planningAnchorUnixMs: Number.NaN,
    });

    await menu.toggle();
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const event = sent[0]?.event as Record<string, unknown>;
    expect(event).toMatchObject({
      containerName: 'capmenu', selectedName: 'Reminders',
    });
    expect(event).not.toHaveProperty('planningAnchorUnixMs');
  });

  it('the armed reply instructions cannot be reinterpreted as message rows', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const requestId = latestRequestId(sent);
    expect(await menu.presentList('MESSAGES', rows(3), requestId, true)).toBe(true);
    menu.handleClick();
    expect(sent).toHaveLength(2);

    expect(await menu.presentList(
      'MESSAGES · REPLY', rows(2), requestId, false,
    )).toBe(true);
    expect(menu.handleClick()).toBe(true);
    expect(sent).toHaveLength(2); // no second/stale conversation selection
  });

  it('walks Messages detail back to its cached conversation list, then Home', async () => {
    const { menu, lists, sent, defaultsCount } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const requestId = latestRequestId(sent);
    const conversationRows = ['New message · voice recipient + text', '[now] Casey · Good morning'];
    expect(await menu.presentList('MESSAGES', conversationRows, requestId, true)).toBe(true);
    menu.handleList(click(1));
    const selectionId = (sent[1]!.event as { traceId: string }).traceId;
    expect(sent).toHaveLength(2);
    expect(await menu.presentList(
      'MESSAGES · CONVERSATION', ['Casey · Good morning', 'Say reply saying …'], requestId, false,
    )).toBe(true);

    await menu.toggle();
    expect(lists[lists.length - 1]).toEqual(conversationRows);
    expect(defaultsCount()).toBe(0);
    expect(sent[2]).toEqual({
      kind: 'input',
      event: { containerName: 'capability-lifecycle', selectedName: 'messages-list', requestId, traceId: selectionId },
    });

    await menu.toggle();
    expect(menu.isOpen()).toBe(false);
    expect(defaultsCount()).toBe(1);
    expect(sent[3]).toEqual({
      kind: 'input',
      event: { containerName: 'capability-lifecycle', selectedName: 'messages-home', requestId, traceId: selectionId },
    });
  });

  it('News opens as a firmware list, reads an article on a text page, and returns to the list', async () => {
    const rebuilds: RebuildPageContainer[] = [];
    const sent: Array<Record<string, unknown>> = [];
    const client = {
      require: () => ({
        textContainerUpgrade: async () => true,
        rebuildPageContainer: async (page: RebuildPageContainer) => { rebuilds.push(page); return true; },
      }),
    } as unknown as BridgeClient;
    const hud = new HudPresenter(client, new HudPageBuilder(), {
      paint: async () => true,
      paintExact: async (_frame: HudVisualFrame, current: () => boolean) => current(),
      forgetPage: () => undefined,
      whenIdle: async () => true,
      withPageTransition: async (replace: () => Promise<boolean>) => replace(),
    } as never);
    const link = { send: (message: Record<string, unknown>) => {
      const event = message.event as { containerName?: string; selectedName?: string } | undefined;
      if (event?.containerName === 'capability-lifecycle'
        && event.selectedName?.startsWith('surface-')) return;
      sent.push(message);
    } } as unknown as MacLink;
    const menu = new CapabilityMenu(hud, new Settings(), link);
    hud.rail.accept({ kind: 'hud.panel', tab: 'news', revision: 7, rows: ['Story 01', 'Story 02'] });
    await menu.openPanelTab('news');
    expect(rebuilds[rebuilds.length - 1]?.listObject?.length ?? 0).toBe(1);
    menu.handleList(click(1));
    expect(sent).toHaveLength(1);
    expect(sent[0]?.event).toMatchObject({
      containerName: 'capdata', selectedName: 'NEWS', selectedIndex: 1, requestId: 'panel-news-7',
    });
    expect(await menu.presentList(
      'NEWS · ARTICLE', ['1/1 · Story 02', 'Complete synthetic article.'], 'panel-news-7', false,
    )).toBe(true);
    const article = rebuilds[rebuilds.length - 1];
    expect(article?.listObject?.length ?? 0).toBe(0);
    expect(article?.textObject?.map((c) => c.containerName)).toEqual(['status', 'main', 'hint']);

    await menu.toggle();
    expect(rebuilds[rebuilds.length - 1]?.listObject?.length ?? 0).toBe(1);
    expect(hud.exportBackgroundState().surface).toMatchObject({
      kind: 'list', options: { title: 'NEWS', nativeFirmwareList: true },
    });
    menu.handleList(clickRow0());
    expect(sent).toHaveLength(2);
    expect(sent[1]?.event).toMatchObject({
      containerName: 'capdata', selectedName: 'NEWS', selectedIndex: 0, requestId: 'panel-news-7',
    });
    menu.releaseToLiveSession();
  });

  it('double-tap from the Messages root returns Home and clears Mac-private Messages state', async () => {
    const { menu, sent, defaultsCount } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    await menu.toggle();          // back
    expect(menu.isOpen()).toBe(false);
    expect(defaultsCount()).toBe(1);
    expect(sent).toHaveLength(2);
    expect(sent[1]).toEqual({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'messages-home',
      },
    });
  });


  it('rejects a delayed capability response after the wearer returns home', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const requestId = latestRequestId(sent);
    expect(await menu.presentList('MESSAGES', rows(1), requestId, true)).toBe(true);
    await menu.toggle();
    expect(await menu.presentList('MESSAGES', rows(1), requestId, true)).toBe(false);
  });

  it('accepts only the newest capability response, including its setup suffix', async () => {
    const { menu, sent } = rig();
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const oldRequest = latestRequestId(sent);
    await menu.toggle(); // back: data -> Home (also retires reply consent)
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders')); // Reminders, a NEW generation
    await vi.waitFor(() => expect(sent).toHaveLength(3));
    const newRequest = latestRequestId(sent);

    expect(newRequest).not.toBe(oldRequest);
    expect(await menu.presentList('MESSAGES', rows(1), oldRequest, true)).toBe(false);
    expect(await menu.presentList('PLANNING', rows(1), oldRequest, true)).toBe(false);
    expect(await menu.presentList('PLANNING', rows(1), newRequest, true)).toBe(true);
    expect(await menu.presentList(
      'PLANNING · PLAN · SETUP', rows(1), newRequest, false,
    )).toBe(true);
  });

  it('does not expose settings controls when their focus page fails to paint', async () => {
    const { menu, sent, defaultsCount } = rig(false);

    await menu.openSettings();

    expect(menu.isOpen()).toBe(false);
    expect(menu.handleList(clickRow0())).toBe(false);
    expect(sent).toEqual([]);
    expect(defaultsCount()).toBe(1);
  });

  it('closes instead of entering an invisible scrolled capability after a paint failure', async () => {
    const { menu, defaultsCount } = rig(false);
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Activity')); // via the firmware menu
    await vi.waitFor(() => expect(menu.isOpen()).toBe(false));

    expect(defaultsCount()).toBe(1);
    expect(menu.handleClick()).toBe(false);
  });

  it('does not request Mac data when the loading page fails to paint', async () => {
    const { menu, sent, defaultsCount } = rig(false);
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(menu.isOpen()).toBe(false));

    expect(sent).toEqual([]);
    expect(defaultsCount()).toBe(1);
  });

  it('does not activate response rows until their complete frame paints', async () => {
    let finishResponsePaint: ((shown: boolean) => void) | undefined;
    const responsePaint = new Promise<boolean>((resolve) => {
      finishResponsePaint = resolve;
    });
    const { menu, sent, lists, defaultsCount } = rig([true, responsePaint]);
    await menu.openFromContextualMenu(0); // Messages
    await vi.waitFor(() => expect(sent).toHaveLength(1));

    const presenting = menu.presentList(
      'MESSAGES', rows(3), latestRequestId(sent), true,
    );
    await vi.waitFor(() => expect(lists).toHaveLength(2));

    expect(menu.handleClick()).toBe(true);
    expect(sent).toHaveLength(1); // no capdata selection while pixels are pending

    finishResponsePaint?.(false);
    expect(await presenting).toBe(true);
    expect(menu.isOpen()).toBe(false);
    expect(menu.handleClick()).toBe(false);
    expect(defaultsCount()).toBe(1);
  });

  it('Settings is phone guidance on a firmware list: no local choice, no Mac action, only Back', async () => {
    // 2026-09-11: listening policy and reconnect belong to the phone's
    // controls. The glasses' Settings slot is a cached firmware menu link, so
    // a scroll or press on any old row index must apply nothing and send
    // nothing; the page is consumed locally until Back.
    const { menu, lists, listOptions, sent } = rig();
    await menu.openSettings(); // contextual-menu item
    expect(lists[0]).toEqual([
      'Manage listening and Mac connections',
      'in JOAT’s phone controls in Even Hub.',
    ]);
    expect(listOptions[0]).toEqual({
      title: 'PHONE CONTROLS',
      hint: '2x tap: back',
      selectable: false,
      nativeFirmwareList: true,
    });
    expect(menu.isOpen()).toBe(true);
    expect(menu.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT)).toBe(true);
    expect(menu.handleClick()).toBe(true); // the row that used to apply "Mac decides"
    expect(menu.handleList(click(1))).toBe(true);
    expect(sent).toEqual([]);
    expect(menu.isOpen()).toBe(true);
    await menu.toggle();
    expect(menu.isOpen()).toBe(false);
  });

  it('adopts a Mac voice generation so speech paints without a menu tap', async () => {
    const { menu, lists, listOptions } = rig();
    // Menu fully closed — the Mac answers "JOAT, show my messages".
    const painted = await menu.presentList(
      'MESSAGES', ['[2m] \u25cf Casey \u00b7 Send the mockups?'], 'voice-abc123', true, 'tap: select',
    );
    expect(painted).toBe(true);
    expect(lists[lists.length - 1]).toEqual(['[2m] \u25cf Casey \u00b7 Send the mockups?']);
    expect(listOptions[listOptions.length - 1]?.title).toBe('MESSAGES');
    // The adopted generation answers follow-up pages too (same voice id).
    const detail = await menu.presentList(
      'MESSAGES \u00b7 CONVERSATION', ['Latest messages \u2014 down for older', 'Casey \u00b7 hi'],
      'voice-abc123', true,
    );
    expect(detail).toBe(true);
  });

  it('binds a conversational Terminal visit and rejects its frames after Home', async () => {
    const { menu, hud } = rig();
    const shown = vi.fn(async () => true);
    hud.showTerminal = shown;
    await menu.presentList('MESSAGES', ['Choose a conversation'], 'voice-messages', true);
    expect(await menu.presentList('AGENT TERMINAL', ['Opening Claude…'], 'voice-terminal')).toBe(true);
    const model = { state: 'ready' as const, focus: 'Claude · ready', lanes: ['Claude · ready'], activity: 'Ready' };
    const binding = { requestId: 'voice-terminal', selectionId: 'voice-terminal' };
    expect(await menu.presentTerminalOpening(model, binding, () => true)).toBe(true);
    expect(shown).toHaveBeenCalledTimes(1);
    menu.retireTerminalOpening();
    expect(await menu.presentTerminalOpening(model, binding, () => true)).toBe(false);
    expect(shown).toHaveBeenCalledTimes(1);
  });

  it('returns a direct terminal conversation to agent choices and rejects late old frames', async () => {
    const { menu, hud, sent } = rig();
    hud.showTerminal = vi.fn(async () => true);
    await menu.presentList('AGENT TERMINAL', ['Opening Claude…'], 'voice-terminal-back');
    const model = { state: 'ready' as const, focus: 'Claude · ready', lanes: ['Claude · ready'], activity: 'Reply' };
    const binding = { requestId: 'voice-terminal-back', selectionId: 'voice-terminal-back' };
    expect(await menu.presentTerminalOpening(model, binding, () => true)).toBe(true);
    await menu.toggle();
    expect(sent.some((message: any) => message.event?.containerName === 'capmenu'
      && message.event?.selectedName === 'Agent Terminal')).toBe(true);
    expect(await menu.presentTerminalOpening(model, binding, () => true)).toBe(false);
  });

  it('offers retry if a conversational Terminal frame never paints', async () => {
    vi.useFakeTimers();
    try {
      const { menu, hud, lists } = rig();
      hud.showTerminal = vi.fn(async () => false);
      await menu.presentList('AGENT TERMINAL', ['Opening Claude…'], 'voice-lost-terminal');
      await menu.presentTerminalOpening({ state: 'ready',
        focus: 'Claude · ready', lanes: ['Claude · ready'], activity: 'Ready' },
      { requestId: 'voice-lost-terminal', selectionId: 'voice-lost-terminal' }, () => true);
      await vi.advanceTimersByTimeAsync(15_000);
      expect(lists[lists.length - 1]?.join(' ')).toContain('retry');
    } finally { vi.useRealTimers(); }
  });

  it('releases to a live session without painting Overview between updates', async () => {
    const { menu, defaultsCount } = rig();
    await menu.presentList('AGENT TERMINAL', ['Claude · idle'], 'voice-terminal-live', true);
    menu.releaseToLiveSession();
    menu.releaseToLiveSession();
    expect(menu.isOpen()).toBe(false);
    expect(defaultsCount()).toBe(0);
  });

  it('still drops an unsolicited list without the voice prefix', async () => {
    const { menu, lists } = rig();
    const painted = await menu.presentList('MESSAGES', ['row'], 'hud-request-999', true);
    expect(painted).toBe(false);
    expect(lists).toHaveLength(0);
  });

  it('double-tap from Settings is back to Home, not deeper', async () => {
    const { menu, defaultsCount } = rig();
    await menu.openFromContextualMenu(CAPABILITIES.indexOf('Settings'));
    expect(menu.isOpen()).toBe(true);
    await menu.toggle();
    expect(menu.isOpen()).toBe(false);
    expect(defaultsCount()).toBe(1);
  });
});

describe('queued conversational Terminal prelude ownership', () => {
  function queuedPrelude(menu: CapabilityMenu, requestId: string): () => Promise<boolean> {
    const current = menu.captureTerminalPreludeGuard();
    return async () => current()
      ? menu.presentList('AGENT TERMINAL', ['Opening hermes…'], requestId, false, '2x tap: back')
      : false;
  }

  const ready = {
    state: 'ready' as const,
    focus: 'Hermes · ready', lanes: ['Hermes · ready'], activity: 'Ready',
  };

  it('drops a prelude received before Home but dispatched afterward, without opening its queued ready frame', async () => {
    const { menu, hud, lists } = rig();
    hud.showTerminal = vi.fn(async () => true);
    await menu.presentList('MESSAGES', ['Choose a conversation'], 'voice-old-messages', true);
    const dispatch = queuedPrelude(menu, 'voice-queued-terminal');
    await menu.toggle();
    expect(menu.isOpen()).toBe(false);
    const before = lists.length;

    expect(await dispatch()).toBe(false);
    expect(lists).toHaveLength(before);
    expect(await menu.presentTerminalOpening(ready, {
      requestId: 'voice-queued-terminal', selectionId: 'voice-queued-terminal',
    }, () => true)).toBe(false);
    expect(hud.showTerminal).not.toHaveBeenCalled();
    expect(menu.isOpen()).toBe(false);
  });

  it('keeps a newly chosen capability when an older prelude leaves the downlink queue', async () => {
    const { menu, hud, lists, listOptions } = rig();
    hud.showTerminal = vi.fn(async () => true);
    const dispatch = queuedPrelude(menu, 'voice-before-quicknotes');
    await menu.openQuickNotes();
    const before = lists.length;

    expect(await dispatch()).toBe(false);
    expect(lists).toHaveLength(before);
    expect(listOptions[listOptions.length - 1]?.title).toBe('QUICKNOTES');
    expect(await menu.presentTerminalOpening(ready, {
      requestId: 'voice-before-quicknotes', selectionId: 'voice-before-quicknotes',
    }, () => true)).toBe(false);
    expect(hud.showTerminal).not.toHaveBeenCalled();
    await menu.toggle();
  });

  it('retires a queued prelude on disconnect even before any Terminal binding exists', async () => {
    const { menu, hud, lists, sent } = rig();
    hud.showTerminal = vi.fn(async () => true);
    const dispatch = queuedPrelude(menu, 'voice-before-disconnect');
    menu.retireTerminalOpening(false);

    expect(await dispatch()).toBe(false);
    expect(lists).toHaveLength(0);
    expect(sent).toHaveLength(0);
    expect(await menu.presentTerminalOpening(ready, {
      requestId: 'voice-before-disconnect', selectionId: 'voice-before-disconnect',
    }, () => true)).toBe(false);
    expect(hud.showTerminal).not.toHaveBeenCalled();
  });

  it('admits a current prelude once before adoption and accepts its normal bound ready frame', async () => {
    const { menu, hud, lists } = rig();
    hud.showTerminal = vi.fn(async () => true);
    await menu.presentList('MESSAGES', ['Choose a conversation'], 'voice-current-messages', true);
    const dispatch = queuedPrelude(menu, 'voice-current-terminal');

    expect(await dispatch()).toBe(true);
    expect(lists[lists.length - 1]).toEqual(['Opening hermes…']);
    expect(await menu.presentTerminalOpening(ready, {
      requestId: 'voice-current-terminal', selectionId: 'voice-current-terminal',
    }, () => true)).toBe(true);
    expect(hud.showTerminal).toHaveBeenCalledTimes(1);
    expect(menu.isOpen()).toBe(false);
  });

  it('accepts two legitimate queued preludes in order without adoption retiring the later arrival', async () => {
    const { menu, hud, lists } = rig();
    hud.showTerminal = vi.fn(async () => true);
    const first = queuedPrelude(menu, 'voice-queued-first');
    const second = queuedPrelude(menu, 'voice-queued-second');

    expect(await first()).toBe(true);
    expect(await menu.presentTerminalOpening(ready, {
      requestId: 'voice-queued-first', selectionId: 'voice-queued-first',
    }, () => true)).toBe(true);
    expect(await second()).toBe(true);
    expect(await menu.presentTerminalOpening(ready, {
      requestId: 'voice-queued-second', selectionId: 'voice-queued-second',
    }, () => true)).toBe(true);
    expect(lists).toEqual([['Opening hermes…'], ['Opening hermes…']]);
    expect(hud.showTerminal).toHaveBeenCalledTimes(2);
  });

  it('Home retires both queued preludes, including the one not yet dispatched', async () => {
    const { menu, hud, lists } = rig();
    hud.showTerminal = vi.fn(async () => true);
    await menu.presentList('MESSAGES', ['Choose a conversation'], 'voice-before-both', true);
    const first = queuedPrelude(menu, 'voice-retired-first');
    const second = queuedPrelude(menu, 'voice-retired-second');
    await menu.toggle();
    const before = lists.length;

    expect(await first()).toBe(false);
    expect(await second()).toBe(false);
    expect(lists).toHaveLength(before);
    for (const requestId of ['voice-retired-first', 'voice-retired-second']) {
      expect(await menu.presentTerminalOpening(ready, {
        requestId, selectionId: requestId,
      }, () => true)).toBe(false);
    }
    expect(hud.showTerminal).not.toHaveBeenCalled();
    expect(menu.isOpen()).toBe(false);
  });

  it('keeps a queued prelude current across an ordinary incoming live-frame handoff', async () => {
    const { menu, hud } = rig();
    hud.showTerminal = vi.fn(async () => true);
    const dispatch = queuedPrelude(menu, 'voice-after-incoming-frame');
    menu.releaseToLiveSession();

    expect(await dispatch()).toBe(true);
    expect(await menu.presentTerminalOpening(ready, {
      requestId: 'voice-after-incoming-frame', selectionId: 'voice-after-incoming-frame',
    }, () => true)).toBe(true);
    expect(hud.showTerminal).toHaveBeenCalledTimes(1);
  });
});

describe('Phone-first capmenu routing & opt-in prepareMacHandoffPage / openOnMac', () => {
  it('routes Messages, Agent Terminal, and Activity directly as capmenu on the connected brain without intercepting or switching sockets', async () => {
    const { menu, lists, sent, surfaceEvents } = rig();

    for (const name of ['Messages', 'Agent Terminal', 'Activity', 'Mail'] as const) {
      await menu.openFromContextualMenu(CAPABILITIES.indexOf(name));
      expect(lists[lists.length - 1]).toEqual([`Loading recent ${name.toLowerCase()}…`]);
      expect(sent[sent.length - 1]?.event).toMatchObject({
        containerName: 'capmenu',
        eventType: 0,
        selectedIndex: CAPABILITIES.indexOf(name),
        selectedName: name,
      });
    }
    expect(
      surfaceEvents.filter((ev) => (ev.event as { selectedName?: string } | undefined)?.selectedName === 'surface-feature'),
    ).toHaveLength(4);
  });

  it('prepareMacHandoffPage + openOnMac paints once and avoids a duplicate Loading rebuild', async () => {
    const { menu, lists, listOptions, sent } = rig();
    expect(await menu.prepareMacHandoffPage('Messages')).toBe(true);
    expect(lists).toEqual([['Opening Messages on your Mac…']]);
    expect(listOptions[0]).toEqual({
      title: 'MESSAGES',
      hint: '2x tap: back',
      selectable: false,
      nativeFirmwareList: true,
    });
    expect(menu.isOpen()).toBe(true);
    expect(menu.isAwaitingResponse()).toBe(false);
    expect(sent).toHaveLength(0);

    await menu.openOnMac('Messages');
    // Still only ONE showList paint before the Mac's real MESSAGES list arrives!
    expect(lists).toHaveLength(1);
    expect(menu.isAwaitingResponse()).toBe(true);
    expect(sent).toHaveLength(1);
    const requestId = latestRequestId(sent);
    expect(sent[0]?.event).toMatchObject({
      containerName: 'capmenu',
      eventType: 0,
      selectedIndex: CAPABILITIES.indexOf('Messages'),
      selectedName: 'Messages',
      requestId,
    });

    expect(await menu.presentList('MESSAGES', ['Casey · Hey'], requestId, true)).toBe(true);
    expect(lists).toEqual([
      ['Opening Messages on your Mac…'],
      ['Casey · Hey'],
    ]);
  });

  it('openOnMac ALWAYS sends capmenu and binds Agent Terminal even when showList returns false', async () => {
    // Case 1: direct openOnMac when showList returns false
    const direct = rig([false, true]);
    direct.hud.showTerminal = vi.fn(async () => true);
    await direct.menu.openOnMac('Agent Terminal');

    expect(direct.sent).toHaveLength(1);
    const directReqId = latestRequestId(direct.sent);
    expect(direct.sent[0]?.event).toMatchObject({
      containerName: 'capmenu',
      eventType: 0,
      selectedIndex: CAPABILITIES.indexOf('Agent Terminal'),
      selectedName: 'Agent Terminal',
      requestId: directReqId,
    });
    expect(direct.menu.isOpen()).toBe(true);
    expect(direct.menu.isAwaitingResponse()).toBe(true);
    expect(await direct.menu.presentTerminalOpening(
      { state: 'ready', focus: 'Claude · ready', lanes: ['Claude · ready'], activity: 'Ready' },
      { requestId: directReqId, selectionId: directReqId },
      () => true,
    )).toBe(true);

    // Case 2: prepareMacHandoffPage returns false from showList, then openOnMac still sends capmenu with zero extra showList
    const prepared = rig([false, true]);
    expect(await prepared.menu.prepareMacHandoffPage('Messages')).toBe(false);
    expect(prepared.lists).toHaveLength(1);
    await prepared.menu.openOnMac('Messages');
    expect(prepared.lists).toHaveLength(1);
    expect(prepared.sent).toHaveLength(1);
    const msgReqId = latestRequestId(prepared.sent);
    expect(prepared.sent[0]?.event).toMatchObject({
      containerName: 'capmenu',
      selectedName: 'Messages',
      requestId: msgReqId,
    });
    expect(await prepared.menu.presentList('MESSAGES', ['Sam · Ready'], msgReqId, true)).toBe(true);
    expect(prepared.lists[1]).toEqual(['Sam · Ready']);
  });

  it('saved QuickNote reader routes tap-and-hold menu Add to note / Create reminders and preserves 2x-tap back to QUICKNOTES list', async () => {
    const r = rig();
    await r.menu.openQuickNotes();
    const reqId = latestRequestId(r.sent);
    expect(await r.menu.presentList(
      'QUICKNOTES',
      ['+ Create new note', '[2m] ● Grocery List'],
      reqId,
      true,
      'tap: open · 2x tap: back',
    )).toBe(true);

    // Select saved note row 1 -> opens QUICKNOTES · NOTE (read-only, non-selectable so tap does not hijack)
    r.menu.handleList({
      eventType: OsEventTypeList.CLICK_EVENT,
      currentSelectItemIndex: 1,
    } as never);
    expect(await r.menu.presentList(
      'QUICKNOTES · NOTE',
      ['Grocery List\n\nMilk and eggs'],
      reqId,
      false,
      '2x tap: back',
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      { id: 'note-trace-1', index: 0, count: 1 },
      undefined,
      undefined,
      undefined,
      true,
    )).toBe(true);

    // Tap-and-hold menu: Add to note sends quicknotes-add; Create reminders sends quicknotes-reminders
    const beforeMenu = r.sent.length;
    expect(r.menu.sendQuickNotesSavedMenu('add')).toBe(true);
    expect(r.menu.sendQuickNotesSavedMenu('reminders')).toBe(true);
    expect(r.sent.slice(beforeMenu)).toEqual([
      {
        kind: 'input',
        event: {
          containerName: 'capability-lifecycle',
          selectedName: 'quicknotes-add',
          requestId: reqId,
        },
      },
      {
        kind: 'input',
        event: {
          containerName: 'capability-lifecycle',
          selectedName: 'quicknotes-reminders',
          requestId: reqId,
        },
      },
    ]);

    // Brain opens QUICKNOTES · REMINDERS checklist -> 2x-tap sends quicknotes-back -> reopens QUICKNOTES · NOTE
    expect(await r.menu.presentList(
      'QUICKNOTES · REMINDERS',
      ['✓ Add reminder', '[✓] Sun 10:00 AM · Buy milk', 'Cancel'],
      reqId,
      true,
      'tap: choose · 2x tap: back',
    )).toBe(true);
    const sentBeforeBack = r.sent.length;
    await r.menu.toggle();
    expect(r.sent.slice(sentBeforeBack)).toContainEqual({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'quicknotes-back',
        requestId: reqId,
      },
    });
    expect(await r.menu.presentList(
      'QUICKNOTES · NOTE',
      ['Grocery List\n\nMilk and eggs'],
      reqId,
      false,
      '2x tap: back',
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      { id: 'note-trace-1', index: 0, count: 1 },
    )).toBe(true);

    // Second 2x-tap on QUICKNOTES · NOTE returns to QUICKNOTES list (not Home!)
    const sentBeforeListReturn = r.sent.length;
    await r.menu.toggle();
    expect(r.menu.isOpen()).toBe(true);
    expect(r.listOptions[r.listOptions.length - 1]?.title).toBe('QUICKNOTES');
    expect(r.sent.slice(sentBeforeListReturn)).toContainEqual({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'quicknotes-list',
        requestId: reqId,
      },
    });
  });

  it('REMINDERS · ACTIONS honors planningNavigation so 2x-tap sends planning-back instead of closing to Home', async () => {
    const r = rig();
    await r.menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders'));
    const reqId = latestRequestId(r.sent);
    expect(await r.menu.presentList(
      'REMINDERS · 2 OPEN',
      ['+ New reminder', '[Late] Pay rent', '[3:00 PM] Call dentist'],
      reqId,
      true,
      'tap: actions · 2x tap: back',
    )).toBe(true);

    r.menu.handleList({
      eventType: OsEventTypeList.CLICK_EVENT,
      currentSelectItemIndex: 1,
    } as never);
    expect(await r.menu.presentList(
      'REMINDERS · ACTIONS',
      ['✓ Mark complete', 'Snooze · +15 min', 'Snooze · +1 hour', 'Tomorrow · 9:00 AM', 'Delete reminder'],
      reqId,
      true,
      'tap: choose · 2x tap: back',
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      { canGoBack: true, selectedIndex: 0 },
    )).toBe(true);

    const sentBeforeBack = r.sent.length;
    await r.menu.toggle();
    expect(r.sent.slice(sentBeforeBack)).toContainEqual({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'planning-back',
        requestId: reqId,
      },
    });
    expect(r.menu.isOpen()).toBe(true);
  });

  it('QUICKNOTES · REMINDERS renders as a selectable native firmware checklist, adopts voice requests, and 2x-tap sends quicknotes-back', async () => {
    const r = rig();
    const voiceReqId = 'voice-qn-rem-pick';
    expect(await r.menu.presentList(
      'QUICKNOTES · REMINDERS',
      ['[ ] Sun 10:00 AM · Go to clinic', '[ ] Mon 2:00 PM · Call supplier', 'Add all (2)', 'Cancel'],
      voiceReqId,
      true,
      'tap: select · 2x tap: cancel',
    )).toBe(true);
    expect(r.listOptions[r.listOptions.length - 1]).toMatchObject({
      title: 'QUICKNOTES · REMINDERS',
      nativeFirmwareList: true,
      selectable: true,
    });
    expect(r.listOptions[r.listOptions.length - 1]).not.toHaveProperty('nativeTextPage');

    // Tap row 0 to toggle selection -> reaches brain as capdata selectedIndex 0
    r.menu.handleList({
      eventType: OsEventTypeList.CLICK_EVENT,
      currentSelectItemIndex: 0,
    } as never);
    expect(r.sent[r.sent.length - 1]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capdata',
        selectedName: 'QUICKNOTES',
        selectedIndex: 0,
        requestId: voiceReqId,
      },
    });

    // Brain repaints updated checklist with row 0 = '✓ Add 1 selected'
    expect(await r.menu.presentList(
      'QUICKNOTES · REMINDERS',
      ['✓ Add 1 selected', '[✓] Sun 10:00 AM · Go to clinic', '[ ] Mon 2:00 PM · Call supplier', 'Add all (2)', 'Cancel'],
      voiceReqId,
      true,
      'tap: choose · 2x tap: cancel',
    )).toBe(true);

    // 2x-tap cancels via quicknotes-back instead of stranding or dropping to an unrelated surface
    const beforeBack = r.sent.length;
    await r.menu.toggle();
    expect(r.sent.slice(beforeBack)).toContainEqual({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'quicknotes-back',
        requestId: voiceReqId,
      },
    });
  });

  it('REMINDERS · DETAIL renders as a native text page and 2x-tap with planningNavigation sends planning-back', async () => {
    const r = rig();
    await r.menu.openFromContextualMenu(CAPABILITIES.indexOf('Reminders'));
    const reqId = latestRequestId(r.sent);
    expect(await r.menu.presentList(
      'REMINDERS · DETAIL',
      ['Go to Westside Clinic\nDue: Sun Nov 29, 10:00 AM · Work\n\nBring insurance card and lab order'],
      reqId,
      false,
      '2x tap: back',
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      { canGoBack: true, selectedIndex: 0 },
    )).toBe(true);
    expect(r.listOptions[r.listOptions.length - 1]).toMatchObject({
      title: 'REMINDERS · DETAIL',
      nativeTextPage: true,
    });

    const beforeBack = r.sent.length;
    await r.menu.toggle();
    expect(r.sent.slice(beforeBack)).toContainEqual({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'planning-back',
        requestId: reqId,
      },
    });
  });

  it('MESSAGES · PICK CONTACT renders as a selectable firmware list, routes tapped candidate via capdata, and returns cleanly on 2x-tap', async () => {
    const r = rig();
    await r.menu.openFromContextualMenu(CAPABILITIES.indexOf('Messages'));
    const reqId = latestRequestId(r.sent);
    expect(await r.menu.presentList(
      'MESSAGES',
      ['New message · voice recipient + text', '[1m] Alex · Hey'],
      reqId,
      true,
      'tap: select · left x2: back',
    )).toBe(true);

    expect(await r.menu.presentList(
      'MESSAGES · PICK CONTACT',
      ['Alex Chen · …0111', 'Alex Kim · Acme · …0222', 'Alex Rivera · …0333'],
      reqId,
      true,
      '3 match Alex · tap: pick · left x2: back',
    )).toBe(true);
    expect(r.listOptions[r.listOptions.length - 1]).toMatchObject({
      title: 'MESSAGES · PICK CONTACT',
      nativeFirmwareList: true,
      selectable: true,
    });

    r.menu.handleList({
      eventType: OsEventTypeList.CLICK_EVENT,
      currentSelectItemIndex: 1,
    } as never);
    expect(r.sent[r.sent.length - 1]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capdata',
        selectedName: 'MESSAGES',
        selectedIndex: 1,
        requestId: reqId,
      },
    });
  });

  it('sendTerminalMenuAction switches lanes cleanly and invalidates prior-agent session cache so 2x tap never flashes stale sessions', async () => {
    const r = rig();
    r.hud.showTerminal = vi.fn(async () => true);
    await r.menu.openFromContextualMenu(CAPABILITIES.indexOf('Agent Terminal'));
    const reqId = latestRequestId(r.sent);

    await r.menu.presentList('AGENT TERMINAL', ['Claude Code · ready', 'Codex · ready'], reqId, true);
    r.menu.handleList({ eventType: OsEventTypeList.CLICK_EVENT, currentSelectItemIndex: 0 } as never);
    await r.menu.presentList('AGENT TERMINAL · CLAUDE', ['Active · Claude task', '+ New session'], reqId, true);
    r.menu.handleList({ eventType: OsEventTypeList.CLICK_EVENT, currentSelectItemIndex: 0 } as never);
    const traceId = ((r.sent[r.sent.length - 1] as { event?: { traceId?: string } }).event?.traceId) ?? reqId;

    expect(await r.menu.presentTerminalOpening(
      { state: 'ready', focus: 'Claude · ready', lanes: ['Claude · ready', 'Codex · ready'], activity: 'Ready' },
      { requestId: reqId, selectionId: traceId },
      () => true,
    )).toBe(true);

    // Switch in-place to Codex via tap-and-hold menu!
    expect(r.menu.sendTerminalMenuAction('switch-codex')).toBe(true);
    expect(r.sent[r.sent.length - 1]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'terminal-switch-codex',
        requestId: reqId,
      },
    });

    // Pressing 2x tap now MUST NOT flash cached 'AGENT TERMINAL · CLAUDE'!
    const listsBeforeBack = r.listOptions.length;
    await r.menu.toggle();
    const paintedTitlesAfterBack = r.listOptions.slice(listsBeforeBack).map((o) => o?.title);
    expect(paintedTitlesAfterBack).not.toContain('AGENT TERMINAL · CLAUDE');
  });
});
