import Foundation

enum ProjectInstallationState: Equatable {
    case running, succeeded, cancelled, failed(String)
    var message: String {
        switch self {
        case .running: return "Installing dependencies…"
        case .succeeded: return "Dependencies installed and verified."
        case .cancelled: return "Installation cancelled."
        case .failed(let text): return text
        }
    }
}

extension LocalMonitorModel {
    func isInstallingDependencies(for project: LocalProject) -> Bool {
        if installationTasks.isEmpty { return false }
        let root = dependencyInstallation.folder(for: project)
        return installationTasks.keys.contains { id in
            if let locked = installationRoots[id] { return locked == root }
            return projects.first(where: { $0.id == id }).map { dependencyInstallation.folder(for: $0) == root } ?? false
        }
    }

    func checkRequirements(for input: LocalProject) async {
        guard let project = projects.first(where: { $0.id == input.id }),
              checkingProjects.insert(project.id).inserted else { return }
        let token = UUID()
        requirementChecks[project.id] = token
        defer {
            if requirementChecks[project.id] == token {
                requirementChecks.removeValue(forKey: project.id)
                checkingProjects.remove(project.id)
            }
        }
        let result = await preflightChecker.check(project)
        guard requirementChecks[project.id] == token, !Task.isCancelled else { return }
        preflightResults[project.id] = result
        if !isInstallingNode(for: project) {
            switch nodeInstallationStates[project.id] {
            case .succeeded where result.missingNodeRequirement != nil,
                 .failed where result.missingNodeRequirement == nil,
                 .cancelled where result.missingNodeRequirement == nil:
                nodeInstallationStates.removeValue(forKey: project.id)
            default: break
            }
        }
    }

    private func verifyInstallationWorkspace(_ root: URL) async throws {
        let siblings = projects.filter { dependencyInstallation.folder(for: $0) == root }
        for item in siblings where processManager.isTerminating(item.id) {
            guard await processManager.waitForTermination(of: item.id) else {
                throw ProjectReliabilityError.message("Wait for the previous process to stop before installing dependencies.")
            }
        }
        try Task.checkCancellation()
        guard let snapshot = await requestRefresh(includingExternalPorts: true) else {
            throw ProjectReliabilityError.message("Could not check for running projects. Retry after the port scan succeeds.")
        }
        try Task.checkCancellation()
        let current = projects.filter { dependencyInstallation.folder(for: $0) == root }
        let ids = Set(current.map(\.id))
        let busy = current.contains { item in
            processManager.isRunning(projectId: item.id) || processManager.isTerminating(item.id)
                || maintenanceRequests[item.id] != nil || projectLaunchRequests[item.id] != nil
                || dependencyLaunchMembers.values.contains { $0.contains(item.id) } || isInstallingNode(for: item)
                || ![.stopped, .crashed, .portBusy].contains(runtimeState(for: item).status)
        }
        let listening = snapshot.contains { listener in
            if let id = listener.projectId, ids.contains(id) { return true }
            guard let path = listener.workingDirectory else {
                return current.contains { $0.port == listener.port }
            }
            let directory = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
            return directory == root.path || directory.hasPrefix(root.path + "/")
        }
        if busy || listening {
            throw ProjectReliabilityError.message("Stop projects sharing this workspace before reinstalling dependencies.")
        }
    }

