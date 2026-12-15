import AppKit
import Combine
import Foundation

@MainActor
final class LocalMonitorModel: ObservableObject {
    @Published private(set) var projects: [LocalProject]
    @Published private(set) var groups: [WorkspaceGroup]
    @Published private(set) var runtimeStates: [UUID: ProjectRuntimeState] = [:]
    @Published private(set) var projectIdentities: [UUID: ProjectIdentity] = [:]
    @Published private(set) var projectBrowserHostnames: [UUID: [String]] = [:]
    @Published private(set) var healthStates: [UUID: HealthState] = [:]
    @Published var preflightResults: [UUID: PreflightResult] = [:]
    @Published var resourceStates: [UUID: ProjectResourceState] = [:]
    @Published var failureHistory: [UUID: [ProjectFailureRecord]] = [:]
    @Published var installationStates: [UUID: ProjectInstallationState] = [:]
    @Published var nodeInstallationStates: [UUID: ProjectNodeInstallationState] = [:]
    @Published var checkingProjects: Set<UUID> = []
    var dependencyLaunchTasks: [UUID: Task<Void, Never>] = [:]
    var dependencyLaunchMembers: [UUID: Set<UUID>] = [:]
    var projectLaunchRequests: [UUID: UUID] = [:]
    var preflightTasks: [UUID: Task<PreflightResult, Never>] = [:]
    var stopVerificationTasks: [UUID: Task<Void, Never>] = [:]
    var maintenanceRequests: [UUID: UUID] = [:]
    var bulkStartGeneration = UUID()
    var groupStartRequests: [UUID: UUID] = [:]
    var installationRoots: [UUID: URL] = [:]
    var requirementChecks: [UUID: UUID] = [:]
    var installationTasks: [UUID: Task<Void, Never>] = [:]
    var nodeInstallationTasks: [UUID: Task<Void, Never>] = [:]
    var nodeInstaller = ProjectNodeInstaller()
    var automaticRestartTasks: [UUID: Task<Void, Never>] = [:]
    var restartBudgets: [UUID: ProjectRestartBudget] = [:]
    var dependencyInstallation = ProjectDependencyInstallation()
    @Published private(set) var discoveredPorts: [DiscoveredPort] = [] {
        didSet { portIndex = PortIndex(discoveredPorts) }
    }
    private(set) var portIndex = PortIndex([])
    private var lastObservations: [UUID: Date] = [:]
    @Published private(set) var pinnedPortNames: [Int: String] = [:]
    @Published private(set) var ignoredPorts: Set<Int> = []
    var confirmExternalStop: (DiscoveredPort) -> Bool = { _ in false }
    @Published private(set) var cleanRestartStates: [UUID: CleanRestartState] = [:]
    @Published private(set) var cacheStates: [UUID: ProjectCacheState] = [:]
    var isRefreshing: Bool { refreshCycle != nil }
    private(set) var lastUpdated: Date?
    @Published var operationError: String?
    @Published private var scanError: String?
    var lastError: String? { operationError ?? scanError ?? store.saveIssue ?? store.loadIssue }
    @Published private(set) var menuBarTitle = MenuBarTitle(
        runningCount: 0,
        totalCount: 0,
        externalCount: 0,
        displayMode: .count
    )
    @Published var selectedLogProjectID: UUID? {
        didSet {
            if selectedLogProjectID != oldValue { Task { await refreshSelectedLog() } }
        }
    }
    private let logReader = ProjectLogReader()
    private var logRevision = 0

    let iconCache: ProjectIconCache
    private let store: ProjectStore
    private let portScanner: any PortScanning
    private let portKiller: PortKiller
    private let projectInspector: ProjectInspector
    let preflightChecker: PreflightChecker
    let healthChecker: any HealthChecking
    let notificationService: NotificationService
    let processManager: ProjectProcessManager
    let defaults: UserDefaults
    private let sessions: RuntimeSessionStore
    private var refreshCycle: Task<Void, Never>?
    private struct RefreshRequest {
        let includesExternalPorts: Bool
        let completion: CheckedContinuation<[DiscoveredPort]?, Never>
    }
    private var refreshRequests: [RefreshRequest] = []
    var cleaningFolders: Set<String> = []
    private var healthRefreshTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var cacheSizeTask: Task<Void, Never>?
    private var cacheRequestID: UUID?
    private var projectPanel: NSOpenPanel?
    private var workspaceImportController: WorkspaceImportWindowController?
    var pendingBrowserOpens = Set<UUID>()
    private var lastHealthStates: [UUID: HealthState] = [:]
    private var lastReadinessCheckDates: [UUID: Date] = [:]
    private var probes: [UUID: (id: UUID, endpoint: URL?, pid: Int32?, birth: Date?, task: Task<HealthState, Never>)] = [:]
    private var listenerScans: [Int: Task<[DiscoveredPort], Error>] = [:]
    private var readinessCheckIDs: [UUID: UUID] = [:]
    private var healthChecksEnabled: Bool
    private let metadataIndex = ProjectMetadataIndex()
    private var identityTask: Task<Void, Never>?
    private var lastProjectIdentityRefresh: Date?
    private let cacheSizeRefreshInterval: TimeInterval = 600
    private let readinessCheckRefreshInterval: TimeInterval = 12
    private let projectIdentityRefreshInterval: TimeInterval = 60
    private let sessionContinuityGraceInterval: TimeInterval = 120
    private let initialPortWaitInterval: TimeInterval = 90

    init(
        store: ProjectStore = ProjectStore(),
        portScanner: any PortScanning = PortScanner(),
        portKiller: PortKiller = PortKiller(),
        projectInspector: ProjectInspector = ProjectInspector(),
        preflightChecker: PreflightChecker = PreflightChecker(),
        healthChecker: any HealthChecking = HealthChecker(),
        healthChecksEnabled: Bool? = nil,
        notificationService: NotificationService? = nil,
        processManager: ProjectProcessManager? = nil,
        userDefaults: UserDefaults = .standard,
        bootSession: SystemBootSession = .current
    ) {
        self.store = store
        self.iconCache = store.storageDirectoryURL.map {
            ProjectIconCache(storageDirectoryURL: $0.appendingPathComponent("Favicons", isDirectory: true))
        } ?? .shared
        self.portScanner = portScanner
        self.portKiller = portKiller
        self.projectInspector = projectInspector
        self.preflightChecker = preflightChecker
        self.healthChecker = healthChecker
        self.healthChecksEnabled = healthChecksEnabled ?? AppPreference.healthChecks
        self.notificationService = notificationService ?? .shared
        self.processManager = processManager ?? ProjectProcessManager(
            userDefaults: userDefaults, storageDirectoryURL: store.storageDirectoryURL?.appendingPathComponent("Managed Processes")
        )
        self.defaults = userDefaults
        self.sessions = RuntimeSessionStore(defaults: userDefaults, bootSession: bootSession)
        let loadedLibrary = store.load()
        let library = Self.migrateLegacyCommandTemplates(in: loadedLibrary)
        let savedRuntimeSessions = sessions.load()
        self.projects = library.projects
        self.groups = library.groups
        self.pinnedPortNames = Self.loadPinnedPorts(from: userDefaults)
        self.ignoredPorts = Self.loadIgnoredPorts(from: userDefaults)

        if library != loadedLibrary {
            store.save(library)
        }

        for project in projects {
            if let snapshot = savedRuntimeSessions[project.id] {
                runtimeStates[project.id] = snapshot
            } else {
                runtimeStates[project.id] = .stopped
            }
            healthStates[project.id] = .unknown
        }

        self.processManager.reconcile(projects: projects, pruneMissing: store.loadIssue == nil)
        self.processManager.onEvent = { [weak self] event in
            self?.handle(processEvent: event)
        }

        updateMenuBarTitle()
        loadFailureHistory()
    }

    func start() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refresh()

