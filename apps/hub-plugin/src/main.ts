import { AudioInputSource } from '@evenrealities/even_hub_sdk';
import { BRIDGE_CALL_TIMEOUT_MS, BridgeClient, settleWithin } from './BridgeClient';
import { HudPageBuilder } from './HudPageBuilder';
import { HudPresenter, NOTIFICATIONS_READ_STORAGE_KEY } from './HudPresenter';
import { MinimalHudPresenter } from './MinimalHudPresenter';
import { phoneTimeZone } from './PhoneTimeZone';
import { HudCanvasRenderer, usesActionPillLayout } from './HudCanvasRenderer';
import {
  encodeGray8TilePng,
  HudVisualSurface,
  PAINT_COALESCE_MS,
} from './HudVisualSurface';
import {
  activateVisualHudPage,
  initializeHudPage,
  restoreCompatibleHudPage,
  restoreMinimalHudPage,
  selectHudFirstLight,
} from './HudPageBootstrap';
import { Chrome } from './Chrome';
import {
  PAIRING_TOKENS_KEY,
  PREFERRED_BRAIN_KEY,
  TOKEN_KEY,
  decodePairingTokens,
  encodePairingTokens,
  handlePairingOffer,
  loadPairingTokens,
  loadToken,
  mergePairingTokens,
  migrateLegacyToken,
} from './Pairing';
import { onBackgroundRestore, setBackgroundState } from './BackgroundState';
import { LocationSessionManager } from './LocationSessionManager';
import { MacLink } from './MacLink';
import { AudioStreamer } from './AudioStreamer';
import { QuickNotesMicController, resolveQuickNotesAudioSource } from './QuickNotesMicPolicy';
import { PromptedInputController } from './PromptedInputController';
import { ImuMonitor, imuReportPaceFromMs } from './ImuMonitor';
import { EventRouter, type LifecycleHandler } from './EventRouter';
import {
  DeviceMonitor,
  isUnpopulatedSdkDefaultStatus,
  shouldSkipBootAutoMic,
} from './DeviceMonitor';
import { Settings } from './Settings';
import { PhoneControlPanel, formatTroubleshootingMicLabels } from './PhoneControlPanel';
import {
  PENDING_NOTIFICATION_DISMISS_STORAGE_KEY,
  PendingNotificationDismissals,
} from './NotificationCard';
import { Places, placesToWire } from './Places';
import { CapabilityMenu, usesFirmwareList } from './CapabilityMenu';
import {
  CAPABILITIES,
  ContainerId,
  HANDOFF_CAPABILITIES,
  VOICE_REQUEST_PREFIX,
  type AgentTerminalHudModel,
  type CapabilityName,
  type DownlinkMessage,
  type ProductivityHudModel,
} from './types';
import {
  ASSISTANT_OVERLAY_VISUAL_TEXT,
  BrowserHudPreview,
  VISUAL_CONFIRMATION_PROMPT,
  terminalVisualFixture,
  isTerminalVisualState,
  isPanelVisualState,
  isProductivityVisualState,
  panelArticleFixture,
  panelVisualPushes,
  panelVisualTab,
  runVisualConfirmationFixture,
  visualListFixture,
  type PanelVisualState,
  type ProductivityVisualState,
  type TerminalVisualState,
} from './VisualFixtures';
import { MacG2DiagnosticTrace, type G2TraceEvent } from './G2DiagnosticTrace';
import { readerRows } from './EvenFont';
import {
  isNavigationVisualState,
  navigationVisualFixture,
  type NavigationMapPanelModel,
  type NavigationVisualState,
} from './NavigationHud';
import { NavigationController } from './NavigationController';
import { TerminalController } from './TerminalController';
import { BrainHandoff, HANDOFF_LAST_MAC_KEY } from './BrainHandoff';
import { reminderDueAckFor } from './ReminderDueReceipt';
import { productivityViewAckFor } from './ProductivityViewReceipt';
import {
  buildConfirmationRetry,
  confirmationDecisionWindowMs,
  deliverAfterConfirmationDismissal,
  handleConfirmCancel,
  onDemandHoldUplinkAction,
} from './ConfirmationCommit';
import {
  replaySyntheticAudioFixture,
  syntheticAudioFixtureUrl,
} from './SyntheticAudioFixture';

/**
 * Comma-separated candidate brain URLs — every host must be an exact-match
 * domain in app.json or the Hub blocks it silently. MacLink rotates through
 * them, so the brain can run on ANY whitelisted Mac without a plugin rebuild.
 */
const MAC_WS_URLS = ((): readonly string[] => {
  const parsed = (import.meta.env.VITE_MAC_WS_URL ?? '')
    .split(',')
    .map((u) => u.trim())
    .filter((u) => u.length > 0);
  // Fall back AFTER filtering: an empty or whitespace-only env var survives
  // `??` and would otherwise leave zero candidates and abort boot.
  //
  // The fallback must itself be whitelisted in the checked-in app.json, which
  // allows only the loopback gateway the simulator uses. A packaged release
  // always sets VITE_MAC_WS_URL to the builder's own Macs (scripts/pack.sh),
  // so no one's personal host is ever baked into the shared source.
  return parsed.length > 0
    ? parsed
    : ['ws://127.0.0.1:8787/glasses'];
})();

/** Accept a remembered candidate only when it remains in this package's
 * manifest-allowlisted candidate set. Durable storage must never become an
 * alternate URL configuration channel. */
function rememberedBrain(raw: string | null | undefined): string | null {
  return raw !== null && raw !== undefined && MAC_WS_URLS.includes(raw) ? raw : null;
}

function loadRememberedBrain(): string | null {
  try {
    return rememberedBrain(localStorage.getItem(PREFERRED_BRAIN_KEY));
  } catch {
    return null;
  }
}

type VisualState =
  | 'overview'
  | 'live-concurrency'
  | 'confirmation'
  | 'assistant-conversation'
  | 'message-reply-question'
  | 'message-reply-confirm'
  | 'assistant-overlay'
  | 'nav-receipt'
  | 'notification-card'
  | ProductivityVisualState
  | ProductivityLifecycleVisualState
  | TerminalVisualState
  | PanelVisualState
  | NavigationVisualState;

/** Development-only lenses gate for the native Calendar/Reminders screens.
 * Each state uses the same presenter and canvas renderer as a downlink from
 * the Mac bridge; it exists so the official simulator can prove pixels before
 * a package is put on the glasses. */
const PRODUCTIVITY_LIFECYCLE_VISUAL_STATES = [
  'calendar-review',
  'calendar-verifying',
  'calendar-saved',
  'calendar-failed',
  'calendar-check',
  'calendar-cancelled',
  'calendar-not-saved',
  'reminders-review',
  'reminders-verifying',
  'reminders-saved',
  'reminders-failed',
  'reminders-check',
  'reminders-cancelled',
  'reminders-not-saved',
  'reminders-completed',
  'reminders-due',
] as const;

type ProductivityLifecycleVisualState =
  (typeof PRODUCTIVITY_LIFECYCLE_VISUAL_STATES)[number];

function isProductivityLifecycleVisualState(
  value: string | null,
): value is ProductivityLifecycleVisualState {
  return PRODUCTIVITY_LIFECYCLE_VISUAL_STATES.some((state) => state === value);
}

const VISUAL_STATE = ((): VisualState | undefined => {
  if (!import.meta.env.DEV) return undefined;
  const requested = new URLSearchParams(window.location.search).get('joatVisual');
  return requested === 'overview'
    || requested === 'live-concurrency'
    || requested === 'confirmation' || requested === 'assistant-overlay'
    || requested === 'assistant-conversation'
    || requested === 'message-reply-question' || requested === 'message-reply-confirm'
    || requested === 'nav-receipt'
    || requested === 'notification-card'
    || isProductivityVisualState(requested)
    || isProductivityLifecycleVisualState(requested)
    || isTerminalVisualState(requested)
    || isPanelVisualState(requested)
    || (requested !== null && isNavigationVisualState(requested))
    ? requested
    : undefined;
})();

const BROWSER_VISUAL_PREVIEW = import.meta.env.DEV
  && new URLSearchParams(window.location.search).get('joatPreview') === 'browser';

/** Development-only acceptance hook. Unlike `joatVisual`, this keeps the
 * normal authenticated Mac link alive and merely opens the same sidebar a
 * left-temple double press would open. It lets the official simulator prove
 * a live capability request even though it hardcodes right-temple input. */
const LIVE_MENU_ACCEPTANCE = ((): CapabilityName | undefined => {
  if (!import.meta.env.DEV) return undefined;
  const requested = new URLSearchParams(window.location.search).get('joatTestOpenMenu');
  // `1` keeps the historical second row (Reminders, once Planning); a
  // capability name opens that row, so an acceptance run can start on
  // Messages without a sidebar.
  if (requested === '1') return 'Reminders';
  return CAPABILITIES.find((name) => name === requested);
})();

/** DEV acceptance only: `?joatTestPromptMic=1` answers a question's
 * microphone as ready without opening one, so the official simulator (which
 * has no audio device) can show the question page long enough to be
 * photographed. The question still arrives, is acknowledged and is cancelled
 * over the real wire; only the capture it would arm is skipped. */
const LIVE_PROMPT_WITHOUT_MIC = import.meta.env.DEV
  && new URLSearchParams(window.location.search).get('joatTestPromptMic') === '1';

/** Webview status panel (index.html). Absent ids are a no-op by design. */
function setPanel(id: string, text: string): void {
  const el = document.getElementById(id);
  if (el) el.textContent = text;
}

