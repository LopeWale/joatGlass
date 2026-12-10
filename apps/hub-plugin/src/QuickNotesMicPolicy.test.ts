import { AudioInputSource } from '@evenrealities/even_hub_sdk';
import { describe, expect, it } from 'vitest';
import {
  QuickNotesMicController,
  resolvePostQuickNotesAction,
  resolveQuickNotesAudioSource,
} from './QuickNotesMicPolicy';

describe('resolveQuickNotesAudioSource', () => {
  it('allows explicit preferredSource phone to override steady-state glasses micMode', () => {
    expect(
      resolveQuickNotesAudioSource('glasses', 'phone', undefined, AudioInputSource.Glasses),
    ).toBe(AudioInputSource.Phone);
  });

  it('allows explicit preferredSource glasses to override steady-state phone micMode', () => {
    expect(
      resolveQuickNotesAudioSource('phone', 'glasses', undefined, AudioInputSource.Phone),
    ).toBe(AudioInputSource.Glasses);
  });

  it('uses storedOverride for hold-to-talk bursts when preferredSource is omitted', () => {
    expect(
      resolveQuickNotesAudioSource('glasses', undefined, 'phone', AudioInputSource.Glasses),
    ).toBe(AudioInputSource.Phone);
    expect(
      resolveQuickNotesAudioSource('phone', undefined, 'glasses', AudioInputSource.Phone),
    ).toBe(AudioInputSource.Glasses);
  });

  it('gives explicit preferredSource priority over storedOverride when toggling mid-session', () => {
    expect(
      resolveQuickNotesAudioSource('glasses', 'glasses', 'phone', AudioInputSource.Phone),
    ).toBe(AudioInputSource.Glasses);
  });

  it('falls back to micMode and currentOpenSource when no QuickNotes override is active', () => {
    expect(
      resolveQuickNotesAudioSource('phone', undefined, undefined, AudioInputSource.Glasses),
    ).toBe(AudioInputSource.Phone);
    expect(
      resolveQuickNotesAudioSource('glasses', undefined, undefined, undefined),
    ).toBe(AudioInputSource.Glasses);
    expect(
      resolveQuickNotesAudioSource('on_demand', undefined, undefined, undefined),
    ).toBe(AudioInputSource.Glasses);
    expect(
      resolveQuickNotesAudioSource('on_demand', undefined, undefined, AudioInputSource.Phone),
    ).toBe(AudioInputSource.Phone);
  });
});

describe('resolvePostQuickNotesAction', () => {
  it('stops the mic when micMode is on_demand and no prompt is active', () => {
    expect(
      resolvePostQuickNotesAction({
        micMode: 'on_demand',
        promptActive: false,
        audioOpen: true,
        lastSource: AudioInputSource.Glasses,
      }),
    ).toEqual({ action: 'stop' });
  });

  it('keeps the mic open when a prompt is active even in on_demand mode', () => {
    expect(
      resolvePostQuickNotesAction({
        micMode: 'on_demand',
        promptActive: true,
        audioOpen: true,
        lastSource: AudioInputSource.Glasses,
      }),
    ).toEqual({ action: 'keep' });
  });

  it('switches back to Glasses steady-state mic when QuickNotes overrode to Phone', () => {
    expect(
      resolvePostQuickNotesAction({
        micMode: 'glasses',
        promptActive: false,
        audioOpen: true,
        lastSource: AudioInputSource.Phone,
      }),
    ).toEqual({ action: 'switch', target: AudioInputSource.Glasses });
  });

  it('switches back to Phone steady-state mic when QuickNotes overrode to Glasses', () => {
    expect(
      resolvePostQuickNotesAction({
        micMode: 'phone',
        promptActive: false,
        audioOpen: true,
        lastSource: AudioInputSource.Glasses,
      }),
    ).toEqual({ action: 'switch', target: AudioInputSource.Phone });
  });

  it('keeps the mic untouched when lastSource already matches steady-state or audio is closed', () => {
    expect(
      resolvePostQuickNotesAction({
        micMode: 'glasses',
        promptActive: false,
        audioOpen: true,
        lastSource: AudioInputSource.Glasses,
      }),
    ).toEqual({ action: 'keep' });
    expect(
      resolvePostQuickNotesAction({
        micMode: 'glasses',
        promptActive: false,
        audioOpen: false,
        lastSource: AudioInputSource.Phone,
      }),
    ).toEqual({ action: 'keep' });
  });
});

describe('QuickNotesMicController', () => {
  it('tracks per-session override across hold bursts and clears on close or disconnect', () => {
    const controller = new QuickNotesMicController();
    expect(controller.preferredSource).toBeUndefined();

    controller.recordControlOpen('phone');
    expect(controller.preferredSource).toBe('phone');
    expect(controller.shouldOpenOnHold(true, false, AudioInputSource.Glasses)).toBe(true);
    expect(controller.shouldOpenOnHold(true, false, AudioInputSource.Phone)).toBe(false);

    const postAction = controller.handleControlClose({
      micMode: 'glasses',
      promptActive: false,
      audioOpen: true,
      lastSource: AudioInputSource.Phone,
    });
    expect(controller.preferredSource).toBeUndefined();
    expect(postAction).toEqual({ action: 'switch', target: AudioInputSource.Glasses });

    controller.recordControlOpen('glasses');
    expect(controller.preferredSource).toBe('glasses');
    controller.reset();
    expect(controller.preferredSource).toBeUndefined();
  });
});
