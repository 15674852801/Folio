import React from "react";
import {
  DARK_PALETTE,
  FONT_MONO,
  FONT_SANS,
  FolioPalette,
  LIGHT_PALETTE,
  TAG_COLORS,
} from "../theme/designSystem";
import {
  CloudIcon,
  ColumnsIcon,
  DriveIcon,
  DualPaneIcon,
  FolderIcon,
  GridIcon,
  ListIcon,
  ServerIcon,
  SidebarLeftIcon,
  SidebarRightIcon,
  TerminalIcon,
} from "./Icons";

export interface TabSpec {
  id: string;
  title: string;
  badge?: "zip" | "sftp" | "s3";
}

export interface FolioWindowShellProps {
  theme?: "dark" | "light";
  tabs?: TabSpec[];
  activeTabId?: string;
  viewMode?: "list" | "grid" | "columns";
  isDualPane?: boolean;
  showSidebar?: boolean;
  showInspector?: boolean;
  showTerminal?: boolean;
  activeSidebarId?: string;
  sidebarTreeExpanded?: boolean;
  transferPercent?: number | null;
  transferActive?: boolean;
  cmdKActive?: boolean;
  statusLeft?: string;
  cutBanner?: string | null;
  gridZoom?: number | null;
  toastMessage?: string | null;
  inspector?: React.ReactNode;
  terminal?: React.ReactNode;
  overlays?: React.ReactNode;
  specularProgress?: number;
  children: React.ReactNode;
}

export const WINDOW_WIDTH = 1380;
export const WINDOW_HEIGHT = 790;

