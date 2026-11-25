import React from "react";
import { AbsoluteFill, interpolate, useCurrentFrame } from "remotion";
import {
  DOCS_CHILDREN,
  DemoFileRow,
  MAIN_PROJECT_ROWS,
  PACKAGES_CHILDREN,
} from "../components/FolioData";
import {
  ListTableHeader,
  PaneHeaderBar,
  RightInspectorPanel,
  TreeFileRow,
} from "../components/FolioParts";
import { FolioWindowShell } from "../components/FolioWindowShell";
import { KeycapHUD } from "../components/KeycapHUD";
import { KineticHeader } from "../components/KineticHeader";
import { MacCursor } from "../components/MacCursor";
import {
  SCENES,
  easeInOutCubic,
  sceneEnvelope,
  smoothSpring,
  snappySpring,
} from "../theme/designSystem";

/**
 * ACT 2 (6.0s - 13.0s, local frames 0..420):
 * Windows-style Multi-Level Hierarchical Tree Guides + Enhanced Right Inspector
 * - f0..f65: Overview glides gently into left-center file list
 * - f65: Cursor clicks `docs` arrow -> expands children with glowing 1px tree guide lines
 * - f125: Cursor clicks `Packages` -> expands `FolioVFS` -> multi-level nested guide lines illuminate!
 * - f195: Cursor selects `FolioVFS.swift` -> camera smoothly pans right to macro-focus the Enhanced Inspector
 *         (Swift syntax highlighting, POSIX permissions, SHA-256)
 * - f295: Cursor clicks "复制绝对路径" (or Cmd+Opt+C) -> luminous toast confirms absolute path copied!
 */
