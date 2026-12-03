import { afterEach, describe, expect, it, vi } from 'vitest';
import { AudioInputSource, EventSourceType, OsEventTypeList, type EvenHubEvent } from '@evenrealities/even_hub_sdk';
import { CONTEXT_MENU_MAX_MS, EventRouter, MENU_LONG_PRESS_WINDOW_MS, type LifecycleHandler } from './EventRouter';
import { PendingNotificationDismissals } from './NotificationCard';
import type { BridgeClient } from './BridgeClient';
import type { MacLink } from './MacLink';
import type { AudioStreamer } from './AudioStreamer';
import type { ImuMonitor } from './ImuMonitor';
import { CapabilityMenu } from './CapabilityMenu';
import {
  QUICKNOTES_ADD_MENU_ID,
  QUICKNOTES_CUES_MENU_ID,
  QUICKNOTES_PREP_MENU_ID,
  QUICKNOTES_REMINDERS_MENU_ID,
  QUICKNOTES_UNDO_MENU_ID,
  NAVIGATION_STOP_MENU_ID,
  TERMINAL_NEW_SESSION_MENU_ID,
  TERMINAL_SWITCH_ANTIGRAVITY_MENU_ID,
  TERMINAL_SWITCH_CLAUDE_MENU_ID,
  TERMINAL_SWITCH_CODEX_MENU_ID,
} from './types';
import { Settings } from './Settings';
import type { HudPresenter } from './HudPresenter';
import { CAPABILITY_MENU_ID_BASE, type UplinkMessage } from './types';

function make(
  menuConsumesLists = false,
  diagnostics?: { record: (event: unknown) => void },
  navigationActive = false,
  terminalActive = false,
  assistantOverlayVisible = false,
  notificationVisible = false,
  panelSwipeOwned = false,
  panelExpanded = false,
  // Refreshable implies expanded, never the reverse: the pomodoro page is
  // expanded but excluded from the carve-out, so it keeps the mic.
  panelRefreshable = panelExpanded,
  promptedInput?: { isActive(): boolean; cancel(reason?: string): void },
  confirmationRetry?: () => (() => boolean) | undefined,
) {
  let dispatch: (e: EvenHubEvent) => void = () => {};
  const sent: UplinkMessage[] = [];
  const audio = {
    ingest: vi.fn(),
    isOpen: true,
    lastSource: 0,
    stop: vi.fn(async () => {}),
    start: vi.fn(async () => true),
  };
  const imu = {
    ingest: vi.fn(),
    isPending: vi.fn(() => false),
    confirmByTap: vi.fn(),
    declineByTap: vi.fn(() => false),
  };
  const menu = {
    // Production `CapabilityMenu.toggle()` is async; the router chains on it
    // to hold one Back at a time.
    toggle: vi.fn(async () => {}),
    handleList: vi.fn(() => menuConsumesLists),
    handleScroll: vi.fn(() => menuConsumesLists),
    handleClick: vi.fn(() => menuConsumesLists),
    openSettings: vi.fn(),
    openPlanning: vi.fn(),
    // `menuConsumesLists` stands in for "a menu view owns input", which is
    // exactly when the overview click-to-notifications drill-in must NOT fire.
    isOpen: vi.fn(() => menuConsumesLists),
    openNotifications: vi.fn(async () => {}),
    openActiveTab: vi.fn(async () => {}),
    // The overview's tab rail: a resting swipe is consumed only when the
    // menu is closed, and long-press-release refreshes only inside an
    // expanded tab. Both default to "not owning" so every other test keeps
    // its established relay and mic behaviour.
    handleOverviewSwipe: vi.fn(() => !menuConsumesLists && panelSwipeOwned),
    isPanelExpanded: vi.fn(() => panelExpanded),
    isPanelRefreshable: vi.fn(() => panelRefreshable),
    refreshPanel: vi.fn(),
    openFromContextualMenu: vi.fn(async () => {}),
    sendTerminalMenuAction: vi.fn(() => true),
  };
  const navigation = {
    isActive: vi.fn(() => navigationActive),
    handleClick: vi.fn(() => navigationActive),
    handleScroll: vi.fn(async () => navigationActive),
    handleCancel: vi.fn(() => navigationActive),
  };
  const terminal = {
    isActive: vi.fn(() => terminalActive),
    handleClick: vi.fn(() => terminalActive),
    handleCancel: vi.fn(() => false),
    // False by default: only a pending tool approval claims a swipe as deny;
    // otherwise swipes scroll the conversation viewport.
    handleSwipe: vi.fn(() => false),
    // False by default: only a running work session claims a long-press.
    handleLongPress: vi.fn(() => false),
    consumeAcceptedAction: vi.fn(() => terminalActive ? {
      action: 'begin_terminal_input' as const,
      surface: 'agent_terminal' as const,
    } : undefined),
  };
  const assistantOverlay = {
    hasAssistantOverlay: vi.fn(() => assistantOverlayVisible),
    scrollAssistantOverlay: vi.fn(() => assistantOverlayVisible),
    dismissAssistantOverlay: vi.fn(async () => true),
    hasAssistantConversation: vi.fn(() => false),
    assistantConversationIdentity: vi.fn((): { conversationId: string; revision: number } | undefined => undefined),
    isAssistantConversationContinuePromptVisible: vi.fn(() => false),
    scrollAssistantConversation: vi.fn(() => false),
    continueAssistantConversation: vi.fn(async () => false),
    requestAssistantConversationExit: vi.fn(async (): Promise<
      'inactive' | 'prompted' | 'exited' | 'failed'
    > => 'inactive'),
    dismissAssistantConversation: vi.fn(async (_id: string, _rev: number) => true),
    hasVisibleNotification: vi.fn(() => notificationVisible),
    dismissVisibleNotification: vi.fn(async () => true),
  };
  const shutDownPageContainer = vi.fn(async (_mode: number) => true);
  const lifecycle: LifecycleHandler = {
    onForegroundEnter: vi.fn(),
    onForegroundExit: vi.fn(),
    onContextualMenu: vi.fn(),
    onExit: vi.fn(),
  };
  const link = {
    send: (message: UplinkMessage) => sent.push(message),
    sendConversationAction: (message: UplinkMessage) => {
      sent.push(message);
      return true;
    },
    connect: vi.fn(),
    wasReplaced: false,
  };
  const client = {
    track: (u: () => void) => u,
    require: () => ({
      onEvenHubEvent: (cb: (e: EvenHubEvent) => void) => {
        dispatch = cb;
        return () => {};
      },
      shutDownPageContainer,
    }),
  };
  const transcriptScroll = vi.fn(() => true);
  const router = new EventRouter(
    client as unknown as BridgeClient,
    link as unknown as MacLink,
    audio as unknown as AudioStreamer,
    imu as unknown as ImuMonitor,
    menu as unknown as CapabilityMenu,
    lifecycle,
    diagnostics,
    navigation,
    terminal,
    assistantOverlay,
    transcriptScroll,
    promptedInput,
    confirmationRetry,
  );
  router.attach();
  return {
    router,
    fire: (e: unknown) => dispatch(e as EvenHubEvent),
    sent,
    transcriptScroll,
    audio,
    imu,
    menu,
    navigation,
    terminal,
    assistantOverlay,
    lifecycle,
    link,
    shutDownPageContainer,
  };
}

it('a replaced document ignores gestures and PCM while retaining host lifecycle recovery', () => {
  const r = make();
  r.link.wasReplaced = true;
  r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
  r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
  r.fire({ menuItemClickEvent: { itemID: 2 } });
  r.fire({ audioEvent: { audioPcm: [1, 2] } });
  r.fire({ textEvent: { eventType: OsEventTypeList.SCROLL_TOP_EVENT } });
  expect(r.audio.start).not.toHaveBeenCalled();
  expect(r.audio.stop).not.toHaveBeenCalled();
  expect(r.audio.ingest).not.toHaveBeenCalled();
  expect(r.sent).toEqual([]);
  r.fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_ENTER_EVENT } });
  expect(r.lifecycle.onForegroundEnter).toHaveBeenCalledOnce();
});

/**
 * The protobuf transport omits zero-valued fields, so a single press arrives
 * with eventType ABSENT rather than 0. Every click test below omits it
 * deliberately — that is the real wire shape, and asserting against an
 * explicit 0 would pass while the device fails.
 */
const click = (eventSource: number) => ({ sysEvent: { eventSource } });

