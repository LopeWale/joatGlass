import { describe, expect, it, vi } from 'vitest';
import type { RebuildPageContainer, TextContainerUpgrade } from '@evenrealities/even_hub_sdk';
import type { BridgeClient } from './BridgeClient';
import { HudPageBuilder } from './HudPageBuilder';
import { HudPresenter, setNativeOverviewForTest } from './HudPresenter';
import type { HudVisualFrame } from './HudVisualSurface';

setNativeOverviewForTest(false);

/**
 * The wearer's words appear in the Messages reply card while they speak
 * (prompt.partial). They are display only, and a card that keeps its size
 * is upgraded in place rather than rebuilt.
 */
function rig() {
  const rebuilds: RebuildPageContainer[] = [];
  const upgrades: TextContainerUpgrade[] = [];
  const client = {
    require: () => ({
      rebuildPageContainer: vi.fn(async (page: RebuildPageContainer) => { rebuilds.push(page); return true; }),
      textContainerUpgrade: vi.fn(async (update: TextContainerUpgrade) => { upgrades.push(update); return true; }),
    }),
  } as unknown as BridgeClient;
  // A page replacement waits on `gate.current`, so a test can hold one.
  const gate = { current: Promise.resolve() };
  let replacing = false;
  const visual = {
    paint: vi.fn(async (_frame: HudVisualFrame) => true),
    paintExact: vi.fn(async (_frame: HudVisualFrame, current: () => boolean) => current()),
    forgetPage: vi.fn(),
    whenIdle: vi.fn(async () => true),
    withPageTransition: vi.fn(async (replace: () => Promise<boolean>) => {
      // The real guard: a second replacement while one runs is refused.
      if (replacing) return false;
      replacing = true;
      try { await gate.current; return await replace(); } finally { replacing = false; }
    }),
  };
  const hud = new HudPresenter(client, new HudPageBuilder(), visual);
  return { hud, rebuilds, upgrades, gate };
}

function last<T>(items: readonly T[]): T | undefined {
  return items[items.length - 1];
}

const QUESTION = 'What do you want to say back to Casey?';

function wearerWords(page: RebuildPageContainer | undefined): string | undefined {
  return page?.textObject?.find((text) => text.containerName === 'wearer-turns')?.content;
}

