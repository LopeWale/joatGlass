/**
 * A safe write must not race a confirmation surface off the wearer display.
 * The caller supplies the concrete transport so this helper remains free of
 * credentials and transport policy.
 */
export interface ConfirmationCommitBarrier {
  accepted: boolean;
  dismiss: () => Promise<boolean>;
  isAborted: () => boolean;
  deliver: () => void;
}

/**
 * Dismiss and paint the confirmation result before releasing the confirmed
 * action to the Mac. A failed dismissal is fail-closed for an acceptance: the
 * wearer never receives a write whose transition away from review could not
 * be rendered. A refusal is still delivered because it cannot write and must
 * retire the exact Mac-side challenge.
 */
export async function deliverAfterConfirmationDismissal(
  barrier: ConfirmationCommitBarrier,
): Promise<boolean> {
  let dismissed = false;
  try {
    dismissed = await barrier.dismiss();
  } catch (error) {
    if (barrier.accepted || barrier.isAborted()) throw error;
  }
  if (barrier.isAborted() || (barrier.accepted && !dismissed)) return false;
  barrier.deliver();
  return true;
}

export interface ConfirmationCancelTarget {
  actionId: string;
  imu: { disarm: (actionId: string) => boolean };
  hud: { dismissConfirmation: (id?: string) => Promise<boolean> };
  clearRetry: (actionId: string) => void;
}

/**
 * Tear down an active confirmation gate on brain-issued `confirm.cancel`
 * without emitting an uplink `confirm` verdict.
 */
export async function handleConfirmCancel(target: ConfirmationCancelTarget): Promise<boolean> {
  if (typeof target.actionId !== 'string' || target.actionId.length === 0) return false;
  target.clearRetry(target.actionId);
  target.imu.disarm(target.actionId);
  return target.hud.dismissConfirmation(target.actionId);
}

/**
 * The wearer's decision ceiling on a challenge once the Stage 2 review /
 * confirmation gate is visible (raised from 8 s to 60 s so multi-line message
 * and email drafts never auto-cancel while the wearer reads them on the lens).
 */
export const CONFIRMATION_DECISION_WINDOW_MS = 60_000;
/**
 * What the verdict still costs after the tap: an acceptance leaves the phone
 * only once the page beneath the gate is back (`deliverAfterConfirmationDismissal`),
 * and that restore is one firmware rebuild for a list or up to four image
 * tiles for a raster page.
 */
export const CONFIRMATION_DISMISSAL_BUDGET_MS = 4_000;
/** Stage 2 message/mail review cards restore in 1-2 fast firmware rebuilds. */
export const MESSAGE_CONFIRMATION_DISMISSAL_BUDGET_MS = 2_000;
const CONFIRMATION_DECISION_FLOOR_MS = 3_000;

/**
 * Fit the decision window inside the brain's own deadline while giving the
 * wearer up to 60 s (instead of 8 s) to read and confirm or 2x-tap retry.
 */
export function confirmationDecisionWindowMs(
  expiresAtMs: number | undefined,
  nowMs = Date.now(),
  diagnosticKind?: string,
): number {
  if (typeof expiresAtMs !== 'number' || !Number.isFinite(expiresAtMs)) return CONFIRMATION_DECISION_WINDOW_MS;
  const dismissalBudget = diagnosticKind === 'messages'
    ? MESSAGE_CONFIRMATION_DISMISSAL_BUDGET_MS
    : CONFIRMATION_DISMISSAL_BUDGET_MS;
  const remaining = expiresAtMs - nowMs - dismissalBudget;
  return Math.max(CONFIRMATION_DECISION_FLOOR_MS, Math.min(CONFIRMATION_DECISION_WINDOW_MS, remaining));
}

export interface ConfirmationRetryTarget {
  actionId: string;
  diagnosticKind: string | undefined;
  messageUIActionId: string | undefined;
  ownerCurrent: () => boolean;
  retryMessageUIAction: (messageUIActionId: string) => boolean;
  sendVoiceMessageRetry: (actionId: string) => void;
  declineByTap: () => void;
}

/**
 * Build the `2x tap: retry` handler for Stage 2 `messages` review cards,
 * supporting both surface-bound (`messageUIActionId`) and voice/tool-initiated
 * (`messageUIActionId === undefined`) text and email confirmations.
 */
export function buildConfirmationRetry(
  target: ConfirmationRetryTarget,
): (() => boolean) | undefined {
  if (target.diagnosticKind !== 'messages') return undefined;
  return () => {
    if (!target.ownerCurrent()) return false;
    if (target.messageUIActionId !== undefined) {
      if (!target.retryMessageUIAction(target.messageUIActionId)) return false;
    } else {
      target.sendVoiceMessageRetry(target.actionId);
    }
    target.declineByTap();
    return true;
  };
}

export type OnDemandHoldPhase = 'start' | 'end' | 'cancel';
export type OnDemandHoldUplinkAction = 'ptt_start' | 'ptt_end' | 'ptt_cancel';

export function onDemandHoldUplinkAction(phase: OnDemandHoldPhase): OnDemandHoldUplinkAction {
  if (phase === 'start') return 'ptt_start';
  if (phase === 'end') return 'ptt_end';
  return 'ptt_cancel';
}