export const Scene02TreeInspector: React.FC = () => {
  const frame = useCurrentFrame();
  const env = sceneEnvelope(frame, SCENES.treeInspector.duration, 16, 18);

  const docsExpanded = frame >= 66;
  const packagesExpanded = frame >= 126;
  const selectedId = frame >= 195 ? "FolioVFS.swift" : frame >= 126 ? "Packages" : "docs";
  const pathCopied = frame >= 306;

  // Build visible hierarchical rows dynamically
  const visibleRows: { row: DemoFileRow; appearAt: number }[] = [];
  for (const r of MAIN_PROJECT_ROWS) {
    visibleRows.push({ row: r, appearAt: 0 });
    if (r.id === "docs" && docsExpanded) {
      for (const child of DOCS_CHILDREN) {
        visibleRows.push({ row: child, appearAt: 66 });
      }
    }
    if (r.id === "Packages" && packagesExpanded) {
      for (const child of PACKAGES_CHILDREN) {
        visibleRows.push({ row: child, appearAt: 126 });
      }
    }
  }

  // Camera choreography:
  // 0..190: subtle left-center macro zoom onto tree guide lines
  // 190..360: silky glide right to macro-focus Right Inspector & code highlight
  const camZoom1 = easeInOutCubic((frame - 24) / 56);
  const camPanRight = easeInOutCubic((frame - 198) / 68);

  const scale = 0.94 + camZoom1 * 0.14 - camPanRight * 0.02;
  const tx = camZoom1 * 100 - camPanRight * 310;
  const ty = 56 + camZoom1 * 18 - camPanRight * 10;
  const rotY = 3.0 - camPanRight * 7.5;
  const rotX = 2.2 - camPanRight * 0.5;

  // Cursor path (window coordinates 1380x790)
  let cx = 248;
  let cy = 154;
  if (frame < 66) {
    const t = easeInOutCubic((frame - 18) / 42);
    cx = interpolate(t, [0, 1], [480, 244]);
    cy = interpolate(t, [0, 1], [310, 140]);
  } else if (frame < 126) {
    const t = easeInOutCubic((frame - 80) / 40);
    cx = interpolate(t, [0, 1], [244, 244]);
    cy = interpolate(t, [0, 1], [140, 245]);
  } else if (frame < 195) {
    const t = easeInOutCubic((frame - 142) / 46);
    cx = interpolate(t, [0, 1], [244, 342]);
    cy = interpolate(t, [0, 1], [245, 386]);
  } else if (frame < 306) {
    const t = easeInOutCubic((frame - 225) / 68);
    cx = interpolate(t, [0, 1], [342, 1168]);
    cy = interpolate(t, [0, 1], [386, 354]);
  } else {
    cx = 1168;
    cy = 354;
  }

  const cursorOpacity = interpolate(frame, [12, 26, 360, 390], [0, 1, 1, 0], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  const enter = smoothSpring(frame, 0, { damping: 24, stiffness: 120 });

  return (
    <AbsoluteFill style={{ opacity: env }}>
      <KineticHeader
        frame={frame}
        eyebrow="HIERARCHICAL TREE · ENHANCED INSPECTOR"
        title="多级树状层级细节 · 实时增强预览"
        subtitle="Windows 风格 1px 层级引导线无缝融合 macOS 原生质感，代码高亮、SHA-256 与绝对路径一眼直达"
        accentColor="#38a0ff"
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
            transform: `translate(${tx}px, ${ty + interpolate(enter, [0, 1], [35, 0])}px) scale(${scale}) rotateX(${rotX}deg) rotateY(${rotY}deg)`,
          }}
        >
          <FolioWindowShell
            theme="dark"
            viewMode="list"
            showSidebar={true}
            showInspector={true}
            activeSidebarId={frame >= 126 ? "tree-packages" : "tree-filework"}
            statusLeft={
              selectedId === "FolioVFS.swift"
                ? "共 15 项 · 已选「FolioVFS.swift」· 6.4 KB"
                : "共 10 项 · 树状展开已启用"
            }
            toastMessage={
              pathCopied
                ? "已复制绝对路径：.../Packages/FolioVFS/FolioVFS.swift"
                : null
            }
            inspector={
              <RightInspectorPanel
                theme="dark"
                fileName={selectedId === "FolioVFS.swift" ? "FolioVFS.swift" : "FolioApp.swift"}
                fileType="Swift 源码"
                fileSize={selectedId === "FolioVFS.swift" ? "6.4 KB" : "18.1 KB"}
                filePath="/Volumes/T9/super/filework/Packages/FolioVFS/FolioVFS.swift"
                copyHighlight={frame >= 302 && frame <= 368}
              />
            }
            overlays={
              <MacCursor
                x={cx}
                y={cy}
                opacity={cursorOpacity}
                clickFrames={[66, 126, 195, 306]}
                frame={frame}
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
              <div style={{ flex: 1, paddingTop: 4, overflow: "hidden" }}>
                {visibleRows.slice(0, 13).map(({ row, appearAt }) => {
                  const rowAnim = appearAt === 0 ? 1 : snappySpring(frame, appearAt);
                  return (
                    <div
                      key={row.id}
                      style={{
                        transform: `translateY(${(1 - rowAnim) * -8}px)`,
                        opacity: rowAnim,
                      }}
                    >
                      <TreeFileRow
                        row={row}
                        isExpanded={
                          (row.id === "docs" && docsExpanded) ||
                          (row.id === "Packages" && packagesExpanded) ||
                          (row.id === "FolioVFS" && packagesExpanded)
                        }
                        isSelected={row.id === selectedId}
                        highlightGuides={
                          selectedId === "FolioVFS.swift" &&
                          (row.id === "FolioVFS.swift" ||
                            row.id === "ArchiveFileProvider.swift" ||
                            row.id === "LocalFileProvider.swift")
                        }
                      />
                    </div>
                  );
                })}
              </div>
            </div>
          </FolioWindowShell>
        </div>
      </div>

      {/* Shortcut Keycap HUD positioned cleanly bottom-right below Inspector */}
      <KeycapHUD
        frame={frame}
        appearFrame={276}
        pressFrame={304}
        exitFrame={390}
        keys={["⌘", "⌥", "C"]}
        label="一键复制完整 POSIX 绝对路径"
        accentColor="#0a84ff"
        bottom={32}
        right={64}
      />
    </AbsoluteFill>
  );
};
