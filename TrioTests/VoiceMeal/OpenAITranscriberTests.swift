import Foundation
import Testing

@testable import Trio

@Suite("OpenAI transcriber") struct OpenAITranscriberTests {
    private func transcriber(
        status: Int = 200,
        body: String = #"{"text":"dwa jajka","languages":[{"code":"pl"}]}"#
    ) -> OpenAITranscriber {
        OpenAITranscriber(apiKey: "sk-secret") { request in
            (
                Data(body.utf8),
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            )
        }
    }

    @Test("Multipart request: model, both languages, keywords, the audio, closing boundary") func request() throws {
        let audio = Data([0x00, 0xFF, 0x0D, 0x0A, 0x2D])
        let request = try OpenAITranscriber(apiKey: "sk-secret").makeRequest(audio, boundary: "B")
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 30)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-secret")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=B")

        let body = try #require(request.httpBody)
        func part(_ name: String, _ value: String) -> Data {
            Data("--B\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        #expect(body.range(of: part("model", "gpt-transcribe")) != nil)
        #expect(body.range(of: part("languages[]", "pl")) != nil)
        #expect(body.range(of: part("languages[]", "en")) != nil)
        #expect(body.range(of: part("keywords[]", "Piątnica")) != nil)
        // The API refuses `language` next to `languages[]`.
        #expect(body.range(of: Data("name=\"language\"".utf8)) == nil)
        let tail = Data(
            "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"meal.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8
        ) + audio + Data("\r\n--B--\r\n".utf8)
        #expect(body.suffix(tail.count) == tail)
    }

    @Test("Keywords carry no character the API rejects") func keywords() {
        #expect(OpenAITranscriber.keywords.allSatisfy { $0.rangeOfCharacter(from: CharacterSet(charactersIn: "<>\r\n")) == nil })
    }

    @Test("Answer text is returned; silence is an empty text") func answers() async throws {
        #expect(try await transcriber().transcribe(Data([1])) == "dwa jajka")
        #expect(try await transcriber(body: #"{"text":"","languages":[]}"#).transcribe(Data([1])) == "")
    }

    @Test("HTTP error: only the status, never the key or the body") func httpError() async {
        let error = await #expect(throws: VoiceMealDictationError.self) {
            try await transcriber(status: 401, body: "sk-secret").transcribe(Data([1]))
        }
        #expect(error == .http(status: 401))
        #expect(error?.localizedDescription.contains("401") == true)
        #expect(error?.localizedDescription.contains("sk-secret") == false)
    }

    @Test("Unreadable answer") func unreadable() async {
        await #expect(throws: VoiceMealDictationError.invalidResponse) {
            try await transcriber(body: "{}").transcribe(Data([1]))
        }
    }

    @Test("No key: refused before any request", arguments: [nil, ""] as [String?]) func noKey(key: String?) async {
        let transcriber = OpenAITranscriber(apiKey: key) { _ in
            Issue.record("must not send")
            throw URLError(.badURL)
        }
        await #expect(throws: VoiceMealDictationError.missingAPIKey) { try await transcriber.transcribe(Data([1])) }
    }

    @Test("A recording with clearly less audio than time passed is cut off") func cutOff() {
        #expect(!VoiceMealRecordingFile.isCutOff(recorded: 9.2, elapsed: 10))
        #expect(VoiceMealRecordingFile.isCutOff(recorded: 6, elapsed: 10))
    }

    @Test("A new recording file starts in an emptied folder") func sweepsLeftovers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceMealTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = try VoiceMealRecordingFile.fresh(in: folder)
        try Data([1]).write(to: old)
        let new = try VoiceMealRecordingFile.fresh(in: folder)
        #expect(new != old)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}
