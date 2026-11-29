import {
  ListContainerProperty,
  ListItemContainerProperty,
  RebuildPageContainer,
  TextContainerProperty,
} from '@evenrealities/even_hub_sdk';
import { pxTruncate } from '@evenrealities/pretext';
import { TEXT_CONTAINER_MAX_BYTES, fitUtf8 } from './FirmwareLimits';
import { REMINDER_LIST_ROW_TEXT_WIDTH, fitListRow } from './HudPageBuilder';
import { progressBar } from './OverviewText';
import {
  pomodoroCycleDots,
  pomodoroRemainingMs,
  stopwatchElapsedMs,
  timerRemainingMs,
  formatClockDuration,
} from './PanelRail';
import { REMINDER_LIST } from './ReminderCard';
import {
  ContainerId,
  TimekeepingBrightId,
  TimekeepingCardFrameId,
  TimekeepingDimId,
  type HudPanelPomodoro,
  type TimekeepingMode,
} from './types';

export const TIMEKEEPING_CARD = {
  x: 16,
  y: 40,
  width: 264,
  height: 205,
  textX: 28,
  textWidth: 240,
  dimY: 48,
  dimHeight: 162, // 6 * 27 px lines
  brightY: 102,   // lines 3 & 4 (48 + 2 * 27 = 102)
  brightHeight: 54,
} as const;

export interface TimekeepingCardText {
  mode: TimekeepingMode;
  bright: string;
  dim: string;
}

function formatEndClock(endsAtUnixMs: number): string {
  const date = new Date(endsAtUnixMs);
  const hours24 = date.getHours();
  const minutes = String(date.getMinutes()).padStart(2, '0');
  const period = hours24 >= 12 ? 'PM' : 'AM';
  const hours12 = hours24 % 12 || 12;
  return `${hours12}:${minutes} ${period}`;
}

function modeIndicatorLine(mode: TimekeepingMode): string {
  const p = mode === 'pomodoro' ? '●' : '○';
  const t = mode === 'timer' ? '●' : '○';
  const w = mode === 'stopwatch' ? '●' : '○';
  return `${p} Pomo ${t} Timer ${w} Watch`;
}

function secondaryClocksLine(
  pomodoro: HudPanelPomodoro | undefined,
  activeMode: TimekeepingMode,
  nowMs: number,
): string {
  if (!pomodoro) return '';
  const badges: string[] = [];
  if (activeMode !== 'pomodoro' && pomodoro.phase !== 'idle' && pomodoro.phase !== 'timer') {
    const rem = pomodoroRemainingMs(pomodoro, nowMs);
    const mins = Math.max(1, Math.ceil(rem / 60_000));
    const word = pomodoro.phase === 'focus' ? 'Focus' : 'Break';
    badges.push(pomodoro.running ? `${word} ${mins}m` : `${word} ${mins}m ⏸`);
  }
  if (activeMode !== 'timer' && pomodoro.timer?.active) {
    const rem = timerRemainingMs(pomodoro.timer, nowMs);
    badges.push(`Timer ${formatClockDuration(rem)}`);
  }
  if (activeMode !== 'stopwatch' && pomodoro.stopwatch?.active) {
    const elapsed = stopwatchElapsedMs(pomodoro.stopwatch, nowMs);
    badges.push(`SW ${formatClockDuration(elapsed)}`);
  }
  return badges.length > 0 ? `Also: ${badges.join(' · ')}` : '';
}