async function boot(): Promise<void> {
  if (VISUAL_STATE && BROWSER_VISUAL_PREVIEW) {
    const renderer = new HudCanvasRenderer();
    const preview = new BrowserHudPreview(renderer);
    // The preview has no Even host. The presenter still rebuilds a page
    // whenever the glass would switch between the four tiles and a firmware
    // list (NEWS, SEARCH), so those calls must land somewhere that answers:
    // a host that accepts every rebuild and text write and draws nothing.
    // The frames the preview shows are the pixel pages only — a firmware
    // list page is the host's own font and cannot be previewed here.
    const previewClient = {
      require: () => ({
        rebuildPageContainer: async () => true,
        textContainerUpgrade: async () => true,
      }),
    } as unknown as BridgeClient;
    const hud = new HudPresenter(previewClient, new HudPageBuilder(), preview);
    const previewLink = new MacLink({
      urls: MAC_WS_URLS,
      tokens: migrateLegacyToken(loadPairingTokens(), loadToken(), MAC_WS_URLS[0]),
      preferredUrl: loadRememberedBrain(),
    });
    const menu = new CapabilityMenu(
      hud,
      new Settings(),
      previewLink,
    );
    const navigation = new NavigationController(hud, previewLink);
    await renderVisualState(hud, menu, undefined, VISUAL_STATE, navigation);
    return;
  }
  const client = new BridgeClient();
  const layouts = new HudPageBuilder();
  // Bridge FIRST: host storage mirrors the origin-scoped WebView storage, so
  // dev and packed builds can use the same approved Mac brains. Credentials
  // are a per-origin map: a pairing secret from Mac A must never be sent to
  // Mac B merely because both appear in this package's allowlist.
  await client.init();
  let tokens = loadPairingTokens();
  let preferredUrl = loadRememberedBrain();
  let hostedReadNotificationsRaw: string | undefined;
  let hostedPendingDismissRaw: string | undefined;
  try {
    const [
      hostedTokensRaw,
      hostedPreferredRaw,
      hostedLegacy,
      readNotifsRaw,
      pendingDismissRaw,
    ] = await Promise.all([
      client.storage.get(PAIRING_TOKENS_KEY),
      client.storage.get(PREFERRED_BRAIN_KEY),
      client.storage.get(TOKEN_KEY),
      client.storage.get(NOTIFICATIONS_READ_STORAGE_KEY),
      client.storage.get(PENDING_NOTIFICATION_DISMISS_STORAGE_KEY),
    ]);
    // The Even host is the common persistence layer between an installed
    // package and its development webview, so let its valid per-origin map
    // win over a stale local mirror. No URL is accepted from storage.
    tokens = mergePairingTokens(decodePairingTokens(hostedTokensRaw), tokens);
    tokens = migrateLegacyToken(tokens, hostedLegacy, MAC_WS_URLS[0]);
    preferredUrl = preferredUrl ?? rememberedBrain(hostedPreferredRaw);
    hostedReadNotificationsRaw = readNotifsRaw;
    hostedPendingDismissRaw = pendingDismissRaw;
  } catch {
    // Older host: WebView storage remains the fallback.
  }
  tokens = migrateLegacyToken(tokens, loadToken(), MAC_WS_URLS[0]);
  const link = new MacLink({ urls: MAC_WS_URLS, tokens, preferredUrl });
  // Disabled by default. Only the local Mac shell can enable this support
  // capture, and the gateway independently redacts every event it accepts.
  const g2Diagnostics = new MacG2DiagnosticTrace(link);
  // This tiny in-memory receipt is collected before the Mac can opt in, but
  // never leaves the plugin until the explicit support-capture control frame
  // arrives. It has no screen, location, device, or wearer data.
  const firstLightReceipt: G2TraceEvent[] = [];
  let firstLightReceiptDelivered = false;
  // The Even host exposes one unkeyed iPhone-location stream. Keep one owner
  // that switches between ambient context, an explicit diagnostic probe, and
  // an active high-accuracy route instead of racing independent start/stop
  // callers.
  const location = new LocationSessionManager(client, link, g2Diagnostics);
  let navigationRef: NavigationController | undefined;
  let hudRef: HudPresenter | undefined;
  let audioRef: AudioStreamer | undefined;
  let imuRef: ImuMonitor | undefined;

  /** The host's copy of the pairing map, and the retired single token cleared. */
  const mirrorPairingTokens = (encoded: string): void => {
    void client.storage.set(PAIRING_TOKENS_KEY, encoded);
    void client.storage.set(TOKEN_KEY, '');
  };

  const persistPairingTokens = (next: Readonly<Record<string, string>>): void => {
    const encoded = encodePairingTokens(next);
    try {
      localStorage.setItem(PAIRING_TOKENS_KEY, encoded);
      localStorage.removeItem(TOKEN_KEY);
    } catch {
      // Storage unavailable — MacLink's in-memory map still remains correct.
    }
    mirrorPairingTokens(encoded);
  };

  // A token the Mac no longer honours must not outlive the session, but only
  // delete the one candidate that rejected it. The other home Macs retain
  // their independently approved credentials.
  link.onStaleToken((_origin, next) => {
    persistPairingTokens(next);
  });

  setPanel('p-url', link.activeUrl);
  // A reconnected socket is a fresh session on the Mac's side — without a new
  // hello the brain never learns who connected and never greets. announce() is
  // set once device info exists; the guard covers the first pre-boot 'connected'.
  let announce: (() => void) | undefined;
  // Declared early: the link/mic callbacks below are registered before the
  // page exists, and must not paint into a page that is not there yet.
  let chromeRef: Chrome | undefined;
  let terminalRef: TerminalController | undefined;
  let promptedInputRef: PromptedInputController | undefined;
  let menuRef: CapabilityMenu | undefined;
  let activeCapabilityPromptId: string | undefined;
  const quickNotesMic = new QuickNotesMicController();
  // The open reply draft's "say it again", while its consent is up.
  let confirmationRetry: { actionId: string; run: () => boolean } | undefined;
  const cancelledConfirmations = new Set<string>();
  let displayYielded = false;
  let exiting = false;
  let phonePanel: PhoneControlPanel | undefined;
  // Opt-in BrainHandoff helper if a brain explicitly emits `brain.handoff`.
  let handoffRef: BrainHandoff | undefined;
  let handoffDepartingGeneration = -1;
  const pendingNotificationDismissals = new PendingNotificationDismissals();
  pendingNotificationDismissals.hydrate(hostedPendingDismissRaw);
  let pendingDismissHostTimer: ReturnType<typeof setTimeout> | undefined;
  let latestPendingDismissEncoded: string | undefined;
  pendingNotificationDismissals.onPersist = (encoded) => {
    latestPendingDismissEncoded = encoded;
    if (pendingDismissHostTimer !== undefined) clearTimeout(pendingDismissHostTimer);
    pendingDismissHostTimer = setTimeout(() => {
      pendingDismissHostTimer = undefined;
      if (latestPendingDismissEncoded !== undefined) {
        void client.storage.set(PENDING_NOTIFICATION_DISMISS_STORAGE_KEY, latestPendingDismissEncoded);
      }
    }, 300);
  };
  const reconciledReadNotifications = new Set<string>();
  const deliverNotificationDismiss = (traceId: string): void => {
    if (!/^[a-f0-9]{32}$/i.test(traceId)) return;
    if (link.linkState === 'connected') {
      link.send({ kind: 'input', event: { containerName: 'notification-dismiss', traceId } });
    } else {
      pendingNotificationDismissals.enqueue(traceId);
    }
  };
  link.onState((state) => {
    if (import.meta.env.DEV) console.info('[blank-trace]', Date.now(), 'link', state);
    setPanel('p-link', link.wasReplaced ? 'Another JOAT display connected. Use Reconnect to take over.' : state);
    phonePanel?.updateLink(state);
    if (link.wasReplaced) {
      displayYielded = true;
      chromeRef?.stop();
      client.suspendDisplay();
      hudRef?.suspendDisplay();
    } else if (state === 'connected' && displayYielded) {
      displayYielded = false;
      client.resumeDisplay();
      hudRef?.resumeDisplay();
      chromeRef?.start();
    }
    chromeRef?.setLink(state);
    setPanel('p-url', link.activeUrl); // failover rotation, made visible
    handoffRef?.linkState(state);
    if (state === 'connected') {
      handoffDepartingGeneration = -1;
      const active = link.activeUrl;
      // A Mac holding a handed-off page is not the brain to come back to.
      if (handoffRef?.active !== true) {
        try {
          localStorage.setItem(PREFERRED_BRAIN_KEY, active);
        } catch {
          // The active authenticated session remains usable without storage.
        }
        void client.storage.set(PREFERRED_BRAIN_KEY, active);
      }
      announce?.();
      if (announce) {
        pendingNotificationDismissals.flush((traceId) => {
          link.send({ kind: 'input', event: { containerName: 'notification-dismiss', traceId } });
        });
      }
    }
    else {
      reconciledReadNotifications.clear();
      activeCapabilityPromptId = undefined;
      quickNotesMic.reset();
      promptedInputRef?.cancel('connection', false);
      confirmationRetry = undefined;
      cancelledConfirmations.clear();
      menuRef?.retireTerminalOpening(false);
      menuRef?.retireTerminalSurface();
      menuRef?.retireMessageUI(false);
      // A disconnected or replacement brain no longer authorizes either
      // opt-in diagnostic path. A fresh authenticated session will send its
      // complete true/false state again.
      g2Diagnostics.setEnabled(false);
      firstLightReceiptDelivered = false;
      void audioRef?.stop();
      void imuRef?.stop();
      void location.revokeRemoteControl();
      // A control gesture must never cross a MacLink generation boundary.
      terminalRef?.clear();
      void navigationRef?.stopAll().then((hadView) => {
        if (
          hadView
          && link.linkState !== 'connected'
          && !navigationRef?.isActive()
          && !handoffRef?.active
        ) void hudRef?.showDefault();
      });
    }
  });

  // Create the product's four-tile G2 page first. If the native host rejects
  // it, initializeHudPage has already rebuilt the durable text fallback.
  const hudBoot = await initializeHudPage(client, layouts);
  const activeLayouts = layouts.withContextualMenu(hudBoot.contextualMenu);
  const fallbackSurface = hudBoot.surface === 'visual' ? 'text' : hudBoot.surface;
  if (hudBoot.surface !== 'visual' && !hudBoot.contextualMenu) {
    console.warn(
      '[joat] HUD compatibility mode: text, contextual menu off',
    );
  }

  // The modern four-tile HUD is the product surface. Its container rebuild and
  // first complete frame must both acknowledge before selection; otherwise
  // restore the durable text compatibility page instead of black-screening.
  const firstLight = await selectHudFirstLight({
    activateSurface: () => hudBoot.surface === 'visual'
      ? Promise.resolve('visual' as const)
      : activateVisualHudPage(
        client,
        activeLayouts,
        fallbackSurface,
        (accepted) => firstLightReceipt.push({
          type: 'hud_surface',
          stage: 'visual_rebuild',
          surface: 'visual',
          outcome: accepted ? 'success' : 'failed',
        }),
      ),
    restoreFallback: () => restoreCompatibleHudPage(
      client,
      activeLayouts,
      fallbackSurface,
    ),
    restoreMinimal: () => restoreMinimalHudPage(client, activeLayouts),
    createVisual: () => new HudPresenter(
      client,
      activeLayouts,
      new HudVisualSurface(
        client,
        new HudCanvasRenderer(),
        g2Diagnostics,
        encodeGray8TilePng,
        {
          // A voice turn's chrome arrives as a burst of Mac messages; one
          // window renders them as one frame instead of shipping a tile twice.
          coalesceMs: PAINT_COALESCE_MS,
          // Tile calls are paced past the host's 100 ms hold window, so a
          // frame's last tile is never left waiting for the next frame.
          tileGapMs: 0,
        },
      ),
      g2Diagnostics,
    ),
    createText: () => new HudPresenter(client, activeLayouts, undefined, g2Diagnostics),
    createMinimal: () => new MinimalHudPresenter(client, activeLayouts),
    onVisualFirstFrame: (painted) => firstLightReceipt.push({
      type: 'hud_surface',
      stage: 'first_frame',
      surface: 'visual',
      outcome: painted ? 'success' : 'failed',
    }),
  });
  firstLightReceipt.push({
    type: 'hud_surface',
    stage: 'selected',
    surface: firstLight.surface,
    outcome: 'success',
  });
  const hud = firstLight.hud;
  hudRef = hud;
  let readNotifsHostTimer: ReturnType<typeof setTimeout> | undefined;
  let latestReadNotifsEncoded: string | undefined;
  if (hud instanceof HudPresenter) {
    hud.hydrateReadNotifications(hostedReadNotificationsRaw);
    hud.onNotificationRead = (traceId) => deliverNotificationDismiss(traceId);
    hud.onPersistReadNotifications = (encoded) => {
      latestReadNotifsEncoded = encoded;
      if (readNotifsHostTimer !== undefined) clearTimeout(readNotifsHostTimer);
      readNotifsHostTimer = setTimeout(() => {
        readNotifsHostTimer = undefined;
        if (latestReadNotifsEncoded !== undefined) {
          void client.storage.set(NOTIFICATIONS_READ_STORAGE_KEY, latestReadNotifsEncoded);
        }
      }, 400);
    };
  }
  if (firstLight.surface === 'text') {
    console.warn('[joat] visual HUD unavailable; using text compatibility surface');
  } else if (firstLight.surface === 'minimal') {
    console.warn('[joat] rich HUD layouts unavailable; using live minimal recovery surface');
  }
  const audio = new AudioStreamer(client, link);
  const promptAudio: Pick<AudioStreamer, 'openPromptMicrophone' | 'activatePromptEpoch' | 'clearPromptEpoch'> = LIVE_PROMPT_WITHOUT_MIC
    ? {
      openPromptMicrophone: () => ({ ready: Promise.resolve(true), release: () => undefined }),
      activatePromptEpoch: (_epoch, acknowledge) => acknowledge(),
      clearPromptEpoch: () => undefined,
    }
    : audio;
  const promptedInput = new PromptedInputController({
    presenter: hud, audio: promptAudio, link,
    isOwnerCurrent: (message) => menuRef?.isMessagePromptCurrent(message) ?? false,
    onCancel: (message, reason) => {
      if (reason === 'back' && message.ownerKind === 'messages') {
        menuRef?.cancelMessageAction(message.ownerId);
      }
      if (message.ownerKind === 'capability') {
        if (activeCapabilityPromptId === message.promptId) activeCapabilityPromptId = undefined;
        menuRef?.noteCapabilityPromptCancelled();
      }
    },
    onStage: (owner, stage) => g2Diagnostics.record({ type: 'prompt_stage', owner, stage }),
  });
  promptedInputRef = promptedInput;
  audio.onPromptInvalidated = (promptId) => promptedInput.audioInvalidated(promptId);
  const imu = new ImuMonitor(client, link);
  audioRef = audio;
  imuRef = imu;
  const settings = new Settings();
  settings.load();
  setPanel('p-policy', settings.resumePolicy);
  let devicesRef: DeviceMonitor | undefined;
  let onDemandReleaseTimer: ReturnType<typeof setTimeout> | undefined;
  let ringTouchCount = 0;
  const syncMicPanels = (unavailable = false): void => {
    const labels = formatTroubleshootingMicLabels({
      open: audio.isOpen,
      source: audio.lastSource === AudioInputSource.Phone ? 'phone' : 'glasses',
      micMode: settings.micMode,
      unavailable,
    });
    setPanel('p-status', labels.pluginStatus);
    setPanel('p-mic', labels.micStatus);
  };
  const clearOnDemandTimer = (): void => {
    if (onDemandReleaseTimer !== undefined) {
      clearTimeout(onDemandReleaseTimer);
      onDemandReleaseTimer = undefined;
    }
  };
  const openQuickNotesMic = async (
    preferredSource?: 'glasses' | 'phone',
    signal?: AbortSignal,
  ): Promise<boolean> => {
    clearOnDemandTimer();
    if (exiting || displayYielded || signal?.aborted) return false;
    const effectivePref = preferredSource ?? quickNotesMic.preferredSource;
    const targetSource = resolveQuickNotesAudioSource(
      settings.micMode,
      preferredSource,
      quickNotesMic.preferredSource,
      audio.isOpen ? audio.lastSource : undefined,
    );
    if (audio.isOpen && audio.lastSource !== targetSource) {
      await audio.stop();
      if (exiting || displayYielded || signal?.aborted) return false;
    }
    let ok = await audio.start(targetSource, signal);
    if (!ok && !signal?.aborted && !exiting && !displayYielded
      && effectivePref !== 'phone'
      && targetSource === AudioInputSource.Glasses
      && !audio.isOpen) {
      ok = await audio.start(AudioInputSource.Phone, signal);
    }
    syncMicPanels(!ok && settings.micMode !== 'on_demand');
    return ok;
  };
  const applyLiveMicMode = (mode: Settings['micMode']): void => {
    clearOnDemandTimer();
    if (exiting || displayYielded) return;
    if (mode === 'on_demand') {
      void audio.stop().then(() => {
        syncMicPanels(false);
        if (!exiting) void hud.setStatus('JOAT · hold to talk');
      });
      return;
    }
    if (devicesRef?.isInCaseOrCharging() === true) {
      syncMicPanels(false);
      return;
    }
    const targetSource = mode === 'phone' ? AudioInputSource.Phone : AudioInputSource.Glasses;
    const label = targetSource === AudioInputSource.Phone
      ? 'JOAT · listening (phone mic)'
      : 'JOAT · listening';
    const ensure = audio.isOpen && audio.lastSource === targetSource
      ? (audio.isStale() ? audio.rearm('mode') : Promise.resolve(true))
      : audio.stop().then(() => audio.start(targetSource));
    void ensure.then((ok) => {
      syncMicPanels(!ok);
      if (!exiting) void hud.setStatus(ok ? label : 'JOAT · mic unavailable');
    });
  };
  settings.onChange((policy) => {
    setPanel('p-policy', policy);
    phonePanel?.updatePolicy(policy);
  });
  settings.onMicModeChange((mode) => {
    phonePanel?.updateMicMode(mode);
    applyLiveMicMode(mode);
  });
  // Legacy WebView saved places: migrated once to JOAT Brain when non-empty.
  const places = new Places();
  places.load();
  places.onChange((list) => {
    if (list.length > 0) {
      link.send({ kind: 'places', places: placesToWire(list) });
    }
  });
  /** Move the glasses to another of the package's brains. Every old
   * actionable surface is retired before the next brain can authorize input
   * (the phone page's choice, and a hand-off of a Mac-pinned page). Automatic
   * reconnect is unchanged. */
  const switchBrain = async (
    url: string,
    options?: { skipDefaultPaint?: boolean },
  ): Promise<boolean> => {
    if (exiting || !MAC_WS_URLS.includes(url)) return false;
    const changingBrain = url !== link.activeUrl;
    const skipDefaultPaint = options?.skipDefaultPaint === true;
    link.close();
    if (changingBrain) {
      hud.resetNotificationsForBrainSwitch();
    }
    if (!skipDefaultPaint) {
      menuRef?.releaseToLiveSession();
    }
    chromeRef?.stop();
    if (!skipDefaultPaint) {
      hud.suspendDisplay();
    }
    let stopTimer: ReturnType<typeof setTimeout> | undefined;
    const stopped = await Promise.race([
      Promise.all([audio.stop(), imu.stop(), navigationRef?.stopAll()]).then(() => true),
      new Promise<false>((resolve) => { stopTimer = setTimeout(() => resolve(false), 5000); }),
    ]).finally(() => { if (stopTimer !== undefined) clearTimeout(stopTimer); });
    if (!stopped || exiting) return false;
    hud.resumeDisplay();
    if (!skipDefaultPaint) {
      const cleared = await hud.showDefault();
      if (!cleared || exiting) return false;
    }
    chromeRef?.start();
    return link.selectUrl(url);
  };
  const menu = new CapabilityMenu(hud, settings, link);
  menuRef = menu;
  const navigation = new NavigationController(hud, link, location, g2Diagnostics);
  const terminal = new TerminalController(link);
  menu.onSurfaceDeparture = () => terminal.clear();
  const handoff = new BrainHandoff({
    urls: MAC_WS_URLS,
    link,
    switchBrain,
    menu,
    lastMac: {
      get: () => {
        try { return localStorage.getItem(HANDOFF_LAST_MAC_KEY); } catch { return null; }
      },
      set: (url) => {
        try { localStorage.setItem(HANDOFF_LAST_MAC_KEY, url); } catch { /* order only */ }
      },
    },
    isExiting: () => exiting,
    onChange: () => phonePanel?.updateLink(link.linkState),
    log: (line) => console.info(`[joat] ${line}`),
  });
  handoffRef = handoff;
  menu.onHome = () => handoff.home();
  terminalRef = terminal;
  navigationRef = navigation;
  menu.micIsOpen = () => audio.isOpen;
  phonePanel = new PhoneControlPanel({
    link,
    urls: MAC_WS_URLS,
    settings,
    handoff,
    canReconnect: () => !exiting,
    selectBrain: async (url) => {
      // The wearer's own choice ends any hand-off: no way back to arrange.
      handoffRef?.cancel();
      const selected = await switchBrain(url);
      if (selected) {
        // Remember user intent before authentication, including an offline Mac.
        // A stale host mirror must not replace this choice on the next launch.
        try { localStorage.setItem(PREFERRED_BRAIN_KEY, url); } catch { /* session selection still holds */ }
        void client.storage.set(PREFERRED_BRAIN_KEY, url);
      }
      return selected;
    },
    checkLocation: () => location.requestNavigationOrigin(),
    changePolicy: (policy) => {
      settings.setResumePolicy(policy);
      link.send({ kind: 'policy', resume: policy, micMode: settings.micMode });
    },
    changeMicMode: (mode) => {
      settings.setMicMode(mode);
      link.send({ kind: 'policy', resume: settings.resumePolicy, micMode: mode });
    },
  });
  // Durable resume policy: the Even host's storage survives Android WebView
  // kills and is shared across the dev/packed origins, unlike the browser
  // localStorage mirror. Best-effort and async — boot never waits on it.
  void settings.attachHostStorage(client.storage);
  void places.attachHostStorage(client.storage);
  // Mic truth leaves the phone on every change — the Mac's pill used to
  // latch "streaming" at hello and never verify.
  audio.onState = (open, micPromptId) => {
    if (!open && micPromptId === undefined) promptedInput.cancel('microphone');
    syncMicPanels(false);
    chromeRef?.setMic(open);
    link.send({ kind: 'device', connect: 'connected', mic: open,
      micSource: audio.lastSource === AudioInputSource.Phone ? 'phone' : 'glasses',
      ...(micPromptId === undefined ? {} : { micPromptId }) });
  };
  audio.onRearm = (reason, ok) => {
    link.send({
      kind: 'device',
      connect: 'connected',
      mic: audio.isOpen,
      micSource: audio.lastSource === AudioInputSource.Phone ? 'phone' : 'glasses',
      rearmReason: `${reason}:${ok ? 'ok' : 'refused'}`,
    });
  };

  const lifecycle: LifecycleHandler = {
    onContextualMenu: (open) => {
      menu.setContextualMenuOpen(open);
      terminal.setSuspended(open);
      // Closing firmware UI may clear its underlay. Restore the current
      // surface, including a capability chosen from this menu.
      if (!open && !exiting) void hud.repaintRestoredSurface();
    },
    onForegroundEnter: () => {
      if (exiting) return;
      link.resumeIfReplaced();
      location.setForeground(true);
      // The host may have cleared the page while we were behind its own UI —
      // dismissing the exit dialog left the glasses blank when only the
      // status line repainted. Repaint the whole restored surface, then status.
      void hud.repaintRestoredSurface();
      // Even Hub's Background & Lifecycle page: capture stops while the app
      // is backgrounded; re-enable it on foreground (or recover from a
      // background host refusal) with the same source.
      const recovery = (settings.micMode === 'on_demand' && !menu.isQuickNotesLive())
        ? Promise.resolve(false)
        : audio.resumeIfWanted('foreground');
      void recovery.then(() => {
        if (exiting) return;
        if (settings.micMode === 'on_demand' && !audio.isOpen) {
          void hud.setStatus('JOAT · hold to talk');
        } else {
          const activeLabel = audio.lastSource === AudioInputSource.Phone
            ? 'JOAT · listening (phone mic)'
            : 'JOAT · listening';
          void hud.setStatus(audio.isOpen ? activeLabel : 'JOAT · mic off');
        }
      });
    },
    onForegroundExit: () => {
      clearOnDemandTimer();
      audio.setBackgroundPaused(true);
      promptedInput.cancel('background');
      location.setForeground(false);
    },
    onExit: (reason) => {
      // Terminal. Stop the hardware: a mic still streaming after the wearer
      // exited is a privacy bug, not a leak of a few frames.
      console.info(`[joat] exiting (${reason})`);
      void teardown();
    },
  };

  const router = new EventRouter(
    client,
    link,
    audio,
    imu,
    menu,
    lifecycle,
    g2Diagnostics,
    {
      isActive: () => navigation.isActive() && hud.isNavigationVisible(),
      handleClick: () => navigation.handleClick(),
      handleScroll: direction => navigation.handleScroll(direction),
      handleCancel: () => navigation.handleCancel(),
    },
    terminal,
    hud,
    (direction) => hud.scrollTranscript(direction),
    promptedInput,
    () => confirmationRetry?.run,
    pendingNotificationDismissals,
  );
  router.onRingTouch = () => {
    ringTouchCount += 1;
    devicesRef?.noteWearerInteraction();
    link.send({ kind: 'device', connect: 'connected', ringTouches: ringTouchCount });
  };
  router.onWearerInteraction = () => {
    devicesRef?.noteWearerInteraction();
  };
  router.onOverviewHold = (phase) => {
    if (exiting || displayYielded) return false;
    if (settings.micMode !== 'on_demand' && (menu.isPanelRefreshable() || terminal.isActive())) {
      return false;
    }
    if (settings.micMode === 'on_demand') {
      if (phase === 'start') {
        clearOnDemandTimer();
        link.send({
          kind: 'input',
          event: { containerName: 'assistant-conversation', selectedName: onDemandHoldUplinkAction('start') },
        });
        void audio.start(AudioInputSource.Glasses).then((ok) => {
          if (!exiting) void hud.setStatus(ok ? 'JOAT · listening…' : 'JOAT · mic unavailable');
        });
        return true;
      }
      if (phase === 'end') {
        link.send({
          kind: 'input',
          event: { containerName: 'assistant-conversation', selectedName: onDemandHoldUplinkAction('end') },
        });
        clearOnDemandTimer();
        onDemandReleaseTimer = setTimeout(() => {
          onDemandReleaseTimer = undefined;
          if (settings.micMode === 'on_demand' && !promptedInput.isActive() && !menu.isQuickNotesLive()) {
            void audio.stop().then(() => {
              if (!exiting) void hud.setStatus('JOAT · hold to talk');
            });
          }
        }, 4_500);
        return true;
      }
      link.send({
        kind: 'input',
        event: { containerName: 'assistant-conversation', selectedName: onDemandHoldUplinkAction('cancel') },
      });
      clearOnDemandTimer();
      void audio.stop().then(() => {
        if (!exiting) void hud.setStatus('JOAT · hold to talk');
      });
      return true;
    }
    // In continuous modes, a long-press on Home while muted recovers the mic.
    if (phase === 'start' && !audio.isOpen) {
      const targetSource = settings.micMode === 'phone' ? AudioInputSource.Phone : AudioInputSource.Glasses;
      const label = targetSource === AudioInputSource.Phone
        ? 'JOAT · listening (phone mic)'
        : 'JOAT · listening';
      void audio.start(targetSource).then((ok) => {
        if (!exiting) void hud.setStatus(ok ? label : 'JOAT · mic unavailable');
      });
      return true;
    }
    return false;
  };
  router.onQuickNotesHold = (phase) => {
    if (exiting || displayYielded) return;
    if (phase === 'start') {
      clearOnDemandTimer();
      if (quickNotesMic.shouldOpenOnHold(audio.isOpen, audio.isStale(), audio.lastSource)) {
        void openQuickNotesMic(quickNotesMic.preferredSource);
      }
    }
  };
  router.attach();

  // Official-simulator visual gate. This is DEV-only and drives the same
  // production presenter/menu/event methods as the real gesture and Mac paths;
  // it does not ship in the packed plugin or introduce an alternate renderer.
  if (VISUAL_STATE) {
    await renderVisualState(hud, menu, imu, VISUAL_STATE, navigation);
    setPanel('p-status', `visual: ${VISUAL_STATE}`);
    return;
  }

  const devices = new DeviceMonitor(client, link, audio, imu, hud, settings);
  devicesRef = devices;
  devices.onBattery = (level, charging) => chromeRef?.setBattery(level, charging);
  devices.onAccessoryStatus = (count, connect, snTail) => {
    setPanel('p-ble-events', `${count} (${snTail ?? 'ring'}: ${connect})`);
  };
  devices.attach();

  const terminalPreludeGuards = new WeakMap<DownlinkMessage, () => boolean>();
  link.onMessageIngress((msg, context) => {
    if (import.meta.env.DEV) console.info('[blank-trace]', Date.now(), 'ingress', msg.kind);
    if (msg.kind === 'hud.list' && msg.selectable !== true
      && msg.title?.trim().toUpperCase() === 'AGENT TERMINAL'
      && msg.requestId?.startsWith(VOICE_REQUEST_PREFIX)) {
      terminalPreludeGuards.set(msg, menu.captureTerminalPreludeGuard());
    }
    if (import.meta.env.DEV && msg.kind === 'agent_terminal.view') {
      console.info('[blank-trace]', Date.now(), 'terminal-state', msg.terminal.state,
        msg.terminal.activity.length, msg.terminal.activity.includes('[!]'));
    }
    if (msg.kind === 'message.ui'
      && menu.observeMessageUI(msg, () => !context.signal.aborted)) {
      promptedInput.isActive();
    }
    if (msg.kind === 'confirm.cancel' && typeof msg.actionId === 'string' && msg.actionId.length > 0) {
      cancelledConfirmations.add(msg.actionId);
      if (cancelledConfirmations.size > 128) {
        cancelledConfirmations.delete(cancelledConfirmations.values().next().value!);
      }
      if (confirmationRetry?.actionId === msg.actionId) confirmationRetry = undefined;
      imu.disarm(msg.actionId);
      void hud.dismissConfirmation(msg.actionId);
    }
    if (msg.kind === 'prompt.present' && msg.ownerKind === 'capability') {
      activeCapabilityPromptId = msg.promptId;
      menu.noteCapabilityPromptPresented();
    } else if (msg.kind === 'prompt.cancel' && msg.promptId === activeCapabilityPromptId) {
      activeCapabilityPromptId = undefined;
      menu.noteCapabilityPromptCancelled();
    }
    promptedInput.observe(msg, context);
    const currentConfirmation = msg.kind === 'confirm.request'
      && (msg.messageUIActionId === undefined || menu.isMessageActionCurrent(msg.messageUIActionId));
    if (currentConfirmation || msg.kind === 'shutdown'
      || msg.kind === 'hud.rebuild'
      || (msg.kind === 'audio.control' && (
        (!msg.open && !(msg.reason === 'quicknotes' && settings.micMode !== 'on_demand'))
        || (msg.source !== undefined && (
          msg.source === 'phone' ? AudioInputSource.Phone : AudioInputSource.Glasses
        ) !== audio.lastSource)))) {
      promptedInput.cancel('surface-transition');
    }
  });

  link.onMessage(async (msg: DownlinkMessage, context) => {
    const ensureCurrent = (): void => {
      if (context.signal.aborted || context.generation === handoffDepartingGeneration) {
        throw new Error(`stale downlink generation ${context.generation}`);
      }
    };
    const awaitCurrent = async <T>(operation: Promise<T>): Promise<T> => {
      const result = await operation;
      ensureCurrent();
      return result;
    };
    ensureCurrent();
    switch (msg.kind) {
      case 'brain.handoff': {
        // A Mac-pinned page. Not awaited: the hand-off closes this very link,
        // so its handler must return first; retire this socket generation now
        // so any trailing receipt queued behind brain.handoff skips BLE paint.
        const capability = msg.capability;
        if ((HANDOFF_CAPABILITIES as readonly string[]).includes(capability) && !handoff.active) {
          const departingGen = context.generation;
          handoffDepartingGeneration = departingGen;
          setTimeout(() => {
            void handoff.start(capability).finally(() => {
              if (handoffDepartingGeneration === departingGen && !context.signal.aborted && !handoff.active) {
                handoffDepartingGeneration = -1;
              }
            });
          }, 0);
        }
        break;
      }
      case 'message.ui':
        await awaitCurrent(menu.presentMessageUI(msg, () => !context.signal.aborted));
        break;
      case 'prompt.present':
        if (msg.ownerKind === 'capability') {
          activeCapabilityPromptId = msg.promptId;
          menu.noteCapabilityPromptPresented();
        }
        await awaitCurrent(promptedInput.handle(msg, context));
        break;
      case 'prompt.cancel':
        if (msg.promptId === activeCapabilityPromptId) {
          activeCapabilityPromptId = undefined;
          menu.noteCapabilityPromptCancelled();
        }
        await awaitCurrent(promptedInput.handle(msg, context));
        break;
      case 'prompt.partial':
        // Not awaited: the words so far must never hold the downlink queue
        // behind a card paint (the next partial supersedes this one).
        void promptedInput.partial(msg, context);
        break;
      case 'g2.diagnostic.control':
        g2Diagnostics.setEnabled(msg.enabled);
        if (msg.enabled && !firstLightReceiptDelivered) {
          firstLightReceipt.forEach((event) => g2Diagnostics.record(event));
          firstLightReceiptDelivered = true;
        }
        break;
      case 'location.probe.control':
        await awaitCurrent(location.setProbeEnabled(msg.enabled, context.signal));
        break;
      case 'location.refresh':
        void location.requestAssistantLocation(msg.requestId, context.signal);
        break;
      case 'navigation.view':
        terminal.clear();
        // Navigation owns the lenses as one live session. Release any open
        // menu/capability state (and its armed response timeout) without an
        // extra Overview paint racing this frame on the BLE lane.
        menu.releaseToLiveSession();
        await awaitCurrent(navigation.present(msg, undefined, context.signal));
        break;
      case 'agent_terminal.view': {
        const model: AgentTerminalHudModel = {
          ...msg.terminal,
          lanes: [...msg.terminal.lanes],
          messages: msg.terminal.messages?.map((message) => ({ ...message })),
        };
        const openingRequestId = msg.terminal.openingRequestId;
        const openingSelectionId = msg.terminal.openingSelectionId;
        if (openingRequestId !== undefined || openingSelectionId !== undefined) {
          if (openingRequestId === undefined || openingSelectionId === undefined) break;
          if (await awaitCurrent(menu.presentTerminalOpening(
            model, { requestId: openingRequestId, selectionId: openingSelectionId },
            () => !context.signal.aborted,
          ))) terminal.present(model);
          break;
        }
        if (await awaitCurrent(menu.presentTerminal(model, () => !context.signal.aborted))) {
          terminal.present(model);
        }
        break;
      }
      case 'productivity.view':
        terminal.clear();
        {
          const receipt = productivityViewAckFor(msg.productivity)
            ?? reminderDueAckFor(msg.productivity);
          if (navigation.isActive() && usesActionPillLayout(msg.productivity.phase)) {
            // A live route keeps the lenses: strip over it, no menu state,
            // no scheduled return that would replace the route with Planning.
            const shown = await awaitCurrent(hud.showProductivity(msg.productivity));
            if (shown && receipt) link.send(receipt);
            break;
          }
          await awaitCurrent(menu.presentProductivity(
            msg.productivity,
            receipt
              ? () => {
                // This is a current-client acceptance receipt only. If the
                // socket closes before this write, the Mac rejects the stale
                // generation/attempt after reconnect.
                link.send(receipt);
              }
              : undefined,
          ));
        }
        break;
      case 'navigation.origin.request':
        void navigation.requestOrigin(msg, context.signal);
        break;
      case 'navigation.route':
        await awaitCurrent(navigation.installRoute(msg));
        break;
      case 'navigation.fix':
        navigation.acceptExternalFix(msg);
        break;
      case 'navigation.resume':
        terminal.clear();
        menu.releaseToLiveSession();
        await awaitCurrent(navigation.resumeToGlass(msg.sessionId));
        break;
      case 'hud.ambient':
        await awaitCurrent(hud.setAmbient({
          temperature: msg.temperature,
          condition: msg.condition,
          unread: msg.unread,
        }));
        break;
      case 'hud.notifications': {
        // The unread list the notification card moves through.
        const staleReadIds = hud.acceptNotifications(Array.isArray(msg.cards) ? msg.cards : []);
        for (const traceId of staleReadIds) {
          const lower = traceId.toLowerCase();
          if (reconciledReadNotifications.has(lower)) continue;
          reconciledReadNotifications.add(lower);
          if (reconciledReadNotifications.size > 200) {
            const oldest = reconciledReadNotifications.values().next().value;
            if (oldest !== undefined) reconciledReadNotifications.delete(oldest);
          }
          deliverNotificationDismiss(traceId);
        }
        break;
      }
      case 'hud.panel':
        // Cache first, so a swipe onto this tab paints from memory. Then:
        // a voice-initiated open expands the tab; a push for a tab whose
        // page is already on the glass repaints that page in place.
        await awaitCurrent(hud.acceptPanel(msg));
        if (msg.activate && msg.tab !== 'quicknotes' && msg.tab !== 'planner') {
          terminal.clear();
          await awaitCurrent(menu.openPanelTab(msg.tab, 0, false));
        } else {
          await awaitCurrent(menu.presentPanelContent(msg.tab));
        }
        break;
      case 'navigation.map':
        // Fire and forget: a map is an enhancement, and the downlink loop
        // must never wait on an image decode.
        void navigation.installMapPanel(msg);
        break;
      case 'navigation.stop':
        terminal.clear();
        if (await awaitCurrent(navigation.stopRoute(msg.sessionId))) {
          await awaitCurrent(hud.showDefault());
        }
        break;
      case 'hud.text':
        if (msg.containerId === ContainerId.Main && msg.contentKind === 'notification'
          && msg.text === '' && msg.traceId) {
          await awaitCurrent(hud.retireNotification(msg.traceId));
          break;
        }
        // Status-bar writes become the STATE WORD, not the whole line: the
        // bar has one owner (Chrome), so the clock and battery survive what
        // the Mac has to say.
        if (msg.containerId === ContainerId.StatusBar) {
          chromeRef?.setMacState(msg.text);
          break;
        }
        // append streams (debate turns, token-by-token replies) without a
        // full repaint; plain hud.text replaces the container.
        if (msg.append) await awaitCurrent(hud.appendText(msg.text, msg.containerId));
        else {
          await awaitCurrent(
            hud.showText(msg.text, msg.containerId, msg.textColor, msg.contentKind,
              msg.contentKind === 'notification' ? msg.traceId : undefined),
          );
        }
        break;
      case 'assistant.overlay':
        if (msg.operation === 'replace' && msg.text) {
          await awaitCurrent(hud.showAssistantOverlay(
            msg.text, false, msg.answersWearer === true, msg.presentation ?? 'answer',
          ));
        } else if (msg.operation === 'append' && msg.text) {
          await awaitCurrent(hud.showAssistantOverlay(
            msg.text, true, msg.answersWearer === true, msg.presentation ?? 'answer',
          ));
        } else if (msg.operation === 'settle' && msg.dismissAfterMs !== undefined) {
          hud.settleAssistantOverlay(msg.dismissAfterMs);
        } else if (msg.operation === 'dismiss') {
          await awaitCurrent(hud.dismissAssistantOverlay());
        }
        break;
      case 'assistant.conversation':
        if (msg.operation === 'replace') {
          await awaitCurrent(hud.showAssistantConversation(msg));
        } else {
          await awaitCurrent(hud.dismissAssistantConversation(
            msg.conversationId,
            msg.revision,
          ));
        }
        break;
      case 'hud.list': {
        const preludeCurrent = terminalPreludeGuards.get(msg);
        terminalPreludeGuards.delete(msg);
        if (preludeCurrent && !preludeCurrent()) break;
        // CapabilityMenu retires Terminal only after accepting this list's
        // owner. A stale response must not clear the current controller.
        if (await awaitCurrent(menu.presentList(
          msg.title,
          typeof msg.body === 'string' ? readerRows(msg.items, msg.body) : msg.items,
          msg.requestId,
          msg.selectable ?? false,
          msg.hint,
          msg.reminderCard,
          msg.contextLabel,
          msg.controlStartIndex,
          msg.planningEntries,
          msg.quickNotesPage,
          msg.readerPage,
          msg.planningNavigation,
          msg.pageControls,
          msg.cuesEnabled,
          msg.noteCanCreateReminders,
          msg.terminalCard,
        ))) {
          break;
        }
        await awaitCurrent(menu.presentLifecycle(msg.title, msg.items, msg.hint));
        break;
      }
      case 'hud.rebuild':
        menu.releaseToLiveSession();
        // A fresh brain is a fresh start: the resting screen reopens on
        // its first tab, the one that shows what that brain now says.
        hud.resetTab();
        await awaitCurrent(hud.showDefault());
        if (handoffRef?.active) {
          setTimeout(() => { handoffRef?.home(); }, 0);
        }
        break;
      case 'audio.control':
        if (msg.open) {
          if (settings.micMode === 'on_demand'
            && msg.reason !== 'quicknotes'
            && !menu.isQuickNotesLive()) {
            syncMicPanels(false);
            break;
          }
          if (msg.reason === 'quicknotes') {
            quickNotesMic.recordControlOpen(msg.source);
            await awaitCurrent(openQuickNotesMic(msg.source, context.signal));
            break;
          }
          clearOnDemandTimer();
          const targetSource = settings.micMode === 'phone'
            ? AudioInputSource.Phone
            : (msg.source === 'phone'
              ? AudioInputSource.Phone
              : (msg.source === 'glasses'
                ? AudioInputSource.Glasses
                : (audio.isOpen ? audio.lastSource : AudioInputSource.Glasses)));
          const ok = await awaitCurrent(audio.start(targetSource, context.signal));
          syncMicPanels(!ok);
        } else {
          if (msg.reason === 'quicknotes') {
            const postAction = quickNotesMic.handleControlClose({
              micMode: settings.micMode,
              promptActive: promptedInput.isActive(),
              audioOpen: audio.isOpen,
              lastSource: audio.lastSource,
            });
            if (postAction.action === 'keep') {
              break;
            }
            clearOnDemandTimer();
            await awaitCurrent(audio.stop());
            if (postAction.action === 'switch') {
              const ok = await awaitCurrent(audio.start(postAction.target, context.signal));
              syncMicPanels(!ok);
            } else {
              syncMicPanels(false);
            }
            break;
          }
          clearOnDemandTimer();
          await awaitCurrent(audio.stop());
          syncMicPanels(false);
        }
        break;
      case 'imu.control':
        msg.open
          ? await awaitCurrent(imu.start(imuReportPaceFromMs(msg.paceMs), context.signal))
          : await awaitCurrent(imu.stop());
        break;
      case 'imu.trace':
        imu.setTrace(msg.enabled);
        break;
      case 'confirm.request': {
        const ownerCurrent = () => !context.signal.aborted
          && !cancelledConfirmations.has(msg.actionId)
          && (msg.messageUIActionId === undefined || menu.isMessageActionCurrent(msg.messageUIActionId));
        if (!ownerCurrent()) break;
        const rendered = hud.showConfirmation(msg.prompt, msg.actionId, msg.diagnosticKind,
          msg.messageUIActionId === undefined ? undefined : ownerCurrent, msg.purpose);
        if (msg.diagnosticKind === 'messages' && msg.messageUIActionId === undefined) {
          menu.stageLegacyReviewReturn(msg.actionId);
        }
        const retry = buildConfirmationRetry({
          actionId: msg.actionId,
          diagnosticKind: msg.diagnosticKind,
          messageUIActionId: msg.messageUIActionId,
          ownerCurrent,
          retryMessageUIAction: (id) => menu.retryMessageAction(id),
          sendVoiceMessageRetry: (id) => link.send({
            kind: 'input',
            event: { containerName: 'message-retry', selectedName: id },
          }),
          declineByTap: () => imu.declineByTap(),
        });
        confirmationRetry = retry ? { actionId: msg.actionId, run: retry } : undefined;
        imu.prepare(msg.actionId, (accepted) => {
          if (confirmationRetry?.actionId === msg.actionId) confirmationRetry = undefined;
          void deliverAfterConfirmationDismissal({
            accepted,
            dismiss: () => hud.dismissConfirmation(msg.actionId),
            isAborted: () => !ownerCurrent(),
            deliver: () => link.send({
              kind: 'confirm',
              actionId: msg.actionId,
              accepted,
              challengeId: msg.challengeId,
              sessionId: msg.sessionId,
              payloadDigest: msg.payloadDigest,
              previewDigest: msg.previewDigest,
            }),
          }).catch((err: unknown) => {
            if (!context.signal.aborted) {
              console.error('[joat] confirmation dismissal failed:', err);
            }
          });
        }, context.signal, (outcome) => {
          if (msg.diagnosticKind === 'messages') {
            g2Diagnostics.record({ type: 'messages_confirmation', outcome });
          }
        });
        let visible = false;
        try {
          visible = await awaitCurrent(rendered);
        } catch (err) {
          if (context.signal.aborted) return;
          console.error('[joat] confirmation render failed:', err);
        }
        if (visible && ownerCurrent()) {
          // Content-free acceptance synchronization for the official desktop
          // simulator. Vite removes this branch from packed builds.
          if (import.meta.env.DEV) console.info('[joat] acceptance confirmation-visible');
          imu.activate(
            msg.actionId,
            confirmationDecisionWindowMs(msg.expiresAtMs, Date.now(), msg.diagnosticKind),
          );
        } else if (cancelledConfirmations.has(msg.actionId)) {
          if (confirmationRetry?.actionId === msg.actionId) confirmationRetry = undefined;
          imu.disarm(msg.actionId);
          await hud.dismissConfirmation(msg.actionId);
        } else {
          if (confirmationRetry?.actionId === msg.actionId) confirmationRetry = undefined;
          imu.cancel(msg.actionId);
          if (msg.messageUIActionId !== undefined) await hud.dismissConfirmation(msg.actionId);
        }
        break;
      }
      case 'confirm.cancel':
        await awaitCurrent(handleConfirmCancel({
          actionId: msg.actionId,
          imu,
          hud,
          clearRetry: (id) => {
            if (confirmationRetry?.actionId === id) confirmationRetry = undefined;
          },
        }));
        break;
      case 'pairing.set':
        handlePairingOffer(msg.token, link, (encoded) => {
          try {
            localStorage.removeItem(TOKEN_KEY);
          } catch {
            // The v1 map was already durably written before this callback.
          }
          mirrorPairingTokens(encoded);
        });
        break;
      case 'policy.set':
        // Mac / JOAT Brain config path; the wearer's phone panel is the other.
        settings.setResumePolicy(msg.resume);
        if (msg.micMode) settings.setMicMode(msg.micMode);
        link.send({ kind: 'policy', resume: settings.resumePolicy, micMode: settings.micMode });
        break;
      case 'shutdown':
        await teardown();
        await client.require().shutDownPageContainer(msg.exitMode ?? 1);
        break;
    }
  });

  let resolvedDevice: Awaited<ReturnType<ReturnType<BridgeClient['require']>['getDeviceInfo']>> | null = null;
  let resolvedUser: Awaited<ReturnType<ReturnType<BridgeClient['require']>['getUserInfo']>> | null = null;
  const sendHello = (): void => {
    link.send({
      kind: 'hello',
      sn: resolvedDevice?.sn || 'unknown',
      model: resolvedDevice?.model || 'unknown',
      launchSource: client.getLaunchSource() ?? 'unknown',
      // MacLink answers link.ping, so the Mac may hold this page to it.
      heartbeat: true,
      // A phone brain may hand Messages, Agent Terminal, or Activity to a Mac (BrainHandoff).
      handoff: true,
      ...(resolvedUser?.name ? { userName: resolvedUser.name } : {}),
      // Read at announce time, not at module load: `announce` fires again on
      // every reconnect, so a wearer who landed while the link was down is
      // corrected by the reconnect itself.
      ...(phoneTimeZone() ? { timeZone: phoneTimeZone() } : {}),
    });
  };
  announce = () => {
    sendHello();
    // Announce the persisted policy so the Mac's session logic starts in sync,
    // and any legacy WebView saved places so JOAT Brain / Mac can migrate them.
    link.send({ kind: 'policy', resume: settings.resumePolicy, micMode: settings.micMode });
    const saved = places.list();
    if (saved.length > 0) {
      link.send({ kind: 'places', places: placesToWire(saved) });
    }
    link.send({ kind: 'device', connect: 'connected', mic: audio.isOpen,
      micSource: audio.lastSource === AudioInputSource.Phone ? 'phone' : 'glasses' });
  };

  link.connect();

  setPanel('p-status', 'connecting');

  // Tolerate a stalled/absent device info — both fields already default, and
  // the wearer would rather have a live HUD than an accurate serial number.
  const device = await Promise.race([
    client.require().getDeviceInfo(),
    new Promise<null>((resolve) => setTimeout(() => resolve(null), 3000)),
  ]).catch(() => null);
  // Host account name grounds "the wearer's name" with zero configuration
  //. Best-effort: older hosts reject the call.
  // Some simulator/older-host bridges advertise getUserInfo yet never settle
  // the promise. Identity is decorative; it must never strand the required
  // hello handshake that lets the Mac paint every glasses surface.
  const user = await Promise.race([
    client.require().getUserInfo(),
    new Promise<null>((resolve) => setTimeout(() => resolve(null), 3000)),
  ]).catch(() => null);
  resolvedDevice = device;
  resolvedUser = user;
  devices.setGlassesSn(device?.sn, device?.model);
  if (link.linkState === 'connected' && (Boolean(device?.sn) || Boolean(user?.name))) {
    sendHello();
  }

  // Both starts degrade to false on hosts missing the capability (the desktop
  // simulator has no IMU at all) — boot must survive either being absent.
  // Skip boot mic start ONLY when the glasses are physically in the charging
  // case or charging — never merely because G2's temple capacitive wear sensor
  // reads `isWearing: false` on the wearer's head or `getDeviceInfo()` returned
  // an R1 ring snapshot.
  const isRingDevice = typeof device?.model === 'string' && device.model.trim().toLowerCase() === 'ring1';
  const skipBootAutoMic = !isRingDevice && shouldSkipBootAutoMic(device?.status);
  let micStatus: string;
  let bootMicUnavailable = false;
  if (displayYielded || exiting) {
    micStatus = 'JOAT · mic off';
  } else if (skipBootAutoMic) {
    micStatus = 'JOAT · mic off (in case)';
  } else if (settings.micMode === 'on_demand') {
    micStatus = 'JOAT · hold to talk';
  } else if (settings.micMode === 'phone') {
    const micOk = await audio.start(AudioInputSource.Phone);
    bootMicUnavailable = !micOk;
    micStatus = micOk ? 'JOAT · listening (phone mic)' : 'JOAT · mic unavailable';
  } else {
    let micOk = await audio.start(AudioInputSource.Glasses);
    let label = 'JOAT · listening';
    if (!micOk && !displayYielded && !exiting) {
      // The fallback ear: the phone mic, NAMED on the status
      // line — a silent source switch on a privacy surface is worse than
      // no fallback.
      micOk = await audio.start(AudioInputSource.Phone);
      label = 'JOAT · listening (phone mic)';
    }
    bootMicUnavailable = !micOk;
    micStatus = micOk ? label : 'JOAT · mic unavailable';
  }
  // No IMU at boot. Motion approves nothing (ImuMonitor: confirmation is a
  // deliberate tap), so a stream opened here did nothing but send ten reports
  // a second over Bluetooth and fill the diagnostics ring: the wearer's
  // export of 2026-10-07 held 512 motion reports and no taps. The Mac opens
  // it on purpose (imu.control) when it traces motion.

  // Deterministic official-simulator voice gate. Vite replaces DEV with false
  // and removes this branch from packed builds. The resolver independently
  // requires a loopback page and a tokenized same-origin fixture path.
  if (import.meta.env.DEV) {
    const fixtureUrl = syntheticAudioFixtureUrl(window.location.href);
    if (fixtureUrl !== undefined) {
      const batches = await replaySyntheticAudioFixture(audio, fixtureUrl);
      console.info(`[joat] synthetic audio fixture replayed (${batches} batches)`);
    }
  }

  // Plugin-owned chrome: clock, link, mic, battery, and the gesture hint —
  // painted from state the PHONE has, so the HUD keeps informing the wearer
  // through a Mac outage instead of going blank.
  const chrome = new Chrome(hud);
  chromeRef = chrome;
  // A fast local gateway can connect while device/mic discovery is still in
  // flight. Replay the retained link truth instead of leaving Chrome at its
  // constructor default of `connecting` for the rest of the session.
  chrome.setLink(link.linkState);
  chrome.setMic(audio.isOpen);
  const bootStatusUnpopulated = device?.status ? isUnpopulatedSdkDefaultStatus(device.status) : false;
  if (!isRingDevice && !bootStatusUnpopulated) {
    chrome.setBattery(device?.status?.batteryLevel, device?.status?.isCharging === true);
  }
  if (displayYielded) {
    chrome.stop();
    hud.suspendDisplay();
  } else {
    chrome.start();
  }

  // Backgrounding the phone does not pause this page — the host snapshots it,
  // builds a NEW headless WebView, reloads this same URL, and replays the
  // snapshot. A plugin that registers nothing gets '{}' and reboots to its
  // initial state on every pocket-and-return, dumping the wearer back on
  // Overview mid-task. Register before the first restore can arrive.
  setBackgroundState('joat.hud', () => hud.exportBackgroundState());
  onBackgroundRestore('joat.hud', (saved) => {
    if (exiting) return;
    // The host restores the original foreground WebView after its headless
    // replacement has owned the connection. This explicit lifecycle event,
    // not a retry timer, permits one takeover. A second callback is inert.
    link.resumeIfReplaced();
    if (!hud.importBackgroundState(saved)) return;
    // Repaint ONCE, here — the reloaded page has already drawn its startup
    // frame, and the restored surface is what the wearer was actually
    // looking at before the phone went into their pocket.
    void hud.repaintRestoredSurface();
  });

  if (micStatus.includes('phone mic')) {
    await hud.showText('Using the phone mic — glasses mic unavailable.', ContainerId.Main);
  } else if (skipBootAutoMic) {
    await hud.showText('Take the glasses out of the case to start listening.', ContainerId.Main);
  }

  // Wearer position -> Mac: weather-without-asking, and the
  // brain stops answering timezone questions from the Mac's point of view.
  void location.start();
  syncMicPanels(bootMicUnavailable);

  // The simulator cannot generate the physical left-double gesture. Open the
  // exact same menu only after the page, chrome, and Mac handshake have all
  // settled. The simulator also emits one late protobuf-zero startup press;
  // let that announcement drain before exposing a selectable row, otherwise
  // it can immediately activate Messages without any wearer input. Vite
  // strips this bounded acceptance-only delay from a package.
  if (LIVE_MENU_ACCEPTANCE) {
    await new Promise<void>((resolve) => setTimeout(resolve, 750));
    await menu.openFromContextualMenu(CAPABILITIES.indexOf(LIVE_MENU_ACCEPTANCE));
    console.info(`[joat] live menu acceptance opened=${menu.isOpen()}`);
  }

  async function teardown(): Promise<void> {
    if (exiting) return;
    exiting = true;
    if (readNotifsHostTimer !== undefined) {
      clearTimeout(readNotifsHostTimer);
      readNotifsHostTimer = undefined;
      if (latestReadNotifsEncoded !== undefined) {
        void client.storage.set(NOTIFICATIONS_READ_STORAGE_KEY, latestReadNotifsEncoded);
      }
    }
    if (pendingDismissHostTimer !== undefined) {
      clearTimeout(pendingDismissHostTimer);
      pendingDismissHostTimer = undefined;
      if (latestPendingDismissEncoded !== undefined) {
        void client.storage.set(PENDING_NOTIFICATION_DISMISS_STORAGE_KEY, latestPendingDismissEncoded);
      }
    }
    chromeRef?.stop();
    promptedInput.cancel('exit');
    imu.dispose();
    // One after another, as Even asks of bridge calls, but each bounded: on
    // an abnormal exit a call to the glasses may never answer, and one that
    // hangs must not keep the motion sensor or the phone's location running.
    const stops: Array<() => Promise<unknown>> = [() => audio.stop(), () => imu.stop(), () => location.shutdown()];
    for (const stop of stops) {
      await settleWithin(stop(), BRIDGE_CALL_TIMEOUT_MS, 'exit stop').catch(() => undefined);
    }
    link.close();
    client.dispose();
  }

  window.addEventListener('beforeunload', () => { void teardown(); });
}

