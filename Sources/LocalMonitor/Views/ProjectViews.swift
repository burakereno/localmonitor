import AppKit
import SwiftUI

struct ProjectCardView: View, Equatable {
    let project: LocalProject
    let state: ProjectRuntimeState
    let identity: ProjectIdentity?
    let preflight: PreflightResult?
    let conflict: DiscoveredPort?
    let cleanRestartState: CleanRestartState?
    let cacheState: ProjectCacheState?
    let sharesNetwork: Bool
    var resourceState: ProjectResourceState? = nil
    var isInstalling = false
    var nodeInstallation: ProjectNodeInstallationState? = nil
    var nodeInstallDisabled = false
    let browserHostnames: [String]
    let onStart: () -> Void
    let onStop: () -> Void
    let onRestart: () -> Void
    let onCleanRestart: (Bool) -> Void
    let onOpen: () -> Void
    let onOpenHostname: (String) -> Void
    let onCopyURL: () -> Void
    let onLogs: () -> Void
    let onWorkspaceApps: () -> Void
    let onUseCompatibleNode: () -> Void
    let onInstallNode: () -> Void
    let onCancelNodeInstallation: () -> Void

    // Actions always address the same model and project. Ignore closure identity on refresh.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.project == rhs.project && lhs.state == rhs.state && lhs.identity == rhs.identity
            && lhs.preflight == rhs.preflight && lhs.conflict == rhs.conflict
            && lhs.cleanRestartState == rhs.cleanRestartState && lhs.cacheState == rhs.cacheState
            && lhs.sharesNetwork == rhs.sharesNetwork && lhs.resourceState == rhs.resourceState
            && lhs.isInstalling == rhs.isInstalling && lhs.nodeInstallation == rhs.nodeInstallation
            && lhs.nodeInstallDisabled == rhs.nodeInstallDisabled && lhs.browserHostnames == rhs.browserHostnames
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 9) {
                ProjectAvatarView(project: project, tint: kindTint)

                VStack(alignment: .leading, spacing: 2) {
                    Text(project.displayName)
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(1)

                    Text(project.compactPath)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    ProjectStartButton(
                        status: state.status,
                        isExternal: state.ownership == .external,
                        disabled: startDisabled,
                        action: onStart
                    )

                    IconActionButton(
                        systemName: "stop.fill",
                        help: "Stop",
                        tint: .red,
                        disabled: stopDisabled,
                        action: onStop
                    )

                    IconActionButton(
                        systemName: "arrow.clockwise",
                        help: "Restart",
                        tint: .orange,
                        disabled: isPreparing || state.status == .starting || cleanRestartState?.isActive == true,
                        action: onRestart
                    )
                }
            }

            HStack(spacing: 6) {
                ProjectKindChip(kind: project.kind)
                MetadataChip(icon: "number", text: String(project.port))
                if let branch = identity?.branch {
                    MetadataChip(icon: "arrow.triangle.branch", text: branch)
                }
                if let startedAt = state.startedAt, showsUptime {
                    UptimeChipView(startedAt: startedAt, kind: project.kind, status: state.status)
                }
                Spacer()

                if project.workspaceRootPath != nil {
                    IconActionButton(systemName: "square.grid.2x2", help: "Workspace Apps", action: onWorkspaceApps)
                }
                ProjectBrowserButtonView(
                    hostnames: browserHostnames,
                    port: state.observedPort ?? project.port,
                    onOpen: onOpen,
                    onOpenHostname: onOpenHostname
                )
                IconActionButton(systemName: "link", help: "Copy Localhost URL", action: onCopyURL)
                IconActionButton(systemName: "doc.text.magnifyingglass", help: "Requirements, Diagnostics & Logs", action: onLogs)
            }

            if let progress = cleanRestartState, progress.operation == .restart || progress.phase == .failed {
                CleanRestartProgressView(state: progress)
            }
            if state.status == .crashed, let failure = state.lastFailure, failure != preflight?.summary {
                Text(failure).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }

            if let warning = state.ownershipWarning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            if sharesNetwork {
                Label("Listening on all network interfaces", systemImage: "network")
                    .font(.caption).foregroundStyle(.orange)
            }

            if project.kind.supportsCleanRestart {
                CacheControlRowView(
                    cacheState: cacheState,
                    operationState: cacheOperationState,
                    action: { onCleanRestart(false) }
                )
                .contextMenu {
                    if project.kind == .astro {
                        Button("Clean Cache and Delete dist…", role: .destructive) {
                            let alert = NSAlert()
                            alert.messageText = "Delete the cache and all files in dist?"
                            alert.informativeText = project.folderURL.appendingPathComponent("dist").path
                            alert.addButton(withTitle: "Cancel")
                            alert.addButton(withTitle: "Delete")
                            if alert.runModal() == .alertSecondButtonReturn { onCleanRestart(true) }
                        }
                    }
                }
                .disabled(isPreparing || cleanRestartState?.isActive == true)
            }

            if isInstalling { Text("Installing dependencies…").font(.caption).foregroundStyle(.secondary) }

            if let sample = resourceState?.samples.last {
                Text((state.pid == nil ? "Last: " : "") + sample.summary).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                if let warning = resourceState?.warning {
                    Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }

            ProjectNodeInstallationView(
                preflight: preflight, state: nodeInstallation,
                disabled: nodeInstallDisabled || isPreparing || cleanRestartState?.isActive == true,
                onUseCompatible: onUseCompatibleNode, onInstall: onInstallNode, onCancel: onCancelNodeInstallation
            )
            if let node = preflight?.launchEnvironment?.node, node.usesCompatibleVersion {
                Label("Using installed Node.js \(node.version.description)", systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let preflight, preflight.issues.contains(where: { $0.severity != .info && $0.missingNode == nil }) {
                Text(preflight.issues.filter { $0.severity != .info && $0.missingNode == nil }.map(\.message).joined(separator: " · "))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(preflight.isClear ? .orange : .red)
                    .lineLimit(2)
            }

            if let conflict {
                Text("Port \(String(project.port)) is used by \(conflict.displayOwner).")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .padding(9)
                    .background {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Color.orange.opacity(0.08))
                    }
            }

            if state.status == .portMismatch, let observedPort = state.observedPort {
                Text("Expected \(String(project.port)), running on \(String(observedPort)).")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .padding(9)
                    .background {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Color.orange.opacity(0.08))
                    }
            }

            if state.status == .noResponse {
                Text(state.lastMessage ?? "Port is open, but localhost is not responding.")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .padding(9)
                    .background {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Color.red.opacity(0.08))
                    }
            }

        }
        .padding(12)
        .localCardBackground()
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(statusBorderColor, lineWidth: statusBorderWidth)
                .allowsHitTesting(false)
        }
    }

    private var kindTint: Color {
        switch project.kind {
        case .nextjs:
            return .primary
        case .hono:
            return .orange
        case .vite, .supabase:
            return .green
        case .astro, .storybook:
            return .purple
        case .remix, .sveltekit, .nuxt:
            return .blue
        case .expo:
            return .cyan
        case .prisma:
            return .indigo
        case .unknown:
            return .blue
        }
    }

    private var startDisabled: Bool {
        if isPreparing { return true }
        switch state.status {
        case .running, .warmingUp, .responseDelayed, .starting, .portMismatch, .noPort, .noResponse:
            return true
        case .stopped, .portBusy, .crashed:
            return cleanRestartState?.isActive == true
        }
    }

    private var isPreparing: Bool { isInstalling || nodeInstallation?.isRunning == true }

    private var stopDisabled: Bool {
        switch state.status {
        case .stopped, .portBusy:
            return true
        case .starting, .running, .warmingUp, .responseDelayed, .portMismatch, .noPort, .noResponse, .crashed:
            return false
        }
    }

    private var showsUptime: Bool {
        switch state.status {
        case .running, .warmingUp, .responseDelayed, .starting, .portMismatch, .noPort, .noResponse:
            return true
        case .stopped, .portBusy, .crashed:
            return false
        }
    }

    private var cacheOperationState: CleanRestartState? {
        guard cleanRestartState?.operation == .cacheClean else { return nil }
        return cleanRestartState
    }

    private var statusBorderColor: Color {
        if cleanRestartState?.isActive == true {
            return .orange.opacity(0.48)
        }

        switch state.status {
        case .running:
            return .green.opacity(0.42)
        case .starting, .warmingUp, .responseDelayed, .portBusy, .portMismatch, .noPort:
            return .orange.opacity(0.46)
        case .noResponse, .crashed:
            return .red.opacity(0.48)
        case .stopped:
            return .clear
        }
    }

    private var statusBorderWidth: CGFloat {
        cleanRestartState?.isActive == true || state.status != .stopped ? 1 : 0
    }
}

