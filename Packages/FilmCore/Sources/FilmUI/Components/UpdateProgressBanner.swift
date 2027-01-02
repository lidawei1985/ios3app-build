import SwiftUI
import FilmCore

/// 更新进度条（2026-12-29 主人钦定：「需要更新提示进度起码我能知道在更新」
/// 「更新了什么版本详情这些该有的」）。
///
/// 只是一条顶部轻提示，不弹打断式弹窗、绝不打开网页：
/// - 显示版本号 / 标题 / 更新详情 / 包大小；
/// - 显示真实阶段与进度（挑通道 → 唤起 LiveContainer → 下载安装预计进度）；
/// - 可展开看完整更新详情，可收起，可重新唤起安装。
struct UpdateProgressBanner: View {
    @ObservedObject private var updater = UpdateChecker.shared
    @Environment(\.filmTheme) private var theme
    @State private var expanded = false

    var body: some View {
        Group {
            if updater.bannerVisible {
                VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(theme.accent)
                Text(updater.remoteTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                if !updater.remoteVersion.isEmpty {
                    Text(updater.remoteVersion)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(theme.accent.opacity(0.14))
                        .clipShape(Capsule())
                }
                Spacer(minLength: 4)
                Button {
                    updater.dismissBanner()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(.plain)
            }

            // 进度条 + 百分比 + 包大小
            HStack(spacing: 8) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(theme.textSecondary.opacity(0.18))
                        Capsule().fill(theme.accent).frame(width: g.size.width * fraction)
                    }
                }
                .frame(height: 4)
                Text(percentText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.textPrimary)
                    .frame(width: 36, alignment: .trailing)
                if updater.remoteSizeBytes > 0 {
                    Text(sizeText)
                        .font(.caption2)
                        .foregroundStyle(theme.textSecondary)
                }
            }

            Text(statusText)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
                .lineLimit(2)

            // 更新详情（可展开全文）
            if !updater.remoteNotes.isEmpty {
                Text(updater.remoteNotes)
                    .font(.caption2)
                    .foregroundStyle(theme.textPrimary.opacity(0.85))
                    .lineLimit(expanded ? nil : 2)
                    .onTapGesture { expanded.toggle() }
            }

            if case .failed = updater.progress {
                Button {
                    updater.installLatest()
                } label: {
                    Text("重新唤起安装")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(theme.accent.opacity(0.35), lineWidth: 0.8)
        )
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
        .transition(.move(edge: .top).combined(with: .opacity))
        .animation(.easeOut(duration: 0.25), value: updater.bannerVisible)
            }
        }
    }

    private var fraction: Double {
        switch updater.progress {
        case .idle, .checking:         return 0.04
        case .selectingChannel:        return 0.10
        case .startingDownload:        return 0.16
        case .installing(let p, _):    return min(0.99, max(0.16, p / 100.0))
        case .done:                    return 1.0
        case .failed:                  return 0.16
        }
    }

    private var percentText: String {
        switch updater.progress {
        case .installing(let p, _):    return String(format: "%.0f%%", p)
        case .done:                    return "100%"
        default:                       return "准备中"
        }
    }

    private var statusText: String {
        switch updater.progress {
        case .idle:
            return "发现新版本，即将自动更新…"
        case .checking:
            return "正在检查最新版本…"
        case .selectingChannel:
            return "正在选择最快下载通道…"
        case .startingDownload:
            return "已唤起 LiveContainer，正在后台下载安装（数据保留）"
        case .installing(_, let eta):
            if eta > 0 {
                return "LiveContainer 下载安装中 · 预计约 \(eta) 秒（iOS 不允许读取宿主精确进度，此为按网速估算）"
            }
            return "LiveContainer 正在安装，若超过 2 分钟未变请点「重新唤起安装」或在 LiveContainer 内手动导入"
        case .done:
            return "安装已发起，重启 App 即可用上新版"
        case .failed(let msg):
            return msg
        }
    }

    private var sizeText: String {
        let mb = Double(updater.remoteSizeBytes) / 1024 / 1024
        return String(format: "%.1f MB", mb)
    }
}
