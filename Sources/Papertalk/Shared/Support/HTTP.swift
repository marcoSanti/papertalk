// What every HTTP client in the app does the same way.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension URL {
    /// `text` as an http(s) URL with a host; nil for anything else (typed URLs can be anything).
    static func web(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }
}

extension URLRequest {
    /// Send `token` as a bearer token; nothing when it's empty.
    mutating func setBearer(_ token: String) {
        if !token.isEmpty { setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    }
}

extension URLResponse {
    /// The HTTP status; nil for a response that isn't HTTP.
    var httpStatus: Int? { (self as? HTTPURLResponse)?.statusCode }
    /// An HTTP answer with a 2xx status.
    var isSuccess: Bool { httpStatus.map { (200..<300).contains($0) } ?? false }
}

/// The wait between tries of a failed request.
enum RetryDelay {
    /// Nanoseconds to wait after try `attempt` (from 0): 1 s, 2 s, 4 s… at most 8 s.
    static func after(attempt: Int) -> UInt64 { UInt64(min(1 << attempt, 8)) * 1_000_000_000 }
}

/// One request and what came back, kept so Settings can show why a server check failed.
struct ServerExchange: Equatable {
    /// The request's method and URL, without any password in it.
    let request: String
    /// The HTTP status; nil when nothing answered.
    let status: Int?
    /// The reply as sent (cut to `maxBody`), or the system's error when nothing answered.
    /// The API key is masked, as some servers repeat it.
    let body: String

    /// Characters of a reply that are kept: enough for any error, not a whole web page.
    static let maxBody = 4000

    /// A reply from the server.
    init(_ req: URLRequest, reply data: Data, status: Int?) {
        self.init(req, text: String(decoding: data, as: UTF8.self), status: status)
    }

    /// No reply: `error` says why.
    init(_ req: URLRequest, error: Error) {
        let e = error as NSError
        self.init(req, text: "\(e.localizedDescription) (\(e.domain) \(e.code))", status: nil)
    }

    private init(_ req: URLRequest, text: String, status: Int?) {
        var url = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        url?.password = nil
        request = "\(req.httpMethod ?? "GET") \(url?.string ?? "")"
        self.status = status
        let key = (req.value(forHTTPHeaderField: "Authorization") ?? "").replacingOccurrences(of: "Bearer ", with: "")
        let masked = key.isEmpty ? text : text.replacingOccurrences(of: key, with: "•••")
        let trimmed = masked.trimmingCharacters(in: .whitespacesAndNewlines)
        body = trimmed.count > Self.maxBody ? trimmed.prefix(Self.maxBody) + "…" : trimmed
    }
}

/// Remembers a client's latest exchange. When a check fails, that is the one that failed it.
final class ServerLog: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: ServerExchange?

    /// The latest exchange; nil before the first (e.g. the URL wasn't valid).
    var last: ServerExchange? { lock.withLock { latest } }
    /// Replace the latest exchange.
    func record(_ exchange: ServerExchange) { lock.withLock { latest = exchange } }
}