struct ProjectStartButton: View {
    let status: ProjectRunStatus
    let isExternal: Bool
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            content
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(helpText)
        .accessibilityLabel(helpText)
    }

    @ViewBuilder
    private var content: some View {
        if showsStatusPill {
            HStack(spacing: 5) {
                if status == .starting || status == .warmingUp {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 10, height: 10)
                } else if status == .running {
                    Circle()
                        .fill(tint)
                        .frame(width: 7, height: 7)
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: 9, weight: .bold))
                }

                Text(statusText)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background {
                RoundedRectangle(cornerRadius: 5)
                    .fill(tint.opacity(0.10))
            }
        } else {
            Image(systemName: "play.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.45) : Color.green)
                .frame(width: 24, height: 24)
                .background {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.primary.opacity(disabled ? 0.035 : 0.065))
                }
        }
    }

    private var showsStatusPill: Bool {
        switch status {
        case .starting, .running, .warmingUp, .responseDelayed, .portMismatch, .noPort, .noResponse:
            return true
        case .stopped, .portBusy, .crashed:
            return false
        }
    }

    private var tint: Color {
        switch status {
        case .running:
            return .green
        case .starting, .warmingUp, .responseDelayed, .portMismatch, .noPort:
            return .orange
        case .noResponse:
            return .red
        case .crashed:
            return .red
        case .stopped, .portBusy:
            return .secondary
        }
    }

    private var iconName: String {
        switch status {
        case .portMismatch:
            return "arrow.left.arrow.right"
        case .noPort:
            return "network.slash"
        case .noResponse:
            return "wifi.exclamationmark"
        case .starting, .warmingUp:
            return "hourglass"
        case .responseDelayed:
            return "clock"
        case .running:
            return "checkmark.circle"
        case .stopped:
            return "play.fill"
        case .portBusy:
            return "exclamationmark.triangle"
        case .crashed:
            return "xmark.octagon"
        }
    }

    private var helpText: String {
        guard showsStatusPill else { return "Start" }
        return isExternal ? "\(status.displayName) — External process" : status.displayName
    }

    private var statusText: String {
        isExternal ? "\(status.displayName) (Ext.)" : status.displayName
    }
}

