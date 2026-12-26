import AppKit
import Foundation

@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    private static let owner = "burakereno"
    private static let repo = "localmonitor"
    private static let assetName = "LocalMonitor.dmg"
    private static let manifestName = "LocalMonitor.dmg.update.json"
    private static let productionBundleIdentifier = "dev.local.LocalMonitor"
    private static let appBundleName = "Local Monitor.app"
    private static let executableName = "LocalMonitor"
    private static let checkInterval: TimeInterval = 2 * 60 * 60
    private static let minimumManualCheckInterval: TimeInterval = 30 * 60
    private static let minimumVisibleCheckDuration: Duration = .milliseconds(500)

    @Published private(set) var latestVersion: String?
    @Published private(set) var downloadURL: URL?
    private var checkedManifest: UpdateManifest?
    @Published private(set) var isChecking = false
    @Published private(set) var isDownloading = false
    @Published private(set) var downloadProgress: Double = 0
    @Published private(set) var lastError: String?
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var lastCheckCompletedAt: Date?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    var updateAvailable: Bool {
        guard isProductionBuild else { return false }
        guard let latestVersion else { return false }
        return Self.compare(latestVersion, isNewerThan: currentVersion)
    }

    var isUpToDate: Bool {
        guard let latestVersion, lastError == nil else { return false }
        return !Self.compare(latestVersion, isNewerThan: currentVersion)
    }

    private var timer: Timer?
    private var progressObservation: NSKeyValueObservation?

    private var isProductionBuild: Bool {
        Bundle.main.bundleIdentifier == Self.productionBundleIdentifier
    }

    private init() {}

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { _ in
            Task { @MainActor in
                await UpdateChecker.shared.checkForUpdates(force: false, reportsErrors: false)
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        progressObservation?.invalidate()
        progressObservation = nil
    }

    func checkForUpdates(force: Bool = false) async {
        await checkForUpdates(force: force, reportsErrors: true)
    }

    private let flight = UpdateFlight()

    private func checkForUpdates(force: Bool, reportsErrors: Bool) async {
        if !reportsErrors && updateAvailable { return }
        await flight.run(manual: reportsErrors) { [self] in
            await performCheck(force: force, reportsErrors: reportsErrors)
        }
    }

    private func performCheck(force: Bool, reportsErrors: Bool) async {
        guard !isChecking else { return }

        let now = Date()
        if !force,
           let lastCheckedAt,
           now.timeIntervalSince(lastCheckedAt) < Self.minimumManualCheckInterval
        {
            return
        }

        let started = ContinuousClock.now
        lastCheckedAt = now
        isChecking = true
        if flight.report {
            lastError = nil
        }

        do {
            let releaseInfo = try await Self.fetchLatestReleaseInfo(current: currentVersion)
            latestVersion = releaseInfo.version
            downloadURL = releaseInfo.downloadURL
            checkedManifest = releaseInfo.manifest
            lastError = nil
        } catch {
            if flight.report {
                lastError = error.localizedDescription
            }
        }

        try? await Task.sleep(until: started.advanced(by: Self.minimumVisibleCheckDuration), clock: .continuous)

        lastCheckCompletedAt = Date()
        isChecking = false
    }

    func downloadAndInstall() {
        guard isProductionBuild else {
            lastError = "Updates are disabled for local builds."
            return
        }

        guard !isDownloading, updateAvailable else { return }

        guard let downloadURL, let manifest = checkedManifest, let latestVersion else {
            lastError = "Update download is unavailable."
            return
        }

        guard !UpdateNetwork.throttled else { lastError = URLError(.resourceUnavailable).localizedDescription; return }
        isDownloading = true
        downloadProgress = 0
        lastError = nil

        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("localmonitor-update-\(UUID().uuidString)", isDirectory: true)
        let destination = workDirectory.appendingPathComponent(Self.assetName)
        let task = UpdateNetwork.session.downloadTask(with: downloadURL) { tmpURL, response, error in
            UpdateNetwork.observe(response)
            let download = Result<Void, Error> {
                if let error { throw error }
                guard let tmpURL, let response = response as? HTTPURLResponse,
                      response.statusCode == 200 else { throw UpdateError.badResponse }
                try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.moveItem(at: tmpURL, to: destination)
            }
            Task { @MainActor in
                defer {
                    self.isDownloading = false
                    self.downloadProgress = 0
                    self.progressObservation = nil
                }
                do {
                    try download.get()
                    let assetName = Self.assetName
                    let bundleIdentifier = Self.productionBundleIdentifier
                    try await Task.detached {
                        try UpdateSecurity.verify(
                            manifest: manifest,
                            artifactURL: destination,
                            expectedVersion: latestVersion,
                            expectedAsset: assetName,
                            expectedBundleIdentifier: bundleIdentifier
                        )
                    }.value
                    self.installUpdate(
                        dmgURL: destination,
                        expectedVersion: latestVersion,
                        expectedSHA256: manifest.sha256.lowercased()
                    )
                } catch {
                    try? FileManager.default.removeItem(at: workDirectory)
                    self.lastError = error.localizedDescription
                }
            }
        }

        progressObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            Task { @MainActor in
                self?.downloadProgress = progress.fractionCompleted
            }
        }
        task.resume()
    }

    private func installUpdate(dmgURL: URL, expectedVersion: String, expectedSHA256: String) {
        let currentBundle = URL(fileURLWithPath: Bundle.main.bundlePath)
        let targetBundle = currentBundle.path.hasPrefix("/Applications/")
            ? currentBundle
            : URL(fileURLWithPath: "/Applications/\(Self.appBundleName)")

        do {
            try UpdateSecurity.launchInstaller(
                parentPID: ProcessInfo.processInfo.processIdentifier,
                dmgURL: dmgURL,
                targetURL: targetBundle,
                expectedBundleIdentifier: Self.productionBundleIdentifier,
                expectedVersion: expectedVersion,
                appBundleName: Self.appBundleName,
                executableName: Self.executableName,
                expectedSHA256: expectedSHA256
            )
        } catch {
            try? FileManager.default.removeItem(at: dmgURL.deletingLastPathComponent())
            lastError = "Could not launch installer: \(error.localizedDescription)"
            return
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            NSApp.terminate(nil)
        }
    }

    nonisolated static func compare(_ a: String, isNewerThan b: String) -> Bool {
        let parsedA = parse(a)
        let parsedB = parse(b)

        for index in 0..<max(parsedA.count, parsedB.count) {
            let valueA = index < parsedA.count ? parsedA[index] : 0
            let valueB = index < parsedB.count ? parsedB[index] : 0
            if valueA != valueB { return valueA > valueB }
        }

        return false
    }

    private static func fetchLatestReleaseInfo(current: String) async throws -> UpdateReleaseInfo {
        let latestURL = URL(string: "https://github.com/\(owner)/\(repo)/releases/latest")!
        var request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 12
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.setValue("LocalMonitor-UpdateChecker", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await UpdateNetwork.data(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw UpdateError.badResponse
        }
        guard httpResponse.statusCode == 200 else {
            throw UpdateError.badStatus(httpResponse.statusCode)
        }
        guard let resolvedURL = httpResponse.url else {
            throw UpdateError.missingVersion
        }

        var releaseInfo = try releaseInfo(fromResolvedLatestURL: resolvedURL)
        guard compare(releaseInfo.version, isNewerThan: current) else { return releaseInfo }
        try await validateDownloadURL(releaseInfo.downloadURL, assetName: assetName)
        let manifest = try await fetchManifest(at: releaseInfo.manifestURL)
        guard manifest.version == releaseInfo.version, manifest.asset == assetName,
              manifest.bundleIdentifier == productionBundleIdentifier,
              manifest.teamIdentifier == UpdateSecurity.burakTeamIdentifier,
              manifest.sha256.utf8.count == 64,
              manifest.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw UpdateError.invalidManifest }
        releaseInfo.manifest = manifest
        return releaseInfo
    }

    static func releaseInfo(fromResolvedLatestURL url: URL) throws -> UpdateReleaseInfo {
        guard let tag = UpdateNetwork.tag(url) else { throw UpdateError.missingVersion }
        let version = String(tag.dropFirst())

        let downloadURL = URL(string: "https://github.com/\(owner)/\(repo)/releases/download/\(tag)/\(assetName)")!
        let manifestURL = URL(string: "https://github.com/\(owner)/\(repo)/releases/download/\(tag)/\(manifestName)")!
        return UpdateReleaseInfo(version: version, downloadURL: downloadURL, manifestURL: manifestURL)
    }

    private static func fetchManifest(at url: URL) async throws -> UpdateManifest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("LocalMonitor-UpdateChecker", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await UpdateNetwork.data(request)
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200
        else {
            throw UpdateError.badResponse
        }
        do {
            return try JSONDecoder().decode(UpdateManifest.self, from: data)
        } catch {
            throw UpdateError.invalidManifest
        }
    }

    private static func validateDownloadURL(_ url: URL, assetName: String) async throws {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 12
        request.setValue("LocalMonitor-UpdateChecker", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await UpdateNetwork.data(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw UpdateError.badResponse
        }
        if httpResponse.statusCode == 404 {
            throw UpdateError.missingAsset(assetName)
        }
        guard httpResponse.statusCode == 200 else {
            throw UpdateError.badStatus(httpResponse.statusCode)
        }
    }

    nonisolated private static func parse(_ value: String) -> [Int] {
        value
            .split(separator: ".")
            .map { Int($0) ?? 0 }
    }
}

enum UpdateError: LocalizedError {
    case badResponse
    case badStatus(Int)
    case missingAsset(String)
    case missingVersion
    case invalidManifest

    var errorDescription: String? {
        switch self {
        case .badResponse:
            return "GitHub returned an invalid response"
        case .badStatus(let statusCode):
            return "GitHub returned HTTP \(statusCode)"
        case .missingAsset(let assetName):
            return "GitHub release is missing \(assetName)"
        case .missingVersion:
            return "GitHub release is missing a version tag"
        case .invalidManifest:
            return "GitHub release contains an invalid update manifest"
        }
    }
}

struct UpdateReleaseInfo: Equatable {
    let version: String
    let downloadURL: URL
    let manifestURL: URL
    var manifest: UpdateManifest? = nil
}
