import {
  utf8ByteLength,
  validateEvenHubPageContainer,
  type RebuildPageContainer,
  type TextContainerUpgrade,
} from '@evenrealities/even_hub_sdk';
import { getTextWidth } from '@evenrealities/pretext';
import { describe, expect, it, vi } from 'vitest';
import type { BridgeClient } from './BridgeClient';
import { TEXT_CONTAINER_MAX_BYTES } from './FirmwareLimits';
import { containerLineCapacity, firmwareLineWidth } from './FirmwareText';
import { HudPageBuilder } from './HudPageBuilder';
import {
  NATIVE_TERMINAL_GEOMETRY,
  NativeTerminalContainer,
  NativeTerminalSurface,
  TERMINAL_WORKING_PULSES,
  formatTerminalRosterLine,
  formatToolLine,
  type NativeTerminalPage,
} from './NativeTerminalSurface';
import type { AgentTerminalHudModel, TerminalConversationMessage } from './types';

const builder = new HudPageBuilder();

function terminal(overrides: Partial<AgentTerminalHudModel> = {}): AgentTerminalHudModel {
  return {
    state: 'ready',
    focus: 'Claude · idle',
    lanes: ['Claude · idle', 'Codex · idle', 'Antigravity · idle'],
    activity: 'Ready',
    conversationId: 'claude-session-1',
    messages: [],
    ...overrides,
  };
}

function longTranscript(prefix: string): TerminalConversationMessage[] {
  return [{
    id: `${prefix}-answer`,
    role: 'assistant',
    text: Array.from({ length: 34 }, (_, index) => `${prefix} line ${index + 1}`).join('\n'),
  }];
}

function assertAlignedDualLayers(page: NativeTerminalPage): void {
  const cap = page.bodyLineCapacity;
  expect([3, 4, 5]).toContain(cap);
  expect(page.dimLines).toHaveLength(cap);
  expect(page.brightLines).toHaveLength(cap);
  expect(page.dimText.split('\n')).toHaveLength(cap);
  expect(page.brightText.split('\n')).toHaveLength(cap);
  for (let index = 0; index < cap; index += 1) {
    const dimRow = page.dimLines[index]!;
    const brightRow = page.brightLines[index]!;
    expect(dimRow.length).toBeGreaterThan(0);
    expect(brightRow.length).toBeGreaterThan(0);
    expect(dimRow !== ' ' && brightRow !== ' ').toBe(false);
    expect(firmwareLineWidth(dimRow)).toBeLessThanOrEqual(NATIVE_TERMINAL_GEOMETRY.bodyTextWidth);
    expect(firmwareLineWidth(brightRow)).toBeLessThanOrEqual(NATIVE_TERMINAL_GEOMETRY.bodyTextWidth);
    expect(getTextWidth(dimRow)).toBeLessThanOrEqual(NATIVE_TERMINAL_GEOMETRY.bodyTextWidth);
    expect(getTextWidth(brightRow)).toBeLessThanOrEqual(NATIVE_TERMINAL_GEOMETRY.bodyTextWidth);
  }
  for (const text of [
    page.headText,
    page.rosterText,
    page.podDimText,
    page.podBrightText,
    page.dimText,
    page.brightText,
    page.footText,
  ]) {
    expect(utf8ByteLength(text)).toBeLessThanOrEqual(TEXT_CONTAINER_MAX_BYTES);
  }
}

interface RigOptions {
  upgrade?: (update: TextContainerUpgrade) => Promise<boolean>;
  imageHeader?: () => boolean;
}

function rig(options: RigOptions = {}) {
  const pages: NativeTerminalPage[] = [];
  const rebuilds: RebuildPageContainer[] = [];
  const upgrades: TextContainerUpgrade[] = [];
  const imageWrites = vi.fn(async () => 'success');
  const textContainerUpgrade = vi.fn(async (update: TextContainerUpgrade) => {
    upgrades.push(update);
    return options.upgrade ? options.upgrade(update) : true;
  });
  const client = {
    require: () => ({ textContainerUpgrade, updateImageRawData: imageWrites }),
  } as unknown as Pick<BridgeClient, 'require'>;
  const replacePage = vi.fn(async (page: RebuildPageContainer) => {
    rebuilds.push(page);
    return true;
  });
  const surface = new NativeTerminalSurface(
    client,
    (page) => {
      pages.push({ ...page, dimLines: [...page.dimLines], brightLines: [...page.brightLines] });
      return builder.nativeTerminalLayout(page);
    },
    replacePage,
    { imageHeader: options.imageHeader },
  );
  return { surface, pages, rebuilds, upgrades, imageWrites, textContainerUpgrade, replacePage };
}