struct ProjectInlineStatusChip: View {
    let status: ProjectRunStatus

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: iconName)
                .font(.system(size: 9, weight: .bold))

            Text(status.displayName)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: 5)
                .fill(tint.opacity(0.10))
        }
        .help(status.displayName)
    }

    private var tint: Color {
        switch status {
        case .starting, .warmingUp, .responseDelayed, .portMismatch, .noPort:
            return .orange
        case .running:
            return .green
        case .noResponse, .crashed:
            return .red
        case .stopped, .portBusy:
            return .secondary
        }
    }

    private var iconName: String {
        switch status {
        case .portMismatch:
            return "arrow.left.arrow.right"
        case .noPort:
            return "network.slash"
        case .noResponse:
            return "wifi.exclamationmark"
        case .starting, .warmingUp:
            return "hourglass"
        case .responseDelayed:
            return "clock"
        case .running:
            return "checkmark.circle"
        case .stopped:
            return "stop.circle"
        case .portBusy:
            return "exclamationmark.triangle"
        case .crashed:
            return "xmark.octagon"
        }
    }
}

struct UptimeChipView: View {
    let startedAt: Date
    let kind: ProjectKind
    let status: ProjectRunStatus

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let elapsed = elapsed(at: context.date)
            let uptimeText = uptimeText(elapsed: elapsed)
            let uptimeTint = uptimeTint(elapsed: elapsed)

