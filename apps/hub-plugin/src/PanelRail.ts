/**
 * The overview's right panel: a vertical rail of tabs, plugin-owned.
 *
 * The rail is the wearer's model from the platform's own dashboard — tabs
 * on the outer-left edge of the pane, swipe to move between them, click to
 * drill in. Which tab is active is purely local state: the Mac never learns
 * it, and a swipe never costs a round trip. What the Mac owns is the CONTENT
 * behind planner, news, pomodoro and quicknotes (and Search, which the menu
 * opens), pushed as `hud.panel` and cached here so a swipe onto a tab paints
 * from memory. A tap on QuickNotes opens QuickNotes itself; a tap on the
 * Planner (the open reminders, the second tab) opens Planning.
 * Notifications, the first tab, has no cache of its own: it is the unread
 * cards JOAT already sent (`hud.notifications`).
 *
 * Every push carries a `revision`. A row tap echoes it (`panelRequestId`),
 * so a tap that lands after a refresh is refused by the Mac rather than
 * opening whatever now sits at that row.
 */

import {
  PANEL_CONTENT_TABS,
  PANEL_TABS,
  panelRequestId,
  type DownlinkMessage,
  type HudPanelCountdownTimer,
  type HudPanelPomodoro,
  type HudPanelStopwatch,
  type PanelContentTab,
  type PanelTab,
  type PomodoroPhase,
  type TimekeepingMode,
} from './types';

export type HudPanelMessage = Extract<DownlinkMessage, { kind: 'hud.panel' }>;

/** One tab's content as the Mac last pushed it. */
export interface PanelContent {
  tab: PanelContentTab;
  revision: number;
  rows: string[];
  headline?: string;
  empty?: string;
  pomodoro?: HudPanelPomodoro;
  /** Plugin clock at receipt, for the "updated Nm ago" freshness line. */
  receivedAtMs: number;
}

/** What the renderer needs to draw the rail and the active tab's pane. */
export interface PanelRailVisual {
  /** A rail tab, or Search's own page (opened from the menu). */
  activeTab: PanelTab | PanelContentTab;
  /** The active tab's cached content; absent for Notifications, or before
   * the Mac has pushed anything for that tab. */
  content?: PanelContent;
}

/** The focus-page title each tab expands into. The Mac answers a row tap
 * with a `hud.list` whose title extends this ("NEWS · ARTICLE"), which is
 * how CapabilityMenu's existing two-deep Back knows the parent. */
export const PANEL_TAB_TITLES: Readonly<Record<PanelTab | PanelContentTab, string>> = {
  notifications: 'NOTIFICATIONS',
  planner: 'REMINDERS',
  news: 'NEWS',
  pomodoro: 'POMODORO',
  quicknotes: 'QUICKNOTES',
  search: 'SEARCH',
};

/** The tabs that expand into a panel page of their own. QuickNotes and the
 * Planner do not: their taps open the QuickNotes and Planning capabilities,
 * whose pages those own. */
const PAGE_TABS = ['news', 'pomodoro', 'search'] as const;
export type PanelPageTab = (typeof PAGE_TABS)[number];

/** "NEWS" or "NEWS · ARTICLE" → 'news'; anything else → undefined. */
export function panelTabForTitle(title: string | undefined): PanelPageTab | undefined {
  const family = (title ?? '').split('·')[0]?.trim().toUpperCase();
  return PAGE_TABS.find((tab) => PANEL_TAB_TITLES[tab] === family);
}

export function isPanelContentTab(value: unknown): value is PanelContentTab {
  return (PANEL_CONTENT_TABS as readonly unknown[]).includes(value);
}

function isPanelTab(value: unknown): value is PanelTab {
  return (PANEL_TABS as readonly unknown[]).includes(value);
}

/** Time left on the timer at `nowMs`, on the plugin's own clock. */
export function pomodoroRemainingMs(pomodoro: HudPanelPomodoro, nowMs: number): number {
  if (pomodoro.running && pomodoro.endsAtUnixMs !== undefined) {
    return Math.max(0, pomodoro.endsAtUnixMs - nowMs);
  }
  return Math.max(0, pomodoro.remainingMs);
}

/** Time left on the independent countdown timer at `nowMs`. */
export function timerRemainingMs(timer: HudPanelCountdownTimer, nowMs: number): number {
  if (timer.running && timer.endsAtUnixMs !== undefined) {
    return Math.max(0, timer.endsAtUnixMs - nowMs);
  }
  return Math.max(0, timer.remainingMs);
}

