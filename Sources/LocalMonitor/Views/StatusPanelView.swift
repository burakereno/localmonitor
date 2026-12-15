import AppKit
import SwiftUI

private enum PanelMode: Hashable {
    case dashboard
    case projects
    case settings
}

struct StatusPanelView: View {
    @ObservedObject var model: LocalMonitorModel
    let onAddProject: () -> Void
    @ObservedObject private var launchAtLogin = LaunchAtLoginPreference.shared
    @ObservedObject private var updater = UpdateChecker.shared

    @AppStorage(MenuBarDisplayMode.storageKey) private var menuBarDisplayModeRaw = MenuBarDisplayMode.count.rawValue
    @AppStorage(AppPreference.stopProjectsOnQuitKey) private var stopProjectsOnQuit = AppPreference.stopProjectsOnQuitDefault
    @AppStorage(AppPreference.openBrowserAfterStartKey) private var openBrowserAfterStart = true
    @AppStorage(AppPreference.scanExternalPortsKey) private var scanExternalPorts = true
    @AppStorage(AppPreference.showExternalInMenuBarKey) private var showExternalInMenuBar = true
    @AppStorage(AppPreference.defaultPortKey) private var defaultPort = 3000
    @AppStorage(AppPreference.refreshIntervalKey) private var refreshInterval = 15.0
    @AppStorage(AppPreference.showDockIconKey) private var showDockIcon = false
    @AppStorage(AppPreference.showDockValuesKey) private var showDockValues = false
    @AppStorage(AppPreference.externalIconsKey) private var externalIcons = false
    @AppStorage(AppPreference.notificationsKey) private var notifications = true
    @AppStorage(AppPreference.projectCPUAlertsKey) private var projectCPUAlerts = false
    @AppStorage(AppPreference.projectMemoryAlertsKey) private var projectMemoryAlerts = false
    @AppStorage(AppPreference.healthChecksKey) private var healthChecks = false

    @State private var activePanel = PanelMode.dashboard
    @State private var expandedPortGroupIDs: Set<String> = []
    @State private var showSystemPorts = false
    @State private var showFooterUpToDate = false
    @State private var refreshingManually = false

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider().opacity(0.5)

