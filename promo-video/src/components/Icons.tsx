import React from "react";

interface IconProps {
  size?: number;
  color?: string;
}

export const FolderIcon: React.FC<IconProps & { accent?: string }> = ({
  size = 18,
  accent = "#38a0ff",
}) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none">
    <path
      d="M2.5 6.8C2.5 5.53 3.53 4.5 4.8 4.5H9.1C9.75 4.5 10.36 4.78 10.79 5.26L11.8 6.4H19.2C20.47 6.4 21.5 7.43 21.5 8.7V17.4C21.5 18.67 20.47 19.7 19.2 19.7H4.8C3.53 19.7 2.5 18.67 2.5 17.4V6.8Z"
      fill={accent}
      fillOpacity={0.28}
    />
    <path
      d="M2.5 9.2C2.5 8.21 3.31 7.4 4.3 7.4H19.7C20.69 7.4 21.5 8.21 21.5 9.2V17.4C21.5 18.67 20.47 19.7 19.2 19.7H4.8C3.53 19.7 2.5 18.67 2.5 17.4V9.2Z"
      fill={accent}
    />
    <path
      d="M3.5 9.2H20.5"
      stroke="rgba(255,255,255,0.4)"
      strokeWidth={0.9}
      strokeLinecap="round"
    />
  </svg>
);

export const SwiftFileIcon: React.FC<IconProps> = ({ size = 18 }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none">
    <rect x="3.5" y="2.5" width="17" height="19" rx="3.2" fill="#f97316" fillOpacity={0.18} stroke="#fb923c" strokeWidth="1.2" />
    <path d="M8 10L11 13L8 16" stroke="#fb923c" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" />
    <path d="M12.5 15.5H16" stroke="#fb923c" strokeWidth="1.7" strokeLinecap="round" />
  </svg>
);

export const MarkdownFileIcon: React.FC<IconProps> = ({ size = 18 }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none">
    <rect x="3.5" y="2.5" width="17" height="19" rx="3.2" fill="#38bdf8" fillOpacity={0.16} stroke="#38bdf8" strokeWidth="1.2" />
    <path d="M7.5 8.5H16.5M7.5 12H16.5M7.5 15.5H13" stroke="#38bdf8" strokeWidth="1.6" strokeLinecap="round" />
  </svg>
);

export const ArchiveFileIcon: React.FC<IconProps> = ({ size = 18 }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none">
    <rect x="3.5" y="2.5" width="17" height="19" rx="3.2" fill="#bf5af2" fillOpacity={0.2} stroke="#bf5af2" strokeWidth="1.25" />
    <path d="M12 5V14.5" stroke="#d88bff" strokeWidth="1.6" strokeDasharray="2 2" strokeLinecap="round" />
    <rect x="9.5" y="14.5" width="5" height="3.5" rx="1" fill="#bf5af2" />
  </svg>
);

export const ImageFileIcon: React.FC<IconProps> = ({ size = 18 }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none">
    <rect x="3.5" y="3.5" width="17" height="17" rx="3.2" fill="#818cf8" fillOpacity={0.2} stroke="#818cf8" strokeWidth="1.25" />
    <circle cx="9" cy="9" r="1.6" fill="#c084fc" />
    <path d="M5.5 17.5L10.2 12.6L13.5 15.8L15.8 13.5L18.5 17.5" stroke="#a5b4fc" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
  </svg>
);

export const PdfFileIcon: React.FC<IconProps> = ({ size = 18 }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none">
    <rect x="3.5" y="2.5" width="17" height="19" rx="3.2" fill="#fb7185" fillOpacity={0.18} stroke="#fb7185" strokeWidth="1.2" />
    <text x="12" y="14.5" textAnchor="middle" fill="#fda4af" fontSize="6.5" fontWeight="700" fontFamily="ui-monospace, monospace">PDF</text>
  </svg>
);

export const VideoFileIcon: React.FC<IconProps> = ({ size = 18 }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none">
    <rect x="3.5" y="4" width="17" height="16" rx="3.2" fill="#f472b6" fillOpacity={0.2} stroke="#f472b6" strokeWidth="1.25" />
    <polygon points="10,8.5 16,12 10,15.5" fill="#f472b6" />
  </svg>
);