describe('EventRouter — audio and IMU', () => {
  it('ignores the SDK startup source announcement instead of inventing a left tap', () => {
    const events: unknown[] = [];
    const { fire, assistantOverlay, sent } = make(
      false, { record: (event) => events.push(event) }, false, false, true,
    );

    fire({ sysEvent: { eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L } });

    expect(assistantOverlay.dismissAssistantOverlay).not.toHaveBeenCalled();
    expect(events).toEqual([]);
    expect(sent).toEqual([]);
  });

  it('audio frames go to the streamer', () => {
    const { fire, audio } = make();
    fire({ audioEvent: { audioPcm: [1, 2, 3] } });
    expect(audio.ingest).toHaveBeenCalledWith([1, 2, 3], undefined, undefined);
  });

  it.each([AudioInputSource.Glasses, AudioInputSource.Phone])(
    'forwards the SDK actual %s audio source alongside speaker attribution', (source) => {
      const { fire, audio } = make();
      fire({ audioEvent: { audioPcm: [2, 1], speakerRole: 'other', source } });

      expect(audio.ingest).toHaveBeenCalledExactlyOnceWith([2, 1], 'other', source);
    },
  );

  it('does not replace an unknown SDK audio source with the requested microphone', () => {
    const { fire, audio } = make();
    fire({ audioEvent: { audioPcm: [2, 1], speakerRole: 'self', source: 'future-microphone' } });

    expect(audio.ingest).toHaveBeenCalledExactlyOnceWith([2, 1], 'self', 'future-microphone');
  });

  it('IMU reports go to the monitor and are not relayed', () => {
    const { fire, imu, sent } = make();
    fire({ sysEvent: { eventType: OsEventTypeList.IMU_DATA_REPORT, imuData: { y: 0.1 } } });
    expect(imu.ingest).toHaveBeenCalled();
    expect(sent).toEqual([]);
  });
});

describe('EventRouter — confirm gestures', () => {
  it('right-temple press confirms, with eventType omitted as the device sends it', () => {
    const { fire, imu, sent } = make();
    imu.isPending.mockReturnValue(true);
    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));
    expect(imu.confirmByTap).toHaveBeenCalledTimes(1);
    expect(sent).toEqual([]);
  });

  it('ring press confirms', () => {
    const { fire, imu } = make();
    imu.isPending.mockReturnValue(true);
    fire(click(EventSourceType.TOUCH_EVENT_FROM_RING));
    expect(imu.confirmByTap).toHaveBeenCalledTimes(1);
  });

  it('a non-decision temple press opens the tab the overview rail has selected', () => {
    const { fire, imu, menu, sent } = make();
    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_L));
    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(imu.declineByTap).not.toHaveBeenCalled();
    // Consumed locally: this is the drill-in for what is already on the
    // glass. The old relay carried no containerName, so the Mac dropped it.
    expect(menu.openActiveTab).toHaveBeenCalledTimes(1);
    expect(sent).toEqual([]);
  });

  it('leaves a click alone while a menu view already owns input', () => {
    const { fire, menu } = make(true);
    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_L));
    expect(menu.openActiveTab).not.toHaveBeenCalled();
    expect(menu.handleClick).toHaveBeenCalledTimes(1);
  });

  it('a swipe on the resting overview moves along the tab rail and never reaches the Mac', () => {
    const { fire, menu, sent } = make(false, undefined, false, false, false, false, true);
    fire({ textEvent: { eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } });
    fire({ textEvent: { eventType: OsEventTypeList.SCROLL_TOP_EVENT } });
    expect(menu.handleOverviewSwipe).toHaveBeenCalledTimes(2);
    expect(sent).toEqual([]);
  });

  it('a live navigation keeps its swipes even when the rail would take them', () => {
    const { fire, menu, navigation } = make(
      false, undefined, true, false, false, false, true,
    );
    fire({ textEvent: { eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } });
    expect(navigation.handleScroll).toHaveBeenCalledWith('down');
    expect(menu.handleOverviewSwipe).not.toHaveBeenCalled();
  });

  it.each([
    EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
    EventSourceType.TOUCH_EVENT_FROM_GLASSES_R,
  ])('G2 temple source %s confirms exactly once and is consumed', (eventSource) => {
    const { fire, imu, sent } = make();
    imu.isPending.mockReturnValue(true);

    fire(click(eventSource));

    expect(imu.confirmByTap).toHaveBeenCalledTimes(1);
    expect(imu.declineByTap).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it.each([
    OsEventTypeList.SCROLL_TOP_EVENT,
    OsEventTypeList.SCROLL_BOTTOM_EVENT,
  ])('a G2 swipe (%s) cancels and consumes an active confirmation', (eventType) => {
    const { fire, imu, sent } = make();
    imu.isPending.mockReturnValue(true);

    fire({ textEvent: { containerID: 2, eventType } });

    expect(imu.declineByTap).toHaveBeenCalledTimes(1);
    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('left-temple double press backs out of an active confirmation', () => {
    const { fire, imu, sent } = make();
    imu.isPending.mockReturnValue(true);

    fire({
      sysEvent: {
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
      },
    });

    expect(imu.declineByTap).toHaveBeenCalledTimes(1);
    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('accepts the capturing text container click shape while a confirmation is active', () => {
    const { fire, imu, sent } = make();
    imu.isPending.mockReturnValue(true);

    // CLICK_EVENT is protobuf zero and is omitted on the wire.
    fire({ textEvent: { containerID: 2 } });

    expect(imu.confirmByTap).toHaveBeenCalledTimes(1);
    expect(imu.declineByTap).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('never approves an active confirmation from an unknown sysEvent source', () => {
    const { fire, imu, sent } = make();
    imu.isPending.mockReturnValue(true);

    fire(click(EventSourceType.TOUCH_EVENT_FORM_DUMMY_NULL));

    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(imu.declineByTap).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('consumes long press without toggling the mic behind an active confirmation', () => {
    const { fire, imu, audio, sent } = make();
    imu.isPending.mockReturnValue(true);

    fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });

    expect(audio.stop).not.toHaveBeenCalled();
    expect(audio.start).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  // Wired as the app wires it: the router asks for the open gate's retry,
  // which is undefined for every gate but a Messages reply draft.
  const withRetry = (retry: (() => boolean) | undefined) => make(
    false, undefined, false, false, false, false, false, false, false, undefined, () => retry,
  );

  it.each([
    ['2x tap', OsEventTypeList.DOUBLE_CLICK_EVENT],
    ['swipe up', OsEventTypeList.SCROLL_TOP_EVENT],
    ['swipe down', OsEventTypeList.SCROLL_BOTTOM_EVENT],
  ] as const)('a %s refuses a gate that offers no retry, wired as the app wires it', (_name, eventType) => {
    const { fire, imu } = withRetry(undefined);
    imu.isPending.mockReturnValue(true);
    fire({ textEvent: { eventType } });
    expect(imu.declineByTap).toHaveBeenCalledTimes(1);
    expect(imu.confirmByTap).not.toHaveBeenCalled();
  });

  it.each(['textEvent', 'sysEvent'] as const)('a 2x tap (%s) on a reply draft is retry, never the mic and never a refusal', (via) => {
    const retry = vi.fn(() => true);
    const { fire, imu, audio, sent } = withRetry(retry);
    imu.isPending.mockReturnValue(true);

    fire({ [via]: { eventType: OsEventTypeList.DOUBLE_CLICK_EVENT } });

    expect(retry).toHaveBeenCalledTimes(1);
    expect(imu.declineByTap).not.toHaveBeenCalled();
    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(audio.stop).not.toHaveBeenCalled();
    expect(audio.start).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('a 2x tap the draft declines is consumed: no refusal is invented', () => {
    const retry = vi.fn(() => false);
    const { fire, imu, audio, sent } = withRetry(retry);
    imu.isPending.mockReturnValue(true);

    fire({ textEvent: { eventType: OsEventTypeList.DOUBLE_CLICK_EVENT } });

    expect(retry).toHaveBeenCalledTimes(1);
    expect(imu.declineByTap).not.toHaveBeenCalled();
    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(audio.stop).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it.each([
    ['long tap', OsEventTypeList.LONG_PRESS_EVENT],
    ['swipe up', OsEventTypeList.SCROLL_TOP_EVENT],
    ['swipe down', OsEventTypeList.SCROLL_BOTTOM_EVENT],
  ] as const)('a %s on a reply draft does nothing: tap and 2x tap are the whole contract', (_name, eventType) => {
    const retry = vi.fn(() => true);
    const { fire, imu, audio, sent } = withRetry(retry);
    imu.isPending.mockReturnValue(true);

    fire({ textEvent: { eventType } });
    fire({ sysEvent: { eventType } });
    if (eventType === OsEventTypeList.LONG_PRESS_EVENT) {
      fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
    }

    expect(retry).not.toHaveBeenCalled();
    expect(imu.declineByTap).not.toHaveBeenCalled();
    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(audio.stop).not.toHaveBeenCalled();
    expect(audio.start).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('leaves 2x tap as the refusal on a gate that offers no retry', () => {
    const { fire, imu } = make();
    imu.isPending.mockReturnValue(true);
    fire({ textEvent: { eventType: OsEventTypeList.DOUBLE_CLICK_EVENT } });
    expect(imu.declineByTap).toHaveBeenCalledTimes(1);
  });

  it('a long tap with no decision pending is not a retry (and not the mic since 2026-10-12)', () => {
    const retry = vi.fn(() => true);
    const { fire, audio } = withRetry(retry);
    fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });

    expect(retry).not.toHaveBeenCalled();
    expect(audio.stop).not.toHaveBeenCalled();
  });

  it('an explicit eventType 0 also confirms, for hosts that do send it', () => {
    const { fire, imu } = make();
    imu.isPending.mockReturnValue(true);
    fire({
      sysEvent: {
        eventType: OsEventTypeList.CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R,
      },
    });
    expect(imu.confirmByTap).toHaveBeenCalledTimes(1);
  });
});

describe('EventRouter — double press', () => {
  it('does not open a menu or OS dialog behind an active confirmation', () => {
    const { fire, imu, menu, sent, shutDownPageContainer } = make();
    imu.isPending.mockReturnValue(true);

    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
      },
    });
    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R,
      },
    });

    expect(menu.toggle).not.toHaveBeenCalled();
    expect(shutDownPageContainer).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('left temple toggles the settings menu and is consumed', () => {
    const { fire, menu, sent, shutDownPageContainer } = make();
    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
      },
    });
    expect(menu.toggle).toHaveBeenCalledTimes(1);
    expect(shutDownPageContainer).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('uses a source-less compatible G2 double press for local Back, not OS exit', () => {
    const { fire, menu, sent, shutDownPageContainer } = make();

    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FORM_DUMMY_NULL,
      },
    });

    expect(menu.toggle).toHaveBeenCalledTimes(1);
    expect(shutDownPageContainer).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('lets a Home notification own a source-less tap before menu selection', () => {
    const { fire, assistantOverlay, menu, sent } = make(
      false, undefined, false, false, false, true,
    );

    fire(click(EventSourceType.TOUCH_EVENT_FORM_DUMMY_NULL));

    expect(assistantOverlay.dismissVisibleNotification).toHaveBeenCalledTimes(1);
    expect(menu.handleClick).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('left temple stops active navigation instead of opening a hidden-overlay sidebar', () => {
    const { fire, menu, navigation, sent } = make(false, undefined, true);
    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
      },
    });

    expect(navigation.handleCancel).toHaveBeenCalledTimes(1);
    expect(menu.toggle).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('left temple double press on a live Agent Terminal backs out to sessions via menu.toggle', () => {
    const { fire, menu, terminal, sent } = make(false, undefined, false, true);
    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
      },
    });

    expect(terminal.handleCancel).toHaveBeenCalledTimes(1);
    expect(menu.toggle).toHaveBeenCalledTimes(1);
    expect(sent).toEqual([]);
  });

  it('right temple is the same local Back as the left, never the OS exit dialog', () => {
    // GesturePolicy owns double press independently of the hand (the
    // simulator's generic double-click is right-sourced, and it used to open
    // the exit confirmation). Exit is the host's own lifecycle, not a gesture.
    const { fire, menu, sent, shutDownPageContainer, lifecycle } = make();
    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R,
      },
    });
    expect(menu.toggle).toHaveBeenCalledTimes(1);
    expect(shutDownPageContainer).not.toHaveBeenCalled();
    expect(lifecycle.onExit).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('a right double press on a live Agent Terminal backs out to sessions, never exits', () => {
    const { fire, terminal, menu, sent, shutDownPageContainer } = make(false, undefined, false, true);

    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R,
      },
    });

    expect(terminal.handleCancel).toHaveBeenCalledTimes(1);
    expect(menu.toggle).toHaveBeenCalledTimes(1);
    expect(shutDownPageContainer).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });
});

