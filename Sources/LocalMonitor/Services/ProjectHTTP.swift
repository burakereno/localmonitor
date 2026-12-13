import Foundation

/// Page and health requests must stay on the original scheme, host and port.
/// A declared external icon, when enabled, starts its own request.
final class ProjectHTTP: NSObject, URLSessionTaskDelegate {
    static let health = session(cache: false)
    static let icons = session(cache: true)
    static let retries = ServerRetryDates()

    private static func session(cache: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = cache ? URLCache(memoryCapacity: 16_000_000, diskCapacity: 0) : nil
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config, delegate: ProjectHTTP(), delegateQueue: nil)
    }

    static func sameOrigin(_ first: URL?, _ second: URL?) -> Bool {
        guard let first, let second, second.user == nil, second.password == nil else { return false }
        return first.scheme?.lowercased() == second.scheme?.lowercased()
            && first.host?.lowercased() == second.host?.lowercased() && first.port == second.port
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest, Self.sameOrigin(original.url, request.url),
              (task.currentRequest?.httpMethod ?? "GET") == request.httpMethod else {
            completionHandler(nil)
            return
        }
        var redirected = request
        redirected.setValue(original.value(forHTTPHeaderField: "Host"), forHTTPHeaderField: "Host")
        completionHandler(redirected)
    }
}

actor ServerRetryDates {
    private var dates: [String: Date] = [:]

    func canRequest(_ request: URLRequest) -> Bool {
        let now = Date()
        dates = dates.filter { $0.value > now }
        return dates[key(request)] == nil
    }

    func record(_ response: HTTPURLResponse, for request: URLRequest) {
        guard [429, 503].contains(response.statusCode),
              let value = response.value(forHTTPHeaderField: "Retry-After") else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        let date = Int(value).map { Date().addingTimeInterval(TimeInterval($0)) } ?? formatter.date(from: value)
        if let date, date > Date() { dates[key(request)] = date }
    }

    private func key(_ request: URLRequest) -> String {
        (request.url?.scheme ?? "") + "://" + (request.value(forHTTPHeaderField: "Host") ?? request.url?.host ?? "")
    }
}
