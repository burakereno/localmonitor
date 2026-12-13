import CryptoKit
import Darwin
import Foundation

enum ProjectProcessError: LocalizedError {
    case alreadyRunning
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "Project is already running."
        case .launchFailed(let message):
            return "Project could not be started: \(message)"
        }
    }
}

enum ProjectProcessEvent {
    case started(projectId: UUID, pid: Int32)
    case exited(projectId: UUID, code: Int32?)
}

struct ManagedProjectProcessRecord: Codable, Equatable {
    let projectId: UUID
    let rootPID: Int32
    let startedAt: Date
    var preciseStart: TimeInterval? = nil
    let projectPath: String
    let commandFingerprint: String
    let logPath: String
}

@MainActor
final class ProjectProcessManager {
    var onEvent: ((ProjectProcessEvent) -> Void)?

    private var processes: [UUID: RunningProcess] = [:]
    private var pendingStarts: [UUID: UUID] = [:]
    private var terminating: [UUID: Task<Bool, Never>] = [:]
    private var securedLogs = Set<UUID>()
    private var restored = Set<UUID>()
    private var records: [UUID: ManagedProjectProcessRecord]
    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let storageDirectoryURL: URL
    private let encoder: JSONEncoder
    private let nodeRuntimeResolver: ProjectNodeRuntimeResolver

    private static let recordsKey = "managedProjectProcesses"
    nonisolated static let maximumLogBytes: UInt64 = 10 * 1_024 * 1_024
    nonisolated private static let logTailBytes: UInt64 = 256 * 1_024

    init(
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        storageDirectoryURL: URL? = nil,
        nodeRuntimeResolver: ProjectNodeRuntimeResolver = ProjectNodeRuntimeResolver()
    ) {
        self.defaults = userDefaults
        self.fileManager = fileManager
        self.nodeRuntimeResolver = nodeRuntimeResolver
        self.storageDirectoryURL = storageDirectoryURL
            ?? Self.defaultStorageDirectory(fileManager: fileManager)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let directory = self.storageDirectoryURL.standardizedFileURL
        self.records = Self.loadRecords(from: userDefaults, decoder: decoder).filter { id, record in
            record.projectId == id && URL(fileURLWithPath: record.logPath).standardizedFileURL.path ==
                directory.appendingPathComponent("\(id.uuidString).log").path
        }
    }

    func reconcile(projects: [LocalProject], pruneMissing: Bool = true) {
        let projectsByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        var didChange = false
        if fileManager.fileExists(atPath: storageDirectoryURL.path), (try? secureDirectory()) != nil {
            for project in projects where securedLogs.insert(project.id).inserted {
                for url in logFiles(for: project.id) { secureExistingLog(at: url) }
            }
        }

        for (projectId, record) in Array(records) {
            if projectsByID[projectId] == nil, !pruneMissing { continue }
            guard
                let project = projectsByID[projectId],
                standardizedPath(record.projectPath) == standardizedPath(project.path)
            else {
                restored.remove(projectId)
                records.removeValue(forKey: projectId)
                didChange = true
                continue
            }
            guard validatedPID(for: record) != nil else {
                discardExpiredRecord(projectId)
                didChange = true
                continue
            }
            if processes[projectId] == nil { restored.insert(projectId) }
        }

        if didChange {
            persistRecords()
        }
    }

    private func discardExpiredRecord(_ id: UUID) {
        records.removeValue(forKey: id)
        if restored.remove(id) != nil, processes[id] == nil, terminating[id] == nil {
            onEvent?(.exited(projectId: id, code: nil))
        }
    }

    func isRunning(projectId: UUID) -> Bool {
        if let running = processes[projectId], running.process.isRunning {
            return true
        }

        guard let record = records[projectId] else { return false }
        guard validatedPID(for: record) != nil else {
            discardExpiredRecord(projectId)
            persistRecords()
            return false
        }
        return true
    }

    func rootPID(for projectId: UUID) -> Int32? {
        if let running = processes[projectId], running.process.isRunning {
            return running.process.processIdentifier
        }

        guard let record = records[projectId] else { return nil }
        return validatedPID(for: record)
    }

    func projectId(containing pid: Int32) -> UUID? {
        managedProjectIDsByPID()[pid]
    }