export const ServerIcon: React.FC<IconProps> = ({ size = 15, color = "#2ac8b0" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round">
    <rect x="3" y="4" width="18" height="6" rx="2" />
    <rect x="3" y="14" width="18" height="6" rx="2" />
    <circle cx="7" cy="7" r="0.8" fill={color} />
    <circle cx="7" cy="17" r="0.8" fill={color} />
  </svg>
);

export const DriveIcon: React.FC<IconProps> = ({ size = 15, color = "#ff9f0a" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round">
    <rect x="3" y="6" width="18" height="12" rx="3" />
    <line x1="7" y1="14" x2="11" y2="14" />
    <circle cx="17" cy="14" r="1" fill={color} />
  </svg>
);

export const CloudIcon: React.FC<IconProps> = ({ size = 15, color = "#38bdf8" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round">
    <path d="M17.5 19H7a4.5 4.5 0 0 1-.4-8.98A5.5 5.5 0 0 1 17.3 9a4 4 0 0 1 .2 10Z" />
  </svg>
);

export const TerminalIcon: React.FC<IconProps> = ({ size = 14, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
    <polyline points="4 17 10 11 4 5" />
    <line x1="12" y1="19" x2="20" y2="19" />
  </svg>
);

export const SidebarLeftIcon: React.FC<IconProps> = ({ size = 14, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.8" strokeLinecap="round">
    <rect x="3" y="4" width="18" height="16" rx="3" />
    <line x1="9" y1="4" x2="9" y2="20" />
  </svg>
);

export const SidebarRightIcon: React.FC<IconProps> = ({ size = 14, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.8" strokeLinecap="round">
    <rect x="3" y="4" width="18" height="16" rx="3" />
    <line x1="15" y1="4" x2="15" y2="20" />
  </svg>
);

export const DualPaneIcon: React.FC<IconProps> = ({ size = 14, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.8" strokeLinecap="round">
    <rect x="3" y="4" width="18" height="16" rx="2.5" />
    <line x1="12" y1="4" x2="12" y2="20" />
  </svg>
);

export const ListIcon: React.FC<IconProps> = ({ size = 13, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="2" strokeLinecap="round">
    <line x1="8" y1="6" x2="21" y2="6" />
    <line x1="8" y1="12" x2="21" y2="12" />
    <line x1="8" y1="18" x2="21" y2="18" />
    <circle cx="4" cy="6" r="1.3" fill={color} />
    <circle cx="4" cy="12" r="1.3" fill={color} />
    <circle cx="4" cy="18" r="1.3" fill={color} />
  </svg>
);

export const GridIcon: React.FC<IconProps> = ({ size = 13, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.9">
    <rect x="3.5" y="3.5" width="7" height="7" rx="1.6" />
    <rect x="13.5" y="3.5" width="7" height="7" rx="1.6" />
    <rect x="3.5" y="13.5" width="7" height="7" rx="1.6" />
    <rect x="13.5" y="13.5" width="7" height="7" rx="1.6" />
  </svg>
);

export const ColumnsIcon: React.FC<IconProps> = ({ size = 13, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.9">
    <rect x="3" y="4" width="18" height="16" rx="2.2" />
    <line x1="9" y1="4" x2="9" y2="20" />
    <line x1="15" y1="4" x2="15" y2="20" />
  </svg>
);

export const SearchIcon: React.FC<IconProps> = ({ size = 14, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="2" strokeLinecap="round">
    <circle cx="11" cy="11" r="7.5" />
    <line x1="20.5" y1="20.5" x2="16.4" y2="16.4" />
  </svg>
);

export const CopyIcon: React.FC<IconProps> = ({ size = 13, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.9" strokeLinecap="round" strokeLinejoin="round">
    <rect x="9" y="9" width="11" height="11" rx="2" />
    <path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1" />
  </svg>
);

export const ScissorsIcon: React.FC<IconProps> = ({ size = 13, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="1.9" strokeLinecap="round" strokeLinejoin="round">
    <circle cx="6" cy="6" r="3" />
    <circle cx="6" cy="18" r="3" />
    <line x1="20" y1="4" x2="8.12" y2="15.88" />
    <line x1="14.47" y1="14.48" x2="20" y2="20" />
    <line x1="8.12" y1="8.12" x2="12" y2="12" />
  </svg>
);

export const GitBranchIcon: React.FC<IconProps> = ({ size = 12, color = "currentColor" }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
    <line x1="6" y1="3" x2="6" y2="15" />
    <circle cx="18" cy="6" r="3" />
    <circle cx="6" cy="18" r="3" />
    <path d="M18 9a9 9 0 0 1-9 9" />
  </svg>
);

export const FileKindIcon: React.FC<{ kind: string; size?: number }> = ({
  kind,
  size = 18,
}) => {
  switch (kind) {
    case "folder":
      return <FolderIcon size={size} />;
    case "swift":
    case "code":
      return <SwiftFileIcon size={size} />;
    case "md":
      return <MarkdownFileIcon size={size} />;
    case "archive":
      return <ArchiveFileIcon size={size} />;
    case "image":
      return <ImageFileIcon size={size} />;
    case "pdf":
      return <PdfFileIcon size={size} />;
    case "video":
      return <VideoFileIcon size={size} />;
    default:
      return <MarkdownFileIcon size={size} />;
  }
};
