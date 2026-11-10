import Foundation

/// What the user gave us: words, a photo, or both.
struct VoiceMealInput: Equatable {
    var transcript: String?
    var imageJPEG: Data?
    /// Set when a photo is added to a meal the user already edited: the rows they kept and the ones they removed.
    var corrections: String?

    var isEmpty: Bool {
        (transcript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) && imageJPEG == nil
    }

    /// A photo and no words: every amount is then a model estimate.
    var isPhotoOnly: Bool {
        imageJPEG != nil && (transcript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
}

/// One food the parser recognised. Grams are what the macros get scaled by.
struct ParsedFoodItem: Codable, Equatable {
    let name: String
    let brand: String?
    let quantity: Double
    /// Free text as the user said it: "szt", "łyżka", "g", "talerz".
    let unit: String
    let gramsEstimate: Double
    /// 0…1, the model's own confidence in name + amount.
    let confidence: Double
    /// Set when the amount was estimated, e.g. "1 jajko ≈ 50 g".
    let assumption: String?

    enum CodingKeys: String, CodingKey {
        case name
        case brand
        case quantity
        case unit
        case gramsEstimate = "grams_estimate"
        case confidence
        case assumption
    }

    var isEstimate: Bool { assumption != nil || confidence < VoiceMeal.lowConfidence }
}

protocol MealParser {
    func parse(_ input: VoiceMealInput) async throws -> [ParsedFoodItem]
}

enum MealParserError: Error, Equatable, LocalizedError {
    case missingAPIKey
    case emptyInput
    case http(status: Int)
    case refused(String)
    case invalidResponse
    case implausible(String)
    case timedOut

    /// Never contains the API key or the request.
    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "Voice meal entry has no API key in this build."
        case .emptyInput: return "Nothing to analyse."
        case let .http(status): return "Meal analysis failed (HTTP \(status))."
        case .refused: return "The meal could not be analysed."
        case .invalidResponse: return "Meal analysis returned an unreadable answer."
        case let .implausible(reason): return "Meal analysis returned implausible values: \(reason)."
        case .timedOut: return "Meal analysis took too long."
        }
    }
}
