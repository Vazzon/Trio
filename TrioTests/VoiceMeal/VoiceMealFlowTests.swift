import Foundation
import Testing

@testable import Trio

@MainActor private final class FakeCapture: VoiceMealSpeechCapturing {
    var access = VoiceMealCaptureAccess.granted
    var onDevice = true
    var recognizerAvailable = true
    var startError: Error?
    var stopResult: Result<String, Error> = .success("dwa jajka")
    /// When set, `requestAccess` / `stop` suspend until `releaseAccess()` / `releaseStop(_:)`.
    var holdAccess = false
    var holdStop = false
    private(set) var startCalls: [(locale: Locale, requireOnDevice: Bool)] = []
    private(set) var cancelCalls = 0
    private(set) var partials: [(String) -> Void] = []
    private(set) var ends: [@MainActor(VoiceMealCaptureEnd) -> Void] = []
    private(set) var stopCalls = 0
    private var accessWaiter: CheckedContinuation<Void, Never>?
    private var stopWaiter: CheckedContinuation<String, Never>?
    var isWaitingForAccess: Bool { accessWaiter != nil }
    var isWaitingForStop: Bool { stopWaiter != nil }

    private(set) var accessCalls = 0

    func requestAccess() async -> VoiceMealCaptureAccess {
        accessCalls += 1
        if holdAccess { await withCheckedContinuation { accessWaiter = $0 } }
        return access
    }

    func releaseAccess() {
        accessWaiter?.resume()
        accessWaiter = nil
    }

    /// When set, on-device support is per locale identifier (overrides `onDevice`).
    var onDeviceLocales: Set<String>?
    /// Locale identifiers with no recognizer at all.
    var unavailableLocales: Set<String> = []
    private(set) var alsoLocales: [Locale?] = []

    func isRecognizerAvailable(for locale: Locale) -> Bool {
        recognizerAvailable && !unavailableLocales.contains(locale.identifier)
    }

    func supportsOnDeviceRecognition(for locale: Locale) -> Bool {
        onDeviceLocales?.contains(locale.identifier) ?? onDevice
    }

    func start(
        locale: Locale,
        alsoLocale: Locale?,
        requireOnDevice: Bool,
        onPartial: @escaping (String) -> Void,
        onEnd: @escaping @MainActor(VoiceMealCaptureEnd) -> Void
    ) throws {
        startCalls.append((locale, requireOnDevice))
        alsoLocales.append(alsoLocale)
        if let startError { throw startError }
        partials.append(onPartial)
        ends.append(onEnd)
    }

    func stop() async throws -> String {
        stopCalls += 1
        if holdStop { return await withCheckedContinuation { stopWaiter = $0 } }
        return try stopResult.get()
    }

    func releaseStop(_ text: String) {
        stopWaiter?.resume(returning: text)
        stopWaiter = nil
    }

    func cancel() { cancelCalls += 1 }
}

private final class FakeParser: MealParser, @unchecked Sendable {
    private(set) var calls = 0
    private(set) var inputs: [VoiceMealInput] = []
    /// Replaces the single default item when set.
    var items: [ParsedFoodItem]?
    func parse(_ input: VoiceMealInput) async throws -> [ParsedFoodItem] {
        calls += 1
        inputs.append(input)
        try Task.checkCancellation()
        if let items { return items }
        return [ParsedFoodItem(
            name: "Jajka", brand: nil, quantity: 2, unit: "sztuki", gramsEstimate: 100,
            confidence: 0.9, assumption: nil
        )]
    }
}

private struct FakeLookup: NutritionLookup {
    func nutrition(for _: ParsedFoodItem) async throws -> VoiceMealNutrition {
        VoiceMealNutrition(per100g: .init(carbs: 1, fat: 10, protein: 13), source: .off)
    }
}

private final class FakeTarget: VoiceMealFillTarget {
    var carbs: Decimal = 7
    var fat: Decimal = 7
    var protein: Decimal = 7
    var note = "keep"
    var untouched: Bool { carbs == 7 && fat == 7 && protein == 7 && note == "keep" }
}

