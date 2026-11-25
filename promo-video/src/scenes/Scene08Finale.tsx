import React from "react";
import { AbsoluteFill, Img, interpolate, staticFile, useCurrentFrame } from "remotion";
import {
  FONT_MONO,
  FONT_SANS,
  SCENES,
  smoothSpring,
} from "../theme/designSystem";

const FEATURE_PILLS = [
  { title: "SwiftUI + AppKit 原生", accent: "#0a84ff" },
  { title: "树状层级 & 增强预览", accent: "#38bdf8" },
  { title: "三视图 & ⌘\\ 左右双栏", accent: "#6366f1" },
  { title: "真 ⌘X 剪切 & 传输队列", accent: "#30d158" },
  { title: "⌘K 面板 & 同步终端", accent: "#bf5af2" },
  { title: "ZIP / SFTP / S3 统一 VFS", accent: "#2ac8b0" },
];

/**
 * ACT 8 (47.0s - 52.0s, local frames 0..300):
 * Flagship Apple Keynote Finale Lockup + Feature Matrix + Graceful Fade to Black
 */
export const Scene08Finale: React.FC = () => {
  const frame = useCurrentFrame();

  const iconSpring = smoothSpring(frame, 10, { damping: 20, stiffness: 105 });
  const titleSpring = smoothSpring(frame, 26, { damping: 22, stiffness: 110 });
  const taglineSpring = smoothSpring(frame, 42, { damping: 22, stiffness: 105 });
  const footerSpring = smoothSpring(frame, 95, { damping: 22, stiffness: 100 });

  // Final fade to pure studio black over last 38 frames
  const fadeOut = interpolate(
    frame,
    [SCENES.finale.duration - 42, SCENES.finale.duration],
    [1, 0],
    { extrapolateLeft: "clamp", extrapolateRight: "clamp" }
  );

  const haloRot = frame * 0.5;

  return (
    <AbsoluteFill
      style={{
        display: "flex",
        flexDirection: "column",
        alignItems: "center",
        justifyContent: "center",
        fontFamily: FONT_SANS,
        opacity: fadeOut,
      }}
    >
      {/* Real Folio AppIcon with Prismatic Breathing Halo */}
      <div style={{ position: "relative", marginBottom: 28 }}>
        <div
          style={{
            position: "absolute",
            left: "50%",
            top: "50%",
            width: 340,
            height: 340,
            marginLeft: -170,
            marginTop: -170,
            borderRadius: "50%",
            background:
              "conic-gradient(from 0deg, rgba(10,132,255,0.62), rgba(56,189,248,0.28), rgba(191,90,242,0.5), rgba(42,200,176,0.38), rgba(10,132,255,0.62))",
            filter: "blur(42px)",
            transform: `rotate(${haloRot}deg) scale(${0.6 + iconSpring * 0.45})`,
            opacity: iconSpring * 0.85,
          }}
        />
        <div
          style={{
            position: "absolute",
            left: "50%",
            top: "50%",
            width: 214,
            height: 214,
            marginLeft: -107,
            marginTop: -107,
            borderRadius: 54,
            border: "1px solid rgba(255,255,255,0.24)",
            boxShadow:
              "0 0 60px rgba(10,132,255,0.35), inset 0 1px 0 rgba(255,255,255,0.35)",
            transform: `scale(${0.75 + iconSpring * 0.25})`,
            opacity: iconSpring * 0.8,
          }}
        />
        <Img
          src={staticFile("app-icon.png")}
          style={{
            width: 170,
            height: 170,
            borderRadius: 38,
            position: "relative",
            opacity: iconSpring,
            transform: `scale(${0.72 + iconSpring * 0.28})`,
            filter: "drop-shadow(0 28px 60px rgba(10,132,255,0.48))",
          }}
        />
      </div>

      {/* Main Title */}
      <div
        style={{
          fontSize: 96,
          fontWeight: 800,
          letterSpacing: "-0.04em",
          lineHeight: 1.0,
          background:
            "linear-gradient(180deg, #ffffff 15%, #d6e2f5 65%, #8da6ce 100%)",
          WebkitBackgroundClip: "text",
          WebkitTextFillColor: "transparent",
          opacity: titleSpring,
          transform: `translateY(${interpolate(titleSpring, [0, 1], [28, 0])}px)`,
          filter: "drop-shadow(0 12px 32px rgba(0,0,0,0.5))",
        }}
      >
        Folio
      </div>

      {/* Flagship Tagline */}
      <div
        style={{
          fontSize: 30,
          fontWeight: 500,
          color: "rgba(232, 240, 255, 0.94)",
          marginTop: 14,
          letterSpacing: "0.02em",
          opacity: taglineSpring,
          transform: `translateY(${interpolate(taglineSpring, [0, 1], [20, 0])}px)`,
        }}
      >
        让 macOS 文件管理，回归原生优雅与极致效率
      </div>

      {/* 6-Pillar Symmetrical 3x2 Feature Matrix */}
      <div
        style={{
          display: "grid",
          gridTemplateColumns: "repeat(3, auto)",
          justifyContent: "center",
          gap: 14,
          marginTop: 36,
        }}
      >
        {FEATURE_PILLS.map((item, idx) => {
          const s = smoothSpring(frame, 54 + idx * 6, { damping: 22, stiffness: 125 });
          return (
            <div
              key={item.title}
              style={{
                opacity: s,
                transform: `translateY(${interpolate(s, [0, 1], [18, 0])}px) scale(${0.94 + s * 0.06})`,
                display: "inline-flex",
                alignItems: "center",
                gap: 9,
                padding: "9px 18px",
                borderRadius: 999,
                background: "rgba(255,255,255,0.065)",
                border: "1px solid rgba(255,255,255,0.15)",
                boxShadow:
                  "0 10px 28px rgba(0,0,0,0.35), inset 0 1px 0 rgba(255,255,255,0.18)",
                fontSize: 15,
                fontWeight: 500,
                color: "#ebf2ff",
              }}
            >
              <span
                style={{
                  width: 8,
                  height: 8,
                  borderRadius: "50%",
                  background: item.accent,
                  boxShadow: `0 0 12px ${item.accent}`,
                }}
              />
              <span>{item.title}</span>
            </div>
          );
        })}
      </div>

      {/* Subtle Technical Signature Footer */}
      <div
        style={{
          marginTop: 42,
          opacity: footerSpring * 0.72,
          transform: `translateY(${interpolate(footerSpring, [0, 1], [12, 0])}px)`,
          fontFamily: FONT_MONO,
          fontSize: 14,
          letterSpacing: "0.08em",
          color: "#98acc9",
        }}
      >
        DESIGNED FOR MACOS 15 – 27 · NATIVE SWIFTUI + APPKIT · VERSION 1.0
      </div>
    </AbsoluteFill>
  );
};