    func managedProjectIDsByPID() -> [Int32: UUID] {
        var map: [Int32: UUID] = [:]
        var removedStaleRecord = false

        for (projectId, record) in Array(records) {
            guard let rootPID = validatedPID(for: record) else {
                discardExpiredRecord(projectId)
                removedStaleRecord = true
                continue
            }

            map[rootPID] = projectId
            for childPID in ProcessTree.descendants(of: rootPID) {
                map[childPID] = projectId
            }
        }

        if removedStaleRecord {
            persistRecords()
        }
        // A freshly launched child can be visible before the kernel exposes its start time.
        for (id, running) in processes where running.process.isRunning {
            let root = running.process.processIdentifier
            guard map[root] == nil else { continue }
            map[root] = id
            for child in ProcessTree.descendants(of: root) { map[child] = id }
        }
        return map
    }

    func start(project: LocalProject, launchEnvironment: ProjectLaunchEnvironment? = nil) async throws {
        guard !isRunning(projectId: project.id), !isStarting(projectId: project.id) else {
            throw ProjectProcessError.alreadyRunning
        }

        let requestID = UUID()
        pendingStarts[project.id] = requestID
        defer {
            if pendingStarts[project.id] == requestID { pendingStarts.removeValue(forKey: project.id) }
        }
        guard await waitForTermination(of: project.id) else {
            throw ProjectProcessError.launchFailed("The previous process is still running.")
        }
        guard pendingStarts[project.id] == requestID else { throw CancellationError() }
        let environment: ProjectLaunchEnvironment
        if let launchEnvironment { environment = launchEnvironment }
        else { environment = try await ProjectLaunchEnvironment.prepare(project, nodeResolver: nodeRuntimeResolver) }
        guard pendingStarts[project.id] == requestID else { throw CancellationError() }
        // Another Start may have completed while runtime discovery was suspended.
        guard !isRunning(projectId: project.id) else {
            throw ProjectProcessError.alreadyRunning
        }
        try Task.checkCancellation()

        records.removeValue(forKey: project.id)
        let logURL = try prepareLogFile(for: project.id)
        let logHandle = try openLogHandle(at: logURL)
        writeSessionMarker(project: project, to: logHandle)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Keep the shell as the managed root so assignments and compound user
        // commands work; Stop already terminates its complete descendant tree.
        process.arguments = ["-lc", environment.command(project.resolvedCommand)]
        process.currentDirectoryURL = project.folderURL
        process.standardOutput = logHandle
        process.standardError = logHandle
        process.environment = self.environment(for: project)

        process.terminationHandler = { [weak self] terminated in
            let code = terminated.terminationStatus
            Task { @MainActor in
                self?.handleTermination(projectId: project.id, process: terminated, code: code)
            }
        }

        do {
            try process.run()
        } catch {
            try? logHandle.close()
            throw ProjectProcessError.launchFailed(error.localizedDescription)
        }

        if let startedAt = ProcessTree.startDate(of: process.processIdentifier) {
            records[project.id] = ManagedProjectProcessRecord(
                projectId: project.id,
                rootPID: process.processIdentifier,
                startedAt: startedAt,
                preciseStart: startedAt.timeIntervalSince1970,
                projectPath: standardizedPath(project.path),
                commandFingerprint: commandFingerprint(project.resolvedCommand),
                logPath: logURL.path
            )
        }
        processes[project.id] = RunningProcess(process: process, logHandle: logHandle)
        persistRecords()
        onEvent?(.started(projectId: project.id, pid: process.processIdentifier))
    }

    func cancelPendingStart(for id: UUID) { pendingStarts.removeValue(forKey: id) }

    func isStarting(projectId: UUID) -> Bool { pendingStarts[projectId] != nil }

    @discardableResult
    func stop(projectId: UUID) -> Bool {
        let stopped = removeAndStop(projectId)
        persistRecords()
        return stopped
    }

    private func removeAndStop(_ projectId: UUID) -> Bool {
        let cancelledStart = pendingStarts.removeValue(forKey: projectId) != nil
        let running = processes.removeValue(forKey: projectId)
        restored.remove(projectId)
        let record = records.removeValue(forKey: projectId)
        let pid = record?.rootPID ?? running?.process.processIdentifier

        try? running?.logHandle.close()

        guard let pid, let birth = ProcessTree.startDate(of: pid) else { return cancelledStart }
        if let record {
            guard matchesStart(birth, record: record) else { return cancelledStart }
        } else {
            guard running?.process.isRunning == true else { return cancelledStart }
        }
        beginTermination(pid: pid, startedAt: birth, for: projectId, managedRecord: record)
        return true
    }