/** Development only: `&joatArticle=<n>` opens real article n from
 * public/__joat-dev-fixtures/dev-articles.json (bodies as the Mac sends
 * them, written by a capture script), so real publishers' pages can be
 * read in the official simulator instead of the fixture text. */
async function loadDevArticle(): Promise<string | undefined> {
  const requested = new URLSearchParams(window.location.search).get('joatArticle');
  if (!import.meta.env.DEV || requested === null) return undefined;
  try {
    const response = await fetch(`/__joat-dev-fixtures/dev-articles.json?v=${Date.now()}`);
    const articles = await response.json() as Array<{ body?: string }>;
    return articles[Number(requested)]?.body;
  } catch {
    return undefined;
  }
}

/** Dev-fixture helper: decode the checked-in sample street panel. */
async function loadDevMapPanel(): Promise<NavigationMapPanelModel | undefined> {
  try {
    const image = new Image();
    await new Promise<void>((resolve, reject) => {
      image.onload = () => resolve();
      image.onerror = () => reject(new Error('sample map failed'));
      // Under __joat- so the release guard refuses any build that carries it.
      // Cache-bust: the WebView serves a stale sample happily, which made a
      // regenerated tile look like the renderer had ignored the change.
      image.src = `/__joat-dev-fixtures/dev-map-sample.png?v=${Date.now()}`;
    });
    return {
      latitude: 41.925410, longitude: -87.646200, zoom: 16,
      width: 284, height: 208, image,
    };
  } catch {
    return undefined;
  }
}

