import {
  ImageContainerProperty,
  RebuildPageContainer,
  TextContainerProperty,
} from '@evenrealities/even_hub_sdk';
import { TEXT_CONTAINER_MAX_BYTES, fitUtf8 } from './FirmwareLimits';
import type {
  NavigationManeuver,
  NavigationMapModel,
  NavigationMapPoint,
  NavigationMode,
} from './NavigationHud';
import { buildRouteSchematic, SCHEMATIC_SNAP_M } from './NavigationSchematic';
import {
  ContainerId,
  NavigationMapId,
  NavigationPodFrameId,
  NavigationPodLabelsId,
  NavigationPodValuesId,
  NavigationTurnBadgeId,
} from './types';

/**
 * Hybrid active Navigation HUD layout:
 * - Top-left (`NavigationTurnBadgeId`, `56x56` image + `ContainerId.Main` text):
 *   corner-bracketed vector maneuver arrow beside immediate turn distance/action,
 *   street name, and true next-step lookahead.
 * - Bottom-left (`NavigationPodFrameId` + `NavigationPodLabelsId` + `NavigationPodValuesId`):
 *   1 px rounded LVGL telemetry pod separating live `SPD` (`mph`), `LEFT` (`mi`/`ft` + `min`),
 *   and clock `ETA` + measured progress bar — updated in ~83 ms via `textContainerUpgrade`
 *   with zero image uploads on ordinary GPS fixes.
 * - Right pane (`NavigationMapId`, `264x144` image): heading-up vector route schematic,
 *   quantized along the route so minor GPS steps reuse identical pixels.
 */

export const NAVIGATION_TURN_BADGE = {
  x: 16,
  y: 38,
  width: 56,
  height: 56,
} as const;

export const NAVIGATION_GUIDANCE_MAIN = {
  x: 80,
  y: 35,
  width: 204,
  height: 89,
  textWidth: 196,
} as const;

export const NAVIGATION_POD_FRAME = {
  x: 16,
  y: 132,
  width: 264,
  height: 116,
} as const;

export const NAVIGATION_POD_LABELS = {
  x: 26,
  y: 138,
  width: 56,
  height: 81,
} as const;

export const NAVIGATION_POD_VALUES = {
  x: 84,
  y: 138,
  width: 188,
  height: 108,
} as const;

export const NAVIGATION_SCHEMATIC_CARD = {
  x: 296,
  y: 56,
  width: 264,
  height: 144,
} as const;

export interface NavigationSchematicView {
  map: NavigationMapModel;
  mode: NavigationMode;
  maneuver?: NavigationManeuver;
  /** Under JOAT's floating conversation card: clip pixels at or below this page y. */
  clipBottom?: number;
  /** Under a popup notification card: clip pixels above this page y. */
  clipTop?: number;
  /** Dimmed beneath a notification card. */
  dim?: boolean;
}

const EARTH_RADIUS_M = 6_371_000;

const STEP_QUANTUM_M: Readonly<Record<NavigationMode, number>> = {
  walking: 12,
  cycling: 25,
  driving: 50,
};

const HEADING_QUANTUM_DEG = 10;

interface LocalXY {
  x: number;
  y: number;
}

function toLocal(origin: NavigationMapPoint, point: NavigationMapPoint): LocalXY {
  const lat0 = (origin.latitude * Math.PI) / 180;
  return {
    x: ((point.longitude - origin.longitude) * Math.PI / 180) * EARTH_RADIUS_M * Math.cos(lat0),
    y: ((point.latitude - origin.latitude) * Math.PI / 180) * EARTH_RADIUS_M,
  };
}

function fromLocal(origin: NavigationMapPoint, xy: LocalXY): NavigationMapPoint {
  const lat0 = (origin.latitude * Math.PI) / 180;
  const cosLat = Math.cos(lat0) || 1;
  return {
    latitude: origin.latitude + ((xy.y / EARTH_RADIUS_M) * 180) / Math.PI,
    longitude: origin.longitude + ((xy.x / (EARTH_RADIUS_M * cosLat)) * 180) / Math.PI,
  };
}

/**
 * Quantize a live `NavigationMapModel` along the route polyline so small GPS
 * steps (e.g. 2–8 m walking ticks) reuse the exact same projected schematic
 * pixels while firmware text updates live distance/ETA every second.
 */
