import Foundation

private struct RuntimeSessionSnapshot: Codable {
    let bootID: UUID?
    let startedAt: Date
    let processStartedAt: Date?
    let lastSeenRunningAt: Date?
    let pid: Int32?
    let observedPort: Int?
}

@MainActor
struct RuntimeSessionStore {
    private static let runtimeSessionsKey = "runtimeSessionsV1"
    let defaults: UserDefaults
    let bootSession: SystemBootSession

    func load() -> [UUID: ProjectRuntimeState] {
        Self.loadRuntimeSessions(from: defaults, boot: bootSession).mapValues(Self.runtimeState(from:))
    }

    func save(_ runtimeStates: [UUID: ProjectRuntimeState], projects: [LocalProject], preserveUnknown: Bool) {
        guard !projects.isEmpty || !preserveUnknown else { return }
        var snapshots = runtimeStates.reduce(into: [String: RuntimeSessionSnapshot]()) { result, item in
            guard let startedAt = item.value.startedAt else { return }
            result[item.key.uuidString] = RuntimeSessionSnapshot(
                bootID: bootSession.id,
                startedAt: startedAt,
                processStartedAt: item.value.processStartedAt,
                lastSeenRunningAt: item.value.lastSeenRunningAt,
                pid: item.value.pid,
                observedPort: item.value.observedPort
            )
        }

        if preserveUnknown {
            let knownIDs = Set(projects.map(\.id))
            for (id, snapshot) in Self.loadRuntimeSessions(from: defaults, boot: bootSession) where !knownIDs.contains(id) {
                snapshots[id.uuidString] = snapshot
            }
        }
        guard !snapshots.isEmpty else {
            if defaults.data(forKey: Self.runtimeSessionsKey) != nil { defaults.removeObject(forKey: Self.runtimeSessionsKey) }
            return
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys

        guard let data = try? encoder.encode(snapshots) else { return }
        if defaults.data(forKey: Self.runtimeSessionsKey) != data { defaults.set(data, forKey: Self.runtimeSessionsKey) }
    }

    private static func loadRuntimeSessions(from defaults: UserDefaults, boot: SystemBootSession) -> [UUID: RuntimeSessionSnapshot] {
        guard let data = defaults.data(forKey: runtimeSessionsKey) else {
            return [:]
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        guard let snapshots = try? decoder.decode([String: RuntimeSessionSnapshot].self, from: data) else {
            return [:]
        }

        return snapshots.reduce(into: [UUID: RuntimeSessionSnapshot]()) { result, item in
            guard let id = UUID(uuidString: item.key) else { return }
            if let savedID = item.value.bootID, let currentID = boot.id {
                guard savedID == currentID else { return }
            } else {
                // Older releases saved the session start without a boot identifier.
                guard let bootStart = boot.startedAt, item.value.startedAt >= bootStart else { return }
            }
            result[id] = item.value
        }
    }

    private static func runtimeState(from snapshot: RuntimeSessionSnapshot) -> ProjectRuntimeState {
        var state = ProjectRuntimeState.stopped
        state.pid = snapshot.pid
        state.startedAt = snapshot.startedAt
        state.processStartedAt = snapshot.processStartedAt
        state.lastSeenRunningAt = snapshot.lastSeenRunningAt
        state.observedPort = snapshot.observedPort
        return state
    }
}
