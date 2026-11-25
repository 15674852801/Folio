import React from "react";
import { AbsoluteFill, interpolate, useCurrentFrame } from "remotion";
import { DOWNLOADS_ROWS, MAIN_PROJECT_ROWS } from "../components/FolioData";
import {
  ListTableHeader,
  PaneHeaderBar,
  TreeFileRow,
} from "../components/FolioParts";
import { FolioWindowShell } from "../components/FolioWindowShell";
import { FileKindIcon } from "../components/Icons";
import { KeycapHUD } from "../components/KeycapHUD";
import { KineticHeader } from "../components/KineticHeader";
import { MacCursor } from "../components/MacCursor";
import {
  DARK_PALETTE,
  FONT_MONO,
  SCENES,
  easeInOutCubic,
  sceneEnvelope,
  smoothSpring,
  snappySpring,
} from "../theme/designSystem";

/**
 * ACT 3 (13.0s - 20.0s, local frames 0..420):
 * 3 Classic Views (Grid with live zoom -> Miller Columns) + Instant Dual-Pane Split (Cmd+\)
 * + 2pt glowing active focus indicator + cross-pane drag & drop!
 * - f0..f115: Icon Grid View with smooth thumbnail zoom slider expansion
 * - f115..f205: Miller Columns View (3 silky columns + clean inline preview)
 * - f205..f420: Keycap ⌘\ snaps -> Instant Dual-Pane (`filework` | `Downloads`)
 *               Cursor drags `LiquidGlass-Hero.png` smoothly from Left Pane -> Right Pane!
 */