describe('EventRouter — lifecycle', () => {
  it('foreground enter and exit reach the handler', () => {
    const { fire, lifecycle } = make();
    fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_ENTER_EVENT } });
    fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_EXIT_EVENT } });
    expect(lifecycle.onForegroundEnter).toHaveBeenCalledTimes(1);
    expect(lifecycle.onForegroundExit).toHaveBeenCalledTimes(1);
  });

  // A press whose release never comes (JOAT went to the background mid-press,
  // or a decision card took the release) must not make the next return to
  // JOAT look like the glasses' menu opening: that skipped the repaint and
  // then dropped every gesture.
  it('a press cut short by going to the background does not swallow the return', () => {
    const { fire, lifecycle } = make();
    fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_EXIT_EVENT } });
    fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_ENTER_EVENT } });
    expect(lifecycle.onForegroundExit).toHaveBeenCalledTimes(1);
    expect(lifecycle.onForegroundEnter).toHaveBeenCalledTimes(1);
    expect(lifecycle.onContextualMenu).not.toHaveBeenCalled();
  });

  it('a press released while a decision card owns input does not swallow the next return', () => {
    const { fire, lifecycle, imu } = make();
    fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    imu.isPending.mockReturnValue(true);
    fire({ textEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
    imu.isPending.mockReturnValue(false);
    fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_ENTER_EVENT } });
    expect(lifecycle.onForegroundEnter).toHaveBeenCalledTimes(1);
    expect(lifecycle.onContextualMenu).not.toHaveBeenCalled();
  });

  it('system exit tears down', () => {
    const { fire, lifecycle } = make();
    fire({ sysEvent: { eventType: OsEventTypeList.SYSTEM_EXIT_EVENT } });
    expect(lifecycle.onExit).toHaveBeenCalledWith('system');
  });

  it('abnormal exit tears down', () => {
    const { fire, lifecycle } = make();
    fire({ sysEvent: { eventType: OsEventTypeList.ABNORMAL_EXIT_EVENT } });
    expect(lifecycle.onExit).toHaveBeenCalledWith('abnormal');
  });

  it('lifecycle events never reach the confirm gate', () => {
    const { fire, imu } = make();
    for (const eventType of [
      OsEventTypeList.FOREGROUND_ENTER_EVENT,
      OsEventTypeList.FOREGROUND_EXIT_EVENT,
      OsEventTypeList.SYSTEM_EXIT_EVENT,
      OsEventTypeList.ABNORMAL_EXIT_EVENT,
    ]) {
      fire({ sysEvent: { eventType } });
    }
    expect(imu.confirmByTap).not.toHaveBeenCalled();
  });
});

