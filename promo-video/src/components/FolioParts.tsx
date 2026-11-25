import React from "react";
import {
  DARK_PALETTE,
  FONT_MONO,
  FONT_SANS,
  FolioPalette,
  LIGHT_PALETTE,
  TAG_COLORS,
} from "../theme/designSystem";
import { DemoFileRow } from "./FolioData";
import { CopyIcon, FileKindIcon, GitBranchIcon, SearchIcon } from "./Icons";

export const PaneHeaderBar: React.FC<{
  theme?: "dark" | "light";
  isActive?: boolean;
  schemeBadge?: { text: string; type: "archive" | "remote" };
  breadcrumbs: string[];
  gitBranch?: string;
  gitDirty?: number;
  filterText?: string;
  compact?: boolean;
}> = ({
  theme = "dark",
  isActive = true,
  schemeBadge,
  breadcrumbs,
  gitBranch,
  gitDirty = 0,
  filterText = "",
  compact = false,
}) => {
  const p: FolioPalette = theme === "light" ? LIGHT_PALETTE : DARK_PALETTE;

  return (
    <div style={{ flexShrink: 0 }}>
      {/* 2pt Glowing Dual-Pane Active Focus Bar */}
      <div
        style={{
          height: 2.5,
          background: isActive
            ? `linear-gradient(90deg, transparent 2%, ${p.accent} 22%, #60b5ff 50%, ${p.accent} 78%, transparent 98%)`
            : "transparent",
          boxShadow: isActive ? `0 0 14px ${p.accentGlow}` : "none",
        }}
      />
      <div
        style={{
          height: 38,
          padding: "0 12px",
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 8,
          background: p.canvasAlt,
          borderBottom: `1px solid ${p.border}`,
        }}
      >
        {/* Left: Scheme Badge + Breadcrumbs */}
        <div style={{ display: "flex", alignItems: "center", gap: 4, minWidth: 0, overflow: "hidden" }}>
          {schemeBadge && (
            <span
              style={{
                padding: "2px 7px",
                borderRadius: 6,
                fontSize: 10.5,
                fontWeight: 700,
                fontFamily: FONT_MONO,
                letterSpacing: "0.04em",
                color: schemeBadge.type === "archive" ? p.archive : p.remote,
                background:
                  schemeBadge.type === "archive" ? p.archiveSoft : p.remoteSoft,
                border: `1px solid ${
                  schemeBadge.type === "archive" ? p.archive : p.remote
                }44`,
                marginRight: 4,
              }}
            >
              {schemeBadge.text}
            </span>
          )}

          {breadcrumbs.map((crumb, idx) => {
            const isLast = idx === breadcrumbs.length - 1;
            return (
              <React.Fragment key={idx}>
                <span
                  style={{
                    fontSize: 12.5,
                    fontWeight: isLast ? 600 : 400,
                    color: isLast ? p.text : p.text2,
                    padding: "2px 6px",
                    borderRadius: 5,
                    background: isLast ? p.hover : "transparent",
                    whiteSpace: "nowrap",
                  }}
                >
                  {crumb}
                </span>
                {!isLast && (
                  <span style={{ fontSize: 11, color: p.text3 }}>›</span>
                )}
              </React.Fragment>
            );
          })}
        </div>

        {/* Right: Git Pill + Copy Path + Filter */}
        <div style={{ display: "flex", alignItems: "center", gap: 7, flexShrink: 0 }}>
          {gitBranch && (
            <div
              style={{
                display: "inline-flex",
                alignItems: "center",
                gap: 4,
                padding: "2.5px 8px",
                borderRadius: 999,
                background:
                  gitDirty > 0
                    ? "rgba(245, 158, 11, 0.15)"
                    : "rgba(48, 209, 88, 0.15)",
                color: gitDirty > 0 ? p.gitModified : p.gitAdded,
                fontFamily: FONT_MONO,
                fontSize: 11,
                fontWeight: 600,
              }}
            >
              <GitBranchIcon size={11} color={gitDirty > 0 ? p.gitModified : p.gitAdded} />
              <span>{gitBranch}</span>
              {gitDirty > 0 && <span>●{gitDirty}</span>}
            </div>
          )}

          {!compact && (
            <div
              style={{
                width: 24,
                height: 24,
                borderRadius: 6,
                background: p.hover,
                display: "flex",
                alignItems: "center",
                justifyContent: "center",
              }}
            >
              <CopyIcon size={12} color={p.text2} />
            </div>
          )}

          <div
            style={{
              height: 24,
              padding: "0 9px",
              borderRadius: 999,
              background: p.canvas,
              border: `1px solid ${p.border}`,
              display: "flex",
              alignItems: "center",
              gap: 5,
              width: compact ? 86 : 114,
            }}
          >
            <SearchIcon size={11.5} color={p.text3} />
            <span
              style={{
                fontSize: 11.5,
                color: filterText ? p.text : p.text3,
                overflow: "hidden",
                whiteSpace: "nowrap",
              }}
            >
              {filterText || "瞬时过滤…"}
            </span>
          </div>
        </div>
      </div>
    </div>
  );
};

