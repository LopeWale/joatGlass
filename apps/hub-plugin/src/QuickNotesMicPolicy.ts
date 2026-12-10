import { AudioInputSource } from '@evenrealities/even_hub_sdk';

export type QuickNotesMicPref = 'glasses' | 'phone' | undefined;

export type PostQuickNotesMicAction =
  | { action: 'keep' }
  | { action: 'stop' }
  | { action: 'switch'; target: AudioInputSource };

export function resolveQuickNotesAudioSource(
  micMode: 'glasses' | 'on_demand' | 'phone',
  preferredSource: QuickNotesMicPref,
  storedOverride: QuickNotesMicPref,
  currentOpenSource?: AudioInputSource,
): AudioInputSource {
  const effectivePref = preferredSource ?? storedOverride;
  if (effectivePref === 'phone') return AudioInputSource.Phone;
  if (effectivePref === 'glasses') return AudioInputSource.Glasses;
  if (micMode === 'phone') return AudioInputSource.Phone;
  return currentOpenSource ?? AudioInputSource.Glasses;
}

export function resolvePostQuickNotesAction(params: {
  micMode: 'glasses' | 'on_demand' | 'phone';
  promptActive: boolean;
  audioOpen: boolean;
  lastSource: AudioInputSource;
}): PostQuickNotesMicAction {
  if (params.promptActive) {
    return { action: 'keep' };
  }
  if (params.micMode === 'on_demand') {
    return { action: 'stop' };
  }
  if (!params.audioOpen) {
    return { action: 'keep' };
  }
  const steadySource = params.micMode === 'phone'
    ? AudioInputSource.Phone
    : AudioInputSource.Glasses;
  if (params.lastSource !== steadySource) {
    return { action: 'switch', target: steadySource };
  }
  return { action: 'keep' };
}

export class QuickNotesMicController {
  private storedOverride: QuickNotesMicPref = undefined;

  get preferredSource(): QuickNotesMicPref {
    return this.storedOverride;
  }

  recordControlOpen(source?: 'glasses' | 'phone'): void {
    if (source === 'glasses' || source === 'phone') {
      this.storedOverride = source;
    }
  }

  shouldOpenOnHold(
    audioOpen: boolean,
    audioStale: boolean,
    lastSource: AudioInputSource,
  ): boolean {
    if (!audioOpen || audioStale) return true;
    if (this.storedOverride !== undefined) {
      const target = this.storedOverride === 'phone'
        ? AudioInputSource.Phone
        : AudioInputSource.Glasses;
      return lastSource !== target;
    }
    return false;
  }

  handleControlClose(params: {
    micMode: 'glasses' | 'on_demand' | 'phone';
    promptActive: boolean;
    audioOpen: boolean;
    lastSource: AudioInputSource;
  }): PostQuickNotesMicAction {
    this.storedOverride = undefined;
    return resolvePostQuickNotesAction(params);
  }

  reset(): void {
    this.storedOverride = undefined;
  }
}
