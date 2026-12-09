import { AudioInputSource } from '@evenrealities/even_hub_sdk';
import type { BridgeClient } from './BridgeClient';
import type { MacLink } from './MacLink';
import type { AudioStreamer } from './AudioStreamer';
import type { ImuMonitor } from './ImuMonitor';
import type { HudPresenter } from './HudPresenter';
import type { Settings } from './Settings';

/** Fields we track per onDeviceStatusChanged callback. All optional — older hosts omit them. */
interface Snapshot {
  sn?: string;
  battery?: number;
  wearing?: boolean;
  charging?: boolean;
  inCase?: boolean;
  connect: string;
}

/** Warn on the HUD when battery first drops to this level (percent), unless charging. */
const LOW_BATTERY_PCT = 15;

function extractSnTail(sn: string | undefined): string | undefined {
  if (typeof sn !== 'string') return undefined;
  const clean = sn.trim();
  return clean.length > 0 ? clean.slice(-4) : undefined;
}

function isLikelyRingSn(sn: string): boolean {
  const upper = sn.trim().toUpperCase();
  return upper.startsWith('R1') || upper.includes('RING') || upper.includes('_R1');
}

/**
 * SDK 0.0.16 `DeviceStatus.fromJson` coerces omitted `isWearing` -> `false`,
 * `batteryLevel` -> `0`, `isCharging` -> `false`, and `isInCase` -> `false`.
 * Treating that zero-placeholder as an actual `off-head` + `0%` battery reading
 * kills the G2 4-mic stream whenever an unpopulated status packet arrives.
 */
export function isUnpopulatedSdkDefaultStatus(status: {
  sn?: string;
  batteryLevel?: number;
  isWearing?: boolean;
  isCharging?: boolean;
  isInCase?: boolean;
  connectType?: string;
}): boolean {
  return status.batteryLevel === 0
    && status.isWearing === false
    && status.isCharging !== true
    && status.isInCase !== true;
}

/**
 * At boot, only skip opening the G2 microphone automatically when the glasses
 * are physically in the charging case or charging — never merely because G2's
 * temple capacitive sensor reports `isWearing: false` on the wearer's head.
 */
export function shouldSkipBootAutoMic(
  status?: { isWearing?: boolean; isInCase?: boolean; isCharging?: boolean } | null,
): boolean {
  return status?.isInCase === true || status?.isCharging === true;
}

/**
 * Owns the onDeviceStatusChanged subscription: relays every snapshot to the
 * Mac/iPhone brain, and applies the local policy that must NOT wait for a
 * round-trip.
 *
 * SDK 0.0.16 dispatches `onDeviceStatusChanged` for BOTH G2 glasses AND the
 * Even R1 smart ring without filtering `status.sn`, while `DeviceStatus.fromJson`
 * defaults omitted `isWearing` to `false` and `batteryLevel` to `0`. Filtering
 * non-glasses serial numbers prevents R1 ring connect/disconnect flaps near
 * AirPods or car Bluetooth from shutting off the G2 microphone or flashing
 * bogus 0% battery / "paused (glasses off)" states.
 */
export class DeviceMonitor {
  /** Battery feed for the plugin-owned status bar. */
  onBattery?: (level: number | undefined, charging: boolean) => void;
  /** Fired when a non-G2 Even accessory (e.g. R1 ring) reports status. */
  onAccessoryStatus?: (count: number, connect: string, snTail?: string) => void;
  private prev?: Snapshot;
  private glassesSn?: string;
  private readonly nonGlassesSns = new Set<string>();
  private lastInteractionAt = 0;
  private deferredDoffTimer?: ReturnType<typeof setTimeout>;
  private accessoryEventCount = 0;
  private warnedLowBattery = false;

  constructor(
    private readonly client: BridgeClient,
    private readonly link: MacLink,
    private readonly audio: AudioStreamer,
    private readonly imu: ImuMonitor,
    private readonly hud: HudPresenter,
    private readonly settings: Settings,
  ) {}

  setGlassesSn(sn: string | undefined, model?: string): void {
    const clean = typeof sn === 'string' ? sn.trim() : '';
    if (clean.length === 0 || clean === 'unknown') return;
    const normalizedModel = typeof model === 'string' ? model.trim().toLowerCase() : '';
    if (normalizedModel === 'ring1' || isLikelyRingSn(clean)) {
      this.nonGlassesSns.add(clean);
      if (this.prev?.sn === clean) {
        this.clearDeferredDoff();
        this.prev = undefined;
      }
      return;
    }
    this.glassesSn = clean;
    if (this.prev?.sn && this.prev.sn !== clean) {
      this.nonGlassesSns.add(this.prev.sn);
      this.clearDeferredDoff();
      this.prev = undefined;
    }
  }