/**
 * Development only: three features at once, on a timeline the simulator
 * probe captures. A running Pomodoro and a route, then a conversation in
 * front of the route (the route keeps moving behind it, the header carries
 * the turn), then the conversation ends and the map returns at the newest
 * frame. Every step goes through the production presenter.
 */
async function renderLiveConcurrency(hud: HudPresenter): Promise<void> {
  const clock = '9:41';
  await hud.setStatusModel({ clock, link: 'connected', mic: true, battery: 87, charging: false });
  await hud.acceptPanel({
    kind: 'hud.panel', tab: 'pomodoro', revision: 1, rows: ['Pause', 'Reset'],
    pomodoro: {
      phase: 'focus', running: true, remainingMs: 12 * 60_000 - 1_000, lengthMs: 25 * 60_000,
      completed: 1, endsAtUnixMs: Date.now() + 12 * 60_000 - 1_000,
    },
  });
  const route = navigationVisualFixture('nav-guidance');
  if (route.map && !route.map.panel) {
    const sample = await loadDevMapPanel();
    if (sample) route.map = { ...route.map, panel: sample };
  }
  const step = (maneuverDistanceM: number) => ({ ...route, maneuver: 'turn_right' as const, maneuverDistanceM });
  await hud.showNavigation(step(240));
  console.info('[joat] concurrency stage=map');
  const later = (ms: number, work: () => Promise<unknown>) => new Promise<void>((resolve) => {
    setTimeout(() => { void work().finally(resolve); }, ms);
  });
  await later(6_000, async () => {
    await hud.showAssistantConversation({
      conversationId: 'walk-and-talk', revision: 1, state: 'ready',
      turns: [
        { role: 'user', text: 'What did Evan say about the gate?' },
        { role: 'assistant', text: 'Park on the left side of the building; the gate code is the same as last time.' },
      ],
      continueAfterMs: 120_000, earlierTurnsOmitted: false,
    });
    console.info('[joat] concurrency stage=conversation');
  });
  await later(5_000, async () => {
    await hud.updateNavigation(step(140));
    await hud.updateNavigation(step(80));
    console.info('[joat] concurrency stage=walking');
  });
  await later(5_000, async () => {
    await hud.requestAssistantConversationExit();
    await hud.requestAssistantConversationExit();
    console.info('[joat] concurrency stage=back');
  });
}