describe('EventRouter — text and list', () => {
  it('keeps swipes on the conversation surface; one 2x tap closes it (2026-10-14)', async () => {
    const { fire, sent, menu, assistantOverlay } = make();
    assistantOverlay.hasAssistantConversation.mockReturnValue(true);
    assistantOverlay.assistantConversationIdentity.mockReturnValue({
      conversationId: 'voice-a', revision: 7,
    });
    assistantOverlay.scrollAssistantConversation.mockReturnValue(true);

    fire({ textEvent: { containerName: 'conversation', eventType: OsEventTypeList.SCROLL_TOP_EVENT } });
    fire({ sysEvent: {
      eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
      eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
    } });
    await Promise.resolve();
    await Promise.resolve();

    expect(assistantOverlay.scrollAssistantConversation).toHaveBeenCalledWith('up');
    expect(assistantOverlay.dismissAssistantConversation).toHaveBeenCalledWith('voice-a', 7);
    expect(assistantOverlay.requestAssistantConversationExit).not.toHaveBeenCalled();
    expect(menu.toggle).not.toHaveBeenCalled();
    expect(sent).toContainEqual({
      kind: 'input', event: {
        containerName: 'assistant-conversation', selectedName: 'exit',
        conversationId: 'voice-a', conversationRevision: 7,
      },
    });
  });

  it('a tap with no Continue? to answer closes the card instead of doing nothing (2026-10-14)', async () => {
    // Reproduced freeze: "JOAT: Yes?" over an open QuickNote swallowed every
    // tap. Even QA: "Every gesture has a visible response".
    const { fire, sent, assistantOverlay } = make();
    assistantOverlay.hasAssistantConversation.mockReturnValue(true);
    assistantOverlay.assistantConversationIdentity.mockReturnValue({
      conversationId: 'voice-yes', revision: 1,
    });
    fire({ sysEvent: { eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R } });
    await Promise.resolve();
    await Promise.resolve();
    expect(assistantOverlay.dismissAssistantConversation).toHaveBeenCalledWith('voice-yes', 1);
    expect(assistantOverlay.continueAssistantConversation).not.toHaveBeenCalled();
    expect(sent).toContainEqual(expect.objectContaining({
      event: expect.objectContaining({ selectedName: 'exit', conversationId: 'voice-yes' }),
    }));
  });

  it('a card that could not be closed is not reported to the Mac as closed', async () => {
    const { fire, sent, assistantOverlay } = make();
    assistantOverlay.hasAssistantConversation.mockReturnValue(true);
    assistantOverlay.assistantConversationIdentity.mockReturnValue({
      conversationId: 'voice-b', revision: 2,
    });
    assistantOverlay.dismissAssistantConversation.mockResolvedValueOnce(false);
    fire({ sysEvent: {
      eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
      eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R,
    } });
    await Promise.resolve();
    await Promise.resolve();
    expect(sent).toEqual([]);
  });

  it('continues from the visible inactivity question only after the footer repaint succeeds', async () => {
    const { fire, sent, assistantOverlay } = make();
    assistantOverlay.hasAssistantConversation.mockReturnValue(true);
    assistantOverlay.assistantConversationIdentity.mockReturnValue({
      conversationId: 'voice-a', revision: 7,
    });
    assistantOverlay.isAssistantConversationContinuePromptVisible.mockReturnValue(true);
    assistantOverlay.continueAssistantConversation.mockResolvedValue(true);

    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));
    await Promise.resolve();

    expect(assistantOverlay.continueAssistantConversation).toHaveBeenCalledTimes(1);
    expect(assistantOverlay.requestAssistantConversationExit).not.toHaveBeenCalled();
    expect(sent).toContainEqual({
      kind: 'input', event: {
        containerName: 'assistant-conversation', selectedName: 'continue',
        conversationId: 'voice-a', conversationRevision: 7,
      },
    });
  });

  it('does not acknowledge Continue when its visible footer replacement fails', async () => {
    const { fire, sent, assistantOverlay } = make();
    assistantOverlay.hasAssistantConversation.mockReturnValue(true);
    assistantOverlay.assistantConversationIdentity.mockReturnValue({
      conversationId: 'voice-a', revision: 7,
    });
    assistantOverlay.isAssistantConversationContinuePromptVisible.mockReturnValue(true);
    assistantOverlay.continueAssistantConversation.mockResolvedValue(false);

    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));
    await Promise.resolve();

    expect(sent).toEqual([]);
  });

  it('treats a protobuf-zero left tap as Continue on the visible conversation', async () => {
    const { fire, sent, assistantOverlay } = make();
    assistantOverlay.hasAssistantConversation.mockReturnValue(true);
    assistantOverlay.assistantConversationIdentity.mockReturnValue({
      conversationId: 'voice-left', revision: 4,
    });
    assistantOverlay.isAssistantConversationContinuePromptVisible.mockReturnValue(true);
    assistantOverlay.continueAssistantConversation.mockResolvedValue(true);

    fire({ sysEvent: { eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L } });
    await Promise.resolve();

    expect(sent).toContainEqual({
      kind: 'input', event: {
        containerName: 'assistant-conversation', selectedName: 'continue',
        conversationId: 'voice-left', conversationRevision: 4,
      },
    });
  });

  it('dismisses a visible assistant reply before a hidden feature receives a tap', () => {
    const { fire, sent, menu, navigation, assistantOverlay } = make(
      false, undefined, true, false, true,
    );

    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));

    expect(assistantOverlay.dismissAssistantOverlay).toHaveBeenCalledTimes(1);
    expect(navigation.handleClick).not.toHaveBeenCalled();
    expect(menu.handleClick).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('pages a visible assistant reply before a hidden Agent Terminal swipe action', () => {
    const { fire, sent, terminal, assistantOverlay } = make(
      false, undefined, false, true, true,
    );

    fire({ textEvent: { containerID: 2, eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } });

    expect(assistantOverlay.scrollAssistantOverlay).toHaveBeenCalledWith('down');
    expect(assistantOverlay.dismissAssistantOverlay).not.toHaveBeenCalled();
    expect(terminal.handleSwipe).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('maps a single G2 tap to the active navigation action owner before menu or relay', () => {
    const { fire, sent, menu, navigation } = make(false, undefined, true);
    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));
    expect(navigation.handleClick).toHaveBeenCalledTimes(1);
    expect(menu.handleClick).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('maps a right-temple tap to the live Agent Terminal owner before menu or relay', () => {
    const { fire, sent, menu, terminal } = make(false, undefined, false, true);
    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));
    expect(terminal.handleClick).toHaveBeenCalledTimes(1);
    expect(menu.handleClick).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('records a redacted Agent Terminal action only after the controller accepts it', () => {
    const events: unknown[] = [];
    const { fire } = make(false, { record: (event) => events.push(event) }, false, true);

    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));

    expect(events).toContainEqual({
      type: 'terminal_action', action: 'begin_terminal_input', surface: 'agent_terminal',
      source: 'right', gesture: 'tap', delivery: 'sys',
    });
    expect(JSON.stringify(events)).not.toMatch(/topic|prompt|payload|token|https?:/i);
  });

  it('maps G2 swipes on a live Agent Terminal to the transcript when no approval is pending', () => {
    const { fire, sent, menu, terminal, transcriptScroll } = make(false, undefined, false, true);
    fire({ textEvent: { containerID: 12, eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } });
    fire({ textEvent: { containerID: 12, eventType: OsEventTypeList.SCROLL_TOP_EVENT } });
    expect(transcriptScroll).toHaveBeenNthCalledWith(1, 'down');
    expect(transcriptScroll).toHaveBeenNthCalledWith(2, 'up');
    expect(terminal.handleCancel).not.toHaveBeenCalled();
    expect(menu.handleScroll).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('a left single on a live Agent Terminal is the footer action, not menu or cancel', () => {
    const { fire, menu, terminal, sent } = make(false, undefined, false, true);
    fire({
      sysEvent: {
        eventType: OsEventTypeList.CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
      },
    });
    expect(menu.toggle).not.toHaveBeenCalled();
    expect(menu.openNotifications).not.toHaveBeenCalled();
    expect(terminal.handleCancel).not.toHaveBeenCalled();
    expect(terminal.handleClick).toHaveBeenCalledTimes(1);
    expect(sent).toEqual([]);
  });

  it('a left single the live Agent Terminal declines still reaches the Mac', () => {
    const { fire, menu, terminal, sent } = make(false, undefined, false, true);
    terminal.handleClick.mockReturnValue(false);
    fire({
      sysEvent: {
        eventType: OsEventTypeList.CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
      },
    });
    expect(terminal.handleCancel).not.toHaveBeenCalled();
    expect(menu.toggle).not.toHaveBeenCalled();
    expect(sent).toHaveLength(1);
  });

  it('lets a terminal owner claim left double press when handleCancel returns true', () => {
    const { fire, terminal, menu } = make(false, undefined, false, true);
    terminal.handleCancel.mockReturnValueOnce(true);
    fire({
      sysEvent: {
        eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
        eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
      },
    });
    expect(terminal.handleCancel).toHaveBeenCalledTimes(1);
    expect(menu.toggle).not.toHaveBeenCalled();
  });

  it('lets a swipe deny a pending tool approval before falling back to scrolling', () => {
    const { fire, terminal, transcriptScroll } = make(false, undefined, false, true);
    terminal.handleSwipe.mockReturnValueOnce(true);
    fire({ textEvent: { containerID: 12, eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } });
    expect(terminal.handleSwipe).toHaveBeenCalledTimes(1);
    expect(transcriptScroll).not.toHaveBeenCalled();
  });

  it('maps G2 swipes to the active navigation choice owner before menu or relay', () => {
    const { fire, sent, menu, navigation } = make(false, undefined, true);
    fire({ textEvent: { containerID: 2, eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } });
    expect(navigation.handleScroll).toHaveBeenCalledWith('down');
    expect(menu.handleScroll).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('scrolls arrive as textEvent and relay', () => {
    const { fire, sent, imu } = make();
    fire({ textEvent: { containerID: 2, eventType: OsEventTypeList.SCROLL_TOP_EVENT } });
    expect(sent).toHaveLength(1);
    // Clicks never arrive as textEvent, so this must not confirm.
    expect(imu.confirmByTap).not.toHaveBeenCalled();
  });

  it('custom-surface scrolls are consumed by the open capability menu', () => {
    const { fire, sent, menu } = make(true);
    fire({ textEvent: { containerID: 2, eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } });
    expect(menu.handleScroll).toHaveBeenCalledWith(OsEventTypeList.SCROLL_BOTTOM_EVENT);
    expect(sent).toEqual([]);
  });

  it('selects the highlighted custom-menu row when a host delivers tap as textEvent', () => {
    const { fire, sent, menu } = make(true);

    // Protobuf omits CLICK_EVENT (0), so this is the host's source-less tap
    // shape on the image HUD's transparent text capture layer.
    fire({ textEvent: { containerID: 2, containerName: 'visual-input' } });

    expect(menu.handleClick).toHaveBeenCalledTimes(1);
    expect(menu.handleScroll).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('right click selects the custom menu row instead of confirming or relaying', () => {
    const { fire, sent, menu, imu } = make(true);
    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));
    expect(menu.handleClick).toHaveBeenCalledTimes(1);
    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('selects the custom menu row when a G2 sys click has no physical source', () => {
    const { fire, sent, menu } = make(true);

    fire(click(EventSourceType.TOUCH_EVENT_FORM_DUMMY_NULL));

    expect(menu.handleClick).toHaveBeenCalledTimes(1);
    expect(sent).toEqual([]);
  });

  it('left click selects an open menu row instead of leaving Calendar or Tasks inert', () => {
    const { fire, sent, menu, imu } = make(true);
    fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_L));
    expect(menu.handleClick).toHaveBeenCalledTimes(1);
    expect(imu.confirmByTap).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('list events: consumed by an open menu, relayed otherwise', () => {
    const open = make(true);
    open.fire({ listEvent: { containerID: 3 } });
    expect(open.sent).toEqual([]);

    const closed = make(false);
    closed.fire({ listEvent: { containerID: 3 } });
    expect(closed.sent).toHaveLength(1);
    expect(closed.sent[0]?.kind).toBe('input');
  });

  it('dismisses a Home notification from the native list-event tap before it can relay', () => {
    const { fire, assistantOverlay, menu, sent } = make(
      false, undefined, false, false, false, true,
    );

    // Some G2 firmware surfaces the current Home tile as a List event rather
    // than a system/text event. A protobuf-zero click is omitted on the wire.
    fire({ listEvent: { containerID: 3 } });

    expect(assistantOverlay.dismissVisibleNotification).toHaveBeenCalledTimes(1);
    expect(menu.handleList).not.toHaveBeenCalled();
    expect(sent).toEqual([]);
  });

  it('a first-item selection relays index 0, not undefined', () => {
    // currentSelectItemIndex 0 is omitted by protobuf; without `?? 0` the Mac
    // would receive undefined and mis-handle the top row.
    const { fire, sent } = make(false);
    fire({ listEvent: { containerID: 3, currentSelectItemName: 'first' } });
    expect(sent[0]).toMatchObject({ kind: 'input', event: { selectedIndex: 0 } });
  });
});

describe('EventRouter — long tap never touches the mic', () => {
  /**
   * Long tap does not mute or unmute the mic so it never conflicts with
   * push-to-talk recording on QuickNotes. It keeps its specific contextual
   * roles — hold to talk on an open note, refresh on News/Search, cancel a
   * running work session — and is a no-op elsewhere. Doff still stops the mic.
   *
   * It is still handled in EVERY event class, BEFORE each branch's relay
   * (the SDK delivers long press/release inside list, text or sys events):
   * on a text-capture page the relay would otherwise forward it to the Mac
   * as an ordinary scroll.
   */
  const LONG_PRESS = OsEventTypeList.LONG_PRESS_EVENT;
  const RELEASE = OsEventTypeList.LONG_PRESS_RELEASE_EVENT;

  it('a plain long tap on the overview leaves the mic as it is', () => {
    const r = make();
    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });
    r.fire({ sysEvent: { eventType: RELEASE, eventSource: 1 } });
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.audio.start).not.toHaveBeenCalled();
    expect(r.sent).toEqual([]);
  });

  it('a muted mic is not un-muted by long tap either', () => {
    const r = make();
    r.audio.isOpen = false;
    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });
    r.fire({ sysEvent: { eventType: RELEASE, eventSource: 1 } });
    expect(r.audio.start).not.toHaveBeenCalled();
  });

  it('cancels a running terminal job (2026-10-06)', () => {
    const r = make(false, undefined, false, true);
    r.terminal.handleLongPress.mockReturnValue(true);
    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });
    r.fire({ sysEvent: { eventType: RELEASE, eventSource: 1 } });
    expect(r.terminal.handleLongPress).toHaveBeenCalledTimes(1);
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.audio.start).not.toHaveBeenCalled();
  });

  it('on an Agent Terminal page that is not a running job it does nothing', () => {
    const r = make(false, undefined, false, true);
    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });
    r.fire({ sysEvent: { eventType: RELEASE, eventSource: 1 } });
    expect(r.terminal.handleLongPress).toHaveBeenCalledTimes(1);
    expect(r.audio.stop).not.toHaveBeenCalled();
  });

  it('refreshes an expanded News/Search tab', () => {
    const r = make(true, undefined, false, false, false, false, false, true);
    r.fire({ textEvent: { eventType: LONG_PRESS, containerName: 'main' } });
    r.fire({ textEvent: { eventType: RELEASE, containerName: 'main' } });
    expect(r.menu.refreshPanel).toHaveBeenCalledTimes(1);
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.sent).toEqual([]);
  });

  it('on the Pomodoro page (nothing to re-fetch) it does nothing', () => {
    const r = make(true, undefined, false, false, false, false, false, true, false);
    r.fire({ textEvent: { eventType: LONG_PRESS, containerName: 'main' } });
    r.fire({ textEvent: { eventType: RELEASE, containerName: 'main' } });
    expect(r.menu.refreshPanel).not.toHaveBeenCalled();
    expect(r.audio.stop).not.toHaveBeenCalled();
  });

  it('inside an opened article it does nothing', () => {
    const r = make(true);
    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });
    r.fire({ sysEvent: { eventType: RELEASE, eventSource: 1 } });
    expect(r.menu.refreshPanel).not.toHaveBeenCalled();
    expect(r.audio.stop).not.toHaveBeenCalled();
  });

  it('a textEvent long tap is consumed, not relayed to the Mac as a scroll', () => {
    const r = make();
    r.fire({ textEvent: { eventType: LONG_PRESS, containerName: 'main' } });
    r.fire({ textEvent: { eventType: RELEASE, containerName: 'main' } });
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.sent).toEqual([]);
  });

  it('a listEvent long tap is consumed', () => {
    const r = make();
    r.fire({ listEvent: { eventType: LONG_PRESS } });
    r.fire({ listEvent: { eventType: RELEASE } });
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.sent).toEqual([]);
  });

  it('a stray release is consumed silently — no phantom input', () => {
    const r = make();
    r.fire({ sysEvent: { eventType: RELEASE, eventSource: 1 } });
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.audio.start).not.toHaveBeenCalled();
    expect(r.sent).toEqual([]);
  });

  it('routes a cached Refresh row through tap-then-long tap without toggling the mic', () => {
    // Connection settings moved to the phone (HudPageBuilder.systemMenu):
    // the retired Refresh id stays routed to the settings guidance because a
    // host may still show a cached menu, and it must not mute on the way.
    const r = make();

    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });
    r.fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_ENTER_EVENT } });
    r.fire({ menuItemClickEvent: { itemID: 3 } });
    r.fire({ sysEvent: { eventType: RELEASE, eventSource: 1 } });
    r.fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_EXIT_EVENT } });

    expect(r.menu.openSettings).toHaveBeenCalledTimes(1);
    expect(r.link.connect).not.toHaveBeenCalled();
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.audio.start).not.toHaveBeenCalled();
    expect(r.lifecycle.onForegroundEnter).not.toHaveBeenCalled();
    expect(r.lifecycle.onForegroundExit).not.toHaveBeenCalled();
    expect(r.lifecycle.onContextualMenu).toHaveBeenNthCalledWith(1, true);
    expect(r.lifecycle.onContextualMenu).toHaveBeenNthCalledWith(2, false);
  });

  it('does not leave the app backgrounded after an automation-style menu selection', () => {
    const r = make();

    r.fire({ menuItemClickEvent: { itemID: 5 } });
    r.fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_EXIT_EVENT } });

    expect(r.menu.openPlanning).toHaveBeenCalledTimes(1);
    expect(r.lifecycle.onForegroundExit).not.toHaveBeenCalled();
  });

  it('the contextual-menu mute item takes the SAME path as the gesture', () => {
    const r = make();
    r.fire({ menuItemClickEvent: { itemID: 2 } });
    expect(r.audio.stop).toHaveBeenCalledTimes(1);
  });

  it('opens listening settings from contextual-menu item four', () => {
    const r = make();
    r.fire({ menuItemClickEvent: { itemID: 4 } });
    expect(r.menu.openSettings).toHaveBeenCalledTimes(1);
  });

  it('routes a cached Refresh tap to the phone-owned connection settings, not a local reconnect', () => {
    const r = make();

    r.fire({ menuItemClickEvent: { itemID: 3 } });

    expect(r.menu.openSettings).toHaveBeenCalledTimes(1);
    expect(r.link.connect).not.toHaveBeenCalled();
    expect(r.sent).toEqual([]);
  });

  it('opens unified Planning from contextual-menu item five', () => {
    const r = make();
    r.fire({ menuItemClickEvent: { itemID: 5 } });
    expect(r.menu.openPlanning).toHaveBeenCalledTimes(1);
  });

  it('classifies the delivered gesture without forwarding source or content', () => {
    const events: unknown[] = [];
    const r = make(false, { record: (event) => events.push(event) });

    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });

    expect(events).toEqual([{
      type: 'gesture', gesture: 'long_press', delivery: 'sys',
    }]);
  });
});

