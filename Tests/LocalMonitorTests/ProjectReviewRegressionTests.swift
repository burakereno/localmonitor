import Foundation
import XCTest
@testable import LocalMonitor

final class ProjectReviewRegressionTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.resolvingSymlinksInPath().standardizedFileURL
    }

    private func project(at folder: URL, port: Int) -> LocalProject {
        LocalProject(name: "fixture", path: folder.path, kind: .unknown, packageManager: .npm,
                     port: port, commandTemplate: "npm run dev", openAfterStart: false)
    }

    @MainActor
    func testAstroCachePreservesBuildOutput() async throws {
        let folder = try temporaryFolder()
        var site = project(at: folder, port: 5173)
        site.kind = .astro
        let output = folder.appendingPathComponent("dist/index.html")
        for path in ["dist", ".astro"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try Data([7]).write(to: output)
        let model = try model(with: [site], in: folder, scanner: EmptyScan())
        await model.cleanRestartProject(site)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".astro").path))
        XCTAssertEqual(try Data(contentsOf: output), Data([7]))
        await model.cleanRestartProject(site, includingBuildOutput: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    @MainActor
    func testSteadyListenerDoesNotRepublishItsHeartbeat() async throws {
        let folder = try temporaryFolder()
        let site = project(at: folder, port: 3900)
        let owner = DiscoveredPort(port: 3900, pid: 987654, command: "node", user: "test", endpoint: "*:3900",
                                   workingDirectory: folder.path, startedAt: Date().addingTimeInterval(-300),
                                   isIgnored: false, isManaged: false)
        let model = try model(with: [site], in: folder, scanner: FixedScan(ports: [owner]))
        defer { model.stop() }
        model.defaults.set(true, forKey: AppPreference.scanExternalPortsKey)
        await model.refresh()
        let seen = try XCTUnwrap(model.runtimeState(for: site).lastSeenRunningAt)
        var changes = 0
        let sub = model.objectWillChange.sink { changes += 1 }
        defer { sub.cancel() }
        for i in 1...5 { model.reconcileRunningStates(now: seen.addingTimeInterval(Double(i) * 10)) }
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(model.runtimeState(for: site).status, .running)
        XCTAssertEqual(model.runtimeState(for: site).startedAt, owner.startedAt)
        model.defaults.set(false, forKey: AppPreference.scanExternalPortsKey)
        await model.refresh()
        model.reconcileRunningStates(now: seen.addingTimeInterval(160))
        XCTAssertEqual(model.runtimeState(for: site).startedAt, owner.startedAt)
        model.reconcileRunningStates(now: seen.addingTimeInterval(171))
        XCTAssertNil(model.runtimeState(for: site).startedAt)
    }

    @MainActor
    func testSharedCacheHasOneMeasurementAndCleaningUpdatesBothProfiles() async throws {
        let folder = try temporaryFolder()
        var first = project(at: folder, port: 3900)
        var second = project(at: folder, port: 3901)
        first.kind = .nextjs
        second.kind = .nextjs
        let cache = folder.appendingPathComponent(".next")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 65_536).write(to: cache.appendingPathComponent("entry"))
        let model = try model(with: [first, second], in: folder, scanner: EmptyScan())
        defer { model.stop() }
        await model.refresh()
        for _ in 0..<100 where model.cacheStates[second.id] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let initial = try XCTUnwrap(model.cacheStates[first.id])
        XCTAssertGreaterThan(initial.bytes, 0)
        XCTAssertEqual(model.cacheStates[second.id], initial)
        await model.cleanRestartProject(first)
        XCTAssertEqual(model.cacheStates[first.id]?.bytes, 0)
        XCTAssertEqual(model.cacheStates[second.id]?.bytes, 0)
    }

    @MainActor
    func testCancelledRestartClearsProgressWhileCheckingForListeners() async throws {
        let folder = try temporaryFolder()
        let item = project(at: folder, port: 3911)
        let started = expectation(description: "restart checks listeners")
        let scanner = PausedPortScanner(started: [started])
        let model = try model(with: [item], in: folder, scanner: scanner)
        defer { model.stop() }
        let restart = Task { await model.restartProject(item) }
        await fulfillment(of: [started], timeout: 3)
        restart.cancel()
        await scanner.complete()
        await restart.value
        XCTAssertNil(model.cleanRestartStates[item.id])
        XCTAssertNil(model.maintenanceRequests[item.id])
        XCTAssertFalse(model.processManager.isRunning(projectId: item.id))
    }

    @MainActor
    func testStalePortConflictClearsOnNextSuccessfulScan() async throws {
        let folder = try temporaryFolder()
        let item = project(at: folder, port: 3912)
        let model = try model(with: [item], in: folder, scanner: EmptyScan())
        defer { model.stop() }
        model.setState(for: item.id, status: .portBusy, pid: 100, message: "Port busy")
        XCTAssertNil(model.runtimeState(for: item).pid)
        await model.refresh()
        XCTAssertEqual(model.runtimeState(for: item).status, .stopped)
        XCTAssertNil(model.runtimeState(for: item).pid)
    }

    @MainActor
    func testFailureDuringRestartReportsThePostLaunchScanError() async throws {
        let folder = try temporaryFolder()
        var site = project(at: folder, port: 3990)
        site.kind = .supabase
        site.commandTemplate = "exec /bin/sleep 20"
        let model = try model(with: [site], in: folder, scanner: FailureAfterMaintenanceCheck())
        defer { model.stopAllProjects() }
        await model.restartProject(site)
        XCTAssertTrue(model.processManager.isRunning(projectId: site.id))
        XCTAssertEqual(model.cleanRestartStates[site.id]?.phase, .failed)
        XCTAssertTrue(model.cleanRestartStates[site.id]?.message.contains("scan failed") == true)
    }

    @MainActor
    func testPortIndexTracksTheCurrentListenersAndStopsReportingRemovedOwners() async throws {
        let folder = try temporaryFolder()
        let item = project(at: folder, port: 3991)
        let owner = DiscoveredPort(port: 3991, pid: 987655, command: "node", user: "test", endpoint: "*:3991",
                                   workingDirectory: folder.path, isIgnored: false, isManaged: false)
        let model = try model(with: [item], in: folder, scanner: FixedScan(ports: [owner]))
        defer { model.stop() }
        model.defaults.set(true, forKey: AppPreference.scanExternalPortsKey)
        await model.refresh()
        XCTAssertEqual(model.matchingProjectPortOwner(for: item)?.pid, owner.pid)
        XCTAssertTrue(model.portIndex.networkProjects.contains(item.id))
        XCTAssertEqual(model.portIndex.externalCount, model.externalPorts.count)
        model.removeProject(item)
        XCTAssertNil(model.matchingProjectPortOwner(for: item))
        XCTAssertFalse(model.portIndex.networkProjects.contains(item.id))
        XCTAssertEqual(model.conflictOwner(for: item)?.pid, owner.pid)
    }

    func testHealthURLPreservesEscapes() throws {
        var site = project(at: try temporaryFolder(), port: 3100)
        site.healthPath = "/health%2Fready?key=a%26b%3Dc%2Bd"
        XCTAssertEqual(site.healthURL?.absoluteString, "http://localhost:3100" + site.healthPath)
    }

    @MainActor
    func testQueuedGroupReadsTheLatestCommandAndMembership() async throws {
        let folder = try temporaryFolder()
        var first = project(at: folder, port: 3111)
        var second = project(at: folder, port: 3112)
        var removed = project(at: folder, port: 3113)
        first.kind = .supabase
        first.commandTemplate = "/bin/sleep 8"
        second.kind = .supabase
        second.commandTemplate = "echo OLD > marker"
        removed.kind = .supabase
        removed.commandTemplate = "touch unwanted"
        let model = try model(with: [first, second, removed], in: folder, scanner: EmptyScan())
        defer { model.stopAllProjects() }
        model.addWorkspaceGroup()
        let group = try XCTUnwrap(model.groups.first)
        for item in [first, second, removed] { model.toggleProject(item, in: group, enabled: true) }
        let current = try XCTUnwrap(model.groups.first)
        let start = Task { await model.startGroup(current) }
        for _ in 0..<100 where model.runtimeState(for: first).status != .starting {
            try await Task.sleep(for: .milliseconds(20))
        }
        model.updateCommandTemplate(for: second, command: "echo NEW > marker")
        model.toggleProject(removed, in: group, enabled: false)
        await start.value
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("marker"), encoding: .utf8), "NEW\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("unwanted").path))
    }

    func testRequiredKeysHavePriorityAndDependencyLimitCountsVisitedProjects() async throws {
        let folder = try temporaryFolder()
        var web = project(at: folder, port: 4200)
        web.reliability.requiredEnvironmentKeys = ["PORT"]
        let examples = (0..<256).map { "A\($0)=" }.joined(separator: "\n")
        try examples.write(to: folder.appendingPathComponent(".env.example"), atomically: true, encoding: .utf8)
        let presence = try await ProjectEnvironmentChecker().shellPresence(for: web)
        XCTAssertEqual(presence["PORT"], true)
        let library = (0..<129).map { project(at: folder, port: 4300 + $0) }
        web.reliability.dependencyProjectIDs = [library[0].id]
        XCTAssertEqual(try ProjectDependencyGraph.order(for: web, projects: library + [web]).map(\.id), [library[0].id, web.id])
    }

    @MainActor
    func testRestoredExitIsReportedOnceWithoutInventingAnExitCode() async throws {
        let folder = try temporaryFolder()
        var item = project(at: folder, port: 3888)
        item.kind = .supabase
        item.autoRestart = true
        item.commandTemplate = "/bin/sleep 0.8 && exit 3"
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProjectStore(storageDirectoryURL: folder)
        store.save(.init(projects: [item]))
        let logs = folder.appendingPathComponent("logs")
        var old: ProjectProcessManager? = ProjectProcessManager(userDefaults: defaults, storageDirectoryURL: logs)
        try await old?.start(project: item)
        old = nil
        let manager = ProjectProcessManager(userDefaults: defaults, storageDirectoryURL: logs)
        let model = LocalMonitorModel(store: store, portScanner: EmptyScan(), healthChecksEnabled: false,
                                      notificationService: NotificationService(isEnabled: { false }),
                                      processManager: manager, userDefaults: defaults)
        defer { model.stopAllProjects() }
        XCTAssertTrue(manager.isRunning(projectId: item.id))
        try await Task.sleep(for: .seconds(1.2))
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(model.runtimeState(for: item).status, .crashed)
        XCTAssertEqual(model.failureHistory[item.id]?.count, 1)
        XCTAssertNil(model.failureHistory[item.id]?.last?.exitCode)
        XCTAssertNotNil(model.automaticRestartTasks[item.id])
    }

    func testDiagnosisStartsAtLatestLaunchMarker() {
        let logs = ["EADDRINUSE", "[Local Monitor] Starting app on localhost:3000"]
        XCTAssertEqual(ProjectFailureDiagnosis.classify(logs: logs + ["Cannot find module"], exitCode: 1).kind, .dependencies)
        XCTAssertEqual(ProjectFailureDiagnosis.classify(logs: logs, exitCode: 1).kind, .unknown)
    }

    @MainActor
    func testLogPermissionsRotationDuringScanFailureAndClear() async throws {
        let folder = try temporaryFolder()
        var item = project(at: folder, port: 5678)
        item.kind = .supabase
        let writer = "import sys; [sys.stdout.write('A' * 65535 + '\\n') for _ in range(176)]"
        item.commandTemplate = "/usr/bin/python3 -c \(ProjectNodeRuntime.quote(writer))"
        let model = try model(with: [item], in: folder, scanner: FailedPortScan())
        let manager = model.processManager
        try await manager.start(project: item)
        let log = manager.logURL(for: item.id)
        let archive = log.deletingPathExtension().appendingPathExtension("previous.log")
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try mode(log), 0o600)
        XCTAssertEqual(try mode(log.deletingLastPathComponent()), 0o700)
        for _ in 0..<100 where manager.isRunning(projectId: item.id) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let before = try Data(contentsOf: log)
        XCTAssertGreaterThanOrEqual(before.count, 176 * 65_536)
        await model.refresh()
        XCTAssertEqual(try mode(archive), 0o600)
        let archived = try Data(contentsOf: archive)
        XCTAssertEqual(archived, before)
        XCTAssertEqual(archived.split(separator: 10).filter { $0.count == 65_535 }.count, 176)
        XCTAssertEqual(try Data(contentsOf: log).count, 0)
        manager.appendLog(projectId: item.id, text: "another line")
        model.clearLogs(for: item, includingArchive: false)
        XCTAssertEqual(try Data(contentsOf: archive), archived)
        model.clearLogs(for: item)
        XCTAssertTrue(try Data(contentsOf: log).isEmpty)
        XCTAssertTrue(try Data(contentsOf: archive).isEmpty)
    }

    func testLogCopyMasksCommonSecrets() {
        let logs = "Authorization: Bearer hide1\nDATABASE_URL=postgres://user:hide2@localhost/app\nAPI_KEY=hide3\nok"
        let copy = LogRedaction.redact(logs)
        XCTAssertFalse(copy.contains("hide"))
        XCTAssertTrue(copy.contains("localhost/app"))
        XCTAssertTrue(copy.hasSuffix("ok"))
    }

    func testAlertStreakDoesNotCrossSessionsGapsOrRapidRefreshes() {
        var state = ProjectResourceState()
        let start = Date()
        func record(_ second: TimeInterval) {
            _ = state.record(.init(date: start.addingTimeInterval(second), cpuPercent: 400,
                                   memoryBytes: 1024, processCount: 1), settings: .init())
        }
        state.beginSession([9: start])
        record(0)
        record(15)
        state.beginSession([:])
        state.beginSession([9: start.addingTimeInterval(25)])
        record(30)
        record(31)
        record(32)
        XCTAssertNil(state.warning)
        record(45)
        record(3600)
        XCTAssertNil(state.warning)
        record(3615)
        record(3630)
        XCTAssertNotNil(state.warning)
        XCTAssertEqual(state.samples.count, 7)
    }

    @MainActor
    func testCrashRecoveryOnDifferentPortAndRemovalNeverStopsExternalOwner() async throws {
        let folder = try temporaryFolder()
        let item = project(at: folder, port: 3200)
        let listener = DiscoveredPort(port: 3201, pid: 4321, command: "node", user: "test", endpoint: "*:3201",
                                      workingDirectory: folder.path, isIgnored: false, isManaged: false)
        let model = try model(with: [item], in: folder, scanner: FixedScan(ports: [listener]))
        model.defaults.set(true, forKey: AppPreference.scanExternalPortsKey)
        model.setState(for: item.id, status: .crashed, message: "Previous crash")
        await model.refresh()
        XCTAssertEqual(model.runtimeState(for: item).status, .portMismatch)
        XCTAssertEqual(model.runtimeState(for: item).lastFailure, "Previous crash")
        model.confirmExternalStop = { _ in XCTFail("Removal must not request a stop"); return false }
        model.removeProject(item)
        XCTAssertTrue(model.projects.isEmpty)
        XCTAssertNil(model.discoveredPorts.first?.projectId)
        XCTAssertEqual(model.discoveredPorts.first?.pid, listener.pid)
    }

    @MainActor
    func testRequirementResultsExpireAndNoOpLaunchSettingsDoNotPublish() async throws {
        let folder = try temporaryFolder()
        var item = project(at: folder, port: 3500)
        item.kind = .supabase
        let model = try model(with: [item], in: folder, scanner: EmptyScan())
        defer { model.stop() }
        var changes = 0
        let subscription = model.$projects.dropFirst().sink { _ in changes += 1 }
        defer { subscription.cancel() }
        model.saveLaunchSettings(for: item, command: item.commandTemplate, hostname: item.hostname, healthPath: item.healthPath)
        XCTAssertEqual(changes, 0)
        await model.checkRequirements(for: item)
        XCTAssertNotNil(model.preflightResults[item.id])
        var requirements = item.reliability
        requirements.requiredEnvironmentKeys = ["LOCAL_MONITOR_MISSING_TEST_KEY"]
        model.updateReliability(for: item, settings: requirements)
        XCTAssertNil(model.preflightResults[item.id])
        XCTAssertEqual(changes, 1)
        model.saveLaunchSettings(for: item, command: "echo test", hostname: "test.localhost", healthPath: "/health")
        XCTAssertEqual(changes, 2)
    }

    func testHTTPRedirectPolicyAndDevelopmentStorage() {
        let url = URL(string: "http://localhost:3000")
        XCTAssertTrue(ProjectHTTP.sameOrigin(url, URL(string: "http://localhost:3000/ok")))
        XCTAssertFalse(ProjectHTTP.sameOrigin(url, URL(string: "http://localhost:3001")))
        XCTAssertFalse(ProjectHTTP.sameOrigin(url, URL(string: "https://cdn.example.org")))
        XCTAssertEqual(AppStoragePaths.directoryName(for: "dev.local.LocalMonitor"), "Local Monitor")
        XCTAssertNotEqual(AppStoragePaths.directoryName(for: "dev.local.LocalMonitor.local"), "Local Monitor")
    }

    @MainActor
    func testIdleRefreshPublicationCountIsIndependentOfLibrarySize() async throws {
        let folder = try temporaryFolder()
        let items = (0..<30).map { project(at: folder.appendingPathComponent("app\($0)"), port: 3900 + $0) }
        for item in items { try FileManager.default.createDirectory(at: item.folderURL, withIntermediateDirectories: true) }
        let model = try model(with: items, in: folder, scanner: EmptyScan())
        defer { model.stop() }
        let clock = ContinuousClock()
        let first = await clock.measure { await model.refresh() }
        for _ in 0..<100 where model.projectIdentities.count != items.count {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.projectIdentities.count, items.count)
        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        let idle = await clock.measure { await model.refresh() }
        print("Refresh for 30 projects, first \(first), idle \(idle), idle updates \(changes)")
        XCTAssertEqual(changes, 0)
    }

    @MainActor
    func testMissingDependencyShowsRecoveryWithoutEchoingTheLaunchCommand() async throws {
        let folder = try temporaryFolder()
        var web = project(at: folder, port: 4155)
        web.commandTemplate = "PRIVATE_VALUE=example npm run dev"
        web.reliability.dependencyProjectIDs = [UUID()]
        let model = try model(with: [web], in: folder, scanner: EmptyScan())
        await model.startProject(web)
        let state = model.runtimeState(for: web)
        XCTAssertEqual(state.status, .crashed)
        let failure = try XCTUnwrap(state.lastFailure)
        XCTAssertTrue(failure.contains("Project Settings"))
        XCTAssertFalse(failure.contains("PRIVATE_VALUE"))
    }

    func testServerRetryIntervalAppliesOnlyToTheRespondingSite() async throws {
        let retry = ServerRetryDates()
        let url = try XCTUnwrap(URL(string: "http://localhost:3265"))
        let request = ProjectFaviconLoader.request(for: url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                                                     headerFields: ["Retry-After": "60"]))
        await retry.record(response, for: request)
        let blocked = await retry.canRequest(request)
        let other = await retry.canRequest(ProjectFaviconLoader.request(for: try XCTUnwrap(URL(string: "http://localhost:3266"))))
        XCTAssertFalse(blocked)
        XCTAssertTrue(other)
    }

    func testRecoveryPreservesTheOriginalAndKeepsValidProjectsAndGroups() throws {
        let directory = try temporaryFolder()
        let url = directory.appendingPathComponent("projects.json")
        let store = ProjectStore(storageDirectoryURL: directory)
        let project = project(at: directory, port: 3000)
        let group = WorkspaceGroup(name: "work", projectIDs: [project.id])
        store.save(ProjectLibrary(projects: [project], groups: [group]))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let goodRow = try XCTUnwrap((json["projects"] as? [[String: Any]])?.first)
        var corrupted = json
        var invalidPort = goodRow
        invalidPort["id"] = UUID().uuidString
        invalidPort["port"] = 70_000
        corrupted["projects"] = [goodRow, ["port": "bad"], NSNull(), goodRow, invalidPort] as [Any]
        let bytes = try JSONSerialization.data(withJSONObject: corrupted)
        try bytes.write(to: url)
        let recovered = store.load()
        XCTAssertEqual(recovered.projects.map(\.id), [project.id])
        XCTAssertEqual(recovered.groups, [group])
        XCTAssertNotNil(store.loadIssue)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        _ = store.load()
        store.save(recovered)
        let backups = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("projects-recovery-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), bytes)
        XCTAssertEqual(store.load(), recovered)
        XCTAssertNil(store.loadIssue)
    }

    func testCacheCleanRejectsAnExternalSymlinkBeforeRemovingAnyCache() throws {
        let root = try temporaryFolder()
        let outside = try temporaryFolder()
        let astro = root.appendingPathComponent(".astro")
        let vite = outside.appendingPathComponent(".vite")
        let files = FileManager.default
        try files.createDirectory(at: astro, withIntermediateDirectories: false)
        try files.createDirectory(at: vite, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: root.appendingPathComponent("node_modules"), withDestinationURL: outside)
        XCTAssertThrowsError(try ProjectCacheCleaner.remove(relativePaths: [".astro", "node_modules/.vite"], in: root))
        XCTAssertTrue(files.fileExists(atPath: astro.path))
        XCTAssertTrue(files.fileExists(atPath: vite.path))
    }

    func testCacheCleanRemovesOnlyExistingCacheEntries() throws {
        let folder = try temporaryFolder()
        let name = "node_modules/.vite"
        let cache = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data([1]).write(to: cache.appendingPathComponent("cached"))
        XCTAssertEqual(try ProjectCacheCleaner.remove(relativePaths: [".astro", name], in: folder), [name])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.deletingLastPathComponent().path))
    }

    @MainActor
    func testOneListenerProcessHasAtMostOneOwnerAcrossNestedAndSharedFolders() throws {
        let root = try temporaryFolder()
        let app = root.appendingPathComponent("apps/site", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let parent = project(at: root, port: 3000)
        let site = project(at: app, port: 3001)
        let storybook = project(at: app, port: 6006)
        let folders = [root.path: [parent], app.path: [site, storybook]]
        func listener(_ port: Int) -> DiscoveredPort {
            DiscoveredPort(port: port, pid: 500, command: "node", user: "fixture", endpoint: "*:\(port)",
                           workingDirectory: app.path, isIgnored: false, isManaged: false)
        }
        XCTAssertEqual(LocalMonitorModel.externalOwner(of: [listener(3001), listener(9000)], byFolder: folders)?.id, site.id)
        XCTAssertNil(LocalMonitorModel.externalOwner(of: [listener(3001), listener(6006)], byFolder: folders))
        XCTAssertNil(LocalMonitorModel.externalOwner(of: [listener(3000)], byFolder: folders))
        XCTAssertEqual(LocalMonitorModel.externalOwner(of: [listener(9000)], byFolder: [root.path: [parent]])?.id, parent.id)
    }

    @MainActor
    func testStopRequiresOneExternalProcessEvenIfSeveralUseTheSameProjectFolder() throws {
        let project = project(at: try temporaryFolder(), port: 3000)
        func listener(_ pid: Int32, _ port: Int) -> DiscoveredPort {
            DiscoveredPort(port: port, pid: pid, command: "node", user: "test", endpoint: "*:\(port)",
                           isIgnored: false, isManaged: false, projectId: project.id)
        }
        let auxiliary = [listener(21, 8080), listener(22, 9000)]
        XCTAssertNil(LocalMonitorModel.externalProcessToStop(for: project, in: auxiliary))
        XCTAssertNil(LocalMonitorModel.externalProcessToStop(for: project, in: [listener(24, 5432)]))
        XCTAssertEqual(LocalMonitorModel.externalProcessToStop(for: project, in: auxiliary + [listener(23, 3000)])?.pid, 23)
        XCTAssertNil(LocalMonitorModel.externalProcessToStop(for: project, in: [listener(23, 3000), listener(24, 3000)]))
    }

    @MainActor
    func testFailedPortScanLeavesTheCacheIntactAndReportsMaintenanceFailure() async throws {
        let folder = try temporaryFolder()
        var site = project(at: folder, port: 3000)
        site.kind = .nextjs
        let cache = folder.appendingPathComponent(".next")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let model = try model(with: [site], in: folder, scanner: FailedPortScan())
        await model.cleanRestartProject(site)
        XCTAssertEqual(model.cleanRestartStates[site.id]?.phase, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertNotNil(model.lastError)
        await model.restartProject(site)
        XCTAssertEqual(model.cleanRestartStates[site.id]?.phase, .failed)
        XCTAssertFalse(model.processManager.isRunning(projectId: site.id))
    }

    @MainActor
    func testRefreshKeepsSessionMetadataWhenTheLibraryCannotBeDecoded() async throws {
        let folder = try temporaryFolder()
        let store = ProjectStore(storageDirectoryURL: folder)
        try Data("broken".utf8).write(to: folder.appendingPathComponent("projects.json"))
        let suite = "RecoveredSessions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID().uuidString
        let saved = try JSONSerialization.data(withJSONObject: [id: ["startedAt": "2026-11-19T09:00:00Z", "pid": 1234]])
        defaults.set(saved, forKey: "runtimeSessionsV1")
        let model = LocalMonitorModel(store: store, portScanner: FailedPortScan(), userDefaults: defaults)
        await model.refresh()
        XCTAssertEqual(defaults.data(forKey: "runtimeSessionsV1"), saved)
    }

    @MainActor
    func testHiddenSiblingListenerBlocksSharedCacheCleanup() async throws {
        let folder = try temporaryFolder()
        var site = project(at: folder, port: 3000)
        site.kind = .nextjs
        let sibling = project(at: folder, port: 6006)
        let owner = DiscoveredPort(port: 6006, pid: 42, command: "node", user: "test", endpoint: "*:6006",
                                   workingDirectory: folder.path, isIgnored: false, isManaged: false)
        let model = try model(with: [site, sibling], in: folder, scanner: HiddenListener(port: owner))
        let cache = folder.appendingPathComponent(".next")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        await model.cleanRestartProject(site)
        XCTAssertTrue(model.discoveredPorts.isEmpty)
        XCTAssertEqual(model.cleanRestartStates[site.id]?.phase, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
    }

    @MainActor
    func testRefreshReturnsAfterItsOwnScanWhileTheNextOneIsInFlight() async throws {
        let firstStarted = expectation(description: "first scan started")
        let secondStarted = expectation(description: "second scan started")
        let scanner = PausedPortScanner(started: [firstStarted, secondStarted])
        let model = try model(with: [], in: temporaryFolder(), scanner: scanner)
        let firstDone = expectation(description: "first refresh returned")
        let first = Task { await model.refresh(); firstDone.fulfill() }
        await fulfillment(of: [firstStarted], timeout: 3)
        let queued = expectation(description: "second request submitted")
        let second = Task { queued.fulfill(); await model.refresh() }
        await fulfillment(of: [queued], timeout: 3)
        await scanner.complete()
        await fulfillment(of: [secondStarted, firstDone], timeout: 3)
        await scanner.complete()
        await first.value
        await second.value
        XCTAssertFalse(model.isRefreshing)
    }

    func testLogRotationPreservesPreviousArchiveAndIgnoresSymlinks() async throws {
        let folder = try temporaryFolder()
        let log = folder.appendingPathComponent("project.log")
        let previous = folder.appendingPathComponent("project.previous.log")
        let other = folder.appendingPathComponent("other.log")
        let original = Data("older archive".utf8)
        try original.write(to: previous)
        try Data([7]).write(to: other)
        let handle = try FileHandle(forWritingTo: other)
        let length = ProjectProcessManager.maximumLogBytes + 1
        try handle.truncate(atOffset: length)
        try handle.close()
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: other)
        let reader = ProjectLogReader()
        await reader.rotateLargeLogs(at: [log])
        XCTAssertEqual(try Data(contentsOf: previous), original)
        XCTAssertEqual(try other.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int(length))
        try FileManager.default.removeItem(at: log)
        try FileManager.default.moveItem(at: other, to: log)
        await reader.rotateLargeLogs(at: [log])
        XCTAssertEqual(try previous.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int(length))
        XCTAssertEqual(try log.resourceValues(forKeys: [.fileSizeKey]).fileSize, 0)
    }

    @MainActor
    private func model(with projects: [LocalProject], in folder: URL, scanner: any PortScanning) throws -> LocalMonitorModel {
        let suite = "ProjectReviewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: AppPreference.scanExternalPortsKey)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ProjectStore(storageDirectoryURL: folder.appendingPathComponent("store"))
        store.save(.init(projects: projects))
        return LocalMonitorModel(store: store, portScanner: scanner, healthChecksEnabled: false,
                                 notificationService: NotificationService(isEnabled: { false }), userDefaults: defaults)
    }

    @MainActor
    func testPortAllocationWrapsAndReportsExhaustion() {
        XCTAssertEqual(LocalMonitorModel.availablePort(startingAt: 65_535, excluding: [65_535, 1024]), 1025)
        XCTAssertEqual(LocalMonitorModel.availablePort(startingAt: 65_536, excluding: []), 1024)
        XCTAssertNil(LocalMonitorModel.availablePort(startingAt: 3000, excluding: Set(1024...65_535)))
    }
}

private struct FailureAfterMaintenanceCheck: PortScanning {
    func scan(pids: Set<Int32>?, requireComplete: Bool) async throws -> [DiscoveredPort] {
        if requireComplete { return [] }
        throw PortScannerError.lsofFailed("Post-launch scan failed")
    }
}

private struct FailedPortScan: PortScanning {
    func scan(pids: Set<Int32>?, requireComplete: Bool) async throws -> [DiscoveredPort] {
        throw PortScannerError.lsofFailed("Test scan failed")
    }
}

private struct HiddenListener: PortScanning {
    let port: DiscoveredPort
    func scan(pids: Set<Int32>?, requireComplete: Bool) async throws -> [DiscoveredPort] {
        pids == nil && requireComplete ? [port] : []
    }
}

private actor PausedPortScanner: PortScanning {
    let started: [XCTestExpectation]
    var call = 0
    var gate: CheckedContinuation<Void, Never>?
    init(started: [XCTestExpectation]) { self.started = started }

    func scan(pids: Set<Int32>?, requireComplete: Bool) async throws -> [DiscoveredPort] {
        await withCheckedContinuation { continuation in
            gate = continuation
            started[call].fulfill()
            call += 1
        }
        return []
    }

    func complete() {
        gate?.resume()
        gate = nil
    }
}

private struct EmptyScan: PortScanning {
    func scan(pids: Set<Int32>?, requireComplete: Bool) async throws -> [DiscoveredPort] { [] }
}

private struct FixedScan: PortScanning {
    let ports: [DiscoveredPort]
    func scan(pids: Set<Int32>?, requireComplete: Bool) async throws -> [DiscoveredPort] { ports }
}