export function quantizeNavigationSchematicView(
  map: NavigationMapModel | undefined,
  mode: NavigationMode = 'walking',
  maneuver?: NavigationManeuver,
): NavigationSchematicView | undefined {
  if (!map || map.geometry.length < 2) return undefined;
  const localBounds = {
    x: 0,
    y: 0,
    width: NAVIGATION_SCHEMATIC_CARD.width,
    height: NAVIGATION_SCHEMATIC_CARD.height,
  };
  if (!buildRouteSchematic(map, localBounds, mode)) return undefined;

  const origin = map.geometry[0]!;
  const pts = map.geometry.map((p) => toLocal(origin, p));
  const along = [0];
  for (let i = 1; i < pts.length; i += 1) {
    along.push(along[i - 1]! + Math.hypot(pts[i]!.x - pts[i - 1]!.x, pts[i]!.y - pts[i - 1]!.y));
  }
  const totalM = along[along.length - 1] ?? 0;
  if (!(totalM > 0.5)) return undefined;

  const quantumM = STEP_QUANTUM_M[mode] ?? STEP_QUANTUM_M.walking;
  let quantizedPosition = map.position;
  let quantizedProgressM = map.progressM;

  if (map.position) {
    const fixXY = toLocal(origin, map.position);
    let bestCross = Infinity;
    let bestAlong = 0;
    for (let i = 0; i < pts.length - 1; i += 1) {
      const a = pts[i]!;
      const b = pts[i + 1]!;
      const dx = b.x - a.x;
      const dy = b.y - a.y;
      const lenSq = dx * dx + dy * dy;
      const t = lenSq > 0
        ? Math.max(0, Math.min(1, ((fixXY.x - a.x) * dx + (fixXY.y - a.y) * dy) / lenSq))
        : 0;
      const px = a.x + dx * t;
      const py = a.y + dy * t;
      const cross = Math.hypot(fixXY.x - px, fixXY.y - py);
      if (cross < bestCross) {
        bestCross = cross;
        bestAlong = along[i]! + (along[i + 1]! - along[i]!) * t;
      }
    }

    if (bestCross <= SCHEMATIC_SNAP_M) {
      const sourceAlong = map.progressM !== undefined && Number.isFinite(map.progressM)
        ? Math.max(0, Math.min(totalM, map.progressM))
        : bestAlong;
      const snappedAlong = Math.min(totalM, Math.round(sourceAlong / quantumM) * quantumM);
      quantizedProgressM = snappedAlong;
      // Interpolate exact point on route at snappedAlong so origin stays identical within quantum!
      let stationXY = pts[pts.length - 1]!;
      if (snappedAlong <= 0) {
        stationXY = pts[0]!;
      } else {
        for (let i = 1; i < pts.length; i += 1) {
          if (along[i]! >= snappedAlong) {
            const segLen = along[i]! - along[i - 1]!;
            const ratio = segLen > 0 ? (snappedAlong - along[i - 1]!) / segLen : 0;
            stationXY = {
              x: pts[i - 1]!.x + (pts[i]!.x - pts[i - 1]!.x) * ratio,
              y: pts[i - 1]!.y + (pts[i]!.y - pts[i - 1]!.y) * ratio,
            };
            break;
          }
        }
      }
      quantizedPosition = fromLocal(origin, stationXY);
    } else {
      // Off route: quantize raw XY to quantumM grid so off-route drift doesn't spam BLE
      quantizedPosition = fromLocal(origin, {
        x: Math.round(fixXY.x / quantumM) * quantumM,
        y: Math.round(fixXY.y / quantumM) * quantumM,
      });
    }
  }

  const quantizedHeading = map.heading !== undefined && Number.isFinite(map.heading) && map.heading >= 0
    ? ((Math.round(map.heading / HEADING_QUANTUM_DEG) * HEADING_QUANTUM_DEG) % 360 + 360) % 360
    : undefined;

  return {
    mode,
    ...(maneuver ? { maneuver } : {}),
    map: {
      geometry: map.geometry,
      ...(quantizedPosition ? { position: quantizedPosition } : {}),
      ...(quantizedHeading !== undefined ? { heading: quantizedHeading } : {}),
      ...(map.speed !== undefined ? { speed: map.speed >= 0.5 ? 1.5 : 0 } : {}),
      ...(quantizedProgressM !== undefined ? { progressM: quantizedProgressM } : {}),
      ...(map.maneuverAlongM !== undefined ? { maneuverAlongM: Math.round(map.maneuverAlongM) } : {}),
      ...(map.maneuverLabel ? { maneuverLabel: map.maneuverLabel } : {}),
    },
  };
}

/** Whether a firmware page carries the right-side Navigation schematic card. */
export function hasNavigationSchematic(page: RebuildPageContainer): boolean {
  return (page.imageObject ?? []).some((image) => image.containerID === NavigationMapId);
}

