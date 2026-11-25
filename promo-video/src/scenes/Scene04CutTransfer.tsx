import React from "react";
import { AbsoluteFill, interpolate, useCurrentFrame } from "remotion";
import { DOWNLOADS_ROWS, MAIN_PROJECT_ROWS } from "../components/FolioData";
import {
  ListTableHeader,
  PaneHeaderBar,
  TreeFileRow,
} from "../components/FolioParts";
import { FolioWindowShell } from "../components/FolioWindowShell";
import { KeycapHUD } from "../components/KeycapHUD";
import { KineticHeader } from "../components/KineticHeader";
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
 * ACT 4 (20.0s - 27.0s, local frames 0..420):
 * True Cmd+X Ghost Cut + Atomic Cmd+V Move + Independent Transfer Queue Popover with Sparkline
 * - f0..f85: 2 items selected in Left Pane (`release-v1.0.zip`, `Demo-Preview.mov`)
 * - f85: Keycap ⌘X presses -> selected items immediately enter 50% translucent dashed blue Ghost Cut state
 *        + bottom status bar displays `已剪切 2 项 · 按 ⌘V 移动 / Esc 取消`
 * - f185: Focus switches to Right Pane (`sftp://prod-tokyo`) -> Keycap ⌘V presses -> atomic move begins!
 * - f225..f420: Top-right green-dot progress pill expands into Liquid Glass Transfer Queue Popover
 *               with animated progress bar (38% -> 94%), real-time speed sparkline (84.6 MB/s), Pause button,
 *               and completed history card!
 */
