import { interpolate, spring } from "remotion";

export const FPS = 60;
export const WIDTH = 1920;
export const HEIGHT = 1080;
export const TOTAL_FRAMES = 3120; // 52.0s exact at 120 BPM (26 bars * 120 frames)

export const SCENES = {
  hero: { start: 0, duration: 360 },           // 0.0s - 6.0s
  treeInspector: { start: 360, duration: 420 }, // 6.0s - 13.0s
  viewsDualPane: { start: 780, duration: 420 }, // 13.0s - 20.0s
  cutTransfer: { start: 1200, duration: 420 },  // 20.0s - 27.0s
  contextRename: { start: 1620, duration: 420 },// 27.0s - 34.0s
  cmdKTerminal: { start: 2040, duration: 420 }, // 34.0s - 41.0s
  vfsThemeMorph: { start: 2460, duration: 360 },// 41.0s - 47.0s
  finale: { start: 2820, duration: 300 },       // 47.0s - 52.0s
} as const;

export const FONT_SANS =
  '-apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif';

export const FONT_MONO =
  '"SF Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace';

export interface FolioPalette {
  windowBg: string;
  canvas: string;
  canvasAlt: string;
  sidebar: string;
  inspector: string;
  toolbar: string;
  pill: string;
  pillActive: string;
  border: string;
  borderStrong: string;
  glassRim: string;
  text: string;
  text2: string;
  text3: string;
  hover: string;
  selected: string;
  selectedBorder: string;
  selectedInactive: string;
  accent: string;
  accentSoft: string;
  accentGlow: string;
  archive: string;
  archiveSoft: string;
  remote: string;
  remoteSoft: string;
  gitModified: string;
  gitAdded: string;
  gitDeleted: string;
  popoverBg: string;
  terminalBg: string;
  treeGuide: string;
  shadow: string;
}

export const DARK_PALETTE: FolioPalette = {
  windowBg: "rgba(22, 24, 30, 0.90)",
  canvas: "#16181e",
  canvasAlt: "rgba(255, 255, 255, 0.025)",
  sidebar: "rgba(24, 27, 36, 0.78)",
  inspector: "rgba(22, 25, 33, 0.84)",
  toolbar: "rgba(30, 33, 43, 0.76)",
  pill: "rgba(255, 255, 255, 0.075)",
  pillActive: "rgba(10, 132, 255, 0.22)",
  border: "rgba(255, 255, 255, 0.085)",
  borderStrong: "rgba(255, 255, 255, 0.16)",
  glassRim: "rgba(255, 255, 255, 0.22)",
  text: "#f4f6fa",
  text2: "#9ca3b4",
  text3: "#6b7285",
  hover: "rgba(255, 255, 255, 0.055)",
  selected: "rgba(10, 132, 255, 0.23)",
  selectedBorder: "rgba(56, 160, 255, 0.45)",
  selectedInactive: "rgba(255, 255, 255, 0.085)",
  accent: "#0a84ff",
  accentSoft: "rgba(10, 132, 255, 0.18)",
  accentGlow: "rgba(10, 132, 255, 0.55)",
  archive: "#bf5af2",
  archiveSoft: "rgba(191, 90, 242, 0.18)",
  remote: "#2ac8b0",
  remoteSoft: "rgba(42, 200, 176, 0.18)",
  gitModified: "#f59e0b",
  gitAdded: "#30d158",
  gitDeleted: "#ff453a",
  popoverBg: "rgba(30, 33, 44, 0.94)",
  terminalBg: "rgba(14, 16, 22, 0.96)",
  treeGuide: "rgba(255, 255, 255, 0.16)",
  shadow:
    "0 48px 120px rgba(0, 0, 0, 0.72), 0 14px 36px rgba(0, 0, 0, 0.48), inset 0 1px 0 rgba(255, 255, 255, 0.22)",
};

export const LIGHT_PALETTE: FolioPalette = {
  windowBg: "rgba(252, 253, 255, 0.92)",
  canvas: "#ffffff",
  canvasAlt: "rgba(15, 23, 42, 0.022)",
  sidebar: "rgba(241, 245, 251, 0.80)",
  inspector: "rgba(246, 248, 252, 0.86)",
  toolbar: "rgba(248, 250, 254, 0.82)",
  pill: "rgba(255, 255, 255, 0.82)",
  pillActive: "rgba(0, 122, 255, 0.14)",
  border: "rgba(15, 23, 42, 0.085)",
  borderStrong: "rgba(15, 23, 42, 0.15)",
  glassRim: "rgba(255, 255, 255, 0.92)",
  text: "#181a20",
  text2: "#5a6270",
  text3: "#8b93a2",
  hover: "rgba(15, 23, 42, 0.045)",
  selected: "rgba(0, 122, 255, 0.13)",
  selectedBorder: "rgba(0, 122, 255, 0.28)",
  selectedInactive: "rgba(15, 23, 42, 0.07)",
  accent: "#007aff",
  accentSoft: "rgba(0, 122, 255, 0.12)",
  accentGlow: "rgba(0, 122, 255, 0.38)",
  archive: "#af52de",
  archiveSoft: "rgba(175, 82, 222, 0.14)",
  remote: "#00a389",
  remoteSoft: "rgba(0, 163, 137, 0.14)",
  gitModified: "#d97706",
  gitAdded: "#16a34a",
  gitDeleted: "#dc2626",
  popoverBg: "rgba(253, 254, 255, 0.95)",
  terminalBg: "rgba(245, 247, 251, 0.97)",
  treeGuide: "rgba(15, 23, 42, 0.16)",
  shadow:
    "0 44px 110px rgba(15, 23, 42, 0.24), 0 10px 28px rgba(15, 23, 42, 0.12), inset 0 1px 0 rgba(255, 255, 255, 0.95)",
};

export const TAG_COLORS: Record<string, string> = {
  red: "#ff453a",
  orange: "#ff9f0a",
  yellow: "#ffd60a",
  green: "#30d158",
  blue: "#0a84ff",
  purple: "#bf5af2",
  gray: "#8e8e93",
};

export function smoothSpring(
  frame: number,
  delay = 0,
  config: { damping?: number; stiffness?: number; mass?: number } = {}
): number {
  if (frame < delay) return 0;
  return spring({
    frame: frame - delay,
    fps: FPS,
    config: {
      damping: config.damping ?? 22,
      stiffness: config.stiffness ?? 120,
      mass: config.mass ?? 0.9,
    },
  });
}

export function snappySpring(frame: number, delay = 0): number {
  return smoothSpring(frame, delay, { damping: 24, stiffness: 200, mass: 0.7 });
}

export function clamp01(value: number): number {
  return Math.max(0, Math.min(1, value));
}

export function easeInOutCubic(t: number): number {
  const x = clamp01(t);
  return x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2;
}

export function sceneEnvelope(
  localFrame: number,
  duration: number,
  fadeIn = 18,
  fadeOut = 18
): number {
  const enter =
    fadeIn > 0
      ? interpolate(localFrame, [0, fadeIn], [0, 1], {
          extrapolateLeft: "clamp",
          extrapolateRight: "clamp",
        })
      : 1;
  const exit =
    fadeOut > 0
      ? interpolate(localFrame, [duration - fadeOut, duration], [1, 0], {
          extrapolateLeft: "clamp",
          extrapolateRight: "clamp",
        })
      : 1;
  return enter * exit;
}
