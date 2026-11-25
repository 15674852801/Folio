import React from "react";
import { AbsoluteFill, interpolate, useCurrentFrame } from "remotion";
import { MAIN_PROJECT_ROWS, PACKAGES_CHILDREN } from "../components/FolioData";
import {
  ListTableHeader,
  PaneHeaderBar,
  TreeFileRow,
} from "../components/FolioParts";
import { FolioWindowShell } from "../components/FolioWindowShell";
import { SearchIcon, TerminalIcon } from "../components/Icons";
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
 * ACT 6 (34.0s - 41.0s, local frames 0..420):
 * Global Cmd+K Fuzzy Command Palette + Embedded Synced PTY Terminal (`zsh · 自动跟随目录`)
 * - f0..f162: ⌘K pops frosted Command Palette, fuzzy-searches "终端", executes "展开底部内嵌同步终端"
 * - f162..f420: Embedded zsh PTY drawer slides smoothly upward from bottom;
 *               when the pane enters `Packages`, terminal auto-syncs `cd .../Packages`,
 *               then runs `git status` with live colored ANSI output!
 */
export const Scene06CmdKTerminal: React.FC = () => {
  const frame = useCurrentFrame();
  const env = sceneEnvelope(frame, SCENES.cmdKTerminal.duration, 16, 18);
  const p = DARK_PALETTE;

  const showCmdK = frame >= 34 && frame < 164;
  const cmdKSpring = snappySpring(frame, 34);

  const queryFull = "同步终端";
  const queryLen = Math.floor(
    interpolate(frame, [62, 108], [0, queryFull.length], {
      extrapolateLeft: "clamp",
      extrapolateRight: "clamp",
    })
  );
  const typedQuery = queryFull.slice(0, queryLen);

  const showTerminal = frame >= 164;
  const termSpring = smoothSpring(frame, 164, { damping: 22, stiffness: 130 });
  const switchedToPackages = frame >= 224;
  const gitStatusTypedLen = Math.floor(
    interpolate(frame, [264, 300], [0, "git status".length], {
      extrapolateLeft: "clamp",
      extrapolateRight: "clamp",
    })
  );
  const gitStatusExecuted = frame >= 312;

  // Camera subtly pushes in while preserving generous safe breathing room under top header
  const focusTerminal = easeInOutCubic((frame - 166) / 56);
  const scale = 0.94 + focusTerminal * 0.05;
  const ty = 58 + focusTerminal * 6;
  const rotY = interpolate(frame, [0, 170, 420], [2.4, -2.0, 1.6], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  const paletteCommands =
    queryLen === 0
      ? [
          { title: "展开 / 收起底部内嵌同步终端", sub: "Real zsh PTY · 自动跟随目录", cat: "开发联动", key: "⌘J" },
          { title: "一键切换左右双栏模式", sub: "Dual-Pane Split Workspace", cat: "视图", key: "⌘\\" },
          { title: "批量重命名选中文件…", sub: "支持正则、日期模板与 ⌘Z 撤回", cat: "操作", key: "⌘⇧R" },
          { title: "连接到 SFTP: prod-tokyo", sub: "sftp://prod-tokyo/var/www/folio", cat: "远程 VFS", key: "⌘⇧K" },
          { title: "复制当前目录绝对路径", sub: "/Volumes/T9/super/filework", cat: "路径", key: "⌘⌥C" },
        ]
      : [
          { title: "展开 / 收起底部内嵌同步终端", sub: "Real zsh PTY · 自动跟随目录", cat: "开发联动", key: "⌘J" },
          { title: "在外部终端 (iTerm2 / Warp) 打开", sub: "/Volumes/T9/super/filework", cat: "外部工具", key: "⌘⇧T" },
        ];

  const enter = smoothSpring(frame, 0, { damping: 24, stiffness: 120 });

  return (
    <AbsoluteFill style={{ opacity: env }}>
      <KineticHeader
        frame={frame}
        eyebrow="CMD+K COMMAND PALETTE · SYNCED PTY TERMINAL"
        title={
          showTerminal
            ? "内嵌双向同步终端 · 图形与命令行合一"
            : "⌘K 全局命令面板 · 键盘流瞬达一切"
        }
        subtitle={
          showTerminal
            ? "真实 zsh PTY 会话：文件区切换目录自动静默跟随 cd，支持 ANSI 色彩与 Git 实时联动"
            : "模糊检索全部功能、快捷目录、外部编辑器与远程书签，双手无需离开键盘"
        }
        accentColor="#a855f7"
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
            transform: `translateY(${ty + interpolate(enter, [0, 1], [30, 0])}px) scale(${scale}) rotateX(1.6deg) rotateY(${rotY}deg)`,
          }}
        >
          <FolioWindowShell
            theme="dark"
            viewMode="list"
            showSidebar={true}
            showInspector={false}
            showTerminal={showTerminal}
            cmdKActive={showCmdK}
            activeSidebarId={switchedToPackages ? "tree-packages" : "tree-filework"}
            statusLeft={
              switchedToPackages
                ? "Packages · 终端已自动同步至当前工作目录"
                : "filework · Git 分支 main (2 处未提交变更)"
            }
            terminal={
              <div
                style={{
                  height: Math.round(238 * termSpring),
                  background: p.terminalBg,
                  borderTop: `1px solid ${p.borderStrong}`,
                  display: "flex",
                  flexDirection: "column",
                  overflow: "hidden",
                  flexShrink: 0,
                }}
              >
                {/* Terminal Header */}
                <div
                  style={{
                    height: 32,
                    padding: "0 14px",
                    display: "flex",
                    alignItems: "center",
                    justifyContent: "space-between",
                    borderBottom: `1px solid ${p.border}`,
                    fontSize: 12,
                  }}
                >
                  <div style={{ display: "flex", alignItems: "center", gap: 9 }}>
                    <TerminalIcon size={13} color={p.accent} />
                    <span style={{ fontWeight: 600, color: p.text }}>
                      zsh · 内嵌同步终端
                    </span>
                    <span
                      style={{
                        display: "inline-flex",
                        alignItems: "center",
                        gap: 5,
                        padding: "2px 8px",
                        borderRadius: 999,
                        background: p.accentSoft,
                        color: p.accent,
                        fontSize: 10.5,
                        fontWeight: 600,
                      }}
                    >
                      <span
                        style={{
                          width: 6,
                          height: 6,
                          borderRadius: "50%",
                          background: p.accent,
                          boxShadow: `0 0 8px ${p.accent}`,
                        }}
                      />
                      自动跟随目录
                    </span>
                    <span style={{ fontFamily: FONT_MONO, fontSize: 11, color: p.text3 }}>
                      {switchedToPackages
                        ? "/Volumes/T9/super/filework/Packages"
                        : "/Volumes/T9/super/filework"}
                    </span>
                  </div>
                  <div style={{ display: "flex", gap: 8, fontFamily: FONT_MONO, fontSize: 11, color: p.text2 }}>
                    <span style={{ padding: "2px 7px", borderRadius: 5, background: p.hover }}>
                      git status
                    </span>
                    <span style={{ padding: "2px 7px", borderRadius: 5, background: p.hover }}>
                      ls -la
                    </span>
                  </div>
                </div>

                {/* Real PTY ANSI Output */}
                <div
                  style={{
                    flex: 1,
                    padding: "10px 16px",
                    fontFamily: FONT_MONO,
                    fontSize: 12.5,
                    lineHeight: 1.65,
                    color: p.text,
                  }}
                >
                  <div>
                    <span style={{ color: "#38bdf8" }}>~/filework</span>{" "}
                    <span style={{ color: "#f59e0b" }}>(main ●2)</span>{" "}
                    <span style={{ color: "#0a84ff", fontWeight: 700 }}>❯</span>{" "}
                    <span style={{ color: p.text2 }}>
                      {switchedToPackages ? "cd /Volumes/T9/super/filework/Packages" : ""}
                    </span>
                    {switchedToPackages && (
                      <span
                        style={{
                          marginLeft: 10,
                          fontSize: 10.5,
                          padding: "1px 7px",
                          borderRadius: 999,
                          background: "rgba(48,209,88,0.16)",
                          color: "#30d158",
                        }}
                      >
                        已自动跟随
                      </span>
                    )}
                  </div>

                  {switchedToPackages && (
                    <div style={{ marginTop: 2 }}>
                      <span style={{ color: "#38bdf8" }}>~/filework/Packages</span>{" "}
                      <span style={{ color: "#f59e0b" }}>(main ●2)</span>{" "}
                      <span style={{ color: "#0a84ff", fontWeight: 700 }}>❯</span>{" "}
                      <span style={{ color: "#ffffff", fontWeight: 600 }}>
                        {"git status".slice(0, gitStatusTypedLen)}
                      </span>
                      {!gitStatusExecuted && (
                        <span
                          style={{
                            display: "inline-block",
                            width: 7,
                            height: 14,
                            background: "#0a84ff",
                            verticalAlign: "middle",
                            marginLeft: 2,
                            opacity: Math.floor(frame / 15) % 2 === 0 ? 1 : 0.2,
                          }}
                        />
                      )}
                    </div>
                  )}

                  {gitStatusExecuted && (
                    <div style={{ marginTop: 4, opacity: snappySpring(frame, 312) }}>
                      <div style={{ color: p.text2 }}>
                        On branch <span style={{ color: "#30d158", fontWeight: 700 }}>main</span>
                      </div>
                      <div style={{ color: "#f59e0b", paddingLeft: 14 }}>
                        modified:   FolioVFS/FolioVFS.swift
                      </div>
                      <div style={{ color: "#30d158", paddingLeft: 14 }}>
                        new file:   FolioDesignSystem/TreeGuideRowView.swift
                      </div>
                      <div style={{ marginTop: 4 }}>
                        <span style={{ color: "#38bdf8" }}>~/filework/Packages</span>{" "}
                        <span style={{ color: "#f59e0b" }}>(main ●2)</span>{" "}
                        <span style={{ color: "#0a84ff", fontWeight: 700 }}>❯</span>{" "}
                        <span
                          style={{
                            display: "inline-block",
                            width: 7,
                            height: 14,
                            background: "#0a84ff",
                            verticalAlign: "middle",
                            opacity: Math.floor(frame / 16) % 2 === 0 ? 1 : 0.2,
                          }}
                        />
                      </div>
                    </div>
                  )}
                </div>
              </div>
            }
            overlays={
              showCmdK ? (
                <div
                  style={{
                    position: "absolute",
                    inset: 0,
                    background: `rgba(4, 6, 12, ${0.42 * cmdKSpring})`,
                    display: "flex",
                    alignItems: "flex-start",
                    justifyContent: "center",
                    paddingTop: 88,
                    zIndex: 70,
                  }}
                >
                  <div
                    style={{
                      width: 600,
                      borderRadius: 18,
                      background: p.popoverBg,
                      border: `1px solid ${p.borderStrong}`,
                      boxShadow:
                        "0 36px 96px rgba(0,0,0,0.75), 0 0 44px rgba(168,85,247,0.22), inset 0 1px 0 rgba(255,255,255,0.24)",
                      overflow: "hidden",
                      opacity: cmdKSpring,
                      transform: `scale(${0.94 + cmdKSpring * 0.06}) translateY(${(1 - cmdKSpring) * -12}px)`,
                    }}
                  >
                    {/* Search Header */}
                    <div
                      style={{
                        padding: "14px 16px",
                        display: "flex",
                        alignItems: "center",
                        gap: 11,
                        borderBottom: `1px solid ${p.border}`,
                      }}
                    >
                      <SearchIcon size={17} color={p.accent} />
                      <div style={{ flex: 1, fontSize: 15, color: typedQuery ? p.text : p.text3 }}>
                        {typedQuery || "搜索命令、跳转目录、远程书签或切换视图…"}
                        <span
                          style={{
                            color: p.accent,
                            marginLeft: 2,
                            opacity: Math.floor(frame / 14) % 2 === 0 ? 1 : 0,
                          }}
                        >
                          |
                        </span>
                      </div>
                      <span
                        style={{
                          fontFamily: FONT_MONO,
                          fontSize: 10.5,
                          color: p.text3,
                          padding: "3px 7px",
                          borderRadius: 6,
                          background: p.hover,
                        }}
                      >
                        ESC
                      </span>
                    </div>

                    {/* Command Results */}
                    <div style={{ padding: 9, display: "flex", flexDirection: "column", gap: 3 }}>
                      {paletteCommands.map((cmd, idx) => {
                        const sel = idx === 0;
                        return (
                          <div
                            key={cmd.title}
                            style={{
                              padding: "9px 12px",
                              borderRadius: 10,
                              background: sel ? p.selected : "transparent",
                              border: sel
                                ? `1px solid ${p.selectedBorder}`
                                : "1px solid transparent",
                              display: "flex",
                              alignItems: "center",
                              justifyContent: "space-between",
                              gap: 10,
                            }}
                          >
                            <div>
                              <div
                                style={{
                                  fontSize: 13.5,
                                  fontWeight: sel ? 600 : 500,
                                  color: p.text,
                                }}
                              >
                                {cmd.title}
                              </div>
                              <div
                                style={{
                                  fontSize: 11,
                                  fontFamily: FONT_MONO,
                                  color: p.text3,
                                  marginTop: 2,
                                }}
                              >
                                {cmd.sub}
                              </div>
                            </div>
                            <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
                              <span
                                style={{
                                  fontSize: 10.5,
                                  color: p.text3,
                                  padding: "2px 7px",
                                  borderRadius: 999,
                                  background: p.hover,
                                }}
                              >
                                {cmd.cat}
                              </span>
                              <span
                                style={{
                                  fontFamily: FONT_MONO,
                                  fontSize: 11.5,
                                  fontWeight: 600,
                                  color: sel ? p.accent : p.text2,
                                  padding: "3px 7px",
                                  borderRadius: 6,
                                  background: sel ? p.accentSoft : p.hover,
                                }}
                              >
                                {cmd.key}
                              </span>
                            </div>
                          </div>
                        );
                      })}
                    </div>

                    {/* Footer */}
                    <div
                      style={{
                        padding: "8px 16px",
                        background: p.canvasAlt,
                        borderTop: `1px solid ${p.border}`,
                        display: "flex",
                        justifyContent: "space-between",
                        fontSize: 11,
                        color: p.text3,
                      }}
                    >
                      <span>↑↓ 选择 · ↵ 执行</span>
                      <span>共 {paletteCommands.length} 条匹配命令</span>
                    </div>
                  </div>
                </div>
              ) : null
            }
          >
            <div style={{ flex: 1, display: "flex", flexDirection: "column" }}>
              <PaneHeaderBar
                breadcrumbs={
                  switchedToPackages
                    ? ["T9", "super", "filework", "Packages"]
                    : ["T9", "super", "filework"]
                }
                gitBranch="main"
                gitDirty={2}
              />
              <ListTableHeader />
              <div style={{ flex: 1, paddingTop: 4, overflow: "hidden" }}>
                {(switchedToPackages ? PACKAGES_CHILDREN : MAIN_PROJECT_ROWS).map((r) => (
                  <TreeFileRow
                    key={r.id}
                    row={{ ...r, depth: 0 }}
                    isSelected={
                      switchedToPackages ? r.id === "FolioVFS.swift" : r.id === "Packages"
                    }
                  />
                ))}
              </div>
            </div>
          </FolioWindowShell>
        </div>
      </div>

      <KeycapHUD
        frame={frame}
        appearFrame={10}
        pressFrame={34}
        exitFrame={140}
        keys={["⌘", "K"]}
        label="全局模糊命令面板"
        accentColor="#a855f7"
        bottom={38}
      />

      <KeycapHUD
        frame={frame}
        appearFrame={156}
        pressFrame={168}
        exitFrame={256}
        keys={["⌘", "J"]}
        label="展开内嵌同步 zsh 终端"
        accentColor="#0a84ff"
        bottom={38}
      />
    </AbsoluteFill>
  );
};