export function composeTimekeepingCard(
  pomodoro: HudPanelPomodoro | undefined,
  nowMs: number = Date.now(),
): TimekeepingCardText {
  const w = TIMEKEEPING_CARD.textWidth;
  const mode: TimekeepingMode = pomodoro?.mode
    ?? (pomodoro?.phase === 'timer' ? 'timer' : 'pomodoro');
  const topMode = pxTruncate(modeIndicatorLine(mode), w);
  const also = secondaryClocksLine(pomodoro, mode, nowMs);

  if (!pomodoro) {
    return {
      mode: 'pomodoro',
      bright: `25:00\n${progressBar(0, w)}`,
      dim: [topMode, 'READY · 25M FOCUS', '', '', '○ ○ ○ ○', ''].join('\n'),
    };
  }

  if (mode === 'stopwatch') {
    const sw = pomodoro.stopwatch;
    const elapsed = sw ? stopwatchElapsedMs(sw, nowMs) : 0;
    const clock = pxTruncate(formatClockDuration(elapsed), w);
    const secFraction = sw?.running ? ((Math.floor(elapsed / 1000) % 60) / 60) : (elapsed > 0 ? 1 : 0);
    const bar = progressBar(secFraction, w);
    const status = sw?.running
      ? 'STOPWATCH · RUNNING'
      : (sw?.active && elapsed > 0 ? 'STOPWATCH · PAUSED' : 'STOPWATCH · READY');
    const laps = sw?.lapsMs ?? [];
    const lapCount = sw?.lapCount ?? laps.length;
    const lapLine1 = laps.length > 0
      ? `Lap ${lapCount} · ${formatClockDuration(laps[0]!)}`
      : (sw?.running ? 'Tap Lap to split' : 'Count-up & laps');
    const lapLine2 = also || (laps.length > 1
      ? `Lap ${Math.max(1, lapCount - 1)} · ${formatClockDuration(laps[1]!)}`
      : '');
    return {
      mode,
      bright: `${clock}\n${bar}`,
      dim: [
        topMode,
        pxTruncate(status, w),
        '',
        '',
        pxTruncate(lapLine1, w),
        pxTruncate(lapLine2, w),
      ].join('\n'),
    };
  }

  if (mode === 'timer') {
    const t = pomodoro.timer;
    // Fallback to legacy top-level `phase === 'timer'` when talking to an older Mac brain
    const legacyTimer = !t && pomodoro.phase === 'timer';
    const active = t ? t.active : legacyTimer;
    const running = t ? t.running : (legacyTimer && pomodoro.running);
    const lengthMs = t ? t.lengthMs : (legacyTimer ? pomodoro.lengthMs : 5 * 60_000);
    const remMs = t
      ? timerRemainingMs(t, nowMs)
      : (legacyTimer ? pomodoroRemainingMs(pomodoro, nowMs) : lengthMs);
    const endsAt = t?.endsAtUnixMs ?? (legacyTimer ? pomodoro.endsAtUnixMs : undefined);

    const clock = pxTruncate(formatClockDuration(active ? remMs : lengthMs), w);
    const fraction = active && lengthMs > 0 ? Math.max(0, Math.min(1, 1 - remMs / lengthMs)) : 0;
    const bar = progressBar(fraction, w);
    const subhead = running
      ? 'COUNTDOWN · RUNNING'
      : active
        ? 'COUNTDOWN · PAUSED'
        : `READY · ${formatClockDuration(lengthMs)}`;
    const metaLine = running && endsAt !== undefined
      ? `Ends ${formatEndClock(endsAt)}`
      : active
        ? 'Paused'
        : 'Pick preset or Start';
    return {
      mode,
      bright: `${clock}\n${bar}`,
      dim: [
        topMode,
        pxTruncate(subhead, w),
        '',
        '',
        pxTruncate(metaLine, w),
        pxTruncate(also, w),
      ].join('\n'),
    };
  }

  // Pomodoro mode
  const sets = pomodoro.blocksPerSet ?? 4;
  const idle = pomodoro.phase === 'idle' || pomodoro.phase === 'timer';
  const remMs = idle ? pomodoro.lengthMs : pomodoroRemainingMs(pomodoro, nowMs);
  const clock = pxTruncate(formatClockDuration(remMs), w);
  const fraction = !idle && pomodoro.lengthMs > 0
    ? Math.max(0, Math.min(1, 1 - remMs / pomodoro.lengthMs))
    : 0;
  const bar = progressBar(fraction, w);
  let subhead: string;
  if (idle) {
    subhead = `READY · ${Math.max(1, Math.round(pomodoro.lengthMs / 60_000))}M FOCUS`;
  } else if (pomodoro.phase === 'focus') {
    subhead = `${pomodoro.running ? 'FOCUS' : 'PAUSED'} · ${Math.min(sets, pomodoro.completed + 1)} OF ${sets}`;
  } else if (pomodoro.phase === 'long_break') {
    subhead = pomodoro.running ? 'LONG BREAK' : 'PAUSED · LONG BREAK';
  } else {
    subhead = pomodoro.running ? 'SHORT BREAK' : 'PAUSED · BREAK';
  }
  const dots = pomodoroCycleDots(pomodoro.completed, sets);
  const line6 = also || (pomodoro.running && pomodoro.endsAtUnixMs !== undefined
    ? `Ends ${formatEndClock(pomodoro.endsAtUnixMs)}`
    : '');
  return {
    mode: 'pomodoro',
    bright: `${clock}\n${bar}`,
    dim: [
      topMode,
      pxTruncate(subhead, w),
      '',
      '',
      pxTruncate(dots, w),
      pxTruncate(line6, w),
    ].join('\n'),
  };
}