    @discardableResult
    func stopAll() -> Set<UUID> {
        var stoppedProjectIDs = Set(pendingStarts.keys)
        pendingStarts.removeAll()
        let active = Set(processes.keys).union(records.keys)
        for id in active where removeAndStop(id) { stoppedProjectIDs.insert(id) }
        if !active.isEmpty { persistRecords() }
        return stoppedProjectIDs
    }

    func beginTermination(pid: Int32, startedAt: Date, for projectID: UUID, managedRecord: ManagedProjectProcessRecord? = nil) {
        guard terminating[projectID] == nil else { return }
        let targets = ProcessTree.requestTermination(of: pid, startedAt: startedAt)
        guard !targets.isEmpty else { return }
        terminating[projectID] = Task {
            try? await Task.sleep(for: .milliseconds(800))
            ProcessTree.finishTermination(of: targets)
            for _ in 0..<10 {
                if !ProcessTree.hasLiveProcess(in: targets) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let stopped = !ProcessTree.hasLiveProcess(in: targets)
            if !stopped, let managedRecord, validatedPID(for: managedRecord) != nil {
                records[projectID] = managedRecord
                persistRecords()
            }
            terminating.removeValue(forKey: projectID)
            return stopped
        }
    }

    func isTerminating(_ id: UUID) -> Bool { terminating[id] != nil }

    func waitForTermination(of id: UUID) async -> Bool {
        guard let task = terminating[id] else { return true }
        return await task.value
    }

    var hasPendingTerminations: Bool { !terminating.isEmpty }

    func waitForTerminations() async {
        for task in Array(terminating.values) { _ = await task.value }
    }

    func hasLog(for projectId: UUID) -> Bool {
        fileManager.fileExists(atPath: logURL(for: projectId).path)
    }

    func logLocation(for projectId: UUID) -> URL {
        records[projectId].map { URL(fileURLWithPath: $0.logPath) } ?? logURL(for: projectId)
    }

    func logLines(for projectId: UUID, limit: Int = 200) -> [String] {
        Self.logLines(at: logLocation(for: projectId), limit: limit)
    }

    nonisolated static func logLines(at url: URL, limit: Int = 200) -> [String] {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, Self.isOwnedLog(info), let size = try? handle.seekToEnd() else { return [] }

        let offset = size > Self.logTailBytes ? size - Self.logTailBytes : 0
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.read(upToCount: Int(Self.logTailBytes)) else { return [] }

        var lines = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \Character.isNewline)
            .map(String.init)
        if offset > 0, !lines.isEmpty {
            lines.removeFirst()
        }
        return Array(lines.suffix(max(1, limit)))
    }

    func appendLog(projectId: UUID, text: String) {
        guard hasLog(for: projectId), let handle = try? openLogHandle(at: logURL(for: projectId)) else {
            return
        }
        defer { try? handle.close() }

        let normalized = text.hasSuffix("\n") ? text : "\(text)\n"
        try? handle.write(contentsOf: Data(normalized.utf8))
    }

    nonisolated static func isOwnedLog(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1 && info.st_uid == geteuid()
    }

    private func logFiles(for projectId: UUID) -> [URL] {
        let url = logURL(for: projectId)
        return [url, url.deletingPathExtension().appendingPathExtension("previous.log")]
    }