describe('EventRouter — production Messages menu composition', () => {
  it('routes physical menu and list events into the bound Mac request, then walks back to Home', async () => {
    let dispatch: (event: EvenHubEvent) => void = () => {};
    const sent: UplinkMessage[] = [];
    const hud = {
      showList: vi.fn(async () => true),
      showDefault: vi.fn(async () => true),
      setStatus: vi.fn(async () => true),
      showProductivity: vi.fn(async () => true),
    } as unknown as HudPresenter;
    const link = {
      send: (message: UplinkMessage) => { sent.push(message); },
    } as unknown as MacLink;
    const menu = new CapabilityMenu(hud, new Settings(), link);
    const client = {
      track: (unsubscribe: () => void) => unsubscribe,
      require: () => ({
        onEvenHubEvent: (handler: (event: EvenHubEvent) => void) => {
          dispatch = handler;
          return () => {};
        },
        shutDownPageContainer: vi.fn(),
      }),
    } as unknown as BridgeClient;
    const audio = {
      isOpen: false,
      ingest: vi.fn(),
      start: vi.fn(),
      stop: vi.fn(),
    } as unknown as AudioStreamer;
    const imu = {
      isPending: vi.fn(() => false),
      ingest: vi.fn(),
      confirmByTap: vi.fn(),
    } as unknown as ImuMonitor;
    new EventRouter(client, link, audio, imu, menu).attach();

    // The wearer picks Messages in the firmware contextual menu. The OS then
    // closes its overlay and delivers a foreground-exit — without replaying
    // it, the router's overlay boundary rightly swallows every later input.
    dispatch({ menuItemClickEvent: {
      itemID: CAPABILITY_MENU_ID_BASE,
    } } as EvenHubEvent);
    dispatch({ sysEvent: {
      eventType: OsEventTypeList.FOREGROUND_EXIT_EVENT,
    } } as EvenHubEvent);
    await vi.waitFor(() => expect(sent).toHaveLength(2));
    // Opening a capability first tells the Mac which surface owns the glass
    // (navigation ownership), then asks for that capability's content.
    expect(sent[0]).toMatchObject({
      kind: 'input',
      event: { containerName: 'capability-lifecycle', selectedName: 'surface-feature' },
    });
    const request = sent[1] as Extract<UplinkMessage, { kind: 'input' }>;
    expect(request.event).toMatchObject({
      containerName: 'capmenu', selectedName: 'Messages', selectedIndex: 0,
    });

    expect(await menu.presentList(
      'MESSAGES',
      ['[now] Evan · Are you coming?', '[2m] Taylor · Call me'],
      request.event.requestId,
      true,
      'tap select · left x2 overview',
    )).toBe(true);
    dispatch({ listEvent: {
      eventType: OsEventTypeList.CLICK_EVENT,
      currentSelectItemIndex: 1,
    } } as EvenHubEvent);
    expect(sent[2]).toMatchObject({
      kind: 'input',
      event: {
        containerName: 'capdata',
        selectedName: 'MESSAGES',
        selectedIndex: 1,
        requestId: request.event.requestId,
      },
    });
    expect(await menu.presentList(
      'MESSAGES · CONVERSATION',
      ['Evan · Are you coming?', 'Say reply saying …'],
      request.event.requestId,
      false,
    )).toBe(true);

    dispatch({ sysEvent: {
      eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
      eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
    } } as EvenHubEvent);
    await vi.waitFor(() => expect(hud.showList).toHaveBeenCalledTimes(4));
    // The list call starts before its restored highlight has finished.
    // A second deliberate Back belongs after the visible picker is ready.
    const selection = sent[2] as Extract<UplinkMessage, { kind: 'input' }>;
    await vi.waitFor(() => expect(sent[3]).toEqual({
      kind: 'input',
      event: { containerName: 'capability-lifecycle', selectedName: 'messages-list', requestId: request.event.requestId, traceId: selection.event.traceId },
    }));
    // That lifecycle message is the return path's last act, but the Back
    // owner's promise settles a few microtasks later, and the router refuses
    // a second Back until it has (one Back at a time). Yield one macrotask so
    // the next press is the deliberate second Back, not a dropped repeat.
    await new Promise<void>((resolve) => setTimeout(resolve, 0));
    dispatch({ sysEvent: {
      eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
      eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
    } } as EvenHubEvent);
    await vi.waitFor(() => expect(hud.showDefault).toHaveBeenCalledTimes(1));
    expect(sent[3]).toEqual({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'messages-list',
        requestId: request.event.requestId,
        traceId: selection.event.traceId,
      },
    });
    // Walking back to Home retires ownership twice, and both halves matter
    // to the Mac (services/capabilities.py): the Messages-scoped retirement
    // clears the bound message selection, and the surface-level one clears
    // the active capability so no later response can paint over Home.
    expect(sent[4]).toEqual({
      kind: 'input',
      event: { containerName: 'capability-lifecycle', selectedName: 'surface-home' },
    });
    expect(sent[5]).toEqual({
      kind: 'input',
      event: {
        containerName: 'capability-lifecycle',
        selectedName: 'messages-home',
        requestId: request.event.requestId,
        traceId: selection.event.traceId,
      },
    });
  });
});


