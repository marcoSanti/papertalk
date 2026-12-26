// A failed server check in Settings (LLM or speech): what went wrong, and the server's own reply.

import Foundation

extension FormNote {
    /// `error` as a problem line, with the server's reply when it carries one.
    init(_ error: Error) {
        self.init(text: error.localizedDescription, isError: true, details: (error as? ServerCheckFailure)?.details)
    }
}

/// Why a server check failed, with the request and the raw reply for the Details button.
struct ServerCheckFailure: LocalizedError, Equatable {
    /// The problem, in the app's words.
    let message: String
    /// The request, the status and the reply; nil when nothing was sent.
    let details: String?

    var errorDescription: String? { message }

    /// `error`, explained by the `exchange` it came from.
    init(_ error: Error, exchange: ServerExchange?) {
        message = error.localizedDescription
        details = exchange.map(Self.details)
    }

    /// The request, the status (when something answered) and the reply, on lines of their own.
    static func details(_ e: ServerExchange) -> String {
        [e.request, e.status.map { "HTTP \($0)" }, "",
         e.body.isEmpty ? L("The server sent an empty reply.") : e.body]
            .compactMap { $0 }.joined(separator: "\n")
    }
}