            HStack(spacing: 5) {
                Circle()
                    .fill(statusTint)
                    .frame(width: 7, height: 7)
                    .overlay {
                        Circle()
                            .stroke(statusTint.opacity(0.35), lineWidth: 2)
                    }
                    .accessibilityHidden(true)

                Text(uptimeText)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(uptimeTint)
            .metadataChipStyle(fill: uptimeTint.opacity(0.10))
            .help(helpText(elapsed: elapsed, uptimeText: uptimeText))
        }
    }

    private func elapsed(at date: Date) -> TimeInterval {
        max(0, date.timeIntervalSince(startedAt))
    }

    private func uptimeText(elapsed: TimeInterval) -> String {
        let minutes = Int(elapsed / 60)
        let hours = Int(elapsed / 3_600)
        let days = Int(elapsed / 86_400)
        let limitDays = Int(kind.uptimeLimit / 86_400)

        if elapsed >= kind.uptimeLimit {
            return "\(limitDays)d+"
        }

        if minutes < 60 {
            return "\(max(minutes, 1))m"
        }

        if hours < 24 {
            return "\(hours)h"
        }

        let remainingHours = (hours % 24)
        return remainingHours == 0 ? "\(days)d" : "\(days)d \(remainingHours)h"
    }

    private func uptimeTint(elapsed: TimeInterval) -> Color {
        let ratio = min(max(elapsed / kind.uptimeLimit, 0), 1)

        switch ratio {
        case 0..<0.25:
            return .green
        case 0.25..<0.55:
            return .yellow
        case 0.55..<0.85:
            return .orange
        default:
            return .red
        }
    }

    private var statusTint: Color {
        switch status {
        case .running:
            return .green
        case .starting, .warmingUp, .responseDelayed, .portBusy, .portMismatch, .noPort:
            return .orange
        case .noResponse, .crashed:
            return .red
        case .stopped:
            return .secondary.opacity(0.75)
        }
    }

    private func helpText(elapsed: TimeInterval, uptimeText: String) -> String {
        let limitDays = Int(kind.uptimeLimit / 86_400)
        if elapsed >= kind.uptimeLimit * 0.85 {
            return "Running for \(uptimeText). Cache clean recommended near \(limitDays)d."
        }

        return "Running for \(uptimeText). Recommended max: \(limitDays)d."
    }
}