describe('EventRouter prompt ownership', () => {
  function question() {
    const owner = { isActive: vi.fn(() => true), cancel: vi.fn() };
    return { owner, ...make(false, undefined, true, true, true, true, true, true, true, owner) };
  }

  it('Back cancels the question before touching its retained feature or overlay', () => {
    const f = question();
    f.fire({ sysEvent: {
      eventType: OsEventTypeList.DOUBLE_CLICK_EVENT,
      eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L,
    } });
    expect(f.owner.cancel).toHaveBeenCalledOnce();
    expect(f.assistantOverlay.dismissAssistantOverlay).not.toHaveBeenCalled();
    expect(f.navigation.handleCancel).not.toHaveBeenCalled();
    expect(f.terminal.handleCancel).not.toHaveBeenCalled();
    expect(f.menu.toggle).not.toHaveBeenCalled();
    expect(f.sent).toEqual([]);
  });

  it.each([
    click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R),
    { textEvent: { eventType: OsEventTypeList.SCROLL_TOP_EVENT } },
    { textEvent: { eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } },
    { textEvent: {} },
    { listEvent: { currentSelectItemIndex: 1 } },
  ])('consumes ordinary input without operating a hidden feature: %j', (event) => {
    const f = question();
    f.fire(event);
    expect(f.owner.cancel).not.toHaveBeenCalled();
    expect(f.assistantOverlay.dismissAssistantOverlay).not.toHaveBeenCalled();
    expect(f.menu.handleList).not.toHaveBeenCalled();
    expect(f.navigation.handleClick).not.toHaveBeenCalled();
    expect(f.navigation.handleScroll).not.toHaveBeenCalled();
    expect(f.terminal.handleClick).not.toHaveBeenCalled();
    expect(f.sent).toEqual([]);
  });

  it('a tap on the listening box asks the Mac to review the words so far, by the question it names', () => {
    const owner = { isActive: vi.fn(() => true), cancel: vi.fn(), commit: vi.fn(() => 'q-7') };
    const f = { owner, ...make(false, undefined, true, true, true, true, true, true, true, owner) };
    (f.link as unknown as { linkState: string }).linkState = 'connected';
    f.fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_R));
    expect(owner.commit).toHaveBeenCalledOnce();
    expect(owner.cancel).not.toHaveBeenCalled();
    expect(f.sent).toEqual([{ kind: 'input', event: { containerName: 'prompt-commit', selectedName: 'q-7' } }]);
    expect(f.menu.handleList).not.toHaveBeenCalled();
  });

  it('a tap before the question is acknowledged sends nothing and still goes nowhere else', () => {
    const owner = { isActive: vi.fn(() => true), cancel: vi.fn(), commit: vi.fn(() => undefined) };
    const f = { owner, ...make(false, undefined, true, true, true, true, true, true, true, owner) };
    (f.link as unknown as { linkState: string }).linkState = 'connected';
    f.fire({ textEvent: {} });
    expect(owner.commit).toHaveBeenCalledOnce();
    expect(f.sent).toEqual([]);
    expect(f.menu.handleList).not.toHaveBeenCalled();
  });

  it('does not refresh the hidden News page behind a question (nor touch the mic)', () => {
    const f = question();
    f.fire({ textEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    f.fire({ textEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
    expect(f.audio.stop).not.toHaveBeenCalled();
    expect(f.menu.refreshPanel).not.toHaveBeenCalled();
  });

  it('releases the question before a contextual-menu feature action', () => {
    const f = question();
    f.fire({ menuItemClickEvent: { itemID: CAPABILITY_MENU_ID_BASE } });
    expect(f.owner.cancel).toHaveBeenCalledOnce();
    expect(f.owner.cancel.mock.invocationCallOrder[0]).toBeLessThan(
      f.menu.openFromContextualMenu.mock.invocationCallOrder[0]!,
    );
  });

  it('preserves confirmation priority and lifecycle delivery', () => {
    const f = question();
    f.imu.isPending.mockReturnValue(true);
    f.fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_L));
    expect(f.imu.confirmByTap).toHaveBeenCalledOnce();
    expect(f.owner.cancel).not.toHaveBeenCalled();
    f.fire({ sysEvent: { eventType: OsEventTypeList.SYSTEM_EXIT_EVENT } });
    expect(f.lifecycle.onExit).toHaveBeenCalledWith('system');
  });
});

