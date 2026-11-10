import Foundation

/// Macro grams. Used both per 100 g and for a whole portion.
struct VoiceMealMacros: Equatable {
    var carbs: Double
    var fat: Double
    var protein: Double

    static let zero = VoiceMealMacros(carbs: 0, fat: 0, protein: 0)

    /// Treats `self` as per-100 g values.
    func scaled(toGrams grams: Double) -> VoiceMealMacros {
        let factor = max(grams, 0) / 100
        return VoiceMealMacros(carbs: carbs * factor, fat: fat * factor, protein: protein * factor)
    }

    /// Finite, within 0...maxMacroPer100g each, and a plausible sum. Anything else is rejected, never clamped.
    var isPlausible: Bool {
        for value in [carbs, fat, protein] {
            guard value.isFinite, value >= 0, value <= VoiceMeal.maxMacroPer100g else { return false }
        }
        return carbs + fat + protein <= VoiceMeal.maxMacroSumPer100g
    }

    static func + (lhs: VoiceMealMacros, rhs: VoiceMealMacros) -> VoiceMealMacros {
        VoiceMealMacros(
            carbs: lhs.carbs + rhs.carbs,
            fat: lhs.fat + rhs.fat,
            protein: lhs.protein + rhs.protein
        )
    }
}

enum VoiceMealMacroSource: Equatable {
    case off
    case offGeneric
    case llmEstimate

    var badge: String {
        switch self {
        case .off: return "OFF"
        case .offGeneric: return "OFF generic"
        case .llmEstimate: return "LLM estimate"
        }
    }
}

struct VoiceMealNutrition: Equatable {
    var per100g: VoiceMealMacros
    var source: VoiceMealMacroSource
}

protocol NutritionLookup {
    func nutrition(for item: ParsedFoodItem) async throws -> VoiceMealNutrition
}
