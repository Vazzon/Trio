import Foundation
import Testing

@testable import Trio

private actor Gauge {
    private(set) var current = 0
    private(set) var peak = 0
    func enter() {
        current += 1
        peak = max(peak, current)
    }

    func leave() { current -= 1 }
}

/// Counts how many lookups are in flight at once. Item `quantity` k answers carbs-per-100 g = k and takes
/// `base / k`, so the first item is the slowest: finishing order is the reverse of the item order.
private struct GaugeLookup: NutritionLookup {
    let gauge: Gauge
    var base: Duration = .milliseconds(120)
    func nutrition(for item: ParsedFoodItem) async throws -> VoiceMealNutrition {
        await gauge.enter()
        do {
            try await Task.sleep(for: base / item.quantity)
        } catch {
            await gauge.leave()
            throw error
        }
        await gauge.leave()
        return VoiceMealNutrition(per100g: .init(carbs: item.quantity, fat: 1, protein: 1), source: .off)
    }
}

private struct HangingParser: MealParser {
    func parse(_: VoiceMealInput) async throws -> [ParsedFoodItem] {
        try await Task.sleep(for: .seconds(120))
        return []
    }
}

private struct HangingLookup: NutritionLookup {
    func nutrition(for _: ParsedFoodItem) async throws -> VoiceMealNutrition {
        try await Task.sleep(for: .seconds(120))
        throw CancellationError()
    }
}

private final class StartParser: MealParser, @unchecked Sendable {
    private(set) var inputs: [VoiceMealInput] = []
    func parse(_ input: VoiceMealInput) async throws -> [ParsedFoodItem] {
        inputs.append(input)
        return [ReviewFixtures.item("Jajka")]
    }
}

@MainActor private final class DeniedCapture: VoiceMealSpeechCapturing {
    func requestAccess() async -> VoiceMealCaptureAccess { .denied }
    func isRecognizerAvailable(for _: Locale) -> Bool { true }
    func supportsOnDeviceRecognition(for _: Locale) -> Bool { true }
    func start(
        locale _: Locale, alsoLocale _: Locale?, requireOnDevice _: Bool,
        onPartial _: @escaping (String) -> Void,
        onEnd _: @escaping @MainActor(VoiceMealCaptureEnd) -> Void
    ) throws {}
    func stop() async throws -> String { "" }
    func cancel() {}
}

@MainActor @Suite("Voice meal analysis: concurrency and deadline") struct VoiceMealAnalysisTests {
    private func items(_ count: Int) -> [ParsedFoodItem] {
        (1 ... count).map { ReviewFixtures.item("Item\($0)", quantity: Double($0)) }
    }

