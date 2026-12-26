// What the forms need from outside the app: the servers' lists and the chosen PDF's bytes.

import Foundation

extension AppStore {
    /// Ask the endpoint in `form` for its models. Throws a `ServerCheckFailure`.
    func fetchModels(_ form: LLMSettingsForm) async throws -> [String] {
        let log = ServerLog()
        do {
            return try await LocalPipeline(baseUrl: form.trimmedBaseURL, apiKey: form.effectiveKey(), model: form.model)
                .listModels(log: log)
        } catch {
            throw ServerCheckFailure(error, exchange: log.last)
        }
    }

    /// Ask the speech server in `form` for its models and voices.
    nonisolated static func fetchCatalog(_ form: SpeechSettingsForm) async -> SpeechCatalog {
        let log = ServerLog()
        let client = RemoteSpeechClient(settings: form.requestSettings, apiKey: form.requestKey(), attempts: 1,
                                        log: log)
        do {
            let models = try await client.listModels()
            let voices = try await client.listVoices()
            return SpeechCatalog(models: models, voices: voices)
        } catch {
            let failure = ServerCheckFailure(error, exchange: log.last)
            return SpeechCatalog(error: failure.message, details: failure.details)
        }
    }

    /// The chosen PDF's bytes; nil, with a toast saying why, when it can't be read.
    func readPDF(_ url: URL) -> Data? {
        do { return try PDFFile.read(url) } catch { show(error.localizedDescription); return nil }
    }
}