/** Elapsed time on the independent stopwatch at `nowMs`. */
export function stopwatchElapsedMs(stopwatch: HudPanelStopwatch, nowMs: number): number {
  if (stopwatch.running && stopwatch.startedAtUnixMs !== undefined) {
    return Math.max(0, stopwatch.elapsedMs + Math.max(0, nowMs - stopwatch.startedAtUnixMs));
  }
  return Math.max(0, stopwatch.elapsedMs);
}

/** Format milliseconds as crisp MM:SS (or HH:MM:SS when >= 1 hour). */
export function formatClockDuration(ms: number): string {
  const totalSec = Math.max(0, Math.floor((ms + 500) / 1000));
  const hours = Math.floor(totalSec / 3600);
  const minutes = Math.floor((totalSec % 3600) / 60);
  const seconds = totalSec % 60;
  const mm = String(minutes).padStart(2, '0');
  const ss = String(seconds).padStart(2, '0');
  if (hours > 0) {
    return `${String(hours).padStart(2, '0')}:${mm}:${ss}`;
  }
  return `${mm}:${ss}`;
}

/** "24 min left" — the overview's minute-granular line. A running timer
 * rounds UP so it never reads "0 min left" while seconds remain. */
export function formatMinutesLeft(ms: number): string {
  const minutes = Math.max(0, Math.ceil(ms / 60_000));
  return `${minutes} min left`;
}

export function pomodoroPhaseLabel(phase: PomodoroPhase): string {
  switch (phase) {
    case 'focus': return 'Focus';
    case 'break': return 'Break';
    case 'long_break': return 'Long break';
    case 'timer': return 'Timer';
    default: return 'Ready';
  }
}

/** "Focus · block 2 of 4", "Break · 1 of 4 done", "Ready · 25 min focus";
 * a paused timer says so first. One string for both the resting pane and
 * the expanded page, so the two can never disagree about where you are. */
export function pomodoroBlockLabel(pomodoro: HudPanelPomodoro): string {
  if (pomodoro.phase === 'idle') {
    return `Ready · ${Math.round(pomodoro.lengthMs / 60_000)} min focus`;
  }
  const sets = pomodoro.blocksPerSet ?? 4;
  // A timer is one countdown, not a block of a set; the countdown row adds
  // the minutes left.
  const block = pomodoro.phase === 'timer'
    ? 'Timer'
    : pomodoro.phase === 'focus'
      ? `Focus · block ${Math.min(sets, pomodoro.completed + 1)} of ${sets}`
      : `${pomodoroPhaseLabel(pomodoro.phase)} · ${pomodoro.completed} of ${sets} done`;
  return pomodoro.running ? block : `Paused · ${block}`;
}

/** "● ● ○ ○" — the set, from the firmware-safe glyph set. */
export function pomodoroCycleDots(completed: number, blocksPerSet = 4): string {
  // A long set drops the gaps so twelve blocks still fit one pane line.
  return Array.from({ length: blocksPerSet }, (_, index) => (index < completed ? '●' : '○'))
    .join(blocksPerSet > 6 ? '' : ' ');
}

/** Milliseconds until any active clock's next visible change at the given
 * granularity, so the local ticker repaints exactly when a digit moves. */
export function pomodoroTickDelayMs(
  pomodoro: HudPanelPomodoro,
  nowMs: number,
  granularityMs: 1000 | 60_000,
): number | undefined {
  const delays: number[] = [];
  if (pomodoro.running && pomodoro.endsAtUnixMs !== undefined) {
    const remaining = pomodoro.endsAtUnixMs - nowMs;
    if (remaining > 0) {
      const until = remaining % granularityMs;
      delays.push(until === 0 ? granularityMs : until);
    }
  }
  if (pomodoro.timer?.running && pomodoro.timer.endsAtUnixMs !== undefined) {
    const remaining = pomodoro.timer.endsAtUnixMs - nowMs;
    if (remaining > 0) {
      const until = remaining % granularityMs;
      delays.push(until === 0 ? granularityMs : until);
    }
  }
  if (pomodoro.stopwatch?.running && pomodoro.stopwatch.startedAtUnixMs !== undefined) {
    const elapsed = stopwatchElapsedMs(pomodoro.stopwatch, nowMs);
    const until = granularityMs - (elapsed % granularityMs);
    delays.push(until <= 0 ? granularityMs : until);
  }
  if (delays.length === 0) return undefined;
  return Math.min(...delays);
}