    func installDependencies(for input: LocalProject) async {
        guard let project = projects.first(where: { $0.id == input.id }),
              !isInstallingDependencies(for: project), !isInstallingNode(for: project) else { return }
        let store = dependencyInstallation
        let root = store.folder(for: project)
        if projects.contains(where: { other in
            store.folder(for: other) == root && !processManager.isTerminating(other.id)
                && (projectLaunchRequests[other.id] != nil || maintenanceRequests[other.id] != nil
                    || processManager.isRunning(projectId: other.id)
                    || ![.stopped, .crashed, .portBusy].contains(runtimeState(for: other).status))
        }) {
            installationStates[project.id] = .failed("Stop projects sharing this workspace before reinstalling dependencies.")
            return
        }
        installationRoots[project.id] = root
        installationStates[project.id] = .running
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.installationTasks.removeValue(forKey: project.id)
                self.installationRoots.removeValue(forKey: project.id)
            }
            do {
                let environment = try await ProjectLaunchEnvironment.prepare(project,
                    nodeResolver: self.preflightChecker.nodeRuntimeResolver,
                    packageResolver: self.preflightChecker.packageRuntimeResolver, allowDownload: true)
                try await self.verifyInstallationWorkspace(root)
                guard store.folder(for: project) == root else {
                    throw ProjectReliabilityError.message("Workspace changed. Check the project folder and try again.")
                }
                let fingerprint = try store.fingerprint(project)
                let command = store.installCommand(for: project, environment: environment)
                var variables = ProcessInfo.processInfo.environment
                variables["CI"] = "1"
                let result = try await Shell.run("/bin/zsh", arguments: ["-lc", environment.command(command)],
                                                timeout: 300, directory: root, environment: variables, maximumOutputBytes: 131_072)
                try Task.checkCancellation()
                guard result.status == 0 else {
                    let diagnosis = ProjectFailureDiagnosis.classify(logs: [result.stdout, result.stderr], exitCode: result.status)
                    self.recordFailure(for: project, code: result.status, diagnosis: diagnosis)
                    throw ProjectReliabilityError.message("\(diagnosis.title). \(diagnosis.recovery)")
                }
                // Existing lockfiles are frozen; a first install is allowed to create a new one.
                let frozen = command.contains(" ci") || command.contains("--frozen-lockfile") || command.contains("--immutable")
                if frozen, try store.fingerprint(project) != fingerprint {
                    throw ProjectReliabilityError.message("Dependency metadata changed during installation. Review the lockfile before retrying.")
                }
                try store.recordSuccess(project, environment: environment, fingerprint: store.fingerprint(project))
                self.installationStates[project.id] = .succeeded
                await self.checkRequirements(for: project)
            } catch is CancellationError {
                if self.projects.contains(where: { $0.id == project.id }) { self.installationStates[project.id] = .cancelled }
            } catch {
                if self.projects.contains(where: { $0.id == project.id }) {
                    self.installationStates[project.id] = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
                }
            }
        }
        installationTasks[project.id] = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelInstallation(for project: LocalProject) { installationTasks[project.id]?.cancel() }

    func startDependencyChain(for project: LocalProject) async {
        guard dependencyLaunchTasks[project.id] == nil else { return }
        let order: [LocalProject]
        do { order = try ProjectDependencyGraph.order(for: project, projects: projects) }
        catch { setState(for: project.id, status: .crashed, message: error.localizedDescription); return }
        dependencyLaunchMembers[project.id] = Set(order.map(\.id))
        setState(for: project.id, status: .starting, message: "Checking dependent services…")
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.dependencyLaunchTasks.removeValue(forKey: project.id)
                self.dependencyLaunchMembers.removeValue(forKey: project.id)
            }
            do {
                var prepared: [UUID: PreflightResult] = [:]
                for item in order {
                    try Task.checkCancellation()
                    let check = await self.preflightChecker.check(item)
                    try Task.checkCancellation()
                    self.preflightResults[item.id] = check
                    guard check.isClear else { throw ProjectReliabilityError.message("\(item.displayName): \(check.summary)") }
                    prepared[item.id] = check
                }
                for item in order {
                    try Task.checkCancellation()
                    try await ProjectComposeServices().start(for: item)
                    try Task.checkCancellation()
                    if item.id == project.id { self.setState(for: item.id, status: .stopped) }
                    await self.startProject(item, recordsUsage: false, withDependencies: false, prechecked: prepared[item.id])
                    try Task.checkCancellation()
                    if item.id != project.id {
                        try await ProjectDependencyGraph.waitUntilReady {
                            try await self.dependencyIsReady(item)
                        }
                    }
                }
            } catch is CancellationError {
                if self.projects.contains(where: { $0.id == project.id }), !self.processManager.isRunning(projectId: project.id) {
                    self.setState(for: project.id, status: .stopped)
                }
            } catch {
                self.setState(for: project.id, status: .crashed, message: error.localizedDescription)
                self.appendLog(projectId: project.id, text: error.localizedDescription)
            }
        }
        dependencyLaunchTasks[project.id] = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func refreshResourceMeasurements() async {
        var roots: [UUID: Set<Int32>] = [:]
        for project in projects {
            if let pid = processManager.rootPID(for: project.id) { roots[project.id, default: []].insert(pid) }
        }
        for port in discoveredPorts {
            if let id = port.projectId, !port.isManaged || roots[id] == nil { roots[id, default: []].insert(port.pid) }
        }
        let valid = Set(projects.map(\.id))
        var next = resourceStates.filter { valid.contains($0.key) }
        for id in next.keys where roots[id] == nil { next[id]?.beginSession([:]) }
        var sessions: [UUID: [Int32: Date]] = [:]
        for (id, pids) in roots {
            let session = Dictionary(uniqueKeysWithValues: pids.map { ($0, ProcessTree.startDate(of: $0) ?? .distantPast) })
            sessions[id] = session
            next[id, default: ProjectResourceState()].beginSession(session)
        }
        let now = Date()
        roots = roots.filter { id, _ in
            next[id]?.shouldSample(at: now) ?? true
        }
        if !roots.isEmpty, let samples = try? await ProjectResourceSampler().snapshot(for: roots), !Task.isCancelled {
            let alerts = ProjectResourceAlertPreferences.load(from: defaults)
            for project in projects {
                guard let sample = samples[project.id], sample.processCount > 0,
                      let session = sessions[project.id],
                      session.allSatisfy({ (ProcessTree.startDate(of: $0.key) ?? .distantPast) == $0.value }) else { continue }
                if let warning = next[project.id]?.record(sample, settings: project.reliability, alerts: alerts) {
                    notificationService.notify(title: "\(project.displayName) resource usage", body: warning)
                }
            }
        }
        let remaining = Set(projects.map(\.id))
        next = next.filter { remaining.contains($0.key) }
        if resourceStates != next { resourceStates = next }
    }

    func loadFailureHistory() {
        for project in projects {
            guard let data = defaults.data(forKey: "projectFailures.\(project.id)"), data.count <= 65_536,
                  let records = try? JSONDecoder().decode([ProjectFailureRecord].self, from: data) else { continue }
            failureHistory[project.id] = Array(records.suffix(20))
        }
    }

    func recordFailure(for project: LocalProject, code: Int32?, diagnosis: ProjectFailureDiagnosis) {
        var records = failureHistory[project.id] ?? []
        records.append(ProjectFailureRecord(exitCode: code, diagnosis: diagnosis))
        records = Array(records.suffix(20))
        failureHistory[project.id] = records
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: "projectFailures.\(project.id)") }
    }

    func clearFailureHistory(for project: LocalProject) {
        failureHistory.removeValue(forKey: project.id)
        defaults.removeObject(forKey: "projectFailures.\(project.id)")
    }

    func resetAutomaticRestarts(for id: UUID) {
        automaticRestartTasks.removeValue(forKey: id)?.cancel()
        restartBudgets[id] = ProjectRestartBudget()
    }

    func scheduleAutomaticRestart(for project: LocalProject) {
        var budget = restartBudgets[project.id] ?? ProjectRestartBudget()
        guard let delay = budget.nextDelay(maximum: project.reliability.validated.maximumRestarts) else {
            let message = "Automatic restart paused after repeated crashes. Review the diagnosis and press Start to retry."
            setState(for: project.id, status: .crashed, message: message)
            appendLog(projectId: project.id, text: message)
            automaticRestartTasks.removeValue(forKey: project.id)?.cancel()
            return
        }
        restartBudgets[project.id] = budget
        appendLog(projectId: project.id, text: "Automatic restart in \(Int(delay)) seconds (attempt \(budget.failures.count)/\(project.reliability.maximumRestarts)).")
        automaticRestartTasks[project.id]?.cancel()
        automaticRestartTasks[project.id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                guard let self, let current = self.projects.first(where: { $0.id == project.id }), current.autoRestart else { return }
                self.automaticRestartTasks.removeValue(forKey: project.id)
                await self.startProject(current, recordsUsage: false)
            } catch { /* User Stop or app shutdown cancels delayed retries. */ }
        }
    }

    func cancelReliabilityOperations(for id: UUID) {
        requirementChecks.removeValue(forKey: id)
        checkingProjects.remove(id)
        projectLaunchRequests.removeValue(forKey: id)
        preflightTasks.removeValue(forKey: id)?.cancel()
        stopVerificationTasks.removeValue(forKey: id)?.cancel()
        cancelMaintenance(for: id)
        for root in Array(dependencyLaunchTasks.keys) where root == id || dependencyLaunchMembers[root]?.contains(id) == true {
            dependencyLaunchTasks[root]?.cancel()
        }
        installationTasks[id]?.cancel()
        nodeInstallationTasks[id]?.cancel()
        automaticRestartTasks.removeValue(forKey: id)?.cancel()
    }

    func cancelAllReliabilityOperations() {
        bulkStartGeneration = UUID()
        for id in Array(maintenanceRequests.keys) { cancelMaintenance(for: id) }
        for (id, progress) in cleanRestartStates where progress.phase == .checking { cancelMaintenance(for: id) }
        groupStartRequests.removeAll()
        requirementChecks.removeAll()
        checkingProjects.removeAll()
        projectLaunchRequests.removeAll()
        for task in preflightTasks.values { task.cancel() }
        preflightTasks.removeAll()
        for task in stopVerificationTasks.values { task.cancel() }
        stopVerificationTasks.removeAll()
        for task in dependencyLaunchTasks.values { task.cancel() }
        for task in installationTasks.values { task.cancel() }
        for task in nodeInstallationTasks.values { task.cancel() }
        for task in automaticRestartTasks.values { task.cancel() }
        automaticRestartTasks.removeAll()
    }
}
