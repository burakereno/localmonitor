import Foundation

struct FileStamp: Equatable, Sendable {
    let url: URL
    let modified: Date?
    let size: UInt64?
    let inode: UInt64?

    init(_ url: URL) {
        self.url = url
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        modified = attributes?[.modificationDate] as? Date
        size = (attributes?[.size] as? NSNumber)?.uint64Value
        inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    var unchanged: Bool { self == FileStamp(url) }
}

actor ProjectMetadataIndex {
    struct Entry: Sendable {
        let stamps: [FileStamp]
        let name: String?
        let hosts: [String]
    }

    private var folders: [String: Entry] = [:]

    func refresh(_ projects: [LocalProject]) -> [String: Entry] {
        let paths = Set(projects.flatMap { [$0.path, $0.workspaceRootPath ?? $0.path] })
        folders = folders.filter { paths.contains($0.key) }
        for path in paths {
            if Task.isCancelled { break }
            if let cached = folders[path], cached.stamps.allSatisfy(\.unchanged) { continue }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let files = ["package.json", "next.config.ts", "next.config.mjs", "next.config.js"]
            folders[path] = Entry(stamps: files.map { FileStamp(folder.appendingPathComponent($0)) },
                                  name: ProjectDetector.packageName(in: folder),
                                  hosts: LocalHostname.detectedHosts(in: folder))
        }
        return folders
    }
}
