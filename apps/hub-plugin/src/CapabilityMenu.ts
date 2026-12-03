import { OsEventTypeList, type EvenHubEvent } from '@evenrealities/even_hub_sdk';
import type { HudPresenter } from './HudPresenter';
import type { Settings } from './Settings';
import type { MacLink } from './MacLink';
import {
  PANEL_EXPANDED_HINT,
  POMODORO_EXPANDED_HINT,
} from './HudCanvasRenderer';
import type { ReminderCard } from './ReminderCard';
import { isCommsTitle, resolveMessagesViewState, type MessagesScreen } from './MessagesViewState';
import { PANEL_TAB_TITLES, panelTabForTitle, pomodoroBlockLabel, pomodoroRemainingMs, type PanelPageTab } from './PanelRail';

export { isCommsTitle };

/** Readers and plain text pages drawn as one firmware text page instead of
 * four image tiles: a reader the Mac pages, a result, a setup notice. A tap
 * on one of them reaches the Mac as its row zero (a reader's "tap: continue"
 * / "tap: confirm"). */
const TEXT_PAGE_TITLES = new Set([
  'MESSAGES · CONVERSATION', 'MAIL · CONVERSATION',
  'QUICKNOTES · NOTE', 'QUICKNOTES · DETAIL', QUICKNOTES_NOTE_TITLE,
  'QUICKNOTES · CUE', 'QUICKNOTES · PREP',
  'NOTIFICATIONS · DETAIL', 'NEWS · ARTICLE', 'SEARCH · RESULT',
  'MESSAGES · REVIEW', 'MESSAGES · COMPOSE', 'MESSAGES · SETUP', 'MESSAGES · ACCESS',
  'MESSAGES · RETRY', 'MESSAGES · SENT', 'MESSAGES · FAILED', 'MESSAGES · CANCELLED',
  'MESSAGES · UNCERTAIN',
  'MAIL · REVIEW', 'MAIL · COMPOSE', 'MAIL · SETUP', 'MAIL · ACCESS',
  'MAIL · RETRY', 'MAIL · SENT', 'MAIL · FAILED', 'MAIL · CANCELLED',
  'MAIL · UNCERTAIN',
  'ACTIVITY · EMPTY',
  'PLANNING · REFRESH', 'PLANNING · REMINDER', 'REMINDERS · DETAIL', 'AGENT TERMINAL · CHECK',
]);

/** Readers that are a review: the tap sends what the wearer has just read,
 * so it counts only on the very last page — the Mac's last page and the
 * last firmware page cut from it (the Mac's `_LAST_PAGE_TAP_TITLES`). */
const REVIEW_READER_TITLES = new Set(['MESSAGES · REVIEW', 'MAIL · REVIEW', 'AGENT TERMINAL · CHECK']);

/** The capability a page belongs to: its title before the first "·". */
function titleFamily(title: string): string {
  return title.trim().toUpperCase().split(' · ')[0] ?? '';
}

/** The expanded Pomodoro's first row on the firmware list: the raster page
 * drew a seconds countdown that cost one image tile every second over BLE.
 * The firmware list cannot be upgraded in place, so the row carries whole
 * minutes and the page is rebuilt once a minute (HudPresenter's panel
 * ticker at its 60 s granularity). */
export function pomodoroCountdownRow(pomodoro: HudPanelPomodoro | undefined, nowMs: number): string {
  if (!pomodoro) return 'Focus timer';
  if (pomodoro.phase === 'idle') return pomodoroBlockLabel(pomodoro);
  const minutes = Math.max(1, Math.ceil(pomodoroRemainingMs(pomodoro, nowMs) / 60_000));
  return `${pomodoroBlockLabel(pomodoro)} · ${minutes} min left`;
}

/** A Planning entry page is titled by its origin and kind. */
function usesTextPage(normalized: string): boolean {
  return TEXT_PAGE_TITLES.has(normalized)
    || /^(PLANNING|CALENDAR|TASKS) · (EVENT|REMINDER)$/u.test(normalized);
}

/** Every list is Even's own list except a reader, which is a text page. */
export function usesFirmwareList(
  surface: { title: string; selectable: boolean; nativeTextPage?: boolean },
): boolean {
  return !(surface.nativeTextPage ?? usesTextPage(surface.title.trim().toUpperCase()));
}

/** The menu's Reminders page (it replaced Planning and its calendar,
 * 2026-10-24). A Mac brain still titles its pages PLANNING, so both names
 * are the same visit. */
export const REMINDERS_TITLE = 'REMINDERS';
function isRemindersTitle(title: string | undefined): boolean {
  return title === REMINDERS_TITLE || title === 'PLANNING';
}

/** An open QuickNote (FEAT-002), Even's "New note" page: its words as they
 * are heard, a text page the Mac repaints in place. A long press held on it
 * talks a paragraph, a swipe reads back through it, 2x tap opens Save /
 * Discard / Cancel, and the glasses' menu carries Undo last input (and, from
 * the phone brain, AI cues and Prep notes). The brain decides what a tap
 * does: the Mac records or pauses, the phone opens the AI cues. */
const LIVE_NOTE_TITLE = QUICKNOTES_NOTE_TITLE;
/** The rows 2x tap leaves through to the open note: the finish question and
 * the discard confirmation. 2x tap on them returns to the note. */
const NOTE_QUESTION_TITLES = new Set(['QUICKNOTES · DISCARD?', 'QUICKNOTES · FINISH']);
/** Pages of an open or saved note the phone brain draws (Even's Conversate +
 * saved-note action sheet + selective reminder checklist): the AI cues & prep
 * list, one cue, the prep notes, `QUICKNOTES · ACTIONS`, and
 * `QUICKNOTES · REMINDERS`. 2x tap asks the brain (`quicknotes-back`), which
 * returns to the note reader, cues list, or live note. */
const NOTE_VIEW_TITLES = new Set([
  'QUICKNOTES · AI CUES', 'QUICKNOTES · CUE', 'QUICKNOTES · PREP',
  'QUICKNOTES · ACTIONS', 'QUICKNOTES · REMINDERS',
]);

/** The QuickNotes reader pages: a note the Mac pages, shown as a text page. */
function isQuickNotesReaderTitle(title: string): boolean {
  const normalized = title.trim().toUpperCase();
  return normalized === 'QUICKNOTES · DETAIL' || normalized === 'QUICKNOTES · NOTE';
}

import { reminderDueCompleteFor } from './ReminderDueReceipt';
import {
  CAPABILITIES,
  QUICKNOTES_NOTE_TITLE,
  VOICE_REQUEST_PREFIX,
  type InputEventPayload,
  type MessageUIMessage,
  type PromptPresentMessage,
  type AgentTerminalHudModel,
  type HandoffCapability,
  type HudPanelPomodoro,
  type PanelContentTab,
  type ProductivityHudModel,
  type TerminalPickerCardPayload,
} from './types';

/** What an expanded tab says before the Mac has pushed anything for it.
 * A page opened by hand is a control surface, so the empty line names the
 * gesture that fills it, never a phrase to say: voice works from anywhere
 * and the Mac pushes every tab's rows on its own. */
const PANEL_EMPTY_COPY: Readonly<Record<PanelPageTab, string>> = {
  news: 'No headlines yet — hold to refresh.',
  pomodoro: 'Timer not loaded — hold to retry.',
  search: 'Search not loaded — hold to retry.',
};

type ListEvent = NonNullable<EvenHubEvent['listEvent']>;

interface DataSurfaceSnapshot {
  planningNavigation?: { canGoBack: boolean; selectedIndex: number };
  /** Firmware-list conversation: the rows whose tap pages the thread. */
  pageControls?: { newerIndex?: number; olderIndex?: number };
  /** A reader shown as one firmware text page, paged locally by swipe. */
  nativeTextPage?: boolean;
  readerPage?: { id: string; index: number; count: number };
  quickNotesPage?: { index: number; count: number };
  title: string;
  contextLabel?: string;
  controlStartIndex?: number;
  planningEntries?: Array<{ time: string; kind: "event" | "reminder"; title: string } | null>;
  items: string[];
  selectable: boolean;
  hint?: string;
  reminderCard?: ReminderCard;
  terminalCard?: TerminalPickerCardPayload;
  selectedIndex: number;
  messagesRetry: boolean;
  messagesScreen?: MessagesScreen;
  /** An expanded panel tab keeps its rail lit, on the page and on the
   * list Back restores; without this the rail vanished on return. */
  railTab?: PanelPageTab;
  cuesEnabled?: boolean;
  noteCanCreateReminders?: boolean;
}

interface TerminalOpeningBinding {
  requestId: string;
  selectionId: string;
}

interface MessageSelectionBinding {
  readonly capability: 'MESSAGES' | 'MAIL';
  readonly requestId: string;
  readonly selectionId: string;
  readonly retiredActionIds: Set<string>;
  action?: { message: Readonly<MessageUIMessage>; readonly isCurrent: () => boolean };
}

const MESSAGE_UI_PREFIX = 'messages-ui-';
const MESSAGE_UI_STATES: readonly string[] = [
  'preparing', 'awaiting_input', 'awaiting_confirmation', 'sending',
  'cancelled', 'sent', 'failed', 'uncertain',
];
const MESSAGE_UI_KEYS = ['kind', 'requestId', 'selectionId', 'actionId', 'state', 'text'] as const;

function messageFinished(state: MessageUIMessage['state']): boolean {
  return state === 'cancelled' || state === 'sent' || state === 'failed' || state === 'uncertain';
}

function parseMessageUI(value: unknown): MessageUIMessage | undefined {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return;
  const data = value as Record<string, unknown>;
  if (Object.keys(data).length !== MESSAGE_UI_KEYS.length
    || !MESSAGE_UI_KEYS.every((key) => Object.prototype.hasOwnProperty.call(data, key))
    || data.kind !== 'message.ui'
    || typeof data.requestId !== 'string' || !/^[A-Za-z0-9._:-]{1,128}$/.test(data.requestId)
    || typeof data.selectionId !== 'string' || !/^[A-Za-z0-9._:-]{1,128}$/.test(data.selectionId)
    || typeof data.actionId !== 'string' || !data.actionId.startsWith(MESSAGE_UI_PREFIX)
    || !/^[A-Za-z0-9._:-]{1,96}$/.test(data.actionId)
    || typeof data.state !== 'string' || !MESSAGE_UI_STATES.includes(data.state)
    || typeof data.text !== 'string' || data.text.length > 1000
    || /\0|[\uD800-\uDFFF]/u.test(data.text)) return;
  return {
    kind: 'message.ui', requestId: data.requestId, selectionId: data.selectionId,
    actionId: data.actionId, state: data.state as MessageUIMessage['state'], text: data.text,
  };
}

const PLANNING_ANCHOR_MAX_UNIX_MS = 32_503_680_000_000;
/**
 * The native bridge itself has a bounded call deadline. Give it a small
 * allowance, then replace the local loading frame with an honest retry state
 * instead of leaving a wearer on a spinner indefinitely.
 */
const CAPABILITY_RESPONSE_TIMEOUT_MS = 12_000;
/** Failure pages stay readable before return; success receipts remain over
 * the promptly refreshed agenda. Monitoring follows the saved receipt. */
const PRODUCTIVITY_OUTCOME_RETURN_DELAY_MS = 5_000;

function isTerminalProductivityOutcome(phase: ProductivityHudModel['phase']): boolean {
  return phase === 'saved'
    || phase === 'monitoring'
    || phase === 'completed'
    || phase === 'failed'
    || phase === 'check'
    || phase === 'cancelled'
    || phase === 'not_saved';
}

function isPlanningAnchor(value: unknown): value is number {
  return typeof value === 'number'
    && Number.isSafeInteger(value)
    && value >= 0
    && value <= PLANNING_ANCHOR_MAX_UNIX_MS;
}

/**
 * The capability views behind the wearer's ONE menu.
 *
 * That menu is the firmware contextual menu (tap, then long-press): the
 * glasses draw it from the CAPABILITIES rows in types.ts, zero image tiles.
 * This class no longer draws a menu of its own — it opens what the wearer
 * picked and owns the pages beneath it.
 *
 * View machine, and what double-click means in each state:
 *   home ──firmware menu──▶ data view, settings, or direct action
 *   settings/data ──double-click──▶ home  (double-click is BACK, always)
 */

const SETTINGS_SURFACE = {
  title: 'PHONE CONTROLS',
  // GesturePolicy owns the source-independent Back meaning.
  hint: '2x tap: back',
} as const;

export function isActionLifecycleTitle(title?: string): boolean {
  return title?.trim().toUpperCase().startsWith('ACTION ·') ?? false;
}

export class CapabilityMenu {
  private view: 'closed' | 'transition' | 'settings' | 'data' | 'productivity' = 'closed';
  private selectedIndex = 0;
  private dataItemCount = 0;
  private dataRowsSelectable = false;
  private dataSelectionPending = false;
  private messagesRetry = false;
  /** The Mac owns conversation pagination. The Hub only forwards a boundary
   * gesture when the currently visible, Mac-authored hint says that page exists. */
  private messagesScreen?: MessagesScreen;
  private dataHint?: string;
  private dataPagePending = false;
  private noteReaderTraceId?: string;
  private messagePageDirection = 1;
  /** Reader identities belong to one capability visit, not the recipient/action.
   * Keep tombstones through local Back/Home so delayed pages cannot revive it.
   * At the cap, refuse new readers for this visit rather than forget a tombstone. */
  private reviewVisit?: { requestId: string; activeId?: string; retired: Set<string> };