export function hasTimekeepingCard(page: RebuildPageContainer): boolean {
  return (page.textObject ?? []).some((t) => t.containerID === TimekeepingCardFrameId);
}

export function withTimekeepingCard(
  page: RebuildPageContainer,
  pomodoro: HudPanelPomodoro | undefined,
  nowMs: number = Date.now(),
): RebuildPageContainer {
  const list = (page.listObject ?? []).find((item) => item.containerID === ContainerId.List);
  if (!list || hasTimekeepingCard(page)) return page;
  const rows = (list.itemContainer?.itemName ?? []).map((row) => fitListRow(row, REMINDER_LIST_ROW_TEXT_WIDTH));
  const narrowed = new ListContainerProperty({
    ...list,
    xPosition: REMINDER_LIST.x,
    width: REMINDER_LIST.width,
    itemContainer: new ListItemContainerProperty({
      ...list.itemContainer,
      itemCount: rows.length,
      itemName: rows,
      itemWidth: REMINDER_LIST.width - 2 * (list.paddingLength ?? 0),
    }),
  });
  const baseTexts = page.textObject ?? [];
  const others = [...baseTexts, narrowed, ...(page.imageObject ?? [])];
  const ordered = others.some((item) => item.zOrderIndex !== undefined);
  let nextZ = Math.max(0, ...others.map((item) => item.zOrderIndex ?? 0));
  const card = composeTimekeepingCard(pomodoro, nowMs);

  const frame = new TextContainerProperty({
    containerID: TimekeepingCardFrameId,
    containerName: 'tk-frame',
    xPosition: TIMEKEEPING_CARD.x,
    yPosition: TIMEKEEPING_CARD.y,
    width: TIMEKEEPING_CARD.width,
    height: TIMEKEEPING_CARD.height,
    borderWidth: 1,
    borderColor: 6,
    borderRadius: 4,
    paddingLength: 0,
    content: ' ',
    textColor: 0,
    isEventCapture: 0,
    ...(ordered ? { zOrderIndex: ++nextZ } : {}),
  });
  const dim = new TextContainerProperty({
    containerID: TimekeepingDimId,
    containerName: 'tk-dim',
    xPosition: TIMEKEEPING_CARD.textX,
    yPosition: TIMEKEEPING_CARD.dimY,
    width: TIMEKEEPING_CARD.textWidth,
    height: TIMEKEEPING_CARD.dimHeight,
    borderWidth: 0,
    paddingLength: 0,
    content: fitUtf8(card.dim, TEXT_CONTAINER_MAX_BYTES),
    textColor: 2,
    isEventCapture: 0,
    ...(ordered ? { zOrderIndex: ++nextZ } : {}),
  });
  const bright = new TextContainerProperty({
    containerID: TimekeepingBrightId,
    containerName: 'tk-bright',
    xPosition: TIMEKEEPING_CARD.textX,
    yPosition: TIMEKEEPING_CARD.brightY,
    width: TIMEKEEPING_CARD.textWidth,
    height: TIMEKEEPING_CARD.brightHeight,
    borderWidth: 0,
    paddingLength: 0,
    content: fitUtf8(card.bright, TEXT_CONTAINER_MAX_BYTES),
    textColor: 4,
    isEventCapture: 0,
    ...(ordered ? { zOrderIndex: ++nextZ } : {}),
  });
  const nextTexts = [...baseTexts, frame, dim, bright];
  return new RebuildPageContainer({
    ...page,
    containerTotalNum: nextTexts.length + (page.listObject?.length ?? 0) + (page.imageObject?.length ?? 0),
    textObject: nextTexts,
    listObject: (page.listObject ?? []).map((item) => (item === list ? narrowed : item)),
  });
}
