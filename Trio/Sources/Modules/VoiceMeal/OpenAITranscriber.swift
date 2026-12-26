import Foundation

protocol VoiceMealTranscribing {
    /// The spoken words of an m4a recording; empty when nobody spoke.
    func transcribe(_ audio: Data) async throws -> String
}

/// One multipart call to OpenAI's transcription endpoint over URLSession — no SDK (spec: Decisions).
/// Only the recording and fixed hints leave the phone. The key never reaches a log or an error.
struct OpenAITranscriber: VoiceMealTranscribing {
    static let model = "gpt-transcribe"
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    static let timeout: TimeInterval = 30
    static let languages = ["pl", "en"]
    /// Brand names are what a speech model gets wrong first. Hints only. The API rejects `<`, `>` and line breaks.
    static let keywords = [
        "Winiary", "Pudliszki", "Łowicz", "Piątnica", "Mlekovita", "Łaciate", "Krakus", "Wedel", "Tymbark", "Hortex"
    ]

    private let apiKey: String?
    private let transport: OpenAIMealParser.Transport

    init(
        apiKey: String? = VoiceMeal.bundledAPIKey(),
        transport: @escaping OpenAIMealParser.Transport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.apiKey = apiKey
        self.transport = transport
    }

    func transcribe(_ audio: Data) async throws -> String {
        let (data, response) = try await transport(makeRequest(audio))
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw VoiceMealDictationError.http(status: http.statusCode)
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            throw VoiceMealDictationError.invalidResponse
        }
        return answer.text
    }

    private struct Answer: Decodable { let text: String }

    func makeRequest(_ audio: Data, boundary: String = UUID().uuidString) throws -> URLRequest {
        guard let apiKey, !apiKey.isEmpty else { throw VoiceMealDictationError.missingAPIKey }

        let fields = [("model", Self.model)]
            + Self.languages.map { ("languages[]", $0) }
            + Self.keywords.map { ("keywords[]", $0) }
        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data(
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"meal.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n"
                .utf8
        ))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: Self.endpoint, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
}
