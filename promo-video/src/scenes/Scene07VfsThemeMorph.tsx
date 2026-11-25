import React from "react";
import { AbsoluteFill, interpolate, useCurrentFrame } from "remotion";
import { ARCHIVE_ROWS, MAIN_PROJECT_ROWS, SFTP_ROWS } from "../components/FolioData";
import {
  ListTableHeader,
  PaneHeaderBar,
  RightInspectorPanel,
  TreeFileRow,
} from "../components/FolioParts";
import { FolioWindowShell, WINDOW_HEIGHT, WINDOW_WIDTH } from "../components/FolioWindowShell";
import { KineticHeader } from "../components/KineticHeader";
import {
  SCENES,
  easeInOutCubic,
  sceneEnvelope,
  smoothSpring,
} from "../theme/designSystem";

/**
 * ACT 7 (41.0s - 47.0s, local frames 0..360):
 * Unified VFS (Archive Direct Read -> Remote SFTP) + Signature Apple Keynote Dark <-> Light Liquid Glass Sweep!
 * - f0..f104: Purple `ZIP` VFS badge — browsing inside `release-v1.0.zip!` as a native folder
 * - f104..f200: Teal `SFTP` VFS badge — browsing `sftp://prod-tokyo/var/www/folio` natively
 * - f200..f360: Prismatic diagonal light curtain sweeps smoothly across the 3D window,
 *               morphing Dark Obsidian Liquid Glass into gleaming Daylight Liquid Glass live!
 */
