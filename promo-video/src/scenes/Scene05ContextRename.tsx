import React from "react";
import { AbsoluteFill, interpolate, useCurrentFrame } from "remotion";
import { MAIN_PROJECT_ROWS } from "../components/FolioData";
import {
  ListTableHeader,
  PaneHeaderBar,
  TreeFileRow,
} from "../components/FolioParts";
import { FolioWindowShell } from "../components/FolioWindowShell";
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

const RENAME_PAIRS = [
  { before: "shot_01_hero.png", after: "2026_folio_hero_01.png" },
  { before: "shot_02_tree.png", after: "2026_folio_tree_02.png" },
  { before: "shot_03_dual.png", after: "2026_folio_dual_03.png" },
  { before: "shot_04_cmdk.png", after: "2026_folio_cmdk_04.png" },
  { before: "shot_05_vfs.png", after: "2026_folio_vfs_05.png" },
];

/**
 * ACT 5 (27.0s - 34.0s, local frames 0..420):
 * Level-1 Right-Click Power Context Menu + Visual Batch Rename Sheet with Live Diff
 */
export const Scene05ContextRename: React.FC = () => {
  const frame = useCurrentFrame();
  const env = sceneEnvelope(frame, SCENES.contextRename.duration, 16, 18);
  const p = DARK_PALETTE;

  const showContextMenu = frame >= 36 && frame < 168;
  const menuSpring = snappySpring(frame, 36);

  // Cursor trajectory (computed before menu highlight so highlight tracks cursor pixel-for-pixel)
  let cx = 420;
  let cy = 260;
  if (frame < 74) {
    const t = easeInOutCubic((frame - 44) / 28);
    cx = interpolate(t, [0, 1], [412, 492]);
    cy = interpolate(t, [0, 1], [248, 322]);
  } else if (frame < 160) {
    const t = easeInOutCubic((frame - 98) / 42);
    cx = interpolate(t, [0, 1], [492, 492]);
    cy = interpolate(t, [0, 1], [322, 464]);
  } else if (frame < 356) {
    const t = easeInOutCubic((frame - 310) / 36);
    cx = interpolate(t, [0, 1], [590, 912]);
    cy = interpolate(t, [0, 1], [460, 616]);
  } else {
    cx = 912;
    cy = 616;
  }

  const activeMenuIndex =
    cy < 285 ? 0 : cy < 312 ? 1 : cy < 346 ? 2 : cy < 380 ? 3 : cy < 414 ? 4 : cy < 448 ? 5 : 6;

  const showRenameModal = frame >= 168 && frame < 356;
  const modalSpring = snappySpring(frame, 168);
  const renameApplied = frame >= 356;

  // Live typing inside Batch Rename sheet
  const prefixFull = "2026_";
  const replaceFull = "folio_";
  const prefixChars = Math.floor(
    interpolate(frame, [196, 232], [0, prefixFull.length], {
      extrapolateLeft: "clamp",
      extrapolateRight: "clamp",
    })
  );
  const replaceChars = Math.floor(
    interpolate(frame, [240, 282], [0, replaceFull.length], {
      extrapolateLeft: "clamp",
      extrapolateRight: "clamp",
    })
  );
  const prefixTyped = prefixFull.slice(0, prefixChars);
  const replaceTyped = replaceFull.slice(0, replaceChars);
  const seqActive = frame >= 286;

  // Camera framing
  const menuZoom = easeInOutCubic((frame - 22) / 40);
  const modalZoom = easeInOutCubic((frame - 164) / 44);
  const scale = 0.96 + menuZoom * 0.14 - modalZoom * 0.04;
  const tx = menuZoom * 110 * (1 - modalZoom);
  const ty = 56 + menuZoom * 18 * (1 - modalZoom);
  const rotY = interpolate(frame, [0, 165, 420], [-2.5, 3.0, -1.8], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  const cursorOpacity = interpolate(frame, [16, 28, 382, 405], [0, 1, 1, 0], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  const menuItems = [
    { label: "在新标签页中打开", shortcut: "⌘Click", highlight: false },
    { label: "在双栏另一侧打开", shortcut: "⌘⌥Click", highlight: false },
    { label: "复制绝对路径", shortcut: "⌘⌥C", highlight: true, sepAfter: true },
    { label: "在 Cursor 中打开", shortcut: "", highlight: false },
    { label: "在终端中打开", shortcut: "⌘⇧T", highlight: false, sepAfter: true },
    { label: "新建文件 ▸ Markdown / Swift", shortcut: "⌘⌥N", highlight: false },
    { label: "批量重命名… (5 项)", shortcut: "⌘⇧R", highlight: true },
  ];

  const enter = smoothSpring(frame, 0, { damping: 24, stiffness: 120 });

  return (
    <AbsoluteFill style={{ opacity: env }}>
      <KineticHeader
        frame={frame}
        eyebrow="POWER CONTEXT MENU · VISUAL BATCH RENAME"
        title={
          showRenameModal || renameApplied
            ? "可视化批量重命名 · 实时 Diff 预览"
            : "高频痛点 · 右键一级菜单直出"
        }
        subtitle={
          showRenameModal || renameApplied
            ? "支持前缀模板、正则捕获组、序号递增与冲突检测，整批执行支持 ⌘Z 一键撤销"
            : "复制绝对路径、新标签打开、Cursor / 终端联动、新建模板，告别多层菜单翻找"
        }
        accentColor="#38bdf8"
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
            transform: `translate(${tx}px, ${ty + interpolate(enter, [0, 1], [32, 0])}px) scale(${scale}) rotateX(1.8deg) rotateY(${rotY}deg)`,
          }}
        >
          <FolioWindowShell
            theme="dark"
            viewMode="list"
            showSidebar={true}
            showInspector={false}
            statusLeft={
              renameApplied
                ? "共 8 项 · 批量重命名已完成 (5 项已更新)"
                : "共 8 项 · 已多选 5 项"
            }
            toastMessage={
              renameApplied
                ? "批量重命名完成（5 项），支持 ⌘Z 一键整批撤销"
                : null
            }
            overlays={
              <>
                {/* Liquid Glass Context Menu */}
                {showContextMenu && (
                  <div
                    style={{
                      position: "absolute",
                      left: 416,
                      top: 236,
                      width: 292,
                      padding: 7,
                      borderRadius: 14,
                      background: p.popoverBg,
                      border: `1px solid ${p.borderStrong}`,
                      boxShadow:
                        "0 28px 64px rgba(0,0,0,0.68), inset 0 1px 0 rgba(255,255,255,0.22)",
                      zIndex: 60,
                      opacity: menuSpring,
                      transform: `scale(${0.92 + menuSpring * 0.08}) translateY(${(1 - menuSpring) * -8}px)`,
                      transformOrigin: "top left",
                    }}
                  >
                    {menuItems.map((m, idx) => {
                      const isActive = idx === activeMenuIndex;
                      return (
                        <React.Fragment key={m.label}>
                          <div
                            style={{
                              height: 31,
                              padding: "0 10px",
                              borderRadius: 8,
                              display: "flex",
                              alignItems: "center",
                              justifyContent: "space-between",
                              background: isActive ? p.accent : "transparent",
                              color: isActive
                                ? "#ffffff"
                                : m.highlight
                                  ? "#e8f2ff"
                                  : p.text,
                              fontSize: 12.5,
                              fontWeight: isActive || m.highlight ? 600 : 400,
                            }}
                          >
                            <span>{m.label}</span>
                            {m.shortcut && (
                              <span
                                style={{
                                  fontFamily: FONT_MONO,
                                  fontSize: 11,
                                  color: isActive ? "rgba(255,255,255,0.88)" : p.text3,
                                }}
                              >
                                {m.shortcut}
                              </span>
                            )}
                          </div>
                          {m.sepAfter && (
                            <div
                              style={{
                                height: 1,
                                background: p.border,
                                margin: "4px 6px",
                              }}
                            />
                          )}
                        </React.Fragment>
                      );
                    })}
                  </div>
                )}

                {/* Visual Batch Rename Sheet Modal */}
                {showRenameModal && (
                  <div
                    style={{
                      position: "absolute",
                      inset: 0,
                      background: `rgba(4, 6, 12, ${0.46 * modalSpring})`,
                      display: "flex",
                      alignItems: "center",
                      justifyContent: "center",
                      zIndex: 65,
                    }}
                  >
                    <div
                      style={{
                        width: 720,
                        padding: 20,
                        borderRadius: 18,
                        background: p.popoverBg,
                        border: `1px solid ${p.borderStrong}`,
                        boxShadow:
                          "0 36px 90px rgba(0,0,0,0.75), 0 0 40px rgba(10,132,255,0.18), inset 0 1px 0 rgba(255,255,255,0.22)",
                        opacity: modalSpring,
                        transform: `scale(${0.93 + modalSpring * 0.07}) translateY(${(1 - modalSpring) * 16}px)`,
                        display: "flex",
                        flexDirection: "column",
                        gap: 14,
                      }}
                    >
                      {/* Header */}
                      <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between" }}>
                        <div style={{ display: "flex", alignItems: "center", gap: 9 }}>
                          <span style={{ fontSize: 16, fontWeight: 700, color: p.text }}>
                            可视化批量重命名
                          </span>
                          <span
                            style={{
                              fontSize: 11.5,
                              fontWeight: 600,
                              color: p.accent,
                              background: p.accentSoft,
                              padding: "2px 9px",
                              borderRadius: 999,
                            }}
                          >
                            共 5 项
                          </span>
                        </div>
                        <span style={{ fontSize: 12, color: p.text3 }}>支持正则 · 日期变量 · 递增序号</span>
                      </div>

                      {/* Rule Inputs */}
                      <div
                        style={{
                          padding: 13,
                          borderRadius: 12,
                          background: p.canvasAlt,
                          border: `1px solid ${p.border}`,
                          display: "grid",
                          gridTemplateColumns: "1fr 1fr 1fr",
                          gap: 10,
                        }}
                      >
                        <div>
                          <div style={{ fontSize: 11, color: p.text3, marginBottom: 5 }}>
                            添加前缀模板
                          </div>
                          <div
                            style={{
                              height: 32,
                              padding: "0 10px",
                              borderRadius: 8,
                              background: p.canvas,
                              border: `1px solid ${frame >= 190 && frame <= 236 ? p.accent : p.borderStrong}`,
                              display: "flex",
                              alignItems: "center",
                              fontFamily: FONT_MONO,
                              fontSize: 12.5,
                              color: p.text,
                            }}
                          >
                            <span>{prefixTyped}</span>
                            {frame >= 190 && frame <= 236 && (
                              <span style={{ color: p.accent, marginLeft: 1 }}>|</span>
                            )}
                          </div>
                        </div>

                        <div>
                          <div style={{ fontSize: 11, color: p.text3, marginBottom: 5 }}>
                            查找 <span style={{ fontFamily: FONT_MONO }}>shot_\d+_</span> 替换为
                          </div>
                          <div
                            style={{
                              height: 32,
                              padding: "0 10px",
                              borderRadius: 8,
                              background: p.canvas,
                              border: `1px solid ${frame >= 238 && frame <= 284 ? p.accent : p.borderStrong}`,
                              display: "flex",
                              alignItems: "center",
                              fontFamily: FONT_MONO,
                              fontSize: 12.5,
                              color: p.text,
                            }}
                          >
                            <span>{replaceTyped}</span>
                            {frame >= 238 && frame <= 284 && (
                              <span style={{ color: p.accent, marginLeft: 1 }}>|</span>
                            )}
                          </div>
                        </div>

                        <div>
                          <div style={{ fontSize: 11, color: p.text3, marginBottom: 5 }}>
                            递增序列号
                          </div>
                          <div
                            style={{
                              height: 32,
                              padding: "0 10px",
                              borderRadius: 8,
                              background: seqActive ? p.accentSoft : p.canvas,
                              border: `1px solid ${seqActive ? p.selectedBorder : p.border}`,
                              display: "flex",
                              alignItems: "center",
                              justifyContent: "space-between",
                              fontSize: 12,
                              color: seqActive ? p.accent : p.text2,
                              fontWeight: 600,
                            }}
                          >
                            <span>末尾 _01, _02…</span>
                            <span>{seqActive ? "✓" : ""}</span>
                          </div>
                        </div>
                      </div>

                      {/* Live Diff Preview Table */}
                      <div>
                        <div style={{ display: "flex", justifyContent: "space-between", fontSize: 12, marginBottom: 6 }}>
                          <span style={{ fontWeight: 600, color: p.text2 }}>
                            实时变更预览（改前 → 改后）
                          </span>
                          <span style={{ color: p.accent, fontWeight: 600 }}>
                            将变更 5 项 · 0 冲突
                          </span>
                        </div>
                        <div
                          style={{
                            borderRadius: 11,
                            background: p.canvas,
                            border: `1px solid ${p.border}`,
                            padding: 8,
                            display: "flex",
                            flexDirection: "column",
                            gap: 5,
                          }}
                        >
                          {RENAME_PAIRS.map((item, idx) => {
                            const stem = item.before.replace(/^shot_\d+_/, "").replace(".png", "");
                            const liveAfter = `${prefixTyped}${replaceTyped || "shot_0" + (idx + 1) + "_"}${stem}${seqActive ? `_0${idx + 1}` : ""}.png`;
                            const changed = liveAfter !== item.before;
                            return (
                              <div
                                key={item.before}
                                style={{
                                  padding: "6px 10px",
                                  borderRadius: 7,
                                  background: p.hover,
                                  display: "grid",
                                  gridTemplateColumns: "1fr 26px 1.25fr",
                                  alignItems: "center",
                                  fontFamily: FONT_MONO,
                                  fontSize: 12,
                                }}
                              >
                                <span style={{ color: p.text2 }}>{item.before}</span>
                                <span style={{ color: changed ? p.accent : p.text3, textAlign: "center", fontWeight: 700 }}>
                                  →
                                </span>
                                <span style={{ color: changed ? "#58b4ff" : p.text3, fontWeight: changed ? 600 : 400 }}>
                                  {liveAfter}
                                </span>
                              </div>
                            );
                          })}
                        </div>
                      </div>

                      {/* Footer Buttons */}
                      <div style={{ display: "flex", justifyContent: "flex-end", gap: 10 }}>
                        <div
                          style={{
                            padding: "7px 14px",
                            borderRadius: 9,
                            background: p.hover,
                            color: p.text2,
                            fontSize: 12.5,
                          }}
                        >
                          取消
                        </div>
                        <div
                          style={{
                            padding: "7px 16px",
                            borderRadius: 9,
                            background: "linear-gradient(180deg, #1b91ff 0%, #006be6 100%)",
                            color: "#ffffff",
                            fontSize: 12.5,
                            fontWeight: 600,
                            boxShadow:
                              frame >= 338
                                ? "0 0 28px rgba(10,132,255,0.75)"
                                : "0 4px 14px rgba(10,132,255,0.35)",
                            transform: frame >= 346 && frame <= 354 ? "scale(0.96)" : "scale(1)",
                          }}
                        >
                          应用重命名（支持 ⌘Z 整批撤销）
                        </div>
                      </div>
                    </div>
                  </div>
                )}

                <MacCursor
                  x={cx}
                  y={cy}
                  opacity={cursorOpacity}
                  clickFrames={[36, 158, 348]}
                  frame={frame}
                />
              </>
            }
          >
            <div style={{ flex: 1, display: "flex", flexDirection: "column" }}>
              <PaneHeaderBar
                breadcrumbs={["T9", "super", "filework", "assets"]}
                gitBranch="main"
                gitDirty={2}
              />
              <ListTableHeader />
              <div style={{ flex: 1, paddingTop: 4 }}>
                {RENAME_PAIRS.map((pair, idx) => (
                  <TreeFileRow
                    key={pair.before}
                    row={{
                      id: pair.before,
                      name: (renameApplied ? pair.after : pair.before).replace(".png", ""),
                      ext: ".png",
                      kind: "image",
                      typeLabel: "PNG 图像",
                      size: `${(2.4 + idx * 0.5).toFixed(1)} MB`,
                      modified: "今天 10:18",
                      depth: 0,
                      tag: idx === 0 ? "blue" : undefined,
                    }}
                    isSelected={true}
                  />
                ))}
                {MAIN_PROJECT_ROWS.slice(0, 3).map((r) => (
                  <TreeFileRow key={r.id} row={r} />
                ))}
              </div>
            </div>
          </FolioWindowShell>
        </div>
      </div>

      <KeycapHUD
        frame={frame}
        appearFrame={136}
        pressFrame={158}
        exitFrame={210}
        keys={["⌘", "⇧", "R"]}
        label="唤起可视化批量重命名"
        accentColor="#38bdf8"
        bottom={38}
      />
    </AbsoluteFill>
  );
};