    @Test("Four lookups run at once, not one after another") func lookupsRunConcurrently() async {
        let gauge = Gauge()
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success(items(4))), lookup: GaugeLookup(gauge: gauge)
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.phase == .ready)
        #expect(await gauge.peak == 4)
    }

    @Test("Never more than 4 lookups at once, still all of them") func concurrencyIsBounded() async {
        let gauge = Gauge()
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success(items(9))),
            lookup: GaugeLookup(gauge: gauge, base: .milliseconds(40))
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.rows.count == 9)
        let peak = await gauge.peak
        #expect(peak > 1 && peak <= 4)
    }

    @Test("Row order is the parser's order even when lookups finish in reverse") func orderPreserved() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success(items(4))), lookup: GaugeLookup(gauge: Gauge())
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.rows.map(\.name) == ["Item1", "Item2", "Item3", "Item4"])
        #expect(model.rows.map(\.nutrition.per100g.carbs) == [1, 2, 3, 4])
    }

    @Test("A failing lookup among concurrent ones: failed, no rows") func oneLookupFails() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success(items(4))),
            lookup: FakeNutritionLookup(failingName: "Item3")
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        guard case .failed = model.phase else { Issue.record("expected failed")
            return }
        #expect(model.rows.isEmpty)
    }

    @Test("Deadline with a hanging parser: failed with a too-long message, no rows, Use refused") func hangingParser() async {
        let model = VoiceMealReviewModel(
            parser: HangingParser(), lookup: FakeNutritionLookup(), deadline: .milliseconds(150)
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.phase == .failed(MealParserError.timedOut.localizedDescription))
        #expect(model.rows.isEmpty)
        let target = FakeFillTarget()
        #expect(!model.use(on: target))
    }

    @Test("Deadline with a hanging lookup: failed, no rows") func hangingLookup() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success(items(3))), lookup: HangingLookup(), deadline: .milliseconds(150)
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.phase == .failed(MealParserError.timedOut.localizedDescription))
        #expect(model.rows.isEmpty)
    }

    @Test("The deadline counts parser time too, not only lookups") func deadlineIncludesParser() async {
        struct SlowParser: MealParser {
            func parse(_: VoiceMealInput) async throws -> [ParsedFoodItem] {
                try await Task.sleep(for: .milliseconds(120))
                return [ReviewFixtures.item("A")]
            }
        }
        let model = VoiceMealReviewModel(
            parser: SlowParser(), lookup: GaugeLookup(gauge: Gauge(), base: .milliseconds(120)), deadline: .milliseconds(180)
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.phase == .failed(MealParserError.timedOut.localizedDescription))
    }

    @Test("A newer analyse wins over an older one that times out late") func generationGuardHolds() async {
        let model = VoiceMealReviewModel(
            parser: SlowThenFastParser(), lookup: FakeNutritionLookup(), deadline: .milliseconds(500)
        )
        let old = Task { await model.analyse(VoiceMealInput(transcript: "slow")) }
        try? await Task.sleep(for: .milliseconds(30))
        await model.analyse(VoiceMealInput(transcript: "fast"))
        await old.value
        #expect(model.phase == .ready)
        #expect(model.rows.map(\.name) == ["Fast"])
    }
}

@MainActor @Suite("Voice meal sheet start") struct VoiceMealStartTests {
    private func makeFlow(parser: StartParser) -> VoiceMealFlow {
        VoiceMealFlow(
            capture: DeniedCapture(),
            review: VoiceMealReviewModel(parser: parser, lookup: FakeNutritionLookup()),
            defaults: UserDefaults(suiteName: "VoiceMealStartTests.\(UUID().uuidString)")!,
            preferredLanguages: ["pl-PL"]
        )
    }

    @Test("A photo presentation starts on appear and lands in review with only the image") func photoStartsOnAppear() async {
        let parser = StartParser()
        let flow = makeFlow(parser: parser)
        #expect(flow.phase == .idle)
        let jpeg = Data([0xFF, 0xD8])
        await flow.start(.photo(jpeg))
        #expect(flow.phase == .review)
        for _ in 0 ..< 100 where flow.review.phase != .ready { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(flow.review.phase == .ready)
        #expect(parser.inputs == [VoiceMealInput(transcript: nil, imageJPEG: jpeg)])
    }

    @Test("A second appearance while running does not restart; after a cancel it starts again") func idleGuard() async {
        let parser = StartParser()
        let flow = makeFlow(parser: parser)
        await flow.start(.photo(Data([1])))
        await flow.start(.photo(Data([2])))
        for _ in 0 ..< 100 where flow.review.phase != .ready { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(parser.inputs.count == 1)
        flow.cancel()
        #expect(flow.phase == .idle)
        await flow.start(.photo(Data([3])))
        #expect(flow.phase == .review)
    }

    @Test("A voice presentation starts the mic flow on appear (denied access shows the message)") func voiceStartsOnAppear() async {
        let flow = makeFlow(parser: StartParser())
        #expect(flow.phase == .idle)
        await flow.start(.voice)
        guard case .message = flow.phase else { Issue.record("expected message phase")
            return }
    }
}
