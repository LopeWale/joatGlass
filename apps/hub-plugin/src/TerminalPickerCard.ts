import {
  ListContainerProperty,
  ListItemContainerProperty,
  RebuildPageContainer,
  TextContainerProperty,
} from '@evenrealities/even_hub_sdk';
import { pxTruncate } from '@evenrealities/pretext';
import { TEXT_CONTAINER_MAX_BYTES, fitUtf8 } from './FirmwareLimits';
import { REMINDER_LIST_ROW_TEXT_WIDTH, fitListRow } from './HudPageBuilder';
import { REMINDER_LIST } from './ReminderCard';
import {
  ContainerId,
  TerminalPickerBrightId,
  TerminalPickerDimId,
  TerminalPickerFrameId,
  type TerminalPickerCardPayload,
} from './types';

export const TERMINAL_PICKER_CARD = {
  x: 16,
  y: 40,
  width: 264,
  height: 205,
  textX: 28,
  textY: 48,
  textWidth: 240,
  textHeight: 162, // 6 * 27 px lines
  lineCapacity: 6,
} as const;

function sanitizeCardLines(raw: string): string {
  const lines = String(raw || '')
    .split('\n')
    .slice(0, TERMINAL_PICKER_CARD.lineCapacity)
    .map((line) => {
      const trimmed = line.replace(/\s+/g, ' ').trim();
      return trimmed ? pxTruncate(trimmed, TERMINAL_PICKER_CARD.textWidth) : ' ';
    });
  while (lines.length < TERMINAL_PICKER_CARD.lineCapacity) {
    lines.push(' ');
  }
  return fitUtf8(lines.join('\n'), TEXT_CONTAINER_MAX_BYTES);
}

export function normalizeTerminalPickerCard(
  raw: unknown,
): TerminalPickerCardPayload | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const candidate = raw as { mode?: unknown; bright?: unknown; dim?: unknown };
  if (candidate.mode !== 'fleet' && candidate.mode !== 'agent') return undefined;
  if (typeof candidate.bright !== 'string' || typeof candidate.dim !== 'string') return undefined;
  return {
    mode: candidate.mode,
    bright: sanitizeCardLines(candidate.bright),
    dim: sanitizeCardLines(candidate.dim),
  };
}

export function composeTerminalPickerCard(
  title: string,
  items: readonly string[],
  explicit?: TerminalPickerCardPayload,
): TerminalPickerCardPayload | undefined {
  const norm = title.trim().toUpperCase();
  const isFleet = norm === 'AGENT TERMINAL';
  const isAgent = norm.startsWith('AGENT TERMINAL · ')
    && norm !== 'AGENT TERMINAL · CHECK'
    && norm !== 'AGENT TERMINAL · RETRY';
  if (!isFleet && !isAgent) return undefined;

  const normalizedExplicit = normalizeTerminalPickerCard(explicit);
  if (normalizedExplicit) return normalizedExplicit;

  if (isFleet) {
    let working = 0;
    let approvals = 0;
    let ready = 0;
    for (const row of items) {
      const lower = row.toLowerCase();
      if (lower.includes('approval')) approvals += 1;
      else if (lower.includes('running') || lower.includes('working') || lower.includes('busy')) working += 1;
      else ready += 1;
    }
    const header = `MAC FLEET · ${items.length} LIVE`;
    const statusLine = approvals > 0
      ? `◆ ${approvals} Approval needed`
      : working > 0
        ? `■ ${working} Working now`
        : `● All agents ready`;
    return {
      mode: 'fleet',
      bright: sanitizeCardLines([header, ' ', statusLine, ' ', ' ', ' '].join('\n')),
      dim: sanitizeCardLines([
        ' ',
        `● ${working} Working · ○ ${ready} Ready`,
        ' ',
        `◆ ${approvals} Approval${approvals === 1 ? '' : 's'}`,
        ' ',
        '» Tap right to open',
      ].join('\n')),
    };
  }

  const laneLabel = norm.slice('AGENT TERMINAL · '.length).trim() || 'AGENT';
  const activeRow = items.find((r) => /^active\b/i.test(r.trim()));
  const savedCount = items.filter((r) => {
    const t = r.trim();
    return t.length > 0 && !t.startsWith('+') && !/^active\b/i.test(t);
  }).length;
  const activeSummary = activeRow
    ? activeRow.replace(/^active\s*·\s*/i, '').trim()
    : 'Ready for new prompt';
  return {
    mode: 'agent',
    bright: sanitizeCardLines([laneLabel, ' ', activeRow ? '● LIVE SESSION' : '○ READY', ' ', ' ', ' '].join('\n')),
    dim: sanitizeCardLines([
      ' ',
      `${savedCount} saved session${savedCount === 1 ? '' : 's'}`,
      ' ',
      activeSummary,
      ' ',
      '» Tap session or + New',
    ].join('\n')),
  };
}

export function hasTerminalPickerCard(page: RebuildPageContainer): boolean {
  return (page.textObject ?? []).some((t) => t.containerID === TerminalPickerFrameId);
}

export function withTerminalPickerCard(
  page: RebuildPageContainer,
  card: TerminalPickerCardPayload,
): RebuildPageContainer {
  const list = (page.listObject ?? []).find((item) => item.containerID === ContainerId.List);
  if (!list || hasTerminalPickerCard(page)) return page;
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

  const frame = new TextContainerProperty({
    containerID: TerminalPickerFrameId,
    containerName: 'tp-frame',
    xPosition: TERMINAL_PICKER_CARD.x,
    yPosition: TERMINAL_PICKER_CARD.y,
    width: TERMINAL_PICKER_CARD.width,
    height: TERMINAL_PICKER_CARD.height,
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
    containerID: TerminalPickerDimId,
    containerName: 'tp-dim',
    xPosition: TERMINAL_PICKER_CARD.textX,
    yPosition: TERMINAL_PICKER_CARD.textY,
    width: TERMINAL_PICKER_CARD.textWidth,
    height: TERMINAL_PICKER_CARD.textHeight,
    borderWidth: 0,
    paddingLength: 0,
    content: sanitizeCardLines(card.dim),
    textColor: 2,
    isEventCapture: 0,
    ...(ordered ? { zOrderIndex: ++nextZ } : {}),
  });
  const bright = new TextContainerProperty({
    containerID: TerminalPickerBrightId,
    containerName: 'tp-bright',
    xPosition: TERMINAL_PICKER_CARD.textX,
    yPosition: TERMINAL_PICKER_CARD.textY,
    width: TERMINAL_PICKER_CARD.textWidth,
    height: TERMINAL_PICKER_CARD.textHeight,
    borderWidth: 0,
    paddingLength: 0,
    content: sanitizeCardLines(card.bright),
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