export const ListTableHeader: React.FC<{
  theme?: "dark" | "light";
  compact?: boolean;
}> = ({ theme = "dark", compact = false }) => {
  const p = theme === "light" ? LIGHT_PALETTE : DARK_PALETTE;
  return (
    <div
      style={{
        height: 30,
        padding: "0 16px",
        display: "grid",
        gridTemplateColumns: compact
          ? "1fr 78px"
          : "1fr 122px 104px 86px",
        alignItems: "center",
        fontSize: 11.5,
        fontWeight: 600,
        color: p.text3,
        borderBottom: `1px solid ${p.border}`,
        flexShrink: 0,
      }}
    >
      <span>名称 ▾</span>
      {!compact && <span>修改日期</span>}
      {!compact && <span>类型</span>}
      <span style={{ textAlign: "right" }}>大小</span>
    </div>
  );
};

export const TreeFileRow: React.FC<{
  row: DemoFileRow;
  theme?: "dark" | "light";
  isSelected?: boolean;
  isPaneActive?: boolean;
  isCut?: boolean;
  isHovered?: boolean;
  isExpanded?: boolean;
  compact?: boolean;
  highlightGuides?: boolean;
  opacity?: number;
}> = ({
  row,
  theme = "dark",
  isSelected = false,
  isPaneActive = true,
  isCut = false,
  isHovered = false,
  isExpanded = false,
  compact = false,
  highlightGuides = false,
  opacity = 1,
}) => {
  const p = theme === "light" ? LIGHT_PALETTE : DARK_PALETTE;
  const guideColor =
    isSelected || highlightGuides ? p.accent : p.treeGuide;

  return (
    <div
      style={{
        height: 34,
        margin: "1.5px 8px",
        padding: "0 10px",
        borderRadius: 8,
        display: "grid",
        gridTemplateColumns: compact
          ? "1fr 78px"
          : "1fr 122px 104px 86px",
        alignItems: "center",
        fontSize: 13,
        background: isSelected
          ? isPaneActive
            ? p.selected
            : p.selectedInactive
          : isHovered
            ? p.hover
            : "transparent",
        border: isCut
          ? `1.5px dashed ${p.accent}`
          : isSelected && isPaneActive
            ? `1px solid ${p.selectedBorder}`
            : "1px solid transparent",
        opacity: isCut ? 0.46 * opacity : opacity,
        position: "relative",
      }}
    >
      {/* Name column with Windows-style 1px hierarchical tree guide lines */}
      <div
        style={{
          display: "flex",
          alignItems: "center",
          minWidth: 0,
          height: "100%",
        }}
      >
        {row.depth > 0 && (
          <div style={{ display: "inline-flex", alignItems: "stretch", height: "100%", flexShrink: 0 }}>
            {(row.ancestorsHaveNext ?? []).map((hasLine, idx) => (
              <div
                key={idx}
                style={{ width: 20, position: "relative", flexShrink: 0 }}
              >
                {hasLine && (
                  <div
                    style={{
                      position: "absolute",
                      left: 9,
                      top: 0,
                      bottom: 0,
                      width: 1.2,
                      background: guideColor,
                      opacity: isSelected || highlightGuides ? 0.72 : 1,
                    }}
                  />
                )}
              </div>
            ))}
            {/* Branch L / T connector */}
            <div style={{ width: 20, position: "relative", flexShrink: 0 }}>
              <div
                style={{
                  position: "absolute",
                  left: 9,
                  top: 0,
                  bottom: row.isLast ? "50%" : 0,
                  width: 1.2,
                  background: guideColor,
                  opacity: isSelected || highlightGuides ? 0.85 : 1,
                }}
              />
              <div
                style={{
                  position: "absolute",
                  left: 9,
                  top: "50%",
                  width: 10,
                  height: 1.2,
                  background: guideColor,
                  opacity: isSelected || highlightGuides ? 0.85 : 1,
                }}
              />
            </div>
          </div>
        )}

        {/* Disclosure Arrow */}
        <span
          style={{
            width: 16,
            fontSize: 10,
            color: row.hasChildren ? p.text2 : "transparent",
            flexShrink: 0,
            display: "inline-flex",
            justifyContent: "center",
          }}
        >
          {row.hasChildren ? (isExpanded ? "▾" : "▸") : ""}
        </span>

        {/* File Icon */}
        <span style={{ marginRight: 8, display: "inline-flex", flexShrink: 0 }}>
          <FileKindIcon kind={row.kind} size={18} />
        </span>

        {/* Name + slightly dimmed extension */}
        <span
          style={{
            fontWeight: isSelected ? 600 : 500,
            color: p.text,
            overflow: "hidden",
            textOverflow: "ellipsis",
            whiteSpace: "nowrap",
          }}
        >
          {row.name}
          {row.ext && (
            <span style={{ color: p.text3, fontWeight: 400 }}>{row.ext}</span>
          )}
        </span>

        {/* Color Tag Dot */}
        {row.tag && (
          <span
            style={{
              width: 7,
              height: 7,
              borderRadius: "50%",
              background: TAG_COLORS[row.tag],
              marginLeft: 7,
              flexShrink: 0,
            }}
          />
        )}

        {/* Git Status Pill */}
        {row.git && (
          <span
            style={{
              marginLeft: 6,
              fontSize: 10,
              fontWeight: 700,
              fontFamily: FONT_MONO,
              padding: "1px 5px",
              borderRadius: 4,
              color: row.git === "M" ? p.gitModified : p.gitAdded,
              background:
                row.git === "M"
                  ? "rgba(245, 158, 11, 0.16)"
                  : "rgba(48, 209, 88, 0.16)",
              flexShrink: 0,
            }}
          >
            {row.git}
          </span>
        )}
      </div>

      {!compact && (
        <span style={{ fontSize: 12, color: p.text2 }}>{row.modified}</span>
      )}
      {!compact && (
        <span style={{ fontSize: 12, color: p.text3 }}>{row.typeLabel}</span>
      )}
      <span
        style={{
          fontSize: 12,
          color: p.text2,
          textAlign: "right",
          fontFamily: FONT_MONO,
        }}
      >
        {row.size}
      </span>
    </div>
  );
};