  /** Messages has two real read levels (conversation then full message), so
   * retain those exact Mac-authored frames for contextual Back. */
  private dataSurface?: DataSurfaceSnapshot;
  private dataReturn?: DataSurfaceSnapshot;
  private notificationRefreshSelection?: { requestId: string; index: number };
  private dataGrandparent?: DataSurfaceSnapshot;
  private pendingTitle?: string;
  private pendingRequestId?: string;
  /** One capability visit and its particular lane choice. Keep this owner
   * across connecting/ready frames after the picker gives up input. */
  private terminalOpening?: TerminalOpeningBinding;
  private terminalPaintRevision = 0;
  private terminalPreludeRevision = 0;
  private terminalSessionSurface?: DataSurfaceSnapshot;
  private terminalAgentSurface?: DataSurfaceSnapshot;
  private terminalReturnRequestId?: string;
  private terminalOwnsSurface = false;
  private messageSelection?: MessageSelectionBinding;
  private messageLifecycleBinding?: TerminalOpeningBinding;
  private messagePaintRevision = 0;
  private responseTimeout?: ReturnType<typeof setTimeout>;
  private productivityReturn?: 'Reminders';
  private productivityAnchorUnixMs?: number;
  private productivityReturnTimer?: ReturnType<typeof setTimeout>;
  private productivityReturnEpoch = 0;
  private productivitySelection?: { contextLabel?: string; item: string; index: number };
  private planningReceiptRefresh?: {
    requestId: string; monitoring?: ProductivityHudModel;
    selection?: { contextLabel?: string; item: string; index: number };
  };
  /** A Planning row may open a day or item detail. Back returns to the live
   * schedule rather than throwing the wearer all the way to the overview. */
  private planningDrillDown = false;
  private planningBackPending = false;
  /** Rows the plugin put above the Mac's on an expanded tab (the Pomodoro
   * countdown); a tap below them maps back to the Mac's own index. */
  private panelRowOffset = 0;
  private transitionId = 0;
  private contextualMenuOpen = false;
  /** Retire the gesture controller before any replacement paint can wait. */
  onSurfaceDeparture: () => void = () => {};
  /** The wearer is Home again (after close()'s paint): a page handed to a
   * Mac (main.ts BrainHandoff) goes back to the phone brain here. */
  onHome: () => void = () => {};
  /** Live mic state, injected so the restored status line tells the truth. */
  micIsOpen: () => boolean = () => false;

  constructor(
    private readonly hud: HudPresenter,
    _settings: Settings,
    private readonly link: MacLink,
  ) {
    // The firmware Pomodoro page carries whole minutes; the presenter's
    // ticker asks for a rebuilt page at each minute boundary.
    this.hud.onNativePanelTick = () => {
      if (this.isPanelExpanded() && panelTabForTitle(this.pendingTitle) === 'pomodoro') {
        void this.presentPanelContent('pomodoro');
      }
    };
  }

  isOpen(): boolean {
    return this.view !== 'closed';
  }

  isAwaitingResponse(): boolean {
    return this.pendingRequestId !== undefined;
  }

  /** Mac-authored replacement frames retire live terminal gesture focus. */
  retireTerminalSurface(): void {
    this.terminalOwnsSurface = false;
    this.onSurfaceDeparture();
  }

  private clearStashedTerminalPickers(): void {
    this.terminalSessionSurface = undefined;
    this.terminalAgentSurface = undefined;
    this.terminalReturnRequestId = undefined;
  }

  private cloneSurfaceSnapshot(surface: DataSurfaceSnapshot): DataSurfaceSnapshot {
    return {
      ...surface,
      items: [...surface.items],
      ...(surface.reminderCard ? { reminderCard: { ...surface.reminderCard } } : {}),
      ...(surface.terminalCard ? { terminalCard: { ...surface.terminalCard } } : {}),
      ...(surface.pageControls ? { pageControls: { ...surface.pageControls } } : {}),
      ...(surface.readerPage ? { readerPage: { ...surface.readerPage } } : {}),
      ...(surface.quickNotesPage ? { quickNotesPage: { ...surface.quickNotesPage } } : {}),
      ...(surface.planningNavigation ? { planningNavigation: { ...surface.planningNavigation } } : {}),
    };
  }

  private stashTerminalPickers(requestId?: string): void {
    if (requestId) this.terminalReturnRequestId = requestId;
    if (this.view === 'data' && this.pendingTitle === 'AGENT TERMINAL' && this.dataSurface) {
      const normalized = this.dataSurface.title.trim().toUpperCase();
      if (normalized.startsWith('AGENT TERMINAL · ') && !usesTextPage(normalized)) {
        this.terminalSessionSurface = this.cloneSurfaceSnapshot(this.dataSurface);
        if (this.dataReturn) {
          this.terminalAgentSurface = this.cloneSurfaceSnapshot(this.dataReturn);
        }
      } else if (normalized === 'AGENT TERMINAL' && this.dataSurface.selectable) {
        this.terminalAgentSurface = this.cloneSurfaceSnapshot(this.dataSurface);
      }
    }
  }

  setContextualMenuOpen(open: boolean): void {
    if (open === this.contextualMenuOpen) return;
    this.contextualMenuOpen = open;
    this.sendSurfaceLifecycle(open ? 'surface-context-menu-open' : 'surface-context-menu-closed');
  }

  private departSurface(surface: 'home' | 'settings' | 'news' | 'search' | 'pomodoro' | 'feature'): void {
    this.clearStashedTerminalPickers();
    this.retireTerminalSurface();
    this.sendSurfaceLifecycle(`surface-${surface}`);
  }

  private sendSurfaceLifecycle(selectedName: string): void {
    this.link.send({ kind: 'input', event: { containerName: 'capability-lifecycle', selectedName } });
  }

  /** Synchronous ingress reserves a typed action only for the row we sent. */
  observeMessageUI(value: unknown, isCurrent: () => boolean): boolean {
    const message = parseMessageUI(value);
    const selection = this.messageSelection;
    if (!message || !selection || !this.messageSelectionIsCurrent(selection)
      || message.requestId !== selection.requestId || message.selectionId !== selection.selectionId) return false;
    try { if (!isCurrent()) return false; } catch { return false; }
    const action = selection.action;
    if (message.state === 'preparing') {
      if (selection.retiredActionIds.has(message.actionId)
        || selection.retiredActionIds.size >= 256
        || (action && !messageFinished(action.message.state))) return false;
      selection.action = { message: Object.freeze(message), isCurrent };
    } else {
      if (!action || action.message.actionId !== message.actionId
        || messageFinished(action.message.state)) return false;
      try { if (!action.isCurrent()) return false; } catch { return false; }
      action.message = Object.freeze(message);
    }
    if (messageFinished(message.state)) {
      selection.retiredActionIds.add(message.actionId);
      this.retireReviewReader();
    }
    this.messagePaintRevision += 1;
    this.clearResponseTimeout();
    return true;
  }

  isMessagePromptCurrent(message: Readonly<PromptPresentMessage>): boolean {
    if (!message.ownerId.startsWith(MESSAGE_UI_PREFIX)) return true;
    return message.ownerKind === 'messages' && this.isMessageActionCurrent(message.ownerId);
  }

  /** Disarm the 12 s selection timeout when a capability row opens a live
   * voice prompt (e.g. Navigation's "Where to?"), so dictation is never
   * interrupted by a false RETRY screen. */
  noteCapabilityPromptPresented(): void {
    this.clearResponseTimeout();
    this.dataSelectionPending = false;
  }

  /** Leave the capability list selectable again after a capability prompt
   * is cancelled (e.g. 2x tap on "Where to?"). */
  noteCapabilityPromptCancelled(): void {
    this.dataSelectionPending = false;
  }

  isMessageActionCurrent(actionId: string): boolean {
    const selection = this.messageSelection;
    const action = selection?.action;
    if (!selection || !action
      || !this.messageSelectionIsCurrent(selection)
      || action.message.actionId !== actionId || messageFinished(action.message.state)) return false;
    try { return action.isCurrent(); } catch { return false; }
  }

  cancelMessageAction(actionId?: string): boolean {
    const selection = this.messageSelection;
    const action = selection?.action;
    if (!selection || !action || !this.messageSelectionIsCurrent(selection)
      || (actionId !== undefined && action.message.actionId !== actionId)
      || messageFinished(action.message.state)) return false;
    try { if (!action.isCurrent()) return false; } catch { return false; }
    this.retireReviewReader();
    selection.retiredActionIds.add(action.message.actionId);
    selection.action = undefined;
    this.messagePaintRevision += 1;
    this.clearResponseTimeout();
    this.dataSelectionPending = false;
    this.sendMessageCancel(selection, action.message.actionId);
    return true;
  }

  /** 2x tap on a draft: retry. The draft stays this action's
   * until the Mac ends it; its question then returns as a new action. */
  retryMessageAction(actionId: string): boolean {
    const selection = this.messageSelection;
    const action = selection?.action;
    if (!selection || !action || !this.messageSelectionIsCurrent(selection)
      || action.message.actionId !== actionId || messageFinished(action.message.state)) return false;
    try { if (!action.isCurrent()) return false; } catch { return false; }
    this.link.send({ kind: 'input', event: {
      containerName: 'message-retry', selectedName: actionId,
      requestId: selection.requestId, traceId: selection.selectionId,
    } });
    return true;
  }

  /** Disconnect retires locally; explicit departure also cancels its draft. */
  retireMessageUI(notifyMac = false): void {
    this.retireReviewReader();
    const selection = this.messageSelection;
    this.messageSelection = undefined;
    this.messagePaintRevision += 1;
    if (selection) this.clearResponseTimeout();
    if (!notifyMac) this.messageLifecycleBinding = undefined;
    if (notifyMac && selection?.action && !messageFinished(selection.action.message.state)) {
      this.sendMessageCancel(selection, selection.action.message.actionId);
    }
  }

  /** Consume a completed voice review without painting underneath its consent gate. */
  stageLegacyReviewReturn(confirmationId: string): void {
    const reader = this.dataSurface?.readerPage;
    const parent = this.dataReturn;
    if (this.view !== 'data' || this.messagesScreen !== 'review'
      || !isCommsTitle(this.pendingTitle) || !this.dataSelectionPending
      || !reader || reader.index !== reader.count - 1 || !parent
      || this.reviewVisit?.requestId !== this.pendingRequestId
      || this.reviewVisit?.activeId !== reader.id) return;
    const parentFirmwareList = usesFirmwareList(parent);
    const staged = this.hud.stageConfirmationReturnList(confirmationId, parent.items, {
        title: parent.title, initialSelectedIndex: parent.selectedIndex,
        contextLabel: parent.contextLabel, controlStartIndex: parent.controlStartIndex,
        hint: parent.hint,
        selectable: parent.selectable,
        // The conversation the gate returns to was a firmware list when
        // the wearer left it; staged without its shape it came back as
        // four image tiles while the menu still treated it as a list.
        ...(parentFirmwareList ? { nativeFirmwareList: true } : {}),
        ...(parentFirmwareList && parent.pageControls ? { pageControls: { ...parent.pageControls } } : {}),
        ...(parent.nativeTextPage ? { nativeTextPage: true } : {}),
      });
    if (!staged) return;
    this.retireReviewReader();
    this.dataReturn = this.dataGrandparent;
    this.dataGrandparent = undefined;
    this.clearResponseTimeout();
    this.dataItemCount = parent.items.length;
    this.dataRowsSelectable = parent.selectable;
    this.dataSelectionPending = false;
    this.messagesRetry = parent.messagesRetry;
    this.messagesScreen = parent.messagesScreen;
    this.dataHint = parent.hint;
    this.dataPagePending = false;
    this.selectedIndex = parentFirmwareList ? 0 : parent.selectedIndex;
    this.dataSurface = parent;
  }

  private retireReviewReader(): void {
    const visit = this.reviewVisit;
    if (!visit?.activeId) return;
    visit.retired.add(visit.activeId);
    visit.activeId = undefined;
  }

  private sendMessageCancel(selection: MessageSelectionBinding, actionId: string): void {
    this.link.send({ kind: 'input', event: {
      containerName: 'message-cancel', selectedName: actionId,
      requestId: selection.requestId, traceId: selection.selectionId,
    } });
  }

  private messagesLifecycle(selectedName: string, binding = this.messageLifecycleBinding): void {
    this.link.send({ kind: 'input', event: {
      containerName: 'capability-lifecycle', selectedName,
      ...(binding ? { requestId: binding.requestId, traceId: binding.selectionId } : {}),
    } });
  }

  private commsLifecyclePrefix(title = this.pendingTitle): 'mail' | 'messages' | undefined {
    if (title === 'MAIL') return 'mail';
    if (title === 'MESSAGES') return 'messages';
    return undefined;
  }

  private leaveMessages(): void {
    const prefix = this.commsLifecyclePrefix();
    const binding = this.messageLifecycleBinding;
    this.retireMessageUI(true);
    this.messageLifecycleBinding = undefined;
    if (prefix) this.messagesLifecycle(`${prefix}-home`, binding);
  }

  private messageSelectionIsCurrent(selection: MessageSelectionBinding): boolean {
    return this.messageSelection === selection && this.view !== 'closed'
      && this.pendingTitle === selection.capability && this.pendingRequestId === selection.requestId;
  }

  async presentMessageUI(message: MessageUIMessage, isCurrent: () => boolean): Promise<boolean> {
    const selection = this.messageSelection;
    const action = selection?.action;
    if (!selection || !action || !this.messageSelectionIsCurrent(selection)
      || !MESSAGE_UI_KEYS.every((key) => action.message[key] === message[key])) return false;
    const accepted = action.message;
    const revision = this.messagePaintRevision;
    const current = () => {
      try {
        return this.messageSelectionIsCurrent(selection) && selection.action === action
          && action.message === accepted && this.messagePaintRevision === revision
          && action.isCurrent() && isCurrent();
      } catch { return false; }
    };
    if (!current()) return false;
    // Questions and confirmation own intermediate states. A finished draft
    // paints no page of its own: the thread is already back under the
    // consent box, and the Mac repaints it with the message as its newest
    // row and one glyph for its state (▷ going out, ▶ sent, × refused). No
    // status text page (the wearer's ruling, 2026-10-11); Back keeps the
    // thread's actual Mac rows.
    if (messageFinished(accepted.state)) this.dataSelectionPending = false;
    return true;
  }