            ZStack {
                switch activePanel {
                case .dashboard:
                    dashboard
                        .transition(.asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        ))
                case .projects:
                    ScrollView {
                        projectsContent
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                            .padding(.bottom, 12)
                    }
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                case .settings:
                    ScrollView {
                        settingsContent
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                            .padding(.bottom, 12)
                    }
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing).combined(with: .opacity),
                        removal: .move(edge: .trailing).combined(with: .opacity)
                    ))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(.snappy(duration: 0.24), value: activePanel)

            Divider().opacity(0.5)

            footer
        }
        .environmentObject(model.iconCache)
        .frame(width: 420, height: 840)
        .preferredColorScheme(.dark)
        .onAppear {
            launchAtLogin.refresh()
        }
        .onChange(of: menuBarDisplayModeRaw) { _, _ in
            model.updateMenuBarTitle()
        }
        .onChange(of: showExternalInMenuBar) { _, _ in
            model.updateMenuBarTitle()
        }
        .onChange(of: scanExternalPorts) { _, _ in
            Task { await model.refresh() }
        }
        .onChange(of: notifications) { _, enabled in
            if enabled {
                NotificationService.shared.prepare()
            }
        }
        .onChange(of: externalIcons) { _, _ in
            model.iconCache.refreshSiteFavicons(for: [])
            Task { await model.refresh() }
        }
        .onChange(of: healthChecks) { _, enabled in
            Task { await model.updateHealthChecks(enabled: enabled) }
        }
        .onChange(of: showDockIcon) { _, _ in
            notifyDockSettingsChanged()
        }
        .onChange(of: showDockValues) { _, _ in
            notifyDockSettingsChanged()
        }
    }

    private var dashboard: some View {
        let ordered = model.quickLaunchProjects
        let online = ordered.filter { model.isProjectOnlineForGrouping($0) }
        let onlineIDs = Set(online.map(\.id))
        let offline = ordered.filter { !onlineIDs.contains($0.id) }
        let states = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, model.runtimeState(for: $0)) })
        return VStack(spacing: 0) {
            SummaryCardView(
                projects: ordered,
                onlineProjectIDs: onlineIDs,
                runtimeStates: states,
                operationStates: model.cleanRestartStates,
                error: model.lastError
            ) { project in
                await model.startProject(project)
            } onStop: { project in
                model.stopProject(project)
            } onRestart: { project in
                await model.restartProject(project)
            } onOpen: { project in
                model.openObservedPort(project)
            } onLogs: { project in
                model.selectedLogProjectID = project.id
            } onSetPinned: { project, pinned in
                model.setQuickLaunchPinned(project, pinned: pinned)
            } onMoveProject: { sourceProjectID, targetProjectID in
                model.moveQuickLaunchProject(sourceProjectID, before: targetProjectID)
            } onShowProjects: {
                withAnimation(.snappy(duration: 0.2)) {
                    activePanel = .projects
                }
            }
            .equatable()
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 12)

            ScrollView {
                content(online: online, offline: offline)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
        }
    }

    private func content(online: [LocalProject], offline: [LocalProject]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.projects.isEmpty {
                EmptyStatusView(
                    title: "No Projects Yet",
                    message: "Add a local project folder and Local Monitor will detect Next.js, Hono, package manager, command, and port.",
                    buttonTitle: "Add Project"
                ) {
                    onAddProject()
                }
            } else {
                projectList(onlineProjects: online, offlineProjects: offline)
            }

            if !model.groups.isEmpty {
                groupsSection
            }

            if let selected = selectedLogProject {
                ProjectReliabilityDetailView(model: model, project: selected)
                LogPreviewCardView(
                    project: selected,
                    logs: model.logs(for: selected)
                ) {
                    model.selectedLogProjectID = nil
                } onClear: { includingArchive in
                    model.clearLogs(for: selected, includingArchive: includingArchive)
                } onCopy: {
                    model.copyLogs(for: selected)
                }
            }

            if scanExternalPorts {
                externalPortsSection
                systemPortsSection
            }
        }
    }

    private func projectList(onlineProjects: [LocalProject], offlineProjects: [LocalProject]) -> some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            sectionHeader(title: "PROJECTS", trailing: "\(model.projects.count)")

            if !onlineProjects.isEmpty {
                projectGroupHeader(title: "ONLINE", count: onlineProjects.count, tint: .green)
                projectCards(for: onlineProjects)
            }

            if !offlineProjects.isEmpty {
                projectGroupHeader(title: "OFFLINE", count: offlineProjects.count, tint: .secondary)
                    .padding(.top, onlineProjects.isEmpty ? 0 : 4)
                projectCards(for: offlineProjects)
            }
        }
        .animation(.snappy(duration: 0.24), value: onlineProjects.map(\.id))
        .animation(.snappy(duration: 0.24), value: offlineProjects.map(\.id))
    }

    @ViewBuilder
    private func projectCards(for projects: [LocalProject]) -> some View {
        ForEach(projects) { project in
            ProjectCardRow(model: model, project: project)
                .transition(.opacity.combined(with: .scale(scale: 0.985)))
        }
    }

    private var groupsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(title: "WORKSPACES", trailing: "\(model.groups.count)")

            ForEach(model.groups) { group in
                WorkspaceGroupCardView(
                    group: group,
                    projects: model.projects.filter { group.projectIDs.contains($0.id) }
                ) {
                    Task { await model.startGroup(group) }
                } onStop: {
                    model.stopGroup(group)
                }
            }
        }
    }

    private var externalPortsSection: some View {
        let ports = model.primaryVisiblePorts
        let groups = LocalMonitorModel.groupPorts(ports)
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader(
                title: "DISCOVERED PORTS",
                trailing: groups.count == ports.count
                    ? "\(ports.count)"
                    : "\(groups.count)/\(ports.count)"
            )

            if groups.isEmpty {
                Text("No listening local ports found.")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .localCardBackground()
            } else {
                VStack(spacing: 0) {
                    ForEach(groups) { group in
                        ExternalPortGroupView(
                            group: group,
                            isExpanded: expandedPortGroupIDs.contains(group.id)
                        ) {
                            togglePortGroup(group.id)
                        } onOpen: { port in
                            model.openPortInBrowser(port)
                        } onCopy: { port in
                            model.copyURL(port)
                        } onPin: { port in
                            if port.pinnedName == nil {
                                model.pinPort(port)
                            } else {
                                model.unpinPort(port)
                            }
                        } onIgnore: { port in
                            model.ignorePort(port)
                        } onKill: { port in
                            Task { await model.requestKillPort(port) }
                        }

                        if group.id != groups.last?.id {
                            Divider().opacity(0.35)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .localCardBackground()
            }
        }
    }

    @ViewBuilder
    private var systemPortsSection: some View {
        let ports = model.systemVisiblePorts
        let groups = LocalMonitorModel.groupPorts(ports)
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                collapsibleSectionHeader(
                    title: "SYSTEM / EMULATOR PORTS",
                    trailing: "\(groups.count)/\(ports.count)",
                    isExpanded: showSystemPorts
                ) {
                    withAnimation(.snappy(duration: 0.18)) {
                        showSystemPorts.toggle()
                    }
                }

                if showSystemPorts {
                    VStack(spacing: 0) {
                        ForEach(groups) { group in
                            ExternalPortGroupView(
                                group: group,
                                isExpanded: expandedPortGroupIDs.contains(group.id)
                            ) {
                                togglePortGroup(group.id)
                            } onOpen: { port in
                                model.openPortInBrowser(port)
                            } onCopy: { port in
                                model.copyURL(port)
                            } onPin: { port in
                                if port.pinnedName == nil {
                                    model.pinPort(port)
                                } else {
                                    model.unpinPort(port)
                                }
                            } onIgnore: { port in
                                model.ignorePort(port)
                            } onKill: { port in
                                Task { await model.requestKillPort(port) }
                            }

                            if group.id != groups.last?.id {
                                Divider().opacity(0.35)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .localCardBackground()
                    .transition(.opacity.combined(with: .move(edge: .top)))
                } else {
                    Text("Hidden from main ports: emulator, simulator, system sharing, and protected helper processes.")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .localCardBackground()
                }
            }
        }
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionView(title: "STARTUP") {
                SettingsToggleRowView(
                    icon: "power",
                    title: "Open at Login",
                    subtitle: "Open Local Monitor when you log in",
                    isOn: $launchAtLogin.isEnabled
                )

                Divider().opacity(0.35).padding(.vertical, 5)

                SettingsToggleRowView(
                    icon: "stop.circle",
                    title: "Stop on Quit",
                    subtitle: "Stop all Local Monitor-managed projects when quitting",
                    isOn: $stopProjectsOnQuit
                )
            }

            SettingsSectionView(title: "NOTIFICATIONS") {
                SettingsToggleRowView(
                    icon: "bell",
                    title: "Notifications",
                    subtitle: "Allow Local Monitor notifications",
                    isOn: $notifications
                )

                Divider().opacity(0.35).padding(.vertical, 5)

                SettingsToggleRowView(
                    icon: "cpu",
                    title: "Project CPU Alerts",
                    subtitle: "Notify when a project stays above its CPU limit",
                    isOn: $projectCPUAlerts,
                    disabled: !notifications
                )

                Divider().opacity(0.35).padding(.vertical, 5)

                SettingsToggleRowView(
                    icon: "memorychip",
                    title: "Project RAM Alerts",
                    subtitle: "Notify about high or growing project memory",
                    isOn: $projectMemoryAlerts,
                    disabled: !notifications
                )
            }

            SettingsSectionView(title: "DISCOVERY") {
                SettingsToggleRowView(
                    icon: "network",
                    title: "External Ports",
                    subtitle: "List ports opened by other programs",
                    isOn: $scanExternalPorts
                )

                Divider().opacity(0.35).padding(.vertical, 5)

                SettingsToggleRowView(
                    icon: "menubar.arrow.up.rectangle",
                    title: "Menu Count",
                    subtitle: "Include external port count in tooltip",
                    isOn: $showExternalInMenuBar,
                    disabled: !scanExternalPorts
                )

                Divider().opacity(0.35).padding(.vertical, 5)

                Stepper(value: $refreshInterval, in: 10...60, step: 5) {
                    settingsValueRow(
                        icon: "arrow.clockwise",
                        title: "Refresh",
                        subtitle: "Port scan interval",
                        value: "\(Int(refreshInterval))s"
                    )
                }
                .controlSize(.small)

                if !model.ignoredPorts.isEmpty {
                    Divider().opacity(0.35).padding(.vertical, 5)

                    ForEach(Array(model.ignoredPorts).sorted(), id: \.self) { port in
                        HStack {
                            Label(String(port), systemImage: "eye.slash")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)

                            Spacer()

                            Button("Show") {
                                model.showIgnoredPort(port)
                            }
                            .font(.system(size: 10, weight: .semibold))
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }

            SettingsSectionView(title: "DEFAULTS") {
                Stepper(value: $defaultPort, in: 1_024...65_535, step: 1) {
                    settingsValueRow(
                        icon: "number",
                        title: "Default Port",
                        subtitle: "First choice for new projects",
                        value: "\(defaultPort)"
                    )
                }
                .controlSize(.small)

                Divider().opacity(0.35).padding(.vertical, 5)

                SettingsToggleRowView(
                    icon: "safari",
                    title: "Open Browser",
                    subtitle: "Open localhost after a project starts",
                    isOn: $openBrowserAfterStart
                )

                Divider().opacity(0.35).padding(.vertical, 5)

                SettingsToggleRowView(
                    icon: "heart.text.square",
                    title: "Health Checks",
                    subtitle: "Check HTTP responses; off uses listening ports",
                    isOn: $healthChecks
                )

                Divider().opacity(0.35).padding(.vertical, 5)

                SettingsToggleRowView(
                    icon: "network",
                    title: "External Site Icons",
                    subtitle: "Allow icons from other sites when no local icon works",
                    isOn: $externalIcons
                )
            }

            SettingsSectionView(title: "MENU BAR") {
                SettingsMenuBarDisplayRowView(selection: $menuBarDisplayModeRaw)
            }

            SettingsSectionView(title: "DOCK") {
                SettingsToggleRowView(
                    icon: "dock.rectangle",
                    title: "Dock Icon",
                    subtitle: "Show Local Monitor in the Dock",
                    isOn: $showDockIcon
                )

                Divider().opacity(0.35).padding(.vertical, 5)

                SettingsToggleRowView(
                    icon: "number.square",
                    title: "Values",
                    subtitle: "Show running count on the Dock icon",
                    isOn: $showDockValues,
                    disabled: !showDockIcon
                )
            }

            AboutCardView()
        }
    }

    private var projectsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader(title: "PROJECTS", trailing: "\(model.projects.count)")

                Button {
                    onAddProject()
                } label: {
                    Label("Add Project Folder", systemImage: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.primary.opacity(0.07))
                        }
                }
                .buttonStyle(.plain)

                if model.projects.isEmpty {
                    Text("No saved projects yet.")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .localCardBackground()
                } else {
                    ForEach(sortedProjects) { project in
                        ProjectSettingsEditorView(
                            project: project,
                            port: binding(
                                get: { project.port },
                                set: { model.updatePort(for: project, port: $0) }
                            ),
                            autoRestart: binding(
                                get: { project.autoRestart },
                                set: { model.updateAutoRestart(for: project, enabled: $0) }
                            ),
                            openAfterStart: binding(
                                get: { project.openAfterStart },
                                set: { model.updateOpenAfterStart(for: project, enabled: $0) }
                            ),
                            launchSettings: ProjectLaunchSettingsView(project: project) { command, hostname, path in
                                model.saveLaunchSettings(for: project, command: command, hostname: hostname, healthPath: path)
                            },
                            reliabilitySettings: ProjectReliabilitySettingsView(
                                project: project, projects: model.projects,
                                onSave: { model.updateReliability(for: project, settings: $0) },
                                packageManager: binding(
                                    get: { project.packageManager },
                                    set: { model.updatePackageManager(for: project, packageManager: $0) }
                                )
                            )
                        ) {
                            model.revealProject(project)
                        } onRemove: {
                            model.removeProject(project)
                        } onWorkspaceApps: {
                            model.showWorkspaceApps(for: project)
                        }
                        .padding(12)
                        .localCardBackground()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHeader(title: "WORKSPACES", trailing: "\(model.groups.count)")

                Button {
                    model.addWorkspaceGroup()
                } label: {
                    Label("Add Workspace Group", systemImage: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.primary.opacity(0.07))
                        }
                }
                .buttonStyle(.plain)

                if model.groups.isEmpty {
                    Text("No workspace groups yet.")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .localCardBackground()
                } else {
                    ForEach(model.groups) { group in
                        WorkspaceGroupSettingsView(
                            group: group,
                            projects: model.projects,
                            name: binding(
                                get: { group.name },
                                set: { model.updateWorkspaceGroupName(group, name: $0) }
                            ),
                            membership: { project in
                                binding(
                                    get: { group.projectIDs.contains(project.id) },
                                    set: { model.toggleProject(project, in: group, enabled: $0) }
                                )
                            }
                        ) {
                            model.removeWorkspaceGroup(group)
                        }
                        .padding(12)
                        .localCardBackground()
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack {
            HStack(spacing: 7) {
                Image(systemName: "server.rack")
                    .font(.system(size: 13, weight: .bold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.primary)

                Text("Local Monitor")
                    .font(.system(size: 14, weight: .bold))
            }

            Spacer()

            headerModeButton(
                mode: .projects,
                systemName: activePanel == .projects ? "folder.fill" : "folder",
                help: "Projects"
            )

            headerModeButton(
                mode: .settings,
                systemName: activePanel == .settings ? "gearshape.fill" : "gearshape",
                help: "Settings"
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func headerModeButton(mode: PanelMode, systemName: String, help: String) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.24)) {
                activePanel = activePanel == mode ? .dashboard : mode
            }
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 14))
                .foregroundStyle(activePanel == mode ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(activePanel == mode ? Color.primary.opacity(0.08) : Color.clear)
                }
        }
        .buttonStyle(.plain)
        .help(activePanel == mode ? "Close \(help)" : help)
        .accessibilityLabel(activePanel == mode ? "Close \(help)" : help)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                guard !refreshingManually else { return }
                refreshingManually = true
                Task {
                    defer { refreshingManually = false }
                    await model.refresh()
                }
            } label: {
                HStack(spacing: 6) {
                    if refreshingManually {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise.circle")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                    }

                    Text(refreshingManually ? "Refreshing" : "Refresh")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .disabled(refreshingManually)
            .help(refreshingManually ? "Refreshing" : "Refresh")

            Spacer()

            footerTrailingActions
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var footerTrailingActions: some View {
        HStack(spacing: 8) {
            Button {
                DashboardWindowController.shared.show(model: model)
            } label: {
                Image(systemName: "rectangle.grid.2x2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Open Dashboard")

            if updater.updateAvailable, let latestVersion = updater.latestVersion {
                UpdateButton(version: latestVersion)
            } else {
                footerVersionStatus
            }

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("Quit")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.primary.opacity(0.06))
                    }
            }
            .buttonStyle(.plain)
        }
    }

    private var footerVersionStatus: some View {
        HStack(spacing: 6) {
            Button {
                Task { await updater.checkForUpdates(force: true) }
            } label: {
                Image(systemName: updater.isChecking ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.clockwise.circle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(updater.isChecking ? .tertiary : .secondary)
                    .frame(width: 14, height: 14)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .disabled(updater.isChecking)
            .help(updater.isChecking ? "Checking for Updates" : "Check for Updates")
            .onHover { hovering in
                if hovering && !updater.isChecking { NSCursor.pointingHand.push() }
                else { NSCursor.pop() }
            }

            Text(footerUpdateText)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(footerUpdateColor)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .animation(.easeInOut(duration: 0.18), value: updater.isChecking)
        .animation(.easeInOut(duration: 0.18), value: updater.lastCheckCompletedAt)
        .onChange(of: updater.lastCheckCompletedAt) { _, _ in
            guard updater.isUpToDate else { return }
            Task {
                showFooterUpToDate = true
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                showFooterUpToDate = false
            }
        }
    }

    private var footerUpdateText: String {
        if updater.isChecking { return "Checking" }
        if updater.lastError != nil { return "Check failed" }
        if showFooterUpToDate { return "Up to date" }
        return "v\(appVersion)"
    }

    private var footerUpdateColor: Color {
        if updater.lastError != nil { return .red }
        if showFooterUpToDate { return .green }
        return .secondary
    }

    private var selectedLogProject: LocalProject? {
        guard let id = model.selectedLogProjectID else { return nil }
        return model.projects.first { $0.id == id }
    }

    private var sortedProjects: [LocalProject] {
        model.quickLaunchProjects
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    private func sectionHeader(title: String, trailing: String) -> some View {
        PanelSectionHeaderView(title: title, trailing: trailing)
    }

    private func collapsibleSectionHeader(
        title: String,
        trailing: String,
        isExpanded: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            PanelSectionHeaderView(
                title: title,
                trailing: trailing,
                chevronSystemName: isExpanded ? "chevron.down" : "chevron.right"
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(trailing)")
        .accessibilityHint(isExpanded ? "Collapse section" : "Expand section")
    }

    private func projectGroupHeader(title: String, count: Int, tint: Color) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)

            Text(title)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
                .tracking(0.45)

            Spacer()

            Text("\(count)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
    }

    private func settingsValueRow(icon: String, title: String, subtitle: String, value: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))

                Text(subtitle)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer()

            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }

    private func binding<Value>(
        get: @escaping @MainActor @Sendable () -> Value,
        set: @escaping @MainActor @Sendable (Value) -> Void
    ) -> Binding<Value> {
        Binding(get: get, set: set)
    }

    private func notifyDockSettingsChanged() {
        NotificationCenter.default.post(name: .localMonitorDockSettingsChanged, object: nil)
    }

    private func togglePortGroup(_ id: String) {
        if expandedPortGroupIDs.contains(id) {
            expandedPortGroupIDs.remove(id)
        } else {
            expandedPortGroupIDs.insert(id)
        }
    }
}

private struct PanelSectionHeaderView: View {
    let title: String
    let trailing: String
    var chevronSystemName: String? = nil

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
                .tracking(0.4)

            Spacer()

            Text(trailing)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.tertiary)

            if let chevronSystemName {
                Image(systemName: chevronSystemName)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
    }
}

struct QuickLaunchRowPlan {
    let priorityProjectRows: [[LocalProject]]
    let regularProjectRows: [[LocalProject]]
    let hiddenProjectCount: Int

    static func make(
        projects: [LocalProject],
        onlineProjectIDs: Set<UUID>,
        projectsPerRow: Int,
        maximumVisibleItems: Int
    ) -> QuickLaunchRowPlan {
        guard projectsPerRow > 0, maximumVisibleItems > 0 else {
            return QuickLaunchRowPlan(
                priorityProjectRows: [],
                regularProjectRows: [],
                hiddenProjectCount: projects.count
            )
        }

        let pinnedProjects = projects.filter(\.isQuickLaunchPinned)
        let runningUnpinnedProjects = projects.filter {
            !$0.isQuickLaunchPinned && onlineProjectIDs.contains($0.id)
        }
        let regularProjects = projects.filter {
            !$0.isQuickLaunchPinned && !onlineProjectIDs.contains($0.id)
        }
        let priorityProjects = pinnedProjects + runningUnpinnedProjects
        let visibleProjectLimit = projects.count > maximumVisibleItems
            ? maximumVisibleItems - 1
            : maximumVisibleItems
        let visiblePriorityProjects = Array(priorityProjects.prefix(visibleProjectLimit))
        let remainingCapacity = max(visibleProjectLimit - visiblePriorityProjects.count, 0)
        let visibleRegularProjects = Array(regularProjects.prefix(remainingCapacity))
        let hiddenProjectCount = projects.count
            - visiblePriorityProjects.count
            - visibleRegularProjects.count

        return QuickLaunchRowPlan(
            priorityProjectRows: rows(for: visiblePriorityProjects, projectsPerRow: projectsPerRow),
            regularProjectRows: rows(for: visibleRegularProjects, projectsPerRow: projectsPerRow),
            hiddenProjectCount: hiddenProjectCount
        )
    }

    private static func rows(
        for projects: [LocalProject],
        projectsPerRow: Int
    ) -> [[LocalProject]] {
        var rows: [[LocalProject]] = []
        var startIndex = 0

        while startIndex < projects.count {
            let endIndex = min(startIndex + projectsPerRow, projects.count)
            rows.append(Array(projects[startIndex..<endIndex]))
            startIndex = endIndex
        }

        return rows
    }
}

private enum QuickLaunchItem: Identifiable {
    case project(LocalProject)
    case overflow(Int)

    var id: String {
        switch self {
        case .project(let project):
            return "project-\(project.id.uuidString)"
        case .overflow:
            return "overflow"
        }
    }
}

private struct QuickLaunchRow: Identifiable {
    let id: String
    let items: [QuickLaunchItem]
}

private struct FixedAnchorRowLayout: Layout {
    let anchorCount: Int
    let minimumSpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let maximumItemWidth = sizes.map(\.width).max() ?? 0
        let spacingWidth = minimumSpacing * CGFloat(max(anchorCount - 1, 0))
        let contentWidth = maximumItemWidth * CGFloat(anchorCount) + spacingWidth
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }

        return CGSize(
            width: max(proposedWidth ?? contentWidth, contentWidth),
            height: sizes.map(\.height).max() ?? 0
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let maximumItemWidth = sizes.map(\.width).max() ?? 0
        let anchorSpacing = anchorCount > 1
            ? max(
                maximumItemWidth + minimumSpacing,
                (bounds.width - maximumItemWidth) / CGFloat(anchorCount - 1)
            )
            : 0

        for (index, subview) in subviews.enumerated() {
            let size = sizes[index]
            subview.place(
                at: CGPoint(
                    x: bounds.minX + CGFloat(index) * anchorSpacing,
                    y: bounds.midY
                ),
                anchor: .leading,
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
        }
    }
}

private struct SummaryCardView: View, Equatable {
    let projects: [LocalProject]
    let onlineProjectIDs: Set<UUID>
    let runtimeStates: [UUID: ProjectRuntimeState]
    let operationStates: [UUID: CleanRestartState]
    let error: String?
    let onStart: (LocalProject) async -> Void
    let onStop: (LocalProject) -> Void
    let onRestart: (LocalProject) async -> Void
    let onOpen: (LocalProject) -> Void
    let onLogs: (LocalProject) -> Void
    let onSetPinned: (LocalProject, Bool) -> Void
    let onMoveProject: (UUID, UUID) -> Bool
    let onShowProjects: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.projects == rhs.projects && lhs.onlineProjectIDs == rhs.onlineProjectIDs
            && lhs.runtimeStates == rhs.runtimeStates && lhs.operationStates == rhs.operationStates
            && lhs.error == rhs.error
    }

    private let maximumVisibleItems = 20
    private let projectsPerRow = 10
    @State private var pendingStartProjectIDs: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 7) {
                    Image(systemName: "bolt.horizontal.circle")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.green)

                    Text("Quick Launch")
                        .font(.system(size: 12, weight: .bold))
                }

                Spacer()

                Text(error == nil ? statusText : "Needs Attention")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(error == nil ? .green : .orange)
            }

            projectIconStrip

            if let error {
                Text(error)
                    .help(error)
                    .textSelection(.enabled)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .localCardBackground()
    }

    private var projectIconStrip: some View {
        Group {
            if projects.isEmpty {
                Text("No projects yet")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 9) {
                    ForEach(projectRows) { row in
                        FixedAnchorRowLayout(anchorCount: projectsPerRow, minimumSpacing: 8) {
                            ForEach(row.items) { item in
                                switch item {
                                case .project(let project):
                                    QuickLaunchProjectButton(
                                        project: project,
                                        state: runtimeStates[project.id] ?? .stopped,
                                        operationState: operationStates[project.id],
                                        isOnline: isOnline(project),
                                        isPendingStart: pendingStartProjectIDs.contains(project.id),
                                        tint: avatarTint(for: project)
                                    ) {
                                        start(project)
                                    } onStop: {
                                        onStop(project)
                                    } onRestart: {
                                        Task { await onRestart(project) }
                                    } onOpen: {
                                        onOpen(project)
                                    } onLogs: {
                                        onLogs(project)
                                    } onSetPinned: { pinned in
                                        onSetPinned(project, pinned)
                                    } onMoveProject: { sourceProjectID in
                                        onMoveProject(sourceProjectID, project.id)
                                    }

                                case .overflow(let hiddenCount):
                                    Button(action: onShowProjects) {
                                        Text("+\(hiddenCount)")
                                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 28, height: 28)
                                            .background {
                                                Circle()
                                                    .fill(Color.primary.opacity(0.08))
                                            }
                                    }
                                    .buttonStyle(.plain)
                                    .help("\(hiddenCount) more projects")
                                    .accessibilityLabel("Show \(hiddenCount) more projects")
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var projectRows: [QuickLaunchRow] {
        let plan = QuickLaunchRowPlan.make(
            projects: projects,
            onlineProjectIDs: onlineProjectIDs,
            projectsPerRow: projectsPerRow,
            maximumVisibleItems: maximumVisibleItems
        )
        var rows = plan.priorityProjectRows.map(makeRow)
        var regularRows = plan.regularProjectRows.map(makeRow)

        if plan.hiddenProjectCount > 0 {
            let overflowItem = QuickLaunchItem.overflow(plan.hiddenProjectCount)
            if let lastRow = regularRows.last, lastRow.items.count < projectsPerRow {
                regularRows[regularRows.count - 1] = QuickLaunchRow(
                    id: lastRow.id,
                    items: lastRow.items + [overflowItem]
                )
            } else {
                regularRows.append(QuickLaunchRow(id: overflowItem.id, items: [overflowItem]))
            }
        }

        rows.append(contentsOf: regularRows)
        return rows
    }

    private func makeRow(_ projects: [LocalProject]) -> QuickLaunchRow {
        let items = projects.map(QuickLaunchItem.project)
        return QuickLaunchRow(id: items[0].id, items: items)
    }

    private var runningCount: Int {
        onlineProjectIDs.count
    }

    private var statusText: String {
        "\(runningCount) Running"
    }

    private func start(_ project: LocalProject) {
        guard pendingStartProjectIDs.insert(project.id).inserted else { return }

        Task { @MainActor in
            await onStart(project)
            pendingStartProjectIDs.remove(project.id)
        }
    }

    private func isOnline(_ project: LocalProject) -> Bool {
        onlineProjectIDs.contains(project.id)
    }

    private func avatarTint(for project: LocalProject) -> Color {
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
}

private struct QuickLaunchProjectButton: View {
    let project: LocalProject
    let state: ProjectRuntimeState
    let operationState: CleanRestartState?
    let isOnline: Bool
    let isPendingStart: Bool
    let tint: Color
    let onStart: () -> Void
    let onStop: () -> Void
    let onRestart: () -> Void
    let onOpen: () -> Void
    let onLogs: () -> Void
    let onSetPinned: (Bool) -> Void
    let onMoveProject: (UUID) -> Bool

    var body: some View {
        Button(action: performPrimaryAction) {
            ProjectAvatarView(project: project, tint: tint, size: 28)
                .opacity(avatarOpacity)
                .overlay {
                    Circle()
                        .strokeBorder(statusTint, lineWidth: statusLineWidth)
                }
                .overlay(alignment: .bottomTrailing) {
                    if isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.65)
                            .frame(width: 10, height: 10)
                            .background {
                                Circle()
                                    .fill(Color.black.opacity(0.82))
                            }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if project.isQuickLaunchPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 6.5, weight: .bold))
                            .foregroundStyle(.yellow)
                            .frame(width: 10, height: 10)
                            .background {
                                Circle()
                                    .fill(Color.black.opacity(0.82))
                            }
                            .offset(x: 2, y: -2)
                            .accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(primaryActionDisabled)
        .help(helpText)
        .accessibilityLabel("\(project.displayName), \(effectiveStatusText)")
        .accessibilityHint(primaryActionHint)
        .accessibilityAction(named: project.isQuickLaunchPinned ? "Unpin from Quick Launch" : "Pin to Quick Launch") {
            onSetPinned(!project.isQuickLaunchPinned)
        }
        .draggable(project.id.uuidString)
        .dropDestination(for: String.self) { projectIDs, _ in
            guard
                let rawProjectID = projectIDs.first,
                let sourceProjectID = UUID(uuidString: rawProjectID)
            else {
                return false
            }

            return onMoveProject(sourceProjectID)
        }
        .contextMenu {
            Button(action: onStart) {
                Label("Start", systemImage: "play.fill")
            }
            .disabled(!canStart || isBusy)

            Button(action: onStop) {
                Label("Stop", systemImage: "stop.fill")
            }
            .disabled(!canStop)

            Button(action: onRestart) {
                Label("Restart", systemImage: "arrow.clockwise")
            }
            .disabled(isBusy)

            Divider()

            Button(action: onOpen) {
                Label("Open Localhost", systemImage: "safari")
            }

            Button(action: onLogs) {
                Label("Show Logs", systemImage: "doc.text.magnifyingglass")
            }

            Divider()

            Button {
                onSetPinned(!project.isQuickLaunchPinned)
            } label: {
                Label(
                    project.isQuickLaunchPinned ? "Unpin from Quick Launch" : "Pin to Quick Launch",
                    systemImage: project.isQuickLaunchPinned ? "pin.slash" : "pin.fill"
                )
            }
        }
    }

    private var isBusy: Bool {
        isPendingStart || state.status == .starting || operationState?.isActive == true
    }

    private var canStart: Bool {
        switch state.status {
        case .stopped, .portBusy, .crashed:
            return true
        case .starting, .running, .warmingUp, .responseDelayed, .portMismatch, .noPort, .noResponse:
            return false
        }
    }

    private var canStop: Bool {
        switch state.status {
        case .stopped, .portBusy:
            return isPendingStart || operationState?.isActive == true
        case .starting, .running, .warmingUp, .responseDelayed, .portMismatch, .noPort, .noResponse, .crashed:
            return true
        }
    }

    private var opensOnPrimaryAction: Bool {
        switch state.status {
        case .running, .warmingUp, .responseDelayed, .portMismatch, .noPort, .noResponse:
            return true
        case .stopped, .starting, .portBusy, .crashed:
            return false
        }
    }

    private var primaryActionDisabled: Bool {
        isBusy || (!opensOnPrimaryAction && !canStart)
    }

    private var avatarOpacity: Double {
        if isBusy || isOnline { return 1 }

        switch state.status {
        case .portBusy, .noPort, .noResponse, .crashed:
            return 0.72
        case .stopped:
            return 0.42
        case .starting, .running, .warmingUp, .responseDelayed, .portMismatch:
            return 1
        }
    }

    private var statusTint: Color {
        if isBusy { return .orange }

        switch state.status {
        case .running:
            return .green
        case .starting, .warmingUp, .responseDelayed, .portBusy, .portMismatch, .noPort:
            return .orange
        case .noResponse, .crashed:
            return .red
        case .stopped:
            return .clear
        }
    }

    private var statusLineWidth: CGFloat {
        !isBusy && state.status == .stopped ? 0 : 1.5
    }

    private var effectiveStatusText: String {
        isPendingStart ? "Starting" : state.status.displayName
    }

    private var primaryActionHint: String {
        if isBusy { return "Please wait" }
        return opensOnPrimaryAction ? "Open localhost" : "Start project"
    }

    private var helpText: String {
        if isBusy {
            return "\(project.displayName) — \(effectiveStatusText)"
        }

        let action = opensOnPrimaryAction ? "Open" : "Start"
        return "\(project.displayName) — \(effectiveStatusText) · \(action)"
    }

    private func performPrimaryAction() {
        if opensOnPrimaryAction {
            onOpen()
        } else if canStart {
            onStart()
        }
    }
}

private struct AboutCardView: View {
    @ObservedObject private var updater = UpdateChecker.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("ABOUT")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)

                Spacer()

                updateCheckButton
            }

            HStack(spacing: 9) {
                Image(systemName: "server.rack")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Local Monitor")
                        .font(.system(size: 13, weight: .bold))

                    Text("Version \(updater.currentVersion)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    Text("Menu bar control for local web projects and ports")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if updater.updateAvailable, let latestVersion = updater.latestVersion {
                    UpdateButton(version: latestVersion)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            updateStatusText
        }
        .padding(12)
        .localCardBackground()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var updateCheckButton: some View {
        Button {
            Task { await updater.checkForUpdates(force: true) }
        } label: {
            HStack(spacing: 4) {
                if updater.isChecking {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9, weight: .semibold))
                }

                Text(updateCheckButtonTitle)
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(updateCheckButtonForeground)
            .frame(width: 86, height: 24)
            .background {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.primary.opacity(updater.isChecking ? 0.035 : 0.06))
            }
        }
        .buttonStyle(.plain)
        .disabled(updater.isChecking)
        .help(updater.isChecking ? "Checking for Updates" : "Check for Updates")
        .animation(.easeInOut(duration: 0.18), value: updater.isChecking)
        .animation(.easeInOut(duration: 0.18), value: updater.lastCheckCompletedAt)
    }

    private var updateCheckButtonTitle: String {
        if updater.isChecking { return "Checking" }
        if updater.lastError != nil { return "Failed" }
        if updater.isUpToDate && updater.lastCheckCompletedAt != nil { return "Up to date" }
        return "Check"
    }

    private var updateCheckButtonForeground: Color {
        if updater.isChecking { return Color(nsColor: .tertiaryLabelColor) }
        if updater.lastError != nil { return .red }
        if updater.isUpToDate && updater.lastCheckCompletedAt != nil { return .green }
        return .secondary
    }

    @ViewBuilder
    private var updateStatusText: some View {
        if updater.isChecking {
            Text("Checking for updates...")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        } else if updater.updateAvailable, let latestVersion = updater.latestVersion {
            Text("Version \(latestVersion) available")
                .font(.system(size: 10))
                .foregroundStyle(.orange)
        } else if updater.lastError != nil {
            Text("Update check failed")
                .font(.system(size: 10))
                .foregroundStyle(.red)
        } else if updater.isUpToDate && updater.lastCheckCompletedAt != nil {
            Text("Up to date")
                .font(.system(size: 10))
                .foregroundStyle(.green)
        }
    }
}

// A lazy row can outlive its ForEach closure while a server starts.
// Observe changes here and let the equatable card skip unrelated updates.
private struct ProjectCardRow: View {
    @ObservedObject var model: LocalMonitorModel
    let project: LocalProject

    var body: some View {
        let state = model.runtimeState(for: project)
        ProjectCardView(
            project: project,
            state: state,
            identity: model.projectIdentities[project.id],
            preflight: model.preflightResults[project.id],
            conflict: model.conflictOwner(for: project),
            cleanRestartState: model.cleanRestartStates[project.id],
            cacheState: model.cacheStates[project.id],
            sharesNetwork: model.portIndex.networkProjects.contains(project.id),
            resourceState: model.resourceStates[project.id],
            isInstalling: model.isInstallingDependencies(for: project),
            nodeInstallation: model.nodeInstallationStates[project.id],
            nodeInstallDisabled: !model.nodeInstallationTasks.isEmpty || model.checkingProjects.contains(project.id)
                || ![.stopped, .crashed, .portBusy].contains(state.status),
            browserHostnames: model.browserHostnames(for: project)
        ) {
            Task { await model.startProject(project) }
        } onStop: {
            model.stopProject(project)
        } onRestart: {
            Task { await model.restartProject(project) }
        } onCleanRestart: { includeOutput in
            Task { await model.cleanRestartProject(project, includingBuildOutput: includeOutput) }
        } onOpen: {
            model.openObservedPort(project)
        } onOpenHostname: { hostname in
            model.openBrowserHostname(project, hostname: hostname)
        } onCopyURL: {
            model.copyObservedURL(project)
        } onLogs: {
            model.selectedLogProjectID = project.id
        } onWorkspaceApps: {
            model.showWorkspaceApps(for: project)
        } onUseCompatibleNode: {
            Task { await model.useCompatibleNode(for: project) }
        } onInstallNode: {
            Task { await model.installNode(for: project) }
        } onCancelNodeInstallation: {
            model.cancelNodeInstallation(for: project)
        }
        .equatable()
    }
}