  private clearDeferredDoff(): void {
    if (this.deferredDoffTimer !== undefined) {
      clearTimeout(this.deferredDoffTimer);
      this.deferredDoffTimer = undefined;
    }
  }

  isInCaseOrCharging(): boolean {
    return this.prev?.inCase === true || this.prev?.charging === true;
  }

  /**
   * Called on live G2 temple / R1 ring gestures: proves the wearer is actively
   * using the glasses out of the case and recovers the G2 mic under `auto`
   * resume if a transient capacitive `off-head` reading closed it.
   */
  noteWearerInteraction(): void {
    this.lastInteractionAt = Date.now();
    this.clearDeferredDoff();
    if (this.isInCaseOrCharging()) return;
    if (!this.audio.isOpen && this.settings.micMode !== 'on_demand' && this.settings.resumePolicy === 'auto') {
      this.onWorn();
    }
  }

  private isNonGlassesStatus(sn: string | undefined): boolean {
    if (typeof sn !== 'string' || sn.trim().length === 0) return false;
    const clean = sn.trim();
    if (this.nonGlassesSns.has(clean)) return true;
    if (this.glassesSn) return clean !== this.glassesSn;
    if (isLikelyRingSn(clean)) return true;
    if (this.prev?.sn && this.prev.wearing === true && clean !== this.prev.sn) return true;
    return false;
  }

  attach(): void {
    this.client.track(
      this.client.require().onDeviceStatusChanged((status) => {
        const rawSn = (status as { sn?: string }).sn;
        const rawInCase = (status as { isInCase?: boolean }).isInCase;
        const snTail = extractSnTail(rawSn);
        const nonGlasses = this.isNonGlassesStatus(rawSn);
        const unpopulatedDefault = isUnpopulatedSdkDefaultStatus({
          batteryLevel: status.batteryLevel,
          isWearing: status.isWearing,
          isCharging: status.isCharging,
          isInCase: rawInCase,
        });
        if (!nonGlasses && typeof rawSn === 'string' && rawSn.trim().length > 0 && status.isWearing === true && !this.glassesSn) {
          this.glassesSn = rawSn.trim();
        }
        const reportedBattery = unpopulatedDefault ? undefined : status.batteryLevel;
        const reportedWearing = unpopulatedDefault ? undefined : status.isWearing;
        const next: Snapshot = {
          ...(typeof rawSn === 'string' && rawSn.trim().length > 0 ? { sn: rawSn.trim() } : {}),
          ...(reportedBattery !== undefined
            ? { battery: reportedBattery }
            : (this.prev?.battery !== undefined ? { battery: this.prev.battery } : {})),
          ...(reportedWearing !== undefined
            ? { wearing: reportedWearing }
            : (this.prev?.wearing !== undefined ? { wearing: this.prev.wearing } : {})),
          charging: status.isCharging,
          ...(rawInCase !== undefined ? { inCase: rawInCase } : {}),
          connect: status.connectType,
        };
        this.link.send({
          kind: 'device',
          ...(reportedBattery !== undefined ? { battery: reportedBattery } : {}),
          ...(reportedWearing !== undefined ? { wearing: reportedWearing } : {}),
          ...(next.charging !== undefined ? { charging: next.charging } : {}),
          ...(next.inCase !== undefined ? { inCase: next.inCase } : {}),
          connect: next.connect,
          ...(snTail !== undefined ? {
            deviceRole: nonGlasses ? 'other' : 'glasses',
            snTail,
          } : {}),
        });
        if (nonGlasses) {
          this.accessoryEventCount += 1;
          this.onAccessoryStatus?.(this.accessoryEventCount, next.connect, snTail);
          return;
        }
        if (!unpopulatedDefault) {
          this.onBattery?.(reportedBattery, next.charging === true);
        }
        this.apply(this.prev, next);
        this.prev = next;
      }),
    );
  }