  /** Older Macs can answer an initial Terminal request without opening IDs.
   * Once a roster or bound session owns the screen, an untagged update has
   * no authority to replace it. Ordinary handoffs remain available at Home. */
  mayPresentUnboundTerminal(): boolean {
    if (this.view === 'closed') return this.terminalOpening === undefined;
    return this.view === 'data'
      && this.pendingTitle === 'AGENT TERMINAL'
      && this.pendingRequestId !== undefined
      && this.dataItemCount === 0
      && this.terminalOpening?.requestId === this.pendingRequestId
      && this.terminalOpening.selectionId === this.pendingRequestId;
  }

  /** Capture at socket ingress, then check once before a queued voice list
   * adopts its visit. Only local navigation or disconnect retires this
   * guard; painting an earlier server frame must not reject a later one. */
  captureTerminalPreludeGuard(): () => boolean {
    const revision = this.terminalPreludeRevision;
    return () => this.terminalPreludeRevision === revision;
  }

  /** The request is reused by picker rows; only their trace IDs distinguish
   * two selections within the same visit. Never infer one from a frame. */
  async presentTerminalOpening(
    model: AgentTerminalHudModel,
    binding: TerminalOpeningBinding,
    isCurrent: () => boolean,
  ): Promise<boolean> {
    const opening = this.terminalOpening;
    if (
      !opening
      || !binding.requestId || !binding.selectionId
      || opening.requestId !== binding.requestId
      || opening.selectionId !== binding.selectionId
      || !isCurrent()
    ) return false;

    const retainConversation = this.terminalOwnsSurface;
    this.retireTerminalSurface();
    const revision = ++this.terminalPaintRevision;
    const stillCurrent = () => this.terminalOpening === opening
      && this.terminalPaintRevision === revision && isCurrent();
    const shown = await this.hud.showTerminal(model, undefined, stillCurrent, retainConversation);
    if (!shown || !stillCurrent()) return false;
    // Stash Session Picker + Agent Picker snapshots before releasing menu
    // state so `2x tap` from the live terminal returns to `AGENT TERMINAL · <AGENT>`.
    this.stashTerminalPickers(opening.requestId);
    this.releaseMenuToLiveSession();
    this.terminalOwnsSurface = true;
    return true;
  }

  /** Present an unbound/direct terminal frame when permitted, stashing any active
   * picker snapshots before transitioning into the live terminal session. */
  async presentTerminal(
    model: AgentTerminalHudModel,
    isCurrent: () => boolean = () => true,
  ): Promise<boolean> {
    if (!this.mayPresentUnboundTerminal() || !isCurrent()) return false;
    const requestId = this.terminalOpening?.requestId ?? this.pendingRequestId;
    this.stashTerminalPickers(requestId);
    this.retireTerminalSurface();
    this.terminalOpening = undefined;
    const revision = ++this.terminalPaintRevision;
    const stillCurrent = () => this.terminalPaintRevision === revision && isCurrent();
    this.releaseMenuToLiveSession();
    const shown = await this.hud.showTerminal(model, undefined, stillCurrent);
    if (!shown || !stillCurrent()) return false;
    this.terminalOwnsSurface = true;
    return true;
  }

