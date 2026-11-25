import React from "react";
import { AbsoluteFill, Img, interpolate, staticFile, useCurrentFrame } from "remotion";
import {
  FONT_MONO,
  FONT_SANS,
  SCENES,
  sceneEnvelope,
  smoothSpring,
} from "../theme/designSystem";
import { MAIN_PROJECT_ROWS } from "../components/FolioData";
import {
  ListTableHeader,
  PaneHeaderBar,
  RightInspectorPanel,
  TreeFileRow,
} from "../components/FolioParts";
import { FolioWindowShell } from "../components/FolioWindowShell";

/**
 * ACT 1 (0.0s - 6.0s, frames 0..360):
 * Dramatic Apple x Raycast flagship reveal:
 * - 0..135: Prismatic light ring + real Folio AppIcon + "Folio" silver kinetic lockup + subtitle
 * - 125..360: Brand lockup glides upward cleanly while the 3D Liquid Glass Folio window rises
 *   from perspective tilt into commanding hero presence.
 */
export const Scene01Hero: React.FC = () => {
  const frame = useCurrentFrame();
  const env = sceneEnvelope(frame, SCENES.hero.duration, 16, 18);

  const iconSpring = smoothSpring(frame, 8, { damping: 20, stiffness: 110 });
  const titleSpring = smoothSpring(frame, 28, { damping: 22, stiffness: 115 });
  const subSpring = smoothSpring(frame, 44, { damping: 22, stiffness: 110 });
  const badgeSpring = smoothSpring(frame, 62, { damping: 22, stiffness: 115 });

  // Phase 2 handoff (at bar 2, frame 120): brand lockup smoothly retreats as Hero Window rises
  const revealWindow = smoothSpring(frame, 126, { damping: 23, stiffness: 88, mass: 1.05 });

  const brandOpacity = interpolate(frame, [118, 152], [1, 0], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });
  const brandScale = interpolate(frame, [118, 158], [1, 0.86], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });
  const brandY = interpolate(frame, [118, 158], [0, -90], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  // Hero Window 3D Entrance
  const winY = interpolate(revealWindow, [0, 1], [460, 56]);
  const winScale = interpolate(revealWindow, [0, 1], [0.76, 0.96]) + interpolate(frame, [200, 360], [0, 0.035], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });
  const winRotateX = interpolate(revealWindow, [0, 1], [22, 3.5]) - interpolate(frame, [210, 360], [0, 2.5], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });
  const winRotateY = interpolate(frame, [130, 360], [-5.5, 2.2], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  // Compact hero top caption once window is up
  const topLabelSpring = smoothSpring(frame, 152, { damping: 24, stiffness: 120 });

  // Specular light sweep across window glass bezel at beat 220..300
  const specular = interpolate(frame, [210, 310], [0, 1], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  // Prismatic rotating halo behind icon
  const haloRotate = frame * 0.45;

  return (
    <AbsoluteFill style={{ opacity: env, fontFamily: FONT_SANS }}>
      {/* PHASE 1: Iconic Brand Intro Lockup */}
      {brandOpacity > 0.01 && (
        <AbsoluteFill
          style={{
            display: "flex",
            flexDirection: "column",
            alignItems: "center",
            justifyContent: "center",
            opacity: brandOpacity,
            transform: `translateY(${brandY}px) scale(${brandScale})`,
            zIndex: 20,
          }}
        >
          {/* Prismatic Glass Ring Aura behind Icon */}
          <div style={{ position: "relative", marginBottom: 30 }}>
            <div
              style={{
                position: "absolute",
                left: "50%",
                top: "50%",
                width: 310,
                height: 310,
                marginLeft: -155,
                marginTop: -155,
                borderRadius: "50%",
                background:
                  "conic-gradient(from 0deg, rgba(10,132,255,0.6), rgba(99,102,241,0.25), rgba(56,189,248,0.55), rgba(191,90,242,0.3), rgba(10,132,255,0.6))",
                filter: "blur(36px)",
                transform: `rotate(${haloRotate}deg) scale(${interpolate(iconSpring, [0, 1], [0.4, 1])})`,
                opacity: iconSpring * 0.85,
              }}
            />

            {/* Crisp Liquid Glass Halo Ring */}
            <div
              style={{
                position: "absolute",
                left: "50%",
                top: "50%",
                width: 218,
                height: 218,
                marginLeft: -109,
                marginTop: -109,
                borderRadius: 56,
                border: "1px solid rgba(255,255,255,0.22)",
                boxShadow: "0 0 50px rgba(10,132,255,0.35), inset 0 1px 0 rgba(255,255,255,0.35)",
                transform: `scale(${interpolate(iconSpring, [0, 1], [0.7, 1])})`,
                opacity: iconSpring * 0.7,
              }}
            />

            <Img
              src={staticFile("app-icon.png")}
              style={{
                width: 176,
                height: 176,
                borderRadius: 40,
                position: "relative",
                transform: `scale(${interpolate(iconSpring, [0, 1], [0.68, 1])})`,
                opacity: iconSpring,
                filter: "drop-shadow(0 28px 56px rgba(10, 132, 255, 0.45))",
              }}
            />
          </div>

          {/* Product Name */}
          <div
            style={{
              fontSize: 94,
              fontWeight: 800,
              letterSpacing: "-0.04em",
              lineHeight: 1.02,
              background:
                "linear-gradient(180deg, #ffffff 18%, #d2def2 68%, #8ca4ca 100%)",
              WebkitBackgroundClip: "text",
              WebkitTextFillColor: "transparent",
              opacity: titleSpring,
              transform: `translateY(${interpolate(titleSpring, [0, 1], [34, 0])}px)`,
              filter: "drop-shadow(0 10px 32px rgba(0,0,0,0.5))",
            }}
          >
            Folio
          </div>

          {/* Flagship Subtitle */}
          <div
            style={{
              fontSize: 30,
              fontWeight: 500,
              letterSpacing: "0.02em",
              color: "rgba(226, 234, 248, 0.92)",
              marginTop: 14,
              opacity: subSpring,
              transform: `translateY(${interpolate(subSpring, [0, 1], [24, 0])}px)`,
            }}
          >
            重新定义 macOS 现代原生文件管理
          </div>

          {/* Subtle Tech Spec Glass Pills */}
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 12,
              marginTop: 28,
              opacity: badgeSpring,
              transform: `translateY(${interpolate(badgeSpring, [0, 1], [16, 0])}px)`,
            }}
          >
            {["SwiftUI + AppKit 混合原生", "macOS 26/27 Liquid Glass", "120Hz 极致流畅"].map(
              (text) => (
                <div
                  key={text}
                  style={{
                    padding: "7px 16px",
                    borderRadius: 999,
                    background: "rgba(255,255,255,0.065)",
                    border: "1px solid rgba(255,255,255,0.14)",
                    color: "rgba(205, 220, 245, 0.9)",
                    fontSize: 14,
                    fontWeight: 500,
                    boxShadow: "inset 0 1px 0 rgba(255,255,255,0.16)",
                  }}
                >
                  {text}
                </div>
              )
            )}
          </div>
        </AbsoluteFill>
      )}

      {/* PHASE 2: Hero 3D Liquid Glass Window Reveal */}
      {frame >= 120 && (
        <AbsoluteFill>
          {/* Compact Top Editorial Title */}
          <div
            style={{
              position: "absolute",
              top: 32,
              left: 0,
              right: 0,
              textAlign: "center",
              opacity: topLabelSpring,
              transform: `translateY(${interpolate(topLabelSpring, [0, 1], [20, 0])}px)`,
              zIndex: 25,
            }}
          >
            <div
              style={{
                display: "inline-flex",
                alignItems: "center",
                gap: 8,
                padding: "5px 14px",
                borderRadius: 999,
                background: "rgba(10,132,255,0.16)",
                border: "1px solid rgba(56,160,255,0.38)",
                color: "#7cc2ff",
                fontSize: 13,
                fontWeight: 600,
                letterSpacing: "0.06em",
                fontFamily: FONT_MONO,
                marginBottom: 8,
              }}
            >
              FINDER PRO REIMAGINED
            </div>
            <div
              style={{
                fontSize: 40,
                fontWeight: 700,
                letterSpacing: "-0.025em",
                background: "linear-gradient(180deg, #ffffff 10%, #c8d5ec 100%)",
                WebkitBackgroundClip: "text",
                WebkitTextFillColor: "transparent",
              }}
            >
              苹果原生审美 · 每一像素为效率而生
            </div>
          </div>

          {/* 3D Perspective Stage */}
          <div
            style={{
              position: "absolute",
              inset: 0,
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
              perspective: 2000,
              opacity: interpolate(revealWindow, [0, 0.35], [0, 1], {
                extrapolateLeft: "clamp",
                extrapolateRight: "clamp",
              }),
            }}
          >
            <div
              style={{
                transform: `translateY(${winY}px) scale(${winScale}) rotateX(${winRotateX}deg) rotateY(${winRotateY}deg)`,
                transformStyle: "preserve-3d",
              }}
            >
              <FolioWindowShell
                theme="dark"
                viewMode="list"
                showSidebar={true}
                showInspector={true}
                transferPercent={68}
                statusLeft="共 8 项 · 已选「FolioApp.swift」· 18.1 KB"
                specularProgress={frame >= 210 && frame <= 315 ? specular : -1}
                inspector={
                  <RightInspectorPanel
                    theme="dark"
                    fileName="FolioApp.swift"
                    fileType="Swift 源码"
                    fileSize="18.1 KB"
                    filePath="/Volumes/T9/super/filework/FolioApp.swift"
                  />
                }
              >
                <div style={{ flex: 1, display: "flex", flexDirection: "column", minWidth: 0 }}>
                  <PaneHeaderBar
                    breadcrumbs={["T9", "super", "filework"]}
                    gitBranch="main"
                    gitDirty={2}
                  />
                  <ListTableHeader />
                  <div style={{ flex: 1, paddingTop: 4 }}>
                    {MAIN_PROJECT_ROWS.map((r) => (
                      <TreeFileRow
                        key={r.id}
                        row={r}
                        isSelected={r.id === "FolioApp.swift"}
                      />
                    ))}
                  </div>
                </div>
              </FolioWindowShell>
            </div>
          </div>
        </AbsoluteFill>
      )}
    </AbsoluteFill>
  );
};