async function renderVisualState(
  hud: HudPresenter,
  menu: CapabilityMenu,
  imu: ImuMonitor | undefined,
  state: VisualState,
  navigation?: NavigationController,
): Promise<void> {
  hud.setMicState(true);
  // Chrome owns status composition in production and is started well after
  // this fixture gate returns. Without a composer here every setStatus (mic
  // toggle, link change) clobbered the whole line, so the clock and battery
  // vanished and the overview drew "--" for both — a simulator-only lie
  // about production. Compose like Chrome; keep the clock fixed so captures
  // stay byte-comparable.
  hud.onStatus = (text: string): void => {
    const macState = text.replace(/^JOAT\s*[·-]?\s*/i, '').trim();
    // Chrome.setMic couples the privacy icon to the state word. Without that
    // coupling the fixture drew "MIC OFF" beside a lit ON icon — a privacy
    // indicator contradicting the line next to it.
    if (/mic off/i.test(macState)) hud.setMicState(false);
    else if (/listening/i.test(macState)) hud.setMicState(true);
    void hud.showText(
      `9:41 JOAT ${macState || 'ready'} bat 87%`,
      ContainerId.StatusBar,
    );
  };

  // The header the glasses draw, from the same structured model Chrome
  // gives production: without it every fixture captured a placeholder
  // line no wearer ever sees.
  await hud.setStatusModel({ clock: '9:41', link: 'connected', mic: true, battery: 87, charging: false });

  if (state === 'live-concurrency') {
    await renderLiveConcurrency(hud);
    return;
  }

  if (isNavigationVisualState(state) || state === 'nav-receipt') {
    // READY on purpose. A degraded link outranks the page name in the spine
    // (drawShell), so a fixture that says "simulator no route" makes every
    // captured navigation frame read "JOAT · SIMULATOR NO ROUTE" instead of
    // "NAVIGATION" — a fixture artefact that looks exactly like a title bug
    // and cost a review cycle. Fixtures must show what the wearer sees.
    const simulatorStatus = '9:41       JOAT ready       bat 87%';
    const fixture = navigationVisualFixture(
      state === 'nav-receipt' ? 'nav-guidance' : state,
    );
    // Development only: load a real Mac-rendered street panel so the
    // simulator shows the same composite the wearer gets, not a bare line.
    if (fixture.map && !fixture.map.panel) {
      const sample = await loadDevMapPanel();
      if (sample) fixture.map = { ...fixture.map, panel: sample };
    }
    if (navigation) {
      await navigation.present({
        kind: 'navigation.view',
        sessionId: 'simulator-no-route',
        requestId: `fixture-${state}`,
        generation: 1,
        navigation: fixture,
      }, simulatorStatus);
    } else {
      await hud.showNavigation(fixture, simulatorStatus);
    }
    if (state === 'nav-receipt') {
      // Receipt strip over the live route; the route must stay visible.
      await hud.showProductivity(productivityLifecycleFixture('calendar-saved'));
    }
    return;
  }

  if (isTerminalVisualState(state)) {
    await hud.showTerminal(
      terminalVisualFixture(state),
      '9:41       JOAT READY       bat 87%',
    );
    return;
  }

  await hud.showText('9:41       JOAT ready       bat 87%', ContainerId.StatusBar, 2);

  // The notification card over Home (or `&joatNoteOver=news`, over the News
  // list), three unread cards, opened as Home's Notifications tab opens them:
  // no display timer, so a capture or a tap is never raced by it.
  if (state === 'notification-card') {
    await hud.setAmbient({ temperature: '72f', condition: 'clear', unread: 3 });
    for (const push of panelVisualPushes()) await hud.acceptPanel(push);
    if (new URLSearchParams(window.location.search).get('joatNoteOver') === 'news') {
      await menu.openPanelTab('news');
    }
    const now = Date.now();
    hud.acceptNotifications([
      {
        id: '1'.padStart(32, '0'), app: 'Messages', sender: 'Sam', at: now - 20_000, urgent: false,
        body: 'Heading to the coffee shop on 4th Street. Want me to grab you an iced oat latte?',
      },
      {
        id: '2'.padStart(32, '0'), app: 'Slack', sender: '#team-design', at: now - 4 * 60_000, urgent: false,
        body: 'A new message from Alex: \u201cThe Q3 campaign report is ready for final review in the drive.\u201d',
      },
      {
        id: '3'.padStart(32, '0'), app: 'Mail', sender: 'Billing', at: now - 47 * 60_000, urgent: false,
        body: 'Payment received. A charge of $4,500 from Fixture Studio Inc. has been processed.',
      },
    ]);
    await hud.browseNotifications();
    return;
  }

  if (isPanelVisualState(state)) {
    // The resting overview underneath, exactly as the 'overview' fixture
    // draws it, then the three pushes a connected Mac would have made.
    // `&joatHomeRest=1` leaves Main empty, so the pane shows the lit tab's
    // own card (its grid) instead of the newest notification.
    if (new URLSearchParams(window.location.search).get('joatHomeRest') !== '1') {
      await hud.showText('NEXT\nDesign review · 4:30', ContainerId.Main, 4);
      await hud.showText(
        'LAST QUERY\nWhere is the nearest coffee shop?', ContainerId.Context, 2,
      );
      await hud.showText(
        'Calendar · 8m · Design review moved to 4:30\nMail · 23m · Q3 plan is ready for review',
        ContainerId.Tray, 2,
      );
    }
    await hud.setAmbient({ temperature: '72f', condition: 'clear', unread: 2 });
    for (const push of panelVisualPushes()) await hud.acceptPanel(push);
    const tab = panelVisualTab(state);
    if (state.endsWith('-expanded') || state === 'panel-article') {
      // Through the REAL drill-in, so simulator gestures drive the page.
      if (tab === 'quicknotes') await menu.openQuickNotes();
      else if (tab === 'planner') await menu.openPlanning();
      else await menu.openPanelTab(tab);
      if (state === 'panel-article') {
        const article = panelArticleFixture();
        const body = await loadDevArticle() ?? article.body;
        await menu.presentList(
          article.title, readerRows(article.items, body), hud.rail.requestId('news'), false, article.hint,
        );
      }
      return;
    }
    if (tab !== 'search') await hud.setActiveTab(tab);
    return;
  }

  if (isProductivityLifecycleVisualState(state)) {
    if (state === 'calendar-review') {
      await hud.showConfirmation(
        'Create event “Design review”? Work · Sep 1, 2026 at 09:30 · 45m · America/Chicago',
        'fixture-calendar-review',
      );
      return;
    }
    if (state === 'reminders-review') {
      await hud.showConfirmation(
        'Create reminder + JOAT alert “Buy filters”? Personal · Sep 1, 2026 at 18:00 · America/Chicago',
        'fixture-reminders-review',
      );
      return;
    }
    // Base page first: transient phases render as a strip over it.
    await hud.showText('NEXT\nDesign review · 4:30', ContainerId.Main, 4);
    await hud.setAmbient({ temperature: '72f', condition: 'clear', unread: 2 });
    await hud.showProductivity(productivityLifecycleFixture(state));
    return;
  }

  if (isProductivityVisualState(state)) {
    const fixture = visualListFixture(state);
    // The Reminders page: the next-up card left, the list right, through
    // the real voice-adoption path with the card JOAT Brain sends (a
    // reminder 80 minutes from now, so the card's countdown is live).
    if (state === 'reminders') {
      await menu.presentList(
        fixture.title, fixture.items, 'voice-fixture-reminders', true, fixture.hint,
        {
          title: 'Pick up the cake from the bakery', dueUnixMs: Date.now() + 80 * 60_000,
          allDay: false, late: 1, today: 3, tomorrow: 1, later: 2, undated: 1,
        },
      );
      return;
    }
    // The long thread goes through the real voice-adoption path, so the
    // simulator's swipes page it exactly as they page a Mac thread.
    if (state === 'messages-conversation-long') {
      await menu.presentList(fixture.title, fixture.items, 'voice-fixture-thread', true, fixture.hint);
      return;
    }
    // Drawn as production draws it: a reader is Even's text page.
    const nativeTextPage = !usesFirmwareList({ title: fixture.title, selectable: fixture.selectable });
    await hud.showList(fixture.items, {
      title: fixture.title,
      hint: fixture.hint,
      selectable: fixture.selectable,
      ...(nativeTextPage ? { nativeTextPage: true } : {}),
    });
    return;
  }

  // A JOAT conversation long enough to scroll: the card at its 7-line cap.
  if (state === 'assistant-conversation') {
    await hud.showAssistantConversation({
      conversationId: 'visual-conversation',
      revision: 1,
      // ?joatConvState=thinking shows the working indicator.
      state: new URLSearchParams(window.location.search).get('joatConvState') === 'thinking'
        ? 'thinking' : 'ready',
      continueAfterMs: 120_000,
      earlierTurnsOmitted: false,
      // ?joatConvTurns=short: one short exchange, the card at its first size.
      // ?joatConvTurns=question: a question JOAT is still working on.
      // ?joatConvTurns=wake: the wearer said only "JOAT"; JOAT answers.
      turns: new URLSearchParams(window.location.search).get('joatConvTurns') === 'wake' ? [
        { role: 'assistant', text: 'Yes?' },
      ] : new URLSearchParams(window.location.search).get('joatConvTurns') === 'question' ? [
        { role: 'user', text: 'What time is my next meeting?' },
      ] : new URLSearchParams(window.location.search).get('joatConvTurns') === 'short' ? [
        { role: 'user', text: 'What time is my next meeting?' },
        { role: 'assistant', text: 'Design review at 2:30.' },
      ] : [
        { role: 'user', text: 'Why is the sky blue and the sunset red?' },
        {
          role: 'assistant',
          text: "Sunlight holds every colour, and the air scatters short blue wavelengths far more than long red ones, so blue light reaches you from every part of the sky. At sunset the light crosses much more air, most of the blue is scattered away before it arrives, and the reds and oranges that remain paint the sun and the clouds near it.",
        },
      ],
    });
    return;
  }

  if (state === 'confirmation') {
    if (imu) await runVisualConfirmationFixture(hud, imu);
    else await hud.showConfirmation(VISUAL_CONFIRMATION_PROMPT, 'browser-visual-confirmation');
    return;
  }

  // A Messages reply in JOAT's conversation card: the question, then the
  // wearer's words for consent. Inert — nothing reaches the Mac.
  if (state === 'message-reply-question' || state === 'message-reply-confirm') {
    // Over the thread it was called on, as in production.
    const thread = visualListFixture('messages-conversation');
    await hud.showList(thread.items, {
      title: thread.title, hint: thread.hint, selectable: thread.selectable, nativeTextPage: true,
    });
  }
  if (state === 'message-reply-question') {
    await hud.showPromptQuestion(
      'visual-reply-question', 'What do you want to say back to Casey?', () => true, 'messages',
    );
    // `&joatReplyWords=...`: the words so far, as the Mac's prompt.partial
    // would deliver them while the wearer speaks (the simulator has no mic).
    const words = new URLSearchParams(location.search).get('joatReplyWords');
    if (words) await hud.showPromptPartial('visual-reply-question', words);
    return;
  }
  if (state === 'message-reply-confirm') {
    const id = 'visual-reply-confirm';
    const visible = await hud.showConfirmation(
      'Send to Casey? “On my way, see you at 4:30.”', id, 'messages',
    );
    if (imu) {
      imu.prepare(id, () => { void hud.dismissConfirmation(id); });
      if (visible) imu.activate(id, 8000);
      else imu.cancel(id);
    }
    return;
  }

  if (state === 'assistant-overlay') {
    await hud.showText('NEXT\nDesign review · 4:30', ContainerId.Main, 4);
    await hud.showText(
    'Calendar · 8m · Design review moved to 4:30\nMail · 23m · Q3 plan is ready for review',
    ContainerId.Tray, 2,
  );
  await hud.setAmbient({ temperature: '72f', condition: 'clear', unread: 2 });
    await hud.showAssistantOverlay(ASSISTANT_OVERLAY_VISUAL_TEXT);
    return;
  }

  await hud.showText('NEXT\nDesign review · 4:30', ContainerId.Main, 4);
  await hud.showText(
    'LAST QUERY\nWhere is the nearest coffee shop?', ContainerId.Context, 2,
  );
  await hud.showText(
    'Calendar · 8m · Design review moved to 4:30\nMail · 23m · Q3 plan is ready for review',
    ContainerId.Tray, 2,
  );
  await hud.setAmbient({ temperature: '72f', condition: 'clear', unread: 2 });
  await hud.showText('tap: open · swipe: tabs', ContainerId.Hint, 1);
}

