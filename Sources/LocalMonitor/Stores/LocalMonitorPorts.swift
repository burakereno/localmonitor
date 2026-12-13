import Foundation

struct PortIndex {
    var byProject: [UUID: [DiscoveredPort]] = [:]
    var byNumber: [Int: [DiscoveredPort]] = [:]
    var networkProjects = Set<UUID>()
    var externalCount = 0

    init(_ ports: [DiscoveredPort]) {
        for port in ports {
            byNumber[port.port, default: []].append(port)
            if let id = port.projectId {
                byProject[id, default: []].append(port)
                if port.listensOnAllInterfaces { networkProjects.insert(id) }
            }
            if !port.isIgnored, !port.isManaged, port.pinnedName != nil || !port.isSystemOrEmulatorPort {
                externalCount += 1
            }
        }
    }
}

extension LocalMonitorModel {
    var externalPorts: [DiscoveredPort] {
        primaryVisiblePorts
    }

    var visiblePorts: [DiscoveredPort] {
        discoveredPorts.filter { !$0.isIgnored }
    }

    var primaryVisiblePorts: [DiscoveredPort] {
        visiblePorts.filter { port in
            !port.isManaged && (port.pinnedName != nil || !port.isSystemOrEmulatorPort)
        }
    }

    var systemVisiblePorts: [DiscoveredPort] {
        visiblePorts.filter { port in
            !port.isManaged && port.pinnedName == nil && port.isSystemOrEmulatorPort
        }
    }

    var visiblePortGroups: [DiscoveredPortGroup] {
        Self.groupPorts(primaryVisiblePorts)
    }

    var systemPortGroups: [DiscoveredPortGroup] {
        Self.groupPorts(systemVisiblePorts)
    }

    var pinnedPorts: [DiscoveredPort] {
        visiblePorts.filter { $0.pinnedName != nil }
    }

