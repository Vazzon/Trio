import Foundation

/// Last resort when Open Food Facts has nothing: one Chat Completions call per item asking for per-100 g macros.
/// Only the food name (and brand) leaves the phone. The key never reaches a log or an error.
struct VoiceMealOpenAINutritionEstimator: NutritionLookup {
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    static let timeout: TimeInterval = 20

    private let apiKey: String?
    private let transport: Transport

    init(
        apiKey: String? = VoiceMeal.bundledAPIKey(),
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.apiKey = apiKey
        self.transport = transport
    }

    func nutrition(for item: ParsedFoodItem) async throws -> VoiceMealNutrition {
        let request = try makeRequest(for: item)
        let (data, response) = try await transport(request)
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw MealParserError.http(status: http.statusCode)
        }
        return try Self.decode(data)
    }

    // MARK: - Request

    func makeRequest(for item: ParsedFoodItem) throws -> URLRequest {
        guard let apiKey, !apiKey.isEmpty else { throw MealParserError.missingAPIKey }
        let food = [item.name, VoiceMealText.nonEmpty(item.brand)].compactMap { $0 }.joined(separator: " ")

        let body: [String: Any] = [
            "model": OpenAIMealParser.model,
            "messages": [
                ["role": "system", "content": Self.systemPrompt],
                ["role": "user", "content": food]
            ],
            "response_format": [
                "type": "json_schema",
                "json_schema": ["name": "nutrition", "strict": true, "schema": Self.schema]
            ]
        ]

        var request = URLRequest(url: OpenAIMealParser.endpoint, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static let systemPrompt = """
    You estimate nutrition for one food, given by its name (Polish or English), optionally with a brand.
    Return grams of carbohydrates, fat and protein per 100 g of the food as usually eaten.
    Typical values for that food; if a brand is given, use that brand's product when you know it.
    """

    static let schema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["carbs_100g", "fat_100g", "protein_100g"],
        "properties": [
            "carbs_100g": ["type": "number"],
            "fat_100g": ["type": "number"],
            "protein_100g": ["type": "number"]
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

    private struct Payload: Decodable {
        let carbs_100g: Double
        let fat_100g: Double
        let protein_100g: Double
    }

    /// Reject, never clamp: implausible values throw.
    static func decode(_ data: Data) throws -> VoiceMealNutrition {
        guard let completion = try? JSONDecoder().decode(Completion.self, from: data),
              let choice = completion.choices.first
        else { throw MealParserError.invalidResponse }

        if let refusal = choice.message.refusal { throw MealParserError.refused(refusal) }
        guard choice.finish_reason == nil || choice.finish_reason == "stop",
              let json = choice.message.content?.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: json)
        else { throw MealParserError.invalidResponse }

        let macros = VoiceMealMacros(carbs: payload.carbs_100g, fat: payload.fat_100g, protein: payload.protein_100g)
        guard macros.isPlausible else { throw MealParserError.implausible("nutrition values") }
        return VoiceMealNutrition(per100g: macros, source: .llmEstimate)
    }
}
