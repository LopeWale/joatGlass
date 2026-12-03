import { describe, expect, it } from 'vitest';
import { validateEvenHubPageContainer } from '@evenrealities/even_hub_sdk';
import { HudPageBuilder } from './HudPageBuilder';
import {
  composeTerminalPickerCard,
  hasTerminalPickerCard,
  withTerminalPickerCard,
} from './TerminalPickerCard';
import { REMINDER_LIST } from './ReminderCard';
import {
  TerminalPickerBrightId,
  TerminalPickerDimId,
  TerminalPickerFrameId,
} from './types';

describe('TerminalPickerCard split fleet & session picker layout', () => {
  const builder = new HudPageBuilder();

  it('composes a Fleet summary card from AGENT TERMINAL rows and mounts <= 8 text containers', () => {
    const card = composeTerminalPickerCard('AGENT TERMINAL', [
      'Claude Code · running · Auditing BLE',
      'Codex · ready',
      'Antigravity · approval needed',
    ]);
    expect(card).toBeDefined();
    expect(card?.mode).toBe('fleet');
    expect(card?.bright).toContain('MAC FLEET');
    expect(card?.dim).toContain('Working');
    expect(card?.dim).toContain('Approval');

    const base = builder.listLayout(
      ['Claude Code · running · Auditing BLE', 'Codex · ready', 'Antigravity · approval needed'],
      { title: 'AGENT TERMINAL', hint: 'tap: choose agent · 2x tap: back' },
    );
    const split = withTerminalPickerCard(base, card!);
    expect(validateEvenHubPageContainer(split)).toEqual({ valid: true });
    expect(hasTerminalPickerCard(split)).toBe(true);
    expect((split.textObject ?? []).length).toBeLessThanOrEqual(8);
    expect(split.listObject?.[0]?.xPosition).toBe(REMINDER_LIST.x);
    expect(split.listObject?.[0]?.width).toBe(REMINDER_LIST.width);
    expect(split.textObject?.find((c) => c.containerID === TerminalPickerFrameId)?.borderWidth).toBe(1);
    expect(split.textObject?.find((c) => c.containerID === TerminalPickerDimId)?.content).toContain('Working');
    expect(split.textObject?.find((c) => c.containerID === TerminalPickerBrightId)?.content).toContain('MAC FLEET');
  });

  it('composes an Agent session summary card on AGENT TERMINAL · <LANE> and honors explicit payloads', () => {
    const explicit = composeTerminalPickerCard(
      'AGENT TERMINAL · CLAUDE',
      ['Active · Fix mic rollover', '+ New session', 'Refactor router'],
      {
        mode: 'agent',
        bright: 'CLAUDE CODE\n \n● WORKING',
        dim: ' \n[joatGlass]\n \n2 saved sessions\nActive: Fix mic rollover',
      },
    );
    expect(explicit?.bright).toContain('CLAUDE CODE');
    expect(explicit?.dim).toContain('[joatGlass]');

    // Non-terminal lists return undefined
    expect(composeTerminalPickerCard('MESSAGES', ['Alex · Hey'])).toBeUndefined();
  });
});
