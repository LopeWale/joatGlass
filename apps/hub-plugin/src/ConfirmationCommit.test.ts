import { describe, expect, it, vi } from 'vitest';

import {
  CONFIRMATION_DECISION_WINDOW_MS,
  CONFIRMATION_DISMISSAL_BUDGET_MS,
  MESSAGE_CONFIRMATION_DISMISSAL_BUDGET_MS,
  buildConfirmationRetry,
  confirmationDecisionWindowMs,
  deliverAfterConfirmationDismissal,
  onDemandHoldUplinkAction,
} from './ConfirmationCommit';

describe('deliverAfterConfirmationDismissal', () => {
  it('does not release a safe write until the confirmation has painted its dismissal', async () => {
    let resolveDismiss: ((value: boolean) => void) | undefined;
    const dismiss = vi.fn(() => new Promise<boolean>((resolve) => {
      resolveDismiss = resolve;
    }));
    const deliver = vi.fn();

    const settled = deliverAfterConfirmationDismissal({
      accepted: true,
      dismiss,
      isAborted: () => false,
      deliver,
    });

    expect(dismiss).toHaveBeenCalledOnce();
    expect(deliver).not.toHaveBeenCalled();
    resolveDismiss?.(true);

    await expect(settled).resolves.toBe(true);
    expect(deliver).toHaveBeenCalledOnce();
  });

  it('fails closed for a write when the exact confirmation cannot be dismissed', async () => {
    const deliver = vi.fn();

    await expect(deliverAfterConfirmationDismissal({
      accepted: true,
      dismiss: async () => false,
      isAborted: () => false,
      deliver,
    })).resolves.toBe(false);

    expect(deliver).not.toHaveBeenCalled();
  });

  it('delivers an explicit refusal even if dismissal fails, unless the generation is stale', async () => {
    const deliver = vi.fn();

    await expect(deliverAfterConfirmationDismissal({
      accepted: false,
      dismiss: async () => false,
      isAborted: () => false,
      deliver,
    })).resolves.toBe(true);
    await expect(deliverAfterConfirmationDismissal({
      accepted: false,
      dismiss: async () => true,
      isAborted: () => true,
      deliver,
    })).resolves.toBe(false);

    expect(deliver).toHaveBeenCalledOnce();
  });

  it('delivers a refusal after a dismissed-paint exception to retire the challenge', async () => {
    const deliver = vi.fn();

    await expect(deliverAfterConfirmationDismissal({
      accepted: false,
      dismiss: async () => { throw new Error('paint failed'); },
      isAborted: () => false,
      deliver,
    })).resolves.toBe(true);

    expect(deliver).toHaveBeenCalledOnce();
  });
});

describe('confirmationDecisionWindowMs', () => {
  const now = 1_700_000_000_000;

  it('gives Stage 2 review and confirmations up to 60 seconds instead of cutting off at 8 seconds', () => {
    expect(CONFIRMATION_DECISION_WINDOW_MS).toBe(60_000);
    expect(confirmationDecisionWindowMs(now + 70_000, now)).toBe(60_000);
    expect(confirmationDecisionWindowMs(now + 70_000, now, 'messages')).toBe(60_000);
    // Against a 20s phone challenge, Stage 2 messages review gets 18.5s (not 8s!),
    // while raster-capable confirmations reserve 4s dismissal budget (16s, not 8s!).
    expect(confirmationDecisionWindowMs(now + 20_000, now, 'messages'))
      .toBe(20_000 - MESSAGE_CONFIRMATION_DISMISSAL_BUDGET_MS);
    expect(confirmationDecisionWindowMs(now + 20_000, now))
      .toBe(20_000 - CONFIRMATION_DISMISSAL_BUDGET_MS);
  });

  it('shrinks the window so the tap and the dismissal still land before the Mac deadline', () => {
    // 9 s left on the Mac clock: 4 s is reserved for restoring the page
    // beneath the gate, so the wearer gets 5 s to decide.
    expect(confirmationDecisionWindowMs(now + 9_000, now)).toBe(9_000 - CONFIRMATION_DISMISSAL_BUDGET_MS);
  });

  it('never cancels a visible gate outright on a skewed phone clock', () => {
    expect(confirmationDecisionWindowMs(now - 60_000, now)).toBe(3_000);
    expect(confirmationDecisionWindowMs(now + 1_000, now)).toBe(3_000);
  });

  it('falls back to the full 60-second window without a usable deadline', () => {
    expect(confirmationDecisionWindowMs(undefined, now)).toBe(CONFIRMATION_DECISION_WINDOW_MS);
    expect(confirmationDecisionWindowMs(Number.NaN, now)).toBe(CONFIRMATION_DECISION_WINDOW_MS);
  });
});

describe('buildConfirmationRetry and onDemandHoldUplinkAction', () => {
  it('routes 2x-tap retry on voice-initiated messages/mail confirmations (no messageUIActionId) to message-retry uplink before declining', () => {
    const order: string[] = [];
    const retry = buildConfirmationRetry({
      actionId: 'phone-voice-42',
      diagnosticKind: 'messages',
      messageUIActionId: undefined,
      ownerCurrent: () => true,
      retryMessageUIAction: () => {
        order.push('ui-retry');
        return true;
      },
      sendVoiceMessageRetry: (id) => order.push(`voice-retry:${id}`),
      declineByTap: () => order.push('decline'),
    });

    expect(retry).toBeTypeOf('function');
    expect(retry?.()).toBe(true);
    expect(order).toEqual(['voice-retry:phone-voice-42', 'decline']);
  });

  it('keeps UI-bound messageUIActionId retry gated by retryMessageUIAction and omits non-message confirmations', () => {
    const order: string[] = [];
    const uiRetry = buildConfirmationRetry({
      actionId: 'phone-ui-1',
      diagnosticKind: 'messages',
      messageUIActionId: 'messages-ui-1',
      ownerCurrent: () => true,
      retryMessageUIAction: (id) => {
        order.push(`ui-retry:${id}`);
        return true;
      },
      sendVoiceMessageRetry: () => order.push('voice-retry'),
      declineByTap: () => order.push('decline'),
    });
    expect(uiRetry?.()).toBe(true);
    expect(order).toEqual(['ui-retry:messages-ui-1', 'decline']);

    expect(buildConfirmationRetry({
      actionId: 'phone-mcp-1',
      diagnosticKind: 'mcp',
      messageUIActionId: undefined,
      ownerCurrent: () => true,
      retryMessageUIAction: () => true,
      sendVoiceMessageRetry: () => {},
      declineByTap: () => {},
    })).toBeUndefined();
  });

  it('maps every on-demand overview hold phase (including menu/background cancel) to a matching uplink action', () => {
    expect(onDemandHoldUplinkAction('start')).toBe('ptt_start');
    expect(onDemandHoldUplinkAction('end')).toBe('ptt_end');
    expect(onDemandHoldUplinkAction('cancel')).toBe('ptt_cancel');
  });
});
