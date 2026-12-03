import { describe, expect, it, vi } from 'vitest';
import type { RebuildPageContainer, TextContainerUpgrade } from '@evenrealities/even_hub_sdk';
import type { BridgeClient } from './BridgeClient';
import { HudPageBuilder, READER_TEXT_PAGE } from './HudPageBuilder';
import { HudPresenter, setNativeOverviewForTest } from './HudPresenter';
import type { HudVisualFrame } from './HudVisualSurface';
import {
  QUICKNOTES_ADD_MENU_ID,
  QUICKNOTES_CUES_MENU_ID,
  QUICKNOTES_PREP_MENU_ID,
  QUICKNOTES_REMINDERS_MENU_ID,
  QUICKNOTES_UNDO_MENU_ID,
  type ProductivityHudModel,
} from './types';

// These tests pin the IMAGE overview (VITE_NATIVE_OVERVIEW=0). The text
// overview, which is Home by default, has its own: HudPresenter.textOverview.test.ts.
setNativeOverviewForTest(false);

/**
 * Receipts, outcome strips and productivity pages over a page the firmware
 * owns. Before: a receipt over a firmware list rebuilt the four image
 * containers and repainted the list as pixels under a two-tile strip; over a
 * text page it painted nothing at all; a productivity page was four tiles;
 * and Home from a text page never redrew the glass. Now each is one
 * firmware page, and the retained page comes back as the page it was.
 */
function rig() {
  const operations: string[] = [];
  const rebuilds: RebuildPageContainer[] = [];
  const client = {
    require: () => ({
      rebuildPageContainer: vi.fn(async (page: RebuildPageContainer) => {
        operations.push(`rebuild:${page.imageObject?.length ?? 0}:${page.textObject?.length ?? 0}:${page.listObject?.length ?? 0}`);
        rebuilds.push(page);
        return true;
      }),
      textContainerUpgrade: vi.fn(async (update: TextContainerUpgrade) => {
        operations.push(`upgrade:${update.containerName ?? update.containerID}`);
        return true;
      }),
    }),
  } as unknown as BridgeClient;
  const frames: HudVisualFrame[] = [];
  const visual = {
    paint: vi.fn(async (frame: HudVisualFrame) => { operations.push(`visual:${frame.kind}`); frames.push(frame); return true; }),
    paintExact: vi.fn(async (frame: HudVisualFrame, current: () => boolean) => {
      if (!current()) return false;
      operations.push(`exact:${frame.kind}`); frames.push(frame); return true;
    }),
    forgetPage: vi.fn(() => operations.push('forget')),
    whenIdle: vi.fn(async () => true),
    withPageTransition: vi.fn(async (replace: () => Promise<boolean>) => replace()),
  };
  const hud = new HudPresenter(client, new HudPageBuilder(), visual);
  // `forget` is the page cache being dropped around a page swap; it is not a write.
  const writes = () => operations.filter((operation) => operation !== 'forget');
  const reset = () => { operations.length = 0; };
  return { hud, operations, writes, reset, rebuilds, frames, visual };
}

function main(page: RebuildPageContainer | undefined): string | undefined {
  return page?.textObject?.find((container) => container.containerName === 'main')?.content;
}

const due: ProductivityHudModel = {
  domain: 'reminders', phase: 'due', title: 'Buy filters',
  primary: 'Due now', secondary: 'This reminder is still incomplete.', hint: '2x tap: Planning',
};
const saved: ProductivityHudModel = {
  domain: 'reminders', phase: 'saved', title: 'Buy filters',
  primary: 'Saved', secondary: 'Reminders read-back matched', hint: '2x tap: Planning',
};

