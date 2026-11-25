import React from "react";
import { interpolate } from "remotion";

interface MacCursorProps {
  x: number;
  y: number;
  opacity?: number;
  clickFrames?: number[];
  frame: number;
  scale?: number;
}

/**
 * Authentic crisp macOS vector cursor with subtle click press & ripple ring.
 * Coordinates are in the local container space (e.g. inside the 1380x790 Folio window).
 */
export const MacCursor: React.FC<MacCursorProps> = ({
  x,
  y,
  opacity = 1,
  clickFrames = [],
  frame,
  scale = 1,
}) => {
  if (opacity <= 0.01) return null;

  let pressScale = 1;
  let rippleProgress = -1;

  for (const cf of clickFrames) {
    if (frame >= cf - 2 && frame <= cf + 24) {
      const p = interpolate(frame, [cf - 2, cf + 2, cf + 8], [1, 0.84, 1], {
        extrapolateLeft: "clamp",
        extrapolateRight: "clamp",
      });
      pressScale = Math.min(pressScale, p);
      if (frame >= cf && frame <= cf + 24) {
        rippleProgress = (frame - cf) / 24;
      }
    }
  }

  return (
    <div
      style={{
        position: "absolute",
        left: x,
        top: y,
        opacity,
        zIndex: 90,
        pointerEvents: "none",
        transform: `scale(${scale * pressScale})`,
        transformOrigin: "2px 2px",
      }}
    >
      {rippleProgress >= 0 && (
        <div
          style={{
            position: "absolute",
            left: -18,
            top: -18,
            width: 36,
            height: 36,
            borderRadius: "50%",
            border: "2px solid rgba(56, 160, 255, 0.9)",
            background: "rgba(56, 160, 255, 0.16)",
            transform: `scale(${0.35 + rippleProgress * 1.45})`,
            opacity: 1 - rippleProgress,
          }}
        />
      )}
      <svg
        width="26"
        height="30"
        viewBox="0 0 26 30"
        fill="none"
        style={{ filter: "drop-shadow(0 4px 8px rgba(0,0,0,0.48))" }}
      >
        <path
          d="M3.2 2.5L3.2 23.2L8.4 18.4L12.1 26.2L15.6 24.5L11.9 16.9L19.1 16.6L3.2 2.5Z"
          fill="#111318"
          stroke="#ffffff"
          strokeWidth="1.9"
          strokeLinejoin="round"
        />
      </svg>
    </div>
  );
};
