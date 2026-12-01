import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct CaptionBatch: Sendable {
    public let captions: [String: String]
    public let issues: [ScanIssue]

    public func applying(to review: Review) -> Review {
        var updated = review
        for index in updated.photos.indices {
            guard let caption = captions[updated.photos[index].id],
                  updated.photos[index].metadata.description != caption else { continue }
            updated.photos[index].metadata.description = caption
            updated.photos[index].approved = false
        }
        return updated
    }
}

public struct ClaudeCaptioner: Sendable {
    public static let defaultModel = "claude-sonnet-5"

    private let apiKey: String
    private let model: String

    public init(apiKey: String, model: String = Self.defaultModel) throws {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw WorkflowError.message("Enter a Claude API key.")
        }
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw WorkflowError.message("Enter a Claude model ID.") }
        self.apiKey = key
        self.model = name
    }

    public func describe(_ photos: [PhotoEntry]) async throws -> CaptionBatch {
        #if os(macOS)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var captions = [String: String]()
        var issues = [ScanIssue]()
        for photo in photos {
            try Task.checkCancellation()
            do {
                let jpeg = try photo.jpegPreview(pixels: 1024)
                captions[photo.id] = try await caption(for: jpeg, session: session)
            } catch {
                try Task.checkCancellation()
                issues.append(ScanIssue(path: photo.relativePath, message: error.localizedDescription))
                if let response = error as? ResponseError, [401, 403, 404, 429].contains(response.status) { break }
            }
        }
        return CaptionBatch(captions: captions, issues: issues)
        #else
        throw WorkflowError.message("Claude caption previews require ImageIO on macOS.")
        #endif
    }

    private func caption(for jpeg: Data, session: URLSession) async throws -> String {
        let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "max_tokens": 200,
            "messages": [["role": "user", "content": [
                ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
                ["type": "text", "text": "Describe the visible subjects, colors, and setting of this photo in one or two sentences. Mention floral details when present. Return only the caption."],
            ]]],
        ])
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw ResponseError(status: status) }
        let message = try JSONDecoder().decode(Message.self, from: data)
        let caption = message.content.compactMap { $0.type == "text" ? $0.text : nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !caption.isEmpty else { throw WorkflowError.message("Claude returned no caption.") }
        return caption
    }

    private struct Message: Decodable {
        struct Block: Decodable { let type: String; let text: String? }
        let content: [Block]
    }

    private struct ResponseError: LocalizedError {
        let status: Int
        var errorDescription: String? { "Claude returned HTTP \(status)." }
    }
}