export const Scene04CutTransfer: React.FC = () => {
  const frame = useCurrentFrame();
  const env = sceneEnvelope(frame, SCENES.cutTransfer.duration, 16, 18);
  const p = DARK_PALETTE;

  const isCut = frame >= 86 && frame < 190;
  const isMoved = frame >= 190;
  const showTransferPopover = frame >= 224;
  const popoverSpring = snappySpring(frame, 224);

  const transferPct = Math.round(
    interpolate(frame, [190, 390], [22, 94], {
      extrapolateLeft: "clamp",
      extrapolateRight: "clamp",
    })
  );

  // Camera glides from Left Pane (Ghost Cut macro) to balanced Transfer Queue Popover focus!
  const zoomLeft = easeInOutCubic((frame - 30) / 48);
  const panToQueue = easeInOutCubic((frame - 210) / 62);

  const scale = 0.93 + zoomLeft * 0.08 + panToQueue * 0.09;
  const tx = zoomLeft * 110 - panToQueue * 270;
  const ty = 46 + zoomLeft * 4 + panToQueue * 64;
  const rotY = 2.8 - panToQueue * 5.8;
  const rotX = 1.8 - panToQueue * 0.4;

  const cutIds = new Set(["release.zip", "Demo-Preview.mov"]);
  const leftRows = isMoved
    ? MAIN_PROJECT_ROWS.filter((r) => !cutIds.has(r.id))
    : MAIN_PROJECT_ROWS;
  const rightRows = isMoved
    ? [
        ...MAIN_PROJECT_ROWS.filter((r) => cutIds.has(r.id)),
        ...DOWNLOADS_ROWS,
      ]
    : DOWNLOADS_ROWS;

  // Animated sparkline points for Transfer Queue speed graph
  const sparkBase = [46, 54, 68, 63, 74, 82, 79, 86, 84, 91, 88, 85, 89, 86];
  const visibleSparkCount = Math.max(
    4,
    Math.min(
      sparkBase.length,
      Math.floor(
        interpolate(frame, [224, 390], [4, sparkBase.length], {
          extrapolateLeft: "clamp",
          extrapolateRight: "clamp",
        })
      )
    )
  );
  const sparkPath = sparkBase
    .slice(0, visibleSparkCount)
    .map((val, i) => {
      const x = (i / (sparkBase.length - 1)) * 316;
      const y = 30 - ((val - 35) / 65) * 26;
      return `${i === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`;
    })
    .join(" ");

  const enter = smoothSpring(frame, 0, { damping: 24, stiffness: 120 });

  return (
    <AbsoluteFill style={{ opacity: env }}>
      <KineticHeader
        frame={frame}
        eyebrow="TRUE CMD+X CUT · TRANSFER QUEUE ENGINE"
        title={
          showTransferPopover
            ? "独立传输任务队列 · 实时速率与断点续传"
            : "真正意义上的 ⌘X 幽灵剪切"
        }
        subtitle={
          showTransferPopover
            ? "跨盘与远程传输独立排队，支持暂停、限速、冲突对比与 ⌘Z 完整事务撤销"
            : "告别反直觉操作：按下 ⌘X 立即进入 50% 透明虚线幽灵态，⌘V 原子移动，Esc 随时取消"
        }
        accentColor={showTransferPopover ? "#30d158" : "#0a84ff"}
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
            transform: `translate(${tx}px, ${ty + interpolate(enter, [0, 1], [32, 0])}px) scale(${scale}) rotateX(${rotX}deg) rotateY(${rotY}deg)`,
          }}
        >
          <FolioWindowShell
            theme="dark"
            viewMode="list"
            isDualPane={true}
            showSidebar={true}
            showInspector={false}
            transferPercent={isMoved ? transferPct : null}
            transferActive={showTransferPopover}
            cutBanner={isCut ? "已剪切 2 项 · 按 ⌘V 移动 / Esc 取消" : null}
            statusLeft={
              isCut
                ? "左侧窗格 · 已选中 2 项进入剪切队列 (172.7 MB)"
                : isMoved
                  ? "正在移动 2 项至目标目录 · 支持 ⌘Z 撤回"
                  : "左侧窗格 · 已选 2 项 · 172.7 MB"
            }
            overlays={
              showTransferPopover ? (
                <div
                  style={{
                    position: "absolute",
                    top: 56,
                    right: 112,
                    width: 372,
                    padding: 15,
                    borderRadius: 18,
                    background: p.popoverBg,
                    border: `1px solid ${p.borderStrong}`,
                    boxShadow:
                      "0 28px 70px rgba(0,0,0,0.68), 0 0 40px rgba(10,132,255,0.22), inset 0 1px 0 rgba(255,255,255,0.24)",
                    zIndex: 60,
                    opacity: popoverSpring,
                    transform: `translateY(${(1 - popoverSpring) * -14}px) scale(${0.95 + popoverSpring * 0.05})`,
                    display: "flex",
                    flexDirection: "column",
                    gap: 11,
                  }}
                >
                  {/* Header */}
                  <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
                    <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                      <span style={{ fontSize: 14, fontWeight: 700, color: p.text }}>
                        传输任务队列
                      </span>
                      <span
                        style={{
                          fontSize: 10.5,
                          fontWeight: 700,
                          color: p.accent,
                          background: p.accentSoft,
                          padding: "2px 8px",
                          borderRadius: 999,
                        }}
                      >
                        1 进行中
                      </span>
                    </div>
                    <span
                      style={{
                        fontFamily: FONT_MONO,
                        fontSize: 12,
                        fontWeight: 600,
                        color: p.gitAdded,
                      }}
                    >
                      84.6 MB/s
                    </span>
                  </div>

                  {/* Active Job Card */}
                  <div
                    style={{
                      padding: 12,
                      borderRadius: 12,
                      background: p.hover,
                      border: `1px solid ${p.border}`,
                      display: "flex",
                      flexDirection: "column",
                      gap: 8,
                    }}
                  >
                    <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8 }}>
                      <span style={{ fontSize: 12, fontWeight: 600, color: p.text }}>
                        移动 → sftp://prod-tokyo/releases
                      </span>
                      <span
                        style={{
                          fontSize: 10.5,
                          fontWeight: 600,
                          color: p.accent,
                          background: p.accentSoft,
                          padding: "2.5px 9px",
                          borderRadius: 7,
                        }}
                      >
                        暂停
                      </span>
                    </div>

                    {/* Progress bar */}
                    <div
                      style={{
                        height: 6,
                        borderRadius: 999,
                        background: p.border,
                        overflow: "hidden",
                      }}
                    >
                      <div
                        style={{
                          width: `${transferPct}%`,
                          height: "100%",
                          borderRadius: 999,
                          background: "linear-gradient(90deg, #0a84ff, #38bdf8)",
                          boxShadow: "0 0 12px rgba(56,189,248,0.65)",
                        }}
                      />
                    </div>

                    {/* Live Speed Sparkline */}
                    <svg width="316" height="32" viewBox="0 0 316 32" style={{ display: "block" }}>
                      <defs>
                        <linearGradient id="sparkGrad" x1="0" y1="0" x2="1" y2="0">
                          <stop offset="0%" stopColor="#0a84ff" />
                          <stop offset="100%" stopColor="#30d158" />
                        </linearGradient>
                      </defs>
                      <path
                        d={sparkPath}
                        fill="none"
                        stroke="url(#sparkGrad)"
                        strokeWidth="2.2"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                      />
                    </svg>

                    <div
                      style={{
                        display: "flex",
                        justifyContent: "space-between",
                        fontSize: 11,
                        fontFamily: FONT_MONO,
                        color: p.text2,
                      }}
                    >
                      <span>{Math.round((transferPct / 100) * 172.7)} MB / 172.7 MB</span>
                      <span>支持断点续传 · 剩余 2s</span>
                    </div>
                  </div>

                  {/* Completed Card */}
                  <div
                    style={{
                      padding: "10px 12px",
                      borderRadius: 11,
                      background: p.canvasAlt,
                      border: `1px solid ${p.border}`,
                      display: "flex",
                      justifyContent: "space-between",
                      alignItems: "center",
                    }}
                  >
                    <div>
                      <div style={{ fontSize: 12, fontWeight: 600, color: p.text }}>
                        ZIP 单文件释放 → FolioCore.swift
                      </div>
                      <div style={{ fontSize: 10.5, color: p.text3, marginTop: 2 }}>
                        18.4 KB · 校验通过 SHA-256
                      </div>
                    </div>
                    <span style={{ fontSize: 11, fontWeight: 700, color: p.gitAdded }}>
                      已完成
                    </span>
                  </div>
                </div>
              ) : null
            }
          >
            {/* Left Pane */}
            <div
              style={{
                width: "50%",
                display: "flex",
                flexDirection: "column",
                borderRight: `1px solid ${p.borderStrong}`,
              }}
            >
              <PaneHeaderBar
                isActive={frame < 160}
                breadcrumbs={["T9", "super", "filework"]}
                gitBranch="main"
                gitDirty={2}
                compact={true}
              />
              <ListTableHeader compact={true} />
              <div style={{ flex: 1, paddingTop: 4 }}>
                {leftRows.map((r) => (
                  <TreeFileRow
                    key={r.id}
                    row={r}
                    compact={true}
                    isPaneActive={frame < 160}
                    isSelected={!isMoved && cutIds.has(r.id)}
                    isCut={isCut && cutIds.has(r.id)}
                  />
                ))}
              </div>
            </div>

            {/* Right Pane */}
            <div style={{ flex: 1, display: "flex", flexDirection: "column" }}>
              <PaneHeaderBar
                isActive={frame >= 160}
                schemeBadge={{ text: "SFTP", type: "remote" }}
                breadcrumbs={["prod-tokyo", "releases"]}
                compact={true}
              />
              <ListTableHeader compact={true} />
              <div style={{ flex: 1, paddingTop: 4 }}>
                {rightRows.map((r) => (
                  <TreeFileRow
                    key={r.id}
                    row={r}
                    compact={true}
                    isPaneActive={frame >= 160}
                    isSelected={isMoved && cutIds.has(r.id)}
                  />
                ))}
              </div>
            </div>
          </FolioWindowShell>
        </div>
      </div>

      {/* Keycap ⌘X */}
      <KeycapHUD
        frame={frame}
        appearFrame={52}
        pressFrame={86}
        exitFrame={150}
        keys={["⌘", "X"]}
        label="真正剪切 · 50% 透明幽灵态"
        accentColor="#0a84ff"
        bottom={24}
      />

      {/* Keycap ⌘V */}
      <KeycapHUD
        frame={frame}
        appearFrame={164}
        pressFrame={190}
        exitFrame={248}
        keys={["⌘", "V"]}
        label="跨协议原子移动至 SFTP"
        accentColor="#30d158"
        bottom={24}
      />
    </AbsoluteFill>
  );
};