  /** Local departure wins synchronously, including an in-flight paint. A
   * disconnected link must retire locally without queuing a lifecycle event. */
  retireTerminalOpening(notifyMac = true): void {
    if (!notifyMac) {
      this.terminalPreludeRevision += 1;
      this.clearStashedTerminalPickers();
    }
    const opening = this.terminalOpening;
    this.terminalOpening = undefined;
    if (!opening || !notifyMac) return;
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle', selectedName: 'terminal-home',
        requestId: opening.requestId, traceId: opening.selectionId,
      },
    });
  }

  /** An external live surface (Navigation) is taking the lenses. Clear menu
   * input ownership, timers, and any pending capability request WITHOUT
   * painting: the session's own frame is the replacement, and an extra
   * Overview paint would race it on the serialized BLE lane. Also prevents a
   * response timeout armed for the menu request from later repainting a
   * retry list over the live session's frame. */
  releaseToLiveSession(): void {
    this.clearStashedTerminalPickers();
    this.retireTerminalSurface();
    this.retireTerminalOpening();
    this.releaseMenuToLiveSession();
  }

  private releaseMenuToLiveSession(): void {
    this.retireQuickNotesReader('home');
    this.leaveMessages();
    this.clearResponseTimeout();
    this.clearProductivityReturn();
    this.transitionId += 1;
    this.view = 'closed';
    this.selectedIndex = 0;
    this.pendingTitle = undefined;
    this.pendingRequestId = undefined;
    this.productivityReturn = undefined;
    this.productivityAnchorUnixMs = undefined;
    this.planningDrillDown = false;
    this.dataItemCount = 0;
    this.dataRowsSelectable = false;
    this.dataSelectionPending = false;
    this.messagesRetry = false;
    this.messagesScreen = undefined;
    this.dataHint = undefined;
    this.dataPagePending = false;
    this.dataSurface = undefined;
    this.dataReturn = undefined;
    this.dataGrandparent = undefined;
  }

  /** Compatibility for cached firmware Settings links. Configuration now
   * belongs to the phone; this surface offers only directions and Back. */
  async openSettings(): Promise<void> {
    this.departSurface('settings');
    this.leaveMessages();
    this.retireQuickNotesReader('home');
    this.pendingTitle = undefined;
    this.pendingRequestId = undefined;
    const transition = this.beginTransition();
    this.selectedIndex = 0;
    const shown = await this.hud.showList(
      ['Manage listening and Mac connections', 'in JOAT’s phone controls in Even Hub.'],
      { ...SETTINGS_SURFACE, selectable: false, nativeFirmwareList: true },
    );
    if (!this.isCurrentTransition(transition)) return;
    if (shown) this.view = 'settings';
    else await this.close();
  }

  /**
   * Contextual-menu escape. This intentionally uses the same Mac-owned
   * Planning request as double-click Back: it cannot mutate Calendar or
   * Reminders, and it retains the active safe-write day's anchor when there
   * is one. The OS menu itself stays one-shot; the rebuilt Planning page
   * carries the contextual menu forward.
   */
  async openPlanning(): Promise<void> {
    const anchor = this.view === 'productivity' ? this.productivityAnchorUnixMs : undefined;
    await this.openCapability('Reminders', CAPABILITIES.indexOf('Reminders'), anchor);
  }

  /** Match, paint, then activate one capability response. Row actions remain
   * disabled until the replacement frame is completely visible. */
  async presentList(
    title?: string,
    items: string[] = [],
    requestId?: string,
    selectable = false,
    hint?: string,
    reminderCard?: ReminderCard,
    contextLabel?: string,
    controlStartIndex?: number,
    planningEntries?: Array<{ time: string; kind: "event" | "reminder"; title: string } | null>,
    quickNotesPage?: { index: number; count: number },
    readerPage?: { id: string; index: number; count: number },
    planningNavigation?: { canGoBack: boolean; selectedIndex: number },
    pageControls?: { newerIndex?: number; olderIndex?: number },
    cuesEnabled?: boolean,
    noteCanCreateReminders?: boolean,
    terminalCard?: TerminalPickerCardPayload,
  ): Promise<boolean> {
    // Read-only Planning details answer a row tap. Once Back retires that
    // tap, a delayed detail cannot replace its restored agenda.
    if (title?.trim().toUpperCase() === 'PLANNING · EVENT'
      && requestId === this.pendingRequestId && !this.dataSelectionPending) return true;
    const normalizedTitle = title?.trim().toUpperCase();
    const isReview = normalizedTitle === 'MESSAGES · REVIEW' || normalizedTitle === 'MAIL · REVIEW';
    const reviewVisit = this.reviewVisit;
    if (isReview && reviewVisit && reviewVisit.requestId === requestId
      && (!readerPage || reviewVisit.retired.has(readerPage.id)
        || (reviewVisit.retired.size >= 256 && readerPage.id !== reviewVisit.activeId))) return true;
    // A reader response is always answering a row tap in this visit. Check
    // before voice-generation adoption so a late page cannot reopen it.
    // The one reader the Mac opens by itself is the list of reminders it read
    // out of a note for a spoken request: nothing was tapped, and it arrives
    // as a NEW voice generation, which the adoption below takes like any
    // spoken page. A page of the visit already open still needs its tap.
    const spokenReminderList = title?.trim().toUpperCase() === 'QUICKNOTES · DETAIL'
      && requestId !== undefined && requestId.startsWith(VOICE_REQUEST_PREFIX)
      && requestId !== this.pendingRequestId;
    if (isQuickNotesReaderTitle(title ?? '') && !spokenReminderList
      && (!this.noteReaderTraceId || requestId !== this.pendingRequestId)) return false;
    const conversationalTerminal = title?.trim().toUpperCase() === 'AGENT TERMINAL'
      && !selectable && requestId?.startsWith(VOICE_REQUEST_PREFIX)
      && requestId !== this.pendingRequestId;
    // A voice-prefixed generation is the Mac acting on the wearer's spoken
    // request ("show my messages", "start a quicknote"). Adopt it instead of
    // dropping it as stale — voice must not require a preceding menu tap.
    let adoptedVoiceGeneration = false;
    if (
      title
      && requestId !== undefined
      && requestId.startsWith(VOICE_REQUEST_PREFIX)
      && requestId !== this.pendingRequestId
    ) {
      this.adoptVoiceGeneration(title, requestId);
      adoptedVoiceGeneration = true;
    }
    if (this.view !== 'data' || !this.pendingTitle || !title) return false;
    if (!this.pendingRequestId || requestId !== this.pendingRequestId) return false;
    const normalized = title.trim().toUpperCase();
    const matches = normalized === this.pendingTitle
      || normalized.startsWith(`${this.pendingTitle} ·`)
      // A Mac brain answers Reminders with its PLANNING pages.
      || (this.pendingTitle === REMINDERS_TITLE
        && (normalized === 'PLANNING' || normalized.startsWith('PLANNING ·')));
    if (!matches) return false;
    if (normalized === LIVE_NOTE_TITLE && this.view === 'data'
      && this.dataSurface?.title.trim().toUpperCase() === LIVE_NOTE_TITLE
      && await this.hud.updateLiveTextPage?.(items, {
        title, hint, selectable,
        ...(typeof cuesEnabled === 'boolean' ? { cuesEnabled } : {}),
      })) {
      // The same live note, newer words (or its tap's answer): updated in
      // place, never rebuilt.
      if (this.view === 'data' && this.pendingRequestId === requestId && this.dataSurface) {
        this.clearResponseTimeout();
        this.dataItemCount = items.length;
        this.dataRowsSelectable = selectable;
        this.dataSelectionPending = false;
        this.dataHint = hint;
        this.dataSurface = {
          ...this.dataSurface, items: [...items], hint, selectable,
          ...(typeof cuesEnabled === 'boolean' ? { cuesEnabled } : { cuesEnabled: undefined }),
        };
      }
      return true;
    }
    this.retireTerminalSurface();
    const messagesState = isCommsTitle(this.pendingTitle)
      ? resolveMessagesViewState(title, selectable)
      : undefined;
    const effectiveSelectable = messagesState?.selectable ?? selectable;
    const effectiveHint = messagesState?.rowAction === 'retry'
      ? 'tap: retry · 2x tap: back'
      : hint;

    if (isReview) {
      if (!readerPage || typeof readerPage.id !== 'string' || !readerPage.id.length
        || readerPage.id.length > 128 || !Number.isInteger(readerPage.index)
        || !Number.isInteger(readerPage.count) || readerPage.index < 0
        || readerPage.count <= readerPage.index) return true;
      if (this.reviewVisit?.requestId !== requestId) {
        this.reviewVisit = { requestId, retired: new Set() };
      }
      if (this.reviewVisit.activeId !== readerPage.id) this.retireReviewReader();
      if (this.reviewVisit.retired.size >= 256) return true;
      // Reserve before the first await: Back during painting also retires it.
      this.reviewVisit.activeId = readerPage.id;
    }

    const normalizedUpper = title?.trim().toUpperCase() ?? '';
    const planningOwner = (normalizedUpper.startsWith('PLANNING') || normalizedUpper.startsWith('REMINDERS'))
      && planningNavigation && typeof planningNavigation.canGoBack === 'boolean'
      && Number.isInteger(planningNavigation.selectedIndex)
      && planningNavigation.selectedIndex >= 0 && planningNavigation.selectedIndex <= 41
      ? { ...planningNavigation } : undefined;
    // Current Planning publishes its own parent and row mapping. Cached peer
    // scope rows must never become actionable against a newer Mac projection.
    if (planningOwner) {
      this.dataReturn = undefined;
      this.dataGrandparent = undefined;
    }
    const parent = planningOwner ? undefined : this.detailReturnSurface(title);
    if (parent) {
      this.dataGrandparent = this.dataReturn;
      this.dataReturn = parent;
    }

    this.clearResponseTimeout();
    this.messagesRetry = messagesState?.rowAction === 'retry';
    const expectedRequestId = this.pendingRequestId;
    const receiptRefresh = this.planningReceiptRefresh?.requestId === expectedRequestId
      ? this.planningReceiptRefresh : undefined;
    const keepTerminalVisit = this.pendingTitle === 'AGENT TERMINAL';
    if (keepTerminalVisit) {
      this.terminalOpening = undefined;
      this.terminalPaintRevision += 1;
    }
    const transition = this.beginTransition(!keepTerminalVisit);
    if (conversationalTerminal && requestId) {
      // Bind after beginTransition retires the old view, and before awaiting
      // paint so a local Home can synchronously revoke this new visit.
      this.terminalOpening = { requestId, selectionId: requestId };
    }
    this.dataRowsSelectable = false;
    this.dataItemCount = 0;
    // An opened headline or result is still inside its tab: the rail
    // stays on the reader so the wearer sees where they are.
    const railTab = panelTabForTitle(this.pendingTitle);
    // Decided before any cursor question below: the presenter answers for
    // the page about to be shown, not the (possibly firmware-owned) one that
    // is still on the glass.
    // Every list is Even's own list and every reader Even's own text page.
    // A thread or an archive that pages by tappable rows (`pageControls`)
    // is a firmware list like any other.
    const nativeTextPage = usesTextPage(normalized);
    const firmwareList = !nativeTextPage;
    // The Mac answered a swipe up with its previous page: open on its last
    // local page, as the raster prose pager did.
    const textPageFromEnd = nativeTextPage && ((this.messagePageDirection < 0
      && this.dataPagePending && this.dataSurface?.title === title)
      // A live note's newest words are its last page.
      || normalized === LIVE_NOTE_TITLE);
    const refreshSelection = normalized === 'NOTIFICATIONS'
      && this.notificationRefreshSelection?.requestId === requestId
      ? this.notificationRefreshSelection.index : undefined;
    const rowSelection = normalized.startsWith('PLANNING')
      && receiptRefresh?.selection?.contextLabel === contextLabel
      ? receiptRefresh?.selection : undefined;
    const matchedPlanningIndex = rowSelection
      ? items[rowSelection.index] === rowSelection.item ? rowSelection.index
        : items.indexOf(rowSelection.item)
      : -1;
    const planningContentCount = controlStartIndex ?? items.length;
    const restoredPlanningIndex = rowSelection
      ? matchedPlanningIndex >= 0 ? matchedPlanningIndex
        : Math.max(0, Math.min(rowSelection.index, planningContentCount - 1))
      : undefined;
    const preparedReader = readerPage && typeof readerPage.id === 'string'
      && readerPage.id.length > 0 && readerPage.id.length <= 128
      && Number.isInteger(readerPage.index) && Number.isInteger(readerPage.count)
      && readerPage.index >= 0 && readerPage.count > readerPage.index
      ? { ...readerPage } : undefined;
    const archivePage = normalized === 'QUICKNOTES' && quickNotesPage
      && Number.isInteger(quickNotesPage.index) && Number.isInteger(quickNotesPage.count)
      && quickNotesPage.index >= 0 && quickNotesPage.count > quickNotesPage.index
      ? { ...quickNotesPage } : undefined;
    const previousArchivePage = this.dataSurface?.quickNotesPage;
    const archiveSelection = archivePage && previousArchivePage && this.dataPagePending
      && archivePage.index < previousArchivePage.index ? Math.max(0, items.length - 1) : undefined;
    const authoritativePlanningIndex = planningOwner
      ? Math.max(0, Math.min(planningOwner.selectedIndex, items.length - 1)) : undefined;
    // A firmware list always opens with row one highlighted (the firmware has
    // no cursor-setting API), so the menu's cursor starts there too: a tap
    // reporting row zero is row zero, never the Mac's remembered row. Only
    // the image dashboard draws a cursor of its own.
    const initialSelection = firmwareList ? 0
      : archiveSelection ?? restoredPlanningIndex ?? authoritativePlanningIndex
        ?? (refreshSelection === undefined ? 0 : Math.max(0, Math.min(refreshSelection, items.length - 1)));
    if (refreshSelection !== undefined) this.notificationRefreshSelection = undefined;
    const retainConversation = !adoptedVoiceGeneration && !this.dataSelectionPending;
    const shown = await this.hud.showList(items, {
      title,
      contextLabel,
      controlStartIndex,
      planningEntries,
      retainProductivityReceipt: receiptRefresh !== undefined,
      ...(retainConversation ? { retainConversation: true } : {}),
      hint: effectiveHint,
      selectable: effectiveSelectable,
      ...(reminderCard ? { reminderCard } : {}),
      ...(terminalCard ? { terminalCard } : {}),
      ...(initialSelection > 0 ? { initialSelectedIndex: initialSelection } : {}),
      ...(railTab ? { railTab } : {}),
      ...(firmwareList ? { nativeFirmwareList: true } : {}),
      ...(nativeTextPage ? { nativeTextPage: true } : {}),
      ...(textPageFromEnd ? { nativeTextPageFromEnd: true } : {}),
      ...(nativeTextPage && REVIEW_READER_TITLES.has(normalized) ? { reviewTapOnLastPage: true } : {}),
      ...(normalized === LIVE_NOTE_TITLE && typeof cuesEnabled === 'boolean' ? { cuesEnabled } : {}),
      ...(typeof noteCanCreateReminders === 'boolean' ? { noteCanCreateReminders } : {}),
    });
    if (
      !this.isCurrentTransition(transition)
      || this.pendingRequestId !== expectedRequestId
    ) {
      return true;
    }
    if (!shown) {
      await this.close();
      return true;
    }
    this.view = 'data';
    this.messagePageDirection = 1;
    this.dataItemCount = items.length;
    this.dataRowsSelectable = effectiveSelectable;
    this.dataSelectionPending = false;
    this.messagesScreen = messagesState?.screen;
    this.dataHint = effectiveHint;
    this.dataPagePending = false;
    this.selectedIndex = initialSelection;
    this.dataSurface = {
      planningNavigation: planningOwner,
      ...(firmwareList && pageControls ? { pageControls: { ...pageControls } } : {}),
      ...(nativeTextPage ? { nativeTextPage: true } : {}),
      title,
      quickNotesPage: archivePage,
      readerPage: preparedReader,
      contextLabel,
      controlStartIndex,
      planningEntries,
      items: [...items],
      selectable: effectiveSelectable,
      hint: effectiveHint,
      ...(reminderCard ? { reminderCard: { ...reminderCard } } : {}),
      ...(terminalCard ? { terminalCard: { ...terminalCard } } : {}),
      selectedIndex: initialSelection,
      messagesRetry: this.messagesRetry,
      messagesScreen: this.messagesScreen,
      ...(railTab ? { railTab } : {}),
      ...(normalized === LIVE_NOTE_TITLE && typeof cuesEnabled === 'boolean' ? { cuesEnabled } : {}),
      ...(typeof noteCanCreateReminders === 'boolean' ? { noteCanCreateReminders } : {}),
    };
    if (this.pendingTitle === 'AGENT TERMINAL') {
      if (normalized === 'AGENT TERMINAL' && effectiveSelectable) {
        this.terminalAgentSurface = this.cloneSurfaceSnapshot(this.dataSurface);
        this.terminalSessionSurface = undefined;
        this.terminalReturnRequestId = requestId;
      } else if (normalized.startsWith('AGENT TERMINAL · ') && !usesTextPage(normalized)) {
        this.terminalSessionSurface = this.cloneSurfaceSnapshot(this.dataSurface);
        if (this.dataReturn) {
          this.terminalAgentSurface = this.cloneSurfaceSnapshot(this.dataReturn);
        } else if (this.terminalAgentSurface) {
          this.dataReturn = this.cloneSurfaceSnapshot(this.terminalAgentSurface);
        }
        this.terminalReturnRequestId = requestId;
      }
    }
    if (receiptRefresh?.monitoring) {
      this.scheduleMonitoringReceipt(receiptRefresh.monitoring, expectedRequestId);
    }
    if (conversationalTerminal && requestId) this.armResponseTimeout('AGENT TERMINAL', requestId);
    return true;
  }

  /** Safe writes can finish after the confirmation overlay closes. Their
   * verification/receipt page is a real focus state even when no menu request
   * is pending, but it is always read-only. */
  async presentLifecycle(
    title?: string,
    items: string[] = [],
    hint?: string,
  ): Promise<boolean> {
    if (!isActionLifecycleTitle(title)) return false;
    this.retireTerminalSurface();
    this.leaveMessages();
    const transition = this.beginTransition();
    this.dataRowsSelectable = false;
    this.dataItemCount = 0;
    const shown = await this.hud.showList(items, { title, hint, selectable: false });
    if (!this.isCurrentTransition(transition)) return true;
    if (!shown) {
      await this.close();
      return true;
    }
    this.view = 'data';
    this.pendingTitle = 'ACTION';
    this.pendingRequestId = undefined;
    this.dataItemCount = items.length;
    this.dataRowsSelectable = false;
    this.selectedIndex = 0;
    return true;
  }

  /** A real Calendar/Reminders outcome screen. Back reloads the unified
   * native-backed Planning collection so an outcome cannot strand the wearer
   * on a stale Calendar- or Tasks-only list. */
  async presentProductivity(
    productivity: ProductivityHudModel,
    onVisible?: () => void,
  ): Promise<boolean> {
    if (this.view !== 'productivity') {
      this.productivitySelection = isRemindersTitle(this.pendingTitle) && this.dataSurface
        && this.selectedIndex < this.dataSurface.items.length
        ? { contextLabel: this.dataSurface.contextLabel,
          item: this.dataSurface.items[this.selectedIndex]!, index: this.selectedIndex }
        : undefined;
    }
    this.retireTerminalSurface();
    this.leaveMessages();
    this.clearResponseTimeout();
    const transition = this.beginTransition();
    this.dataRowsSelectable = false;
    this.dataItemCount = 0;
    let stateReady = false;
    let visibilityArrivedEarly = false;
    let activated = false;
    const afterProductivityVisible = (): void => {
      if (!stateReady) {
        visibilityArrivedEarly = true;
        return;
      }
      if (
        activated
        || this.transitionId !== transition
        || this.view !== 'productivity'
      ) return;
      activated = true;
      onVisible?.();
      if (
        productivity.domain === 'reminders'
        && productivity.phase === 'saved'
        && productivity.monitoringArmed === true
      ) {
        this.scheduleReminderMonitoring(productivity);
      } else {
        this.scheduleProductivityReturn(productivity.phase);
      }
    };
    const shown = await this.hud.showProductivity(
      productivity,
      undefined,
      afterProductivityVisible,
    );
    if (!this.isCurrentTransition(transition)) return false;
    if (!shown) {
      await this.close();
      return false;
    }
    this.view = 'productivity';
    this.productivityShown = productivity;
    this.productivityReturn = 'Reminders';
    this.productivityAnchorUnixMs = isPlanningAnchor(productivity.planningAnchorUnixMs)
      ? productivity.planningAnchorUnixMs
      : undefined;
    this.pendingTitle = this.productivityReturn.toUpperCase();
    this.pendingRequestId = undefined;
    this.selectedIndex = this.productivitySelection?.index ?? 0;
    stateReady = true;
    // A deferred confirmation, failed paint, or newer transition can be
    // handled without a current visual page. Only a retained exact surface is
    // eligible for the due-HUD acknowledgement.
    const visible = this.hud.isProductivityVisible(productivity);
    if (visible || visibilityArrivedEarly) afterProductivityVisible();
    return visible;
  }

  /** Double-click is BACK, and only back. The wearer's menu is the
   * firmware contextual menu (tap, then long-press); this gesture never
   * draws a second one. On the overview there is no level left to leave. */
  async toggle(): Promise<void> {
    this.terminalPreludeRevision += 1;
    if (this.view === 'closed') {
      if (this.terminalOpening || this.terminalOwnsSurface) {
        if (this.terminalSessionSurface) {
          await this.returnFromTerminalToSessions();
        } else if (this.terminalOpening || this.terminalAgentSurface) {
          this.clearStashedTerminalPickers();
          this.retireTerminalSurface();
          this.retireTerminalOpening();
          await this.openCapability('Agent Terminal', CAPABILITIES.indexOf('Agent Terminal'));
        } else {
          this.clearStashedTerminalPickers();
          await this.close();
        }
      }
      return;
    } else if (this.view === 'productivity' && this.productivityReturn) {
      const capability = this.productivityReturn;
      await this.openCapability(
        capability,
        CAPABILITIES.indexOf(capability),
        this.productivityAnchorUnixMs,
      );
    } else if (this.view === 'data' && isRemindersTitle(this.pendingTitle)
      && this.dataSurface?.planningNavigation) {
      if (this.planningBackPending) return;
      if (!this.dataSurface.planningNavigation.canGoBack) {
        await this.close();
        return;
      }
      if (!this.pendingRequestId) return;
      this.planningBackPending = true;
      this.dataRowsSelectable = false;
      this.dataSelectionPending = true;
      this.link.send({ kind: 'input', event: {
        containerName: 'capability-lifecycle', selectedName: 'planning-back',
        requestId: this.pendingRequestId,
      } });
      this.armResponseTimeout(this.pendingTitle ?? REMINDERS_TITLE, this.pendingRequestId);
    } else if (
      this.view === 'data'
      && isRemindersTitle(this.pendingTitle)
      && this.planningDrillDown
    ) {
      this.planningDrillDown = false;
      const parent = this.dataReturn;
      const selected = parent?.planningEntries?.[parent.selectedIndex];
      // An event detail is read-only and leaves the Mac's published row map
      // unchanged. Scope/day/paging controls and reminder mutations instead
      // keep their authoritative refresh path.
      if (this.dataSurface?.title.trim().toUpperCase() === 'PLANNING · EVENT'
        && !this.dataSurface.selectable && parent?.selectable
        && selected?.kind === 'event' && this.pendingRequestId) {
        this.dataSelectionPending = false;
        await this.returnToDataSurface();
      } else {
        await this.openCapability('Reminders', CAPABILITIES.indexOf('Reminders'));
      }
    } else if (
      this.view === 'data'
      && this.pendingTitle === 'QUICKNOTES'
      && this.dataSurface?.title.trim().toUpperCase() === LIVE_NOTE_TITLE
      && this.pendingRequestId
    ) {
      // 2x tap on an open note asks what to do with it (the Mac draws Save /
      // Keep / Discard); it never leaves a recording running unseen.
      if (this.dataSelectionPending) return;
      this.dataReturn = undefined;
      this.dataGrandparent = undefined;
      this.dataRowsSelectable = false;
      this.dataSelectionPending = true;
      this.link.send({
        kind: 'input',
        event: {
          containerName: 'capability-lifecycle',
          selectedName: 'quicknotes-finish',
          requestId: this.pendingRequestId,
        },
      });
      this.armResponseTimeout('QUICKNOTES', this.pendingRequestId);
    } else if (
      this.view === 'data'
      && this.pendingTitle === 'QUICKNOTES'
      && (NOTE_QUESTION_TITLES.has(this.dataSurface?.title.trim().toUpperCase() ?? '')
        || NOTE_VIEW_TITLES.has(this.dataSurface?.title.trim().toUpperCase() ?? ''))
      && this.pendingRequestId
    ) {
      if (this.dataSelectionPending) return;
      // Recording controls and saved-note actions are state changes, not
      // read-only detail pages. For `QUICKNOTES · ACTIONS`, promote the
      // stashed `QUICKNOTES` list (`dataGrandparent`) back into `dataReturn`
      // so returning to `QUICKNOTES · NOTE` keeps its 2x-tap back to the list.
      const currentQuestion = this.dataSurface?.title.trim().toUpperCase();
      if ((currentQuestion === 'QUICKNOTES · ACTIONS' || currentQuestion === 'QUICKNOTES · REMINDERS')
        && this.dataGrandparent) {
        this.dataReturn = this.dataGrandparent;
        this.dataGrandparent = undefined;
      } else {
        this.dataReturn = undefined;
        this.dataGrandparent = undefined;
      }
      this.dataRowsSelectable = false;
      this.dataSelectionPending = true;
      this.link.send({
        kind: 'input',
        event: {
          containerName: 'capability-lifecycle',
          selectedName: 'quicknotes-back',
          requestId: this.pendingRequestId,
        },
      });
      this.armResponseTimeout('QUICKNOTES', this.pendingRequestId);
    } else if (this.view === 'data' && this.dataReturn) {
      await this.returnToDataSurface();
    } else {
      // Data and settings leave to the overview: their parent used to be the
      // tile sidebar, and the wearer's menu is the firmware's now.
      await this.close();
    }
  }

  /** Returns true when the event was consumed (a menu view is open). */
  handleList(list: ListEvent): boolean {
    if (this.view === 'closed') return false;
    if (this.view === 'productivity') return true;
    if (this.view === 'transition') return true;

    if (this.view === 'data') {
      const eventType = list.eventType ?? 0;
      if (this.dataSurface?.quickNotesPage && this.dataPagePending) return true;
      const maximum = this.messagesRetry ? 0 : Math.max(0, this.dataItemCount - 1);
      if (eventType !== OsEventTypeList.CLICK_EVENT) {
        if (this.isQuickNotesReader()) {
          this.requestQuickNotesPage(eventType);
          return true;
        }
        // The firmware list moves its own highlight before reporting a scroll.
        // Mirror its index so a second swipe at an actual endpoint reaches
        // the Mac-owned pager. Never repaint the list: a rebuild would put
        // its highlight back on row one.
        const before = this.selectedIndex;
        const delta = eventType === OsEventTypeList.SCROLL_BOTTOM_EVENT
          ? 1
          : eventType === OsEventTypeList.SCROLL_TOP_EVENT
            ? -1
            : 0;
        const expected = Math.max(0, Math.min(maximum, before + delta));
        this.selectedIndex = Math.max(0, Math.min(maximum, list.currentSelectItemIndex ?? expected));
        const stayedAtBoundary = before === this.selectedIndex
          && (this.selectedIndex === 0 || this.selectedIndex === maximum);
        if (stayedAtBoundary && this.canRequestQuickNotesListPage(eventType)) {
          this.requestQuickNotesListPage(eventType);
          return true;
        }
        return true;
      }
      // The transport omits a zero index, so an absent one is row zero.
      this.selectedIndex = Math.max(0, Math.min(maximum, list.currentSelectItemIndex ?? 0));
      return this.selectDataRow();
    }

    // `?? 0` on both reads: the protobuf transport omits zero-valued fields,
    // so CLICK_EVENT (0) and the first row's index (0) both arrive as
    // `undefined`. Without this the top row is unselectable.
    if ((list.eventType ?? 0) !== OsEventTypeList.CLICK_EVENT) {
      return true; // scrolls: host moves the highlight; keep them off the uplink
    }
    const reported = list.currentSelectItemIndex ?? 0;
    // Custom visual surfaces own their cursor through handleScroll(). Some
    // G2 hosts still deliver their subsequent tap as a native List event,
    // whose hidden list cursor remains at row zero. A zero report after our
    // cursor visibly moved is therefore stale, not an instruction to open
    // Messages. Preserve a genuine non-zero List selection for the fallback
    // hosts that do keep that native cursor in sync.
    const index = reported === 0 && this.selectedIndex !== 0
      ? this.selectedIndex
      : reported;
    this.selectedIndex = index;
    return this.select(index);
  }

  /** Custom image surfaces use the transparent text capture layer, so JOAT
   * owns selection movement instead of the firmware List widget. */
  handleScroll(eventType: number): boolean {
    if (this.view === 'closed') return false;
    if (this.view === 'productivity') return true;
    if (this.view === 'transition') return true;
    const delta = eventType === OsEventTypeList.SCROLL_BOTTOM_EVENT
      ? 1
      : eventType === OsEventTypeList.SCROLL_TOP_EVENT
        ? -1
        : 0;
    if (delta === 0) return true;
    if (this.view === 'data') {
      // A firmware text page pages itself first; past its edge the Mac's own
      // footer decides whether a neighbouring page exists, as before.
      if (this.dataSurface?.nativeTextPage
        && this.hud.scrollTextPage?.(delta > 0 ? 'down' : 'up')) return true;
      if (this.dataSurface?.quickNotesPage && this.dataPagePending) return true;
      if (this.canRequestQuickNotesListPage(eventType)) {
        this.requestQuickNotesListPage(eventType);
        return true;
      }
      if (this.messagesScreen === 'review') {
        if (this.canRequestMessagePage(eventType)) this.requestMessagePage(eventType);
        return true;
      }
      if (this.isQuickNotesReader()) {
        this.requestQuickNotesPage(eventType);
        return true;
      }
      if (this.isMacPagedReader()) {
        this.requestReaderPage(eventType);
        return true;
      }
      // Every remaining page is a firmware list, which moves its own
      // highlight and reports it with the tap.
      return true;
    }
    // Retired Settings links show phone guidance, with no local choices.
    return true;
  }

  /** Right temple/ring click selects the highlighted custom-rendered row. */
  handleClick(): boolean {
    if (this.view === 'closed') return false;
    if (this.view === 'productivity') {
      // The due page is a control surface: its tap completes the reminder.
      // The message carries only the opaque ids the Mac bound the page to,
      // and the Mac still confirms before it writes.
      const shown = this.productivityShown;
      const complete = shown ? reminderDueCompleteFor(shown) : undefined;
      if (complete && shown && this.hud.isProductivityVisible(shown)) this.link.send(complete);
      return true;
    }
    if (this.view === 'transition') return true;
    if (this.view === 'data') {
      return this.selectDataRow();
    }
    return this.select(this.selectedIndex);
  }

  private selectDataRow(): true {
    if (this.messagesRetry) {
      const retryCapability = this.pendingTitle === 'MAIL' ? 'Mail' : 'Messages';
      this.messagesRetry = false;
      void this.openCapability(retryCapability, CAPABILITIES.indexOf(retryCapability));
      return true;
    }
    // A review sends what the wearer read, and its last Mac page may span
    // several firmware pages. Before the very last page a tap reads on, as
    // Even's own reader turns the page on a tap, and never sends unread words.
    if (this.isReviewReader() && !this.reviewOnLastPage()) {
      this.handleScroll(OsEventTypeList.SCROLL_BOTTOM_EVENT);
      return true;
    }
    if (!this.dataRowsSelectable || this.dataItemCount === 0) return true;
    if (this.dataSurface?.quickNotesPage && this.dataPagePending) return true;
    if (this.dataSelectionPending) return true;
    // `pageControls` is retained only when the page was shown as a
    // firmware list, so its presence is the whole test. The firmware
    // reported the tapped row: a paging row requests its page the way the
    // swipe used to, and a page already in flight owns the list until it
    // lands. On a thread, headings and instructions are inert.
    if (this.dataSurface?.pageControls !== undefined) {
      if (this.dataPagePending) return true;
      const controls = this.dataSurface.pageControls;
      if (controls.newerIndex === this.selectedIndex) {
        this.requestQuickNotesListPage(OsEventTypeList.SCROLL_TOP_EVENT);
        return true;
      }
      if (controls.olderIndex === this.selectedIndex) {
        this.requestQuickNotesListPage(OsEventTypeList.SCROLL_BOTTOM_EVENT);
        return true;
      }
    }
    this.dataSelectionPending = true;
    if (this.messagesScreen === 'review' && this.pendingRequestId) {
      // This is the current draft's review action, not a new recipient row.
      // Retain the original selection/action binding for its confirmation.
      const reader = this.dataSurface?.readerPage;
      if (!reader) {
        this.dataSelectionPending = false;
        return true;
      }
      this.link.send({ kind: 'input', event: {
        containerName: 'capdata', selectedName: this.pendingTitle, selectedIndex: reader.index,
        requestId: this.pendingRequestId, traceId: reader.id,
      } });
      return true;
    }
    if (isRemindersTitle(this.pendingTitle)) this.planningDrillDown = true;
    // A plugin-authored row above the Mac's (the Pomodoro countdown) is inert.
    const panelOffset = this.isPanelExpanded() ? this.panelRowOffset : 0;
    if (panelOffset > 0 && this.selectedIndex < panelOffset) {
      this.dataSelectionPending = false;
      return true;
    }
    const random = globalThis.crypto?.randomUUID?.()
      ?? `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
    const traceId = `hud-${random}`;
    if (this.pendingTitle === 'AGENT TERMINAL' && this.pendingRequestId) {
      this.terminalOpening = { requestId: this.pendingRequestId, selectionId: traceId };
    }
    if (this.pendingTitle === 'QUICKNOTES' && this.dataSurface?.title.trim().toUpperCase() === 'QUICKNOTES') {
      this.noteReaderTraceId = traceId;
    }
    // A tap on the thread replies to it — the one thing a tap does there.
    // Only the tap travels: the Mac keeps which conversation it is.
    const commsCapability = this.pendingTitle === 'MESSAGES' || this.pendingTitle === 'MAIL'
      ? this.pendingTitle
      : undefined;
    const replyingToThread = commsCapability !== undefined
      && this.messagesScreen === 'conversation';
    if (commsCapability && !replyingToThread && this.pendingRequestId) {
      this.retireMessageUI(true);
      this.messageSelection = {
        capability: commsCapability,
        requestId: this.pendingRequestId, selectionId: traceId, retiredActionIds: new Set(),
      };
      this.messageLifecycleBinding = { requestId: this.pendingRequestId, selectionId: traceId };
    }
    const stage = replyingToThread
      ? 'message-reply-requested'
      : commsCapability
        ? 'message-selected'
      : 'capability-row-selected';
    console.info(`[joat trace] trace=${traceId} stage=${stage} index=${this.selectedIndex}`);
    this.link.send({
      kind: 'input',
      event: {
        containerName: replyingToThread ? 'capmessage' : 'capdata',
        ...(this.pendingTitle === 'QUICKNOTES' && this.dataSurface?.quickNotesPage
          ? { quickNotesPageIndex: this.dataSurface.quickNotesPage.index } : {}),
        selectedIndex: this.selectedIndex - panelOffset,
        selectedName: this.pendingTitle,
        traceId,
        requestId: this.pendingRequestId,
      },
    });
    // A row tap has left the currently rendered frame visible while the Mac
    // loads the replacement, and `dataSelectionPending` blocks further taps
    // meanwhile. Do not leave that frame permanently tap-dead if the bridge
    // drops the response: every selectable data surface (Messages, Mail,
    // Planning drill-downs, Notifications, Activity, QuickNotes) reuses the
    // same truthful retry state as an initial menu request.
    if (this.pendingTitle && this.pendingRequestId
      && !(commsCapability && this.messageSelection?.action)) {
      this.armResponseTimeout(this.pendingTitle, this.pendingRequestId);
    }
    return true;
  }

  private select(_index: number): boolean {
    // Cached firmware Settings pages are guidance only; no configuration or
    // connection action can be triggered by an old row index.
    return true;
  }

  /** A row chosen in the firmware contextual menu — the platform's own menu
   * mechanism, and the wearer's only one. A cached retired Settings slot
   * offers phone guidance; visible rows keep their existing Mac-backed open. */
  async openFromContextualMenu(index: number): Promise<void> {
    const picked = CAPABILITIES[index];
    if (picked === undefined) return;
    this.terminalPreludeRevision += 1;
    if (picked === 'Settings') {
      await this.openSettings();
      return;
    }
    if (picked === 'Search') {
      // Search left the overview's rail for this menu: its own page, from
      // the rows the Mac last pushed.
      await this.openPanelTab('search');
      return;
    }
    if (picked === 'Reminders' && this.view === 'data'
      && isRemindersTitle(this.pendingTitle) && this.dataSurface && this.dataRowsSelectable) {
      // Reopening the current agenda refreshes its data without first
      // replacing it with a four-tile Loading page. Keep the visible focus
      // bound to the refreshed rows through the same outcome-return path.
      const surface = this.dataSurface;
      await this.openCapability(picked, index, undefined, {
        selection: { contextLabel: surface.contextLabel,
          item: surface.items[this.selectedIndex] ?? '', index: this.selectedIndex },
      });
      return;
    }
    await this.openCapability(picked, index);
  }

  /**
   * A single click on the resting overview opens the tray it is already
   * showing.
   *
   * Notifications is the overview's first tab, not a menu row (the wearer,
   * 2026-11-09; it was the overview's first menu row from 2026-10-15).
   */
  async openNotifications(selectedIndex = 0): Promise<void> {
    await this.openCapability('Notifications', CAPABILITIES.length, undefined, undefined, selectedIndex);
  }

  /** A tap on the overview's Notifications tab. The unread cards themselves,
   * newest first, over the page they were opened from, as Even's menu opens
   * them: a tap reads one and shows the next. The list page remains for
   * when nothing is unread (and for "show notifications"). */
  async openNotificationsTab(): Promise<void> {
    // A wearer's choice: an older queued prelude is stale.
    this.terminalPreludeRevision += 1;
    if (this.hud.unreadNotifications().length > 0 && await this.hud.browseNotifications()) return;
    await this.openNotifications();
  }

  /** A click on the resting overview opens whichever tab the rail has
   * selected. The Planner opens Planning and QuickNotes opens QuickNotes;
   * the other two expand from the content the Mac last pushed, so the page
   * paints once, with no "Loading…" frame in between. */
  async openActiveTab(): Promise<void> {
    const tab = this.hud.activeTab();
    if (tab === 'notifications') {
      await this.openNotificationsTab();
      return;
    }
    if (tab === 'quicknotes') {
      // Even's QuickNote widget on its Dashboard: a tap opens QuickNotes.
      await this.openQuickNotes();
      return;
    }
    if (tab === 'planner') {
      // The tab lists the open reminders; a tap opens the menu's Reminders
      // page (the next-up card and every open reminder).
      this.terminalPreludeRevision += 1;
      await this.openPlanning();
      return;
    }
    await this.openPanelTab(tab);
  }

  /**
   * A swipe on the resting overview moves along the tab rail. Consumed at
   * either end too: a swipe that changes nothing is still a swipe on the
   * overview, not an input for the Mac. Returns false when no menu view is
   * closed-and-resting, so every other surface keeps its own scroll.
   */
  handleOverviewSwipe(eventType: number): boolean {
    if (this.view !== 'closed') return false;
    const delta = eventType === OsEventTypeList.SCROLL_BOTTOM_EVENT
      ? 1
      : eventType === OsEventTypeList.SCROLL_TOP_EVENT
        ? -1
        : 0;
    if (delta === 0) return false;
    void this.hud.stepTab(delta);
    return true;
  }

  /** The top level of an expanded panel tab. Structural only — ask
   * `isPanelRefreshable` before reading a gesture off this. */
  isPanelExpanded(): boolean {
    return this.view === 'data'
      && panelTabForTitle(this.pendingTitle) !== undefined
      && this.dataReturn === undefined;
  }

  /** Where long press means refresh rather than the mic: the top level of
   * news or search, whose rows come from a feed that can have moved.
   *
   * POMODORO is excluded. Its page has nothing to re-fetch — the Mac
   * pushes on every phase transition and the plugin ticks the countdown
   * locally — so routing the hold there bought a repaint the wearer
   * cannot see and cost them the mic on that one page, with the hint
   * naming neither. Found by the simulator sweep, 2026-09-02.
   */
  isPanelRefreshable(): boolean {
    return this.isPanelExpanded() && panelTabForTitle(this.pendingTitle) !== 'pomodoro';
  }

  /** Ask the Mac to re-fetch the expanded tab. The reply is an ordinary
   * `hud.panel` push; presentPanelContent repaints this page from it. */
  refreshPanel(): void {
    const tab = panelTabForTitle(this.pendingTitle);
    if (!this.isPanelRefreshable() || tab === undefined) return;
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'caprefresh',
        selectedName: PANEL_TAB_TITLES[tab],
        requestId: this.hud.rail.requestId(tab),
      },
    });
  }

  /**
   * Expand a panel tab from the plugin's cache. This enters the same `data`
   * state a Mac-served list does, so scroll, tap, the 12s retry state,
   * two-deep Back, and reader paging all work unchanged: a row tap sends
   * `capdata` carrying the cached revision, and the Mac answers an opened
   * row with a `hud.list` titled "<TAB> · …" that presentList matches.
   */
  async openPanelTab(tab: PanelPageTab, keepSelection = 0, notifyMac = true, retainConversation = false): Promise<void> {
    if (notifyMac) this.departSurface(tab);
    else this.retireTerminalSurface();
    this.leaveMessages();
    this.retireQuickNotesReader('home');
    this.clearResponseTimeout();
    this.messagesRetry = false;
    const transition = this.beginTransition();
    const title = PANEL_TAB_TITLES[tab];
    const content = this.hud.rail.content(tab);
    // Rows and revision are read together, BEFORE the paint: a push that
    // lands while the page paints must not pair the rows the wearer sees
    // with a revision the Mac would honour for a different list.
    const requestId = this.hud.rail.requestId(tab);
    const rows = content?.rows ?? [];
    const items = rows.length > 0
      ? rows
      : [content?.empty ?? PANEL_EMPTY_COPY[tab]];
    const selectable = rows.length > 0;
    const hint = tab === 'pomodoro' ? POMODORO_EXPANDED_HINT : PANEL_EXPANDED_HINT;
    // When Pomodoro state is loaded, TimekeepingCard.ts renders the live MM:SS
    // clock on the left half, so row 0 on the right half is immediately actionable
    // (1-tap Pause / Lap / Start). Only an unloaded empty cache keeps a fallback header row.
    const countdown = tab === 'pomodoro' && !content?.empty && !content?.pomodoro
      ? [pomodoroCountdownRow(undefined, Date.now())] : [];
    const shownItems = [...countdown, ...items];
    const shown = await this.hud.showList(shownItems, {
      title, hint, selectable, railTab: tab, nativeFirmwareList: true,
      ...(retainConversation ? { retainConversation: true } : {}),
    });
    if (!this.isCurrentTransition(transition)) return;
    if (!shown) {
      await this.close();
      return;
    }
    if (this.hud.rail.requestId(tab) !== requestId) {
      // The cache moved on while the page painted; what is on the glass is
      // already stale. Paint once more from the new cache.
      return this.openPanelTab(tab, keepSelection, false, retainConversation);
    }
    // The firmware has no cursor-setting API: a rebuilt list starts on row
    // zero.
    const selectedIndex = 0;
    if (!this.isCurrentTransition(transition)) return;
    if (this.hud.rail.requestId(tab) !== requestId) return this.openPanelTab(tab, keepSelection, false);
    this.view = 'data';
    this.pendingTitle = title;
    this.pendingRequestId = requestId;
    this.dataItemCount = shownItems.length;
    this.dataRowsSelectable = selectable;
    this.dataSelectionPending = false;
    this.messagesScreen = undefined;
    this.dataHint = hint;
    this.dataPagePending = false;
    this.selectedIndex = selectedIndex;
    this.panelRowOffset = countdown.length;
    this.dataSurface = {
      title,
      items: [...shownItems],
      selectable,
      hint,
      selectedIndex,
      messagesRetry: false,
      railTab: tab,
    };
    this.dataReturn = undefined;
    this.dataGrandparent = undefined;
  }

  /**
   * A fresh push for a tab whose page is on the glass: repaint it in place,
   * keeping the wearer's row where it was. A push for any other tab, or
   * while an opened row is showing, is only cached (HudPresenter did that)
   * — Back will find the newer rows.
   */
  async presentPanelContent(tab: PanelContentTab): Promise<boolean> {
    const shown = panelTabForTitle(this.pendingTitle);
    if (!this.isPanelExpanded() || shown === undefined || shown !== tab) return false;
    const keep = this.selectedIndex;
    await this.openPanelTab(shown, keep, false, true);
    return true;
  }

  /** QuickNotes: the overview's QuickNotes tab and "open quick notes" reach
   * it; it left the menu for the rail (2026-10-11). */
  async openQuickNotes(): Promise<void> {
    // A wearer's choice, as a menu row is: an older queued prelude is stale.
    this.terminalPreludeRevision += 1;
    await this.openCapability('QuickNotes', CAPABILITIES.length + 1);
  }

  /** Every reader shares one contract: the Mac's own footer says which
   * neighbouring page exists, and only that swipe becomes a request. */
  private hintOffersPage(eventType: number): boolean {
    if (eventType === OsEventTypeList.SCROLL_TOP_EVENT) {
      return this.dataHint?.includes('up previous') === true;
    }
    if (eventType === OsEventTypeList.SCROLL_BOTTOM_EVENT) {
      return this.dataHint?.includes('down more') === true;
    }
    return false;
  }

  private canRequestQuickNotesListPage(eventType: number, selectedIndex = this.selectedIndex): boolean {
    const page = this.dataSurface?.quickNotesPage;
    if (this.view !== 'data' || this.pendingTitle !== 'QUICKNOTES'
      || this.dataSurface?.title !== 'QUICKNOTES' || !page
      || this.dataPagePending || this.dataSelectionPending || !this.pendingRequestId) return false;
    return eventType === OsEventTypeList.SCROLL_TOP_EVENT
      ? selectedIndex === 0 && page.index > 0
      : eventType === OsEventTypeList.SCROLL_BOTTOM_EVENT
        && selectedIndex === this.dataItemCount - 1 && page.index + 1 < page.count;
  }

  private requestQuickNotesListPage(eventType: number): void {
    const page = this.dataSurface?.quickNotesPage;
    if (!page || !this.pendingRequestId) return;
    this.dataPagePending = true;
    this.link.send({ kind: 'input', event: {
      containerName: 'cappage', selectedName: 'QUICKNOTES · LIST',
      selectedIndex: page.index, eventType, requestId: this.pendingRequestId,
    } });
    this.armResponseTimeout('QUICKNOTES', this.pendingRequestId);
  }

  /** An open QuickNote's live page is on the glass (FEAT-002): a long press
   * there talks into the note instead of toggling the microphone. */
  isQuickNotesLive(): boolean {
    return this.view === 'data' && this.pendingTitle === 'QUICKNOTES'
      && this.pendingRequestId !== undefined
      && this.dataSurface?.title.trim().toUpperCase() === LIVE_NOTE_TITLE;
  }

  /** The held touchpad on the live page: press starts listening, release
   * ends the paragraph. The Mac owns the note; only the gesture travels. */
  sendQuickNotesHold(phase: 'start' | 'end' | 'cancel'): void {
    if (!this.pendingRequestId) return;
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: `quicknotes-hold-${phase}`,
        requestId: this.pendingRequestId,
      },
    });
  }

  /** "Undo last input", chosen in the glasses' menu on an open note (Even's
   * QuickNote menu). The Mac removes the newest paragraph and repaints. */
  sendQuickNotesUndo(): boolean {
    if (!this.isQuickNotesLive()) return false;
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'quicknotes-undo',
        requestId: this.pendingRequestId,
      },
    });
    return true;
  }

  /** "AI cues" or "Prep notes", chosen in the glasses' menu on an open note:
   * the brain opens that page. */
  sendQuickNotesMenu(item: 'cues' | 'prep'): boolean {
    if (!this.isQuickNotesLive()) return false;
    if (item === 'cues' && this.dataSurface?.cuesEnabled === false) return false;
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: `quicknotes-${item}`,
        requestId: this.pendingRequestId,
      },
    });
    return true;
  }

  /** "Add to note" or "Create reminders", chosen in the glasses' tap-and-hold
   * menu on a saved QuickNote reader (`QUICKNOTES · NOTE` / `QUICKNOTES · DETAIL`). */
  sendQuickNotesSavedMenu(item: 'add' | 'reminders'): boolean {
    if (!this.isQuickNotesReader() || !this.pendingRequestId) return false;
    if (this.dataSurface?.selectable) return false;
    if (item === 'reminders' && this.dataSurface?.noteCanCreateReminders === false) return false;
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: `quicknotes-${item}`,
        requestId: this.pendingRequestId,
      },
    });
    return true;
  }

  /** "Pomodoro", "Timer", or "Stopwatch" chosen in the tap-and-hold menu on `POMODORO`. */
  sendTimekeepingMode(mode: 'pomodoro' | 'timer' | 'stopwatch'): boolean {
    if (this.view !== 'data' || panelTabForTitle(this.pendingTitle) !== 'pomodoro' || !this.pendingRequestId) {
      return false;
    }
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: `timekeeping-mode-${mode}`,
        requestId: this.pendingRequestId,
      },
    });
    return true;
  }

  /** Quick-switch CLI agent or start a new session from the Level-3 Agent Terminal tap-and-hold menu. */
  sendTerminalMenuAction(
    item: 'switch-claude' | 'switch-codex' | 'switch-antigravity' | 'new-session',
  ): boolean {
    const requestId = this.terminalOpening?.requestId ?? this.terminalReturnRequestId ?? this.pendingRequestId;
    if ((!this.terminalOpening && !this.terminalOwnsSurface) || !requestId) return false;
    if (item.startsWith('switch-')) {
      this.terminalSessionSurface = undefined;
    }
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: `terminal-${item}`,
        requestId,
      },
    });
    return true;
  }

  private isQuickNotesReader(): boolean {
    return this.view === 'data' && this.pendingTitle === 'QUICKNOTES'
      && this.dataSurface !== undefined
      && isQuickNotesReaderTitle(this.dataSurface.title);
  }

  private requestQuickNotesPage(eventType: number): void {
    if (!this.isQuickNotesReader() || this.dataPagePending || !this.noteReaderTraceId
      || !this.pendingRequestId) return;
    const direction = eventType === OsEventTypeList.SCROLL_TOP_EVENT ? -1
      : eventType === OsEventTypeList.SCROLL_BOTTOM_EVENT ? 1 : 0;
    if (!direction) return;
    if (!this.hintOffersPage(eventType)) return;
    const counter = /^(\d+)\/(\d+) · /.exec(this.dataSurface?.items[0] ?? '');
    if (!counter) return;
    this.dataPagePending = true;
    this.link.send({kind: 'input', event: {
      containerName: 'cappage', selectedName: 'QUICKNOTES',
      selectedIndex: Number(counter[1]) - 1,
      eventType, requestId: this.pendingRequestId, traceId: this.noteReaderTraceId,
    }});
    this.armResponseTimeout('QUICKNOTES', this.pendingRequestId);
  }

  /** A reader the Mac pages that has no request of its own above (such as a
   * spoken terminal reply under check): QuickNotes and the Messages review
   * keep theirs. */
  private isMacPagedReader(): boolean {
    return this.dataSurface?.nativeTextPage === true
      && this.dataSurface.readerPage !== undefined
      && !this.isQuickNotesReader();
  }

  /** Past the reader's local edge, ask the Mac for its neighbouring page.
   * The request names the reader the Mac opened (its id and current page)
   * and the capability that owns it, the title's family. */
  private requestReaderPage(eventType: number): void {
    const surface = this.dataSurface;
    const reader = surface?.readerPage;
    if (!surface || !reader || this.dataPagePending || !this.pendingRequestId) return;
    const direction = eventType === OsEventTypeList.SCROLL_TOP_EVENT ? -1
      : eventType === OsEventTypeList.SCROLL_BOTTOM_EVENT ? 1 : 0;
    const target = reader.index + direction;
    if (direction === 0 || target < 0 || target >= reader.count) return;
    // Swiping back lands on the end of the previous page, as it reads.
    this.messagePageDirection = direction;
    this.dataPagePending = true;
    this.link.send({kind: 'input', event: {
      containerName: 'cappage', selectedName: titleFamily(surface.title),
      selectedIndex: reader.index, eventType, requestId: this.pendingRequestId, traceId: reader.id,
    }});
    if (this.pendingTitle) this.armResponseTimeout(this.pendingTitle, this.pendingRequestId);
  }

  private isReviewReader(): boolean {
    return REVIEW_READER_TITLES.has(this.dataSurface?.title.trim().toUpperCase() ?? '');
  }

  /** The Mac's last page, shown to its last firmware page. */
  private reviewOnLastPage(): boolean {
    const reader = this.dataSurface?.readerPage;
    return reader !== undefined && reader.index === reader.count - 1
      && (this.hud.isTextPageAtEnd?.() ?? true);
  }

  private retireQuickNotesReader(destination: 'list' | 'home'): void {
    if (this.pendingTitle === 'QUICKNOTES' && this.pendingRequestId
      && (this.noteReaderTraceId || destination === 'home')) {
      this.link.send({kind: 'input', event: {
        containerName: 'capability-lifecycle', selectedName: `quicknotes-${destination}`,
        requestId: this.pendingRequestId,
      }});
    }
    this.noteReaderTraceId = undefined;
  }

  private async openCapability(
    picked: Exclude<(typeof CAPABILITIES)[number], 'Settings' | 'Search'> | 'Notifications' | 'QuickNotes',
    index: number,
    planningAnchorUnixMs?: number,
    receiptRefresh?: {
      monitoring?: ProductivityHudModel;
      selection?: { contextLabel?: string; item: string; index: number };
    },
    initialSelectedIndex = 0,
  ): Promise<void> {
    this.departSurface('feature');
    // Retrying an unopened Messages or Mail picker replaces its request on the brain.
    // There is no selected conversation or draft requiring a second Home.
    const retryingUnopenedComms = !this.messageLifecycleBinding
      && ((picked === 'Messages' && this.pendingTitle === 'MESSAGES')
        || (picked === 'Mail' && this.pendingTitle === 'MAIL'));
    if (!retryingUnopenedComms) this.leaveMessages();
    this.retireQuickNotesReader('home');
    if (picked === 'Reminders') this.planningDrillDown = false;
    this.clearResponseTimeout();
    this.messagesRetry = false;
    const transition = this.beginTransition();
    const title = picked.toUpperCase();
    const requestId = `hud-request-${this.randomId()}`;
    // A verified outcome already supplies feedback. Request its authoritative
    // agenda immediately instead of spending another paint on a loading page.
    const shown = receiptRefresh !== undefined || await this.hud.showList([`Loading recent ${picked.toLowerCase()}…`], {
      title,
      hint: '2x tap: back',
      ...(usesTextPage(title) ? { nativeTextPage: true } : { nativeFirmwareList: true }),
    });
    if (!this.isCurrentTransition(transition)) return;
    if (!shown) {
      await this.close();
      return;
    }
    this.view = 'data';
    this.pendingTitle = title;
    this.pendingRequestId = requestId;
    this.notificationRefreshSelection = picked === 'Notifications'
      ? { requestId, index: initialSelectedIndex } : undefined;
    if (receiptRefresh) this.planningReceiptRefresh = { requestId, ...receiptRefresh };
    if (picked === 'Agent Terminal') {
      // A busy lane opens directly without a picker row, so the request
      // itself identifies this explicit selection on both sides of the wire.
      this.terminalOpening = { requestId, selectionId: requestId };
    }
    this.dataItemCount = 0;
    this.dataRowsSelectable = false;
    this.dataSelectionPending = false;
    this.messagesScreen = undefined;
    this.dataHint = undefined;
    this.dataPagePending = false;
    this.selectedIndex = 0;
    this.dataSurface = undefined;
    this.dataReturn = undefined;
    this.dataGrandparent = undefined;
    const event: InputEventPayload = {
      containerName: 'capmenu',
      eventType: 0,
      selectedIndex: index,
      selectedName: picked,
      requestId,
    };
    if (picked === 'Reminders' && isPlanningAnchor(planningAnchorUnixMs)) {
      event.planningAnchorUnixMs = planningAnchorUnixMs;
    }
    this.link.send({
      kind: 'input',
      event,
    });
    // Every capability answers over the same lossy path (hud.list,
    // agent_terminal.view, or navigation.view). Arm the honest retry state for
    // all of them: a dropped response must never strand the wearer on a
    // "Loading…" frame with only Back as an undocumented escape.
    this.armResponseTimeout(title, requestId);
  }

  /** Take ownership of a Mac-initiated (voice) generation. Mirrors the state
   * openCapability establishes, minus the request we never sent; the normal
   * presentList path then paints and activates it. An unknown title family
   * leaves state untouched so the ordinary guards drop the frame. */
  private adoptVoiceGeneration(title: string, requestId: string): void {
    const said = (title.split('·')[0] ?? '').trim().toUpperCase();
    // A Mac brain opens Reminders by voice under its PLANNING title.
    const family = said === 'PLANNING' ? REMINDERS_TITLE : said;
    // Notifications and QuickNotes are pages the Mac opens (by voice, or
    // QuickNotes from the overview's rail) without being menu rows; Search
    // is a menu row whose page is a panel tab, not a Mac capability page.
    const known = family === 'NOTIFICATIONS' || family === 'QUICKNOTES'
      || CAPABILITIES.some((name) => name !== 'Search' && name.toUpperCase() === family);
    if (!known) return;
    this.leaveMessages();
    this.retireTerminalOpening();
    this.retireQuickNotesReader('home');
    this.clearResponseTimeout();
    this.clearProductivityReturn();
    this.view = 'data';
    this.selectedIndex = 0;
    this.pendingTitle = family;
    this.pendingRequestId = requestId;
    this.messagesRetry = false;
    this.messagesScreen = undefined;
    this.dataItemCount = 0;
    this.dataRowsSelectable = false;
    this.dataSelectionPending = false;
    this.dataHint = undefined;
    this.dataPagePending = false;
    this.dataSurface = undefined;
    this.dataReturn = undefined;
    this.dataGrandparent = undefined;
    this.planningDrillDown = false;
  }

  private armResponseTimeout(title: string, requestId: string): void {
    // One live timer: re-arming replaces rather than orphaning the previous
    // timeout, so a stale timer can never fire behind a newer request.
    this.clearResponseTimeout();
    this.responseTimeout = setTimeout(() => {
      void this.showResponseTimeout(title, requestId);
    }, CAPABILITY_RESPONSE_TIMEOUT_MS);
  }

  private clearResponseTimeout(): void {
    if (this.responseTimeout !== undefined) clearTimeout(this.responseTimeout);
    this.responseTimeout = undefined;
  }

  /** A later matching native response still replaces this retry state. */
  private async showResponseTimeout(title: string, requestId: string): Promise<void> {
    this.responseTimeout = undefined;
    if (
      this.view !== 'data'
      || this.pendingTitle !== title
      || this.pendingRequestId !== requestId
    ) return;

    const isCommsRetry = isCommsTitle(title);
    // The guidance must name the row exactly as the sidebar prints it
    // ('QuickNotes', 'Agent Terminal'), so map the timeout title back through
    // CAPABILITIES instead of case-folding it.
    const readable = [...CAPABILITIES, 'QuickNotes'].find((cap) => cap.toUpperCase() === title)
      ?? title.charAt(0) + title.slice(1).toLowerCase();
    this.dataRowsSelectable = false;
    this.dataItemCount = 0;
    const shown = await this.hud.showList(isCommsRetry
      ? [`JOAT did not answer. Tap to retry ${readable}.`]
      : [
        'No response from JOAT yet.',
        `Return to Overview, then open ${readable} to retry.`,
      ], {
      title: `${title} · RETRY`,
      hint: isCommsRetry ? 'tap: retry · 2x tap: back' : '2x tap: back',
      selectable: isCommsRetry,
      // The timeout page replaced a firmware page with four image tiles.
      nativeTextPage: true,
    });
    if (
      this.view !== 'data'
      || this.pendingTitle !== title
      || this.pendingRequestId !== requestId
    ) return;
    if (!shown) {
      await this.close();
      return;
    }
    this.messagesRetry = isCommsRetry;
    // The timeout page has replaced the old controls. Back must never
    // interpret an abandoned discard dialog as the still-visible surface.
    this.dataSurface = undefined;
    this.dataRowsSelectable = isCommsRetry;
    this.dataItemCount = isCommsRetry ? 1 : 0;
    this.messagesScreen = isCommsRetry ? 'retry' : undefined;
    this.dataHint = isCommsRetry ? 'tap: retry · 2x tap: back' : undefined;
    this.dataPagePending = false;
    // A tap whose response was lost must not keep swallowing later taps on
    // the replacement retry surface.
    this.dataSelectionPending = false;
    this.selectedIndex = 0;
  }

  private randomId(): string {
    return globalThis.crypto?.randomUUID?.()
      ?? `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
  }

  /** A long draft's review pages by the Mac's own footer: the Hub never
   * fabricates a page the Mac did not offer. (The thread is a reader and
   * pages through `requestReaderPage`.) */
  private canRequestMessagePage(eventType: number): boolean {
    if (this.dataPagePending || !this.pendingRequestId) return false;
    return this.messagesScreen === 'review' && this.hintOffersPage(eventType);
  }

  private requestMessagePage(eventType: number): void {
    if (!this.pendingRequestId) return;
    const surface = this.dataSurface;
    const direction = eventType === OsEventTypeList.SCROLL_TOP_EVENT ? -1 : 1;
    const reader = surface?.readerPage;
    if (this.messagesScreen !== 'review' || !reader) return;
    this.messagePageDirection = direction;
    this.dataPagePending = true;
    const traceId = reader.id;
    console.info(`[joat trace] trace=${traceId} stage=message-page-requested event=${eventType}`);
    const capability = isCommsTitle(this.pendingTitle) ? this.pendingTitle! : 'MESSAGES';
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'cappage',
        selectedName: capability,
        selectedIndex: reader.index,
        eventType,
        traceId,
        requestId: this.pendingRequestId,
      },
    });
    // A dropped bridge response must not leave the wearer on a dead-end
    // conversation card. The existing timeout replaces it with the honest
    // retry action; a matching page frame clears this timer.
    this.armResponseTimeout(capability, this.pendingRequestId);
  }

  private beginTransition(notifyTerminalHome = true): number {
    this.planningBackPending = false;
    if (notifyTerminalHome) this.retireTerminalOpening();
    else this.terminalOpening = undefined;
    this.clearProductivityReturn();
    this.view = 'transition';
    this.transitionId += 1;
    return this.transitionId;
  }

  private detailReturnSurface(nextTitle: string): DataSurfaceSnapshot | undefined {
    if (!this.pendingTitle || !this.dataSurface) return undefined;
    const current = this.dataSurface.title.trim().toUpperCase();
    const next = nextTitle.trim().toUpperCase();
    if (
      this.pendingTitle === 'QUICKNOTES'
      && [current, next].some((title) => [
        'QUICKNOTES · RECORDING', 'QUICKNOTES · PAUSED', 'QUICKNOTES · DISCARD?',
        LIVE_NOTE_TITLE, 'QUICKNOTES · FINISH',
      ].includes(title))
    ) {
      this.dataReturn = undefined;
      this.dataGrandparent = undefined;
      return undefined;
    }
    if (
      this.pendingTitle === 'QUICKNOTES'
      && (current === 'QUICKNOTES · ACTIONS' || current === 'QUICKNOTES · REMINDERS')
      && (isQuickNotesReaderTitle(next) || next === 'QUICKNOTES · REMINDERS')
    ) {
      return undefined;
    }
    if (current === next || next === this.pendingTitle) return undefined;
    if (!next.startsWith(`${this.pendingTitle} ·`)) return undefined;
    return {
      ...this.dataSurface,
      items: [...this.dataSurface.items],
      ...(this.dataSurface.reminderCard ? { reminderCard: { ...this.dataSurface.reminderCard } } : {}),
      ...(this.dataSurface.terminalCard ? { terminalCard: { ...this.dataSurface.terminalCard } } : {}),
      selectedIndex: this.selectedIndex,
    };
  }

  private async returnToDataSurface(): Promise<void> {
    const parent = this.dataReturn;
    if (!parent) return;
    if (this.messagesScreen === 'review') {
      this.retireReviewReader();
      const selection = this.messageSelection;
      const action = selection?.action;
      if (selection && action && !messageFinished(action.message.state)) {
        this.sendMessageCancel(selection, action.message.actionId);
        selection.retiredActionIds.add(action.message.actionId);
        selection.action = undefined;
        this.messagePaintRevision += 1;
      }
    }
    if (this.pendingTitle === 'NOTIFICATIONS' && parent.title.trim().toUpperCase() === 'NOTIFICATIONS') {
      // Reading acknowledges a JOAT card. A cached parent would still offer
      // its old active rows against the Mac's updated action mapping.
      await this.openNotifications(parent.selectedIndex);
      return;
    }
    const messagesBinding = this.messageLifecycleBinding;
    const commsPrefix = this.commsLifecyclePrefix();
    if (commsPrefix && parent.title.trim().toUpperCase() === this.pendingTitle) {
      this.retireMessageUI(true);
    }
    if (this.pendingTitle === 'QUICKNOTES') this.retireQuickNotesReader('list');
    if (parent.railTab) {
      // Back from an opened row lands on the tab's CURRENT rows. The Mac
      // pushes every poll, so the list the wearer left may have moved on
      // while they read; a snapshot of it would tap rows the Mac refuses.
      const keep = parent.selectedIndex;
      this.dataReturn = undefined;
      this.dataGrandparent = undefined;
      await this.openPanelTab(parent.railTab, keep);
      return;
    }
    this.dataReturn = this.dataGrandparent;
    this.dataGrandparent = undefined;
    this.clearResponseTimeout();
    const keepTerminalVisit = this.pendingTitle === 'AGENT TERMINAL';
    if (keepTerminalVisit) {
      this.terminalOpening = undefined;
      this.terminalPaintRevision += 1;
    }
    const transition = this.beginTransition(!keepTerminalVisit);
    // Back lands on the parent as the page type it was shown as: a firmware
    // list (the Messages thread, Activity) or a text page keeps that type,
    // or the return would redraw it as four image tiles.
    const parentFirmwareList = usesFirmwareList(parent);
    const shown = await this.hud.showList(parent.items, {
      title: parent.title,
      initialSelectedIndex: parent.selectedIndex,
      ...(parentFirmwareList ? { nativeFirmwareList: true } : {}),
      ...(parent.nativeTextPage ? { nativeTextPage: true } : {}),
      contextLabel: parent.contextLabel,
      controlStartIndex: parent.controlStartIndex,
      planningEntries: parent.planningEntries,
      hint: parent.hint,
      selectable: parent.selectable,
      ...(parent.reminderCard ? { reminderCard: parent.reminderCard } : {}),
      ...(parent.terminalCard ? { terminalCard: parent.terminalCard } : {}),
      ...(parent.railTab ? { railTab: parent.railTab } : {}),
      ...(typeof parent.cuesEnabled === 'boolean' ? { cuesEnabled: parent.cuesEnabled } : {}),
      ...(typeof parent.noteCanCreateReminders === 'boolean'
        ? { noteCanCreateReminders: parent.noteCanCreateReminders } : {}),
    });
    if (!this.isCurrentTransition(transition)) return;
    if (!shown) {
      await this.close();
      return;
    }
    this.view = 'data';
    this.dataItemCount = parent.items.length;
    this.dataRowsSelectable = parent.selectable;
    this.dataSelectionPending = false;
    this.messagesRetry = parent.messagesRetry;
    this.messagesScreen = parent.messagesScreen;
    this.dataHint = parent.hint;
    this.dataPagePending = false;
    // A firmware list comes back with row one highlighted; so does the cursor.
    this.selectedIndex = parentFirmwareList ? 0 : parent.selectedIndex;
    this.dataSurface = parent;
    if (commsPrefix && this.pendingTitle) {
      const returnedTitle = parent.title.trim().toUpperCase();
      if (returnedTitle === this.pendingTitle) {
        this.messagesLifecycle(`${commsPrefix}-list`, messagesBinding);
      } else if (returnedTitle === `${this.pendingTitle} · CONVERSATION`) {
        this.messagesLifecycle(`${commsPrefix}-conversation`, messagesBinding);
      }
    }
    if (this.pendingTitle === 'AGENT TERMINAL' && this.pendingRequestId) {
      const returnedTitle = parent.title.trim().toUpperCase();
      if (returnedTitle === 'AGENT TERMINAL') {
        this.terminalSessionSurface = undefined;
        this.link.send({
          kind: 'input',
          event: {
            containerName: 'capability-lifecycle',
            selectedName: 'terminal-agents',
            requestId: this.pendingRequestId,
          },
        });
      }
    }
  }

  private async returnFromTerminalToSessions(): Promise<void> {
    const sessionSurface = this.terminalSessionSurface;
    const agentSurface = this.terminalAgentSurface;
    const requestId = this.terminalOpening?.requestId ?? this.terminalReturnRequestId;
    if (!sessionSurface) {
      await this.close();
      return;
    }
    this.retireTerminalSurface();
    this.terminalOpening = undefined;
    this.terminalSessionSurface = undefined;
    this.terminalAgentSurface = undefined;
    this.terminalReturnRequestId = undefined;
    this.terminalPaintRevision += 1;
    this.clearResponseTimeout();
    const transition = this.beginTransition(false);
    const firmwareList = usesFirmwareList(sessionSurface);
    const shown = await this.hud.showList(sessionSurface.items, {
      title: sessionSurface.title,
      initialSelectedIndex: sessionSurface.selectedIndex,
      ...(firmwareList ? { nativeFirmwareList: true } : {}),
      ...(sessionSurface.nativeTextPage ? { nativeTextPage: true } : {}),
      contextLabel: sessionSurface.contextLabel,
      controlStartIndex: sessionSurface.controlStartIndex,
      planningEntries: sessionSurface.planningEntries,
      hint: sessionSurface.hint,
      selectable: sessionSurface.selectable,
      ...(sessionSurface.terminalCard ? { terminalCard: sessionSurface.terminalCard } : {}),
    });
    if (!this.isCurrentTransition(transition)) return;
    if (!shown) {
      await this.close();
      return;
    }
    this.view = 'data';
    this.pendingTitle = 'AGENT TERMINAL';
    this.pendingRequestId = requestId;
    this.dataItemCount = sessionSurface.items.length;
    this.dataRowsSelectable = sessionSurface.selectable;
    this.dataSelectionPending = false;
    this.messagesRetry = false;
    this.messagesScreen = undefined;
    this.dataHint = sessionSurface.hint;
    this.dataPagePending = false;
    this.selectedIndex = firmwareList ? 0 : sessionSurface.selectedIndex;
    this.dataSurface = this.cloneSurfaceSnapshot(sessionSurface);
    this.dataReturn = agentSurface ? this.cloneSurfaceSnapshot(agentSurface) : undefined;
    this.dataGrandparent = undefined;
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'terminal-sessions',
        ...(requestId ? { requestId } : {}),
      },
    });
  }

  private scheduleProductivityReturn(phase: ProductivityHudModel['phase']): void {
    if (!isTerminalProductivityOutcome(phase) || !this.productivityReturn) return;
    if (phase === 'saved' || phase === 'completed' || phase === 'monitoring') {
      void this.openCapability(
        'Reminders', CAPABILITIES.indexOf('Reminders'), this.productivityAnchorUnixMs,
        { selection: this.productivitySelection },
      );
      return;
    }
    const epoch = ++this.productivityReturnEpoch;
    this.productivityReturnTimer = setTimeout(() => {
      this.productivityReturnTimer = undefined;
      if (
        this.productivityReturnEpoch !== epoch
        || this.view !== 'productivity'
        || this.productivityReturn !== 'Reminders'
      ) return;
      void this.openCapability(
        'Reminders',
        CAPABILITIES.indexOf('Reminders'),
        this.productivityAnchorUnixMs,
        { selection: this.productivitySelection },
      );
    }, PRODUCTIVITY_OUTCOME_RETURN_DELAY_MS);
  }

  /** The bridge verified the Reminder and the Mac persisted its monitor.
   * Reload Planning now, then show that monitoring fact over the same agenda. */
  private scheduleReminderMonitoring(saved: ProductivityHudModel): void {
    if (!this.productivityReturn) return;
    void this.openCapability(
      'Reminders', CAPABILITIES.indexOf('Reminders'), saved.planningAnchorUnixMs,
      { monitoring: saved, selection: this.productivitySelection },
    );
  }

  /** Refresh data first; the subsequent receipt never reopens or reloads a page. */
  private scheduleMonitoringReceipt(saved: ProductivityHudModel, requestId: string): void {
    const epoch = ++this.productivityReturnEpoch;
    this.productivityReturnTimer = setTimeout(() => {
      this.productivityReturnTimer = undefined;
      if (
        this.productivityReturnEpoch !== epoch
        || this.view !== 'data'
        || !isRemindersTitle(this.pendingTitle)
        || this.pendingRequestId !== requestId
        || this.contextualMenuOpen
      ) return;
      void this.hud.showProductivity({
        domain: 'reminders',
        phase: 'monitoring',
        title: saved.title,
        primary: 'Monitoring armed',
        secondary: 'Native alarm is scheduled. JOAT will check at due time.',
        hint: '2x tap: back',
        planningAnchorUnixMs: saved.planningAnchorUnixMs,
      });
    }, PRODUCTIVITY_OUTCOME_RETURN_DELAY_MS);
  }

  /** The productivity page on the glass while `view` is 'productivity'. */
  private productivityShown?: ProductivityHudModel;

  private clearProductivityReturn(): void {
    this.productivityShown = undefined;
    this.planningReceiptRefresh = undefined;
    this.productivityReturnEpoch += 1;
    if (this.productivityReturnTimer !== undefined) {
      clearTimeout(this.productivityReturnTimer);
      this.productivityReturnTimer = undefined;
    }
  }

  private isCurrentTransition(transition: number): boolean {
    return this.view === 'transition' && this.transitionId === transition;
  }

  private async close(): Promise<void> {
    this.departSurface('home');
    this.retireTerminalOpening();
    this.retireQuickNotesReader('home');
    this.leaveMessages();
    this.clearResponseTimeout();
    this.clearProductivityReturn();
    this.transitionId += 1;
    this.view = 'closed';
    this.selectedIndex = 0;
    this.pendingTitle = undefined;
    this.pendingRequestId = undefined;
    this.productivityReturn = undefined;
    this.productivityAnchorUnixMs = undefined;
    this.planningDrillDown = false;
    this.dataItemCount = 0;
    this.dataRowsSelectable = false;
    this.dataSelectionPending = false;
    this.messagesRetry = false;
    this.messagesScreen = undefined;
    this.dataHint = undefined;
    this.dataPagePending = false;
    this.dataSurface = undefined;
    this.dataReturn = undefined;
    this.dataGrandparent = undefined;
    // Restore a LIVE home, not a souvenir of the menu — a stale status line
    // over a blank page reads as a dead assistant (observed on hardware).
    await this.hud.showDefault();
    await this.hud.setStatus(this.micIsOpen() ? 'JOAT · listening' : 'JOAT · mic off');
    // HudPresenter restores the buffered dashboard atomically. Asking the Mac
    // to repaint here used to overwrite a newer card with an older last_reply.
    this.onHome();
  }

  /** Paint ONE focus list frame upfront before dialing the Mac so HudPresenter's
   * surface is already 'list' before the Mac socket sends on_connect clears. */
  async prepareMacHandoffPage(name: HandoffCapability): Promise<boolean> {
    this.departSurface('feature');
    this.leaveMessages();
    this.retireQuickNotesReader('home');
    this.planningDrillDown = false;
    this.clearResponseTimeout();
    this.messagesRetry = false;
    const transition = this.beginTransition();
    const title = name.toUpperCase();
    const shown = await this.hud.showList([`Opening ${name} on your Mac…`], {
      title,
      hint: '2x tap: back',
      selectable: false,
      ...(usesTextPage(title) ? { nativeTextPage: true } : { nativeFirmwareList: true }),
    });
    if (!this.isCurrentTransition(transition)) return false;
    this.view = 'data';
    this.pendingTitle = title;
    this.pendingRequestId = undefined;
    this.notificationRefreshSelection = undefined;
    this.planningReceiptRefresh = undefined;
    this.selectedIndex = 0;
    this.dataItemCount = 0;
    this.dataRowsSelectable = false;
    this.dataSelectionPending = false;
    this.messagesScreen = undefined;
    this.dataHint = '2x tap: back';
    this.dataPagePending = false;
    this.dataSurface = undefined;
    this.dataReturn = undefined;
    this.dataGrandparent = undefined;
    return shown;
  }

  /** Open a page a phone brain handed over, on the Mac now connected. */
  async openOnMac(name: HandoffCapability): Promise<void> {
    const title = name.toUpperCase();
    const index = CAPABILITIES.indexOf(name);
    const alreadyPrepared = this.view === 'data' && this.pendingTitle === title;
    if (!alreadyPrepared) {
      this.departSurface('feature');
      this.leaveMessages();
      this.retireQuickNotesReader('home');
      this.planningDrillDown = false;
    } else {
      this.clearStashedTerminalPickers();
      this.retireTerminalSurface();
    }
    this.clearResponseTimeout();
    this.messagesRetry = false;
    const transition = this.beginTransition();
    const requestId = `hud-request-${this.randomId()}`;
    if (!alreadyPrepared) {
      await this.hud.showList([`Loading recent ${name.toLowerCase()}…`], {
        title,
        hint: '2x tap: back',
        ...(usesTextPage(title) ? { nativeTextPage: true } : { nativeFirmwareList: true }),
      });
      if (!this.isCurrentTransition(transition)) return;
    }
    this.view = 'data';
    this.pendingTitle = title;
    this.pendingRequestId = requestId;
    this.notificationRefreshSelection = undefined;
    this.planningReceiptRefresh = undefined;
    if (name === 'Agent Terminal') {
      this.terminalOpening = { requestId, selectionId: requestId };
    }
    this.dataItemCount = 0;
    this.dataRowsSelectable = false;
    this.dataSelectionPending = false;
    this.messagesScreen = undefined;
    this.dataHint = alreadyPrepared ? this.dataHint : undefined;
    this.dataPagePending = false;
    this.selectedIndex = 0;
    this.dataSurface = undefined;
    this.dataReturn = undefined;
    this.dataGrandparent = undefined;
    this.link.send({
      kind: 'input',
      event: {
        containerName: 'capmenu',
        eventType: 0,
        selectedIndex: index,
        selectedName: name,
        requestId,
      },
    });
    this.armResponseTimeout(title, requestId);
  }

  /** A page the plugin draws itself, with Back to Home: the hand-off's
   * "Opening Agent Terminal on your Mac…" and its "No Mac answered". */
  async showLocalPage(title: string, items: string[]): Promise<boolean> {
    this.leaveMessages();
    this.retireQuickNotesReader('home');
    this.clearResponseTimeout();
    this.messagesRetry = false;
    const transition = this.beginTransition();
    const shown = await this.hud.showList(items, { title, hint: '2x tap: back', selectable: false, nativeTextPage: true });
    if (!this.isCurrentTransition(transition)) return false;
    if (!shown) {
      await this.close();
      return false;
    }
    this.view = 'data';
    this.pendingTitle = title;
    this.pendingRequestId = undefined;
    this.selectedIndex = 0;
    this.dataItemCount = 0;
    this.dataRowsSelectable = false;
    this.dataSelectionPending = false;
    this.messagesScreen = undefined;
    this.dataHint = undefined;
    this.dataPagePending = false;
    this.dataSurface = undefined;
    this.dataReturn = undefined;
    this.dataGrandparent = undefined;
    return true;
  }
}