    static func groupPorts(_ ports: [DiscoveredPort]) -> [DiscoveredPortGroup] {
        let grouped = Dictionary(grouping: ports, by: groupKey(for:))

        return grouped.compactMap { key, groupedPorts in
            guard let primary = primaryPort(in: groupedPorts) else { return nil }
            let sortedPorts = groupedPorts.sorted { lhs, rhs in
                if lhs.port == rhs.port { return lhs.pid < rhs.pid }
                return lhs.port < rhs.port
            }

            return DiscoveredPortGroup(
                key: key,
                title: primary.displayOwner,
                primaryPort: primary,
                ports: sortedPorts
            )
        }
        .sorted { lhs, rhs in
            if lhs.primaryPort.port == rhs.primaryPort.port {
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            return lhs.primaryPort.port < rhs.primaryPort.port
        }
    }

    func conflictOwner(for project: LocalProject) -> DiscoveredPort? {
        portIndex.byNumber[project.port]?.first { $0.projectId != project.id }
    }

    func matchingProjectPortOwner(for project: LocalProject) -> DiscoveredPort? {
        portIndex.byProject[project.id]?.first { $0.port == project.port }
    }

    func matchingProjectProcessOwner(for project: LocalProject) -> DiscoveredPort? {
        matchingProjectPortOwner(for: project) ?? portIndex.byProject[project.id]?.first
    }

    static func externalProcessToStop(for project: LocalProject, in ports: [DiscoveredPort]) -> DiscoveredPort? {
        let listeners = ports.filter { $0.projectId == project.id && !$0.isManaged }
        let candidates = listeners.filter { $0.port == project.port }
        guard Set(candidates.map(\.pid)).count == 1 else { return nil }
        return candidates.first
    }

    var projectsByFolder: [String: [LocalProject]] {
        Dictionary(grouping: projects) { $0.folderURL.resolvingSymlinksInPath().standardizedFileURL.path }
    }

    static func externalOwner(of listeners: [DiscoveredPort], byFolder: [String: [LocalProject]]) -> LocalProject? {
        guard let directory = listeners.first?.workingDirectory else { return nil }
        var folder = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL
        while true {
            if let profiles = byFolder[folder.path] {
                if profiles.count == 1 { return profiles[0] }
                let ports = Set(listeners.map(\.port))
                let matching = profiles.filter { ports.contains($0.port) }
                return matching.count == 1 ? matching[0] : nil
            }
            if folder.path == "/" { return nil }
            let parent = folder.deletingLastPathComponent()
            guard !parent.path.isEmpty, parent.path != folder.path else { return nil }
            folder = parent
        }
    }

    func annotate(_ ports: [DiscoveredPort], managedProjectIDsByPID: [Int32: UUID]) -> [DiscoveredPort] {
        let folders = projectsByFolder
        let projectsByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        let unmanaged = ports.filter { managedProjectIDsByPID[$0.pid] == nil }
        let managedIDs = Set(managedProjectIDsByPID.values)
        let externalOwners = Dictionary(grouping: unmanaged, by: \.pid).compactMapValues {
            listeners -> LocalProject? in
            guard let owner = Self.externalOwner(of: listeners, byFolder: folders),
                  !managedIDs.contains(owner.id) else { return nil }
            return owner
        }
        return ports.map { port in
            let managedID = managedProjectIDsByPID[port.pid]
            let project = managedID.flatMap { projectsByID[$0] } ?? externalOwners[port.pid]
            var copy = port
            copy.isManaged = managedID != nil
            copy.projectId = project?.id
            copy.projectName = project?.name
            return copy
        }
    }

    func applyPortPreferences(to ports: [DiscoveredPort]) -> [DiscoveredPort] {
        ports.map { port in
            var copy = port
            copy.pinnedName = pinnedPortNames[port.port]
            copy.isIgnored = ignoredPorts.contains(port.port) && copy.pinnedName == nil
            return copy
        }
    }
}

private extension LocalMonitorModel {
    static func groupKey(for port: DiscoveredPort) -> String {
        if let projectId = port.projectId {
            return "project-\(projectId.uuidString)"
        }

        if let pinnedName = port.pinnedName?.normalizedPortGroupToken {
            return "pin-\(pinnedName)"
        }

        if let inferredProjectName = port.inferredProjectName?.normalizedPortGroupToken {
            return "name-\(inferredProjectName)"
        }

        if let workingDirectory = port.workingDirectory?.normalizedPortGroupToken {
            return "cwd-\(workingDirectory)"
        }

        return "pid-\(port.pid)-\(port.command.normalizedPortGroupToken ?? port.command)"
    }

    static func primaryPort(in ports: [DiscoveredPort]) -> DiscoveredPort? {
        ports.min { lhs, rhs in
            let lhsScore = primaryScore(for: lhs)
            let rhsScore = primaryScore(for: rhs)

            if lhsScore == rhsScore {
                if lhs.port == rhs.port {
                    return lhs.pid < rhs.pid
                }
                return lhs.port < rhs.port
            }

            return lhsScore < rhsScore
        }
    }

    static func primaryScore(for port: DiscoveredPort) -> Int {
        var score = port.port

        if port.pinnedName != nil { score -= 10_000 }
        if port.isManaged { score -= 8_000 }
        if port.port == 3000 { score -= 5_000 }
        if (3000...3999).contains(port.port) { score -= 3_000 }
        if (5000...5999).contains(port.port) { score -= 2_000 }
        if port.safety == .normal { score -= 500 }
        if port.command.localizedCaseInsensitiveContains("node") { score -= 200 }
        if (port.commandLine ?? "").localizedCaseInsensitiveContains("next") { score -= 200 }

        return score
    }
}

private extension String {
    var normalizedPortGroupToken: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !trimmed.isEmpty else { return nil }
        return trimmed
            .replacingOccurrences(of: #"[^a-z0-9/_-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}