describe('a receipt over a firmware page', () => {
  it('is one firmware page and returns the list as a firmware list', async () => {
    const r = rig();
    expect(await r.hud.showList(['row one', 'row two'], { title: 'ACTIVITY', hint: 'tap: read', nativeFirmwareList: true })).toBe(true);
    r.reset();
    expect(await r.hud.showAssistantOverlay('Noted.', false, true, 'receipt')).toBe(true);
    // No image containers were recreated and no tile was painted.
    expect(r.writes()).toEqual(['rebuild:0:3:0']);
    expect(main(r.rebuilds[r.rebuilds.length - 1])).toBe('Noted.');
    r.reset();
    expect(await r.hud.dismissAssistantOverlay()).toBe(true);
    expect(r.writes()).toEqual(['rebuild:0:2:1']);
    expect(r.frames).toEqual([]);
  });

  it('settles on its own when the Mac asks, back to a text page', async () => {
    vi.useFakeTimers();
    try {
      const r = rig();
      expect(await r.hud.showList(['A short note'], { title: 'QUICKNOTES · DETAIL', hint: '2x tap: back', nativeTextPage: true })).toBe(true);
      expect(await r.hud.showAssistantOverlay('Saved QuickNote: A short note', false, true, 'receipt')).toBe(true);
      expect(r.hud.settleAssistantOverlay(3_000)).toBe(true);
      r.reset();
      await vi.advanceTimersByTimeAsync(3_100);
      expect(r.writes()).toEqual(['rebuild:0:3:0']);
      expect(main(r.rebuilds[r.rebuilds.length - 1])).toBe('A short note');
      expect(r.frames).toEqual([]);
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('an outcome strip over a firmware list', () => {
  it('is one firmware page that returns the list after five seconds', async () => {
    vi.useFakeTimers();
    try {
      const r = rig();
      expect(await r.hud.showList(['[18:00] □ Buy filters'], { title: 'PLANNING', hint: 'tap: open', nativeFirmwareList: true })).toBe(true);
      r.reset();
      const visible = vi.fn();
      expect(await r.hud.showProductivity(saved, undefined, visible)).toBe(true);
      expect(visible).toHaveBeenCalledOnce();
      expect(r.writes()).toEqual(['rebuild:0:3:0']);
      expect(main(r.rebuilds[r.rebuilds.length - 1])).toBe('SAVED · Buy filters\nSaved');
      r.reset();
      await vi.advanceTimersByTimeAsync(5_100);
      expect(r.writes()).toEqual(['rebuild:0:2:1']);
      expect(r.frames).toEqual([]);
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('a productivity page under the transition barrier', () => {
  it('is a firmware text page, not four tiles', async () => {
    const r = rig();
    expect(await r.hud.showProductivity(due)).toBe(true);
    expect(r.writes()).toEqual(['rebuild:0:3:0']);
    expect(main(r.rebuilds[0])).toBe('Reminders · DUE NOW\nBuy filters\nDue now\nThis reminder is still incomplete.');
    expect(r.hud.isProductivityVisible(due)).toBe(true);
    expect(r.frames).toEqual([]);
  });

  it('gives way to Home with the image page recreated', async () => {
    const r = rig();
    expect(await r.hud.showProductivity(due)).toBe(true);
    r.reset();
    expect(await r.hud.showDefault()).toBe(true);
    expect(r.writes()[0]).toBe('rebuild:4:1:0');
    expect(r.frames.map((frame) => frame.kind)).toEqual(['overview']);
  });
});

describe('Home from a firmware text page', () => {
  it('recreates the image page and paints the overview', async () => {
    const r = rig();
    expect(await r.hud.showList(['➤ Navigate to a place'], { title: 'NAVIGATION', hint: 'tap: choose', nativeTextPage: true })).toBe(true);
    r.reset();
    expect(await r.hud.showDefault()).toBe(true);
    expect(r.writes()[0]).toBe('rebuild:4:1:0');
    expect(r.frames.map((frame) => frame.kind)).toEqual(['overview']);
  });

  it('presents a capability prompt card with live speech-in-text over a NAVIGATION firmware list and restores the list on cancel', async () => {
    const r = rig();
    expect(await r.hud.showList(['➤ Navigate to a place…', '➤ Home'], {
      title: 'NAVIGATION', hint: 'tap: choose · 2x tap: back', selectable: true, nativeFirmwareList: true,
    })).toBe(true);
    expect(r.writes()).toEqual(['rebuild:0:2:1']);
    r.reset();

    expect(await r.hud.showPromptQuestion('nav-q1', 'Where to?', () => true, 'capability')).toBe(true);
    const promptPage = r.rebuilds[r.rebuilds.length - 1];
    expect(promptPage?.textObject?.find((t) => t.containerName === 'generation')?.content?.trim())
      .toBe('tap: search · 2x tap: cancel');
    expect(await r.hud.showPromptPartial('nav-q1', 'Corner Bakery')).toBe(true);
    expect(r.writes()).toContain('upgrade:wearer-turns');

    r.reset();
    expect(await r.hud.dismissPromptQuestion('nav-q1')).toBe(true);
    expect(r.writes()).toEqual(['rebuild:0:2:1']);
  });
});

describe('navigation frames before the live map', () => {
  it('confirm-place, mode and preview are firmware text pages with in-place cursor moves', async () => {
    const r = rig();
    const destination = {
      view: 'destination' as const, primary: 'Central Library', secondary: '1.2 km away',
      hint: 'tap/say confirm · swipe retry', interaction: 'stationary' as const, options: [], selectedIndex: 0,
    };
    expect(await r.hud.showNavigation(destination)).toBe(true);
    expect(r.writes()).toEqual(['rebuild:0:3:0']);
    expect(main(r.rebuilds[0])).toContain('Central Library');
    r.reset();
    const mode = {
      view: 'mode' as const, primary: 'How are you travelling?', secondary: '',
      hint: 'tap choose · swipe select', interaction: 'stationary' as const,
      options: ['Walk', 'Cycle'], selectedIndex: 0,
    };
    expect(await r.hud.showNavigation(mode)).toBe(true);
    expect(r.writes()).toEqual(['upgrade:main', 'upgrade:hint']);
    r.reset();
    expect(await r.hud.showNavigation({ ...mode, selectedIndex: 1 })).toBe(true);
    expect(r.writes()).toEqual(['upgrade:main']);
    expect(r.frames).toEqual([]);
  });

  it('pairs left firmware guidance upgrades with a single right-pane schematic image when supported', async () => {
    const r = rig();
    const schematicPaints: unknown[] = [];
    Object.assign(r.visual, {
      canPaintNavigationSchematic: () => true,
      paintNavigationSchematic: vi.fn(async (view: unknown) => {
        schematicPaints.push(view);
        return true;
      }),
    });
    const routeMap = {
      geometry: [
        { latitude: 41.88435, longitude: -87.62955 },
        { latitude: 41.88435, longitude: -87.62436 },
      ],
      position: { latitude: 41.88435, longitude: -87.62800 },
      progressM: 100,
      maneuverAlongM: 420,
      maneuverLabel: 'N Michigan Ave',
    };
    const guidance1 = {
      view: 'guidance' as const, primary: 'Turn right', secondary: 'onto N Michigan Ave',
      hint: '2x tap: menu', interaction: 'none' as const, options: [], selectedIndex: 0,
      mode: 'walking' as const, maneuver: 'turn_right' as const, maneuverDistanceM: 90,
      remainingDistanceM: 350, etaMinutes: 5, map: routeMap,
    };
    expect(await r.hud.showNavigation(guidance1)).toBe(true);
    // Rebuilds once with 2 vector images (turn badge + right schematic) + 6 native text regions; zero 4-tile visual frames!
    expect(r.writes()).toEqual(['rebuild:2:6:0']);
    expect(r.frames).toEqual([]);

    r.reset();
    // Next GPS tick: maneuver distance updates in-place via firmware textContainerUpgrade; unchanged 0.2 mi pod is deduplicated!
    const guidance2 = { ...guidance1, maneuverDistanceM: 80, remainingDistanceM: 340 };
    expect(await r.hud.updateNavigation(guidance2)).toBe(true);
    expect(r.writes()).toEqual(['upgrade:main']);
    expect(r.frames).toEqual([]);

    r.reset();
    // Speed tick: live mph updates only the telemetry pod value container in-place!
    const guidance3 = { ...guidance2, speedMps: 5.36448 };
    expect(await r.hud.updateNavigation(guidance3)).toBe(true);
    expect(r.writes()).toEqual(['upgrade:nav-val']);
    expect(r.frames).toEqual([]);
  });
});

describe('the page of an open QuickNote — Even\'s "New note" (FEAT-002)', () => {
  const live = { title: 'QUICKNOTES · NEW NOTE', hint: '● REC 00:00 · tap: pause · left x2: finish', nativeTextPage: true };

  it('takes newer words as in-place upgrades, never a rebuilt page', async () => {
    const r = rig();
    expect(await r.hud.showList(['Listening…'], live)).toBe(true);
    expect(r.writes()).toEqual(['rebuild:0:3:0']);
    r.reset();

    expect(await r.hud.updateLiveTextPage(
      ['We can deliver on the 14th.\n', 'Great, book it.'],
      { ...live, hint: '● REC 00:05 · tap: pause · left x2: finish' },
    )).toBe(true);
    expect(r.writes()).toEqual(['upgrade:main', 'upgrade:hint']);

    r.reset();
    // Only the clock moved: one upgrade, of the footer.
    expect(await r.hud.updateLiveTextPage(
      ['We can deliver on the 14th.\n', 'Great, book it.'],
      { ...live, hint: '● REC 00:10 · tap: pause · left x2: finish' },
    )).toBe(true);
    expect(r.writes()).toEqual(['upgrade:hint']);
    expect(r.frames).toEqual([]);
  });

  it('declines when another page is on the glass, so the caller draws it', async () => {
    const r = rig();
    expect(await r.hud.showList(['A short note'], {
      title: 'QUICKNOTES · DETAIL', hint: '2x tap: back', nativeTextPage: true,
    })).toBe(true);
    r.reset();
    expect(await r.hud.updateLiveTextPage(['words'], live)).toBe(false);
    expect(r.writes()).toEqual([]);
  });

  it('fills the page with the newest words', async () => {
    const r = rig();
    expect(await r.hud.showList(['Listening…'], live)).toBe(true);
    const many = Array.from({ length: 18 }, (_, i) => `Sentence number ${i + 1} of a long meeting.\n`);
    expect(await r.hud.updateLiveTextPage(many, live)).toBe(true);
    const state = (r.hud as unknown as { nativeTextPage?: { page: number; pages: string[]; body: string; hint: string } })
      .nativeTextPage;
    expect(state?.page).toBe((state?.pages.length ?? 1) - 1);
    const lines = state?.body.split('\n') ?? [];
    expect(lines[lines.length - 1]).toBe('Sentence number 18 of a long meeting.');
    // A full page, not the remainder of a page cut from the start.
    expect(lines.length).toBe(READER_TEXT_PAGE.lineCapacity);
    expect(lines.every((line) => line.startsWith('Sentence number '))).toBe(true);
    // One footer line: no page counter, a swipe for the earlier words.
    expect(state?.hint).toBe('● REC 00:00 · tap: pause · swipe: page · 2x tap: finish');

    // One long paragraph (a continuous stretch flows on): still a full page.
    const flowing = Array.from({ length: 40 }, (_, i) => `word${i + 1} and more words`).join(' ');
    expect(await r.hud.updateLiveTextPage([flowing], live)).toBe(true);
    const after = (r.hud as unknown as { nativeTextPage?: { body: string } }).nativeTextPage;
    const rows = after?.body.split('\n') ?? [];
    expect(rows.length).toBe(READER_TEXT_PAGE.lineCapacity);
    expect(rows[rows.length - 1]).toContain('word40 and more words');
  });

  it('holds the page still while the wearer reads back, then follows the newest words again', async () => {
    const r = rig();
    expect(await r.hud.showList(['Listening…'], live)).toBe(true);
    const many = Array.from({ length: 30 }, (_, i) => `Sentence number ${i + 1} of a long meeting.\n`);
    expect(await r.hud.updateLiveTextPage(many, live)).toBe(true);
    const state = () => (r.hud as unknown as {
      nativeTextPage?: { page: number; pages: string[]; body: string; hint: string };
    }).nativeTextPage!;
    const last = state().pages.length - 1;
    r.reset();
    expect(r.hud.scrollTextPage('up')).toBe(true);
    await vi.waitFor(() => expect(r.writes()).toEqual(['upgrade:main', 'upgrade:hint']));
    expect(state().page).toBe(last - 1);
    const reading = state().body;
    r.reset();

    // The clock ticks and new words land: only the footer moves.
    const more = [...many, 'A brand new sentence at the very end.\n'];
    expect(await r.hud.updateLiveTextPage(more, { ...live, hint: '● REC 00:09 · tap: AI cues · left x2: finish' }))
      .toBe(true);
    expect(r.writes()).toEqual(['upgrade:hint']);
    expect(state().page).toBe(last - 1);
    expect(state().body).toBe(reading);

    // Down to the held page's end, then one more swipe: the newest words.
    expect(r.hud.scrollTextPage('down')).toBe(true);
    await vi.waitFor(() => expect(state().page).toBe(last));
    expect(r.hud.scrollTextPage('down')).toBe(true);
    await vi.waitFor(() => expect(state().body).toContain('A brand new sentence at the very end.'));
    expect(state().page).toBe(state().pages.length - 1);
  });

  it("carries Undo last input first in the glasses' menu (Even's QuickNote menu)", async () => {
    const r = rig();
    expect(await r.hud.showList(['Listening…'], live)).toBe(true);
    const items = r.rebuilds[r.rebuilds.length - 1]?.menuObject?.menuItems ?? [];
    expect(items[0]).toMatchObject({ itemID: QUICKNOTES_UNDO_MENU_ID, itemName: 'Undo last input' });
    // Then Conversate's AI cues and Prep notes (2026-10-30).
    expect(items[1]).toMatchObject({ itemID: QUICKNOTES_CUES_MENU_ID, itemName: 'AI cues' });
    expect(items[2]).toMatchObject({ itemID: QUICKNOTES_PREP_MENU_ID, itemName: 'Prep notes' });
    const menuNames = items.map((item: { itemName?: string }) => item.itemName);
    expect(menuNames).toContain('Agent Terminal');
    expect(menuNames).not.toContain('Search');
    expect(menuNames).not.toContain('Activity');

    // Saved QuickNote readers carry Add to note & Create reminders, never Undo last input.
    expect(await r.hud.showList(['A short note'], {
      title: 'QUICKNOTES · DETAIL', hint: '2x tap: back', nativeTextPage: true,
    })).toBe(true);
    const other = r.rebuilds[r.rebuilds.length - 1]?.menuObject?.menuItems ?? [];
    expect(other.some((item: { itemID?: number }) => item.itemID === QUICKNOTES_UNDO_MENU_ID)).toBe(false);
    expect(other[0]).toMatchObject({ itemID: QUICKNOTES_ADD_MENU_ID, itemName: 'Add to note' });
    expect(other[1]).toMatchObject({ itemID: QUICKNOTES_REMINDERS_MENU_ID, itemName: 'Create reminders' });
    expect(other.length).toBeLessThanOrEqual(10);

    // When noteCanCreateReminders is false, only Add to note leads.
    expect(await r.hud.showList(['A short note'], {
      title: 'QUICKNOTES · NOTE', hint: '2x tap: back', nativeTextPage: true, noteCanCreateReminders: false,
    })).toBe(true);
    const noteMenuNoRem = r.rebuilds[r.rebuilds.length - 1]?.menuObject?.menuItems ?? [];
    expect(noteMenuNoRem[0]).toMatchObject({ itemID: QUICKNOTES_ADD_MENU_ID, itemName: 'Add to note' });
    expect(noteMenuNoRem.some((item: { itemID?: number }) => item.itemID === QUICKNOTES_REMINDERS_MENU_ID)).toBe(false);

    // A selectable spoken reminder review on QUICKNOTES · DETAIL keeps plain capabilities only.
    expect(await r.hud.showList(['Add 2 reminders'], {
      title: 'QUICKNOTES · DETAIL', hint: 'tap: add 2 · 2x tap: back', selectable: true, nativeTextPage: true,
    })).toBe(true);
    const reviewMenu = r.rebuilds[r.rebuilds.length - 1]?.menuObject?.menuItems ?? [];
    expect(reviewMenu.some((item: { itemID?: number }) => item.itemID === QUICKNOTES_ADD_MENU_ID)).toBe(false);
  });

  it('hides AI cues in the glasses menu when cuesEnabled is false and forces rebuild when toggled', async () => {
    const r = rig();
    expect(await r.hud.showList(['Listening…'], { ...live, cuesEnabled: false })).toBe(true);
    const itemsOff = r.rebuilds[r.rebuilds.length - 1]?.menuObject?.menuItems ?? [];
    expect(itemsOff[0]).toMatchObject({ itemID: QUICKNOTES_UNDO_MENU_ID, itemName: 'Undo last input' });
    expect(itemsOff[1]).toMatchObject({ itemID: QUICKNOTES_PREP_MENU_ID, itemName: 'Prep notes' });
    expect(itemsOff.some((item: { itemID?: number }) => item.itemID === QUICKNOTES_CUES_MENU_ID)).toBe(false);

    // Same cuesEnabled=false updates in place; flipping cuesEnabled=true forces a full showList rebuild.
    expect(await r.hud.updateLiveTextPage(['More words'], { ...live, cuesEnabled: false })).toBe(true);
    expect(await r.hud.updateLiveTextPage(['More words'], { ...live, cuesEnabled: true })).toBe(false);
  });
});
