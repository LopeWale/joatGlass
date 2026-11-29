import { describe, expect, it, vi, afterEach } from 'vitest';
import { getTextWidth } from '@evenrealities/pretext';
import type { BridgeClient } from './BridgeClient';
import { HudPageBuilder } from './HudPageBuilder';
import { HudPresenter } from './HudPresenter';
import { HudVisualSurface, type HudFrameRenderer } from './HudVisualSurface';
import {
  TIMEKEEPING_CARD,
  composeTimekeepingCard,
  hasTimekeepingCard,
  withTimekeepingCard,
} from './TimekeepingCard';
import {
  ContainerId,
  TIMEKEEPING_POMODORO_MENU_ID,
  TIMEKEEPING_STOPWATCH_MENU_ID,
  TIMEKEEPING_TIMER_MENU_ID,
  TimekeepingBrightId,
  TimekeepingCardFrameId,
  TimekeepingDimId,
  type HudPanelPomodoro,
} from './types';

afterEach(() => {
  vi.clearAllTimers();
  vi.useRealTimers();
});

describe('TimekeepingCard — 3-mode G2 HUD (Pomodoro, Timer, Stopwatch)', () => {
  const fixedNow = new Date(2026, 10, 28, 20, 27, 0).getTime();

  it('renders Pomodoro, Countdown Timer, and Stopwatch with live MM:SS and simultaneous secondary clocks', () => {
    const pomoState: HudPanelPomodoro = {
      phase: 'focus',
      running: true,
      remainingMs: 877_000, // 14:37
      lengthMs: 1_500_000,
      completed: 1,
      blocksPerSet: 4,
      endsAtUnixMs: fixedNow + 877_000,
      mode: 'pomodoro',
      stopwatch: {
        active: true,
        running: true,
        elapsedMs: 252_000, // 04:12
        startedAtUnixMs: fixedNow,
      },
    };
    const pomoCard = composeTimekeepingCard(pomoState, fixedNow);
    expect(pomoCard.dim).toContain('● Pomo');
    expect(pomoCard.dim).toContain('FOCUS · 2 OF 4');
    expect(pomoCard.bright.split('\n')[0]).toBe('14:37');
    expect(pomoCard.bright.split('\n')[1]).toMatch(/^[━─]+$/u);
    expect(pomoCard.dim).toContain('● ○ ○ ○');
    expect(pomoCard.dim).toContain('SW 04:12');

    const timerState: HudPanelPomodoro = {
      phase: 'focus',
      running: true,
      remainingMs: 1_080_000, // 18m focus running in background!
      lengthMs: 1_500_000,
      completed: 0,
      endsAtUnixMs: fixedNow + 1_080_000,
      mode: 'timer',
      timer: {
        active: true,
        running: true,
        remainingMs: 45_000, // 45s sub-minute timer!
        lengthMs: 90_000,
        endsAtUnixMs: fixedNow + 45_000,
      },
    };
    const timerCard = composeTimekeepingCard(timerState, fixedNow);
    expect(timerCard.dim).toContain('● Timer');
    expect(timerCard.bright.split('\n')[0]).toBe('00:45');
    expect(timerCard.dim).toContain('Focus 18m');

    const stopwatchState: HudPanelPomodoro = {
      phase: 'idle',
      running: false,
      remainingMs: 1_500_000,
      lengthMs: 1_500_000,
      completed: 0,
      mode: 'stopwatch',
      stopwatch: {
        active: true,
        running: true,
        elapsedMs: 84_000, // 01:24
        startedAtUnixMs: fixedNow,
        lapsMs: [38_000, 46_000],
        lapCount: 2,
      },
    };
    const swCard = composeTimekeepingCard(stopwatchState, fixedNow);
    expect(swCard.dim).toContain('● Watch');
    expect(swCard.bright.split('\n')[0]).toBe('01:24');
    expect(swCard.dim).toContain('Lap 2 · 00:38');

    for (const card of [pomoCard, timerCard, swCard]) {
      for (const line of [...card.bright.split('\n'), ...card.dim.split('\n')]) {
        expect(getTextWidth(line)).toBeLessThanOrEqual(TIMEKEEPING_CARD.textWidth);
      }
    }
  });

  it('mounts left framed clock card + right half-width control list within firmware container limits', () => {
    const builder = new HudPageBuilder();
    const base = builder.listLayout(['Pause', 'Skip to break', 'Reset'], {
      title: 'POMODORO',
      status: '9:41 · POMODORO',
      hint: 'tap: choose · 2x tap: back',
    });
    const pomo: HudPanelPomodoro = {
      phase: 'focus',
      running: true,
      remainingMs: 1_499_000,
      lengthMs: 1_500_000,
      completed: 0,
      endsAtUnixMs: fixedNow + 1_499_000,
      mode: 'pomodoro',
    };
    const page = withTimekeepingCard(base, pomo, fixedNow);
    expect(hasTimekeepingCard(page)).toBe(true);
    const frame = page.textObject?.find((t) => t.containerID === TimekeepingCardFrameId);
    expect(frame?.borderWidth).toBe(1);
    expect(frame?.borderRadius).toBe(4);
    const bright = page.textObject?.find((t) => t.containerID === TimekeepingBrightId);
    expect(bright?.textColor).toBe(4);
    expect(bright?.content).toContain('24:59');
    const dim = page.textObject?.find((t) => t.containerID === TimekeepingDimId);
    expect(dim?.textColor).toBe(2);
    const list = page.listObject?.find((l) => l.containerID === ContainerId.List);
    expect(list?.xPosition).toBe(288);
    expect(list?.width).toBe(288);
    expect(list?.isEventCapture).toBe(1);
    expect((page.textObject?.length ?? 0) + (page.listObject?.length ?? 0)).toBeLessThanOrEqual(8);
  });

  it('ticks MM:SS every second via in-place textContainerUpgrade without rebuilding the control list', async () => {
    vi.useFakeTimers();
    const t0 = 1_700_000_000_000;
    vi.setSystemTime(t0);

    const rebuilds: Array<{ menuObject?: { menuItems?: Array<{ itemID?: number; itemName?: string }> } }> = [];
    const upgrades: Array<{ containerID?: number; containerName?: string; content?: string }> = [];
    const client = {
      require: () => ({
        rebuildPageContainer: async (page: typeof rebuilds[number]) => {
          rebuilds.push(page);
          return true;
        },
        textContainerUpgrade: async (upgrade: typeof upgrades[number]) => {
          upgrades.push(upgrade);
          return true;
        },
        updateImageRawData: async () => {
          throw new Error('Timekeeping must never upload image tiles on 1s ticks');
        },
      }),
    } as unknown as BridgeClient;
    const renderer: HudFrameRenderer = { render: async () => [] };
    const hud = new HudPresenter(client, new HudPageBuilder(), new HudVisualSurface(client, renderer));

    await hud.acceptPanel({
      kind: 'hud.panel',
      tab: 'pomodoro',
      revision: 1,
      rows: ['Lap', 'Pause', 'Reset'],
      pomodoro: {
        phase: 'idle',
        running: false,
        remainingMs: 1_500_000,
        lengthMs: 1_500_000,
        completed: 0,
        mode: 'stopwatch',
        stopwatch: {
          active: true,
          running: true,
          elapsedMs: 5_000,
          startedAtUnixMs: t0,
        },
      },
    });

    expect(await hud.showList(['Lap', 'Pause', 'Reset'], {
      title: 'POMODORO',
      hint: 'tap: choose · 2x tap: back',
      selectable: true,
      railTab: 'pomodoro',
      nativeFirmwareList: true,
    })).toBe(true);

    expect(rebuilds).toHaveLength(1);
    const menuItems = rebuilds[0]?.menuObject?.menuItems ?? [];
    expect(menuItems[0]).toMatchObject({ itemID: TIMEKEEPING_POMODORO_MENU_ID, itemName: 'Pomodoro' });
    expect(menuItems[1]).toMatchObject({ itemID: TIMEKEEPING_TIMER_MENU_ID, itemName: 'Timer' });
    expect(menuItems[2]).toMatchObject({ itemID: TIMEKEEPING_STOPWATCH_MENU_ID, itemName: 'Stopwatch' });
    expect(menuItems.length).toBeLessThanOrEqual(10);

    upgrades.length = 0;
    await vi.advanceTimersByTimeAsync(1_000);
    expect(rebuilds).toHaveLength(1); // NEVER rebuilds the list on ticks!
    expect(upgrades.some((u) => u.containerID === TimekeepingBrightId && u.content?.startsWith('00:06'))).toBe(true);
  });
});