export const FolioWindowShell: React.FC<FolioWindowShellProps> = ({
  theme = "dark",
  tabs = [
    { id: "filework", title: "filework" },
    { id: "downloads", title: "Downloads" },
  ],
  activeTabId = "filework",
  viewMode = "list",
  isDualPane = false,
  showSidebar = true,
  showInspector = true,
  showTerminal = false,
  activeSidebarId = "tree-filework",
  sidebarTreeExpanded = true,
  transferPercent = null,
  transferActive = false,
  cmdKActive = false,
  statusLeft = "共 8 项 · 已选 1 项 · 18.1 KB",
  cutBanner = null,
  gridZoom = null,
  toastMessage = null,
  inspector,
  terminal,
  overlays,
  specularProgress = -1,
  children,
}) => {
  const p: FolioPalette = theme === "light" ? LIGHT_PALETTE : DARK_PALETTE;

  const glassPill = (active = false): React.CSSProperties => ({
    background: active ? p.pillActive : p.pill,
    border: `1px solid ${active ? p.selectedBorder : p.border}`,
    boxShadow: `inset 0 1px 0 ${p.glassRim}, 0 2px 6px rgba(0,0,0,${
      theme === "light" ? 0.05 : 0.22
    })`,
    borderRadius: 999,
    color: active ? p.accent : p.text2,
  });

  return (
    <div
      style={{
        width: WINDOW_WIDTH,
        height: WINDOW_HEIGHT,
        borderRadius: 20,
        background: p.windowBg,
        color: p.text,
        border: `1px solid ${p.borderStrong}`,
        boxShadow: p.shadow,
        overflow: "hidden",
        display: "flex",
        flexDirection: "column",
        position: "relative",
        fontFamily: FONT_SANS,
        fontVariantNumeric: "tabular-nums",
        backdropFilter: "blur(32px) saturate(180%)",
      }}
    >
      {/* Top Integrated Liquid Glass Chrome Bar */}
      <div
        style={{
          height: 48,
          padding: "0 14px",
          display: "flex",
          alignItems: "center",
          gap: 10,
          flexShrink: 0,
          background: p.toolbar,
          borderBottom: `1px solid ${p.border}`,
          position: "relative",
          zIndex: 5,
        }}
      >
        {/* macOS Traffic Lights */}
        <div style={{ display: "flex", alignItems: "center", gap: 8, marginRight: 4 }}>
          <span style={{ width: 12, height: 12, borderRadius: "50%", background: "#ff5f57", boxShadow: "inset 0 1px 1px rgba(255,255,255,0.35)" }} />
          <span style={{ width: 12, height: 12, borderRadius: "50%", background: "#febc2e", boxShadow: "inset 0 1px 1px rgba(255,255,255,0.35)" }} />
          <span style={{ width: 12, height: 12, borderRadius: "50%", background: "#28c840", boxShadow: "inset 0 1px 1px rgba(255,255,255,0.35)" }} />
        </div>

        {/* Sidebar Toggle */}
        <div
          style={{
            ...glassPill(showSidebar),
            width: 30,
            height: 28,
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            flexShrink: 0,
          }}
        >
          <SidebarLeftIcon size={14} color={showSidebar ? p.accent : p.text2} />
        </div>

        {/* Nav Cluster */}
        <div
          style={{
            ...glassPill(false),
            height: 28,
            padding: "0 6px",
            display: "flex",
            alignItems: "center",
            gap: 8,
            flexShrink: 0,
            fontSize: 12,
            fontWeight: 600,
          }}
        >
          <span style={{ color: p.text }}>‹</span>
          <span style={{ color: p.text3, opacity: 0.5 }}>›</span>
          <span style={{ color: p.text2 }}>⌃</span>
        </div>

        {/* Glass Capsule Tabs Strip */}
        <div style={{ flex: 1, display: "flex", alignItems: "center", gap: 6, minWidth: 0 }}>
          {tabs.map((tab) => {
            const isActive = tab.id === activeTabId;
            return (
              <div
                key={tab.id}
                style={{
                  ...glassPill(isActive),
                  height: 28,
                  padding: "0 12px",
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 12.5,
                  fontWeight: isActive ? 600 : 500,
                  color: isActive ? p.accent : p.text2,
                  maxWidth: 165,
                }}
              >
                {tab.badge === "zip" && (
                  <span
                    style={{
                      width: 7,
                      height: 7,
                      borderRadius: "50%",
                      background: p.archive,
                    }}
                  />
                )}
                {tab.badge === "sftp" && (
                  <span
                    style={{
                      width: 7,
                      height: 7,
                      borderRadius: "50%",
                      background: p.remote,
                    }}
                  />
                )}
                <span style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                  {tab.title}
                </span>
                <span style={{ fontSize: 10, opacity: 0.55 }}>×</span>
              </div>
            );
          })}
          <div
            style={{
              ...glassPill(false),
              width: 28,
              height: 28,
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
              fontSize: 14,
              fontWeight: 600,
            }}
          >
            +
          </div>
        </div>

        {/* Right Controls Cluster */}
        <div style={{ display: "flex", alignItems: "center", gap: 7, flexShrink: 0 }}>
          {/* 3-View Segmented Capsule */}
          <div
            style={{
              ...glassPill(false),
              height: 30,
              padding: 3,
              display: "flex",
              alignItems: "center",
              gap: 2,
            }}
          >
            {(
              [
                { id: "list", label: "列表", icon: ListIcon },
                { id: "grid", label: "网格", icon: GridIcon },
                { id: "columns", label: "分栏", icon: ColumnsIcon },
              ] as const
            ).map((m) => {
              const active = viewMode === m.id;
              const IconComp = m.icon;
              return (
                <div
                  key={m.id}
                  style={{
                    height: 24,
                    padding: "0 9px",
                    borderRadius: 999,
                    display: "flex",
                    alignItems: "center",
                    gap: 4,
                    fontSize: 12,
                    fontWeight: active ? 600 : 500,
                    background: active ? p.selected : "transparent",
                    color: active ? p.accent : p.text2,
                  }}
                >
                  <IconComp size={12.5} color={active ? p.accent : p.text2} />
                  <span>{m.label}</span>
                </div>
              );
            })}
          </div>

          {/* Dual Pane Pill */}
          <div
            style={{
              ...glassPill(isDualPane),
              height: 30,
              padding: "0 11px",
              display: "flex",
              alignItems: "center",
              gap: 5,
              fontSize: 12,
              fontWeight: 600,
            }}
          >
            <DualPaneIcon size={13} color={isDualPane ? p.accent : p.text2} />
            <span>双栏</span>
          </div>

          {/* Transfer Queue Pill */}
          <div
            style={{
              ...glassPill(transferActive || transferPercent !== null),
              height: 30,
              padding: transferPercent !== null ? "0 11px" : "0 9px",
              display: "flex",
              alignItems: "center",
              gap: 6,
              fontSize: 12,
              fontWeight: 600,
            }}
          >
            {transferPercent !== null ? (
              <>
                <span
                  style={{
                    width: 7,
                    height: 7,
                    borderRadius: "50%",
                    background: p.gitAdded,
                    boxShadow: `0 0 8px ${p.gitAdded}`,
                  }}
                />
                <span style={{ fontFamily: FONT_MONO }}>{transferPercent}%</span>
              </>
            ) : (
              <span style={{ fontSize: 12 }}>⇅</span>
            )}
          </div>

          {/* Terminal Pill */}
          <div
            style={{
              ...glassPill(showTerminal),
              width: 30,
              height: 30,
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
            }}
          >
            <TerminalIcon size={13} color={showTerminal ? p.accent : p.text2} />
          </div>

          {/* Inspector Pill */}
          <div
            style={{
              ...glassPill(showInspector),
              width: 30,
              height: 30,
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
            }}
          >
            <SidebarRightIcon size={14} color={showInspector ? p.accent : p.text2} />
          </div>

          {/* Cmd+K Pill */}
          <div
            style={{
              ...glassPill(cmdKActive),
              height: 30,
              padding: "0 10px",
              display: "flex",
              alignItems: "center",
              gap: 3,
              fontFamily: FONT_MONO,
              fontSize: 11.5,
              fontWeight: 600,
            }}
          >
            <span>⌘K</span>
          </div>
        </div>
      </div>

      {/* Main Workspace Body */}
      <div style={{ flex: 1, display: "flex", minHeight: 0, position: "relative" }}>
        {/* Left Sidebar */}
        {showSidebar && (
          <aside
            style={{
              width: 214,
              flexShrink: 0,
              background: p.sidebar,
              borderRight: `1px solid ${p.border}`,
              padding: "12px 9px",
              display: "flex",
              flexDirection: "column",
              gap: 14,
              overflow: "hidden",
            }}
          >
            {/* Section 1: Directory Tree */}
            <div>
              <div
                style={{
                  display: "flex",
                  justifyContent: "space-between",
                  padding: "0 8px 5px",
                  fontSize: 11,
                  fontWeight: 600,
                  color: p.text3,
                }}
              >
                <span>目录树导航</span>
                <span style={{ opacity: 0.75 }}>可展开</span>
              </div>
              <SidebarRow
                p={p}
                label="T9 外置盘"
                depth={0}
                expanded={sidebarTreeExpanded}
                active={activeSidebarId === "tree-t9"}
                icon={<DriveIcon size={14} color="#ff9f0a" />}
              />
              {sidebarTreeExpanded && (
                <>
                  <SidebarRow
                    p={p}
                    label="filework"
                    depth={1}
                    expanded={true}
                    active={activeSidebarId === "tree-filework"}
                    icon={<FolderIcon size={14} accent={p.accent} />}
                  />
                  <SidebarRow
                    p={p}
                    label="docs"
                    depth={2}
                    active={activeSidebarId === "tree-docs"}
                    icon={<FolderIcon size={14} accent="#38a0ff" />}
                  />
                  <SidebarRow
                    p={p}
                    label="Packages"
                    depth={2}
                    active={activeSidebarId === "tree-packages"}
                    icon={<FolderIcon size={14} accent="#a855f7" />}
                  />
                </>
              )}
            </div>

            {/* Section 2: Favorites */}
            <div>
              <div style={{ padding: "0 8px 5px", fontSize: 11, fontWeight: 600, color: p.text3 }}>
                收藏夹
              </div>
              <SidebarRow p={p} label="个人目录" active={activeSidebarId === "fav-home"} icon={<FolderIcon size={14} accent="#38a0ff" />} />
              <SidebarRow p={p} label="桌面" active={activeSidebarId === "fav-desktop"} icon={<FolderIcon size={14} accent="#38a0ff" />} />
              <SidebarRow p={p} label="下载" active={activeSidebarId === "fav-downloads"} icon={<FolderIcon size={14} accent="#38a0ff" />} />
            </div>

            {/* Section 3: Volumes & Cloud */}
            <div>
              <div style={{ padding: "0 8px 5px", fontSize: 11, fontWeight: 600, color: p.text3 }}>
                位置与云盘
              </div>
              <SidebarRow
                p={p}
                label="Macintosh HD"
                trailing="248 GB"
                active={activeSidebarId === "vol-hd"}
                icon={<DriveIcon size={14} color={p.text2} />}
              />
              <SidebarRow
                p={p}
                label="T9 外置盘"
                trailing="⏏"
                active={activeSidebarId === "vol-t9"}
                icon={<DriveIcon size={14} color="#ff9f0a" />}
              />
              <SidebarRow
                p={p}
                label="iCloud Drive"
                active={activeSidebarId === "vol-icloud"}
                icon={<CloudIcon size={14} color="#38bdf8" />}
              />
            </div>

            {/* Section 4: Remote VFS */}
            <div>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  padding: "0 8px 5px",
                  fontSize: 11,
                  fontWeight: 600,
                  color: p.text3,
                }}
              >
                <span>远程连接</span>
                <span
                  style={{
                    fontSize: 9.5,
                    fontWeight: 700,
                    color: p.remote,
                    background: p.remoteSoft,
                    padding: "1px 5px",
                    borderRadius: 999,
                  }}
                >
                  VFS
                </span>
              </div>
              <SidebarRow
                p={p}
                label="prod-tokyo"
                badge="SFTP"
                badgeColor={p.remote}
                badgeBg={p.remoteSoft}
                active={activeSidebarId === "remote-sftp"}
                icon={<ServerIcon size={14} color={p.remote} />}
              />
              <SidebarRow
                p={p}
                label="folio-assets"
                badge="S3"
                badgeColor={p.remote}
                badgeBg={p.remoteSoft}
                active={activeSidebarId === "remote-s3"}
                icon={<CloudIcon size={14} color={p.remote} />}
              />
            </div>

            {/* Section 5: Native Tags */}
            <div>
              <div style={{ padding: "0 8px 5px", fontSize: 11, fontWeight: 600, color: p.text3 }}>
                原生标签
              </div>
              <div style={{ display: "flex", alignItems: "center", gap: 9, padding: "4px 10px" }}>
                {["red", "orange", "yellow", "green", "blue", "purple"].map((c) => (
                  <span
                    key={c}
                    style={{
                      width: 11,
                      height: 11,
                      borderRadius: "50%",
                      background: TAG_COLORS[c],
                      boxShadow: `0 0 8px ${TAG_COLORS[c]}55`,
                    }}
                  />
                ))}
              </div>
            </div>
          </aside>
        )}

        {/* Center Workspace (Panes + Optional Synced Terminal + Status Bar) */}
        <div
          style={{
            flex: 1,
            display: "flex",
            flexDirection: "column",
            minWidth: 0,
            background: p.canvas,
            position: "relative",
          }}
        >
          <div style={{ flex: 1, display: "flex", minHeight: 0, overflow: "hidden" }}>
            {children}
          </div>

          {showTerminal && terminal}

          {/* Bottom Status Bar */}
          <div
            style={{
              height: 30,
              padding: "0 14px",
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              background: p.toolbar,
              borderTop: `1px solid ${p.border}`,
              fontSize: 11.5,
              color: p.text2,
              flexShrink: 0,
            }}
          >
            <span>{statusLeft}</span>

            <div style={{ display: "flex", alignItems: "center", gap: 12 }}>
              {cutBanner && (
                <div
                  style={{
                    display: "inline-flex",
                    alignItems: "center",
                    gap: 6,
                    padding: "2px 10px",
                    borderRadius: 999,
                    background: p.accentSoft,
                    color: p.accent,
                    fontSize: 11,
                    fontWeight: 600,
                    border: `1px solid ${p.selectedBorder}`,
                  }}
                >
                  <span>✂</span>
                  <span>{cutBanner}</span>
                </div>
              )}

              {gridZoom !== null && (
                <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
                  <span style={{ fontSize: 10.5, color: p.text3 }}>缩放</span>
                  <div
                    style={{
                      width: 76,
                      height: 4,
                      borderRadius: 999,
                      background: p.borderStrong,
                      position: "relative",
                    }}
                  >
                    <div
                      style={{
                        width: `${gridZoom * 100}%`,
                        height: "100%",
                        borderRadius: 999,
                        background: p.accent,
                      }}
                    />
                    <div
                      style={{
                        position: "absolute",
                        left: `${gridZoom * 100}%`,
                        top: -4,
                        width: 12,
                        height: 12,
                        marginLeft: -6,
                        borderRadius: "50%",
                        background: "#ffffff",
                        boxShadow: "0 1px 4px rgba(0,0,0,0.4)",
                      }}
                    />
                  </div>
                </div>
              )}

              <span style={{ color: p.text2 }}>T9 剩余 1.42 TB</span>
            </div>
          </div>
        </div>

        {/* Right Collapsible Inspector */}
        {showInspector && inspector}
      </div>

      {/* Floating Toast Pill */}
      {toastMessage && (
        <div
          style={{
            position: "absolute",
            bottom: 44,
            left: "50%",
            transform: "translateX(-50%)",
            display: "inline-flex",
            alignItems: "center",
            gap: 8,
            padding: "8px 16px",
            borderRadius: 999,
            background: p.popoverBg,
            border: `1px solid ${p.borderStrong}`,
            boxShadow: "0 16px 40px rgba(0,0,0,0.45), inset 0 1px 0 rgba(255,255,255,0.22)",
            fontSize: 12.5,
            fontWeight: 600,
            color: p.text,
            zIndex: 65,
            whiteSpace: "nowrap",
          }}
        >
          <span
            style={{
              width: 8,
              height: 8,
              borderRadius: "50%",
              background: p.accent,
              boxShadow: `0 0 10px ${p.accent}`,
            }}
          />
          <span>{toastMessage}</span>
        </div>
      )}

      {/* Scene-Specific Overlays (Modals, Menus, Popovers, Cursor) */}
      {overlays}

      {/* Optional Liquid Glass Specular Sweep */}
      {specularProgress >= 0 && specularProgress <= 1 && (
        <div
          style={{
            position: "absolute",
            inset: 0,
            pointerEvents: "none",
            zIndex: 80,
            background: `linear-gradient(112deg, transparent ${
              specularProgress * 140 - 38
            }%, rgba(255,255,255,0.28) ${
              specularProgress * 140 - 20
            }%, rgba(160,220,255,0.42) ${
              specularProgress * 140 - 15
            }%, transparent ${specularProgress * 140 + 4}%)`,
          }}
        />
      )}
    </div>
  );
};

