import React from "react";
import { AbsoluteFill, interpolate, useCurrentFrame } from "remotion";
import { SCENES } from "../theme/designSystem";

/**
 * Continuous Apple × Raycast studio backdrop.
 * Shifts color temperature harmoniously across all 8 acts and smoothly brightens
 * during Act 7's Light/Dark Liquid Glass morph.
 */
export const StageBackdrop: React.FC = () => {
  const frame = useCurrentFrame();

  // Light mode morph window inside Act 7 (global frames 2678..2812, synced to diagonal sweep)
  const lightLift = interpolate(
    frame,
    [2676, 2716, 2782, 2816],
    [0, 0.9, 0.9, 0],
    { extrapolateLeft: "clamp", extrapolateRight: "clamp" }
  );

  // Subtle accent hue mood per chapter
  const purpleBoost = interpolate(
    frame,
    [
      SCENES.vfsThemeMorph.start - 20,
      SCENES.vfsThemeMorph.start + 30,
      SCENES.vfsThemeMorph.start + 130,
      SCENES.vfsThemeMorph.start + 180,
    ],
    [0, 1, 1, 0],
    { extrapolateLeft: "clamp", extrapolateRight: "clamp" }
  );

  const tealBoost = interpolate(
    frame,
    [
      SCENES.vfsThemeMorph.start + 100,
      SCENES.vfsThemeMorph.start + 150,
      SCENES.vfsThemeMorph.start + 240,
      SCENES.vfsThemeMorph.start + 290,
    ],
    [0, 1, 1, 0],
    { extrapolateLeft: "clamp", extrapolateRight: "clamp" }
  );

  const drift1X = Math.sin(frame / 190) * 110;
  const drift1Y = Math.cos(frame / 160) * 65;
  const drift2X = Math.cos(frame / 210) * 120;
  const drift2Y = Math.sin(frame / 180) * 75;
  const drift3X = Math.sin(frame / 145 + 1.4) * 90;

  return (
    <AbsoluteFill
      style={{
        background:
          "radial-gradient(ellipse 110% 90% at 50% 42%, #0c1326 0%, #060912 58%, #03050a 100%)",
        overflow: "hidden",
      }}
    >
      {/* Daylight Liquid Glass studio layer (fades in during Act 7 sweep) */}
      <AbsoluteFill
        style={{
          opacity: lightLift,
          background:
            "radial-gradient(circle at 18% 20%, rgba(125, 196, 255, 0.65), transparent 48%), radial-gradient(circle at 84% 18%, rgba(255, 198, 228, 0.58), transparent 46%), radial-gradient(circle at 74% 85%, rgba(140, 232, 218, 0.60), transparent 50%), linear-gradient(145deg, #dce8f8 0%, #ede6f7 50%, #dff0f4 100%)",
        }}
      />

      {/* Volumetric Sapphire Orb */}
      <div
        style={{
          position: "absolute",
          left: 160 + drift1X,
          top: -120 + drift1Y,
          width: 960,
          height: 760,
          borderRadius: "50%",
          background:
            "radial-gradient(circle, rgba(16, 124, 255, 0.34) 0%, rgba(56, 130, 246, 0.12) 45%, transparent 72%)",
          filter: "blur(64px)",
          opacity: 1 - lightLift * 0.45,
        }}
      />

      {/* Volumetric Indigo / Prismatic Violet Orb */}
      <div
        style={{
          position: "absolute",
          right: -120 + drift2X,
          top: 80 + drift2Y,
          width: 900,
          height: 780,
          borderRadius: "50%",
          background: `radial-gradient(circle, rgba(${Math.round(
            110 + purpleBoost * 80
          )}, ${Math.round(78 + purpleBoost * 12)}, 245, ${
            0.24 + purpleBoost * 0.2
          }) 0%, rgba(168, 85, 247, 0.08) 48%, transparent 72%)`,
          filter: "blur(72px)",
          opacity: 1 - lightLift * 0.4,
        }}
      />

      {/* Volumetric Cyan / Emerald VFS Orb */}
      <div
        style={{
          position: "absolute",
          left: 520 + drift3X,
          bottom: -240,
          width: 980,
          height: 620,
          borderRadius: "50%",
          background: `radial-gradient(circle, rgba(${Math.round(
            34 + tealBoost * 8
          )}, ${Math.round(188 + tealBoost * 30)}, ${Math.round(
            235 - tealBoost * 45
          )}, ${0.18 + tealBoost * 0.2}) 0%, transparent 70%)`,
          filter: "blur(70px)",
          opacity: 1 - lightLift * 0.4,
        }}
      />

      {/* Ultra-subtle architectural dot/grid perspective texture */}
      <AbsoluteFill
        style={{
          opacity: 0.07 * (1 - lightLift * 0.6),
          backgroundImage:
            "radial-gradient(rgba(255,255,255,0.6) 1px, transparent 1px)",
          backgroundSize: "40px 40px",
          maskImage:
            "radial-gradient(ellipse 80% 70% at 50% 50%, black 20%, transparent 80%)",
          WebkitMaskImage:
            "radial-gradient(ellipse 80% 70% at 50% 50%, black 20%, transparent 80%)",
        }}
      />

      {/* Subtle studio vignette */}
      <AbsoluteFill
        style={{
          background:
            "radial-gradient(ellipse 92% 92% at 50% 50%, transparent 56%, rgba(0,0,0,0.52) 100%)",
          opacity: 1 - lightLift * 0.82,
          pointerEvents: "none",
        }}
      />
    </AbsoluteFill>
  );
};