function productivityLifecycleFixture(
  state: Exclude<ProductivityLifecycleVisualState, 'calendar-review' | 'reminders-review'>,
): ProductivityHudModel {
  const calendar = state.startsWith('calendar-');
  const domain = calendar ? 'calendar' : 'reminders';
  const title = calendar ? 'Design review' : 'Buy filters';
  const nativeApp = calendar ? 'Calendar' : 'Reminders';
  // The production workflow returns to one live, mixed planner (not stale
  // app-specific lists) after every terminal status.
  const returnHint = '2x tap: Reminders';
  switch (state) {
    case 'calendar-verifying':
    case 'reminders-verifying':
      return {
        domain, phase: 'verifying', title,
        primary: `Saving ${calendar ? 'calendar event' : 'reminder'}`,
        secondary: 'Checking native read-back', hint: 'Please wait',
      };
    case 'calendar-saved':
      return {
        domain, phase: 'saved', title,
        primary: 'Saved and verified', secondary: `${nativeApp} read-back matched`, hint: returnHint,
      };
    case 'reminders-saved':
      return {
        domain, phase: 'saved', title,
        primary: 'Saved and verified', secondary: 'Native alarm set · JOAT monitoring armed.', hint: returnHint,
      };
    case 'calendar-failed':
    case 'reminders-failed':
      return {
        domain, phase: 'failed', title,
        primary: 'Not saved', secondary: `No ${nativeApp.toLowerCase()} item was changed.`, hint: returnHint,
      };
    case 'calendar-check':
    case 'reminders-check':
      return {
        domain, phase: 'check', title,
        primary: `Check ${nativeApp}`, secondary: 'It may have changed. Do not retry.',
        hint: returnHint,
      };
    case 'calendar-cancelled':
    case 'calendar-not-saved':
    case 'reminders-cancelled':
    case 'reminders-not-saved':
      return {
        domain,
        phase: state.endsWith('cancelled') ? 'cancelled' : 'not_saved',
        title,
        primary: state.endsWith('cancelled') ? 'Cancelled' : 'Not saved',
        secondary: `No ${nativeApp.toLowerCase()} item was changed.`,
        hint: returnHint,
      };
    case 'reminders-completed':
      return {
        domain, phase: 'completed', title,
        primary: 'Completed and verified', secondary: 'Reminders read-back matched', hint: returnHint,
      };
    case 'reminders-due':
      return {
        domain, phase: 'due', title,
        primary: 'Due now', secondary: 'This reminder is still incomplete.',
        hint: 'tap: complete · 2x tap: Reminders',
      };
  }
}

void boot().catch((err) => {
  // Keep recovery readable on a phone, without presenting disconnected
  // controls as usable or dumping native error details into the page.
  console.error('[joat] boot failed', err);
  setPanel('p-status', 'Could not start');
  setPanel('p-link', 'Even Hub initialization incomplete');
  setPanel('p-recovery', 'Close and reopen JOAT in Even Hub. Check that your glasses are connected in the Even app. If this repeats, reopen the JOAT Mac app and check its connection status.');
  document.querySelectorAll<HTMLButtonElement | HTMLSelectElement>('#panel button, #panel select')
    .forEach((control) => { control.disabled = true; });
});