describe('NativeTerminalSurface 8-container stacked command deck & cockpit telemetry HUD', () => {
  it('mounts the hardware-valid 8-container layout with exact 27px LVGL line capacities and <= 10 menu items', async () => {
    expect(NativeTerminalContainer.Roster.id).toBe(32);
    expect(formatToolLine('⏺ run_command: git status')).toBe('>> run_command · git status');
    const { surface, rebuilds, upgrades, imageWrites } = rig();

    expect(await surface.present(terminal({
      workspace: 'joatGlass',
      supportsSessionMenu: true,
    }), '3:45 · CLAUDE · ● · ▇')).toBe(true);
    expect(rebuilds).toHaveLength(1);
    expect(upgrades).toHaveLength(0);
    expect(imageWrites).not.toHaveBeenCalled();

    const mounted = rebuilds[0]!;
    expect(validateEvenHubPageContainer(mounted)).toEqual({ valid: true });
    expect(mounted.containerTotalNum).toBe(8);
    expect(mounted.textObject).toHaveLength(8);
    expect(mounted.imageObject ?? []).toHaveLength(0);
    expect(mounted.listObject ?? []).toHaveLength(0);
    expect(mounted.textObject?.map((item) => item.containerName)).toEqual([
      'terminal-head',
      'terminal-roster',
      'terminal-pod-dim',
      'terminal-pod-bright',
      'terminal-card',
      'terminal-dim',
      'terminal-bright',
      'terminal-foot',
    ]);
    expect(mounted.textObject?.filter((item) => item.isEventCapture === 1).map((item) => item.containerName))
      .toEqual(['terminal-card']);

    // Tap-and-hold menuLead has the 2 non-focused CLI agents + "+ New session" (3 + 7 = 10 <= 10 cap)
    const menuItems = mounted.menuObject?.menuItems ?? [];
    expect(menuItems.length).toBeLessThanOrEqual(10);
    expect(menuItems.slice(0, 3).map((m) => m.itemName)).toEqual([
      'Switch: Codex',
      'Switch: Antigravity',
      '+ New session',
    ]);

    const byName = (name: string) => mounted.textObject?.find((item) => item.containerName === name)!;
    expect(containerLineCapacity(byName('terminal-head').height!, byName('terminal-head').paddingLength ?? 0, byName('terminal-head').borderWidth ?? 0)).toBeGreaterThanOrEqual(1);
    expect(containerLineCapacity(byName('terminal-roster').height!, byName('terminal-roster').paddingLength ?? 0, byName('terminal-roster').borderWidth ?? 0)).toBeGreaterThanOrEqual(1);
    expect(containerLineCapacity(byName('terminal-pod-dim').height!, byName('terminal-pod-dim').paddingLength ?? 0, byName('terminal-pod-dim').borderWidth ?? 0)).toBe(1);
    expect(containerLineCapacity(byName('terminal-pod-bright').height!, 0, 0)).toBe(1);
    expect(containerLineCapacity(byName('terminal-dim').height!, 0, 0)).toBe(5);
    expect(containerLineCapacity(byName('terminal-bright').height!, 0, 0)).toBe(5);
    expect(containerLineCapacity(byName('terminal-foot').height!, byName('terminal-foot').paddingLength ?? 0, 0)).toBeGreaterThanOrEqual(1);

    const initial = surface.renderedPage()!;
    assertAlignedDualLayers(initial);
    expect(initial.podTier).toBe('compact');
    expect(initial.bodyLineCapacity).toBe(5);
    expect(initial.headText).toBe('3:45 · CLAUDE · ● · ▇');
    expect(initial.rosterText).toContain('● CLAUDE');
    expect(initial.rosterText).toContain('[joatGlass]');
    expect(initial.podDimText).toContain('● READY');
    expect(initial.podBrightText).toBe(' ');
    expect(initial.dimLines[0]).toBe('Tap to speak to Claude.');
    expect(initial.footText).toContain('tap: speak');
  });

  it('shows unmistakable 2-line WORKING telemetry pod (never discarding activity when messages > 0) and upgrades within working tier', async () => {
    const { surface, rebuilds, upgrades } = rig();

    expect(await surface.present(terminal({
      state: 'running',
      focus: 'Claude · running',
      workspace: 'joatGlass',
      activity: '⏺ Bash(pytest tests/unit -q)',
      messages: [
        { id: 'u1', role: 'user', text: 'Research the BLE audio re-arm bug and run tests' },
      ],
    }))).toBe(true);
    expect(rebuilds).toHaveLength(1);

    const workingPage = surface.renderedPage()!;
    assertAlignedDualLayers(workingPage);
    expect(workingPage.podTier).toBe('working');
    expect(workingPage.bodyLineCapacity).toBe(4);
    expect(workingPage.podBrightText).toContain('WORKING · 00:00');
    expect(workingPage.podBrightText).toMatch(/[■□]/);
    expect(workingPage.podBrightText).toMatch(/[━─]/);
    // Activity / active tool step is NEVER thrown away when messages.length > 0!
    expect(workingPage.podDimText).toContain('» Bash · pytest tests/unit -q');

    // Review Focus #2: even when activity is generic "Ready" during running, line 2 falls back to Executing on Mac…
    upgrades.length = 0;
    expect(await surface.present(terminal({
      state: 'running',
      focus: 'Claude · running',
      workspace: 'joatGlass',
      activity: 'Ready',
      messages: [
        { id: 'u1', role: 'user', text: 'Research the BLE audio re-arm bug and run tests' },
        { id: 'a1', role: 'assistant', text: 'Found silent-stream refusal leaving flushTimer dead.' },
      ],
    }))).toBe(true);
    // Staying inside podTier === 'working' performs ZERO page rebuilds!
    expect(rebuilds).toHaveLength(1);
    expect(upgrades.length).toBeGreaterThan(0);
    const updatedWorking = surface.renderedPage()!;
    expect(updatedWorking.podDimText).toContain('» Executing on Mac…');
    expect(updatedWorking.brightText).toContain('Found silent-stream refusal');
  });

  it('cycles verified 20px G2 block pulses and MM:SS clock on tick() and shows single-layer DONE summary on completion', async () => {
    vi.useFakeTimers({ now: 2_000_000 });
    try {
      const { surface, rebuilds, upgrades } = rig();
      expect(await surface.present(terminal({
        focus: 'Codex · working',
        state: 'running',
        messages: [{ id: 'm1', role: 'user', text: 'Run unit tests.' }],
      }))).toBe(true);
      expect(surface.isThinking()).toBe(true);
      expect(rebuilds).toHaveLength(1);

      const seenPulses = new Set<string>();
      for (let step = 1; step <= 4; step += 1) {
        vi.setSystemTime(2_000_000 + step * 1000);
        upgrades.length = 0;
        expect(surface.tick()).toBe(true);
        await surface.whenIdle();
        expect(rebuilds).toHaveLength(1);
        const page = surface.renderedPage()!;
        // Zero missing 4px glyphs ('◐', '◓', '◑', '◒') anywhere!
        expect(page.podBrightText + page.footText).not.toMatch(/[◐◓◑◒]/u);
        for (const pulse of TERMINAL_WORKING_PULSES) {
          if (page.podBrightText.includes(pulse)) seenPulses.add(pulse);
        }
      }
      expect(seenPulses.size).toBe(TERMINAL_WORKING_PULSES.length);
      expect(surface.renderedPage()!.podBrightText).toContain('WORKING · 00:04');

      // Completing the turn transitions working -> compact (1 rebuild) with single-layer DONE summary!
      vi.setSystemTime(2_019_000);
      expect(await surface.present(terminal({
        focus: 'Codex · settled',
        state: 'settled',
        messages: [
          { id: 'm1', role: 'user', text: 'Run unit tests.' },
          { id: 'a1', role: 'assistant', text: '⏺ Bash(vitest run)\n⏺ read_file: package.json\nAll 42 tests passed.' },
        ],
      }))).toBe(true);
      expect(rebuilds).toHaveLength(2);
      const donePage = surface.renderedPage()!;
      expect(donePage.podTier).toBe('compact');
      expect(donePage.bodyLineCapacity).toBe(5);
      // Single-layer justified line on PodBright (PodDim === ' ') so LVGL never strips leading spaces!
      expect(donePage.podBrightText).toContain('● DONE in 00:19');
      expect(donePage.podBrightText).toContain('2 tools');
      expect(donePage.podDimText).toBe(' ');
    } finally {
      vi.useRealTimers();
    }
  });

  it('renders a real 4-sided LVGL approval pod (borderWidth: 2, zero 3-sided Unicode ╭──╮) and caps 500-char UTF-8 summaries', async () => {
    const { surface, rebuilds } = rig();
    const emojiSummary = `mcp · publish.joatlabs.dev / create_post · Title: “Edge Voice UX — Café & Résumé” ${'detail '.repeat(80)}`;
    expect(await surface.present(terminal({
      state: 'ready',
      approvals: 1,
      messages: [
        { id: 'u1', role: 'user', text: 'Publish the Q4 research brief to JoatLabs' },
        { id: 'a1', role: 'assistant', text: 'Drafted 420-word brief and verified links.' },
        { id: 's1', role: 'status', text: `[approval] ${emojiSummary}` },
      ],
    }))).toBe(true);
    expect(rebuilds).toHaveLength(1);

    const mounted = rebuilds[0]!;
    const podContainer = mounted.textObject?.find((c) => c.containerName === 'terminal-pod-dim')!;
    expect(podContainer.borderWidth).toBe(2);

    const page = surface.renderedPage()!;
    assertAlignedDualLayers(page);
    expect(page.podTier).toBe('expanded');
    expect(page.bodyLineCapacity).toBe(3);
    expect(page.podBrightText).toContain('◆ APPROVE TOOL');
    expect(page.podBrightText).toContain('TAP: ALLOW');
    expect(page.podBrightText + page.podDimText).toContain('publish.joatlabs.dev');
    // Zero 3-sided ASCII/Unicode box hacks anywhere on the page!
    expect(page.brightText + page.podBrightText + page.podDimText).not.toMatch(/[╭╮╰╯│]/u);
    expect(page.footText).toContain('tap: approve · swipe: deny');
    expect(surface.scroll('up')).toBe(false);
  });

  it('streams inline voice dictation inside the expanded pod while keeping recent context visible below', async () => {
    const { surface, rebuilds } = rig();
    expect(await surface.present(terminal({
      focus: 'Antigravity · ready',
      messages: [
        { id: 'u1', role: 'user', text: 'Previous prompt' },
        { id: 'a1', role: 'assistant', text: 'Previous assistant answer.' },
      ],
    }))).toBe(true);
    expect(rebuilds).toHaveLength(1);

    expect(await surface.showPrompt('p_voice', 'Speak to Antigravity.', () => true)).toBe(true);
    // compact -> expanded rebuilds once to open the 3-line listening pod
    expect(rebuilds).toHaveLength(2);
    let page = surface.renderedPage()!;
    assertAlignedDualLayers(page);
    expect(page.podTier).toBe('expanded');
    expect(page.podBrightText).toContain('● LISTENING');
    expect(page.podDimText).toContain('Speak instruction for Antigravity');
    expect(page.footText).toBe('● Listening · tap: done · 2x: cancel');

    // Streaming spoken partials upgrades in place (ZERO extra rebuilds!)
    const longSpeech = Array.from({ length: 18 }, (_, i) => `word${i + 1} checking files`).join(' ');
    expect(await surface.showPromptPartial('p_voice', longSpeech)).toBe(true);
    expect(rebuilds).toHaveLength(2);
    page = surface.renderedPage()!;
    expect(page.podBrightText).toContain('word18');
    expect(page.brightText + page.dimText).toContain('Previous assistant answer.');

    expect(await surface.showPromptTranscribing('p_voice')).toBe(true);
    expect(rebuilds).toHaveLength(2);
    page = surface.renderedPage()!;
    expect(page.podBrightText).toContain('TRANSCRIBING');
    expect(page.footText).toBe('■ ■ □ Transcribing… · 2x: cancel');
    expect(page.footText).not.toMatch(/[◐◓◑◒]/u);

    expect(await surface.dismissPrompt('p_voice')).toBe(true);
    expect(rebuilds).toHaveLength(3); // expanded -> compact
    expect(surface.renderedPage()!.podTier).toBe('compact');
  });

  it('bounds RosterBar width under heavy 3-agent + long workspace load and rebuilds menuObject when focused CLI agent switches', async () => {
    const line = formatTerminalRosterLine(terminal({
      focus: 'Antigravity · running',
      workspace: 'my-super-long-enterprise-monorepo',
      lanesDetail: [
        { key: 'claude', label: 'Claude', state: 'approval', approvals: 2 },
        { key: 'codex', label: 'Codex', state: 'running' },
        { key: 'antigravity', label: 'Antigravity', state: 'running' },
      ],
    }), false);
    expect(firmwareLineWidth(line)).toBeLessThanOrEqual(NATIVE_TERMINAL_GEOMETRY.rosterTextWidth);
    expect(getTextWidth(line)).toBeLessThanOrEqual(NATIVE_TERMINAL_GEOMETRY.rosterTextWidth);

    const { surface, rebuilds } = rig();
    expect(await surface.present(terminal({
      focus: 'Claude · ready',
      supportsSessionMenu: true,
    }))).toBe(true);
    expect(rebuilds).toHaveLength(1);
    expect(rebuilds[0]!.menuObject?.menuItems?.[0]?.itemName).toBe('Switch: Codex');

    // Switching in-place to Codex (also compact tier!) MUST rebuild so menuObject offers 'Switch: Claude'!
    expect(await surface.present(terminal({
      focus: 'Codex · ready',
      conversationId: 'codex-session-1',
      supportsSessionMenu: true,
    }))).toBe(true);
    expect(rebuilds).toHaveLength(2);
    expect(rebuilds[1]!.menuObject?.menuItems?.[0]?.itemName).toBe('Switch: Claude');
  });

  it('aligns dual layers, strips model IDs/markdown/backticks, supports scrollback, and coalesces serial upgrades', async () => {
    const { surface } = rig();
    expect(await surface.present(
      terminal({
        focus: 'claude-sonnet-4-5 · settled',
        state: 'settled',
        messages: [
          { id: 'u1', role: 'user', text: 'Check pyproject and branch' },
          { id: 's1', role: 'status', text: "[approval] run_command: git status — say 'terminal approve'" },
          { id: 'a1', role: 'assistant', text: '⏺ run_command: git rev-parse --abbrev-ref HEAD\nThe name in [pyproject.toml](file:///Users/test/pyproject.toml) is `joat-g2` on branch `main`.' },
        ],
      }),
      '3:45 · claude-sonnet-4-5 · ● · ▇',
    )).toBe(true);
    const page = surface.renderedPage()!;
    assertAlignedDualLayers(page);
    expect(page.headText).not.toMatch(/claude-sonnet/i);
    expect(page.dimText).not.toContain('[approval]');
    expect(page.dimText).toContain('>> run_command · git rev-parse --abbrev-ref HEAD');
    expect(page.brightText).toContain('The name in pyproject.toml is joat-g2 on branch main.');

    // Scrollback & semantic reading anchor preservation
    const longClaude = terminal({
      focus: 'Claude · settled',
      state: 'settled',
      conversationId: 'claude-long',
      messages: longTranscript('Claude'),
    });
    expect(await surface.present(longClaude)).toBe(true);
    expect(surface.renderedPage()!.older).toBeGreaterThan(0);
    expect(surface.renderedPage()!.podDimText).toContain('older');
    expect(surface.scroll('up')).toBe(true);
    await surface.whenIdle();
    expect(surface.renderedPage()!.newer).toBeGreaterThan(0);
    expect(surface.renderedPage()!.footText).toContain('newer');
  });

  it('clears prior DONE duration and restores auto-follow when a session resets to empty messages', async () => {
    vi.useFakeTimers({ now: 2_000_000 });
    try {
      const { surface } = rig();
      expect(await surface.present(terminal({
        state: 'running',
        focus: 'Claude · running',
        conversationId: 'claude-session',
        messages: [{ id: 'u1', role: 'user', text: 'First task' }],
      }))).toBe(true);
      await vi.advanceTimersByTimeAsync(4_000);
      expect(await surface.present(terminal({
        state: 'ready',
        focus: 'Claude · ready',
        conversationId: 'claude-session',
        messages: longTranscript('Claude'),
      }))).toBe(true);
      expect(surface.renderedPage()!.podBrightText).toContain('● DONE in 00:04');

      // Scroll up so follow === false
      expect(surface.scroll('up')).toBe(true);
      await surface.whenIdle();
      expect(surface.renderedPage()!.newer).toBeGreaterThan(0);

      // Reset to an empty new session (even if conversationId was reused!)
      expect(await surface.present(terminal({
        state: 'ready',
        focus: 'Claude · ready',
        conversationId: 'claude-session',
        messages: [],
      }))).toBe(true);
      expect(surface.renderedPage()!.podBrightText).not.toContain('DONE in');
      expect(surface.renderedPage()!.podDimText).toContain('● READY');

      // Subsequent multi-line output in the new session MUST auto-follow (newer === 0)!
      expect(await surface.present(terminal({
        state: 'ready',
        focus: 'Claude · ready',
        conversationId: 'claude-session',
        messages: longTranscript('NewSession'),
      }))).toBe(true);
      expect(surface.renderedPage()!.newer).toBe(0);
    } finally {
      vi.useRealTimers();
    }
  });
});
