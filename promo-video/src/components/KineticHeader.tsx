import React from "react";
import { interpolate } from "remotion";
import { FONT_SANS, smoothSpring } from "../theme/designSystem";

interface KineticHeaderProps {
  frame: number;
  eyebrow: string;
  title: string;
  subtitle?: string;
  accentColor?: string;
  lightMode?: boolean;
  delay?: number;
}

/**
 * Editorial top title lockup strictly occupying y=34..152 so it NEVER overlaps
 * the 3D showcase window below.
 */
export const KineticHeader: React.FC<KineticHeaderProps> = ({
  frame,
  eyebrow,
  title,
  subtitle,
  accentColor = "#38a0ff",
  lightMode = false,
  delay = 4,
}) => {
  const enter = smoothSpring(frame, delay, { damping: 24, stiffness: 135 });
  const subEnter = smoothSpring(frame, delay + 7, { damping: 24, stiffness: 130 });

  const y = interpolate(enter, [0, 1], [22, 0]);
  const subY = interpolate(subEnter, [0, 1], [14, 0]);

  return (
    <div
      style={{
        position: "absolute",
        top: 32,
        left: 0,
        right: 0,
        display: "flex",
        flexDirection: "column",
        alignItems: "center",
        textAlign: "center",
        zIndex: 30,
        pointerEvents: "none",
        fontFamily: FONT_SANS,
      }}
    >
      {/* Eyebrow Glass Pill */}
      <div
        style={{
          opacity: enter,
          transform: `translateY(${y}px)`,
          display: "inline-flex",
          alignItems: "center",
          gap: 8,
          padding: "5px 14px",
          borderRadius: 999,
          background: lightMode
            ? "rgba(255,255,255,0.72)"
            : "rgba(255,255,255,0.065)",
          border: `1px solid ${
            lightMode ? "rgba(15,23,42,0.12)" : "rgba(255,255,255,0.13)"
          }`,
          boxShadow: lightMode
            ? "0 4px 16px rgba(15,23,42,0.08)"
            : "0 4px 20px rgba(0,0,0,0.35), inset 0 1px 0 rgba(255,255,255,0.14)",
          marginBottom: 10,
        }}
      >
        <span
          style={{
            width: 7,
            height: 7,
            borderRadius: "50%",
            background: accentColor,
            boxShadow: `0 0 10px ${accentColor}`,
          }}
        />
        <span
          style={{
            fontSize: 13.5,
            fontWeight: 600,
            letterSpacing: "0.06em",
            color: lightMode ? "#1f2937" : "rgba(232, 240, 255, 0.92)",
          }}
        >
          {eyebrow}
        </span>
      </div>

      {/* Main Headline (solid crisp typography, immune to Chromium dynamic background-clip mask bug) */}
      <div
        key={lightMode ? "hl-light" : "hl-dark"}
        style={{
          opacity: enter,
          transform: `translateY(${y}px)`,
          fontSize: 42,
          fontWeight: 700,
          letterSpacing: "-0.025em",
          lineHeight: 1.15,
          color: lightMode ? "#0f172a" : "#f5f8ff",
          textShadow: lightMode
            ? "0 2px 16px rgba(255,255,255,0.65)"
            : "0 6px 26px rgba(0,0,0,0.52), 0 0 24px rgba(140,190,255,0.16)",
        }}
      >
        {title}
      </div>

      {/* Subtle Subtitle */}
      {subtitle && (
        <div
          style={{
            opacity: subEnter * 0.88,
            transform: `translateY(${subY}px)`,
            fontSize: 17,
            fontWeight: 400,
            letterSpacing: "0.01em",
            color: lightMode ? "#475569" : "rgba(186, 198, 222, 0.86)",
            marginTop: 6,
          }}
        >
          {subtitle}
        </div>
      )}
    </div>
  );
};