export const Scene03ViewsDualPane: React.FC = () => {
  const frame = useCurrentFrame();
  const env = sceneEnvelope(frame, SCENES.viewsDualPane.duration, 16, 18);
  const p = DARK_PALETTE;

  const isDual = frame >= 214;
  const viewMode: "list" | "grid" | "columns" =
    isDual ? "list" : frame >= 112 ? "columns" : "grid";

  // Grid zoom animation (frames 25..95)
  const gridZoom = interpolate(frame, [24, 88], [0.35, 0.85], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });
  const cardWidth = interpolate(gridZoom, [0.35, 0.85], [142, 188]);

  // Dual pane split spring
  const dualSpring = snappySpring(frame, 214);

  // Drag card from Left Pane to Right Pane (frames 285..365)
  const dragProgress = easeInOutCubic((frame - 286) / 68);
  const isDragging = frame >= 282 && frame <= 362;
  const droppedInRight = frame >= 362;

  // Camera framing
  const dualZoom = easeInOutCubic((frame - 210) / 50);
  const scale = 0.96 + dualZoom * 0.04;
  const rotY = interpolate(frame, [0, 210, 420], [-3.2, 2.2, -1.6], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });
  const rotX = 2.0 - dualZoom * 0.8;

  // Cursor tracks view switcher & drag path
  let cx = 960;
  let cy = 24;
  if (frame < 112) {
    const t = easeInOutCubic((frame - 68) / 40);
    cx = interpolate(t, [0, 1], [890, 962]);
    cy = interpolate(t, [0, 1], [24, 24]);
  } else if (frame < 214) {
    const t = easeInOutCubic((frame - 165) / 42);
    cx = interpolate(t, [0, 1], [962, 1044]);
    cy = interpolate(t, [0, 1], [24, 24]);
  } else if (frame < 282) {
    const t = easeInOutCubic((frame - 235) / 42);
    cx = interpolate(t, [0, 1], [1044, 418]);
    cy = interpolate(t, [0, 1], [24, 286]);
  } else if (frame <= 362) {
    cx = interpolate(dragProgress, [0, 1], [418, 972]);
    cy = interpolate(dragProgress, [0, 1], [286, 250]) - Math.sin(dragProgress * Math.PI) * 32;
  } else {
    cx = 972;
    cy = 250;
  }

  const cursorOpacity = interpolate(frame, [40, 56, 392, 412], [0, 1, 1, 0], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  const rightRows = droppedInRight
    ? [
        MAIN_PROJECT_ROWS.find((r) => r.id === "LiquidGlass-Hero.png")!,
        ...DOWNLOADS_ROWS,
      ]
    : DOWNLOADS_ROWS;

  const enter = smoothSpring(frame, 0, { damping: 24, stiffness: 120 });

  return (
    <AbsoluteFill style={{ opacity: env }}>
      <KineticHeader
        frame={frame}
        eyebrow="THREE VIEWS · INSTANT DUAL-PANE"
        title={
          isDual
            ? "⌘\\ 一键左右双栏 · 跨窗格丝滑拖拽"
            : viewMode === "grid"
              ? "图标网格视图 · 无级高清缩略图缩放"
              : "Miller Columns 分栏视图 · 纵览全局层级"
        }
        subtitle={
          isDual
            ? "顶部 2pt 蓝光焦点条清晰区分激活窗格，整理文件效率翻倍"
            : "AppKit 原生虚拟化渲染，列表 / 网格 / 分栏 120Hz 瞬时切换"
        }
        accentColor="#0a84ff"
      />

      <div
        style={{
          position: "absolute",
          inset: 0,
          display: "flex",
          alignItems: "center",
          justifyContent: "center",
          perspective: 2000,
        }}
      >
        <div
          style={{
            transform: `translateY(${56 + interpolate(enter, [0, 1], [30, 0])}px) scale(${scale}) rotateX(${rotX}deg) rotateY(${rotY}deg)`,
          }}
        >
          <FolioWindowShell
            theme="dark"
            viewMode={viewMode}
            isDualPane={isDual}
            showSidebar={true}
            showInspector={false}
            gridZoom={viewMode === "grid" ? gridZoom : null}
            statusLeft={
              isDual
                ? `双栏模式 · 当前焦点：${frame >= 330 ? "右侧窗格 (Downloads)" : "左侧窗格 (filework)"}`
                : `共 8 项 · ${viewMode === "grid" ? "图标网格视图" : "Miller Columns 分栏"}`
            }
            toastMessage={
              droppedInRight ? "已复制「LiquidGlass-Hero.png」至 Downloads" : null
            }
            overlays={
              <>
                {/* Floating Translucent Drag Ghost Pill */}
                {isDragging && (
                  <div
                    style={{
                      position: "absolute",
                      left: cx - 96,
                      top: cy - 22,
                      padding: "8px 14px",
                      borderRadius: 12,
                      background: "rgba(22, 30, 48, 0.92)",
                      border: `1.5px solid ${p.accent}`,
                      boxShadow: `0 20px 50px rgba(0,0,0,0.6), 0 0 28px ${p.accentGlow}`,
                      display: "flex",
                      alignItems: "center",
                      gap: 9,
                      zIndex: 75,
                      transform: "rotate(-2deg) scale(1.04)",
                    }}
                  >
                    <FileKindIcon kind="image" size={20} />
                    <div>
                      <div style={{ fontSize: 12.5, fontWeight: 600, color: "#fff" }}>
                        LiquidGlass-Hero.png
                      </div>
                      <div style={{ fontSize: 10.5, color: "#7cc2ff", fontFamily: FONT_MONO }}>
                        3.6 MB · 拖拽复制到右侧窗格
                      </div>
                    </div>
                  </div>
                )}

                <MacCursor
                  x={cx}
                  y={cy}
                  opacity={cursorOpacity}
                  clickFrames={[112, 214, 286, 362]}
                  frame={frame}
                />
              </>
            }
          >
            {/* VIEW 1: ICON GRID */}
            {viewMode === "grid" && (
              <div style={{ flex: 1, display: "flex", flexDirection: "column", minWidth: 0 }}>
                <PaneHeaderBar
                  breadcrumbs={["T9", "super", "filework"]}
                  gitBranch="main"
                  gitDirty={2}
                />
                <div
                  style={{
                    flex: 1,
                    padding: 24,
                    display: "flex",
                    flexWrap: "wrap",
                    gap: 18,
                    alignContent: "flex-start",
                  }}
                >
                  {MAIN_PROJECT_ROWS.map((item, idx) => {
                    const cardAnim = snappySpring(frame, idx * 3);
                    const isSel = item.id === "LiquidGlass-Hero.png";
                    return (
                      <div
                        key={item.id}
                        style={{
                          width: cardWidth,
                          padding: 12,
                          borderRadius: 14,
                          background: isSel ? p.selected : p.canvasAlt,
                          border: `1px solid ${isSel ? p.selectedBorder : p.border}`,
                          display: "flex",
                          flexDirection: "column",
                          alignItems: "center",
                          gap: 9,
                          opacity: cardAnim,
                          transform: `scale(${0.92 + cardAnim * 0.08})`,
                        }}
                      >
                        <div
                          style={{
                            width: "100%",
                            height: cardWidth * 0.62,
                            borderRadius: 10,
                            background: item.gradient
                              ? `linear-gradient(135deg, ${item.gradient[0]}, ${item.gradient[1]}, ${item.gradient[2]})`
                              : "rgba(255,255,255,0.035)",
                            border: "1px solid rgba(255,255,255,0.1)",
                            display: "flex",
                            alignItems: "center",
                            justifyContent: "center",
                            position: "relative",
                            overflow: "hidden",
                          }}
                        >
                          {!item.gradient ? (
                            <FileKindIcon kind={item.kind} size={46} />
                          ) : (
                            <div
                              style={{
                                width: "58%",
                                height: "54%",
                                borderRadius: 10,
                                background: "rgba(255,255,255,0.22)",
                                border: "1px solid rgba(255,255,255,0.45)",
                              }}
                            />
                          )}
                        </div>
                        <div style={{ textAlign: "center", width: "100%" }}>
                          <div
                            style={{
                              fontSize: 12.5,
                              fontWeight: isSel ? 600 : 500,
                              color: p.text,
                              overflow: "hidden",
                              textOverflow: "ellipsis",
                              whiteSpace: "nowrap",
                            }}
                          >
                            {item.name}
                            {item.ext ?? ""}
                          </div>
                          <div style={{ fontSize: 11, color: p.text3, marginTop: 2 }}>
                            {item.dims ?? item.size}
                          </div>
                        </div>
                      </div>
                    );
                  })}
                </div>
              </div>
            )}

            {/* VIEW 2: MILLER COLUMNS */}
            {viewMode === "columns" && (
              <div style={{ flex: 1, display: "flex", flexDirection: "column", minWidth: 0 }}>
                <PaneHeaderBar
                  breadcrumbs={["T9", "super", "filework", "Packages", "FolioVFS"]}
                  gitBranch="main"
                  gitDirty={2}
                />
                <div style={{ flex: 1, display: "grid", gridTemplateColumns: "240px 240px 260px 1fr", minHeight: 0 }}>
                  {/* Col 1 */}
                  <div style={{ borderRight: `1px solid ${p.border}`, padding: 8 }}>
                    {["docs", "Packages", "release-v1.0.zip", "FolioApp.swift", "LiquidGlass-Hero.png", "README.md"].map(
                      (name) => {
                        const sel = name === "Packages";
                        return (
                          <div
                            key={name}
                            style={{
                              height: 32,
                              padding: "0 10px",
                              borderRadius: 7,
                              display: "flex",
                              alignItems: "center",
                              justifyContent: "space-between",
                              background: sel ? p.selected : "transparent",
                              border: sel ? `1px solid ${p.selectedBorder}` : "1px solid transparent",
                              fontSize: 12.5,
                              fontWeight: sel ? 600 : 400,
                              color: sel ? p.accent : p.text,
                              marginBottom: 2,
                            }}
                          >
                            <span style={{ display: "flex", alignItems: "center", gap: 7 }}>
                              <FileKindIcon
                                kind={name.includes(".") ? (name.endsWith(".zip") ? "archive" : name.endsWith(".png") ? "image" : "swift") : "folder"}
                                size={15}
                              />
                              <span>{name}</span>
                            </span>
                            {!name.includes(".") && <span style={{ opacity: 0.6 }}>›</span>}
                          </div>
                        );
                      }
                    )}
                  </div>
                  {/* Col 2 */}
                  <div style={{ borderRight: `1px solid ${p.border}`, padding: 8 }}>
                    {["FolioVFS", "FolioDesignSystem", "FolioTransfer", "FolioBrowserViews"].map(
                      (name) => {
                        const sel = name === "FolioVFS";
                        return (
                          <div
                            key={name}
                            style={{
                              height: 32,
                              padding: "0 10px",
                              borderRadius: 7,
                              display: "flex",
                              alignItems: "center",
                              justifyContent: "space-between",
                              background: sel ? p.selected : "transparent",
                              border: sel ? `1px solid ${p.selectedBorder}` : "1px solid transparent",
                              fontSize: 12.5,
                              fontWeight: sel ? 600 : 400,
                              color: sel ? p.accent : p.text,
                              marginBottom: 2,
                            }}
                          >
                            <span style={{ display: "flex", alignItems: "center", gap: 7 }}>
                              <FileKindIcon kind="folder" size={15} />
                              <span>{name}</span>
                            </span>
                            <span style={{ opacity: 0.6 }}>›</span>
                          </div>
                        );
                      }
                    )}
                  </div>
                  {/* Col 3 */}
                  <div style={{ borderRight: `1px solid ${p.border}`, padding: 8 }}>
                    {[
                      "LocalFileProvider.swift",
                      "ArchiveFileProvider.swift",
                      "RemoteSFTPProvider.swift",
                      "FolioVFS.swift",
                      "VFSRouter.swift",
                    ].map((name) => {
                      const sel = name === "FolioVFS.swift";
                      return (
                        <div
                          key={name}
                          style={{
                            height: 32,
                            padding: "0 10px",
                            borderRadius: 7,
                            display: "flex",
                            alignItems: "center",
                            gap: 7,
                            background: sel ? p.selected : "transparent",
                            border: sel ? `1px solid ${p.selectedBorder}` : "1px solid transparent",
                            fontSize: 12.5,
                            fontWeight: sel ? 600 : 400,
                            color: sel ? p.accent : p.text,
                            marginBottom: 2,
                          }}
                        >
                          <FileKindIcon kind="swift" size={15} />
                          <span>{name}</span>
                        </div>
                      );
                    })}
                  </div>
                  {/* Col 4: Integrated Miller Preview */}
                  <div
                    style={{
                      padding: 20,
                      display: "flex",
                      flexDirection: "column",
                      alignItems: "center",
                      justifyContent: "center",
                      gap: 10,
                      background: p.canvasAlt,
                    }}
                  >
                    <FileKindIcon kind="swift" size={56} />
                    <div style={{ fontSize: 15, fontWeight: 700, color: p.text }}>
                      FolioVFS.swift
                    </div>
                    <div style={{ fontSize: 12, color: p.text2 }}>
                      Swift 源码 · 6.4 KB · Git 修改
                    </div>
                    <div
                      style={{
                        marginTop: 6,
                        padding: "8px 14px",
                        borderRadius: 10,
                        background: p.canvas,
                        border: `1px solid ${p.border}`,
                        fontFamily: FONT_MONO,
                        fontSize: 11,
                        color: "#38bdf8",
                      }}
                    >
                      protocol FileSystemProvider: Sendable
                    </div>
                  </div>
                </div>
              </div>
            )}

            {/* VIEW 3: INSTANT DUAL-PANE SPLIT */}
            {isDual && (
              <div style={{ flex: 1, display: "flex", minWidth: 0 }}>
                {/* Left Pane */}
                <div
                  style={{
                    width: `${interpolate(dualSpring, [0, 1], [100, 50])}%`,
                    display: "flex",
                    flexDirection: "column",
                    borderRight: `1px solid ${p.borderStrong}`,
                    minWidth: 0,
                  }}
                >
                  <PaneHeaderBar
                    isActive={frame < 330}
                    breadcrumbs={["T9", "super", "filework"]}
                    gitBranch="main"
                    gitDirty={2}
                    compact={true}
                  />
                  <ListTableHeader compact={true} />
                  <div style={{ flex: 1, paddingTop: 4 }}>
                    {MAIN_PROJECT_ROWS.map((r) => (
                      <TreeFileRow
                        key={r.id}
                        row={r}
                        compact={true}
                        isPaneActive={frame < 330}
                        isSelected={r.id === "LiquidGlass-Hero.png"}
                      />
                    ))}
                  </div>
                </div>

                {/* Right Pane */}
                <div
                  style={{
                    flex: 1,
                    display: "flex",
                    flexDirection: "column",
                    minWidth: 0,
                    opacity: dualSpring,
                    background:
                      isDragging && dragProgress > 0.55
                        ? "rgba(10, 132, 255, 0.06)"
                        : "transparent",
                  }}
                >
                  <PaneHeaderBar
                    isActive={frame >= 330}
                    breadcrumbs={["~", "Downloads"]}
                    compact={true}
                  />
                  <ListTableHeader compact={true} />
                  <div style={{ flex: 1, paddingTop: 4 }}>
                    {rightRows.map((r) => (
                      <TreeFileRow
                        key={r.id}
                        row={r}
                        compact={true}
                        isPaneActive={frame >= 330}
                        isSelected={droppedInRight && r.id === "LiquidGlass-Hero.png"}
                      />
                    ))}
                  </div>
                </div>
              </div>
            )}
          </FolioWindowShell>
        </div>
      </div>

      <KeycapHUD
        frame={frame}
        appearFrame={190}
        pressFrame={214}
        exitFrame={390}
        keys={["⌘", "\\"]}
        label="一键秒切左右双栏"
        accentColor="#0a84ff"
        bottom={38}
      />
    </AbsoluteFill>
  );
};