export const RightInspectorPanel: React.FC<{
  theme?: "dark" | "light";
  fileName?: string;
  fileType?: string;
  fileSize?: string;
  filePath?: string;
  git?: "M" | "A";
  mode?: "code" | "image" | "archive";
  vfsEngineLabel?: string;
  copyHighlight?: boolean;
  showHash?: boolean;
}> = ({
  theme = "dark",
  fileName = "FolioVFS.swift",
  fileType = "Swift 源码",
  fileSize = "6.4 KB",
  filePath = "/Volumes/T9/super/filework/Packages/FolioVFS/FolioVFS.swift",
  git = "M",
  mode = "code",
  vfsEngineLabel = "FILE VFS",
  copyHighlight = false,
  showHash = true,
}) => {
  const p = theme === "light" ? LIGHT_PALETTE : DARK_PALETTE;

  return (
    <aside
      style={{
        width: 288,
        flexShrink: 0,
        background: p.inspector,
        borderLeft: `1px solid ${p.border}`,
        padding: 13,
        display: "flex",
        flexDirection: "column",
        gap: 11,
        fontFamily: FONT_SANS,
        overflow: "hidden",
      }}
    >
      {/* Inspector Header */}
      <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between" }}>
        <span style={{ fontSize: 12, fontWeight: 600, color: p.text2 }}>
          检查器与增强预览
        </span>
        <span
          style={{
            fontSize: 10.5,
            fontWeight: 600,
            color: p.text3,
            background: p.hover,
            padding: "2px 7px",
            borderRadius: 6,
          }}
        >
          Space 放大
        </span>
      </div>

      {/* Preview Card */}
      {mode === "code" && (
        <div
          style={{
            borderRadius: 12,
            background: p.canvas,
            border: `1px solid ${p.border}`,
            overflow: "hidden",
          }}
        >
          <div
            style={{
              padding: "6px 10px",
              display: "flex",
              justifyContent: "space-between",
              alignItems: "center",
              background: p.canvasAlt,
              borderBottom: `1px solid ${p.border}`,
              fontFamily: FONT_MONO,
              fontSize: 10,
            }}
          >
            <span style={{ color: p.accent, fontWeight: 700 }}>SWIFT</span>
            <span style={{ color: p.text3 }}>148 行</span>
          </div>
          <div
            style={{
              padding: "9px 10px",
              fontFamily: FONT_MONO,
              fontSize: 10.5,
              lineHeight: 1.55,
              color: p.text2,
            }}
          >
            <div>
              <span style={{ color: "#ff79c6" }}>public protocol</span>{" "}
              <span style={{ color: "#38bdf8" }}>FileSystemProvider</span>
              <span>: </span>
              <span style={{ color: "#a78bfa" }}>Sendable</span> {"{"}
            </div>
            <div style={{ paddingLeft: 10 }}>
              <span style={{ color: "#ff79c6" }}>var</span> scheme:{" "}
              <span style={{ color: "#38bdf8" }}>String</span> {"{ get }"}
            </div>
            <div style={{ paddingLeft: 10 }}>
              <span style={{ color: "#ff79c6" }}>func</span>{" "}
              <span style={{ color: "#50fa7b" }}>listDirectory</span>(at:{" "}
              <span style={{ color: "#38bdf8" }}>FileURI</span>)
            </div>
            <div style={{ paddingLeft: 18, color: p.text3 }}>
              → AsyncThrowingStream&lt;[FileItem]&gt;
            </div>
            <div style={{ paddingLeft: 10 }}>
              <span style={{ color: "#ff79c6" }}>func</span>{" "}
              <span style={{ color: "#50fa7b" }}>openReadStream</span>(at:{" "}
              <span style={{ color: "#38bdf8" }}>FileURI</span>)
            </div>
            <div>{"}"}</div>
          </div>
        </div>
      )}

      {mode === "image" && (
        <div
          style={{
            height: 150,
            borderRadius: 12,
            background: "linear-gradient(135deg, #38bdf8 0%, #6366f1 52%, #ec4899 100%)",
            border: `1px solid ${p.borderStrong}`,
            position: "relative",
            overflow: "hidden",
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
          }}
        >
          <div
            style={{
              width: 110,
              height: 68,
              borderRadius: 14,
              background: "rgba(255,255,255,0.22)",
              border: "1px solid rgba(255,255,255,0.5)",
              boxShadow: "0 12px 28px rgba(0,0,0,0.22)",
            }}
          />
          <span
            style={{
              position: "absolute",
              left: 8,
              bottom: 8,
              padding: "2px 8px",
              borderRadius: 999,
              background: "rgba(0,0,0,0.55)",
              color: "#ffffff",
              fontSize: 10.5,
              fontFamily: FONT_MONO,
            }}
          >
            3024 × 1964
          </span>
        </div>
      )}

      {mode === "archive" && (
        <div
          style={{
            height: 128,
            borderRadius: 12,
            background: p.canvas,
            border: `1px solid ${p.border}`,
            display: "flex",
            flexDirection: "column",
            alignItems: "center",
            justifyContent: "center",
            gap: 8,
          }}
        >
          <span style={{ fontSize: 32 }}>📦</span>
          <span style={{ fontSize: 11.5, color: p.archive, fontWeight: 600 }}>
            ZIP 虚拟文件系统 · 双击直读
          </span>
        </div>
      )}

      {/* Title + Meta */}
      <div>
        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          <span style={{ fontSize: 14, fontWeight: 700, color: p.text }}>
            {fileName}
          </span>
          {git && (
            <span
              style={{
                fontSize: 10,
                fontWeight: 700,
                fontFamily: FONT_MONO,
                padding: "1px 5px",
                borderRadius: 4,
                color: git === "M" ? p.gitModified : p.gitAdded,
                background:
                  git === "M"
                    ? "rgba(245, 158, 11, 0.16)"
                    : "rgba(48, 209, 88, 0.16)",
              }}
            >
              {git}
            </span>
          )}
        </div>
        <div style={{ fontSize: 12, color: p.text2, marginTop: 3 }}>
          {fileSize} · {fileType}
        </div>
        <div style={{ fontSize: 11, color: p.text3, marginTop: 2 }}>
          修改于 2026/11/25 10:08
        </div>
      </div>

      {/* Quick Action Glass Pills */}
      <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 7 }}>
        <div
          style={{
            height: 30,
            borderRadius: 999,
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            gap: 5,
            fontSize: 11.5,
            fontWeight: 600,
            background: copyHighlight ? p.accent : p.pillActive,
            color: copyHighlight ? "#ffffff" : p.accent,
            border: `1px solid ${copyHighlight ? "#74beff" : p.selectedBorder}`,
            boxShadow: copyHighlight ? `0 0 22px ${p.accentGlow}` : "none",
          }}
        >
          <CopyIcon size={11.5} color={copyHighlight ? "#ffffff" : p.accent} />
          <span>复制绝对路径</span>
        </div>
        <div
          style={{
            height: 30,
            borderRadius: 999,
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            fontSize: 11.5,
            fontWeight: 500,
            background: p.pill,
            color: p.text2,
            border: `1px solid ${p.border}`,
          }}
        >
          + 新标签打开
        </div>
      </div>

      {/* Absolute Path Box */}
      <div
        style={{
          padding: 10,
          borderRadius: 10,
          background: p.canvas,
          border: `1px solid ${copyHighlight ? p.accent : p.border}`,
          boxShadow: copyHighlight ? `0 0 18px ${p.accentGlow}` : "none",
        }}
      >
        <div style={{ display: "flex", justifyContent: "space-between", fontSize: 10.5, marginBottom: 4 }}>
          <span style={{ color: p.text3 }}>完整绝对路径</span>
          <span style={{ color: p.accent, fontWeight: 600 }}>Shell 转义</span>
        </div>
        <div
          style={{
            fontFamily: FONT_MONO,
            fontSize: 10.5,
            color: p.text2,
            wordBreak: "break-all",
            lineHeight: 1.45,
          }}
        >
          {filePath}
        </div>
      </div>

      {/* Color Tags */}
      <div
        style={{
          padding: "8px 10px",
          borderRadius: 10,
          background: p.canvas,
          border: `1px solid ${p.border}`,
        }}
      >
        <div style={{ fontSize: 10.5, color: p.text3, marginBottom: 6 }}>
          原生彩色标签
        </div>
        <div style={{ display: "flex", gap: 9 }}>
          {["red", "orange", "yellow", "green", "blue", "purple"].map((c) => (
            <span
              key={c}
              style={{
                width: 13,
                height: 13,
                borderRadius: "50%",
                background: TAG_COLORS[c],
                border: c === "purple" ? "2px solid #ffffff" : "1px solid rgba(255,255,255,0.2)",
              }}
            />
          ))}
        </div>
      </div>

      {/* Permissions + SHA-256 */}
      <div
        style={{
          padding: "9px 10px",
          borderRadius: 10,
          background: p.canvas,
          border: `1px solid ${p.border}`,
          display: "flex",
          flexDirection: "column",
          gap: 6,
          fontSize: 11,
        }}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <span style={{ color: p.text3 }}>权限</span>
          <span style={{ fontFamily: FONT_MONO, color: p.text }}>-rw-r--r--</span>
        </div>
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <span style={{ color: p.text3 }}>来源引擎</span>
          <span style={{ fontFamily: FONT_MONO, color: p.accent }}>{vfsEngineLabel}</span>
        </div>
        {showHash && (
          <div style={{ borderTop: `1px solid ${p.border}`, paddingTop: 6 }}>
            <div style={{ display: "flex", justifyContent: "space-between", marginBottom: 3 }}>
              <span style={{ color: p.text3 }}>SHA-256</span>
              <span style={{ color: p.accent, fontWeight: 600 }}>已校验</span>
            </div>
            <div
              style={{
                fontFamily: FONT_MONO,
                fontSize: 9.8,
                color: p.text2,
                wordBreak: "break-all",
              }}
            >
              a9f3e71c40b2d8e5f1c79a2b...81d4e6a9
            </div>
          </div>
        )}
      </div>
    </aside>
  );
};
