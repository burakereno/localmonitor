import Foundation
import XCTest
@testable import LocalMonitor

final class UpdateSecurityTests: XCTestCase {
    func testLaunchCheckRejectsOtherCopiesAndRequiresLiveAcknowledgement() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .resolvingSymlinksInPath()
        let bundle = folder.appendingPathComponent("Local Monitor.app")
        let executable = bundle.appendingPathComponent("Contents/MacOS/LocalMonitor")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("sleep.c")
        try "#include <unistd.h>\nint main(void) { sleep(15); return 0; }".write(to: source, atomically: true, encoding: .utf8)
        let compile = try await Shell.run("/usr/bin/cc", arguments: [source.path, "-o", executable.path], timeout: 15)
        XCTAssertEqual(compile.status, 0, compile.stderr)
        let process = Process()
        process.executableURL = executable
        process.arguments = []
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let token = UUID().uuidString
        let pid = process.processIdentifier
        let ready = folder.appendingPathComponent("ready")
        let check = UpdateSecurity.launchCheck + """

        WORK_DIR="$1"
        TARGET="$2"
        TOKEN="$3"
        EXPECTED_VERSION="1.2.3"
        EXECUTABLE_NAME="LocalMonitor"
        launch_confirmed
        """
        let syntax = try await Shell.run("/bin/bash", arguments: ["-n", "-c", UpdateSecurity.installerScript])
        XCTAssertEqual(syntax.status, 0, syntax.stderr)
        func accepted(target: URL) async throws -> Bool {
            let result = try await Shell.run("/bin/bash", arguments: ["-c", check, "check", folder.path, target.path, token])
            return result.status == 0
        }
        func receipt(_ id: String, _ version: String) throws {
            try "\(id)\n\(version)\n\(bundle.path)\n\(pid)\n".write(to: ready, atomically: true, encoding: .utf8)
        }
        let missing = try await accepted(target: bundle)
        XCTAssertFalse(missing)
        try receipt(token, "1.2.2")
        let outdated = try await accepted(target: bundle)
        XCTAssertFalse(outdated)
        try receipt(UUID().uuidString, "1.2.3")
        let stale = try await accepted(target: bundle)
        XCTAssertFalse(stale)
        try receipt(token, "1.2.3")
        let wrongCopy = try await accepted(target: folder.appendingPathComponent("Other.app"))
        XCTAssertFalse(wrongCopy)
        let valid = try await accepted(target: bundle)
        XCTAssertTrue(valid)
        process.terminate()
        process.waitUntilExit()
        let exited = try await accepted(target: bundle)
        XCTAssertFalse(exited)

        let backup = folder.appendingPathComponent("previous.app")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        try Data("previous".utf8).write(to: backup.appendingPathComponent("marker"))
        let rollback = UpdateSecurity.restoreBackup + "\nTARGET=\"$1\"\nBACKUP_APP=\"$2\"\nrestore_backup"
        let result = try await Shell.run("/bin/bash", arguments: ["-c", rollback, "restore", bundle.path, backup.path])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(try Data(contentsOf: bundle.appendingPathComponent("marker")), Data("previous".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: executable.path))
    }

    func testManifestAndArtifactMustMatchReleaseContract() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let artifact = directory.appendingPathComponent("LocalMonitor.dmg")
        try Data("abc".utf8).write(to: artifact)

        let valid = UpdateManifest(
            version: "1.2.3",
            asset: "LocalMonitor.dmg",
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            bundleIdentifier: "dev.local.LocalMonitor",
            teamIdentifier: "66K3EFBVB6"
        )
        XCTAssertNoThrow(try verify(valid, artifact: artifact))

        let wrongTeam = UpdateManifest(
            version: valid.version,
            asset: valid.asset,
            sha256: valid.sha256,
            bundleIdentifier: valid.bundleIdentifier,
            teamIdentifier: "OTHERTEAM"
        )
        XCTAssertThrowsError(try verify(wrongTeam, artifact: artifact)) {
            XCTAssertEqual($0 as? UpdateSecurityError, .teamIdentifierMismatch)
        }
    }

    private func verify(_ manifest: UpdateManifest, artifact: URL) throws {
        try UpdateSecurity.verify(
            manifest: manifest,
            artifactURL: artifact,
            expectedVersion: "1.2.3",
            expectedAsset: "LocalMonitor.dmg",
            expectedBundleIdentifier: "dev.local.LocalMonitor"
        )
    }
}
