import Foundation

struct ProjectInspector {
    func inspect(_ projects: [LocalProject]) async -> [UUID: ProjectIdentity] {
        var identities: [UUID: ProjectIdentity] = [:]
        var members: [URL: [UUID]] = [:]
        for project in projects {
            guard !Task.isCancelled else { return [:] }
            identities[project.id] = ProjectIdentity(branch: nil, packageName: project.name, framework: project.kind,
                                                     hasNodeModules: false, hasEnvFile: false)
            if let root = Self.worktree(for: project.folderURL) {
                members[root, default: []].append(project.id)
            }
        }
        var queue = members.keys.makeIterator()
        await withTaskGroup(of: (URL, String?).self) { group in
            for _ in 0..<3 {
                guard let root = queue.next() else { break }
                group.addTask { (root, await gitBranch(in: root)) }
            }
            for await (root, branch) in group {
                if Task.isCancelled { group.cancelAll(); break }
                for id in members[root] ?? [] { identities[id]?.branch = branch }
                if let next = queue.next() { group.addTask { (next, await gitBranch(in: next)) } }
            }
        }
        return identities
    }

    static func worktree(for url: URL) -> URL? {
        var directory = url.standardizedFileURL.resolvingSymlinksInPath()
        while directory.path != "/" {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) { return directory }
            let parent = directory.deletingLastPathComponent()
            guard parent != directory else { break }
            directory = parent
        }
        return nil
    }

    private func gitBranch(in folderURL: URL) async -> String? {
        guard
            let result = try? await Shell.run(
                "/usr/bin/git",
                arguments: ["-C", folderURL.path, "branch", "--show-current"],
                timeout: 2
            ),
            result.status == 0
        else {
            return nil
        }

        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
    }
}

private extension String {
    var nilIfBlank: String? {
        isEmpty ? nil : self
    }
}