struct CacheControlRowView: View {
    let cacheState: ProjectCacheState?
    let operationState: CleanRestartState?
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: action) {
                HStack(spacing: 5) {
                    Image(systemName: buttonIconName)
                        .font(.system(size: 9, weight: .bold))

                    Text("Cache")
                        .font(.system(size: 10, weight: .bold))
                        .lineLimit(1)
                }
                .foregroundStyle(buttonDisabled ? Color.secondary : tint)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(tint.opacity(buttonDisabled ? 0.07 : 0.14))
                }
            }
            .buttonStyle(.plain)
            .disabled(buttonDisabled)
            .help(buttonHelp)
            .accessibilityLabel("Cache")

            Text(valueText)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(textTint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            CacheUsageBarView(ratio: barRatio, tint: tint)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 7)
                .fill(tint.opacity(0.065))
        }
        .help(helpText)
    }

    private var valueText: String {
        if let operationState {
            switch operationState.phase {
            case .done:
                return operationState.message
            case .failed:
                return "Failed"
            case .stopping, .cleaning, .starting, .checking:
                let percent = Int((operationState.progress * 100).rounded())
                return "\(operationState.message) · \(percent)%"
            }
        }

        guard let cacheState else { return "Measuring" }
        return CacheUsageFormatter.string(bytes: cacheState.bytes, limitBytes: cacheState.limitBytes)
    }

    private var helpText: String {
        if let operationState {
            return operationState.message
        }

        guard let cacheState else {
            return "Measuring cache size"
        }

        let percent = Int((cacheState.fillRatio * 100).rounded())
        return "\(valueText) cache, \(percent)% of limit"
    }

    private var tint: Color {
        if let operationState {
            switch operationState.phase {
            case .done:
                return .green
            case .failed:
                return .red
            case .stopping, .cleaning, .starting, .checking:
                return .orange
            }
        }

        guard let cacheState else { return .green }

        switch cacheState.fillRatio {
        case 0..<0.55:
            return .green
        case 0.55..<0.85:
            return .orange
        default:
            return .red
        }
    }

    private var textTint: Color {
        guard let operationState else { return .secondary }

        switch operationState.phase {
        case .done:
            return .green
        case .failed:
            return .red
        case .stopping, .cleaning, .starting, .checking:
            return .orange
        }
    }

    private var barRatio: Double {
        if let operationState {
            return operationState.progress
        }

        return cacheState?.fillRatio ?? 0
    }

    private var buttonDisabled: Bool {
        operationState?.isActive == true
    }

    private var buttonIconName: String {
        guard let operationState else { return "sparkles" }

        switch operationState.phase {
        case .stopping:
            return "stop.fill"
        case .cleaning:
            return "sparkles"
        case .starting:
            return "play.fill"
        case .checking:
            return "wifi"
        case .done:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }

    private var buttonHelp: String {
        if let operationState, operationState.isActive {
            return "Cache cleanup is running"
        }

        return "Clean cache"
    }

}

struct CacheUsageBarView: View {
    let ratio: Double
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.075))

                if clampedRatio > 0 {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, proxy.size.width * clampedRatio))
                }
            }
        }
        .frame(height: 5)
        .frame(maxWidth: .infinity)
    }

    private var clampedRatio: Double {
        min(max(ratio, 0), 1)
    }
}

struct CleanRestartProgressView: View {
    let state: CleanRestartState

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: iconName)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(tint)
                    .frame(width: 12)

                Text(state.message)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer()
            }

            ProgressView(value: state.progress)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .tint(tint)
        }
        .padding(8)
        .background {
            RoundedRectangle(cornerRadius: 7)
                .fill(tint.opacity(0.08))
        }
    }

    private var iconName: String {
        switch state.phase {
        case .stopping:
            return "stop.fill"
        case .cleaning:
            return "sparkles"
        case .starting:
            return "play.fill"
        case .checking:
            return "wifi"
        case .done:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch state.phase {
        case .failed:
            return .red
        case .done:
            return .green
        case .stopping, .cleaning, .starting, .checking:
            return .orange
        }
    }
}

struct ProjectAvatarView: View {
    let project: LocalProject
    let tint: Color
    var size: CGFloat = 24
    @EnvironmentObject private var iconCache: ProjectIconCache

    var body: some View {
        ZStack {
            Circle()
                .fill(backgroundFill)

            if let favicon = iconCache.favicon(for: project) {
                Image(nsImage: favicon)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size - 4, height: size - 4)
                    .compositingGroup()
                    .clipShape(Circle())
            } else {
                Image(systemName: project.kind.symbolName)
                    .font(.system(size: size * 0.58, weight: .bold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
            }
        }
        .frame(width: size, height: size)
    }

    private var backgroundFill: Color {
        if iconCache.hasFavicon(for: project) {
            return Color.primary.opacity(0.08)
        }

        return tint.opacity(0.13)
    }
}

struct ProjectKindChip: View {
    let kind: ProjectKind

    var body: some View {
        HStack(spacing: 4) {
            if let logoName = kind.logoResourceName {
                FrameworkLogoView(resourceName: logoName, height: 10)
            } else {
                Image(systemName: "shippingbox")
                    .font(.system(size: 9, weight: .semibold))

                Text(kind.shortName)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.primary)
        .metadataChipStyle(fill: Color.primary.opacity(0.055))
    }
}

struct FrameworkLogoView: View {
    let resourceName: String
    let height: CGFloat

