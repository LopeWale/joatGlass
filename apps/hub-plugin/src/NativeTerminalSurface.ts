import {
  TextContainerUpgrade,
  utf8ByteLength,
  type RebuildPageContainer,
} from '@evenrealities/even_hub_sdk';
import { getTextWidth, pxTruncate } from '@evenrealities/pretext';
import type { BridgeClient } from './BridgeClient';
import { TEXT_CONTAINER_MAX_BYTES, fitUtf8 } from './FirmwareLimits';
import { FIRMWARE_LINE_HEIGHT, firmwareLineWidth } from './FirmwareText';
import type { MenuLeadItem } from './HudPageBuilder';
import {
  TerminalConversationViewport,
  type TerminalLayeredLine,
} from './TerminalConversation';
import { wrapTerminalParagraph } from './TerminalText';
import {
  ContainerId,
  TERMINAL_NEW_SESSION_MENU_ID,
  TERMINAL_NEW_SESSION_MENU_LABEL,
  TERMINAL_SWITCH_ANTIGRAVITY_MENU_ID,
  TERMINAL_SWITCH_ANTIGRAVITY_MENU_LABEL,
  TERMINAL_SWITCH_CLAUDE_MENU_ID,
  TERMINAL_SWITCH_CLAUDE_MENU_LABEL,
  TERMINAL_SWITCH_CODEX_MENU_ID,
  TERMINAL_SWITCH_CODEX_MENU_LABEL,
  TerminalPodBrightId,
  TerminalPodDimId,
  TerminalRosterId,
  type AgentTerminalHudModel,
  type TerminalConversationMessage,
  type TerminalHudState,
  type TerminalLaneSummary,
} from './types';

/**
 * Page-local container identities for the 8-text-container Stacked Command Deck
 * & Persistent Cockpit Telemetry Agent Terminal HUD (`textObject.length <= 8`
 * nanopb firmware hard cap in both `HeaderImage` and text-header modes).
 */
export const NativeTerminalContainer = {
  Head: { id: ContainerId.StatusBar, name: 'terminal-head' },
  Roster: { id: TerminalRosterId, name: 'terminal-roster' },
  PodDim: { id: TerminalPodDimId, name: 'terminal-pod-dim' },
  PodBright: { id: TerminalPodBrightId, name: 'terminal-pod-bright' },
  Card: { id: 12, name: 'terminal-card' },
  Dim: { id: 13, name: 'terminal-dim' },
  Bright: { id: 14, name: 'terminal-bright' },
  Foot: { id: ContainerId.Hint, name: 'terminal-foot' },
} as const;

export const NATIVE_TERMINAL_GEOMETRY = {
  width: 576,
  headX: 0,
  headY: 0,
  headWidth: 576,
  headHeight: 29,
  headPadding: 1,
  headTextWidth: 572,
  rosterX: 12,
  rosterY: 30,
  rosterWidth: 552,
  rosterHeight: 29,
  rosterPadding: 0,
  rosterBorderWidth: 1,
  rosterBorderColor: 6,
  rosterBorderRadius: 4,
  rosterTextWidth: 540,
  podX: 12,
  podY: 61,
  podWidth: 552,
  podPadding: 1,
  podBorderRadius: 5,
  podTextWidth: 536,
  cardX: 12,
  cardWidth: 552,
  cardBorderWidth: 1,
  cardBorderColor: 5,
  cardBorderRadius: 5,
  bodyX: 22,
  bodyWidth: 532,
  bodyTextWidth: 532,
  lineHeight: FIRMWARE_LINE_HEIGHT,
  footX: 12,
  footY: 258,
  footWidth: 552,
  footHeight: 29,
  footPadding: 1,
  footTextWidth: 548,
} as const;

/** Verified 20px full-width Even G2 LVGL glyphs (never 4px missing-glyph fallbacks). */
export const TERMINAL_WORKING_PULSES = ['■ □ □', '■ ■ □', '■ ■ ■', '□ ■ ■'] as const;
export const TERMINAL_WORKING_SPINNERS = TERMINAL_WORKING_PULSES;
const TERMINAL_WORKING_BARS = ['━━────', '━━━───', '──━━━─', '───━━━'] as const;

export type TerminalPodTier = 'compact' | 'working' | 'expanded';

const MAX_LINE_UNITS = 190;
const USER_PREFIX = '> ';
const USER_INDENT = '  ';
const NOTICE_PREFIX = '! ';
const NOTICE_INDENT = '  ';

const MODEL_ID_PATTERN = /\b(?:gemini-[\w.-]+|claude-(?:sonnet|opus|haiku|3|4)[\w.-]*|sonnet-[\w.-]+|opus-[\w.-]+|haiku-[\w.-]+|gpt-[\w.-]+|o[134]-[\w.-]+)\b/giu;

export interface NativeTerminalPage {
  headText: string;
  rosterText: string;
  podTier: TerminalPodTier;
  podBorderWidth: 1 | 2;
  podBorderColor: number;
  podHeight: number;
  podInnerHeight: number;
  podInset: number;
  podDimText: string;
  podBrightText: string;
  cardY: number;
  cardHeight: number;
  bodyY: number;
  bodyHeight: number;
  bodyLineCapacity: 3 | 4 | 5;
  dimLines: readonly string[];
  brightLines: readonly string[];
  dimText: string;
  brightText: string;
  footText: string;
  conversationKey: string;
  older: number;
  newer: number;
  state: TerminalHudState;
  menuLead: readonly MenuLeadItem[];
  layoutKey: string;
  promptId?: string;
}

export type NativeTerminalLayoutFactory = (
  page: Readonly<NativeTerminalPage>,
) => RebuildPageContainer;

export interface NativeTerminalSurfaceOptions {
  measureTextWidth?: (text: string) => number;
  imageHeader?: () => boolean;
}

export interface NativeTerminalSurfaceState {
  version: 1;
  viewport: ReturnType<TerminalConversationViewport['exportState']>;
}

interface TerminalPrompt {
  id: string;
  question: string;
  isCurrent: () => boolean;
  partial?: string;
  transcribing?: boolean;
}

interface DesiredTerminal {
  visit: number;
  token: number;
  model: AgentTerminalHudModel;
  status?: string;
  isCurrent: () => boolean;
}

interface RenderSnapshot {
  desired: DesiredTerminal;
  prompt?: TerminalPrompt;
  page: NativeTerminalPage;
}

function current(check: () => boolean): boolean {
  try { return check(); } catch { return false; }
}

function copyModel(model: AgentTerminalHudModel): AgentTerminalHudModel {
  return {
    ...model,
    lanes: [...model.lanes],
    lanesDetail: model.lanesDetail?.map((lane) => ({ ...lane })),
    messages: model.messages?.map((message) => ({ ...message })),
  };
}

/** Remove raw model IDs from HUD strings so model names never clutter 576x288 lenses. */
export function stripTerminalModelIds(value: string): string {
  return value
    .replace(/\(\s*(?:gemini|claude|gpt|sonnet|opus|haiku|o[134])[^)]*\)/giu, '')
    .replace(MODEL_ID_PATTERN, '')
    .replace(/\s*·\s*·\s*/gu, ' · ')
    .replace(/\s+/gu, ' ')
    .trim();
}

/** Clean title-cased agent display name from `model.focus` (never a model ID). */
export function terminalAgentTitle(focus: string): string {
  const head = (focus.split(' · ')[0] ?? '')
    .replace(/\([^)]*\)/gu, ' ')
    .replace(MODEL_ID_PATTERN, ' ')
    .replace(/\s+/gu, ' ')
    .trim();
  const lower = head.toLowerCase();
  if (lower.startsWith('claude')) return 'Claude';
  if (lower.startsWith('codex')) return 'Codex';
  if (lower.startsWith('antigravity')) return 'Antigravity';
  if (lower.startsWith('openclaw')) return 'OpenClaw';
  if (lower.startsWith('hermes')) return 'Hermes';
  if (!head) return 'Agent';
  return head.charAt(0).toUpperCase() + head.slice(1);
}

/** Uppercase header token for `terminal-head` (`3:45 · CLAUDE · ● · ▇`). */
export function terminalHeadTitle(focus: string): string {
  const title = terminalAgentTitle(focus);
  return title === 'Agent' ? 'AGENT TERMINAL' : title.toUpperCase();
}

