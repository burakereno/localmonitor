import Foundation
import Testing
@testable import LocalMonitor

struct ProjectServiceDependencyTests {
    @Test func ordersSharedDependenciesOnceAndRejectsCyclesAndRemovedProjects() throws {
        let fixture = try ReliabilityFixture(); defer { fixture.cleanup() }
        let database = fixture.project()
        var api = fixture.project(), frontend = fixture.project()
        api.reliability.dependencyProjectIDs = [database.id]
        frontend.reliability.dependencyProjectIDs = [api.id, database.id]
        let ordered = try ProjectDependencyGraph.order(for: frontend, projects: [frontend, api, database])
        #expect(ordered.map(\.id) == [database.id, api.id, frontend.id])
        api.reliability.dependencyProjectIDs = [frontend.id]
        #expect(throws: ProjectReliabilityError.self) { try ProjectDependencyGraph.order(for: frontend, projects: [frontend, api, database]) }
        #expect(throws: ProjectReliabilityError.self) { try ProjectDependencyGraph.order(for: frontend, projects: [frontend]) }
    }

    @Test @MainActor func waitsForActualReadinessAndHasADeadline() async throws {
        var now = ContinuousClock.now
        var delays: [Duration] = []
        var attempts = 0
        try await ProjectDependencyGraph.waitUntilReady(timeout: 5, now: { now }, sleep: { delay in
            delays.append(delay)
            now = now.advanced(by: delay)
        }) {
            attempts += 1
            return attempts >= 3
        }
        #expect(attempts == 3)
        #expect(delays == [.seconds(1), .seconds(1)])

        attempts = 0
        delays = []
        do {
            try await ProjectDependencyGraph.waitUntilReady(timeout: 2.5, now: { now }, sleep: { delay in
                delays.append(delay)
                now = now.advanced(by: delay)
            }) {
                attempts += 1
                return false
            }
            Issue.record("The dependency never became ready")
        } catch is ProjectReliabilityError {
            #expect(attempts == 3)
            #expect(delays == [.seconds(1), .seconds(1), .milliseconds(500)])
        }
    }

    @Test @MainActor func aLateHealthyReplyDoesNotStartTheDependentProject() async throws {
        var now = ContinuousClock.now
        do {
            try await ProjectDependencyGraph.waitUntilReady(now: { now }, sleep: { _ in
                Issue.record("The deadline has already passed")
            }) {
                now = now.advanced(by: .seconds(61))
                return true
            }
            Issue.record("A late response cannot satisfy the readiness check")
        } catch let ProjectReliabilityError.message(message) {
            #expect(message.contains("60 seconds"))
        }
    }

    @Test func readinessWaitCanBeCancelled() async throws {
        let task = Task { try await ProjectDependencyGraph.waitUntilReady(timeout: 30, interval: .milliseconds(10)) { false } }
        try await Task.sleep(for: .milliseconds(20)); task.cancel()
        do { try await task.value; Issue.record("Expected cancellation") }
        catch is CancellationError { #expect(task.isCancelled) }
    }

    @Test func composeRequiresDeclaredHealthyServices() throws {
        let good = Data(#"{"services":{"db":{"healthcheck":{"test":["CMD","pg_isready"]}},"redis":{}}}"#.utf8)
        try ProjectComposeServices().validate(configuration: good, services: ["db"])
        #expect(throws: ProjectReliabilityError.self) { try ProjectComposeServices().validate(configuration: good, services: ["redis"]) }
        #expect(throws: ProjectReliabilityError.self) { try ProjectComposeServices().validate(configuration: good, services: ["missing"]) }
        let disabled = Data(#"{"services":{"db":{"healthcheck":{"disable":true,"test":["NONE"]}}}}"#.utf8)
        #expect(throws: ProjectReliabilityError.self) { try ProjectComposeServices().validate(configuration: disabled, services: ["db"]) }
    }

    @Test(arguments: [true, false]) @MainActor func startsBackendAndWaitsForReadinessBeforeFrontend(listens: Bool) async throws {
        let fixture = try ReliabilityFixture(); defer { fixture.cleanup() }
        try fixture.write("api/package.json", "{}")
        try fixture.write("web/package.json", "{}")
        let ready = fixture.root.appendingPathComponent("api-ready")
        var api = fixture.project(), web = fixture.project()
        api.name = "api"; api.kind = .supabase; api.path = fixture.root.appendingPathComponent("api").path
        web.name = "web"; web.kind = .supabase; web.path = fixture.root.appendingPathComponent("web").path
        let occupied = Set(try await PortScanner().scan().map(\.port))
        api.port = try #require((53000...55000).first { !occupied.contains($0) })
        web.port = api.port + 1
        let action = listens
            ? "http.server.HTTPServer(('127.0.0.1', \(api.port)), http.server.SimpleHTTPRequestHandler).serve_forever()"
            : "time.sleep(1)"
        let script = "import time,pathlib,http.server;time.sleep(1.5);pathlib.Path(\(String(reflecting: ready.path))).touch();\(action)"
        api.commandTemplate = "/usr/bin/python3 -u -c \(ProjectNodeRuntime.quote(script))"
        web.commandTemplate = "if [ -f \(ProjectNodeRuntime.quote(ready.path)) ]; then echo FRONT_READY; else exit 13; fi"
        web.reliability.dependencyProjectIDs = [api.id]
        let store = ProjectStore(storageDirectoryURL: fixture.root.appendingPathComponent("projects"))
        store.save(.init(projects: [web, api]))
        let suite = "ServiceOrder-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        let manager = ProjectProcessManager(userDefaults: defaults, storageDirectoryURL: fixture.root.appendingPathComponent("logs"))
        let model = LocalMonitorModel(store: store, healthChecker: listens ? HealthChecker() as any HealthChecking : MarkerHealth(ready: ready), healthChecksEnabled: false,
                                      processManager: manager, userDefaults: defaults)
        defer { model.stopAllProjects() }
        await model.startProject(web)
        #expect(FileManager.default.fileExists(atPath: ready.path))
        #expect(manager.logLines(for: web.id).contains("FRONT_READY") == listens)
        #expect(manager.isRunning(projectId: api.id) == listens)
        if !listens { #expect(model.runtimeState(for: web).status == .crashed) }
    }
}

private struct MarkerHealth: HealthChecking {
    let ready: URL
    func check(_ project: LocalProject) async -> HealthState {
        FileManager.default.fileExists(atPath: ready.path) ? .healthy(code: 200, milliseconds: 1) : .unreachable("Preparing")
    }
}