export const Scene07VfsThemeMorph: React.FC = () => {
  const frame = useCurrentFrame();
  const env = sceneEnvelope(frame, SCENES.vfsThemeMorph.duration, 16, 18);

  const stage: "archive" | "sftp" | "morph" =
    frame >= 200 ? "morph" : frame >= 104 ? "sftp" : "archive";

  // Diagonal glass curtain sweep from -12% to 118% across the window (frames 208..292)
  const sweep = easeInOutCubic((frame - 208) / 82);
  const curtainX = interpolate(sweep, [0, 1], [-18, 122]);
  const isLightHeader = frame >= 228;

  const rotY = interpolate(frame, [0, 180, 360], [-3.2, 2.8, -1.5], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });
  const scale = interpolate(frame, [0, 200, 360], [0.96, 1.0, 0.97], {
    extrapolateLeft: "clamp",
    extrapolateRight: "clamp",
  });

  const renderShowcaseWindow = (theme: "dark" | "light") => {
    if (stage === "archive") {
      return (
        <FolioWindowShell
          theme={theme}
          tabs={[
            { id: "filework", title: "filework" },
            { id: "zip", title: "release-v1.0.zip", badge: "zip" },
          ]}
          activeTabId="zip"
          activeSidebarId="tree-filework"
          statusLeft="ZIP 虚拟只读浏览 · 按空格瞬时预览或直接拖出单文件"
          inspector={
            <RightInspectorPanel
              theme={theme}
              mode="archive"
              vfsEngineLabel="ARCHIVE VFS"
              fileName="release-v1.0.zip"
              fileType="ZIP 虚拟归档"
              fileSize="48.2 MB"
              filePath="archive:///Volumes/T9/super/filework/release-v1.0.zip!/"
              git={undefined}
              showHash={true}
            />
          }
        >
          <div style={{ flex: 1, display: "flex", flexDirection: "column" }}>
            <PaneHeaderBar
              theme={theme}
              schemeBadge={{ text: "ZIP", type: "archive" }}
              breadcrumbs={["filework", "release-v1.0.zip!"]}
            />
            <ListTableHeader theme={theme} />
            <div style={{ flex: 1, paddingTop: 4 }}>
              {ARCHIVE_ROWS.map((r) => (
                <TreeFileRow
                  key={r.id}
                  row={r}
                  theme={theme}
                  isSelected={r.id === "zip-app"}
                />
              ))}
            </div>
          </div>
        </FolioWindowShell>
      );
    }

    if (stage === "sftp") {
      return (
        <FolioWindowShell
          theme={theme}
          tabs={[
            { id: "filework", title: "filework" },
            { id: "sftp", title: "prod-tokyo", badge: "sftp" },
          ]}
          activeTabId="sftp"
          activeSidebarId="remote-sftp"
          statusLeft="SFTP VFS 已加密连接 (Keychain 托管凭据) · 4 项"
          inspector={
            <RightInspectorPanel
              theme={theme}
              mode="code"
              vfsEngineLabel="SFTP VFS"
              fileName="nginx.conf"
              fileType="远程配置文件"
              fileSize="3.2 KB"
              filePath="sftp://prod-tokyo/var/www/folio/nginx.conf"
              git={undefined}
            />
          }
        >
          <div style={{ flex: 1, display: "flex", flexDirection: "column" }}>
            <PaneHeaderBar
              theme={theme}
              schemeBadge={{ text: "SFTP", type: "remote" }}
              breadcrumbs={["prod-tokyo", "var", "www", "folio"]}
            />
            <ListTableHeader theme={theme} />
            <div style={{ flex: 1, paddingTop: 4 }}>
              {SFTP_ROWS.map((r) => (
                <TreeFileRow
                  key={r.id}
                  row={r}
                  theme={theme}
                  isSelected={r.id === "sftp-dmg"}
                />
              ))}
            </div>
          </div>
        </FolioWindowShell>
      );
    }

    // Stage 3: Light <-> Dark Liquid Glass showcase
    return (
      <FolioWindowShell
        theme={theme}
        tabs={[
          { id: "filework", title: "filework" },
          { id: "sftp", title: "prod-tokyo", badge: "sftp" },
        ]}
        activeTabId="filework"
        activeSidebarId="tree-filework"
        statusLeft="macOS 26/27 Liquid Glass · 自适应浅色 / 深色与标准 / 紧凑双密度"
        inspector={
          <RightInspectorPanel
            theme={theme}
            mode="image"
            fileName="LiquidGlass-Hero.png"
            fileType="PNG 图像"
            fileSize="3.6 MB"
            filePath="/Volumes/T9/super/filework/LiquidGlass-Hero.png"
          />
        }
      >
        <div style={{ flex: 1, display: "flex", flexDirection: "column" }}>
          <PaneHeaderBar
            theme={theme}
            breadcrumbs={["T9", "super", "filework"]}
            gitBranch="main"
            gitDirty={2}
          />
          <ListTableHeader theme={theme} />
          <div style={{ flex: 1, paddingTop: 4 }}>
            {MAIN_PROJECT_ROWS.map((r) => (
              <TreeFileRow
                key={r.id}
                row={r}
                theme={theme}
                isSelected={r.id === "LiquidGlass-Hero.png"}
              />
            ))}
          </div>
        </div>
      </FolioWindowShell>
    );
  };

  const enter = smoothSpring(frame, 0, { damping: 24, stiffness: 120 });

  return (
    <AbsoluteFill style={{ opacity: env }}>
      <KineticHeader
        frame={frame}
        eyebrow={
          stage === "archive"
            ? "UNIFIED VFS · ARCHIVE DIRECT BROWSE"
            : stage === "sftp"
              ? "UNIFIED VFS · SFTP / S3 / WEBDAV / SMB"
              : "LIQUID GLASS · LIGHT & DARK ADAPTIVE"
        }
        title={
          stage === "archive"
            ? "压缩包免解压直读 · 像普通目录一样浏览"
            : stage === "sftp"
              ? "SFTP · S3 · WebDAV 远程协议原生直连"
              : "深色深邃 · 浅色通透 · 原生液态玻璃美学"
        }
        subtitle={
          stage === "archive"
            ? "ZIP / TAR / 7z 统一 VFS 协议直通，按需流式释放单文件，大归档也能秒开"
            : stage === "sftp"
              ? "Keychain 加密托管凭据，本地与云端同一套交互逻辑，双栏互拖即传"
              : "原生释放 macOS 26/27 Liquid Glass 镜面折光，完美向下兼容 macOS 15 Sequoia"
        }
        accentColor={
          stage === "archive"
            ? "#bf5af2"
            : stage === "sftp"
              ? "#2ac8b0"
              : "#007aff"
        }
        lightMode={isLightHeader}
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
            position: "relative",
            width: WINDOW_WIDTH,
            height: WINDOW_HEIGHT,
            transform: `translateY(${56 + interpolate(enter, [0, 1], [30, 0])}px) scale(${scale}) rotateX(1.8deg) rotateY(${rotY}deg)`,
          }}
        >
          {/* Base Dark Layer */}
          <div style={{ position: "absolute", inset: 0 }}>
            {renderShowcaseWindow("dark")}
          </div>

          {/* Morphing Daylight Liquid Glass Overlay clipped by diagonal sweeping curtain */}
          {stage === "morph" && sweep > 0.001 && (
            <div
              style={{
                position: "absolute",
                inset: 0,
                clipPath: `polygon(0% 0%, ${curtainX + 10}% 0%, ${curtainX - 10}% 100%, 0% 100%)`,
                WebkitClipPath: `polygon(0% 0%, ${curtainX + 10}% 0%, ${curtainX - 10}% 100%, 0% 100%)`,
              }}
            >
              {renderShowcaseWindow("light")}
            </div>
          )}

          {/* Prismatic Glass Light Beam riding the exact diagonal morph boundary */}
          {stage === "morph" && sweep > 0.01 && sweep < 0.99 && (
            <div
              style={{
                position: "absolute",
                top: -40,
                bottom: -40,
                left: `${curtainX}%`,
                width: 90,
                marginLeft: -45,
                transform: "skewX(-10deg)",
                background:
                  "linear-gradient(90deg, transparent 0%, rgba(120,210,255,0.45) 42%, rgba(255,255,255,0.92) 50%, rgba(190,150,255,0.45) 58%, transparent 100%)",
                filter: "blur(6px)",
                pointerEvents: "none",
                zIndex: 85,
              }}
            />
          )}
        </div>
      </div>
    </AbsoluteFill>
  );
};