it('keeps motion reports out of the diagnostics ring, and records the taps', () => {
  const recorded: unknown[] = [];
  const { fire } = make(false, { record: (event) => recorded.push(event) });
  for (let i = 0; i < 20; i += 1) {
    fire({ sysEvent: { eventType: OsEventTypeList.IMU_DATA_REPORT, imuData: { x: 0, y: 0, z: 1 } } });
  }
  fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_L));
  expect(recorded).toEqual([{ type: 'gesture', gesture: 'tap', delivery: 'sys' }]);
});

describe('the notification card owns the taps while it is up', () => {
  function withCard(linkState: 'connected' | 'reconnecting' = 'connected') {
    const r = make();
    let up = true;
    const overlay = r.assistantOverlay as unknown as Record<string, unknown>;
    overlay.hasNotificationCard = vi.fn(() => up);
    overlay.tapNotificationCard = vi.fn(() => 'c'.repeat(32));
    overlay.dismissNotificationCard = vi.fn(() => {
      up = false;
      return ['c'.repeat(32), 'd'.repeat(32)];
    });
    overlay.closeNotificationCard = vi.fn(async () => { up = false; return true; });
    (r.link as unknown as { linkState: string }).linkState = linkState;
    return { ...r, overlay };
  }

  it('a tap marks the shown card read on the brain and nothing else runs', () => {
    const r = withCard();
    r.fire(click(EventSourceType.TOUCH_EVENT_FROM_GLASSES_L));
    expect(r.overlay.tapNotificationCard).toHaveBeenCalledTimes(1);
    expect(r.sent).toEqual([{ kind: 'input', event: { containerName: 'notification-dismiss', traceId: 'c'.repeat(32) } }]);
    expect(r.menu.openActiveTab).not.toHaveBeenCalled();
  });

  it('a double tap dismisses the card stack, marks read, and sends notification-dismiss instead of opening the menu', () => {
    const r = withCard();
    r.fire({ sysEvent: { eventType: OsEventTypeList.DOUBLE_CLICK_EVENT, eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_L } });
    expect(r.overlay.dismissNotificationCard).toHaveBeenCalledTimes(1);
    expect(r.menu.toggle).not.toHaveBeenCalled();
    expect(r.sent).toEqual([
      { kind: 'input', event: { containerName: 'notification-dismiss', traceId: 'c'.repeat(32) } },
      { kind: 'input', event: { containerName: 'notification-dismiss', traceId: 'd'.repeat(32) } },
    ]);
  });

  it('queues notification-dismiss traceIds while disconnected and flushes them on reconnect', () => {
    const store = new Map<string, string>();
    const prevStorage = (globalThis as { localStorage?: unknown }).localStorage;
    (globalThis as { localStorage?: unknown }).localStorage = {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => { store.set(k, v); },
      removeItem: (k: string) => { store.delete(k); },
    };
    try {
      const pending = new PendingNotificationDismissals();
      let handler: ((e: EvenHubEvent) => void) | undefined;
      const client = {
        track: vi.fn(),
        require: () => ({ onEvenHubEvent: (cb: (e: EvenHubEvent) => void) => { handler = cb; return () => {}; } }),
      } as unknown as BridgeClient;
      const sent: UplinkMessage[] = [];
      const link = {
        linkState: 'reconnecting',
        wasReplaced: false,
        send: (msg: UplinkMessage) => sent.push(msg),
      } as unknown as MacLink;
      const overlay = {
        hasAssistantOverlay: () => false,
        scrollAssistantOverlay: () => false,
        dismissAssistantOverlay: async () => true,
        hasAssistantConversation: () => false,
        assistantConversationIdentity: () => undefined,
        isAssistantConversationContinuePromptVisible: () => false,
        scrollAssistantConversation: () => false,
        continueAssistantConversation: async () => false,
        requestAssistantConversationExit: async () => 'inactive' as const,
        dismissAssistantConversation: async () => true,
        hasVisibleNotification: () => false,
        dismissVisibleNotification: async () => true,
        hasNotificationCard: () => true,
        tapNotificationCard: () => '1'.repeat(32),
        dismissNotificationCard: () => ['2'.repeat(32), '3'.repeat(32)],
      };
      new EventRouter(
        client,
        link,
        { isOpen: false, lastSource: 0, start: vi.fn(), stop: vi.fn(), ingest: vi.fn() } as unknown as AudioStreamer,
        { isPending: () => false, confirmByTap: vi.fn(), declineByTap: vi.fn(), ingest: vi.fn() } as unknown as ImuMonitor,
        { isOpen: () => false, toggle: vi.fn(async () => {}) } as unknown as CapabilityMenu,
        undefined,
        undefined,
        undefined,
        undefined,
        overlay,
        undefined,
        undefined,
        undefined,
        pending,
      ).attach();

      handler!({ sysEvent: { eventType: OsEventTypeList.CLICK_EVENT, eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R } } as unknown as EvenHubEvent);
      handler!({ sysEvent: { eventType: OsEventTypeList.DOUBLE_CLICK_EVENT, eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R } } as unknown as EvenHubEvent);
      expect(sent).toEqual([]);
      expect(pending.list()).toEqual(['1'.repeat(32), '2'.repeat(32), '3'.repeat(32)]);

      // Reload from localStorage and flush on reconnect right after announce!
      const reloaded = new PendingNotificationDismissals();
      (link as unknown as { linkState: string }).linkState = 'connected';
      expect(reloaded.flush((traceId) => link.send({ kind: 'input', event: { containerName: 'notification-dismiss', traceId } }))).toBe(3);
      expect(sent).toEqual([
        { kind: 'input', event: { containerName: 'notification-dismiss', traceId: '1'.repeat(32) } },
        { kind: 'input', event: { containerName: 'notification-dismiss', traceId: '2'.repeat(32) } },
        { kind: 'input', event: { containerName: 'notification-dismiss', traceId: '3'.repeat(32) } },
      ]);
      expect(reloaded.list()).toEqual([]);
    } finally {
      if (prevStorage === undefined) delete (globalThis as { localStorage?: unknown }).localStorage;
      else (globalThis as { localStorage?: unknown }).localStorage = prevStorage;
    }
  });
});