/** "updated 3m ago" — feed freshness from the plugin's own receipt time. */
export function freshnessLabel(receivedAtMs: number, nowMs: number): string {
  const elapsed = Math.max(0, nowMs - receivedAtMs);
  if (elapsed < 60_000) return 'updated now';
  if (elapsed < 3_600_000) return `updated ${Math.floor(elapsed / 60_000)}m ago`;
  return `updated ${Math.floor(elapsed / 3_600_000)}h ago`;
}

export class PanelRail {
  private activeTab: PanelTab = 'notifications';
  private readonly contents = new Map<PanelContentTab, PanelContent>();

  active(): PanelTab {
    return this.activeTab;
  }

  /** Returns true when the active tab changed. */
  setActive(tab: PanelTab): boolean {
    if (this.activeTab === tab) return false;
    this.activeTab = tab;
    return true;
  }

  /** Move one tab along the rail. Clamped at both ends, deliberately: a
   * rail that wraps makes "swipe down once" ambiguous at the edges. */
  step(delta: number): PanelTab | undefined {
    const index = PANEL_TABS.indexOf(this.activeTab);
    const next = PANEL_TABS[Math.max(0, Math.min(PANEL_TABS.length - 1, index + Math.sign(delta)))];
    if (next === undefined || next === this.activeTab) return undefined;
    this.activeTab = next;
    return next;
  }

  /** The resting screen's default. A fresh brain connection lands here. */
  reset(): void {
    this.activeTab = 'notifications';
  }

  content(tab: PanelContentTab): PanelContent | undefined {
    return this.contents.get(tab);
  }

  /** Adopt a push. The Mac is authoritative, so a lower revision (a brain
   * that restarted and counts from zero again) replaces the cache too. */
  accept(message: HudPanelMessage, nowMs = Date.now()): PanelContent {
    const content: PanelContent = {
      tab: message.tab,
      revision: message.revision,
      rows: [...message.rows],
      ...(message.headline !== undefined ? { headline: message.headline } : {}),
      ...(message.empty !== undefined ? { empty: message.empty } : {}),
      ...(message.pomodoro ? { pomodoro: { ...message.pomodoro } } : {}),
      receivedAtMs: nowMs,
    };
    this.contents.set(message.tab, content);
    return content;
  }

  /** The id a row tap on this tab must carry. */
  requestId(tab: PanelContentTab): string {
    return panelRequestId(tab, this.contents.get(tab)?.revision ?? 0);
  }

  visual(): PanelRailVisual {
    return this.visualFor(this.activeTab);
  }

  /** The rail as it looks with `tab` highlighted — an expanded page keeps
   * its own tab lit whatever the overview's active tab is. */
  visualFor(tab: PanelTab | PanelContentTab): PanelRailVisual {
    const content = tab === 'notifications' ? undefined : this.contents.get(tab);
    return content ? { activeTab: tab, content: cloneContent(content) } : { activeTab: tab };
  }

  /** JSON-safe, for the host's background migration. */
  export(): Record<string, unknown> {
    return {
      activeTab: this.activeTab,
      contents: Object.fromEntries(
        [...this.contents.entries()].map(([tab, content]) => [tab, cloneContent(content)]),
      ),
    };
  }

  /** Adopt an exported slice. Malformed entries are skipped, never trusted. */
  import(saved: Record<string, unknown>): boolean {
    if (!isPanelTab(saved.activeTab)) return false;
    this.activeTab = saved.activeTab;
    const contents = saved.contents;
    if (typeof contents === 'object' && contents !== null) {
      for (const [tab, value] of Object.entries(contents as Record<string, unknown>)) {
        if (!isPanelContentTab(tab)) continue;
        const restored = restoreContent(tab, value);
        if (restored) this.contents.set(tab, restored);
      }
    }
    return true;
  }
}