function formatMmSs(totalSeconds: number): string {
  const clamped = Math.max(0, Math.floor(totalSeconds));
  const mins = Math.floor(clamped / 60);
  const secs = clamped % 60;
  return `${String(mins).padStart(2, '0')}:${String(secs).padStart(2, '0')}`;
}

function sanitizeWorkspaceLabel(raw: string | undefined): string {
  if (!raw) return '';
  const trimmed = raw.trim().replace(/\/+$/gu, '');
  if (!trimmed || trimmed === '/' || trimmed === '~') return '';
  const parts = trimmed.split('/').filter(Boolean);
  const base = (parts[parts.length - 1] ?? '').trim();
  if (!base || base === '~') return '';
  return Array.from(base).slice(0, 24).join('');
}

function validQuestion(id: string, question: string): boolean {
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(id) || !question.trim()
    || question.length > 1_000 || question.includes('\0')) return false;
  for (let index = 0; index < question.length; index += 1) {
    const unit = question.charCodeAt(index);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      const next = question.charCodeAt(++index);
      if (!(next >= 0xdc00 && next <= 0xdfff)) return false;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) return false;
  }
  return true;
}

function combinedMeasure(custom: (text: string) => number): (text: string) => number {
  if (custom === firmwareLineWidth) {
    return (text: string) => Math.max(firmwareLineWidth(text), getTextWidth(text));
  }
  return (text: string) => Math.max(custom(text), firmwareLineWidth(text));
}

function wrapToWidth(
  text: string,
  maxWidth: number,
  measureTextWidth: (text: string) => number,
): string[] {
  const measure = combinedMeasure(measureTextWidth);
  return wrapTerminalParagraph(
    text,
    maxWidth,
    (candidate) => (candidate.length > MAX_LINE_UNITS ? maxWidth + 1 : measure(candidate)),
  ).map((line) => line.replace(/\s+$/u, '') || ' ');
}

export function oneMeasuredTerminalLine(
  text: string,
  maxWidth: number,
  measureTextWidth: (text: string) => number = firmwareLineWidth,
): string {
  const measure = combinedMeasure(measureTextWidth);
  const compact = Array.from(text.replace(/\s+/gu, ' ').trim()).slice(0, MAX_LINE_UNITS).join('');
  if (!compact) return ' ';
  if (measure(compact) <= maxWidth) return compact;
  let candidate = pxTruncate(compact, maxWidth);
  if (measure(candidate) <= maxWidth) return candidate;
  const points = Array.from(compact);
  while (points.length > 1) {
    points.pop();
    candidate = `${points.join('').trimEnd()}…`;
    if (measure(candidate) <= maxWidth) return candidate;
  }
  return '…';
}

/** Compose a single-layer left + right justified row without leading spaces at col 0. */
function justifySingleLayerLine(
  left: string,
  right: string,
  maxWidth: number,
  measureTextWidth: (text: string) => number,
): string {
  const measure = combinedMeasure(measureTextWidth);
  const cleanLeft = left.replace(/\s+/gu, ' ').trim();
  const cleanRight = right.replace(/\s+/gu, ' ').trim();
  if (!cleanRight) return oneMeasuredTerminalLine(cleanLeft || ' ', maxWidth, measureTextWidth);
  if (!cleanLeft) return oneMeasuredTerminalLine(cleanRight, maxWidth, measureTextWidth);

  const minJoin = `${cleanLeft}  ·  ${cleanRight}`;
  if (measure(minJoin) > maxWidth) {
    const simpleJoin = `${cleanLeft} · ${cleanRight}`;
    if (measure(simpleJoin) <= maxWidth) return simpleJoin;
    return oneMeasuredTerminalLine(simpleJoin, maxWidth, measureTextWidth);
  }

  let spaces = 3;
  let best = `${cleanLeft}   ${cleanRight}`;
  while (spaces < 48) {
    const candidate = `${cleanLeft}${' '.repeat(spaces + 1)}${cleanRight}`;
    if (measure(candidate) > maxWidth) break;
    spaces += 1;
    best = candidate;
  }
  return best;
}

function wrapPrefixedBlock(
  text: string,
  firstPrefix: string,
  hangingPrefix: string,
  maxWidth: number,
  measureTextWidth: (text: string) => number,
): string[] {
  const measure = combinedMeasure(measureTextWidth);
  const prefixWidth = Math.max(measure(firstPrefix), measure(hangingPrefix));
  const contentWidth = Math.max(48, maxWidth - prefixWidth);
  const paragraphs = text.replace(/\r\n?/gu, '\n').split('\n');
  const out: string[] = [];
  let isFirst = true;
  for (const raw of paragraphs) {
    const clean = raw.replace(/\s+/gu, ' ').trim();
    if (!clean) continue;
    const wrapped = wrapToWidth(clean, contentWidth, measureTextWidth);
    for (const segment of wrapped) {
      const prefix = isFirst ? firstPrefix : hangingPrefix;
      isFirst = false;
      const candidate = `${prefix}${segment.trim()}`;
      out.push(measure(candidate) <= maxWidth
        ? candidate
        : oneMeasuredTerminalLine(candidate, maxWidth, measureTextWidth));
    }
  }
  return out;
}

/** Parse a `⏺ ` tool line into a compact 1-line `>> <tool> · <detail>` or `» <tool> · <detail>` row. */
export function formatToolLine(
  raw: string,
  maxWidth: number = NATIVE_TERMINAL_GEOMETRY.bodyTextWidth,
  measureTextWidth: (text: string) => number = firmwareLineWidth,
  prefix = '>> ',
): string {
  const body = raw.replace(/^\s*⏺\s*/u, '').replace(/\s+/gu, ' ').trim();
  if (!body) return `${prefix.trim()} tool`;
  let formatted: string;
  const callMatch = /^([A-Za-z0-9_./-]+)\((.*)\)$/u.exec(body);
  if (callMatch) {
    const tool = callMatch[1]!.trim();
    const detail = callMatch[2]!.trim();
    formatted = detail ? `${prefix}${tool} · ${detail}` : `${prefix}${tool}`;
  } else {
    const colonIndex = body.indexOf(':');
    if (colonIndex > 0 && !body.slice(0, colonIndex).includes(' ')) {
      const tool = body.slice(0, colonIndex).trim();
      const detail = body.slice(colonIndex + 1).trim();
      formatted = detail ? `${prefix}${tool} · ${detail}` : `${prefix}${tool}`;
    } else {
      formatted = `${prefix}${body}`;
    }
  }
  return oneMeasuredTerminalLine(formatted, maxWidth, measureTextWidth);
}

function isApprovalLine(line: string): boolean {
  return /^\s*\[approval\]/iu.test(line);
}

