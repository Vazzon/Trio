import Foundation

/// Calls the OpenAI Chat Completions REST API directly over URLSession — no SDK (spec: Decisions).
/// Only the transcript and/or the photo leave the phone. The key never reaches a log or an error.
struct OpenAIMealParser: MealParser {
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    static let model = "gpt-6.1-terra"
    static let endpoint = URL(string: "https://api.openai.com/v1/chat/completions")!
    static let timeout: TimeInterval = 30

    private let apiKey: String?
    private let transport: Transport

    init(
        apiKey: String? = VoiceMeal.bundledAPIKey(),
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.apiKey = apiKey
        self.transport = transport
    }

    func parse(_ input: VoiceMealInput) async throws -> [ParsedFoodItem] {
        let request = try makeRequest(input)
        let (data, response) = try await transport(request)
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw MealParserError.http(status: http.statusCode)
        }
        return try Self.decode(data)
    }

    // MARK: - Request

    func makeRequest(_ input: VoiceMealInput) throws -> URLRequest {
        guard let apiKey, !apiKey.isEmpty else { throw MealParserError.missingAPIKey }
        guard !input.isEmpty else { throw MealParserError.emptyInput }

        var content: [[String: Any]] = []
        if let text = Self.userText(input) {
            content.append(["type": "text", "text": text])
        }
        if let jpeg = input.imageJPEG {
            content.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]
            ])
        }

        let body: [String: Any] = [
            "model": Self.model,
            "messages": [
                ["role": "system", "content": Self.systemPrompt],
                ["role": "user", "content": content]
            ],
            "response_format": [
                "type": "json_schema",
                "json_schema": ["name": "meal", "strict": true, "schema": Self.schema]
            ]
        ]

        var request = URLRequest(url: Self.endpoint, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Transcript, then the user's corrections line; nil when both are empty (never an empty text part).
    static func userText(_ input: VoiceMealInput) -> String? {
        let parts = [input.transcript, input.corrections]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    static let systemPrompt = """
    You extract the foods a person ate from their words (Polish or English) and/or a photo of the meal.
    Return one item per food. List cooking fats, sauces and toppings (butter, oil, cream, mayonnaise) as \
    separate items whenever they are mentioned or clearly visible.
    grams_estimate: edible grams of that item. When the amount is not stated in grams, estimate it and \
    say how in `assumption` (e.g. "1 egg ≈ 50 g"); otherwise `assumption` is null.
    brand: only when named or printed on the package, else null.
    confidence: 0–1 for name and amount together.
    Never invent foods that are not mentioned or visible. Ignore anything that is not food or drink.
    When both words and a photo are given: the words decide which foods and every amount the person said. \
    The photo may add a food that is visible but not mentioned, only when it is clearly part of the meal, \
    may identify the brand or kind of a food, and may estimate amounts the person did not say \
    (then set `assumption`, so the item counts as an estimate). Never change an amount the person stated.
    When only a photo is given (no words): identify the foods that are visible and estimate every amount, \
    setting `assumption` on every item (e.g. "1 slice ≈ 40 g").
    A line "Already confirmed by the user, do not list again" names foods the person already settled after \
    reviewing; a line "Removed by the user" names foods they deleted. User corrections override both the words \
    and the photo: never return a confirmed or removed food, and return only the other foods, as above.
    Do not compute nutrition values.
    """

    static let schema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["items"],
        "properties": [
            "items": [
                "type": "array",
                "items": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["name", "brand", "quantity", "unit", "grams_estimate", "confidence", "assumption"],
                    "properties": [
                        "name": ["type": "string"],
                        "brand": ["type": ["string", "null"]],
                        "quantity": ["type": "number"],
                        "unit": ["type": "string"],
                        "grams_estimate": ["type": "number"],
                        "confidence": ["type": "number"],
                        "assumption": ["type": ["string", "null"]]
                    ]
                ]
            ]
        ]
    ]

    // MARK: - Response

    private struct Completion: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
                let refusal: String?
            }

            let message: Message
            let finish_reason: String?
        }

        let choices: [Choice]
    }

    private struct Payload: Decodable { let items: [ParsedFoodItem] }

    static func decode(_ data: Data) throws -> [ParsedFoodItem] {
        guard let completion = try? JSONDecoder().decode(Completion.self, from: data),
              let choice = completion.choices.first
        else { throw MealParserError.invalidResponse }

        if let refusal = choice.message.refusal { throw MealParserError.refused(refusal) }
        guard choice.finish_reason == nil || choice.finish_reason == "stop",
              let json = choice.message.content?.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: json)
        else { throw MealParserError.invalidResponse }

        try validate(payload.items)
        return payload.items
    }

    /// Reject, never clamp: a wrong number next to a dosing screen is worse than an error.
    static func validate(_ items: [ParsedFoodItem]) throws {
        guard items.count <= VoiceMeal.maxItems else {
            throw MealParserError.implausible("\(items.count) items")
        }
        for item in items {
            guard item.gramsEstimate > 0, item.gramsEstimate <= VoiceMeal.maxGramsPerItem else {
                throw MealParserError.implausible("\(item.name): \(item.gramsEstimate) g")
            }
            guard (0 ... 1).contains(item.confidence) else {
                throw MealParserError.implausible("\(item.name): confidence \(item.confidence)")
            }
        }
    }
}