function clonePomodoro(pomodoro: HudPanelPomodoro): HudPanelPomodoro {
  return {
    ...pomodoro,
    ...(pomodoro.timer ? { timer: { ...pomodoro.timer } } : {}),
    ...(pomodoro.stopwatch ? {
      stopwatch: {
        ...pomodoro.stopwatch,
        ...(pomodoro.stopwatch.lapsMs ? { lapsMs: [...pomodoro.stopwatch.lapsMs] } : {}),
      },
    } : {}),
  };
}

function cloneContent(content: PanelContent): PanelContent {
  return {
    ...content,
    rows: [...content.rows],
    ...(content.pomodoro ? { pomodoro: clonePomodoro(content.pomodoro) } : {}),
  };
}

function restoreContent(tab: PanelContentTab, value: unknown): PanelContent | undefined {
  if (typeof value !== 'object' || value === null) return undefined;
  const record = value as Record<string, unknown>;
  if (typeof record.revision !== 'number' || !Array.isArray(record.rows)) return undefined;
  const rows = record.rows.filter((row): row is string => typeof row === 'string');
  const content: PanelContent = {
    tab,
    revision: record.revision,
    rows,
    receivedAtMs: typeof record.receivedAtMs === 'number' ? record.receivedAtMs : 0,
  };
  if (typeof record.headline === 'string') content.headline = record.headline;
  if (typeof record.empty === 'string') content.empty = record.empty;
  const pomodoro = record.pomodoro;
  if (typeof pomodoro === 'object' && pomodoro !== null) {
    const p = pomodoro as Record<string, unknown>;
    if (
      (p.phase === 'idle' || p.phase === 'focus' || p.phase === 'break' || p.phase === 'long_break'
        || p.phase === 'timer')
      && typeof p.running === 'boolean'
      && typeof p.remainingMs === 'number'
      && typeof p.lengthMs === 'number'
      && typeof p.completed === 'number'
    ) {
      const mode: TimekeepingMode | undefined =
        p.mode === 'pomodoro' || p.mode === 'timer' || p.mode === 'stopwatch' ? p.mode : undefined;
      const rawTimer = typeof p.timer === 'object' && p.timer !== null
        ? (p.timer as Record<string, unknown>) : undefined;
      const timer: HudPanelCountdownTimer | undefined = rawTimer
        && typeof rawTimer.active === 'boolean'
        && typeof rawTimer.running === 'boolean'
        && typeof rawTimer.remainingMs === 'number'
        && typeof rawTimer.lengthMs === 'number'
        ? {
          active: rawTimer.active,
          running: rawTimer.running,
          remainingMs: rawTimer.remainingMs,
          lengthMs: rawTimer.lengthMs,
          ...(typeof rawTimer.endsAtUnixMs === 'number' ? { endsAtUnixMs: rawTimer.endsAtUnixMs } : {}),
          ...(typeof rawTimer.presetSeconds === 'number' ? { presetSeconds: rawTimer.presetSeconds } : {}),
        }
        : undefined;
      const rawSw = typeof p.stopwatch === 'object' && p.stopwatch !== null
        ? (p.stopwatch as Record<string, unknown>) : undefined;
      const stopwatch: HudPanelStopwatch | undefined = rawSw
        && typeof rawSw.active === 'boolean'
        && typeof rawSw.running === 'boolean'
        && typeof rawSw.elapsedMs === 'number'
        ? {
          active: rawSw.active,
          running: rawSw.running,
          elapsedMs: rawSw.elapsedMs,
          ...(typeof rawSw.startedAtUnixMs === 'number' ? { startedAtUnixMs: rawSw.startedAtUnixMs } : {}),
          ...(Array.isArray(rawSw.lapsMs)
            ? { lapsMs: rawSw.lapsMs.filter((n): n is number => typeof n === 'number') } : {}),
          ...(typeof rawSw.lapCount === 'number' ? { lapCount: rawSw.lapCount } : {}),
        }
        : undefined;
      content.pomodoro = {
        phase: p.phase,
        running: p.running,
        remainingMs: p.remainingMs,
        lengthMs: p.lengthMs,
        completed: p.completed,
        ...(typeof p.blocksPerSet === 'number' ? { blocksPerSet: p.blocksPerSet } : {}),
        ...(typeof p.endsAtUnixMs === 'number' ? { endsAtUnixMs: p.endsAtUnixMs } : {}),
        ...(mode ? { mode } : {}),
        ...(timer ? { timer } : {}),
        ...(stopwatch ? { stopwatch } : {}),
      };
    }
  }
  return content;
}