const SidebarRow: React.FC<{
  p: FolioPalette;
  label: string;
  icon: React.ReactNode;
  active?: boolean;
  depth?: number;
  expanded?: boolean;
  trailing?: string;
  badge?: string;
  badgeColor?: string;
  badgeBg?: string;
}> = ({
  p,
  label,
  icon,
  active = false,
  depth = 0,
  expanded,
  trailing,
  badge,
  badgeColor,
  badgeBg,
}) => (
  <div
    style={{
      height: 28,
      paddingLeft: 8 + depth * 14,
      paddingRight: 8,
      borderRadius: 7,
      display: "flex",
      alignItems: "center",
      gap: 6,
      background: active ? p.selected : "transparent",
      border: active ? `1px solid ${p.selectedBorder}` : "1px solid transparent",
      color: active ? p.accent : p.text,
      fontSize: 12.5,
      fontWeight: active ? 600 : 400,
      marginBottom: 1,
    }}
  >
    {expanded !== undefined && (
      <span style={{ fontSize: 9, color: p.text3, width: 9 }}>
        {expanded ? "▾" : "▸"}
      </span>
    )}
    {icon}
    <span style={{ flex: 1, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
      {label}
    </span>
    {trailing && (
      <span style={{ fontSize: 10.5, color: p.text3, fontFamily: FONT_MONO }}>{trailing}</span>
    )}
    {badge && (
      <span
        style={{
          fontSize: 9.5,
          fontWeight: 700,
          color: badgeColor,
          background: badgeBg,
          padding: "1px 5px",
          borderRadius: 999,
        }}
      >
        {badge}
      </span>
    )}
  </div>
);
