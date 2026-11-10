import Foundation
import Testing

@testable import Trio

@Suite("OpenAI meal parser") struct OpenAIMealParserTests {
    static let key = "sk-test-not-a-real-key"

    /// Shape of a real gpt-6.1-terra answer (2026-11-10) to "Zjadłem 2 jajka i łyżkę majonezu Winiary".
    static let eggsAndMayo = #"""
    {"items":[{"name":"Jajka","brand":null,"quantity":2,"unit":"sztuki","grams_estimate":100,"confidence":0.95,"assumption":"Około 50 g na jajko bez skorupki."},{"name":"Majonez","brand":"Winiary","quantity":1,"unit":"łyżka","grams_estimate":15,"confidence":0.98,"assumption":"Jedna łyżka to około 15 g."}]}
    """#

    static func completion(content: String?, refusal: String? = nil, finish: String = "stop") -> Data {
        var message: [String: Any] = ["role": "assistant"]
        message["content"] = content ?? NSNull()
        message["refusal"] = refusal ?? NSNull()
        let body: [String: Any] = ["choices": [["message": message, "finish_reason": finish]]]
        return try! JSONSerialization.data(withJSONObject: body)
    }

    static func parser(status: Int = 200, body: Data) -> OpenAIMealParser {
        OpenAIMealParser(apiKey: key) { request in
            (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    static func json(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        let object = try JSONSerialization.jsonObject(with: data)
        return try #require(object as? [String: Any])
    }

    // MARK: - Request

    @Test("Text request: endpoint, auth header, model, strict schema") func textRequest() throws {
        let request = try OpenAIMealParser(apiKey: Self.key).makeRequest(VoiceMealInput(transcript: "2 jajka"))
        #expect(request.url == OpenAIMealParser.endpoint)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.key)")

        let body = try Self.json(request)
        #expect(body["model"] as? String == "gpt-6.1-terra")
        let format = try #require(body["response_format"] as? [String: Any])
        let schema = try #require(format["json_schema"] as? [String: Any])
        #expect(schema["strict"] as? Bool == true)
        let messages = try #require(body["messages"] as? [[String: Any]])
        let user = try #require(messages.last?["content"] as? [[String: Any]])
        #expect(user.count == 1)
        #expect(user[0]["text"] as? String == "2 jajka")
    }

    @Test("Photo goes as a base64 JPEG data URL next to the text") func photoRequest() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        let request = try OpenAIMealParser(apiKey: Self.key)
            .makeRequest(VoiceMealInput(transcript: "rogal", imageJPEG: jpeg))
        let body = try Self.json(request)
        let user = try #require((body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
        let image = try #require(user.last?["image_url"] as? [String: Any])
        #expect(image["url"] as? String == "data:image/jpeg;base64,\(jpeg.base64EncodedString())")
    }

    @Test("Photo-only request has just the image_url part; prompt covers the no-words case") func photoOnlyRequest() throws {
        let request = try OpenAIMealParser(apiKey: Self.key)
            .makeRequest(VoiceMealInput(transcript: nil, imageJPEG: Data([0xFF, 0xD8])))
        let body = try Self.json(request)
        let user = try #require((body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
        #expect(user.map { $0["type"] as? String } == ["image_url"])
        #expect(OpenAIMealParser.systemPrompt.contains("only a photo is given"))
    }

    @Test(
        "Corrections ride in the text part after the transcript; photo-only corrections have no empty text"
    ) func correctionsRequest() throws {
        let line = "Corrections by the user (use these amounts): Jajka 120 g"
        let parser = OpenAIMealParser(apiKey: Self.key)
        let jpeg = Data([0xFF, 0xD8])

        func userParts(_ input: VoiceMealInput) throws -> [[String: Any]] {
            let body = try Self.json(parser.makeRequest(input))
            return try #require((body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
        }

        let both = try userParts(VoiceMealInput(transcript: "dwa jajka", imageJPEG: jpeg, corrections: line))
        #expect(both.map { $0["type"] as? String } == ["text", "image_url"])
        #expect(both.first?["text"] as? String == "dwa jajka\n\n\(line)")

        let photoOnly = try userParts(VoiceMealInput(transcript: nil, imageJPEG: jpeg, corrections: line))
        #expect(photoOnly.map { $0["type"] as? String } == ["text", "image_url"])
        #expect(photoOnly.first?["text"] as? String == line)

        let blank = try userParts(VoiceMealInput(transcript: "  ", imageJPEG: jpeg, corrections: " "))
        #expect(blank.map { $0["type"] as? String } == ["image_url"])
    }

    @Test("Prompt: user corrections override transcript and photo; strict schema stays") func correctionsPrompt() throws {
        let prompt = OpenAIMealParser.systemPrompt
        #expect(prompt.contains("User corrections override both the words and the photo"))
        #expect(prompt.contains("Already confirmed by the user, do not list again"))
        #expect(prompt.contains("Removed by the user"))
        let body = try Self.json(OpenAIMealParser(apiKey: Self.key).makeRequest(VoiceMealInput(transcript: "x")))
        let format = try #require(body["response_format"] as? [String: Any])
        let schema = try #require(format["json_schema"] as? [String: Any])
        #expect(schema["strict"] as? Bool == true)
    }

    @Test(
        "Transcript + photo in one request: text and image_url parts, prompt carries the precedence rule"
    ) func transcriptAndPhoto() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        let request = try OpenAIMealParser(apiKey: Self.key)
            .makeRequest(VoiceMealInput(transcript: "jajka 150 g", imageJPEG: jpeg))
        let body = try Self.json(request)
        let messages = try #require(body["messages"] as? [[String: Any]])
        let user = try #require(messages.last?["content"] as? [[String: Any]])
        #expect(user.map { $0["type"] as? String } == ["text", "image_url"])
        #expect(user[0]["text"] as? String == "jajka 150 g")
        let system = try #require(messages.first?["content"] as? String)
        #expect(system.contains("the words decide which foods and every amount the person said"))
        #expect(system.contains("Never change an amount the person stated"))
        #expect(system.contains("not mentioned"))
    }

    @Test("No key → no request") func missingKey() {
        #expect(throws: MealParserError.missingAPIKey) {
            try OpenAIMealParser(apiKey: nil).makeRequest(VoiceMealInput(transcript: "jajko"))
        }
        #expect(throws: MealParserError.missingAPIKey) {
            try OpenAIMealParser(apiKey: "").makeRequest(VoiceMealInput(transcript: "jajko"))
        }
    }

    @Test("Empty input → no request") func emptyInput() {
        #expect(throws: MealParserError.emptyInput) {
            try OpenAIMealParser(apiKey: Self.key).makeRequest(VoiceMealInput(transcript: "   "))
        }
    }

    @Test("Unexpanded build setting counts as no key") func unexpandedKey() {
        final class FakeBundle: Bundle, @unchecked Sendable {
            let value: String?
            init(_ value: String?) { self.value = value
                super.init() }

            override func object(forInfoDictionaryKey _: String) -> Any? { value }
        }
        #expect(VoiceMeal.bundledAPIKey(FakeBundle("$(OPENAI_API_KEY)")) == nil)
        #expect(VoiceMeal.bundledAPIKey(FakeBundle("")) == nil)
        #expect(VoiceMeal.bundledAPIKey(FakeBundle(nil)) == nil)
        #expect(VoiceMeal.bundledAPIKey(FakeBundle(" sk-abc ")) == "sk-abc")
    }

    // MARK: - Response

    @Test("Real answer shape decodes into items") func decodesItems() async throws {
        let items = try await Self.parser(body: Self.completion(content: Self.eggsAndMayo))
            .parse(VoiceMealInput(transcript: "Zjadłem 2 jajka i łyżkę majonezu Winiary"))
        #expect(items.count == 2)
        #expect(items[0].name == "Jajka")
        #expect(items[0].gramsEstimate == 100)
        #expect(items[0].brand == nil)
        #expect(items[1].brand == "Winiary")
        #expect(items[1].gramsEstimate == 15)
        #expect(items.allSatisfy { $0.isEstimate })
    }

    @Test("HTTP error surfaces the status and never the key") func httpError() async {
        let parser = Self.parser(status: 401, body: Data("{}".utf8))
        do {
            _ = try await parser.parse(VoiceMealInput(transcript: "jajko"))
            Issue.record("expected an error")
        } catch {
            #expect(error as? MealParserError == .http(status: 401))
            #expect(!error.localizedDescription.contains(Self.key))
        }
    }

    @Test("Refusal → error, no items") func refusal() async {
        let parser = Self.parser(body: Self.completion(content: nil, refusal: "no"))
        await #expect(throws: MealParserError.refused("no")) {
            try await parser.parse(VoiceMealInput(transcript: "x"))
        }
    }

    @Test("Truncated or non-JSON answer → invalid response") func invalid() async {
        for body in [
            Self.completion(content: "not json"),
            Self.completion(content: Self.eggsAndMayo, finish: "length"),
            Data("garbage".utf8)
        ] {
            await #expect(throws: MealParserError.invalidResponse) {
                try await Self.parser(body: body).parse(VoiceMealInput(transcript: "x"))
            }
        }
    }

    @Test("Implausible grams or confidence are rejected, not clamped") func implausible() async {
        let tooHeavy =
            #"{"items":[{"name":"Chleb","brand":null,"quantity":1,"unit":"szt","grams_estimate":5000,"confidence":0.9,"assumption":null}]}"#
        let zero =
            #"{"items":[{"name":"Chleb","brand":null,"quantity":1,"unit":"szt","grams_estimate":0,"confidence":0.9,"assumption":null}]}"#
        let badConfidence =
            #"{"items":[{"name":"Chleb","brand":null,"quantity":1,"unit":"szt","grams_estimate":30,"confidence":7,"assumption":null}]}"#
        for content in [tooHeavy, zero, badConfidence] {
            do {
                _ = try await Self.parser(body: Self.completion(content: content)).parse(VoiceMealInput(transcript: "x"))
                Issue.record("expected implausible for \(content)")
            } catch {
                guard case .implausible = error as? MealParserError else {
                    Issue.record("wrong error \(error)")
                    continue
                }
            }
        }
    }
}