    private func secureDirectory() throws {
        let fd = open(storageDirectoryURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
        guard fd >= 0 else { throw ProjectProcessError.launchFailed("Cannot open the log folder.") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o700 || fchmod(fd, 0o700) == 0 else {
            throw ProjectProcessError.launchFailed("Cannot make the log folder private.")
        }
    }

    private func secureExistingLog(at url: URL, clear: Bool = false) {
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, Self.isOwnedLog(info), fchmod(fd, 0o600) == 0 else { return }
        if clear { _ = ftruncate(fd, 0) }
    }

    func clearLog(for projectId: UUID, includingArchive: Bool = true) {
        guard (try? secureDirectory()) != nil else { return }
        for url in logFiles(for: projectId).prefix(includingArchive ? 2 : 1) { secureExistingLog(at: url, clear: true) }
    }

    func removeLog(for projectId: UUID) {
        guard (try? secureDirectory()) != nil else { return }
        for url in logFiles(for: projectId) {
            var info = stat()
            if lstat(url.path, &info) == 0, Self.isOwnedLog(info) { _ = unlink(url.path) }
        }
    }

    private func handleTermination(projectId: UUID, process: Process, code: Int32) {
        guard
            let running = processes[projectId],
            running.process === process
        else {
            return
        }

        processes.removeValue(forKey: projectId)
        try? running.logHandle.close()
        if records[projectId]?.rootPID == process.processIdentifier {
            records.removeValue(forKey: projectId)
            persistRecords()
        }
        onEvent?(.exited(projectId: projectId, code: code))
    }

    private func validatedPID(for record: ManagedProjectProcessRecord) -> Int32? {
        guard ProcessTree.isAlive(record.rootPID) else { return nil }
        guard let actualStart = ProcessTree.startDate(of: record.rootPID) else { return nil }
        return matchesStart(actualStart, record: record) ? record.rootPID : nil
    }

    private func matchesStart(_ actualStart: Date, record: ManagedProjectProcessRecord) -> Bool {
        let actual = actualStart.timeIntervalSince1970
        if let preciseStart = record.preciseStart { return actual == preciseStart }
        // Older records stored ISO 8601 timestamps with second precision.
        return floor(actual) == floor(record.startedAt.timeIntervalSince1970)
    }

    private func prepareLogFile(for projectId: UUID) throws -> URL {
        try fileManager.createDirectory(at: storageDirectoryURL, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try secureDirectory()
        let url = logURL(for: projectId)
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard Self.isOwnedLog(info) else { throw ProjectProcessError.launchFailed("Invalid log file.") }
            secureExistingLog(at: url)
            if info.st_size > Self.maximumLogBytes {
                let previousURL = url.deletingPathExtension().appendingPathExtension("previous.log")
                guard rename(url.path, previousURL.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        return url
    }

    private func openLogHandle(at url: URL) throws -> FileHandle {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            let message = String(cString: strerror(errno))
            throw ProjectProcessError.launchFailed("Could not open log file: \(message)")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, Self.isOwnedLog(info), fchmod(descriptor, 0o600) == 0 else {
            close(descriptor)
            throw ProjectProcessError.launchFailed("The log must be a regular file.")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func writeSessionMarker(project: LocalProject, to handle: FileHandle) {
        let marker = "\n[Local Monitor] Starting \(project.displayName) on \(project.localAuthority)\n"
        try? handle.write(contentsOf: Data(marker.utf8))
    }

    private func commandFingerprint(_ command: String) -> String {
        SHA256.hash(data: Data(command.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func logURL(for projectId: UUID) -> URL {
        storageDirectoryURL.appendingPathComponent("\(projectId.uuidString).log")
    }

    private func persistRecords() {
        guard !records.isEmpty else {
            defaults.removeObject(forKey: Self.recordsKey)
            return
        }
        let encodable = records.reduce(into: [String: ManagedProjectProcessRecord]()) { result, item in
            result[item.key.uuidString] = item.value
        }
        guard let data = try? encoder.encode(encodable) else { return }
        defaults.set(data, forKey: Self.recordsKey)
    }

    private static func loadRecords(
        from defaults: UserDefaults,
        decoder: JSONDecoder
    ) -> [UUID: ManagedProjectProcessRecord] {
        guard
            let data = defaults.data(forKey: recordsKey),
            let decoded = try? decoder.decode([String: ManagedProjectProcessRecord].self, from: data)
        else {
            return [:]
        }

        return decoded.reduce(into: [:]) { result, item in
            guard let id = UUID(uuidString: item.key) else { return }
            result[id] = item.value
        }
    }

    private static func defaultStorageDirectory(fileManager: FileManager) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent(AppStoragePaths.directory, isDirectory: true)
            .appendingPathComponent("Managed Processes", isDirectory: true)
    }

    private func standardizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }

    private func environment(for project: LocalProject) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PORT"] = "\(project.port)"
        environment["LOCALMONITOR"] = "1"

        let currentPath = environment["PATH"] ?? ""
        let fallbackPath = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ].joined(separator: ":")

        environment["PATH"] = currentPath.isEmpty ? fallbackPath : "\(currentPath):\(fallbackPath)"
        return environment
    }
}

private struct RunningProcess {
    let process: Process
    let logHandle: FileHandle
}
