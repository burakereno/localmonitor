import Foundation

extension LocalMonitorModel {
    func startProject(_ input: LocalProject, recordsUsage: Bool = true,
                      withDependencies: Bool = true, prechecked: PreflightResult? = nil) async {
        guard let project = projects.first(where: { $0.id == input.id }), !Task.isCancelled else { return }
        stopVerificationTasks.removeValue(forKey: project.id)?.cancel()
        if recordsUsage {
            clearMaintenanceFailure(for: project.id)
            resetAutomaticRestarts(for: project.id)
            recordProjectUse(project)
        }

        if isInstallingDependencies(for: project) || isInstallingNode(for: project)
            || cleaningFolders.contains(project.folderURL.resolvingSymlinksInPath().standardizedFileURL.path) { return }

        let state = runtimeState(for: project)
        guard [.crashed, .stopped, .portBusy].contains(state.status) else { return }

        if withDependencies, !project.reliability.dependencyProjectIDs.isEmpty || !project.reliability.composeServices.isEmpty {
            await startDependencyChain(for: project)
            return
        }

        guard projectLaunchRequests[project.id] == nil else { return }
        let request = UUID()
        projectLaunchRequests[project.id] = request
        defer {
            if projectLaunchRequests[project.id] == request {
                projectLaunchRequests.removeValue(forKey: project.id)
                preflightTasks.removeValue(forKey: project.id)
                if Task.isCancelled { pendingBrowserOpens.remove(project.id) }
                if Task.isCancelled, runtimeStates[project.id]?.status == .starting,
                   !processManager.isRunning(projectId: project.id) {
                    setState(for: project.id, status: .stopped)
                }
            }
        }

        if processManager.isTerminating(project.id) {
            let stopped = await processManager.waitForTermination(of: project.id)
            guard !Task.isCancelled, projectLaunchRequests[project.id] == request else { return }
            guard stopped else {
                operationError = "The previous process is still running."
                return
            }
            guard let snapshot = await requestRefresh(includingExternalPorts: true),
                  !Task.isCancelled, projectLaunchRequests[project.id] == request else { return }
            if let conflict = snapshot.first(where: { $0.port == project.port && $0.projectId != project.id }) {
                setState(for: project.id, status: .portBusy, message: "\(conflict.displayOwner) owns port \(project.port).")
                return
            }
            if let owner = snapshot.first(where: { $0.projectId == project.id && !$0.isManaged }),
               !discoveredPorts.contains(where: { $0.id == owner.id }) {
                operationError = "A process is still running for this project."
                return
            }
        }
        if let owner = matchingProjectPortOwner(for: project) {
            if project.openAfterStart { pendingBrowserOpens.insert(project.id) }
            markRunning(project, owner: owner)
            await checkReadiness(for: project, force: true)
            return
        }

        if let owner = matchingProjectProcessOwner(for: project) {
            markRunning(project, owner: owner)
            return
        }

        guard conflictOwner(for: project) == nil else {
            setState(
                for: project.id,
                status: .portBusy,
                message: "Port \(project.port) is already in use."
            )
            return
        }

        let preflight: PreflightResult
        setState(for: project.id, status: .starting, message: "Checking launch requirements…")
        if let prechecked { preflight = prechecked } else {
            let checker = preflightChecker
            let task = Task { await checker.check(project) }
            preflightTasks[project.id] = task
            preflight = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
        guard !Task.isCancelled, projectLaunchRequests[project.id] == request,
              projects.contains(where: { $0.id == project.id }) else { return }
        preflightResults[project.id] = preflight
        if !preflight.isClear {
            setState(for: project.id, status: .crashed, message: preflight.summary)
            notificationService.notify(title: "\(project.displayName) blocked", body: preflight.summary)
            return
        }

        setState(
            for: project.id,
            status: .starting,
            ownership: .managed,
            message: "Starting project…"
        )

        if project.openAfterStart { pendingBrowserOpens.insert(project.id) }
        do {
            try await processManager.start(project: project, launchEnvironment: preflight.launchEnvironment)
        } catch is CancellationError {
            if projectLaunchRequests[project.id] == request { pendingBrowserOpens.remove(project.id) }
            return
        } catch {
            guard projectLaunchRequests[project.id] == request else { return }
            pendingBrowserOpens.remove(project.id)
            setState(for: project.id, status: .crashed, message: error.localizedDescription)
            return
        }

        try? await Task.sleep(nanoseconds: 900_000_000)
        guard !Task.isCancelled, projectLaunchRequests[project.id] == request else { return }
        await refresh()
    }

    func startAllProjects() async {
        let generation = bulkStartGeneration
        for project in projects {
            guard generation == bulkStartGeneration, !Task.isCancelled else { return }
            await startProject(project, recordsUsage: false)
        }
    }

    func startAutoStartProjects() async {
        let generation = bulkStartGeneration
        for id in projects.filter(\.autoStart).map(\.id) {
            guard let project = projects.first(where: { $0.id == id && $0.autoStart }) else { continue }
            guard generation == bulkStartGeneration, !Task.isCancelled else { return }
            await startProject(project, recordsUsage: false)
        }
    }

    func startAutoStartGroups() async {
        let generation = bulkStartGeneration
        for id in groups.filter(\.autoStart).map(\.id) {
            guard let group = groups.first(where: { $0.id == id && $0.autoStart }) else { continue }
            guard generation == bulkStartGeneration, !Task.isCancelled else { return }
            await startGroup(group)
        }
    }

    func startGroup(_ group: WorkspaceGroup) async {
        let request = UUID(), generation = bulkStartGeneration
        groupStartRequests[group.id] = request
        defer { if groupStartRequests[group.id] == request { groupStartRequests.removeValue(forKey: group.id) } }
        guard let current = groups.first(where: { $0.id == group.id }) else { return }
        let members = Set(current.projectIDs)
        let queue = projects.map(\.id).filter(members.contains)
        for id in queue {
            guard groupStartRequests[group.id] == request, generation == bulkStartGeneration, !Task.isCancelled,
                  let current = groups.first(where: { $0.id == group.id }) else { return }
            guard current.projectIDs.contains(id), let project = projects.first(where: { $0.id == id }) else { continue }
            await startProject(project, recordsUsage: false)
        }
    }

    func stopGroup(_ group: WorkspaceGroup) {
        groupStartRequests.removeValue(forKey: group.id)
        guard let current = groups.first(where: { $0.id == group.id }) else { return }
        for project in projects where current.projectIDs.contains(project.id) {
            stopProject(project)
        }
    }
}
