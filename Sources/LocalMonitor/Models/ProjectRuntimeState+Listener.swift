import Foundation

extension ProjectRuntimeState {
    /// Returns true when the old HTTP result belongs to a different listener.
    mutating func observe(_ owner: DiscoveredPort, for project: LocalProject, checkHTTP: Bool, now: Date) -> Bool {
        let changed = pid != owner.pid || observedPort != owner.port
            || (processStartedAt != nil && owner.startedAt != nil && processStartedAt != owner.startedAt)
        let mismatch = owner.port != project.port
        if changed || mismatch { readiness = ProjectReadinessState() }
        syncSession(with: owner, now: now)
        ownership = owner.isManaged ? .managed : .external
        pid = owner.pid
        observedPort = owner.port

        if mismatch {
            status = .portMismatch
            lastMessage = "Expected \(project.port), running on \(owner.port)."
        } else if checkHTTP, readiness.startedAt == nil {
            readiness.begin(at: now)
            status = .warmingUp
            lastMessage = "Waiting for the first HTTP response."
        } else if !checkHTTP || ![.warmingUp, .responseDelayed, .noResponse].contains(status) {
            status = .running
            lastMessage = "Listening on \(project.localAuthority)"
        }
        return changed || mismatch
    }
}