  private apply(prev: Snapshot | undefined, next: Snapshot): void {
    // Doff: stop the glasses mic immediately on genuine removal (`true -> false`)
    // or case/charging entry. Under `auto` resume, do not kill a boot-opened G2
    // mic on an initial persistent `isWearing: false` temple-sensor reading out
    // of the case, or mid-gesture when the wearer just touched the glasses.
    const becameNotWorn = prev?.wearing !== false && next.wearing === false;
    const enteredCaseWhileNotWorn = next.wearing === false
      && (
        (prev?.inCase !== true && next.inCase === true)
        || (prev?.charging !== true && next.charging === true)
      );
    if (becameNotWorn || enteredCaseWhileNotWorn) {
      const explicitRemoval = prev?.wearing === true || next.inCase === true || next.charging === true;
      const recentTouch = this.lastInteractionAt > 0
        && (Date.now() - this.lastInteractionAt) < 5_000
        && next.inCase !== true
        && next.charging !== true;
      const keepAutoOutOfCase = this.settings.resumePolicy === 'auto'
        && this.settings.micMode !== 'on_demand'
        && !explicitRemoval;
      if (!keepAutoOutOfCase) {
        if (!recentTouch) {
          this.clearDeferredDoff();
          void this.audio.stop();
          void this.hud.setStatus('JOAT · paused (glasses off)');
        } else {
          this.clearDeferredDoff();
          const remainingMs = Math.max(10, 5_000 - (Date.now() - this.lastInteractionAt));
          this.deferredDoffTimer = setTimeout(() => {
            this.deferredDoffTimer = undefined;
            if (this.prev?.wearing === false && (Date.now() - this.lastInteractionAt) >= 5_000) {
              void this.audio.stop();
              void this.hud.setStatus('JOAT · paused (glasses off)');
            }
          }, remainingMs);
        }
      }
    }

    if (next.wearing === true) {
      this.clearDeferredDoff();
    }

    if (prev?.wearing !== true && next.wearing === true) {
      this.onWorn();
    }

    // Battery: warn once per dip below the threshold; re-arm once recovered.
    const pct = next.battery;
    if (pct !== undefined) {
      if (pct <= LOW_BATTERY_PCT && next.charging !== true && !this.warnedLowBattery) {
        this.warnedLowBattery = true;
        void this.hud.setStatus(`JOAT · battery ${pct}%`);
      } else if ((pct > LOW_BATTERY_PCT || next.charging === true) && this.warnedLowBattery) {
        this.warnedLowBattery = false;
      }
    }
  }

  /**
   * Don (glasses back on). The mic is OFF here, because doff stopped it.
   * How it resumes is the wearer's choice (Settings, left-temple double-tap):
   *   auto    — start the glasses mic immediately;
   *   mac     — status line only; the Mac sees wearing=true from the relay
   *             and sends audio.control when its session logic wants ears;
   *   confirm — HUD prompt, resume only on nod / temple or ring tap (RULES.md
   *             consequential-action gate). Timeout or no answer = stay off.
   */
  private onWorn(): void {
    // Nothing to resume — e.g. the first status event after boot, where
    // main.ts already started the mic. Prompting to "resume" a live mic
    // would paint a lying status line on a privacy surface.
    if (this.audio.isOpen) return;
    if (this.settings.micMode === 'on_demand') {
      void this.hud.setStatus('JOAT · hold to talk');
      return;
    }
    const targetSource = this.settings.micMode === 'phone'
      ? AudioInputSource.Phone
      : AudioInputSource.Glasses;
    const activeLabel = targetSource === AudioInputSource.Phone
      ? 'JOAT · listening (phone mic)'
      : 'JOAT · listening';
    switch (this.settings.resumePolicy) {
      case 'auto':
        void this.audio.start(targetSource);
        void this.hud.setStatus(activeLabel);
        break;
      case 'mac':
        void this.hud.setStatus('JOAT · glasses on');
        break;
      case 'confirm': {
        const actionId = 'local:resume';
        const rendered = this.hud.showConfirmation('Resume listening?', actionId);
        this.imu.prepare(actionId, (accepted) => {
          void this.hud.dismissConfirmation(actionId);
          if (accepted) void this.audio.start(targetSource);
          void this.hud.setStatus(accepted ? activeLabel : 'JOAT · mic off');
        });
        void rendered.then(
          (ok) => {
            if (ok) this.imu.activate(actionId, 8000);
            else this.imu.cancel(actionId);
          },
          () => { this.imu.cancel(actionId); },
        );
        break;
      }
    }
  }
}