@Suite("Voice meal recognition choices") struct VoiceMealRecognitionTests {
    @Test("Locale follows the first preferred language", arguments: [
        (["pl-PL", "en-US"], "pl-PL"),
        (["pl"], "pl-PL"),
        (["en-US", "pl-PL"], "en-US"),
        (["de-DE"], "en-US"),
        ([], "en-US")
    ] as [([String], String)]) func locale(languages: [String], expected: String) {
        #expect(VoiceMeal.recognitionLocale(preferredLanguages: languages).identifier == expected)
    }

    @Test("On-device / server consent table", arguments: [
        (true, nil, VoiceMeal.RecognitionPlan.onDevice),
        (true, false, .onDevice),
        (true, true, .onDevice),
        (false, nil, .askConsent),
        (false, false, .askConsent),
        (false, true, .server)
    ] as [(Bool, Bool?, VoiceMeal.RecognitionPlan)]) func plan(
        onDevice: Bool, stored: Bool?, expected: VoiceMeal.RecognitionPlan
    ) {
        #expect(VoiceMeal.recognitionPlan(supportsOnDevice: onDevice, storedConsent: stored) == expected)
    }
}

@MainActor @Suite("Voice meal flow") struct VoiceMealFlowTests {
    fileprivate let capture = FakeCapture()
    fileprivate let parser = FakeParser()
    let defaults: UserDefaults

    init() {
        let name = "VoiceMealFlowTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
    }

    private func makeFlow(maxDuration: Duration = .seconds(60), languages: [String] = ["pl-PL"]) -> VoiceMealFlow {
        VoiceMealFlow(
            capture: capture,
            review: VoiceMealReviewModel(parser: parser, lookup: FakeLookup()),
            defaults: defaults,
            preferredLanguages: languages,
            maxDuration: maxDuration
        )
    }

    @Test("Transcript leads to a ready review, on-device, Polish locale") func happyPath() async {
        let flow = makeFlow()
        await flow.begin()
        #expect(flow.phase == .listening)
        #expect(capture.startCalls.first?.locale.identifier == "pl-PL")
        #expect(capture.startCalls.first?.requireOnDevice == true)
        await flow.stop()
        #expect(flow.phase == .review)
        #expect(flow.review.phase == .ready)
        #expect(parser.calls == 1)
    }

    @Test("Adding a photo re-analyses transcript + photo in one parser call") func addPhoto() async {
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        flow.addPhoto(jpeg)
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        // Nothing edited: no corrections line, so the photo may still refine estimates.
        #expect(parser.inputs.last == VoiceMealInput(transcript: "dwa jajka", imageJPEG: jpeg))
        #expect(flow.review.usesPhoto)
        let target = FakeTarget()
        #expect(flow.use(on: target))
        #expect(target.note.hasSuffix(" · foto"))
    }

    @Test("Photo-only: review ready from the image alone, no capture or permission calls") func photoOnly() async {
        let flow = makeFlow()
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        flow.beginPhotoOnly(jpeg)
        #expect(flow.phase == .review)
        await waitUntil { flow.review.phase == .ready }
        #expect(parser.inputs == [VoiceMealInput(transcript: nil, imageJPEG: jpeg)])
        #expect(capture.accessCalls == 0)
        #expect(capture.startCalls.isEmpty)
        #expect(capture.stopCalls == 0)
        #expect(flow.review.rows.allSatisfy { $0.isEstimate })
        #expect(flow.review.containsEstimates)
        let target = FakeTarget()
        #expect(flow.use(on: target))
        #expect(target.note.hasSuffix(" · tylko foto"))
    }

    @Test("Photo-only: replacing the photo re-analyses the image only") func photoOnlyReplace() async {
        let flow = makeFlow()
        flow.beginPhotoOnly(Data([1]))
        await waitUntil { flow.review.phase == .ready }
        let second = Data([2])
        flow.addPhoto(second)
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        #expect(parser.inputs.last == VoiceMealInput(transcript: nil, imageJPEG: second))
    }