function parseApprovalSummaryFromText(raw: string): string | undefined {
  const match = /^\s*\[approval\]\s*(.+?)(?:\s*[—-]\s*say\s+['"“]?terminal\s+approve.*)?$/iu.exec(raw.trim());
  if (!match) return undefined;
  const body = match[1]!.replace(/\s+/gu, ' ').trim();
  if (!body) return undefined;
  const colonIndex = body.indexOf(':');
  if (colonIndex > 0 && !body.slice(0, colonIndex).includes(' ')) {
    const kind = body.slice(0, colonIndex).trim();
    const detail = body.slice(colonIndex + 1).trim();
    return detail ? `${kind} · ${detail}` : kind;
  }
  return body;
}

function approvalSummaryFor(model: AgentTerminalHudModel): string {
  const messages = model.messages ?? [];
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    const message = messages[index]!;
    const lines = message.text.replace(/\r\n?/gu, '\n').split('\n');
    for (let lineIdx = lines.length - 1; lineIdx >= 0; lineIdx -= 1) {
      const parsed = parseApprovalSummaryFromText(lines[lineIdx]!);
      if (parsed) return parsed;
    }
  }
  const activityLines = model.activity.replace(/\r\n?/gu, '\n').split('\n');
  for (let index = activityLines.length - 1; index >= 0; index -= 1) {
    const parsed = parseApprovalSummaryFromText(activityLines[index]!);
    if (parsed) return parsed;
  }
  const fallback = stripTerminalModelIds(model.terminalReason ?? '')
    || stripTerminalModelIds(model.activity);
  return fallback && !/^ready$/iu.test(fallback) ? fallback : 'Tool execution requested';
}

function parseLanesFallback(model: AgentTerminalHudModel): TerminalLaneSummary[] {
  if (model.lanesDetail && model.lanesDetail.length > 0) {
    return model.lanesDetail.slice(0, 3);
  }
  const out: TerminalLaneSummary[] = [];
  for (const raw of model.lanes.slice(0, 3)) {
    const clean = stripTerminalModelIds(raw);
    const parts = clean.split(/\s*(?::|·)\s*/u);
    const name = (parts[0] ?? '').trim();
    if (!name) continue;
    const statusRaw = (parts[1] ?? 'ready').toLowerCase();
    const state: TerminalLaneSummary['state'] = statusRaw.includes('appr')
      ? 'approval'
      : statusRaw.includes('run') || statusRaw.includes('work') || statusRaw.includes('busy')
        ? 'running'
        : statusRaw.includes('off') || statusRaw.includes('setup') || statusRaw.includes('unavail')
          ? 'offline'
          : 'ready';
    out.push({
      key: name.toLowerCase(),
      label: terminalAgentTitle(name),
      state,
    });
  }
  if (out.length === 0) {
    const focused = terminalAgentTitle(model.focus);
    out.push({
      key: focused.toLowerCase(),
      label: focused,
      state: (model.approvals ?? 0) > 0 ? 'approval' : model.state === 'running' ? 'running' : 'ready',
      approvals: model.approvals,
    });
  }
  return out;
}

/** Format the 1-line framed `RosterBar` (`<= maxWidth` px) with multi-agent states + `[workspace]`. */
export function formatTerminalRosterLine(
  model: AgentTerminalHudModel,
  promptActive: boolean,
  maxWidth: number = NATIVE_TERMINAL_GEOMETRY.rosterTextWidth,
  measureTextWidth: (text: string) => number = firmwareLineWidth,
): string {
  const measure = combinedMeasure(measureTextWidth);
  const focusedTitle = terminalAgentTitle(model.focus).toLowerCase();
  const lanes = parseLanesFallback(model);
  const workspace = sanitizeWorkspaceLabel(model.workspace);

  const buildChips = (compactNames: boolean): string => {
    const chips = lanes.map((lane) => {
      const title = terminalAgentTitle(lane.label || lane.key);
      const shortTitle = compactNames && title === 'Antigravity' ? 'Antigrav' : title;
      const isFocused = title.toLowerCase() === focusedTitle || lane.key.toLowerCase() === focusedTitle;
      const appr = isFocused ? Math.max(lane.approvals ?? 0, model.approvals ?? 0) : (lane.approvals ?? 0);
      const busy = isFocused ? (model.state === 'running' || lane.state === 'running') : lane.state === 'running';

      if (isFocused) {
        const upper = shortTitle.toUpperCase();
        if (promptActive) return `● ${upper} · mic`;
        if (appr > 0) return `◆ ${upper} · ${appr} appr`;
        if (busy) return `● ${upper} · work`;
        return `● ${upper} · ready`;
      }
      if (appr > 0) return `◆ ${shortTitle} · ${appr} appr`;
      if (busy) return `◆ ${shortTitle} · work`;
      if (lane.state === 'offline') return `○ ${shortTitle} · off`;
      return compactNames ? `○ ${shortTitle}` : `○ ${shortTitle} · idle`;
    });
    return chips.join('  ');
  };

  const fullLeft = buildChips(false);
  const compactLeft = buildChips(true);

  if (workspace) {
    const shortRepo = workspace.length > 14 ? `${workspace.slice(0, 13)}…` : workspace;
    for (const [left, right] of [
      [fullLeft, `[${workspace}]`],
      [compactLeft, `[${workspace}]`],
      [compactLeft, `[${shortRepo}]`],
    ] as const) {
      if (measure(`${left}  ${right}`) <= maxWidth) {
        return justifySingleLayerLine(left, right, maxWidth, measureTextWidth);
      }
    }
  }

  if (measure(fullLeft) <= maxWidth) return fullLeft;
  if (measure(compactLeft) <= maxWidth) return compactLeft;
  return oneMeasuredTerminalLine(compactLeft, maxWidth, measureTextWidth);
}

function computeMenuLead(model: AgentTerminalHudModel): readonly MenuLeadItem[] {
  if (!model.supportsSessionMenu) return [];
  const focused = terminalAgentTitle(model.focus).toLowerCase();
  const lead: MenuLeadItem[] = [];
  if (focused !== 'claude') {
    lead.push({ id: TERMINAL_SWITCH_CLAUDE_MENU_ID, name: TERMINAL_SWITCH_CLAUDE_MENU_LABEL });
  }
  if (focused !== 'codex') {
    lead.push({ id: TERMINAL_SWITCH_CODEX_MENU_ID, name: TERMINAL_SWITCH_CODEX_MENU_LABEL });
  }
  if (focused !== 'antigravity') {
    lead.push({ id: TERMINAL_SWITCH_ANTIGRAVITY_MENU_ID, name: TERMINAL_SWITCH_ANTIGRAVITY_MENU_LABEL });
  }
  const cappedSwitches = lead.slice(0, 2);
  cappedSwitches.push({ id: TERMINAL_NEW_SESSION_MENU_ID, name: TERMINAL_NEW_SESSION_MENU_LABEL });
  return cappedSwitches;
}

function countLatestTurnTools(model: AgentTerminalHudModel): number {
  if (typeof model.toolCount === 'number' && model.toolCount >= 0) {
    return model.toolCount;
  }
  const messages = model.messages ?? [];
  let count = 0;
  for (let idx = messages.length - 1; idx >= 0; idx -= 1) {
    const msg = messages[idx]!;
    if (msg.role === 'user') break;
    for (const line of msg.text.split(/\r?\n/gu)) {
      if (line.trim().startsWith('⏺')) count += 1;
    }
  }
  for (const line of model.activity.split(/\r?\n/gu)) {
    if (line.trim().startsWith('⏺')) count = Math.max(count, 1);
  }
  return count;
}

function extractWorkingStepLine(
  model: AgentTerminalHudModel,
  maxWidth: number,
  measureTextWidth: (text: string) => number,
): string {
  const activityLines = model.activity.replace(/\r\n?/gu, '\n').split('\n');
  for (let idx = activityLines.length - 1; idx >= 0; idx -= 1) {
    const raw = cleanTerminalMarkdown(stripTerminalModelIds(activityLines[idx] ?? '')).trim();
    if (!raw || isApprovalLine(raw)) continue;
    if (/^(?:ready|idle|working[.…]*)$/iu.test(raw)) continue;
    if (raw.startsWith('⏺') || /^[A-Za-z0-9_./-]+\(.*\)$/u.test(raw)) {
      return formatToolLine(raw, maxWidth, measureTextWidth, '» ');
    }
    const clean = raw.replace(/^\[!\]\s*/u, '').replace(/^»\s*/u, '');
    return oneMeasuredTerminalLine(`» ${clean}`, maxWidth, measureTextWidth);
  }

  const messages = model.messages ?? [];
  for (let idx = messages.length - 1; idx >= 0; idx -= 1) {
    const msg = messages[idx]!;
    if (msg.role === 'user') break;
    const lines = msg.text.replace(/\r\n?/gu, '\n').split('\n');
    for (let lIdx = lines.length - 1; lIdx >= 0; lIdx -= 1) {
      const trimmed = lines[lIdx]!.trim();
      if (trimmed.startsWith('⏺')) {
        return formatToolLine(cleanTerminalMarkdown(trimmed), maxWidth, measureTextWidth, '» ');
      }
    }
  }

  return oneMeasuredTerminalLine('» Executing on Mac…', maxWidth, measureTextWidth);
}

/** Strip markdown link targets and U+0060 backticks (missing from G2 LVGL font). */
export function cleanTerminalMarkdown(value: string): string {
  return value
    .replace(/\[([^\]\n]+)\]\((?:https?:\/\/|file:\/\/)[^)\s]*\)/giu, '$1')
    .replace(/`+/gu, '');
}

function formatTerminalMessage(
  message: TerminalConversationMessage,
  maxWidth: number,
  measureTextWidth: (text: string) => number,
): TerminalLayeredLine[] {
  if (message.role === 'user') {
    const cleaned = cleanTerminalMarkdown(message.text.replace(/^\s*(?:YOU\s*>\s*|>\s*)/iu, ''));
    return wrapPrefixedBlock(cleaned, USER_PREFIX, USER_INDENT, maxWidth, measureTextWidth)
      .map((text) => ({ layer: 'dim', text }));
  }

  if (message.role === 'status') {
    const out: TerminalLayeredLine[] = [];
    for (const rawLine of message.text.replace(/\r\n?/gu, '\n').split('\n')) {
      const trimmed = rawLine.trim();
      if (!trimmed) continue;
      if (isApprovalLine(trimmed)) continue;
      if (trimmed.startsWith('⏺')) {
        out.push({ layer: 'dim', text: formatToolLine(cleanTerminalMarkdown(trimmed), maxWidth, measureTextWidth) });
        continue;
      }
      const normalized = stripTerminalModelIds(cleanTerminalMarkdown(
        trimmed
          .replace(/^\[!\]\s*/u, '')
          .replace(/^!\s*/u, '')
          .replace(/^\[resumed\]\s*/iu, 'Resumed ')
          .replace(/\s*[—-]\s*say\s+['"“]?terminal\s+approve.*$/iu, ''),
      ));
      if (!normalized) continue;
      for (const line of wrapPrefixedBlock(normalized, NOTICE_PREFIX, NOTICE_INDENT, maxWidth, measureTextWidth)) {
        out.push({ layer: 'dim', text: line });
      }
    }
    return out;
  }

  const out: TerminalLayeredLine[] = [];
  const rawLines = message.text
    .replace(/^\s*AGENT\s*>\s*/iu, '')
    .replace(/\r\n?/gu, '\n')
    .split('\n');
  for (const rawLine of rawLines) {
    const trimmed = rawLine.trim();
    if (!trimmed) {
      if (out.length > 0 && out[out.length - 1]?.layer !== 'blank') {
        out.push({ layer: 'blank', text: ' ' });
      }
      continue;
    }
    if (isApprovalLine(trimmed)) continue;
    if (trimmed.startsWith('⏺')) {
      if (out[out.length - 1]?.layer === 'blank') out.pop();
      out.push({ layer: 'dim', text: formatToolLine(cleanTerminalMarkdown(trimmed), maxWidth, measureTextWidth) });
      continue;
    }
    const cleanLine = cleanTerminalMarkdown(trimmed);
    if (!cleanLine.trim()) continue;
    for (const wrapped of wrapToWidth(cleanLine, maxWidth, measureTextWidth)) {
      out.push({ layer: 'bright', text: wrapped });
    }
  }
  while (out[out.length - 1]?.layer === 'blank') out.pop();
  return out;
}

function messagesFor(model: AgentTerminalHudModel): readonly TerminalConversationMessage[] {
  if (model.messages !== undefined && model.messages.length > 0) {
    return model.messages;
  }
  if (model.state === 'ready' || model.state === 'settled') {
    const activity = stripTerminalModelIds(model.activity);
    if (model.messages !== undefined || !activity || /^ready\b/iu.test(activity)) {
      return [];
    }
  }
  const fallback = stripTerminalModelIds(model.terminalReason ?? '')
    || stripTerminalModelIds(model.activity);
  if (!fallback || /^(?:ready|working[.…]*)$/iu.test(fallback)) return [];
  return [{ id: '__activity', role: 'status', text: fallback }];
}

/** Truthful 1-line footer for `terminal-foot` (`textColor: 2`, verified G2 glyphs only). */
export function nativeTerminalFooter(
  model: AgentTerminalHudModel,
  older: number,
  newer: number,
  options: {
    promptVisible?: boolean;
    promptTranscribing?: boolean;
    elapsedSeconds?: number;
    spinnerIndex?: number;
    measureTextWidth?: (text: string) => number;
  } = {},
): string {
  const measure = options.measureTextWidth ?? firmwareLineWidth;
  const maxWidth = NATIVE_TERMINAL_GEOMETRY.footTextWidth;

  if (options.promptVisible) {
    return oneMeasuredTerminalLine(
      options.promptTranscribing
        ? '■ ■ □ Transcribing… · 2x: cancel'
        : '● Listening · tap: done · 2x: cancel',
      maxWidth,
      measure,
    );
  }

  if ((model.approvals ?? 0) > 0) {
    const switchHint = model.supportsSessionMenu ? ' · menu: agent' : '';
    return oneMeasuredTerminalLine(
      `tap: approve · swipe: deny${switchHint} · 2x: sessions`,
      maxWidth,
      measure,
    );
  }

  if (model.state === 'running') {
    const pulse = TERMINAL_WORKING_PULSES[
      Math.abs(options.spinnerIndex ?? 1) % TERMINAL_WORKING_PULSES.length
    ]!;
    const elapsed = options.elapsedSeconds !== undefined && options.elapsedSeconds >= 1
      ? ` · ${options.elapsedSeconds}s`
      : '';
    const scrollCue = newer > 0 ? ` · ▼ ${newer}` : (older > 0 ? ' · swipe: scroll' : '');
    const candidate = `${pulse} Working${elapsed}${scrollCue} · hold: stop · 2x: sessions`;
    if (combinedMeasure(measure)(candidate) <= maxWidth) return candidate;
    return oneMeasuredTerminalLine(
      `${pulse} Working${elapsed} · hold: stop · 2x: sessions`,
      maxWidth,
      measure,
    );
  }

  const primary = model.state === 'blocked'
    || model.state === 'unavailable'
    || model.state === 'approval_required'
    ? 'tap: retry'
    : 'tap: speak';

  const parts = [
    ...(newer > 0 ? [`▼ ${newer} newer`] : []),
    primary,
    ...(older > 0 || newer > 0 ? ['swipe: scroll'] : []),
    ...(model.supportsSessionMenu ? ['menu: agent'] : []),
    '2x: sessions',
  ];
  const full = parts.join(' · ');
  if (combinedMeasure(measure)(full) <= maxWidth) return full;
  const withoutMenu = parts.filter((p) => p !== 'menu: agent').join(' · ');
  return oneMeasuredTerminalLine(withoutMenu, maxWidth, measure);
}

function validLayout(layout: RebuildPageContainer, _page: NativeTerminalPage): boolean {
  const text = layout.textObject ?? [];
  const byId = (id: number, name: string) => text.find((item) => item.containerID === id && item.containerName === name);
  const head = byId(NativeTerminalContainer.Head.id, NativeTerminalContainer.Head.name);
  const roster = byId(NativeTerminalContainer.Roster.id, NativeTerminalContainer.Roster.name);
  const podDim = byId(NativeTerminalContainer.PodDim.id, NativeTerminalContainer.PodDim.name);
  const podBright = byId(NativeTerminalContainer.PodBright.id, NativeTerminalContainer.PodBright.name);
  const card = byId(NativeTerminalContainer.Card.id, NativeTerminalContainer.Card.name);
  const dim = byId(NativeTerminalContainer.Dim.id, NativeTerminalContainer.Dim.name);
  const bright = byId(NativeTerminalContainer.Bright.id, NativeTerminalContainer.Bright.name);
  const foot = byId(NativeTerminalContainer.Foot.id, NativeTerminalContainer.Foot.name);
  const all = [head, roster, podDim, podBright, card, dim, bright, foot];

  return layout.containerTotalNum === 8
    && text.length === 8
    && (layout.imageObject?.length ?? 0) === 0
    && (layout.listObject?.length ?? 0) === 0
    && text.filter((item) => item.isEventCapture === 1).length === 1
    && card?.isEventCapture === 1
    && card.content === ' '
    && all.every(
      (item) => item !== undefined && utf8ByteLength(item.content ?? '') <= TEXT_CONTAINER_MAX_BYTES,
    );
}

/**
 * Owns the 8-container Stacked Command Deck & Persistent Cockpit Telemetry
 * Agent Terminal surface. Installs the layout via `RebuildPageContainer` on
 * initial entry or `(podTier, podBorderWidth, podBorderColor, menuSignature)`
 * transitions, and uses selective `TextContainerUpgrade` writes for all 1s
 * working ticks, streaming tokens, spoken partials, lane roster updates, and scrolling.
 */
export class NativeTerminalSurface {
  private readonly viewport = new TerminalConversationViewport();
  private readonly measureTextWidth: (text: string) => number;
  private readonly imageHeader: () => boolean;
  private desired?: DesiredTerminal;
  private prompt?: TerminalPrompt;
  private active = false;
  private paused = false;
  private pageMounted = false;
  private dirty = false;
  private nextToken = 0;
  private visit = 0;
  private renderedToken = 0;
  private renderedPromptId?: string;
  private renderedLayoutKey = '';
  private committedPage?: NativeTerminalPage;
  private physicalHeadText = '';
  private physicalRosterText = '';
  private physicalPodDimText = '';
  private physicalPodBrightText = '';
  private physicalDimText = '';
  private physicalBrightText = '';
  private physicalFootText = '';
  private thinkingSince?: number;
  private lastCompletedDurationSeconds?: number;
  private spinnerIndex = 1;
  private lastPaintSucceeded = false;
  private draining?: Promise<void>;

  constructor(
    private readonly client: Pick<BridgeClient, 'require'>,
    private readonly layout: NativeTerminalLayoutFactory,
    private readonly replacePage: (page: RebuildPageContainer) => Promise<boolean>,
    options: NativeTerminalSurfaceOptions = {},
  ) {
    this.measureTextWidth = options.measureTextWidth ?? firmwareLineWidth;
    this.imageHeader = options.imageHeader ?? (() => false);
  }

  async present(
    model: AgentTerminalHudModel,
    status?: string,
    isCurrent: () => boolean = () => true,
  ): Promise<boolean> {
    if (!current(isCurrent) || this.paused) return false;
    const copy = copyModel(model);
    const key = this.conversationKey(copy);
    const entering = !this.active || this.desired === undefined;
    const conversationChanged = !entering
      && this.desired !== undefined
      && this.conversationKey(this.desired.model) !== key;
    if (entering) this.visit += 1;
    const retainedStatus = !entering ? this.desired?.status : undefined;
    const nextStatus = status?.trim()
      ? stripTerminalModelIds(status)
      : retainedStatus;
    const desired: DesiredTerminal = {
      visit: this.visit,
      token: ++this.nextToken,
      model: copy,
      ...(nextStatus ? { status: nextStatus } : {}),
      isCurrent,
    };
    this.desired = desired;
    this.active = true;
    this.paused = false;
    if (entering || conversationChanged) {
      this.thinkingSince = undefined;
      this.lastCompletedDurationSeconds = undefined;
      this.spinnerIndex = 1;
    }
    const terminalWorking = copy.state === 'running' && (copy.approvals ?? 0) === 0;
    if (terminalWorking) {
      this.lastCompletedDurationSeconds = undefined;
      if (this.thinkingSince === undefined) {
        this.thinkingSince = Date.now();
        this.spinnerIndex = 1;
      }
    } else {
      if (this.thinkingSince !== undefined && (copy.state === 'ready' || copy.state === 'settled')) {
        this.lastCompletedDurationSeconds = Math.max(1, Math.floor((Date.now() - this.thinkingSince) / 1000));
      } else if (
        copy.state === 'cancelled'
        || copy.state === 'failed'
        || (copy.messages ?? []).length === 0
      ) {
        this.lastCompletedDurationSeconds = undefined;
      }
      this.thinkingSince = undefined;
      this.spinnerIndex = 1;
    }
    if (entering) {
      this.resetPhysicalCache();
      this.renderedPromptId = undefined;
      this.prompt = undefined;
    } else if (conversationChanged) {
      this.prompt = undefined;
      this.renderedPromptId = undefined;
    }
    this.dirty = true;
    await this.ensureDrain();
    return this.desired === desired && this.renderedToken === desired.token
      && this.lastPaintSucceeded && current(isCurrent);
  }

  async showPrompt(
    id: string,
    question: string,
    isCurrent: () => boolean = () => true,
  ): Promise<boolean> {
    if (!this.canInteract() || !validQuestion(id, question) || !current(isCurrent)) return false;
    const candidate: TerminalPrompt = { id, question, isCurrent };
    const existing = this.prompt;
    if (existing?.id === id) {
      return existing.question === question && this.renderedPromptId === id
        && this.lastPaintSucceeded && current(existing.isCurrent);
    }
    this.prompt = candidate;
    this.dirty = true;
    this.bumpDesired();
    await this.ensureDrain();
    return this.prompt?.id === id && this.renderedPromptId === id
      && this.lastPaintSucceeded && current(isCurrent);
  }

  async showPromptPartial(id: string, text: string): Promise<boolean> {
    const existing = this.prompt;
    if (!this.canInteract() || existing?.id !== id || !current(existing.isCurrent)) return false;
    if (text.length > 600 || text.includes('\0')) return false;
    const clean = text.replace(/\s+/gu, ' ').trim();
    const nextPartial = clean.length > 0 ? clean : undefined;
    const nextTranscribing = clean.length > 0 ? existing.transcribing : false;
    if (existing.partial === nextPartial && existing.transcribing === nextTranscribing) {
      return this.renderedPromptId === id && this.lastPaintSucceeded && current(existing.isCurrent);
    }
    const updated: TerminalPrompt = {
      id: existing.id,
      question: existing.question,
      isCurrent: existing.isCurrent,
      ...(nextPartial !== undefined ? { partial: nextPartial } : {}),
      ...(nextTranscribing ? { transcribing: true } : {}),
    };
    this.prompt = updated;
    this.dirty = true;
    this.bumpDesired();
    await this.ensureDrain();
    return this.prompt?.id === id && this.prompt.partial === nextPartial
      && this.renderedPromptId === id && this.lastPaintSucceeded && current(updated.isCurrent);
  }

  async showPromptTranscribing(id: string): Promise<boolean> {
    const existing = this.prompt;
    if (!this.canInteract() || existing?.id !== id || !current(existing.isCurrent)) return false;
    if (existing.transcribing === true) {
      return this.renderedPromptId === id && this.lastPaintSucceeded && current(existing.isCurrent);
    }
    const updated: TerminalPrompt = {
      ...existing,
      transcribing: true,
    };
    this.prompt = updated;
    this.dirty = true;
    this.bumpDesired();
    await this.ensureDrain();
    return this.prompt?.id === id && this.prompt.transcribing === true
      && this.renderedPromptId === id && this.lastPaintSucceeded && current(updated.isCurrent);
  }

  async setStatus(status: string): Promise<boolean> {
    if (!this.canInteract() || !this.desired) return false;
    const clean = stripTerminalModelIds(status);
    if (!clean || clean === this.desired.status) return true;
    this.desired = { ...this.desired, status: clean, token: ++this.nextToken };
    this.dirty = true;
    await this.ensureDrain();
    return this.desired?.status === clean && this.lastPaintSucceeded;
  }

  async dismissPrompt(id: string): Promise<boolean> {
    if (!this.canInteract() || this.prompt?.id !== id) return false;
    this.prompt = undefined;
    this.dirty = true;
    this.bumpDesired();
    await this.ensureDrain();
    return this.prompt === undefined && this.renderedPromptId === undefined
      && this.lastPaintSucceeded;
  }

  scroll(direction: 'up' | 'down'): boolean {
    if (!this.canInteract() || this.prompt || (this.desired?.model.approvals ?? 0) > 0) return false;
    if (!this.viewport.scroll(direction)) return false;
    if (!this.desired) return false;
    this.bumpDesired();
    this.dirty = true;
    void this.ensureDrain();
    return true;
  }

  isActive(): boolean { return this.active; }

  renderedPage(): Readonly<NativeTerminalPage> | undefined {
    return this.committedPage;
  }

  isThinking(): boolean {
    return this.canInteract() && this.thinkingSince !== undefined && this.prompt === undefined;
  }

  /** Advance the local working block pulse, sliding bar, and MM:SS clock via `TextContainerUpgrade`. */
  tick(): boolean {
    if (!this.isThinking()) return false;
    this.spinnerIndex = (this.spinnerIndex + 1) % TERMINAL_WORKING_PULSES.length;
    this.bumpDesired();
    this.dirty = true;
    void this.ensureDrain();
    return true;
  }

  exportState(): NativeTerminalSurfaceState {
    return { version: 1, viewport: this.viewport.exportState() };
  }

  importState(raw: unknown): boolean {
    if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) return false;
    const value = raw as Record<string, unknown>;
    if (value.version !== 1) return false;
    if (this.active) this.clearVisit();
    return this.viewport.importState(value.viewport);
  }

  async repaint(): Promise<boolean> {
    if (!this.canInteract() || !this.desired) return false;
    await this.whenIdle();
    if (!this.canInteract() || !this.desired) return false;
    const desired = this.desired;
    this.resetPhysicalCache();
    this.bumpDesired();
    this.dirty = true;
    await this.ensureDrain();
    return this.desired !== desired
      && this.pageMounted && this.lastPaintSucceeded;
  }

  async whenIdle(): Promise<void> {
    for (;;) {
      const work = this.draining;
      if (!work) return;
      await work;
      if (this.draining === work) return;
    }
  }

  async pauseForHandoff(): Promise<boolean> {
    if (!this.active || this.paused) return false;
    this.paused = true;
    this.dirty = false;
    await this.whenIdle();
    return this.active && this.paused;
  }

  completeHandoff(): boolean {
    if (!this.active || !this.paused) return false;
    this.clearVisit();
    return true;
  }

  async resume(): Promise<boolean> {
    if (!this.active || !this.paused || !this.desired) return false;
    this.paused = false;
    this.resetPhysicalCache();
    this.bumpDesired();
    this.dirty = true;
    await this.ensureDrain();
    return this.active && !this.paused && this.pageMounted && this.lastPaintSucceeded;
  }

  async resumeAfterFailedHandoff(): Promise<boolean> { return this.resume(); }

  retire(): boolean {
    if (!this.active) return false;
    this.clearVisit();
    return true;
  }

  retireForHandoff(): boolean { return this.retire(); }

  private canInteract(): boolean {
    return this.active && !this.paused && this.desired !== undefined;
  }

  private canWrite(): boolean {
    return this.canInteract();
  }

  private conversationKey(model: AgentTerminalHudModel): string {
    return model.conversationId?.trim() || `agent:${terminalHeadTitle(model.focus)}`;
  }

  private bumpDesired(): void {
    if (!this.desired) return;
    this.desired = { ...this.desired, token: ++this.nextToken };
  }

  private resetPhysicalCache(): void {
    this.pageMounted = false;
    this.renderedLayoutKey = '';
    this.physicalHeadText = '';
    this.physicalRosterText = '';
    this.physicalPodDimText = '';
    this.physicalPodBrightText = '';
    this.physicalDimText = '';
    this.physicalBrightText = '';
    this.physicalFootText = '';
  }

  private resolvePodGeometry(
    model: AgentTerminalHudModel,
    prompt: TerminalPrompt | undefined,
  ): {
    podTier: TerminalPodTier;
    podBorderWidth: 1 | 2;
    podBorderColor: number;
    podHeight: number;
    podInnerHeight: number;
    podInset: number;
    cardY: number;
    cardHeight: number;
    bodyY: number;
    bodyHeight: number;
    bodyLineCapacity: 3 | 4 | 5;
  } {
    const approvals = prompt === undefined ? (model.approvals ?? 0) : 0;
    const isBlocked = model.state === 'blocked'
      || model.state === 'unavailable'
      || model.state === 'approval_required';

    if (prompt !== undefined || approvals > 0 || isBlocked) {
      const podBorderWidth: 1 | 2 = approvals > 0 ? 2 : 1;
      const podBorderColor = approvals > 0 ? 15 : 12;
      const podInset = NATIVE_TERMINAL_GEOMETRY.podPadding + podBorderWidth;
      const podInnerHeight = 3 * FIRMWARE_LINE_HEIGHT; // 81
      const podHeight = podInnerHeight + 2 * podInset; // 87 or 85
      return {
        podTier: 'expanded',
        podBorderWidth,
        podBorderColor,
        podHeight,
        podInnerHeight,
        podInset,
        cardY: 150,
        cardHeight: 105,
        bodyY: 154,
        bodyHeight: 3 * FIRMWARE_LINE_HEIGHT, // 81
        bodyLineCapacity: 3,
      };
    }

    if (model.state === 'running') {
      const podBorderWidth: 1 = 1;
      const podInset = NATIVE_TERMINAL_GEOMETRY.podPadding + podBorderWidth; // 2
      const podInnerHeight = 2 * FIRMWARE_LINE_HEIGHT; // 54
      const podHeight = podInnerHeight + 2 * podInset; // 58
      return {
        podTier: 'working',
        podBorderWidth,
        podBorderColor: 12,
        podHeight,
        podInnerHeight,
        podInset,
        cardY: 122,
        cardHeight: 133,
        bodyY: 125,
        bodyHeight: 4 * FIRMWARE_LINE_HEIGHT, // 108
        bodyLineCapacity: 4,
      };
    }

    const podBorderWidth: 1 = 1;
    const podInset = NATIVE_TERMINAL_GEOMETRY.podPadding + podBorderWidth; // 2
    const podInnerHeight = FIRMWARE_LINE_HEIGHT; // 27
    const podHeight = podInnerHeight + 2 * podInset; // 31
    return {
      podTier: 'compact',
      podBorderWidth,
      podBorderColor: model.state === 'failed' ? 10 : 5,
      podHeight,
      podInnerHeight,
      podInset,
      cardY: 95,
      cardHeight: 160,
      bodyY: 98,
      bodyHeight: 5 * FIRMWARE_LINE_HEIGHT, // 135
      bodyLineCapacity: 5,
    };
  }

  private composePodText(
    model: AgentTerminalHudModel,
    prompt: TerminalPrompt | undefined,
    podTier: TerminalPodTier,
    podMaxWidth: number,
    older: number,
    newer: number,
    elapsedSeconds: number | undefined,
  ): { podDimText: string; podBrightText: string } {
    const agentTitle = terminalAgentTitle(model.focus);
    const approvals = prompt === undefined ? (model.approvals ?? 0) : 0;

    if (podTier === 'expanded') {
      if (prompt !== undefined) {
        const header = prompt.transcribing
          ? oneMeasuredTerminalLine('■ ■ □ TRANSCRIBING… · 2x: cancel', podMaxWidth, this.measureTextWidth)
          : oneMeasuredTerminalLine('● LISTENING · tap: send · 2x: cancel', podMaxWidth, this.measureTextWidth);
        const partial = prompt.partial?.replace(/\s+/gu, ' ').trim();
        if (!partial) {
          const placeholder = oneMeasuredTerminalLine(
            `> Speak instruction for ${agentTitle}…`,
            podMaxWidth,
            this.measureTextWidth,
          );
          return {
            podBrightText: [header, ' ', ' '].join('\n'),
            podDimText: [' ', placeholder, ' '].join('\n'),
          };
        }
        const wrapped = wrapPrefixedBlock(partial, USER_PREFIX, USER_INDENT, podMaxWidth, this.measureTextWidth);
        const tail = wrapped.length <= 2 ? wrapped : [`> …${wrapped[wrapped.length - 2]!.trim()}`, wrapped[wrapped.length - 1]!];
        const row2 = oneMeasuredTerminalLine(tail[0] ?? ' ', podMaxWidth, this.measureTextWidth);
        const row3 = tail[1] ? oneMeasuredTerminalLine(tail[1], podMaxWidth, this.measureTextWidth) : ' ';
        return {
          podBrightText: [header, row2, row3].join('\n'),
          podDimText: [' ', ' ', ' '].join('\n'),
        };
      }

      if (approvals > 0) {
        const title = approvals > 1
          ? `◆ APPROVE TOOL (1/${approvals}) · ▶ TAP: ALLOW · SWIPE: DENY`
          : '◆ APPROVE TOOL · ▶ TAP: ALLOW · SWIPE: DENY';
        const line1 = oneMeasuredTerminalLine(title, podMaxWidth, this.measureTextWidth);
        const summary = cleanTerminalMarkdown(approvalSummaryFor(model));
        const wrapped = wrapToWidth(summary, podMaxWidth, this.measureTextWidth);
        const line2 = oneMeasuredTerminalLine(wrapped[0] ?? 'Tool execution requested', podMaxWidth, this.measureTextWidth);
        const rest = wrapped.length > 1
          ? wrapped.slice(1).join(' ')
          : 'Confirm tool execution on glasses';
        const line3 = oneMeasuredTerminalLine(rest, podMaxWidth, this.measureTextWidth);
        return {
          podBrightText: [line1, line2, ' '].join('\n'),
          podDimText: [' ', ' ', line3].join('\n'),
        };
      }

      // Blocked / Unavailable / Approval Required
      const line1 = oneMeasuredTerminalLine('◆ CONNECTION NEEDED · tap: retry', podMaxWidth, this.measureTextWidth);
      const reason = cleanTerminalMarkdown(
        stripTerminalModelIds(model.terminalReason ?? '') || stripTerminalModelIds(model.activity) || 'Check JOAT Brain connection.',
      );
      const wrapped = wrapToWidth(reason, podMaxWidth, this.measureTextWidth);
      const line2 = oneMeasuredTerminalLine(wrapped[0] ?? ' ', podMaxWidth, this.measureTextWidth);
      const line3 = wrapped.length > 1
        ? oneMeasuredTerminalLine(wrapped.slice(1).join(' '), podMaxWidth, this.measureTextWidth)
        : ' ';
      return {
        podBrightText: [line1, ' ', ' '].join('\n'),
        podDimText: [' ', line2, line3].join('\n'),
      };
    }

    if (podTier === 'working') {
      const idx = Math.abs(this.spinnerIndex) % TERMINAL_WORKING_PULSES.length;
      const pulse = TERMINAL_WORKING_PULSES[idx]!;
      const bar = TERMINAL_WORKING_BARS[idx % TERMINAL_WORKING_BARS.length]!;
      const clock = formatMmSs(elapsedSeconds ?? 0);
      const tools = countLatestTurnTools(model);
      const stepTag = tools > 0 ? `  step ${tools}` : '';
      const candidate = `${pulse} WORKING · ${clock}   ${bar}${stepTag}`;
      const line1 = combinedMeasure(this.measureTextWidth)(candidate) <= podMaxWidth
        ? candidate
        : oneMeasuredTerminalLine(`${pulse} WORKING · ${clock}  ${bar}`, podMaxWidth, this.measureTextWidth);
      const line2 = extractWorkingStepLine(model, podMaxWidth, this.measureTextWidth);
      return {
        podBrightText: `${line1}\n `,
        podDimText: ` \n${line2}`,
      };
    }

    // `podTier === 'compact'` (single-layer justified line so LVGL never strips leading spaces!)
    const scrollStatus = newer > 0
      ? (older > 0 ? `▲ ${older} · ▼ ${newer} newer` : `▼ ${newer} newer`)
      : (older > 0 ? `▲ ${older} older · at bottom` : '');

    if (model.state === 'failed') {
      const reason = stripTerminalModelIds(model.terminalReason ?? '');
      const left = reason ? `◆ RUN FAILED · ${reason}` : '◆ RUN FAILED · tap: speak';
      return {
        podBrightText: justifySingleLayerLine(left, scrollStatus, podMaxWidth, this.measureTextWidth),
        podDimText: ' ',
      };
    }

    const tools = countLatestTurnTools(model);
    const toolLabel = tools > 0 ? ` · ${tools} ${tools === 1 ? 'tool' : 'tools'}` : '';
    if (this.lastCompletedDurationSeconds !== undefined) {
      const left = `● DONE in ${formatMmSs(this.lastCompletedDurationSeconds)}${toolLabel}`;
      return {
        podBrightText: justifySingleLayerLine(left, scrollStatus, podMaxWidth, this.measureTextWidth),
        podDimText: ' ',
      };
    }

    const userTurns = (model.messages ?? []).filter((m) => m.role === 'user').length;
    const turnsLabel = userTurns > 0 ? ` · ${userTurns} ${userTurns === 1 ? 'turn' : 'turns'}` : '';
    const left = `● READY${turnsLabel}${toolLabel}`;
    return {
      podBrightText: ' ',
      podDimText: justifySingleLayerLine(left, scrollStatus, podMaxWidth, this.measureTextWidth),
    };
  }

  private pageFor(desired: DesiredTerminal, prompt: TerminalPrompt | undefined): NativeTerminalPage | undefined {
    if (!current(desired.isCurrent)) return undefined;
    if (prompt && (!validQuestion(prompt.id, prompt.question) || !current(prompt.isCurrent))) {
      return undefined;
    }

    const geom = this.resolvePodGeometry(desired.model, prompt);
    const bodyWidth = NATIVE_TERMINAL_GEOMETRY.bodyTextWidth;
    const podMaxWidth = Math.min(
      NATIVE_TERMINAL_GEOMETRY.podTextWidth,
      NATIVE_TERMINAL_GEOMETRY.podWidth - 2 * geom.podInset - 4,
    );

    const view = this.viewport.viewLayered(
      this.conversationKey(desired.model),
      messagesFor(desired.model),
      geom.bodyLineCapacity,
      (message) => formatTerminalMessage(message, bodyWidth, this.measureTextWidth),
      desired.model.historyTruncated,
      `${bodyWidth}|${MAX_LINE_UNITS}|${geom.bodyLineCapacity}`,
    );

    const agentTitle = terminalAgentTitle(desired.model.focus);
    const approvals = prompt === undefined ? (desired.model.approvals ?? 0) : 0;
    const visibleRows: TerminalLayeredLine[] = view.rows.length > 0
      ? view.rows.slice(0, geom.bodyLineCapacity)
      : (prompt === undefined && approvals === 0 && desired.model.state !== 'running')
        ? [{ layer: 'dim', text: oneMeasuredTerminalLine(`Tap to speak to ${agentTitle}.`, bodyWidth, this.measureTextWidth) }]
        : [];

    const combined: TerminalLayeredLine[] = [];
    if (approvals > 0) {
      // Dim context rows inside StreamCard while Approval Pod holds bright focus above.
      for (const row of visibleRows) {
        combined.push(row.layer === 'blank' ? { layer: 'blank', text: ' ' } : { layer: 'dim', text: row.text });
      }
    } else {
      for (const row of visibleRows) {
        combined.push(row);
      }
    }
    while (combined.length < geom.bodyLineCapacity) {
      combined.push({ layer: 'blank', text: ' ' });
    }

    const aligned = combined.slice(0, geom.bodyLineCapacity);
    const dimLines = aligned.map((row) => (row.layer === 'dim' && row.text.trim() ? row.text : ' '));
    const brightLines = aligned.map((row) => (row.layer === 'bright' && row.text.trim() ? row.text : ' '));

    const elapsedSeconds = this.thinkingSince !== undefined
      ? Math.max(0, Math.floor((Date.now() - this.thinkingSince) / 1000))
      : undefined;

    const headRaw = desired.status || `JOAT · ${terminalHeadTitle(desired.model.focus)}`;
    const headText = fitUtf8(
      oneMeasuredTerminalLine(stripTerminalModelIds(headRaw), NATIVE_TERMINAL_GEOMETRY.headTextWidth, this.measureTextWidth),
      TEXT_CONTAINER_MAX_BYTES,
    );
    const rosterText = fitUtf8(
      formatTerminalRosterLine(desired.model, prompt !== undefined, NATIVE_TERMINAL_GEOMETRY.rosterTextWidth, this.measureTextWidth),
      TEXT_CONTAINER_MAX_BYTES,
    );
    const pod = this.composePodText(
      desired.model,
      prompt,
      geom.podTier,
      podMaxWidth,
      view.older,
      view.newer,
      elapsedSeconds,
    );
    const podDimText = fitUtf8(pod.podDimText || ' ', TEXT_CONTAINER_MAX_BYTES);
    const podBrightText = fitUtf8(pod.podBrightText || ' ', TEXT_CONTAINER_MAX_BYTES);
    const dimText = fitUtf8(dimLines.join('\n'), TEXT_CONTAINER_MAX_BYTES);
    const brightText = fitUtf8(brightLines.join('\n'), TEXT_CONTAINER_MAX_BYTES);
    const footText = fitUtf8(
      nativeTerminalFooter(desired.model, view.older, view.newer, {
        promptVisible: prompt !== undefined,
        promptTranscribing: prompt?.transcribing === true,
        elapsedSeconds,
        spinnerIndex: this.spinnerIndex,
        measureTextWidth: this.measureTextWidth,
      }),
      TEXT_CONTAINER_MAX_BYTES,
    );

    const menuLead = computeMenuLead(desired.model);
    const menuSig = menuLead.map((m) => m.id).join(',');
    const layoutKey = `${geom.podTier}:${geom.podBorderWidth}:${geom.podBorderColor}:${menuSig}`;

    return {
      headText,
      rosterText,
      podTier: geom.podTier,
      podBorderWidth: geom.podBorderWidth,
      podBorderColor: geom.podBorderColor,
      podHeight: geom.podHeight,
      podInnerHeight: geom.podInnerHeight,
      podInset: geom.podInset,
      podDimText,
      podBrightText,
      cardY: geom.cardY,
      cardHeight: geom.cardHeight,
      bodyY: geom.bodyY,
      bodyHeight: geom.bodyHeight,
      bodyLineCapacity: geom.bodyLineCapacity,
      dimLines,
      brightLines,
      dimText,
      brightText,
      footText,
      conversationKey: this.conversationKey(desired.model),
      older: view.older,
      newer: view.newer,
      state: desired.model.state,
      menuLead,
      layoutKey,
      ...(prompt ? { promptId: prompt.id } : {}),
    };
  }

  private ensureDrain(): Promise<void> {
    if (this.draining) return this.draining;
    const work = this.drain();
    const tracked = work.finally(() => {
      if (this.draining !== tracked) return;
      this.draining = undefined;
      if (this.dirty && this.canWrite()) void this.ensureDrain();
    });
    this.draining = tracked;
    return tracked;
  }

  private async drain(): Promise<void> {
    while (this.canWrite() && this.dirty) {
      this.dirty = false;
      const desired = this.desired;
      if (!desired) return;
      const prompt = this.prompt && current(this.prompt.isCurrent) ? this.prompt : undefined;
      if (this.prompt && !prompt) this.prompt = undefined;
      const page = this.pageFor(desired, prompt);
      if (!page) {
        this.lastPaintSucceeded = false;
        continue;
      }
      const snapshot: RenderSnapshot = { desired, prompt, page };
      const canUpgradeInPlace = this.pageMounted && this.renderedLayoutKey === page.layoutKey;
      let painted = canUpgradeInPlace
        ? await this.upgradeContainers(snapshot)
        : await this.rebuild(snapshot);
      if (!painted && canUpgradeInPlace && this.snapshotCurrent(snapshot)) {
        this.resetPhysicalCache();
        painted = await this.rebuild(snapshot);
      }
      if (!this.snapshotCurrent(snapshot)) continue;
      this.lastPaintSucceeded = painted;
      if (!painted) continue;
      this.pageMounted = true;
      this.renderedLayoutKey = page.layoutKey;
      this.renderedToken = desired.token;
      this.renderedPromptId = prompt?.id;
      this.committedPage = page;
    }
  }

  private snapshotCurrent(snapshot: RenderSnapshot): boolean {
    return this.canWrite()
      && this.desired === snapshot.desired
      && this.desired.token === snapshot.desired.token
      && this.prompt === snapshot.prompt
      && current(snapshot.desired.isCurrent)
      && (snapshot.prompt === undefined || current(snapshot.prompt.isCurrent));
  }

  private async rebuild(snapshot: RenderSnapshot): Promise<boolean> {
    if (!this.snapshotCurrent(snapshot)) return false;
    let layout: RebuildPageContainer;
    try { layout = this.layout(snapshot.page); } catch { return false; }
    if (!validLayout(layout, snapshot.page)) return false;
    try {
      const replaced = await this.replacePage(layout);
      if (replaced && this.active && this.desired?.visit === snapshot.desired.visit) {
        this.pageMounted = true;
        this.renderedLayoutKey = snapshot.page.layoutKey;
        this.physicalHeadText = snapshot.page.headText;
        this.physicalRosterText = snapshot.page.rosterText;
        this.physicalPodDimText = snapshot.page.podDimText;
        this.physicalPodBrightText = snapshot.page.podBrightText;
        this.physicalDimText = snapshot.page.dimText;
        this.physicalBrightText = snapshot.page.brightText;
        this.physicalFootText = snapshot.page.footText;
      }
      return replaced;
    } catch { return false; }
  }

  private async upgradeContainers(snapshot: RenderSnapshot): Promise<boolean> {
    if (!this.snapshotCurrent(snapshot)) return false;

    const steps: Array<{
      skip?: boolean;
      id: number;
      name: string;
      next: string;
      prev: () => string;
      commit: (val: string) => void;
    }> = [
      {
        skip: this.imageHeader(),
        id: NativeTerminalContainer.Head.id,
        name: NativeTerminalContainer.Head.name,
        next: snapshot.page.headText,
        prev: () => this.physicalHeadText,
        commit: (v) => { this.physicalHeadText = v; },
      },
      {
        id: NativeTerminalContainer.Roster.id,
        name: NativeTerminalContainer.Roster.name,
        next: snapshot.page.rosterText,
        prev: () => this.physicalRosterText,
        commit: (v) => { this.physicalRosterText = v; },
      },
      {
        id: NativeTerminalContainer.PodDim.id,
        name: NativeTerminalContainer.PodDim.name,
        next: snapshot.page.podDimText,
        prev: () => this.physicalPodDimText,
        commit: (v) => { this.physicalPodDimText = v; },
      },
      {
        id: NativeTerminalContainer.PodBright.id,
        name: NativeTerminalContainer.PodBright.name,
        next: snapshot.page.podBrightText,
        prev: () => this.physicalPodBrightText,
        commit: (v) => { this.physicalPodBrightText = v; },
      },
      {
        id: NativeTerminalContainer.Dim.id,
        name: NativeTerminalContainer.Dim.name,
        next: snapshot.page.dimText,
        prev: () => this.physicalDimText,
        commit: (v) => { this.physicalDimText = v; },
      },
      {
        id: NativeTerminalContainer.Bright.id,
        name: NativeTerminalContainer.Bright.name,
        next: snapshot.page.brightText,
        prev: () => this.physicalBrightText,
        commit: (v) => { this.physicalBrightText = v; },
      },
      {
        id: NativeTerminalContainer.Foot.id,
        name: NativeTerminalContainer.Foot.name,
        next: snapshot.page.footText,
        prev: () => this.physicalFootText,
        commit: (v) => { this.physicalFootText = v; },
      },
    ];

    for (const step of steps) {
      if (step.skip) continue;
      const previous = step.prev();
      if (previous === step.next) continue;
      const ok = await this.upgradeOne(step.id, step.name, step.next, previous);
      if (!ok) return false;
      if (this.active && this.desired?.visit === snapshot.desired.visit) {
        step.commit(step.next);
      }
      if (!this.snapshotCurrent(snapshot)) return false;
    }

    return true;
  }

  private async upgradeOne(
    containerID: number,
    containerName: string,
    nextContent: string,
    previousContent: string,
  ): Promise<boolean> {
    const content = fitUtf8(nextContent, TEXT_CONTAINER_MAX_BYTES) || ' ';
    try {
      return await this.client.require().textContainerUpgrade(
        new TextContainerUpgrade({
          containerID,
          containerName,
          contentOffset: 0,
          contentLength: Math.max(previousContent.length, content.length),
          content,
        }),
      );
    } catch {
      return false;
    }
  }

  private clearVisit(): void {
    this.visit += 1;
    this.nextToken += 1;
    this.active = false;
    this.paused = false;
    this.dirty = false;
    this.desired = undefined;
    this.prompt = undefined;
    this.resetPhysicalCache();
    this.thinkingSince = undefined;
    this.lastCompletedDurationSeconds = undefined;
    this.spinnerIndex = 1;
    this.lastPaintSucceeded = false;
    this.renderedPromptId = undefined;
    this.committedPage = undefined;
  }
}