            while !Task.isCancelled {
                let interval = UInt64(AppPreference.refreshInterval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { break }
                await self.refresh()
            }
        }
    }

    func stop() {
        pendingBrowserOpens.removeAll()
        cancelAllReliabilityOperations()
        refreshTask?.cancel()
        refreshTask = nil
        identityTask?.cancel()
        identityTask = nil
        cacheSizeTask?.cancel()
        cacheRequestID = nil
        cacheSizeTask = nil
        iconCache.refreshSiteFavicons(for: [])
        refreshCycle?.cancel()
        refreshCycle = nil
        for request in refreshRequests { request.completion.resume(returning: nil) }
        refreshRequests.removeAll()
        healthRefreshTask?.cancel()
        healthRefreshTask = nil
        for probe in probes.values { probe.task.cancel() }
        probes.removeAll()
        for scan in listenerScans.values { scan.cancel() }
        listenerScans.removeAll()
        readinessCheckIDs.removeAll()
    }

    func shutdown() {
        if AppPreference.stopProjectsOnQuit {
            stopAllProjects()
        }
        var latest = runtimeStates
        for (id, date) in lastObservations where latest[id]?.observedPort != nil {
            latest[id]?.lastSeenRunningAt = date
        }
        sessions.save(latest, projects: projects, preserveUnknown: store.loadIssue != nil)
        stop()
    }

    func refresh() async {
        _ = await requestRefresh()
    }

    func requestRefresh(includingExternalPorts: Bool = false) async -> [DiscoveredPort]? {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { completion in
            refreshRequests.append(RefreshRequest(includesExternalPorts: includingExternalPorts, completion: completion))
            guard refreshCycle == nil else { return }
            refreshCycle = Task {
                guard !Task.isCancelled else { return }
                while !refreshRequests.isEmpty {
                    let batch = refreshRequests
                    refreshRequests.removeAll()
                    let ports = await refreshOnce(includingExternalPorts: batch.contains(where: \.includesExternalPorts))
                    for request in batch { request.completion.resume(returning: ports) }
                    if Task.isCancelled { return }
                }
                refreshCycle = nil
            }
        }
    }

    private func refreshOnce(includingExternalPorts: Bool) async -> [DiscoveredPort]? {
        guard !Task.isCancelled else { return nil }
        var snapshot: [DiscoveredPort]?
        async let metadata = metadataIndex.refresh(projects)
        let completeLibrary = store.loadIssue == nil
        async let localIcons: Void = iconCache.refreshFavicons(for: projects, pruneMissing: completeLibrary)
        processManager.reconcile(projects: projects, pruneMissing: completeLibrary)

        do {
            let includeExternal = defaults.object(forKey: AppPreference.scanExternalPortsKey) as? Bool ?? true
            let pids = includeExternal || includingExternalPorts ? nil : Set(processManager.managedProjectIDsByPID().keys)
            let scanned = try await portScanner.scan(pids: pids, requireComplete: includingExternalPorts)
            guard !Task.isCancelled else { return nil }
            let annotated = annotate(scanned, managedProjectIDsByPID: processManager.managedProjectIDsByPID())
            snapshot = annotated
            let showExternal = defaults.object(forKey: AppPreference.scanExternalPortsKey) as? Bool ?? true
            let visible = applyPortPreferences(to: annotated.filter { port in
                (showExternal || port.isManaged) && !(port.projectId.map(processManager.isTerminating) ?? false)
            })
            if scanError != nil { scanError = nil }
            if discoveredPorts != visible { discoveredPorts = visible }
            reconcileRunningStates()
            let faviconProjects = projects.filter { runtimeStates[$0.id]?.observedPort != nil && isProjectOnlineForGrouping($0) }.map { project in
                var destination = project
                destination.port = runtimeState(for: project).observedPort ?? project.port
                return destination
            }
            await localIcons
            guard !Task.isCancelled else { return nil }
            iconCache.refreshSiteFavicons(for: faviconProjects, allowExternal: defaults.bool(forKey: AppPreference.externalIconsKey))
            if healthChecksEnabled, healthRefreshTask == nil, !Task.isCancelled {
                healthRefreshTask = Task {
                    await refreshReadinessStates()
                    if !Task.isCancelled { healthRefreshTask = nil }
                }
            }
            scheduleCacheStateRefresh()
            scheduleProjectIdentities()
            guard !Task.isCancelled else { return nil }
        } catch {
            guard !Task.isCancelled else { return nil }
            if scanError != error.localizedDescription { scanError = error.localizedDescription }
            for project in projects where cleanRestartStates[project.id]?.phase == .checking {
                let progress = cleanRestartStates[project.id]
                setCleanRestartState(for: project, phase: .failed, message: error.localizedDescription,
                                     progress: 1, operation: progress?.operation ?? .restart)
            }
        }

        applyMetadata(await metadata)
        await logReader.rotateLargeLogs(at: projects.map { processManager.logURL(for: $0.id) })
        await refreshSelectedLog()
        guard !Task.isCancelled else { return nil }
        await refreshResourceMeasurements()
        guard !Task.isCancelled else { return nil }
        persistRuntimeSessions()
        lastUpdated = Date()
        updateMenuBarTitle()
        return snapshot
    }

    func chooseAndAddProject() {
        if let projectPanel {
            NSApp.activate(ignoringOtherApps: true)
            projectPanel.makeKeyAndOrderFront(nil)
            return
        }

        let shouldRestoreAccessory = !DockIconPreference.showDockIcon
        if shouldRestoreAccessory {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSOpenPanel()
        panel.title = "Add Project"
        panel.prompt = "Add"
        panel.message = "Choose the project folder that contains package.json."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.directoryURL = defaultProjectDirectoryURL()
        panel.level = .modalPanel
        projectPanel = panel

        panel.begin { [weak self] response in
            let selectedURL = panel.url

            Task { @MainActor in
                guard let self else {
                    if shouldRestoreAccessory {
                        NSApp.setActivationPolicy(.accessory)
                    }
                    return
                }

                self.projectPanel = nil

                if shouldRestoreAccessory {
                    NSApp.setActivationPolicy(.accessory)
                }

                guard response == .OK, let selectedURL else { return }
                let profiles = ProjectDetector.launchProfiles(in: selectedURL)
                if profiles.count > 1 {
                    self.presentWorkspaceApps(rootURL: selectedURL, profiles: profiles)
                } else {
                    await self.addProject(folderURL: selectedURL)
                }
            }
        }
    }

    func showWorkspaceApps(for project: LocalProject) {
        guard let rootPath = project.workspaceRootPath else { return }
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        presentWorkspaceApps(rootURL: rootURL, profiles: ProjectDetector.launchProfiles(in: rootURL))
    }

    private func presentWorkspaceApps(rootURL: URL, profiles: [ProjectLaunchProfile]) {
        workspaceImportController = WorkspaceImportWindowController(
            workspace: WorkspaceImport(rootURL: rootURL, profiles: profiles, savedProjects: projects)
        ) { [weak self] selected in
            Task { await self?.addWorkspaceProfiles(selected, rootURL: rootURL) }
        }
        workspaceImportController?.present()
    }

    func addProject(folderURL: URL) async {
        let profiles = ProjectDetector.launchProfiles(in: folderURL)
        if !profiles.isEmpty {
            await addWorkspaceProfiles(profiles, rootURL: folderURL)
            return
        }
        let detection = ProjectDetector.detect(folderURL: folderURL, preferredPort: AppPreference.defaultPort)
        let listeners = (try? await portScanner.scan()) ?? discoveredPorts
        let folder = folderURL.resolvingSymlinksInPath().standardizedFileURL
        guard !projects.contains(where: { $0.folderURL.resolvingSymlinksInPath().standardizedFileURL.path == folder.path }),
              let port = importPort(for: folder, preferredPort: detection.defaultPort, listeners: listeners) else { return }
        let project = LocalProject(
            name: detection.name,
            profileName: primaryProfileName(for: detection.kind),
            path: folderURL.path,
            kind: detection.kind,
            packageManager: detection.packageManager,
            port: port,
            commandTemplate: detection.commandTemplate,
            healthPath: detection.suggestedPresets.first?.healthPath ?? "/",
            hostname: detection.hostname,
            openAfterStart: AppPreference.openBrowserAfterStart
        )

        projects.append(project)
        runtimeStates[project.id] = .stopped
        healthStates[project.id] = .unknown
        persist()
        updateMenuBarTitle()
        await refresh()
    }

    func addWorkspaceProfiles(_ profiles: [ProjectLaunchProfile], rootURL: URL) async {
        // Import can happen before the next periodic refresh. Read listeners now
        // so an already running app retains its port without restarting it.
        let listeners = (try? await portScanner.scan()) ?? discoveredPorts
        let name = ProjectDetector.packageName(in: rootURL) ?? rootURL.lastPathComponent
        let preferred = ProjectWorkspace.preferredProfile(in: rootURL, profiles: profiles)
        let ordered = profiles.sorted {
            if $0.id == preferred?.id, $1.id != preferred?.id { return true }
            if $1.id == preferred?.id { return false }
            return $0.relativePath < $1.relativePath
        }
        var portsExhausted = false
        for profile in ordered where !projects.contains(where: {
            $0.folderURL.resolvingSymlinksInPath().standardizedFileURL.path
                == profile.folderURL.resolvingSymlinksInPath().standardizedFileURL.path
        }) {
            let detection = profile.detection
            guard let port = importPort(for: profile.folderURL, preferredPort: detection.defaultPort, listeners: listeners) else {
                portsExhausted = true
                break
            }
            let project = LocalProject(
                name: name,
                profileName: profile.relativePath == "." ? primaryProfileName(for: detection.kind) : profile.folderURL.lastPathComponent,
                path: profile.folderURL.path,
                kind: detection.kind,
                packageManager: detection.packageManager,
                port: port,
                commandTemplate: detection.commandTemplate,
                hostname: detection.hostname,
                workspaceRootPath: rootURL.path,
                openAfterStart: AppPreference.openBrowserAfterStart
            )
            projects.append(project)
            runtimeStates[project.id] = .stopped
            healthStates[project.id] = .unknown
        }
        persist()
        updateMenuBarTitle()
        await refresh()
        if portsExhausted { operationError = "All project ports are in use." }
    }

    func removeProject(_ project: LocalProject) {
        guard !processManager.isRunning(projectId: project.id), !processManager.isTerminating(project.id) else {
            operationError = "Stop this project before removing it."
            return
        }
        pendingBrowserOpens.remove(project.id)
        cancelReliabilityOperations(for: project.id)
        processManager.cancelPendingStart(for: project.id)
        processManager.removeLog(for: project.id)
        projects.removeAll { $0.id == project.id }
        discoveredPorts = annotate(discoveredPorts, managedProjectIDsByPID: processManager.managedProjectIDsByPID())
        for index in groups.indices {
            groups[index].projectIDs.removeAll { $0 == project.id }
        }
        runtimeStates.removeValue(forKey: project.id)
        lastObservations.removeValue(forKey: project.id)
        projectIdentities.removeValue(forKey: project.id)
        projectBrowserHostnames.removeValue(forKey: project.id)
        healthStates.removeValue(forKey: project.id)
        lastHealthStates.removeValue(forKey: project.id)
        invalidateReadinessCheck(for: project.id)
        preflightResults.removeValue(forKey: project.id)
        cleanRestartStates.removeValue(forKey: project.id)
        cacheStates.removeValue(forKey: project.id)
        resourceStates.removeValue(forKey: project.id)
        installationStates.removeValue(forKey: project.id)
        nodeInstallationStates.removeValue(forKey: project.id)
        clearFailureHistory(for: project)
        restartBudgets.removeValue(forKey: project.id)
        if selectedLogProjectID == project.id {
            selectedLogProjectID = nil
        }
        persist()
        updateMenuBarTitle()
    }

    private func openBrowserIfReady(for project: LocalProject) {
        guard runtimeStates[project.id]?.status == .running,
              pendingBrowserOpens.remove(project.id) != nil, project.openAfterStart else { return }
        openInBrowser(project, recordsUsage: false)
    }

    func stopProject(_ project: LocalProject) {
        stopProject(project, schedulesVerification: true)
    }

    func clearMaintenanceFailure(for id: UUID) {
        if cleanRestartStates[id]?.phase == .failed { cleanRestartStates.removeValue(forKey: id) }
    }

    private func finishMaintenanceRequest(_ request: UUID, for id: UUID) {
        guard maintenanceRequests[id] == request else { return }
        maintenanceRequests.removeValue(forKey: id)
        if Task.isCancelled, cleanRestartStates[id]?.isActive == true {
            cleanRestartStates.removeValue(forKey: id)
        }
    }

    func cancelMaintenance(for id: UUID) {
        if maintenanceRequests.removeValue(forKey: id) != nil || cleanRestartStates[id]?.phase == .checking {
            cleanRestartStates.removeValue(forKey: id)
        }
    }

    @discardableResult
    private func stopProject(_ project: LocalProject, schedulesVerification: Bool) -> Bool {
        pendingBrowserOpens.remove(project.id)
        cancelReliabilityOperations(for: project.id)
        if processManager.isRunning(projectId: project.id) || processManager.isStarting(projectId: project.id) {
            processManager.stop(projectId: project.id)
        } else if let owner = Self.externalProcessToStop(for: project, in: discoveredPorts),
                  processManager.projectId(containing: owner.pid) == nil,
                  Self.externalOwner(of: discoveredPorts.filter { $0.pid == owner.pid }, byFolder: projectsByFolder)?.id == project.id,
                  let startedAt = owner.startedAt, ProcessTree.startDate(of: owner.pid) == startedAt {
            guard confirmExternalStop(owner),
                  ProcessTree.startDate(of: owner.pid) == startedAt,
                  discoveredPorts.contains(owner) else { return false }
            processManager.beginTermination(pid: owner.pid, startedAt: startedAt, for: project.id)
        } else if discoveredPorts.contains(where: { $0.projectId == project.id }) {
            operationError = "Could not identify a single process to stop. Check the project's ports."
            if schedulesVerification { Task { await refresh() } }
            return false
        }

        operationError = nil
        discoveredPorts.removeAll { $0.projectId == project.id }
        runtimeStates[project.id] = .stopped
        healthStates[project.id] = .unknown
        invalidateReadinessCheck(for: project.id)
        persistRuntimeSessions()
        updateMenuBarTitle()
        if schedulesVerification {
            stopVerificationTasks[project.id] = Task { [weak self] in
                guard let self else { return }
                defer { if !Task.isCancelled { self.stopVerificationTasks.removeValue(forKey: project.id) } }
                await self.verifyStopped(project)
            }
        }
        return true
    }

    private func verifyStopped(_ project: LocalProject) async {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        guard !Task.isCancelled, projects.contains(where: { $0.id == project.id }) else { return }
        guard let ports = await requestRefresh(includingExternalPorts: true), !Task.isCancelled,
              projects.contains(where: { $0.id == project.id }), !processManager.isRunning(projectId: project.id) else { return }

        let owners = ports.filter { $0.projectId == project.id }
        guard let owner = owners.first(where: { $0.port == project.port }) ?? owners.first else {
            runtimeStates[project.id] = .stopped
            healthStates[project.id] = .unknown
            invalidateReadinessCheck(for: project.id)
            persistRuntimeSessions()
            updateMenuBarTitle()
            return
        }

        // A newly discovered listener may belong to a later launch. Only report its state.
        markRunning(project, owner: owner)
        appendLog(projectId: project.id, text: "A process is listening on \(owner.port) after Stop.")

        persistRuntimeSessions()
        updateMenuBarTitle()
    }

    func restartProject(_ input: LocalProject) async {
        guard !Task.isCancelled, let project = projects.first(where: { $0.id == input.id }),
              !isInstallingDependencies(for: project), !isInstallingNode(for: project) else { return }
        resetAutomaticRestarts(for: project.id)
        guard cleanRestartStates[project.id]?.isActive != true else { return }
        recordProjectUse(project)

        let keepOnlineGroup = isProjectOnlineForGrouping(project)
        setCleanRestartState(
            for: project,
            phase: .stopping,
            message: "Restarting project",
            progress: 0.16,
            keepsOnlineGroup: keepOnlineGroup,
            operation: .restart
        )
        guard stopProject(project, schedulesVerification: false) else {
            cleanRestartStates.removeValue(forKey: project.id)
            return
        }
        let request = UUID()
        maintenanceRequests[project.id] = request
        defer { finishMaintenanceRequest(request, for: project.id) }
        guard await canContinueMaintenance(for: project, request: request, operation: .restart) else { return }
        setCleanRestartState(
            for: project,
            phase: .starting,
            message: "Starting project",
            progress: 0.68,
            keepsOnlineGroup: keepOnlineGroup,
            operation: .restart
        )
        await startProject(project, recordsUsage: false)
        guard maintenanceRequests[project.id] == request, !Task.isCancelled else { return }
        setCleanRestartState(for: project, phase: .checking, message: "Waiting for the project port…",
                             progress: 0.85, keepsOnlineGroup: keepOnlineGroup, operation: .restart)
        updateRestartProgress(for: project)
    }

    private func updateRestartProgress(for project: LocalProject) {
        guard var progress = cleanRestartStates[project.id], progress.phase == .checking else { return }
        if let scanError {
            setCleanRestartState(for: project, phase: .failed, message: scanError, progress: 1,
                                 operation: progress.operation)
            return
        }
        let state = runtimeState(for: project)
        switch state.status {
        case .starting:
            return
        case .warmingUp, .responseDelayed:
            progress.message = state.lastMessage ?? "Waiting for an HTTP response…"
            progress.progress = 0.92
        case .running where state.observedPort == project.port && state.ownership == .managed:
            if healthChecksEnabled {
                switch healthStates[project.id] {
                case .healthy: break
                case .warning(let code, _):
                    progress.phase = .failed
                    progress.message = "The server returned HTTP \(code). Check the health path."
                default: return
                }
            }
            if progress.phase != .failed {
                progress.phase = .done
                progress.message = progress.operation == .restart ? "Restarted" : "Cache cleaned"
            }
        default:
            progress.phase = .failed
            progress.message = state.status == .running ? "Another process owns the project port." :
                (state.lastMessage ?? "The project did not start. Check its logs.")
        }
        if !progress.isActive {
            progress.progress = 1
            progress.keepsOnlineGroup = false
        }
        if cleanRestartStates[project.id] != progress { cleanRestartStates[project.id] = progress }
        if progress.phase == .done { clearCleanRestartStateLater(for: project.id) }
    }

    private func canContinueMaintenance(for project: LocalProject, request: UUID, operation: ProjectOperationKind) async -> Bool {
        let stopped = await processManager.waitForTermination(of: project.id)
        guard maintenanceRequests[project.id] == request, !Task.isCancelled else { return false }
        let snapshot = await requestRefresh(includingExternalPorts: true)
        guard maintenanceRequests[project.id] == request, !Task.isCancelled else { return false }
        let folder = project.folderURL.resolvingSymlinksInPath().standardizedFileURL.path
        let profiles = operation == .cacheClean
            ? projects.filter { $0.folderURL.resolvingSymlinksInPath().standardizedFileURL.path == folder }
            : [project]
        let ids = Set(profiles.map(\.id))
        let message: String
        if !stopped {
            message = "The previous process is still running."
        } else if let snapshot {
            let hasListener = snapshot.contains { port in
                if operation == .restart && port.port == project.port { return true }
                if let id = port.projectId { return ids.contains(id) }
                guard operation == .cacheClean, let cwd = port.workingDirectory else { return false }
                let path = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().standardizedFileURL.path
                return path == folder || path.hasPrefix(folder + "/")
            }
            let busy = profiles.contains { profile in
                processManager.isRunning(projectId: profile.id) || processManager.isStarting(projectId: profile.id)
                    || projectLaunchRequests[profile.id] != nil || processManager.isTerminating(profile.id)
                    || (profile.id != project.id && maintenanceRequests[profile.id] != nil)
            }
            guard hasListener || busy || cleaningFolders.contains(folder) else { return true }
            message = operation == .cacheClean
                ? "A process or profile is still using this folder. Stop it before cleaning the cache."
                : "The project is still running or its port is in use."
        } else {
            message = scanError ?? "Could not verify that the project stopped."
        }
        setCleanRestartState(for: project, phase: .failed, message: message, progress: 1, operation: operation)
        appendLog(projectId: project.id, text: message)
        clearCleanRestartStateLater(for: project.id)
        return false
    }

    func cleanRestartProject(_ input: LocalProject, includingBuildOutput: Bool = false) async {
        guard !Task.isCancelled, let project = projects.first(where: { $0.id == input.id && $0.path == input.path }) else { return }
        guard project.kind.supportsCleanRestart, !isInstallingDependencies(for: project), !isInstallingNode(for: project) else { return }
        guard cleanRestartStates[project.id]?.isActive != true else { return }
        recordProjectUse(project)

        let shouldRestartAfterClean = projectIsRunningOrStarting(project)
        let keepOnlineGroup = isProjectOnlineForGrouping(project)
        if shouldRestartAfterClean {
            setCleanRestartState(
                for: project,
                phase: .stopping,
                message: "Stopping project",
                progress: 0.12,
                keepsOnlineGroup: keepOnlineGroup
            )
            appendLog(projectId: project.id, text: "Cache clean: stopping project.")
            guard stopProject(project, schedulesVerification: false) else {
                cleanRestartStates.removeValue(forKey: project.id)
                return
            }
        }
        let request = UUID()
        maintenanceRequests[project.id] = request
        defer { finishMaintenanceRequest(request, for: project.id) }
        guard await canContinueMaintenance(for: project, request: request, operation: .cacheClean) else { return }

        setCleanRestartState(
            for: project,
            phase: .cleaning,
            message: "Cleaning \(project.kind.displayName) cache",
            progress: shouldRestartAfterClean ? 0.42 : 0.68,
            keepsOnlineGroup: keepOnlineGroup
        )

        do {
            let removedPaths = try await removeCleanCaches(for: project, includingBuildOutput: includingBuildOutput)
            guard maintenanceRequests[project.id] == request, !Task.isCancelled else { return }
            if removedPaths.isEmpty {
                appendLog(projectId: project.id, text: "Cache clean: no cache folders found.")
            } else {
                appendLog(projectId: project.id, text: "Cache clean: removed \(removedPaths.joined(separator: ", ")).")
            }
            await refreshSharedCache(for: project)
        } catch {
            guard maintenanceRequests[project.id] == request, !Task.isCancelled else { return }
            setCleanRestartState(
                for: project,
                phase: .failed,
                message: error.localizedDescription,
                progress: 1,
                keepsOnlineGroup: false
            )
            if shouldRestartAfterClean {
                setState(for: project.id, status: .crashed, message: error.localizedDescription)
            }
            appendLog(projectId: project.id, text: "Cache clean failed: \(error.localizedDescription)")
            clearCleanRestartStateLater(for: project.id)
            return
        }
        guard maintenanceRequests[project.id] == request, !Task.isCancelled else { return }

        guard shouldRestartAfterClean else {
            setCleanRestartState(
                for: project,
                phase: .done,
                message: "Cache cleaned",
                progress: 1,
                keepsOnlineGroup: keepOnlineGroup
            )
            appendLog(projectId: project.id, text: "Cache clean complete.")
            clearCleanRestartStateLater(for: project.id)
            return
        }

        setCleanRestartState(
            for: project,
            phase: .starting,
            message: "Starting project",
            progress: 0.72,
            keepsOnlineGroup: keepOnlineGroup
        )
        await startProject(project, recordsUsage: false)
        guard maintenanceRequests[project.id] == request, !Task.isCancelled else { return }
        setCleanRestartState(for: project, phase: .checking, message: "Waiting for the project port…",
                             progress: 0.85, keepsOnlineGroup: keepOnlineGroup, operation: .cacheClean)
        updateRestartProgress(for: project)
    }

    func stopAllProjects() {
        pendingBrowserOpens.removeAll()
        let pending = Set(dependencyLaunchTasks.keys).union(projectLaunchRequests.keys).union(maintenanceRequests.keys)
        cancelAllReliabilityOperations()
        cleanRestartStates.removeAll()
        let stoppedProjectIDs = processManager.stopAll().union(pending)
        discoveredPorts.removeAll { $0.projectId.map(stoppedProjectIDs.contains) == true }
        for project in projects where stoppedProjectIDs.contains(project.id) {
            runtimeStates[project.id] = .stopped
            invalidateReadinessCheck(for: project.id)
        }
        persistRuntimeSessions()
        updateMenuBarTitle()
    }

    func requestKillPort(_ port: DiscoveredPort) async {
        guard let startedAt = port.startedAt else {
            operationError = "Could not verify the identity of the process on port \(port.port)."
            return
        }
        guard ProcessTree.startDate(of: port.pid) == startedAt,
              discoveredPorts.contains(where: {
                  $0.pid == port.pid && $0.port == port.port && $0.projectId == port.projectId && $0.startedAt == startedAt
              }) else {
            await refresh()
            return
        }
        let managedID = processManager.projectId(containing: port.pid)
        if port.isManaged || managedID != nil {
            guard let id = managedID, port.projectId == id, port.isManaged,
                  let project = projects.first(where: { $0.id == id }) else {
                await refresh()
                return
            }
            stopProject(project)
            return
        }

        guard confirmExternalStop(port) else { return }
        guard discoveredPorts.contains(port), processManager.projectId(containing: port.pid) == nil else { return }
        do {
            try await portKiller.stop(pid: port.pid, startedAt: startedAt)
            operationError = nil
        } catch {
            operationError = error.localizedDescription
        }

        await refresh()
    }

    func pinPort(_ port: DiscoveredPort) {
        pinnedPortNames[port.port] = port.displayOwner
        ignoredPorts.remove(port.port)
        persistPortPreferences()
        Task { await refresh() }
    }

    func unpinPort(_ port: DiscoveredPort) {
        pinnedPortNames.removeValue(forKey: port.port)
        persistPortPreferences()
        Task { await refresh() }
    }

    func ignorePort(_ port: DiscoveredPort) {
        ignoredPorts.insert(port.port)
        pinnedPortNames.removeValue(forKey: port.port)
        persistPortPreferences()
        Task { await refresh() }
    }

    func showIgnoredPort(_ port: Int) {
        ignoredPorts.remove(port)
        persistPortPreferences()
        Task { await refresh() }
    }

    func openInBrowser(_ project: LocalProject, recordsUsage: Bool = true) {
        if recordsUsage {
            recordProjectUse(project)
        }
        guard let url = project.localURL else { return }
        NSWorkspace.shared.open(url)
    }

    func browserHostnames(for project: LocalProject) -> [String] {
        let defaultHost = LocalHostname.normalize(project.hostname) ?? "localhost"
        return [defaultHost] + (projectBrowserHostnames[project.id] ?? []).filter { $0 != defaultHost }
    }

    func browserURL(for project: LocalProject, hostname: String) -> URL? {
        guard let host = LocalHostname.normalize(hostname), browserHostnames(for: project).contains(host) else { return nil }
        var destination = project
        destination.hostname = host
        return destination.localURL(port: runtimeState(for: project).observedPort ?? project.port)
    }

    func openBrowserHostname(_ project: LocalProject, hostname: String) {
        guard let url = browserURL(for: project, hostname: hostname) else { return }
        recordProjectUse(project)
        NSWorkspace.shared.open(url)
    }

    func openPortInBrowser(_ port: DiscoveredPort) {
        guard let url = URL(string: "http://localhost:\(port.port)") else { return }
        NSWorkspace.shared.open(url)
    }

    func openLoopback(_ project: LocalProject) {
        recordProjectUse(project)
        guard let url = URL(string: "http://127.0.0.1:\(project.port)") else { return }
        NSWorkspace.shared.open(url)
    }

    func openObservedPort(_ project: LocalProject) {
        recordProjectUse(project)
        guard
            let observedPort = runtimeState(for: project).observedPort,
            let url = project.localURL(port: observedPort)
        else {
            openInBrowser(project, recordsUsage: false)
            return
        }

        NSWorkspace.shared.open(url)
    }

    func copyURL(_ project: LocalProject, network: Bool = false) {
        if network { copyToPasteboard("http://\(localNetworkAddress()):\(project.port)") }
        else { copyToPasteboard(project.localURL?.absoluteString ?? "") }
    }

    func copyObservedURL(_ project: LocalProject) {
        let port = runtimeState(for: project).observedPort ?? project.port
        copyToPasteboard(project.localURL(port: port)?.absoluteString ?? "")
    }

    func copyURL(_ port: DiscoveredPort, network: Bool = false) {
        let host = network ? localNetworkAddress() : "localhost"
        copyToPasteboard("http://\(host):\(port.port)")
    }

    func revealProject(_ project: LocalProject) {
        NSWorkspace.shared.activateFileViewerSelecting([project.folderURL])
    }

    func updatePort(for project: LocalProject, port: Int) {
        updateProject(project) { mutable in
            mutable.port = min(65_535, max(1_024, port))
        }
    }

    func useNextAvailablePort(for project: LocalProject) {
        guard let port = nextAvailablePort(startingAt: project.port + 1, excluding: project.id) else { return }
        updatePort(for: project, port: port)
    }

    func useObservedPort(for project: LocalProject) {
        guard let observedPort = runtimeState(for: project).observedPort else { return }
        updatePort(for: project, port: observedPort)
    }

    func saveLaunchSettings(for project: LocalProject, command: String, hostname: String, healthPath: String) {
        guard let hostname = LocalHostname.normalize(hostname),
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        updateProject(project) {
            $0.commandTemplate = command
            $0.hostname = hostname
            $0.healthPath = healthPath.isEmpty ? "/" : healthPath
        }
    }

    func updateCommandTemplate(for project: LocalProject, command: String) {
        updateProject(project) { mutable in
            mutable.commandTemplate = command
        }
    }

    func updateAutoStart(for project: LocalProject, enabled: Bool) {
        updateProject(project) { mutable in
            mutable.autoStart = enabled
        }
    }

    func updateOpenAfterStart(for project: LocalProject, enabled: Bool) {
        if !enabled { pendingBrowserOpens.remove(project.id) }
        updateProject(project) { mutable in
            mutable.openAfterStart = enabled
        }
    }

    func updatePackageManager(for project: LocalProject, packageManager: PackageManager) {
        updateProject(project) { mutable in
            mutable.commandTemplate = ProjectDetector.switchPackageManager(
                in: mutable.commandTemplate, from: mutable.packageManager, to: packageManager
            )
            mutable.packageManager = packageManager
        }
    }

    func updateReliability(for project: LocalProject, settings: ProjectReliabilitySettings) {
        updateProject(project) { $0.reliability = settings.validated }
        resetAutomaticRestarts(for: project.id)
    }

    func updateHealthPath(for project: LocalProject, healthPath: String) {
        updateProject(project) { mutable in
            mutable.healthPath = healthPath.isEmpty ? "/" : healthPath
        }
    }

    func updateHostname(for project: LocalProject, hostname: String) {
        guard let hostname = LocalHostname.normalize(hostname) else { return }
        updateProject(project) { $0.hostname = hostname }
    }

    func updateAutoRestart(for project: LocalProject, enabled: Bool) {
        if !enabled { resetAutomaticRestarts(for: project.id) }
        updateProject(project) { mutable in
            mutable.autoRestart = enabled
        }
    }

    func updateHealthChecks(enabled: Bool) async {
        healthChecksEnabled = enabled
        if enabled {
            await refreshReadinessStates(force: true)
        } else {
            resetHealthStates()
        }
    }

    func applyPreset(_ preset: CommandPreset, to project: LocalProject) {
        let nextPort = preset.port.flatMap { nextAvailablePort(startingAt: $0, excluding: project.id) }
        guard preset.port == nil || nextPort != nil else { return }
        updateProject(project) { mutable in
            mutable.kind = preset.kind
            mutable.commandTemplate = preset.commandTemplate
            mutable.healthPath = preset.healthPath
            if let nextPort { mutable.port = nextPort }
            mutable.profileName = preset.title
        }
    }

    func duplicateProfile(from project: LocalProject, preset: CommandPreset? = nil) {
        let presetPort = preset?.port ?? project.port + 1
        guard let nextPort = nextAvailablePort(startingAt: presetPort, excluding: nil) else { return }
        var clone = project
        clone.id = UUID()
        clone.profileName = preset?.title ?? nextProfileName(for: project)
        clone.kind = preset?.kind ?? project.kind
        clone.port = nextPort
        clone.commandTemplate = preset?.commandTemplate ?? project.commandTemplate
        clone.healthPath = preset?.healthPath ?? project.healthPath
        clone.autoStart = false
        clone.isQuickLaunchPinned = false
        clone.quickLaunchOrder = nil
        clone.lastUsedAt = nil
        clone.createdAt = Date()
        clone.updatedAt = Date()

        projects.append(clone)
        runtimeStates[clone.id] = .stopped
        healthStates[clone.id] = .unknown
        persist()
        Task { await refresh() }
    }

    func addWorkspaceGroup() {
        let base = "Workspace"
        let index = groups.count + 1
        groups.append(WorkspaceGroup(name: "\(base) \(index)", projectIDs: projects.map(\.id)))
        persist()
    }

    func removeWorkspaceGroup(_ group: WorkspaceGroup) {
        groupStartRequests.removeValue(forKey: group.id)
        groups.removeAll { $0.id == group.id }
        persist()
    }

    func updateWorkspaceGroupName(_ group: WorkspaceGroup, name: String) {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        groups[index].name = name.isEmpty ? "Workspace" : name
        persist()
    }

    func updateWorkspaceGroupAutoStart(_ group: WorkspaceGroup, enabled: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        groups[index].autoStart = enabled
        persist()
    }

    func toggleProject(_ project: LocalProject, in group: WorkspaceGroup, enabled: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        if enabled {
            if !groups[index].projectIDs.contains(project.id) {
                groups[index].projectIDs.append(project.id)
            }
        } else {
            groups[index].projectIDs.removeAll { $0 == project.id }
        }
        persist()
    }

    var quickLaunchProjects: [LocalProject] {
        projects
            .enumerated()
            .sorted { lhs, rhs in
                let lhsProject = lhs.element
                let rhsProject = rhs.element

                if lhsProject.isQuickLaunchPinned != rhsProject.isQuickLaunchPinned {
                    return lhsProject.isQuickLaunchPinned
                }

                if lhsProject.isQuickLaunchPinned {
                    let lhsOrder = lhsProject.quickLaunchOrder ?? .max
                    let rhsOrder = rhsProject.quickLaunchOrder ?? .max
                    if lhsOrder != rhsOrder {
                        return lhsOrder < rhsOrder
                    }
                } else if lhsProject.lastUsedAt != rhsProject.lastUsedAt {
                    switch (lhsProject.lastUsedAt, rhsProject.lastUsedAt) {
                    case let (lhsDate?, rhsDate?):
                        return lhsDate > rhsDate
                    case (_?, nil):
                        return true
                    case (nil, _?):
                        return false
                    case (nil, nil):
                        break
                    }
                }

                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    func setQuickLaunchPinned(_ project: LocalProject, pinned: Bool) {
        guard projects.contains(where: { $0.id == project.id }) else { return }

        var pinnedIDs = orderedPinnedProjectIDs
        pinnedIDs.removeAll { $0 == project.id }
        if pinned {
            pinnedIDs.append(project.id)
        }

        applyQuickLaunchPinOrder(pinnedIDs)
        persist()
    }

    @discardableResult
    func moveQuickLaunchProject(_ sourceProjectID: UUID, before targetProjectID: UUID) -> Bool {
        guard sourceProjectID != targetProjectID else { return false }
        guard projects.contains(where: { $0.id == sourceProjectID }) else { return false }
        guard projects.contains(where: { $0.id == targetProjectID }) else { return false }

        var pinnedIDs = orderedPinnedProjectIDs
        pinnedIDs.removeAll { $0 == sourceProjectID }

        if let targetIndex = pinnedIDs.firstIndex(of: targetProjectID) {
            pinnedIDs.insert(sourceProjectID, at: targetIndex)
        } else {
            pinnedIDs.append(sourceProjectID)
        }

        applyQuickLaunchPinOrder(pinnedIDs)
        persist()
        return true
    }

    func recordProjectUse(_ project: LocalProject, at date: Date = Date()) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        projects[index].lastUsedAt = date
        persist()
    }

    func runtimeState(for project: LocalProject) -> ProjectRuntimeState {
        var state = runtimeStates[project.id] ?? .stopped
        if state.status == .crashed, let listener = matchingProjectProcessOwner(for: project), listener.port != project.port {
            state.ownershipWarning = "Another listener uses this folder. Check port \(listener.port) before restarting."
        }

        if [.stopped, .portBusy, .crashed].contains(state.status), let owner = conflictOwner(for: project) {
            state.status = .portBusy
            state.pid = owner.pid
            state.lastMessage = "\(owner.displayOwner) owns port \(project.port)"
        }

        return state
    }

    func logs(for project: LocalProject) -> [String] {
        runtimeStates[project.id]?.logs ?? []
    }

    func clearLogs(for project: LocalProject, includingArchive: Bool = true) {
        logRevision &+= 1
        processManager.clearLog(for: project.id, includingArchive: includingArchive)
        var state = runtimeStates[project.id] ?? .stopped
        state.logs.removeAll()
        runtimeStates[project.id] = state
    }

    func copyLogs(for project: LocalProject) {
        Task {
            let url = processManager.logLocation(for: project.id)
            let lines = await logReader.lines(at: url) ?? logs(for: project)
            let safe = await Task.detached(priority: .utility) { LogRedaction.redact(lines.joined(separator: "\n")) }.value
            copyToPasteboard(safe)
        }
    }

    func updateMenuBarTitle() {
        let displayModeRaw = defaults.string(forKey: MenuBarDisplayMode.storageKey)
        let displayMode = displayModeRaw.flatMap(MenuBarDisplayMode.init(rawValue:)) ?? .count
        let running = projects.filter {
            let status = runtimeStates[$0.id]?.status
            return status == .running || status == .warmingUp || status == .responseDelayed
        }.count
        let externalCount = AppPreference.showExternalInMenuBar ? portIndex.externalCount : 0

        let title = MenuBarTitle(
            runningCount: running,
            totalCount: projects.count,
            externalCount: externalCount,
            displayMode: displayMode
        )
        if menuBarTitle != title { menuBarTitle = title }
    }

    private func projectIsRunningOrStarting(_ project: LocalProject) -> Bool {
        let state = runtimeState(for: project)
        switch state.status {
        case .running, .warmingUp, .responseDelayed, .starting, .portMismatch, .noPort, .noResponse:
            return true
        case .stopped, .portBusy, .crashed:
            break
        }

        return processManager.isRunning(projectId: project.id)
            || matchingProjectPortOwner(for: project) != nil
            || matchingProjectProcessOwner(for: project) != nil
    }

    func isProjectOnlineForGrouping(_ project: LocalProject) -> Bool {
        if cleanRestartStates[project.id]?.keepsOnlineGroup == true {
            return true
        }

        switch runtimeState(for: project).status {
        case .running, .warmingUp, .responseDelayed, .portMismatch:
            return true
        case .starting, .noPort, .noResponse, .stopped, .portBusy, .crashed:
            return false
        }
    }

    private func updateProject(_ project: LocalProject, mutate: (inout LocalProject) -> Void) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        let previous = projects[index]
        var updated = previous
        mutate(&updated)
        guard updated != previous else { return }
        updated.updatedAt = Date()
        projects[index] = updated
        if previous.path != updated.path || previous.port != updated.port || previous.commandTemplate != updated.commandTemplate
            || previous.packageManager != updated.packageManager || previous.reliability != updated.reliability
            || previous.kind != updated.kind || previous.healthURL != updated.healthURL {
            clearMaintenanceFailure(for: project.id)
            if previous.reliability.allowCompatibleNode != updated.reliability.allowCompatibleNode {
                nodeInstallationStates.removeValue(forKey: project.id)
                if let result = preflightResults[project.id], result.missingNodeRequirement != nil,
                   runtimeStates[project.id]?.status == .crashed, runtimeStates[project.id]?.lastFailure == result.summary {
                    setState(for: project.id, status: .stopped)
                }
            }
            preflightResults.removeValue(forKey: project.id)
            pendingBrowserOpens.remove(project.id)
            cancelReliabilityOperations(for: project.id)
            processManager.cancelPendingStart(for: project.id)
            if runtimeStates[project.id]?.status == .starting, !processManager.isRunning(projectId: project.id) {
                runtimeStates[project.id] = .stopped
            }
        }
        if previous.kind != updated.kind || previous.path != updated.path {
            cacheStates.removeValue(forKey: project.id)
        }
        if previous.healthURL != updated.healthURL || previous.path != updated.path {
            invalidateReadinessCheck(for: project.id)
            runtimeStates[project.id]?.readiness = ProjectReadinessState()
            healthStates[project.id] = .unknown
        }
        persist()
        updateMenuBarTitle()
        Task { await refresh() }
    }

    private func applyMetadata(_ entries: [String: ProjectMetadataIndex.Entry]) {
        guard !Task.isCancelled else { return }
        var updated = projects
        var hosts: [UUID: [String]] = [:]
        for index in projects.indices {
            let project = projects[index]
            hosts[project.id] = entries[project.path]?.hosts ?? []
            if let name = entries[project.workspaceRootPath ?? project.path]?.name, name != project.name {
                updated[index].name = name
                updated[index].updatedAt = Date()
            }
        }
        if projects != updated {
            projects = updated
            persist()
        }
        if hosts != projectBrowserHostnames { projectBrowserHostnames = hosts }
    }

    private func setCleanRestartState(
        for project: LocalProject,
        phase: CleanRestartPhase,
        message: String,
        progress: Double,
        keepsOnlineGroup: Bool = false,
        operation: ProjectOperationKind = .cacheClean
    ) {
        cleanRestartStates[project.id] = CleanRestartState(
            operation: operation,
            phase: phase,
            message: message,
            progress: min(max(progress, 0), 1),
            keepsOnlineGroup: keepsOnlineGroup
        )
    }

    private func clearCleanRestartStateLater(for projectId: UUID) {
        let completed = cleanRestartStates[projectId]
        guard completed?.phase != .failed else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard let self, self.cleanRestartStates[projectId] == completed else { return }
            self.cleanRestartStates.removeValue(forKey: projectId)
        }
    }

    private struct CacheKey: Hashable {
        let path: String
        let kind: ProjectKind

        init(_ project: LocalProject) {
            path = project.folderURL.standardizedFileURL.path
            kind = project.kind
        }
    }

    private func scheduleCacheStateRefresh() {
        guard cacheSizeTask == nil else { return }
        let now = Date()
        var pending = Set<CacheKey>()
        for project in projects where project.kind.supportsCleanRestart {
            if let cached = cacheStates[project.id], now.timeIntervalSince(cached.updatedAt) < cacheSizeRefreshInterval {
                continue
            }
            pending.insert(CacheKey(project))
        }
        guard !pending.isEmpty else { return }
        let request = UUID()
        cacheRequestID = request
        cacheSizeTask = Task(priority: .utility) { [weak self] in
            defer {
                if self?.cacheRequestID == request {
                    self?.cacheSizeTask = nil
                    self?.cacheRequestID = nil
                }
            }
            var results: [CacheKey: ProjectCacheState] = [:]
            for key in pending {
                guard !Task.isCancelled else { return }
                results[key] = await Self.measureCache(for: key)
            }
            guard !Task.isCancelled, self?.cacheRequestID == request else { return }
            self?.applyCacheSizes(results)
        }
    }

    private func refreshSharedCache(for project: LocalProject) async {
        // A measurement started before cleanup must not overwrite the new size.
        cacheSizeTask?.cancel()
        cacheSizeTask = nil
        cacheRequestID = nil
        let key = CacheKey(project)
        let state = await Self.measureCache(for: key)
        guard !Task.isCancelled else { return }
        applyCacheSizes([key: state])
        scheduleCacheStateRefresh()
    }

    private func applyCacheSizes(_ results: [CacheKey: ProjectCacheState]) {
        var updated = cacheStates
        for project in projects where project.kind.supportsCleanRestart {
            if let state = results[CacheKey(project)] { updated[project.id] = state }
        }
        if updated != cacheStates { cacheStates = updated }
    }

    nonisolated private static func measureCache(for key: CacheKey) async -> ProjectCacheState {
        let root = URL(fileURLWithPath: key.path, isDirectory: true)
        let fileManager = FileManager.default
        var total: Int64 = 0
        for relativePath in key.kind.cleanCacheRelativePaths {
            guard !Task.isCancelled else { break }
            let cacheURL = root.appendingPathComponent(relativePath).standardizedFileURL
            guard ProjectCacheCleaner.contains(cacheURL, in: root),
                  fileManager.fileExists(atPath: cacheURL.path) else { continue }
            total += itemSize(at: cacheURL, fileManager: fileManager)
        }
        return ProjectCacheState(bytes: total, limitBytes: key.kind.cacheSizeLimitBytes, updatedAt: Date())
    }

    private func removeCleanCaches(for project: LocalProject, includingBuildOutput: Bool) async throws -> [String] {
        let folder = project.folderURL.resolvingSymlinksInPath().standardizedFileURL.path
        cleaningFolders.insert(folder)
        defer { cleaningFolders.remove(folder) }
        return try await Task.detached(priority: .utility) {
            let output = includingBuildOutput && project.kind == .astro ? ["dist"] : []
            return try ProjectCacheCleaner.remove(relativePaths: project.kind.cleanCacheRelativePaths + output, in: project.folderURL)
        }.value
    }

    nonisolated private static func itemSize(at url: URL, fileManager: FileManager) -> Int64 {
        let resourceKeys: [URLResourceKey] = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .totalFileSizeKey,
            .fileSizeKey
        ]
        var total = fileSize(at: url)

        guard
            let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: resourceKeys,
                options: [],
                errorHandler: { _, _ in true }
            )
        else {
            return total
        }

        for case let itemURL as URL in enumerator {
            if Task.isCancelled { break }
            total += fileSize(at: itemURL)
        }

        return total
    }

    nonisolated private static func fileSize(at url: URL) -> Int64 {
        let resourceKeys: Set<URLResourceKey> = [
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .totalFileSizeKey,
            .fileSizeKey
        ]

        guard let values = try? url.resourceValues(forKeys: resourceKeys) else {
            return 0
        }

        return Int64(
            values.totalFileAllocatedSize
                ?? values.fileAllocatedSize
                ?? values.totalFileSize
                ?? values.fileSize
                ?? 0
        )
    }

    private func persist() {
        store.save(ProjectLibrary(projects: projects, groups: groups))
    }

    private func persistRuntimeSessions() {
        sessions.save(runtimeStates, projects: projects, preserveUnknown: store.loadIssue != nil)
    }

    private static func migrateLegacyCommandTemplates(in library: ProjectLibrary) -> ProjectLibrary {
        var migrated = library

        for index in migrated.projects.indices {
            let project = migrated.projects[index]
            let commandTemplate = ProjectDetector.normalizeCommandTemplate(
                project.commandTemplate,
                packageManager: project.packageManager
            )

            var normalized = project
            if commandTemplate != project.commandTemplate {
                normalized.commandTemplate = commandTemplate
                normalized.updatedAt = Date()
            }
            migrated.projects[index] = ProjectLaunchMigration.migrate(ProjectDetector.repairDetectedDefaults(in: normalized))
        }

        return migrated
    }

    private func importPort(for folder: URL, preferredPort: Int, listeners: [DiscoveredPort]) -> Int? {
        let hasSavedOwner = projects.contains { $0.port == preferredPort }
        let expectedPath = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let atPreferredPort = listeners.filter { $0.port == preferredPort }
        let sameProject = !atPreferredPort.isEmpty && atPreferredPort.allSatisfy { owner in
            guard let path = owner.workingDirectory else { return false }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == expectedPath
        }
        return !hasSavedOwner && sameProject ? preferredPort : nextAvailablePort(
            startingAt: preferredPort, excluding: nil, occupiedPorts: Set(listeners.map(\.port))
        )
    }

    private func nextAvailablePort(startingAt preferredPort: Int, excluding projectId: UUID?, occupiedPorts: Set<Int>? = nil) -> Int? {
        let projectPorts = projects
            .filter { $0.id != projectId }
            .map(\.port)
        let usedPorts = (occupiedPorts ?? Set(discoveredPorts.map(\.port))).union(projectPorts)
        operationError = nil
        guard let port = Self.availablePort(startingAt: preferredPort, excluding: usedPorts) else {
            operationError = "All project ports are in use."
            return nil
        }
        return port
    }

    static func availablePort(startingAt preferredPort: Int, excluding usedPorts: Set<Int>) -> Int? {
        let first = (1_024...65_535).contains(preferredPort) ? preferredPort : 1_024
        return (first...65_535).first(where: { !usedPorts.contains($0) })
            ?? (1_024..<first).first(where: { !usedPorts.contains($0) })
    }

    private func defaultProjectDirectoryURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Documents/Projects", isDirectory: true),
            home.appendingPathComponent("Documents", isDirectory: true),
            home
        ]

        return candidates.first { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        } ?? home
    }

    func reconcileRunningStates(now: Date = Date()) {
        var states = runtimeStates
        var health = healthStates
        for project in projects {
            let id = project.id
            guard !processManager.isTerminating(id) else { continue }
            var state = states[id] ?? .stopped
            let candidates = portIndex.byProject[id] ?? []
            let publishedObservation = state.lastSeenRunningAt
            if state.observedPort != nil, let latest = lastObservations[id] {
                state.lastSeenRunningAt = latest
            }
            if let owner = candidates.first(where: { $0.port == project.port }) ?? candidates.first {
                if state.status == .crashed, owner.port != project.port, !owner.isManaged {
                    guard candidates.count == 1, let path = owner.workingDirectory,
                          URL(fileURLWithPath: path).resolvingSymlinksInPath().path ==
                            project.folderURL.resolvingSymlinksInPath().path else { continue }
                }
                if state.observe(owner, for: project, checkHTTP: healthChecksEnabled, now: now) {
                    invalidateReadinessCheck(for: id)
                    health[id] = .unknown
                }
                // Keep the exact timestamp for a disappearing listener, but checkpoint
                // steady sessions at most once per minute instead of redrawing every card.
                lastObservations[id] = now
                if let publishedObservation, now.timeIntervalSince(publishedObservation) < 60 {
                    var unchanged = state
                    unchanged.lastSeenRunningAt = publishedObservation
                    if unchanged == states[id] { state = unchanged }
                }
            } else if state.status != .crashed {
                lastObservations.removeValue(forKey: id)
                if let pid = processManager.rootPID(for: id) {
                    let startedAt = state.startedAt ?? ProcessTree.startDate(of: pid) ?? now
                    state.ownership = .managed
                    state.pid = pid
                    state.startedAt = startedAt
                    state.observedPort = nil
                    // A launch command can run preparatory scripts before starting its server.
                    let waitInterval = state.lastSeenRunningAt == nil ? initialPortWaitInterval : 10
                    if now.timeIntervalSince(state.lastSeenRunningAt ?? startedAt) >= waitInterval {
                        state.status = .noPort
                        state.lastMessage = "Process is alive, but no listening port opened for \(project.port)."
                    } else {
                        state.status = .starting
                        state.lastMessage = "Waiting for \(project.localAuthority) to open."
                    }
                } else if state.status == .starting, projectLaunchRequests[id] != nil || dependencyLaunchTasks[id] != nil {
                    state.status = .starting
                } else if state.status != .stopped || state.startedAt != nil || state.lastSeenRunningAt != nil {
                    state.status = .stopped
                    state.ownership = .none
                    state.pid = nil
                    state.observedPort = nil
                    if !state.isWithinSessionContinuityGrace(now: now, continuityGrace: sessionContinuityGraceInterval) {
                        state.clearSessionTiming()
                    }
                    state.lastMessage = "Stopped."
                }
                if state.observedPort == nil, state != states[id] {
                    invalidateReadinessCheck(for: id)
                    state.readiness = ProjectReadinessState()
                    health[id] = .unknown
                }
            }
            states[id] = state
        }
        if states != runtimeStates { runtimeStates = states }
        if health != healthStates { healthStates = health }
        for project in projects {
            updateRestartProgress(for: project)
            openBrowserIfReady(for: project)
        }
    }

    func markRunning(_ project: LocalProject, owner: DiscoveredPort) {
        var state = runtimeStates[project.id] ?? .stopped
        lastObservations.removeValue(forKey: project.id)
        if state.observe(owner, for: project, checkHTTP: healthChecksEnabled, now: Date()) {
            invalidateReadinessCheck(for: project.id)
            healthStates[project.id] = .unknown
        }
        runtimeStates[project.id] = state
        openBrowserIfReady(for: project)
        persistRuntimeSessions()
        updateMenuBarTitle()
    }

    func setState(
        for projectId: UUID,
        status: ProjectRunStatus,
        ownership: ProjectProcessOwnership? = nil,
        pid: Int32? = nil,
        startedAt: Date? = nil,
        message: String? = nil
    ) {
        var state = runtimeStates[projectId] ?? .stopped
        state.status = status
        if status == .crashed || status == .portBusy { state.lastFailure = message }
        if status == .starting || status == .stopped || status == .crashed || status == .portBusy {
            invalidateReadinessCheck(for: projectId)
            state.readiness = ProjectReadinessState()
            healthStates[projectId] = .unknown
        }
        if let ownership {
            state.ownership = ownership
        }
        if let pid {
            state.pid = pid
        }
        if let startedAt {
            state.clearSessionTiming()
            state.startedAt = startedAt
        }
        if status == .stopped || status == .starting || status == .portBusy || status == .crashed {
            state.observedPort = nil
        }
        if status == .stopped || status == .portBusy || status == .crashed {
            state.ownership = .none
            state.pid = nil
            state.clearSessionTiming()
        }
        state.lastMessage = message
        runtimeStates[projectId] = state
        persistRuntimeSessions()
        updateMenuBarTitle()
    }

    private func handle(processEvent event: ProjectProcessEvent) {
        switch event {
        case .started(let projectId, let pid):
            setState(
                for: projectId,
                status: .starting,
                ownership: .managed,
                pid: pid,
                startedAt: Date(),
                message: "Process started as PID \(pid)."
            )
        case .exited(let projectId, let code):
            pendingBrowserOpens.remove(projectId)
            invalidateReadinessCheck(for: projectId)
            var state = runtimeStates[projectId] ?? .stopped
            state.readiness = ProjectReadinessState()
            state.status = code == 0 ? .stopped : .crashed
            state.ownership = .none
            state.pid = nil
            state.observedPort = nil
            state.clearSessionTiming()
            let diagnosis = code.map {
                ProjectFailureDiagnosis.classify(logs: processManager.logLines(for: projectId), exitCode: $0)
            } ?? ProjectFailureDiagnosis(kind: .unknown, title: "The restored process ended",
                                          recovery: "The exit code is unavailable. Check the project logs before retrying.")
            state.lastMessage = code == 0 ? "Stopped." : "\(diagnosis.title). \(diagnosis.recovery)"
            if code != 0 { state.lastFailure = state.lastMessage }
            runtimeStates[projectId] = state
            if let project = projects.first(where: { $0.id == projectId }) { updateRestartProgress(for: project) }
            healthStates[projectId] = .unknown
            persistRuntimeSessions()
            updateMenuBarTitle()

            guard code != 0, let project = projects.first(where: { $0.id == projectId }) else { return }
            recordFailure(for: project, code: code, diagnosis: diagnosis)
            notificationService.notify(title: "\(project.displayName) crashed", body: diagnosis.title)

            if project.autoRestart {
                scheduleAutomaticRestart(for: project)
            }
        }
    }

    func appendLog(projectId: UUID, text: String) {
        if selectedLogProjectID == projectId { logRevision &+= 1 }
        processManager.appendLog(projectId: projectId, text: text)
        var state = runtimeStates[projectId] ?? .stopped
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        state.logs.append(contentsOf: lines)
        if state.logs.count > 200 {
            state.logs = Array(state.logs.suffix(200))
        }
        state.lastMessage = lines.last ?? state.lastMessage
        runtimeStates[projectId] = state
    }

    private func refreshSelectedLog() async {
        guard let id = selectedLogProjectID else { return }
        let revision = logRevision
        let url = processManager.logLocation(for: id)
        guard let lines = await logReader.lines(at: url), !Task.isCancelled, revision == logRevision,
              selectedLogProjectID == id, runtimeStates[id]?.logs != lines else { return }
        runtimeStates[id]?.logs = lines
    }

    private func scheduleProjectIdentities() {
        guard identityTask == nil else { return }
        let now = Date()
        let full = lastProjectIdentityRefresh.map { now.timeIntervalSince($0) >= projectIdentityRefreshInterval } ?? true
        let requested = projects.filter { full || projectIdentities[$0.id] == nil }
        guard !requested.isEmpty else { return }
        identityTask = Task { [weak self, projectInspector] in
            let result = await projectInspector.inspect(requested)
            guard let self, !Task.isCancelled else { return }
            self.identityTask = nil
            let current = Dictionary(uniqueKeysWithValues: self.projects.map { ($0.id, $0.path) })
            var next = self.projectIdentities
            for item in requested where current[item.id] == item.path {
                next[item.id] = result[item.id]
            }
            if next != self.projectIdentities { self.projectIdentities = next }
            if full { self.lastProjectIdentityRefresh = now }
            if self.projects.contains(where: { next[$0.id] == nil }) { self.scheduleProjectIdentities() }
        }
    }

    private func refreshReadinessStates(force: Bool = false) async {
        guard healthChecksEnabled else { return }
        let candidates = projects.filter { shouldCheckReadiness(for: $0) }
        await withTaskGroup(of: Void.self) { group in
            for (index, project) in candidates.enumerated() {
                if index >= 6 { await group.next() }
                guard !Task.isCancelled else { break }
                group.addTask { await self.checkReadiness(for: project, force: force) }
            }
        }
    }

    private func shouldCheckReadiness(for project: LocalProject) -> Bool {
        switch runtimeState(for: project).status {
        case .running, .warmingUp, .responseDelayed, .noResponse:
            return true
        case .stopped, .starting, .portBusy, .portMismatch, .noPort, .crashed:
            return false
        }
    }

    private func invalidateReadinessCheck(for projectID: UUID) {
        probes.removeValue(forKey: projectID)?.task.cancel()
        readinessCheckIDs.removeValue(forKey: projectID)
        lastReadinessCheckDates.removeValue(forKey: projectID)
        lastHealthStates.removeValue(forKey: projectID)
    }

    private func resetHealthStates() {
        // A dependency may still be awaiting the same request. Let it finish,
        // but never reuse that result when checks are enabled again.
        for id in readinessCheckIDs.keys { probes.removeValue(forKey: id) }
        readinessCheckIDs.removeAll()
        lastReadinessCheckDates.removeAll()
        lastHealthStates.removeAll()
        for project in projects {
            healthStates[project.id] = .unknown
            guard var state = runtimeStates[project.id] else { continue }
            state.readiness = ProjectReadinessState()
            if state.status == .warmingUp || state.status == .responseDelayed || state.status == .noResponse {
                state.status = .running
                state.lastMessage = "Listening on \(project.hostname):\(state.observedPort ?? project.port)"
            }
            runtimeStates[project.id] = state
            updateRestartProgress(for: project)
            openBrowserIfReady(for: project)
        }
        updateMenuBarTitle()
    }

    private func sharedProbe(_ project: LocalProject, pid: Int32?, birth: Date?) async -> HealthState {
        if let probe = probes[project.id], probe.endpoint == project.healthURL, probe.pid == pid, probe.birth == birth {
            return await probe.task.value
        }
        let id = UUID()
        let task = Task { [healthChecker] in await healthChecker.check(project) }
        probes[project.id] = (id, project.healthURL, pid, birth, task)
        defer { if probes[project.id]?.id == id { probes.removeValue(forKey: project.id) } }
        return await task.value
    }

    private func dependencyOwner(_ project: LocalProject) async throws -> DiscoveredPort? {
        let scan: Task<[DiscoveredPort], Error>
        if let pending = listenerScans[project.port] {
            scan = pending
        } else {
            scan = Task { [portScanner] in try await portScanner.listeners(on: project.port) }
            listenerScans[project.port] = scan
        }
        defer { if listenerScans[project.port] == scan { listenerScans.removeValue(forKey: project.port) } }
        let ports = try await scan.value
        try Task.checkCancellation()
        guard ports.count == 1, let port = ports.first, port.port == project.port,
              let birth = port.startedAt, ProcessTree.startDate(of: port.pid) == birth else { return nil }
        if let managed = processManager.projectId(containing: port.pid) {
            return managed == project.id ? port : nil
        }
        guard !processManager.isRunning(projectId: project.id),
              let owner = matchingProjectPortOwner(for: project), !owner.isManaged,
              owner.pid == port.pid, owner.startedAt == birth,
              let cwd = port.workingDirectory,
              URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path == project.folderURL.resolvingSymlinksInPath().path else { return nil }
        return port
    }

    func dependencyIsReady(_ project: LocalProject) async throws -> Bool {
        if [.crashed, .stopped, .portBusy, .portMismatch, .noPort].contains(runtimeState(for: project).status) {
            throw ProjectReliabilityError.message("\(project.displayName) did not open its port. Check its logs and port settings.")
        }
        guard let owner = try await dependencyOwner(project) else { return false }
        let health = await sharedProbe(project, pid: owner.pid, birth: owner.startedAt)
        try Task.checkCancellation()
        guard case .healthy = health, let current = try await dependencyOwner(project) else { return false }
        return current.pid == owner.pid && current.startedAt == owner.startedAt
    }

    func checkReadiness(for project: LocalProject, force: Bool = false) async {
        guard !Task.isCancelled, healthChecksEnabled,
              projects.contains(where: { $0.id == project.id && $0.healthURL == project.healthURL }),
              shouldCheckReadiness(for: project),
              readinessCheckIDs[project.id] == nil else { return }
        if !force, let lastCheck = lastReadinessCheckDates[project.id],
           Date().timeIntervalSince(lastCheck) < readinessCheckRefreshInterval {
            return
        }

        let checkID = UUID()
        readinessCheckIDs[project.id] = checkID
        lastReadinessCheckDates[project.id] = Date()
        if runtimeStates[project.id]?.readiness.startedAt == nil {
            runtimeStates[project.id]?.readiness.begin(at: Date())
        }
        if healthStates[project.id] == .unknown { healthStates[project.id] = .checking }
        defer {
            if readinessCheckIDs[project.id] == checkID {
                readinessCheckIDs.removeValue(forKey: project.id)
            }
        }
        let next = await sharedProbe(project, pid: runtimeStates[project.id]?.pid, birth: runtimeStates[project.id]?.processStartedAt)
        // Settings, a restart, or an endpoint edit can invalidate an in-flight result.
        guard !Task.isCancelled, healthChecksEnabled,
              readinessCheckIDs[project.id] == checkID,
              shouldCheckReadiness(for: project) else { return }
        applyReadinessState(next, for: project)

        let status = runtimeState(for: project).status
        if status == .warmingUp || status == .responseDelayed {
            if healthStates[project.id] != .checking { healthStates[project.id] = .checking }
            updateRestartProgress(for: project)
            return
        }
        let previous = lastHealthStates[project.id]
        if healthStates[project.id] != next { healthStates[project.id] = next }
        lastHealthStates[project.id] = next
        updateRestartProgress(for: project)
        notifyHealthChange(project: project, previous: previous, next: next)
    }

    private func applyReadinessState(_ health: HealthState, for project: LocalProject) {
        var state = runtimeStates[project.id] ?? .stopped
        guard let status = state.readiness.record(health, at: Date()) else { return }
        state.status = status
        switch status {
        case .running:
            state.lastMessage = "Listening on \(project.hostname):\(state.observedPort ?? project.port)"
        case .warmingUp:
            state.lastMessage = "Waiting for the first HTTP response."
        case .responseDelayed:
            state.lastMessage = "Response delayed. Checking again."
        case .noResponse:
            if case .unreachable(let message) = health {
                state.lastMessage = message
            }
        default:
            break
        }
        if runtimeStates[project.id] != state { runtimeStates[project.id] = state }
        openBrowserIfReady(for: project)
        updateMenuBarTitle()
    }

    private func notifyHealthChange(
        project: LocalProject,
        previous: HealthState?,
        next: HealthState
    ) {
        switch next {
        case .healthy:
            if previous == nil || previous == .checking || previous == .unknown {
                notificationService.notify(title: "\(project.displayName) is ready", body: "Listening on \(project.localAuthority)")
            }
        case .warning(let code, _):
            if case .warning(let oldCode, _) = previous, oldCode == code { return }
            notificationService.notify(title: "\(project.displayName) health warning", body: "Health check returned \(code).")
        case .unreachable(let message):
            if case .healthy = previous {
                notificationService.notify(title: "\(project.displayName) stopped responding", body: message)
            }
        case .unknown, .checking:
            break
        }
    }

    private func primaryProfileName(for kind: ProjectKind) -> String {
        switch kind {
        case .storybook:
            return "storybook"
        case .prisma:
            return "studio"
        case .supabase:
            return "supabase"
        default:
            return "dev"
        }
    }

    private func nextProfileName(for project: LocalProject) -> String {
        let siblings = projects.filter { $0.path == project.path && $0.name == project.name }
        return "profile \(siblings.count + 1)"
    }

    private func persistPortPreferences() {
        let pins = pinnedPortNames.reduce(into: [String: String]()) { result, item in
            result[String(item.key)] = item.value
        }
        defaults.set(pins, forKey: Self.pinnedPortsKey)
        defaults.set(Array(ignoredPorts).sorted(), forKey: Self.ignoredPortsKey)
    }

    private static func loadPinnedPorts(from defaults: UserDefaults) -> [Int: String] {
        guard let raw = defaults.dictionary(forKey: pinnedPortsKey) as? [String: String] else {
            return [:]
        }

        return raw.reduce(into: [Int: String]()) { result, item in
            if let port = Int(item.key) {
                result[port] = item.value
            }
        }
    }

    private static func loadIgnoredPorts(from defaults: UserDefaults) -> Set<Int> {
        let raw = defaults.array(forKey: ignoredPortsKey) as? [Int] ?? []
        return Set(raw)
    }

    private var orderedPinnedProjectIDs: [UUID] {
        projects
            .enumerated()
            .filter { $0.element.isQuickLaunchPinned }
            .sorted { lhs, rhs in
                let lhsOrder = lhs.element.quickLaunchOrder ?? .max
                let rhsOrder = rhs.element.quickLaunchOrder ?? .max
                if lhsOrder != rhsOrder {
                    return lhsOrder < rhsOrder
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element.id)
    }

    private func applyQuickLaunchPinOrder(_ pinnedIDs: [UUID]) {
        let orderByID = Dictionary(uniqueKeysWithValues: pinnedIDs.enumerated().map { ($0.element, $0.offset) })

        for index in projects.indices {
            if let order = orderByID[projects[index].id] {
                projects[index].isQuickLaunchPinned = true
                projects[index].quickLaunchOrder = order
            } else {
                projects[index].isQuickLaunchPinned = false
                projects[index].quickLaunchOrder = nil
            }
        }
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func localNetworkAddress() -> String {
        let addresses = Host.current().addresses
        return addresses.first { address in
            address.contains(".") && !address.hasPrefix("127.") && address != "0.0.0.0"
        } ?? "localhost"
    }

    private static let pinnedPortsKey = "pinnedPortNames"
    private static let ignoredPortsKey = "ignoredPorts"
}