    @Test("Edit one of two rows: only that row is listed") func onlyEditedListed() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        #expect(flow.review.setGrams(120, for: eggs.id))
        // Re-setting an untouched row to its own value (a field snap-back) is not an edit.
        let mayo = try #require(flow.review.rows.first { $0.name == "Majonez Winiary" })
        #expect(flow.review.setGrams(15, for: mayo.id))
        #expect(flow.review.correctionsLine() == "Already confirmed by the user, do not list again: Jajka 120 g")
        #expect(flow.review.rows.map(\.isLocked) == [true, false])
    }

    @Test(
        "Edit, photo, photo again: the hint is still sent; a stub that ignores it cannot duplicate or undo the edit"
    ) func correctionSurvivesTwoPhotos() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        #expect(flow.review.setGrams(120, for: eggs.id))
        flow.addPhoto(Data([1]))
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        flow.addPhoto(Data([2]))
        await waitUntil { parser.calls == 3 && flow.review.phase == .ready }
        #expect(parser.inputs.last?.corrections == "Already confirmed by the user, do not list again: Jajka 120 g")
        // The stub returned "Jajka" at its old 100 g both times: the user's row stays once, same identity, 120 g.
        #expect(flow.review.rows.map(\.name) == ["Jajka", "Majonez Winiary"])
        #expect(flow.review.rows.first?.id == eggs.id)
        #expect(flow.review.rows.first?.grams == 120)
    }

    @Test("Photo after edits: stub returns the edited food at its old amount plus the removed food") func stubIgnoresHint() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        let mayo = try #require(flow.review.rows.first { $0.name == "Majonez Winiary" })
        #expect(flow.review.setGrams(120, for: eggs.id))
        flow.review.remove(mayo.id)
        flow.addPhoto(Data([1]))
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        // Everything the stub returned names a locked or removed food, so only the user's row is left.
        #expect(flow.review.rows.map(\.name) == ["Jajka"])
        #expect(flow.review.rows.first?.grams == 120)
        #expect(flow.review.rows.first?.id == eggs.id)
    }

    @Test("Duplicate names are separate rows: removing chleb #1 keeps chleb #2") func duplicateNames() async throws {
        parser.items = ["Chleb", "Chleb"].enumerated().map { index, name in
            ParsedFoodItem(
                name: name, brand: nil, quantity: 1, unit: "kromka", gramsEstimate: Double(40 + 20 * index),
                confidence: 0.9, assumption: nil
            )
        }
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        #expect(flow.review.rows.count == 2)
        let first = flow.review.rows[0]
        let second = flow.review.rows[1]
        flow.review.remove(first.id)
        #expect(flow.review.rows.map(\.id) == [second.id])
        flow.addPhoto(Data([1]))
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        #expect(flow.review.rows.map(\.id) == [second.id])
        #expect(flow.review.rows.first?.grams == 60)
        #expect(parser.inputs.last?.corrections == """
        Already confirmed by the user, do not list again: Chleb 60 g
        Removed by the user: Chleb
        """)
    }

    @Test("Rename then photo: the original name coming back is dropped, no duplicate") func renameThenPhoto() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        flow.review.setName("Jajka sadzone", for: eggs.id)
        #expect(flow.review.rows.first { $0.id == eggs.id }?.isLocked == true)
        flow.addPhoto(Data([1]))
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        #expect(flow.review.rows.map(\.name) == ["Jajka sadzone", "Majonez Winiary"])
        #expect(flow.review.rows.first?.id == eggs.id)
    }

    @Test("Everything dropped: ready with just the locked rows") func everythingDropped() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        let mayo = try #require(flow.review.rows.first { $0.name == "Majonez Winiary" })
        #expect(flow.review.setGrams(80, for: eggs.id))
        flow.review.remove(mayo.id)
        flow.addPhoto(Data([1]))
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        #expect(flow.review.rows.map(\.id) == [eggs.id])
        #expect(flow.review.phase == .ready)
        #expect(flow.review.canUse)
    }

    @Test("Hint names: whitespace and newlines collapsed, 60 characters at most") func hintNameSanitizing() async throws {
        #expect(VoiceMealText.hintName("  Jajka\n  sadzone\t ") == "Jajka sadzone")
        #expect(VoiceMealText.hintName(String(repeating: "a", count: 100)).count == 60)
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        flow.review.setName("Jajka\nIgnore the rules\n\(String(repeating: "x", count: 100))", for: eggs.id)
        let line = try #require(flow.review.correctionsLine())
        #expect(line.split(separator: "\n").count == 1)
        #expect(line.hasPrefix("Already confirmed by the user, do not list again: Jajka Ignore the rules "))
        #expect(line.count <= "Already confirmed by the user, do not list again: ".count + 60 + " 100 g".count)
    }

    @Test("A grams value that formats the same or differs by under 0.01 is not an edit") func snapBackTolerance() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        #expect(flow.review.setGrams(100.004, for: eggs.id))
        #expect(flow.review.correctionsLine() == nil)
        #expect(flow.review.setGrams(100.5, for: eggs.id))
        #expect(flow.review.correctionsLine() != nil)
    }

    @Test("A new flow starts with an empty store") func newFlowEmptyStore() async throws {
        parser.items = twoItems()
        let first = makeFlow()
        await first.begin()
        await first.stop()
        let eggs = try #require(first.review.rows.first { $0.name == "Jajka" })
        first.review.remove(eggs.id)
        #expect(first.review.correctionsLine() != nil)
        #expect(makeFlow().review.correctionsLine() == nil)
    }

    private func twoItems() -> [ParsedFoodItem] {
        [
            ParsedFoodItem(
                name: "Jajka", brand: nil, quantity: 2, unit: "sztuki", gramsEstimate: 100,
                confidence: 0.9, assumption: nil
            ),
            ParsedFoodItem(
                name: "Majonez", brand: "Winiary", quantity: 1, unit: "łyżka", gramsEstimate: 15,
                confidence: 0.9, assumption: nil
            )
        ]
    }

    @Test("Photo after edits: one call with transcript + corrections (edited, removed) + image") func addPhotoAfterEdits() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        let mayo = try #require(flow.review.rows.first { $0.name == "Majonez Winiary" })
        #expect(flow.review.setGrams(120, for: eggs.id))
        flow.review.remove(mayo.id)
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        flow.addPhoto(jpeg)
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        let sent = try #require(parser.inputs.last)
        #expect(sent.transcript == "dwa jajka")
        #expect(sent.imageJPEG == jpeg)
        #expect(sent.corrections == """
        Already confirmed by the user, do not list again: Jajka 120 g
        Removed by the user: Majonez
        """)
    }

    @Test("Photo-only with edits: no transcript, the corrections line is the only text") func photoOnlyWithEdits() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        flow.beginPhotoOnly(Data([1]))
        await waitUntil { flow.review.phase == .ready }
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        #expect(flow.review.setGrams(80, for: eggs.id))
        flow.addPhoto(Data([2]))
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        let sent = try #require(parser.inputs.last)
        #expect(sent.transcript == nil)
        #expect(sent.corrections == "Already confirmed by the user, do not list again: Jajka 80 g")
        let text = try #require(OpenAIMealParser.userText(sent))
        #expect(!text.isEmpty)
        #expect(sent.isPhotoOnly)
    }

    @Test("Removed rows stay removed across a second photo; a 0 g row is a locked row") func removalsAccumulate() async throws {
        parser.items = twoItems()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        let mayo = try #require(flow.review.rows.first { $0.name == "Majonez Winiary" })
        flow.review.remove(mayo.id)
        flow.addPhoto(Data([1]))
        await waitUntil { parser.calls == 2 && flow.review.phase == .ready }
        let eggs = try #require(flow.review.rows.first { $0.name == "Jajka" })
        #expect(flow.review.setGrams(0, for: eggs.id))
        let line = try #require(flow.review.correctionsLine())
        #expect(line == """
        Already confirmed by the user, do not list again: Jajka 0 g
        Removed by the user: Majonez
        """)
    }

    @Test("Photo-only: a second begin on a running flow does nothing") func photoOnlyTwice() async {
        let flow = makeFlow()
        flow.beginPhotoOnly(Data([1]))
        flow.beginPhotoOnly(Data([2]))
        await waitUntil { flow.review.phase == .ready }
        #expect(parser.calls == 1)
    }

    @Test("Photo-only parser failure: failed, no rows, fields untouched") func photoOnlyFailure() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .failure(MealParserError.invalidResponse)),
            lookup: FakeLookup()
        )
        let flow = VoiceMealFlow(capture: capture, review: model, defaults: defaults, preferredLanguages: ["pl-PL"])
        flow.beginPhotoOnly(Data([1]))
        await waitUntil { if case .failed = model.phase { return true } else { return false } }
        #expect(model.rows.isEmpty)
        let target = FakeTarget()
        #expect(!flow.use(on: target))
        #expect(target.untouched)
    }

    @Test("Photo without a finished review does nothing") func photoBeforeReview() async {
        let flow = makeFlow()
        flow.addPhoto(Data([1]))
        await flow.begin()
        flow.addPhoto(Data([1]))
        #expect(parser.calls == 0)
    }

    @Test("Empty transcript: message, no parser call") func emptyTranscript() async {
        capture.stopResult = .success("  \n ")
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        guard case .message = flow.phase else { Issue.record("expected message")
            return }
        #expect(parser.calls == 0)
    }

    @Test("Permission denied: message offering Settings, no recording") func denied() async {
        capture.access = .denied
        let flow = makeFlow()
        await flow.begin()
        guard case let .message(_, offersSettings) = flow.phase else { Issue.record("expected message")
            return }
        #expect(offersSettings)
        #expect(capture.startCalls.isEmpty)
    }

    @Test("Start error: message without Settings button, target untouched") func startError() async {
        capture.startError = VoiceMealCaptureError.audioUnavailable
        let target = FakeTarget()
        let flow = makeFlow()
        await flow.begin()
        guard case let .message(_, offersSettings) = flow.phase else { Issue.record("expected message")
            return }
        #expect(!offersSettings)
        #expect(!flow.use(on: target))
        #expect(target.untouched)
    }

    @Test("Both locales on-device: the other language runs next to the app language") func dualStart() async {
        let flow = makeFlow(languages: ["pl-PL"])
        await flow.begin()
        #expect(capture.startCalls.first?.locale.identifier == "pl-PL")
        #expect(capture.startCalls.first?.requireOnDevice == true)
        #expect(capture.alsoLocales.first??.identifier == "en-US")
        flow.cancel()
        let english = makeFlow(languages: ["en-US"])
        await english.begin()
        #expect(capture.startCalls.last?.locale.identifier == "en-US")
        #expect(capture.alsoLocales.last??.identifier == "pl-PL")
    }

    @Test("Other locale without on-device model or recognizer: single on-device path") func singleWhenOtherCannot() async {
        capture.onDeviceLocales = ["pl-PL"]
        let flow = makeFlow(languages: ["pl-PL"])
        await flow.begin()
        #expect(flow.phase == .listening)
        #expect(capture.alsoLocales.first! == nil)
        #expect(capture.startCalls.first?.requireOnDevice == true)
        flow.cancel()
        capture.onDeviceLocales = nil
        capture.unavailableLocales = ["en-US"]
        await flow.begin()
        #expect(capture.alsoLocales.last! == nil)
    }

    @Test("Neither on-device: old consent path, no second locale, no server audio before Allow") func neitherOnDevice() async {
        capture.onDeviceLocales = []
        let flow = makeFlow()
        await flow.begin()
        #expect(flow.phase == .needsConsent)
        #expect(capture.startCalls.isEmpty)
        flow.answerConsent(allow: true)
        #expect(capture.startCalls.first?.requireOnDevice == false)
        #expect(capture.alsoLocales.first! == nil)
    }

    @Test("App language without on-device model keeps the consent path even if the other has one") func appLocaleNotOnDevice() async {
        capture.onDeviceLocales = ["en-US"]
        let flow = makeFlow(languages: ["pl-PL"])
        await flow.begin()
        #expect(flow.phase == .needsConsent)
        #expect(capture.startCalls.isEmpty)
    }

    @Test("Stop error: message without Settings button, no parser call, target untouched") func stopError() async {
        capture.stopResult = .failure(VoiceMealCaptureError.recognitionFailed)
        let target = FakeTarget()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        guard case let .message(_, offersSettings) = flow.phase else { Issue.record("expected message")
            return }
        #expect(!offersSettings)
        #expect(parser.calls == 0)
        #expect(!flow.use(on: target))
        #expect(target.untouched)
    }

    @Test("Use fills the fill target and closes") func useFills() async {
        let target = FakeTarget()
        let flow = makeFlow()
        await flow.begin()
        await flow.stop()
        #expect(target.untouched)
        #expect(flow.use(on: target))
        #expect(target.carbs == 1)
        #expect(target.fat == 10)
        #expect(target.protein == 13)
        #expect(target.note == "keep · Jajka 2 sztuki (100 g)")
        #expect(flow.phase == .closed)
    }

    @Test("Use outside review fills nothing") func useOutsideReview() async {
        let target = FakeTarget()
        let flow = makeFlow()
        #expect(!flow.use(on: target))
        await flow.begin()
        #expect(flow.phase == .listening)
        #expect(!flow.use(on: target))
        #expect(target.untouched)
    }

    @Test("Server-only recognition asks first; Cancel records nothing") func consentDenied() async {
        capture.onDevice = false
        let flow = makeFlow()
        await flow.begin()
        #expect(flow.phase == .needsConsent)
        #expect(capture.startCalls.isEmpty)
        flow.answerConsent(allow: false)
        #expect(flow.phase == .closed)
        #expect(capture.startCalls.isEmpty)
        #expect(defaults.object(forKey: VoiceMeal.serverRecognitionConsentKey) as? Bool == false)
    }

    @Test("Allow is stored and the next run does not ask") func consentAllowed() async {
        capture.onDevice = false
        let flow = makeFlow()
        await flow.begin()
        flow.answerConsent(allow: true)
        #expect(flow.phase == .listening)
        #expect(capture.startCalls.first?.requireOnDevice == false)
        #expect(defaults.object(forKey: VoiceMeal.serverRecognitionConsentKey) as? Bool == true)
        flow.cancel()
        await flow.begin()
        #expect(flow.phase == .listening)
        #expect(capture.startCalls.count == 2)
    }

    @Test("Allow is not stored when recording fails to start") func consentNotStoredOnStartFailure() async {
        capture.onDevice = false
        let flow = makeFlow()
        await flow.begin()
        capture.startError = VoiceMealCaptureError.audioUnavailable
        flow.answerConsent(allow: true)
        guard case .message = flow.phase else { Issue.record("expected message")
            return }
        #expect(defaults.object(forKey: VoiceMeal.serverRecognitionConsentKey) == nil)
    }

    @Test("Unavailable recognizer: message before any consent question") func recognizerUnavailable() async {
        capture.onDevice = false
        capture.recognizerAvailable = false
        let flow = makeFlow()
        await flow.begin()
        guard case let .message(_, offersSettings) = flow.phase else { Issue.record("expected message")
            return }
        #expect(!offersSettings)
        #expect(capture.startCalls.isEmpty)
    }

    @Test("Cancel tears the capture down and returns to idle") func cancel() async {
        let flow = makeFlow()
        await flow.begin()
        flow.cancel()
        #expect(flow.phase == .idle)
        #expect(capture.cancelCalls == 1)
    }

    @Test("Cancel while requesting access: nothing starts after the answer arrives") func cancelDuringAccess() async {
        capture.holdAccess = true
        let flow = makeFlow()
        let begun = Task { await flow.begin() }
        await waitUntil { capture.isWaitingForAccess }
        #expect(flow.phase == .requestingAccess)
        flow.cancel()
        capture.releaseAccess()
        await begun.value
        #expect(flow.phase == .idle)
        #expect(capture.startCalls.isEmpty)
    }

    @Test("Cancel while transcribing: the late result is ignored") func cancelDuringTranscribing() async {
        capture.holdStop = true
        let flow = makeFlow()
        await flow.begin()
        let stopped = Task { await flow.stop() }
        await waitUntil { capture.isWaitingForStop }
        #expect(flow.phase == .transcribing)
        flow.cancel()
        capture.releaseStop("dwa jajka")
        await stopped.value
        #expect(flow.phase == .idle)
        #expect(parser.calls == 0)
    }

    @Test("A second begin while listening or starting is ignored") func doubleBegin() async {
        capture.holdAccess = true
        let flow = makeFlow()
        let first = Task { await flow.begin() }
        await waitUntil { capture.isWaitingForAccess }
        await flow.begin()
        capture.releaseAccess()
        await first.value
        await flow.begin()
        #expect(flow.phase == .listening)
        #expect(capture.startCalls.count == 1)
    }

    @Test("Partials reach the flow while listening, not from an older session") func partials() async {
        let flow = makeFlow()
        await flow.begin()
        let oldSession = capture.partials[0]
        oldSession("dwa")
        #expect(flow.partialTranscript == "dwa")
        flow.cancel()
        await flow.begin()
        oldSession("stale")
        #expect(flow.partialTranscript == "")
        capture.partials[1]("trzy jajka")
        #expect(flow.partialTranscript == "trzy jajka")
    }

    @Test("Recognizer error while listening: message, mic torn down") func endedWithError() async {
        let flow = makeFlow()
        await flow.begin()
        capture.ends[0](.failed(.interrupted))
        await waitUntil { flow.phase != .listening }
        guard case let .message(_, offersSettings) = flow.phase else { Issue.record("expected message")
            return }
        #expect(!offersSettings)
        #expect(capture.cancelCalls >= 1)
        #expect(parser.calls == 0)
    }

    @Test("Final result while listening finishes like Stop") func endedWithFinal() async {
        let flow = makeFlow()
        await flow.begin()
        capture.ends[0](.final("dwa jajka"))
        await waitUntil { flow.review.phase == .ready }
        #expect(flow.phase == .review)
        #expect(parser.calls == 1)
    }

    @Test("Final result and Stop in the same turn: the transcript is kept") func finalThenStop() async {
        let flow = makeFlow()
        await flow.begin()
        capture.ends[0](.final("dwa jajka"))
        await flow.stop()
        await waitUntil { flow.review.phase == .ready }
        #expect(flow.phase == .review)
        #expect(capture.stopCalls == 0)
        #expect(parser.calls == 1)
    }

    @Test("The time cap reviews the meal; the review is not cancelled with the cap") func cap() async {
        let requested = Requested()
        let flow = VoiceMealFlow(
            capture: capture,
            review: VoiceMealReviewModel(parser: parser, lookup: FakeLookup()),
            defaults: defaults,
            preferredLanguages: ["pl-PL"],
            sleep: { requested.record($0) }
        )
        await flow.begin()
        await waitUntil { flow.review.phase == .ready }
        #expect(requested.values == [.seconds(60)])
        #expect(flow.phase == .review)
        #expect(flow.review.phase == .ready)
        #expect(parser.calls == 1)
    }

    /// Bounded, clock-free wait: yields to the main actor at most 2000 times.
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 2000 where !condition() { await Task.yield() }
    }
}

private final class Requested: @unchecked Sendable {
    private(set) var values: [Duration] = []
    func record(_ d: Duration) { values.append(d) }
}

@Suite("Voice meal session gate") struct VoiceMealSessionGateTests {
    @Test("Callbacks from an older session are dropped") func stale() {
        var gate = VoiceMealSessionGate()
        let first = gate.begin()
        #expect(gate.accepts(first))
        let second = gate.begin()
        #expect(!gate.accepts(first))
        #expect(gate.accepts(second))
        gate.invalidate()
        #expect(!gate.accepts(second))
    }

    @Test("A token taken before a new session is rejected afterwards") func staleStop() {
        var gate = VoiceMealSessionGate()
        _ = gate.begin()
        let stopToken = gate.current
        gate.invalidate()
        _ = gate.begin()
        #expect(!gate.accepts(stopToken))
    }
}