/**
 * Narrow a firmware text page's `Main` container to the top-left maneuver block
 * (`x=80, y=35, width=204, height=89`), mount the framed bottom-left telemetry pod
 * (`SPD` / `LEFT` / `ETA` + progress bar), and attach the `56x56` vector turn badge
 * (`NavigationTurnBadgeId`) plus the `264x144` right-side route schematic (`NavigationMapId`).
 */
export function withNavigationSchematic(
  page: RebuildPageContainer,
  pod?: { podLabels?: string; podValues?: string },
): RebuildPageContainer {
  const texts = page.textObject ?? [];
  const main = texts.find((item) => item.containerID === ContainerId.Main);
  const images = page.imageObject ?? [];
  if (!main || images.length > 0 || hasNavigationSchematic(page)) return page;

  const narrowed = new TextContainerProperty({
    ...main,
    xPosition: NAVIGATION_GUIDANCE_MAIN.x,
    yPosition: NAVIGATION_GUIDANCE_MAIN.y,
    width: NAVIGATION_GUIDANCE_MAIN.width,
    height: NAVIGATION_GUIDANCE_MAIN.height,
  });
  const baseTexts = texts.map((item) => (item === main ? narrowed : item));
  const others = [...baseTexts, ...(page.listObject ?? [])];
  const ordered = others.some((item) => item.zOrderIndex !== undefined);
  let nextZ = Math.max(0, ...others.map((item) => item.zOrderIndex ?? 0));

  const podFrame = new TextContainerProperty({
    containerID: NavigationPodFrameId,
    containerName: 'nav-pod',
    xPosition: NAVIGATION_POD_FRAME.x,
    yPosition: NAVIGATION_POD_FRAME.y,
    width: NAVIGATION_POD_FRAME.width,
    height: NAVIGATION_POD_FRAME.height,
    borderWidth: 1,
    borderColor: 6,
    borderRadius: 4,
    paddingLength: 0,
    content: ' ',
    textColor: 0,
    isEventCapture: 0,
    ...(ordered ? { zOrderIndex: ++nextZ } : {}),
  });
  const podLabels = new TextContainerProperty({
    containerID: NavigationPodLabelsId,
    containerName: 'nav-lbl',
    xPosition: NAVIGATION_POD_LABELS.x,
    yPosition: NAVIGATION_POD_LABELS.y,
    width: NAVIGATION_POD_LABELS.width,
    height: NAVIGATION_POD_LABELS.height,
    borderWidth: 0,
    paddingLength: 0,
    content: fitUtf8(pod?.podLabels ?? 'SPD\nLEFT\nETA', TEXT_CONTAINER_MAX_BYTES),
    textColor: 2,
    isEventCapture: 0,
    ...(ordered ? { zOrderIndex: ++nextZ } : {}),
  });
  const podValues = new TextContainerProperty({
    containerID: NavigationPodValuesId,
    containerName: 'nav-val',
    xPosition: NAVIGATION_POD_VALUES.x,
    yPosition: NAVIGATION_POD_VALUES.y,
    width: NAVIGATION_POD_VALUES.width,
    height: NAVIGATION_POD_VALUES.height,
    borderWidth: 0,
    paddingLength: 0,
    content: fitUtf8(pod?.podValues ?? '0 mph\n—\n—\n────────', TEXT_CONTAINER_MAX_BYTES),
    textColor: 4,
    isEventCapture: 0,
    ...(ordered ? { zOrderIndex: ++nextZ } : {}),
  });
  const nextTexts = [...baseTexts, podFrame, podLabels, podValues];

  return new RebuildPageContainer({
    ...page,
    containerTotalNum: nextTexts.length + (page.listObject?.length ?? 0) + 2,
    textObject: nextTexts,
    imageObject: [
      new ImageContainerProperty({
        containerID: NavigationTurnBadgeId,
        containerName: 'nav-turn',
        xPosition: NAVIGATION_TURN_BADGE.x,
        yPosition: NAVIGATION_TURN_BADGE.y,
        width: NAVIGATION_TURN_BADGE.width,
        height: NAVIGATION_TURN_BADGE.height,
        ...(ordered ? { zOrderIndex: ++nextZ } : {}),
      }),
      new ImageContainerProperty({
        containerID: NavigationMapId,
        containerName: 'nav-map',
        xPosition: NAVIGATION_SCHEMATIC_CARD.x,
        yPosition: NAVIGATION_SCHEMATIC_CARD.y,
        width: NAVIGATION_SCHEMATIC_CARD.width,
        height: NAVIGATION_SCHEMATIC_CARD.height,
        ...(ordered ? { zOrderIndex: ++nextZ } : {}),
      }),
    ],
  });
}