    var body: some View {
        if let image = ProjectIconCache.shared.frameworkLogo(named: resourceName) {
            let aspectRatio = max(image.size.width / max(image.size.height, 1), 1)

            Image(nsImage: image)
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(width: ceil(height * aspectRatio), height: height)
                .foregroundStyle(.primary)
        }
    }
}

@MainActor
final class ProjectIconCache: ObservableObject {
    static let shared = ProjectIconCache()

    @Published private(set) var faviconRevision = 0

    private var faviconCache: [String: NSImage] = [:]
    private var localPaths = Set<String>()
    private var frameworkLogoCache: [String: NSImage] = [:]
    private let faviconLoader: ProjectFaviconLoader
    private let faviconStore: ProjectFaviconStore
    private let index = ProjectIconIndex()
    private var siteFavicons: [String: NSImage] = [:]
    private var siteURLs: [String: URL] = [:]
    private var siteFailures: [String: Int] = [:]
    private var externalIcons = false
    private var siteRefreshDates: [String: Date] = [:]
    private var siteRefreshTasks: [String: Task<Void, Never>] = [:]

    init(faviconLoader: ProjectFaviconLoader = ProjectFaviconLoader(), storageDirectoryURL: URL? = nil) {
        self.faviconLoader = faviconLoader
        self.faviconStore = ProjectFaviconStore(directoryURL: storageDirectoryURL)
    }

    func favicon(for project: LocalProject) -> NSImage? {
        if localPaths.contains(project.path) { return faviconCache[project.path] }
        return siteFavicons[project.path] ?? faviconCache[project.path]
    }

    func refreshFavicons(for projects: [LocalProject], pruneMissing: Bool = true) async {
        let changes = await index.changes(for: projects, store: faviconStore, prune: pruneMissing)
        if pruneMissing {
            let keys = Set(projects.map(\.path))
            faviconCache = faviconCache.filter { keys.contains($0.key) }
            siteFavicons = siteFavicons.filter { keys.contains($0.key) }
            localPaths.formIntersection(keys)
        }
        var changed = false
        for (key, icon) in changes {
            let image = icon.bytes.flatMap(NSImage.init(data:))
            if icon.local, image != nil { localPaths.insert(key) } else { localPaths.remove(key) }
            if image != nil || faviconCache[key] != nil { changed = true }
            faviconCache[key] = image
        }
        if changed { faviconRevision &+= 1 }
    }

    @discardableResult
    func refreshSiteFavicons(for projects: [LocalProject], at now: Date = Date(), allowExternal: Bool = false) -> [Task<Void, Never>] {
        if allowExternal != externalIcons {
            for task in siteRefreshTasks.values { task.cancel() }
            siteRefreshTasks.removeAll()
            siteFailures.removeAll()
            siteRefreshDates.removeAll()
            externalIcons = allowExternal
        }
        var activeURLs: [String: URL] = [:]
        for project in projects where activeURLs[project.path] == nil && !localPaths.contains(project.path) {
            activeURLs[project.path] = project.localURL
        }
        for (path, task) in siteRefreshTasks where siteURLs[path] != activeURLs[path] {
            task.cancel()
            siteRefreshTasks.removeValue(forKey: path)
        }
        siteRefreshDates = siteRefreshDates.filter { siteURLs[$0.key] == activeURLs[$0.key] && activeURLs[$0.key] != nil }
        siteFailures = siteFailures.filter { siteRefreshDates[$0.key] != nil }
        siteURLs = activeURLs

        let queue = projects.sorted {
            (siteRefreshDates[$0.path] ?? .distantPast) < (siteRefreshDates[$1.path] ?? .distantPast)
        }
        for project in queue {
            if siteRefreshTasks.count >= 4 { break }
            let key = project.path
            let cooldown = 60.0 * Double(1 << max(0, (siteFailures[key] ?? 0) - 1))
            guard let siteURL = activeURLs[key], project.localURL == siteURL, siteRefreshTasks[key] == nil,
                  siteRefreshDates[key].map({ now.timeIntervalSince($0) >= cooldown }) ?? true else { continue }
            siteRefreshDates[key] = now
            siteRefreshTasks[key] = Task { [weak self, faviconLoader] in
                let image = await faviconLoader.load(for: project, allowExternal: allowExternal)
                guard let self, !Task.isCancelled, self.siteURLs[key] == siteURL else { return }
                self.siteRefreshTasks.removeValue(forKey: key)
                // Keep the last usable icon when a dev server is temporarily unavailable.
                guard let image else {
                    self.siteFailures[key] = min(5, (self.siteFailures[key] ?? 0) + 1)
                    return
                }
                self.siteFailures.removeValue(forKey: key)
                if self.siteFavicons[key]?.tiffRepresentation != image.tiffRepresentation {
                    self.siteFavicons[key] = image
                    self.faviconStore.save(image, for: key)
                    self.faviconRevision &+= 1
                }
            }
        }
        return Array(siteRefreshTasks.values)
    }

