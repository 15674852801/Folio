import React from "react";
import { interpolate } from "remotion";
import { FONT_MONO, FONT_SANS, snappySpring } from "../theme/designSystem";

interface KeycapHUDProps {
  frame: number;
  appearFrame: number;
  pressFrame?: number;
  exitFrame?: number;
  keys: string[];
  label: string;
  accentColor?: string;
  bottom?: number;
  left?: number;
  right?: number;
}

/**
 * Tactile Liquid Glass macOS Shortcut Keycap Badge that physically depresses
 * with a glowing luminous rim when triggered.
 */
export const KeycapHUD: React.FC<KeycapHUDProps> = ({
  frame,
  appearFrame,
  pressFrame,
  exitFrame,
  keys,
  label,
  accentColor = "#0a84ff",
  bottom = 44,
  left,
  right,
}) => {
  if (frame < appearFrame - 2) return null;

  const enter = snappySpring(frame, appearFrame);
  const exit =
    exitFrame !== undefined
      ? interpolate(frame, [exitFrame, exitFrame + 14], [1, 0], {
          extrapolateLeft: "clamp",
          extrapolateRight: "clamp",
        })
      : 1;

  if (exit <= 0.01) return null;

  const isPressing =
    pressFrame !== undefined
      ? interpolate(
          frame,
          [pressFrame - 2, pressFrame + 3, pressFrame + 14, pressFrame + 24],
          [0, 1, 1, 0],
          { extrapolateLeft: "clamp", extrapolateRight: "clamp" }
        )
      : 0;

  const translateY = interpolate(enter, [0, 1], [24, 0]) + isPressing * 3;
  const scale = interpolate(enter, [0, 1], [0.92, 1]) - isPressing * 0.03;

  return (
    <div
      style={{
        position: "absolute",
        bottom,
        left: left ?? (right === undefined ? "50%" : undefined),
        right,
        transform:
          left === undefined && right === undefined
            ? `translateX(-50%) translateY(${translateY}px) scale(${scale})`
            : `translateY(${translateY}px) scale(${scale})`,
        opacity: enter * exit,
        display: "inline-flex",
        alignItems: "center",
        gap: 12,
        padding: "10px 18px 10px 12px",
        borderRadius: 18,
        background: "rgba(18, 22, 32, 0.86)",
        border: `1px solid ${
          isPressing > 0.25 ? accentColor : "rgba(255, 255, 255, 0.18)"
        }`,
        boxShadow:
          isPressing > 0.25
            ? `0 18px 46px rgba(0,0,0,0.6), 0 0 28px ${accentColor}66, inset 0 1px 0 rgba(255,255,255,0.28)`
            : "0 18px 46px rgba(0,0,0,0.55), inset 0 1px 0 rgba(255,255,255,0.22)",
        backdropFilter: "blur(24px)",
        zIndex: 55,
        fontFamily: FONT_SANS,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
        {keys.map((k, idx) => (
          <div
            key={idx}
            style={{
              minWidth: 38,
              height: 36,
              padding: "0 11px",
              borderRadius: 10,
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
              fontFamily: FONT_MONO,
              fontSize: 16,
              fontWeight: 700,
              color: isPressing > 0.25 ? "#ffffff" : "#e8eef8",
              background:
                isPressing > 0.25
                  ? `linear-gradient(180deg, ${accentColor} 0%, #005ecb 100%)`
                  : "linear-gradient(180deg, rgba(255,255,255,0.16) 0%, rgba(255,255,255,0.06) 100%)",
              border: `1px solid ${
                isPressing > 0.25
                  ? "rgba(255,255,255,0.45)"
                  : "rgba(255,255,255,0.22)"
              }`,
              boxShadow:
                isPressing > 0.25
                  ? `0 1px 0 rgba(0,0,0,0.4), 0 0 18px ${accentColor}88`
                  : "0 3px 0 rgba(0,0,0,0.45), inset 0 1px 0 rgba(255,255,255,0.3)",
              transform: `translateY(${isPressing * 2}px)`,
            }}
          >
            {k}
          </div>
        ))}
      </div>

      <span
        style={{
          fontSize: 15,
          fontWeight: 600,
          color: "#f1f5fb",
          letterSpacing: "0.01em",
          whiteSpace: "nowrap",
        }}
      >
        {label}
      </span>
    </div>
  );
};
