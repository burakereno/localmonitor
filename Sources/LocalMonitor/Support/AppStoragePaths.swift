import Foundation

enum AppStoragePaths {
    static let directory = directoryName(for: Bundle.main.bundleIdentifier)

    static func directoryName(for identifier: String?) -> String {
        identifier == "dev.local.LocalMonitor" ? "Local Monitor" : "Local Monitor Development"
    }
}