describe('HudPresenter reply card words so far', () => {
  it('shows the words as they are spoken, in place while the card keeps its size', async () => {
    const r = rig();
    expect(await r.hud.showPromptQuestion('p1', QUESTION, () => true, 'messages')).toBe(true);
    const opened = r.rebuilds.length;

    // The card opens with the working glyph on the wearer's row.
    expect(wearerWords(last(r.rebuilds))).toMatch(/\nYou: +[■□]/u);

    expect(await r.hud.showPromptPartial('p1', 'Running')).toBe(true);
    // The words take the glyph's row: same size, upgraded in place.
    expect(r.rebuilds).toHaveLength(opened);
    expect(last(r.upgrades)?.containerName).toBe('wearer-turns');
    expect(last(r.upgrades)?.content).toMatch(/\nYou: +Running$/u);

    expect(await r.hud.showPromptPartial('p1', 'Running late')).toBe(true);
    // Same size: only the words changed, upgraded in place.
    expect(r.rebuilds).toHaveLength(opened);
    expect(last(r.upgrades)?.containerName).toBe('wearer-turns');
    expect(last(r.upgrades)?.content).toContain('Running late');
  });

  it('a cancel during a growing partial waits for it, then restores the page beneath', async () => {
    // The page guard refuses a second replacement while one runs: a cancel
    // that did not wait for the partial's rebuild was refused and left the
    // cancelled card on the glass.
    const r = rig();
    await r.hud.showList(['1/1 · Casey', 'Casey: hi'], {
      title: 'MESSAGES · CONVERSATION', hint: 'tap: reply', selectable: true, nativeTextPage: true,
    });
    await r.hud.showPromptQuestion('p1', QUESTION, () => true, 'messages');
    let release: () => void = () => undefined;
    r.gate.current = new Promise<void>((resolve) => { release = resolve; });
    const partial = r.hud.showPromptPartial('p1', 'Running');  // grows the card: a rebuild, held
    await Promise.resolve();
    const dismissed = r.hud.dismissPromptQuestion('p1');
    let settled = false;
    void dismissed.then(() => { settled = true; });
    await new Promise((resolve) => setTimeout(resolve, 5));
    expect(settled).toBe(false);  // the cancel waits for the held rebuild
    release();
    expect(await partial).toBe(false);
    expect(await dismissed).toBe(true);
    const onGlass = last(r.rebuilds);
    expect(onGlass?.textObject?.some((text) => text.containerName === 'conversation')).toBe(false);
    expect(onGlass?.textObject?.some((text) => text.containerName === 'main')).toBe(true);
  });

  it('the consent card waits for the restore the answered question started, then shows', async () => {
    // Simulator, 2026-10-08: the wearer's words answered the question; its
    // cancel started restoring the thread, and the Mac's confirmation landed
    // while that restore ran. The guard refused the consent card, the hub
    // declined, and the Mac cancelled the draft: the card just went away.
    const r = rig();
    await r.hud.showList(['1/1 · Casey', 'Casey: hi'], {
      title: 'MESSAGES · CONVERSATION', hint: 'tap: reply', selectable: true, nativeTextPage: true,
    });
    await r.hud.showPromptQuestion('p1', QUESTION, () => true, 'messages');
    let release: () => void = () => undefined;
    r.gate.current = new Promise<void>((resolve) => { release = resolve; });
    const rebuildsBefore = r.rebuilds.length;
    const restored = r.hud.dismissPromptQuestion('p1');  // the restore, held
    // The restore is inside the page guard, waiting on the gate, before
    // the confirmation arrives (the order the simulator showed).
    await new Promise((resolve) => setTimeout(resolve, 5));
    expect(r.rebuilds).toHaveLength(rebuildsBefore);
    const consent = r.hud.showConfirmation('Send to Casey? “On my way.”', 'reply-consent', 'messages');
    await new Promise((resolve) => setTimeout(resolve, 5));
    release();
    await restored;  // superseded by the consent card: its own result is moot
    expect(await consent).toBe(true);
    // The consent card is what the glass shows, after the thread.
    const onGlass = last(r.rebuilds);
    expect(onGlass?.textObject?.find((text) => text.containerName === 'wearer-turns')?.content).toContain('On my way.');
  });

  it('supports capability prompts with live speech-in-text and search hint, while ignoring brainstorm/unbound partials', async () => {
    const r = rig();
    await r.hud.showPromptQuestion('p1', QUESTION, () => true, 'messages');
    expect(await r.hud.showPromptPartial('p2', 'Running')).toBe(false);
    expect(last(r.rebuilds)?.textObject?.find((t) => t.containerName === 'generation')?.content?.trim())
      .toBe('tap: review · 2x tap: cancel');

    const cap = rig();
    expect(await cap.hud.showPromptQuestion('q1', 'Where to?', () => true, 'capability')).toBe(true);
    expect(last(cap.rebuilds)?.textObject?.find((t) => t.containerName === 'generation')?.content?.trim())
      .toBe('tap: search · 2x tap: cancel');
    expect(await cap.hud.showPromptPartial('q1', 'Navy Pier')).toBe(true);
    expect(last(cap.upgrades)?.content).toContain('Navy Pier');

    const plain = rig();
    await plain.hud.showPromptQuestion('b1', 'What topic?', () => true, 'brainstorm');
    expect(await plain.hud.showPromptPartial('b1', 'Buy milk')).toBe(false);
  });

  it('paints only the newest words when several arrive during one paint', async () => {
    const r = rig();
    await r.hud.showPromptQuestion('p1', QUESTION, () => true, 'messages');
    const first = r.hud.showPromptPartial('p1', 'Run');
    void r.hud.showPromptPartial('p1', 'Running');
    void r.hud.showPromptPartial('p1', 'Running late, start');
    await first;
    await vi.waitFor(() => expect(
      wearerWords(last(r.rebuilds))?.includes('Running late, start')
        || last(r.upgrades)?.content?.includes('Running late, start'),
    ).toBe(true));
    const painted = [...r.rebuilds.map(wearerWords), ...r.upgrades.map((u) => u.content)];
    expect(painted.some((words) => words?.includes('Running') && !words.includes('late'))).toBe(false);
  });

  it('sends zero 900 ms BLE spinner textContainerUpgrade writes while Stage 1 waits for the wearer to speak', async () => {
    vi.useFakeTimers();
    try {
      const r = rig();
      expect(await r.hud.showPromptQuestion('p1', QUESTION, () => true, 'messages')).toBe(true);
      const openedRebuilds = r.rebuilds.length;
      expect(r.upgrades).toHaveLength(0);

      await vi.advanceTimersByTimeAsync(3_600);
      expect(r.upgrades).toHaveLength(0);
      expect(r.rebuilds).toHaveLength(openedRebuilds);
    } finally {
      vi.useRealTimers();
    }
  });
});
