import Foundation
import ImageIO

actor ProjectIconIndex {
    struct Icon: Sendable {
        let bytes: Data?
        let local: Bool
    }

    private struct Entry {
        let page: URL?
        let stamps: [FileStamp]
    }

    private var entries: [String: Entry] = [:]
    private var retained: Set<String>?

    func changes(for projects: [LocalProject], store: ProjectFaviconStore, prune: Bool) -> [String: Icon] {
        let paths = Set(projects.map(\.path))
        if prune, retained != paths {
            entries = entries.filter { paths.contains($0.key) }
            store.retainImages(for: paths)
            retained = paths
        }
        var changes: [String: Icon] = [:]
        var visited = Set<String>()
        for project in projects where visited.insert(project.path).inserted {
            if Task.isCancelled { break }
            if let entry = entries[project.path], entry.page == project.localURL, entry.stamps.allSatisfy(\.unchanged) { continue }
            var tracked: [URL] = []
            let files = faviconURLs(for: project, tracking: &tracked)
            let stamps = Set(files + tracked).map(FileStamp.init)
            entries[project.path] = Entry(page: project.localURL, stamps: stamps)
            let bytes = files.lazy.compactMap { Self.imageData(at: $0) }.first
            changes[project.path] = Icon(bytes: bytes ?? store.data(for: project.path), local: bytes != nil)
        }
        return changes
    }

    private static func imageData(at url: URL) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 2_000_000,
              let data = try? Data(contentsOf: url), data.count <= 2_000_000 else { return nil }
        return thumbnail(data)
    }

    static func thumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            // AppKit can render SVG on systems where ImageIO has no SVG decoder.
            return String(decoding: data.prefix(1_024), as: UTF8.self).contains("<svg") ? data : nil
        }
        if let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
           width <= 128, height <= 128, CGImageSourceGetCount(source) == 1 {
            return data
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 128,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private func faviconURLs(for project: LocalProject, tracking: inout [URL]) -> [URL] {
        let root = URL(fileURLWithPath: project.path, isDirectory: true)
        tracking.append(root)
        tracking += ["public", "src/app", "app"].map { root.appendingPathComponent($0) }
        let exactCandidates = [
            "public/favicon.png",
            "public/favicon512.png",
            "public/favicon64.png",
            "public/apple-touch-icon.png",
            "public/icon.png",
            "src/app/icon.png",
            "src/app/favicon.ico",
            "app/icon.png",
            "app/favicon.ico",
            "favicon.png",
            "favicon.ico",
            "public/favicon.svg",
            "public/icon.svg",
            "src/app/icon.svg",
            "app/icon.svg",
            "favicon.svg"
        ]

        let exactURLs = exactCandidates
            .map { root.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        var seen = Set<URL>()
        return (ProjectLocalFaviconResolver().iconURLs(for: project, tracking: &tracking) + exactURLs + discoveredFaviconURLs(in: root))
            .filter { seen.insert($0).inserted }
    }

    private func discoveredFaviconURLs(in root: URL) -> [URL] {
        let searchRoots = [
            root.appendingPathComponent("public", isDirectory: true),
            root.appendingPathComponent("src/app", isDirectory: true),
            root.appendingPathComponent("app", isDirectory: true),
            root
        ]

        var seen = Set<String>()
        var urls: [URL] = []

        for directory in searchRoots {
            guard
                let contents = try? FileManager.default.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil
                )
            else {
                continue
            }

            for url in contents where isFaviconCandidate(url) {
                guard !seen.contains(url.path) else { continue }
                seen.insert(url.path)
                urls.append(url)
            }
        }

        return urls.sorted { lhs, rhs in
            faviconPriority(lhs) < faviconPriority(rhs)
        }
    }

    private func isFaviconCandidate(_ url: URL) -> Bool {
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()
        let supportedExtensions = ["png", "jpg", "jpeg", "ico", "svg"]

        return supportedExtensions.contains(ext)
            && (name.contains("favicon") || name == "icon" || name.contains("apple-touch-icon"))
    }

    private func faviconPriority(_ url: URL) -> Int {
        switch url.pathExtension.lowercased() {
        case "png":
            return 0
        case "jpg", "jpeg":
            return 1
        case "ico":
            return 2
        case "svg":
            return 3
        default:
            return 4
        }
    }
}