    func hasFavicon(for project: LocalProject) -> Bool {
        favicon(for: project) != nil
    }

    func frameworkLogo(named name: String) -> NSImage? {
        if let cached = frameworkLogoCache[name] {
            return cached
        }

        let resourceURL = Bundle.main.url(forResource: name, withExtension: "svg")
            ?? Bundle.module.url(forResource: name, withExtension: "svg")

        guard let resourceURL, let image = NSImage(contentsOf: resourceURL) else {
            return nil
        }

        image.isTemplate = true
        frameworkLogoCache[name] = image
        return image
    }

}

private extension ProjectKind {
    var logoResourceName: String? {
        switch self {
        case .astro:
            return "astro-white"
        case .nextjs:
            return "nextjs-white"
        case .hono, .vite, .remix, .sveltekit, .nuxt, .expo, .supabase, .prisma, .storybook, .unknown:
            return nil
        }
    }
}

struct ExternalPortRowView: View {
    let port: DiscoveredPort
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let onIgnore: () -> Void
    let onKill: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: port.isManaged ? "checkmark.circle.fill" : "network")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(port.isManaged ? .green : .orange)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(port.displayOwner)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)

                    Text("|")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)

                    Text(verbatim: String(port.port))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                }

                Text(port.detailText)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            IconActionButton(systemName: "safari", help: "Open", action: onOpen)
            IconActionButton(systemName: "link", help: "Copy URL", action: onCopy)
            IconActionButton(systemName: port.pinnedName == nil ? "pin" : "pin.fill", help: "Pin Port", action: onPin)
            IconActionButton(systemName: "eye.slash", help: "Ignore Port", action: onIgnore)
            IconActionButton(
                systemName: "xmark",
                help: killHelp,
                tint: port.safety == .protected ? .orange : .red,
                action: onKill
            )
        }
        .padding(.vertical, 5)
    }

    private var killHelp: String {
        if port.isManaged { return "Stop Project" }
        return port.safety.displayName
    }
}