describe('EventRouter — a long press held on an open QuickNote talks into it (FEAT-002)', () => {
  function liveNote() {
    const r = make(true);
    const holds: Array<'start' | 'end' | 'cancel'> = [];
    const undos: number[] = [];
    Object.assign(r.menu, {
      isQuickNotesLive: vi.fn(() => true),
      sendQuickNotesHold: vi.fn((phase: 'start' | 'end' | 'cancel') => { holds.push(phase); }),
      sendQuickNotesUndo: vi.fn(() => { undos.push(1); return true; }),
    });
    return { ...r, holds, undos };
  }

  it('starts on the press and ends on the release; the mic is never toggled', () => {
    const r = liveNote();
    r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    expect(r.holds).toEqual(['start']);
    r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
    expect(r.holds).toEqual(['start', 'end']);
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.audio.start).not.toHaveBeenCalled();
  });

  it('works through the text-capture envelope too', () => {
    const r = liveNote();
    r.fire({ textEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    r.fire({ textEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
    expect(r.holds).toEqual(['start', 'end']);
    expect(r.sent).toEqual([]);
  });

  it('cancels the hold when the press opened the glasses menu (tap, then long press)', () => {
    const r = liveNote();
    r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    r.fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_ENTER_EVENT } });
    // Not talking: the Mac keeps none of that hold's audio.
    expect(r.holds).toEqual(['start', 'cancel']);
    expect(r.lifecycle.onContextualMenu).toHaveBeenCalledWith(true);
    // The overlay's own release is not a second end.
    r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
    expect(r.holds).toEqual(['start', 'cancel']);
  });

  it('notifies onQuickNotesHold on start, release, and menu cancel without touching onOverviewHold', () => {
    const r = liveNote();
    const noteHoldPhases: string[] = [];
    const overviewPhases: string[] = [];
    r.router.onQuickNotesHold = (phase) => { noteHoldPhases.push(phase); };
    r.router.onOverviewHold = (phase) => { overviewPhases.push(phase); return true; };

    r.fire({ textEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    r.fire({ textEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
    expect(noteHoldPhases).toEqual(['start', 'end']);
    expect(overviewPhases).toEqual([]);

    r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    r.fire({ sysEvent: { eventType: OsEventTypeList.FOREGROUND_ENTER_EVENT } });
    expect(noteHoldPhases).toEqual(['start', 'end', 'start', 'cancel']);
    expect(overviewPhases).toEqual([]);
  });

  it("the glasses menu's Undo last input reaches the open note (Even's QuickNote menu)", () => {
    const r = liveNote();
    r.fire({ menuItemClickEvent: { itemID: QUICKNOTES_UNDO_MENU_ID } });
    expect(r.undos).toEqual([1]);
    expect(r.audio.stop).not.toHaveBeenCalled();
  });

  it("the glasses menu's AI cues and Prep notes reach the open note (Even's Conversate)", () => {
    const r = liveNote();
    const picked: string[] = [];
    Object.assign(r.menu, { sendQuickNotesMenu: vi.fn((item: string) => { picked.push(item); return true; }) });
    r.fire({ menuItemClickEvent: { itemID: QUICKNOTES_CUES_MENU_ID } });
    r.fire({ menuItemClickEvent: { itemID: QUICKNOTES_PREP_MENU_ID } });
    expect(picked).toEqual(['cues', 'prep']);
    expect(r.undos).toEqual([]);
  });

  it("the glasses menu's Add to note and Create reminders reach a saved QuickNote reader", () => {
    const r = make();
    const picked: string[] = [];
    Object.assign(r.menu, { sendQuickNotesSavedMenu: vi.fn((item: string) => { picked.push(item); return true; }) });
    r.fire({ menuItemClickEvent: { itemID: QUICKNOTES_ADD_MENU_ID } });
    r.fire({ menuItemClickEvent: { itemID: QUICKNOTES_REMINDERS_MENU_ID } });
    expect(picked).toEqual(['add', 'reminders']);
  });

  it("the glasses menu's Stop navigation cancels an active navigation session", () => {
    const r = make(false, undefined, true);
    r.fire({ menuItemClickEvent: { itemID: NAVIGATION_STOP_MENU_ID } });
    expect(r.navigation.handleCancel).toHaveBeenCalledTimes(1);
    expect(r.menu.openFromContextualMenu).not.toHaveBeenCalled();
  });

  it('elsewhere a long press does nothing: no hold, and no mic toggle (2026-10-12)', () => {
    const r = make();
    const hold = vi.fn();
    Object.assign(r.menu, { isQuickNotesLive: vi.fn(() => false), sendQuickNotesHold: hold });
    r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_EVENT } });
    r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT } });
    expect(hold).not.toHaveBeenCalled();
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.audio.start).not.toHaveBeenCalled();
  });
});


describe('EventRouter — the contextual-menu flag always comes down (2026-10-14)', () => {
  /**
   * The router believes the OS contextual menu is open from its
   * foreground-enter (after a long press) or a menu click until its
   * foreground-exit, and drops every gesture meanwhile. Before this, nothing
   * else lowered the flag: a missing exit — or a menu click delivered after
   * it — left the glasses ignoring every tap and 2x tap while the mic kept
   * streaming, until JOAT was reopened (brain.log 2026-10-14 07:37 and 08:15).
   */
  const LONG_PRESS = OsEventTypeList.LONG_PRESS_EVENT;
  const ENTER = { sysEvent: { eventType: OsEventTypeList.FOREGROUND_ENTER_EVENT } };
  const EXIT = { sysEvent: { eventType: OsEventTypeList.FOREGROUND_EXIT_EVENT } };
  const TAP = { sysEvent: { eventSource: EventSourceType.TOUCH_EVENT_FROM_GLASSES_R } };

  afterEach(() => { vi.useRealTimers(); });

  it('a menu click delivered after its exit no longer locks out every later tap', () => {
    const r = make();
    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });
    r.fire(ENTER);
    r.fire(EXIT);
    r.fire({ menuItemClickEvent: { itemID: 3 } }); // late: raises the flag again
    r.fire(TAP);
    expect(r.lifecycle.onContextualMenu).toHaveBeenLastCalledWith(false);
    expect(r.sent.length + r.menu.toggle.mock.calls.length
      + (r.menu.openSettings as ReturnType<typeof vi.fn>).mock.calls.length).toBeGreaterThan(0);
  });

  it('a real swipe or tap after a lost exit is handled, not dropped', () => {
    const r = make();
    r.fire({ menuItemClickEvent: { itemID: 3 } }); // flag up, no exit will come
    const before = r.sent.length;
    r.fire({ textEvent: { containerName: 'main', eventType: OsEventTypeList.SCROLL_BOTTOM_EVENT } });
    expect(r.lifecycle.onContextualMenu).toHaveBeenLastCalledWith(false);
    expect(r.sent.length).toBeGreaterThan(before);
  });

  it('the long press that opened the menu does not itself lower the flag', () => {
    const r = make();
    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } });
    r.fire(ENTER);
    r.fire({ sysEvent: { eventType: OsEventTypeList.LONG_PRESS_RELEASE_EVENT, eventSource: 1 } });
    expect(r.lifecycle.onContextualMenu).toHaveBeenCalledTimes(1);
    expect(r.lifecycle.onContextualMenu).toHaveBeenCalledWith(true);
  });

  it('a flag left up with no gesture expires after CONTEXT_MENU_MAX_MS', () => {
    vi.useFakeTimers();
    const r = make();
    r.fire({ menuItemClickEvent: { itemID: 3 } });
    vi.advanceTimersByTime(CONTEXT_MENU_MAX_MS + 1);
    r.fire({ audioEvent: { audioPcm: new Uint8Array(4), source: 'glasses' } });
    expect(r.lifecycle.onContextualMenu).toHaveBeenLastCalledWith(false);
  });

  it('a stale long press does not turn a real return to JOAT into the menu', () => {
    vi.useFakeTimers();
    const r = make();
    r.fire({ sysEvent: { eventType: LONG_PRESS, eventSource: 1 } }); // release lost
    vi.advanceTimersByTime(MENU_LONG_PRESS_WINDOW_MS + 1);
    r.fire(ENTER);
    expect(r.lifecycle.onForegroundEnter).toHaveBeenCalledTimes(1);
    expect(r.lifecycle.onContextualMenu).not.toHaveBeenCalled();
  });

  it('routes tap-and-hold Agent Terminal quick-switch and + New session menu IDs (26-29) to menu.sendTerminalMenuAction without muting or cancelling', () => {
    const r = make(false, undefined, false, true);
    r.fire({ menuItemClickEvent: { itemID: TERMINAL_SWITCH_CLAUDE_MENU_ID } });
    expect(r.menu.sendTerminalMenuAction).toHaveBeenLastCalledWith('switch-claude');
    r.fire({ menuItemClickEvent: { itemID: TERMINAL_SWITCH_CODEX_MENU_ID } });
    expect(r.menu.sendTerminalMenuAction).toHaveBeenLastCalledWith('switch-codex');
    r.fire({ menuItemClickEvent: { itemID: TERMINAL_SWITCH_ANTIGRAVITY_MENU_ID } });
    expect(r.menu.sendTerminalMenuAction).toHaveBeenLastCalledWith('switch-antigravity');
    r.fire({ menuItemClickEvent: { itemID: TERMINAL_NEW_SESSION_MENU_ID } });
    expect(r.menu.sendTerminalMenuAction).toHaveBeenLastCalledWith('new-session');
    expect(r.audio.stop).not.toHaveBeenCalled();
    expect(r.terminal.handleLongPress).not.toHaveBeenCalled();
  });
});