struct ExternalPortGroupView: View {
    let group: DiscoveredPortGroup
    let isExpanded: Bool
    let onToggle: () -> Void
    let onOpen: (DiscoveredPort) -> Void
    let onCopy: (DiscoveredPort) -> Void
    let onPin: (DiscoveredPort) -> Void
    let onIgnore: (DiscoveredPort) -> Void
    let onKill: (DiscoveredPort) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Button(action: onToggle) {
                    Image(systemName: group.secondaryPorts.isEmpty ? "circle.fill" : (isExpanded ? "chevron.down.circle.fill" : "chevron.right.circle.fill"))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(group.primaryPort.isManaged ? .green : .orange)
                        .frame(width: 20)
                }
                .buttonStyle(.plain)
                .disabled(group.secondaryPorts.isEmpty)
                .help(group.secondaryPorts.isEmpty ? "Single Port" : "Toggle Group")

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Text(group.title)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)

                        Text("|")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)

                        Text(verbatim: String(group.primaryPort.port))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))

                        Text("External")
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background {
                                Capsule().fill(Color.orange.opacity(0.10))
                            }

                        if !group.secondaryPorts.isEmpty {
                            Text("+\(group.secondaryPorts.count)")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background {
                                    Capsule().fill(Color.primary.opacity(0.06))
                                }
                        }
                    }

                    Text(group.detailText)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                IconActionButton(systemName: "safari", help: "Open Primary Port") {
                    onOpen(group.primaryPort)
                }
                IconActionButton(systemName: "link", help: "Copy Primary URL") {
                    onCopy(group.primaryPort)
                }
                IconActionButton(systemName: group.primaryPort.pinnedName == nil ? "pin" : "pin.fill", help: "Pin Primary Port") {
                    onPin(group.primaryPort)
                }
                IconActionButton(systemName: "eye.slash", help: "Ignore Primary Port") {
                    onIgnore(group.primaryPort)
                }
                IconActionButton(
                    systemName: "xmark",
                    help: group.primaryPort.safety.displayName,
                    tint: group.primaryPort.safety == .protected ? .orange : .red
                ) {
                    onKill(group.primaryPort)
                }
            }
            .padding(.vertical, 6)

            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(group.secondaryPorts) { port in
                        Divider().opacity(0.25)

                        ExternalPortRowView(
                            port: port
                        ) {
                            onOpen(port)
                        } onCopy: {
                            onCopy(port)
                        } onPin: {
                            onPin(port)
                        } onIgnore: {
                            onIgnore(port)
                        } onKill: {
                            onKill(port)
                        }
                        .padding(.leading, 24)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

struct LogPreviewCardView: View {
    let project: LocalProject
    let logs: [String]
    let onClose: () -> Void
    let onClear: (Bool) -> Void
    let onCopy: () -> Void
    @State private var searchText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(project.name, systemImage: "doc.text")
                    .font(.system(size: 12, weight: .bold))

                Spacer()

                Button(action: onCopy) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy logs with common secrets masked. Review before sharing.")

                Menu {
                    Button("Clear Current Log", role: .destructive) { onClear(false) }
                    Button("Clear Current and Archived Logs", role: .destructive) { onClear(true) }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Clear logs")

                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close Logs")
            }

            TextField("Search logs", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10, weight: .medium))

            if filteredLogs.isEmpty {
                Text("No logs yet.")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(filteredLogs.suffix(12).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .localCardBackground()
    }

    private var filteredLogs: [String] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return logs }
        return logs.filter { $0.localizedCaseInsensitiveContains(query) }
    }
}

struct WorkspaceGroupCardView: View {
    let group: WorkspaceGroup
    let projects: [LocalProject]
    let onStart: () -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(group.name, systemImage: "square.stack.3d.up.fill")
                    .font(.system(size: 12, weight: .bold))

                Spacer()

                MetadataChip(icon: "shippingbox", text: "\(group.projectIDs.count)")
            }

            Text(projects.map(\.displayName).joined(separator: " · "))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            HStack(spacing: 7) {
                IconActionButton(systemName: "play.fill", help: "Start Group", tint: .green, action: onStart)
                IconActionButton(systemName: "stop.fill", help: "Stop Group", tint: .red, action: onStop)
            }
        }
        .padding(12)
        .localCardBackground()
    }
}

struct WorkspaceGroupSettingsView: View {
    let group: WorkspaceGroup
    let projects: [LocalProject]
    let name: Binding<String>
    let membership: (LocalProject) -> Binding<Bool>
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Group name", text: name)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, weight: .semibold))

                IconActionButton(systemName: "trash", help: "Remove Group", tint: .red, action: onRemove)
            }

            ForEach(projects) { project in
                Toggle(project.displayName, isOn: membership(project))
                    .font(.system(size: 11, weight: .medium))
                    .toggleStyle(.checkbox)
            }
        }
        .padding(.vertical, 5)
    }
}
