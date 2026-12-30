import ApplicationServices
import XCTest
@testable import Kalam_test
import KalamTextEngine

final class ScreenVocabularyWorkerTests: XCTestCase {
    func testSecurityPreflightPrecedesAllContentReads() async {
        let field = AXElementToken(AXUIElementCreateApplication(7101))
        let parent = AXElementToken(AXUIElementCreateApplication(7102))
        let window = AXElementToken(AXUIElementCreateApplication(7103))
        let child = AXElementToken(AXUIElementCreateApplication(7104))
        for mode in ["unknown", "secureParent", "unknownParent", "unknownChild", "subroleFailure", "safe"] {
            let reads = LockedState<[AXElementToken]>([])
            var b = ScreenVocabularyWorker.Backend.testingStub()
            b.focusedElement = { _ in field }
            b.focusedWindow = { _ in window }
            b.elementParent = { $0 == field ? parent : nil }
            b.elementRole = { token in
                if (mode == "unknown" && token == field) || (mode == "unknownParent" && token == parent)
                    || (mode == "unknownChild" && token == child) { return nil }
                return "AXTextField"
            }
            b.elementSubrole = { token in
                if mode == "subroleFailure" { throw CocoaError(.fileReadUnknown) }
                return mode == "secureParent" && token == parent ? kAXSecureTextFieldSubrole : nil
            }
            b.elementStringAttribute = { token, _ in reads.withLock { $0.append(token) }; return "ExampleIdentifier" }
            b.elementChildren = { token in
                reads.withLock { $0.append(token) }
                return token == window ? [child] : []
            }
            let snapshot = await ScreenVocabularyWorker(backend: b).capture(
                appSnapshot: .init(pid: 7101, localizedName: "Editor"), generation: 1)
            let requests = reads.withLock { $0 }
            if mode == "safe" || mode == "unknownChild" {
                XCTAssertTrue(requests.contains(field))
                XCTAssertEqual(requests.contains(child), mode == "safe")
            } else {
                XCTAssertTrue(requests.isEmpty, mode)
                XCTAssertNil(snapshot)
            }
        }
    }


    private final class LockedState<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ initial: Value) {
            self.storage = initial
        }

        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&storage)
        }
    }

    private func makeDummyToken() -> AXElementToken {
        AXElementToken(AXUIElementCreateSystemWide())
    }

    private func makeAppElement() -> AXElementToken {
        AXElementToken(AXUIElementCreateApplication(getpid()))
    }

    private func makeWindowElement() -> AXElementToken {
        // Distinct retained CF objects so identity lookup works cleanly in fake backends.
        AXElementToken(AXUIElementCreateApplication(max(1, getpid() - 1)))
    }

    func testGlobalSecureInputFailsClosedWithZeroAXCalls() async {
        let axCalls = LockedState(0)
        let appToken = makeAppElement()
        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { true }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in axCalls.withLock { $0 += 1 }; return appToken }
        backend.focusedElement = { _ in axCalls.withLock { $0 += 1 }; return nil }
        backend.focusedWindow = { _ in axCalls.withLock { $0 += 1 }; return nil }

        let worker = ScreenVocabularyWorker(backend: backend)
        let result = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: getpid(), localizedName: "TestApp"),
            generation: 1
        )
        XCTAssertNil(result)
        XCTAssertEqual(axCalls.withLock { $0 }, 0)

        // Also verify non-zero secureInputOwnerPID alone fails closed.
        var pidBackend = backend
        pidBackend.isSecureEventInputEnabled = { false }
        pidBackend.secureInputOwnerPID = { 4242 }
        let pidWorker = ScreenVocabularyWorker(backend: pidBackend)
        let pidResult = await pidWorker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: getpid(), localizedName: "TestApp"),
            generation: 2
        )
        XCTAssertNil(pidResult)
        XCTAssertEqual(axCalls.withLock { $0 }, 0)
    }

    func testUntrustedProcessReturnsNilWithZeroAXCalls() async {
        let axCalls = LockedState(0)
        let appToken = makeAppElement()
        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { false }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in axCalls.withLock { $0 += 1 }; return appToken }

        let worker = ScreenVocabularyWorker(backend: backend)
        let result = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: getpid(), localizedName: "TestApp"),
            generation: 1
        )
        XCTAssertNil(result)
        XCTAssertEqual(axCalls.withLock { $0 }, 0)
    }

    func testFocusedSecureTextFieldAbortsEntireWindowRead() async {
        let windowReads = LockedState(0)
        let appToken = makeAppElement()
        let focusedToken = makeDummyToken()
        let windowToken = makeWindowElement()

        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in appToken }
        backend.focusedElement = { _ in focusedToken }
        backend.elementSubrole = { token in
            token == focusedToken ? (kAXSecureTextFieldSubrole as String) : nil
        }
        backend.elementRole = { _ in kAXTextFieldRole as String }
        backend.focusedWindow = { _ in
            windowReads.withLock { $0 += 1 }
            return windowToken
        }
        backend.elementStringAttribute = { _, _ in
            windowReads.withLock { $0 += 1 }
            return "SecretWindowTitle"
        }
        backend.elementChildren = { _ in
            windowReads.withLock { $0 += 1 }
            return []
        }

        let worker = ScreenVocabularyWorker(backend: backend)
        let result = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: getpid(), localizedName: "PasswordApp"),
            generation: 3
        )
        XCTAssertNil(result)
        XCTAssertEqual(windowReads.withLock { $0 }, 0, "Window/text/children must never be read when focused element is secure")
    }

    func testFocusedElementWithSecureRoleAbortsEntireWindowRead() async {
        let windowReads = LockedState(0)
        let appToken = makeAppElement()
        let focusedToken = makeDummyToken()
        let windowToken = makeWindowElement()

        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in appToken }
        backend.focusedElement = { _ in focusedToken }
        backend.elementSubrole = { _ in nil }
        backend.elementRole = { _ in kAXSecureTextFieldSubrole as String }
        backend.focusedWindow = { _ in
            windowReads.withLock { $0 += 1 }
            return windowToken
        }
        backend.elementStringAttribute = { _, _ in
            windowReads.withLock { $0 += 1 }
            return "Secret"
        }

        let worker = ScreenVocabularyWorker(backend: backend)
        let result = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: getpid(), localizedName: "PasswordApp"),
            generation: 4
        )
        XCTAssertNil(result)
        XCTAssertEqual(windowReads.withLock { $0 }, 0)
    }

    func testPrunesSecureDescendantSubtreeWhileReadingNonSecureSibling() async {
        // Use distinct fake AXUIElements via unique pids.
        let appToken = AXElementToken(AXUIElementCreateApplication(1001))
        let focusedToken = AXElementToken(AXUIElementCreateApplication(1002))
        let windowToken = AXElementToken(AXUIElementCreateApplication(1003))
        let secureSibling = AXElementToken(AXUIElementCreateApplication(1004))
        let safeSibling = AXElementToken(AXUIElementCreateApplication(1005))
        let secureChild = AXElementToken(AXUIElementCreateApplication(1006))

        let readSecureValues = LockedState(0)

        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in appToken }
        backend.focusedElement = { _ in focusedToken }
        backend.focusedWindow = { _ in windowToken }
        backend.elementRole = { token in
            if token == secureSibling { return kAXTextFieldRole as String }
            return kAXStaticTextRole as String
        }
        backend.elementSubrole = { token in
            if token == secureSibling { return kAXSecureTextFieldSubrole as String }
            return nil
        }
        backend.elementChildren = { token in
            if token == windowToken { return [secureSibling, safeSibling] }
            if token == secureSibling {
                readSecureValues.withLock { $0 += 1 }
                return [secureChild]
            }
            return []
        }
        backend.elementStringAttribute = { token, attr in
            if token == secureSibling || token == secureChild {
                readSecureValues.withLock { $0 += 1 }
                return "SuperSecretToken99"
            }
            if token == windowToken && attr == (kAXDocumentAttribute as String) {
                return "file:///repo/DictationRuntime.swift"
            }
            if token == safeSibling && attr == (kAXValueAttribute as String) {
                return "AccessibilityWorker kebab-case"
            }
            return nil
        }

        let worker = ScreenVocabularyWorker(backend: backend)
        let snapshot = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: 1001, localizedName: "Editor"),
            generation: 5
        )
        let texts = Set(snapshot?.terms.map(\.text) ?? [])
        XCTAssertEqual(readSecureValues.withLock { $0 }, 0, "Secure sibling and its descendants must never be read")
        XCTAssertFalse(texts.contains("SuperSecretToken99"))
        XCTAssertTrue(texts.contains("DictationRuntime.swift"))
        XCTAssertTrue(texts.contains("AccessibilityWorker"))
        XCTAssertTrue(texts.contains("kebab-case"))
    }

    func testHappyPathExtractsFilenameTitleAndVisibleText() async {
        let appToken = AXElementToken(AXUIElementCreateApplication(2001))
        let focusedToken = AXElementToken(AXUIElementCreateApplication(2002))
        let windowToken = AXElementToken(AXUIElementCreateApplication(2003))
        let textNode = AXElementToken(AXUIElementCreateApplication(2004))

        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in appToken }
        backend.focusedElement = { _ in focusedToken }
        backend.focusedWindow = { _ in windowToken }
        backend.elementRole = { _ in kAXStaticTextRole as String }
        backend.elementSubrole = { _ in nil }
        backend.elementChildren = { token in
            token == windowToken ? [textNode] : []
        }
        backend.elementStringAttribute = { token, attr in
            if token == windowToken {
                if attr == (kAXDocumentAttribute as String) { return "file:///repo/DictationRuntime.swift" }
                if attr == (kAXTitleAttribute as String) { return "DictationRuntime.swift — Kalam" }
            }
            if token == textNode && attr == (kAXValueAttribute as String) {
                return "KalamTextEngine kebab-case"
            }
            return nil
        }

        let worker = ScreenVocabularyWorker(backend: backend)
        let snapshot = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: 2001, localizedName: "Xcode"),
            generation: 42
        )
        XCTAssertEqual(snapshot?.generation, 42)
        let texts = Set(snapshot?.terms.map(\.text) ?? [])
        XCTAssertTrue(texts.contains("DictationRuntime.swift"))
        XCTAssertTrue(texts.contains("DictationRuntime"))
        XCTAssertTrue(texts.contains("KalamTextEngine"))
        XCTAssertTrue(texts.contains("kebab-case"))
    }

    func testBudgetStopsTraversalAndReturnsAlreadyExtractedTerms() async {
        let appToken = AXElementToken(AXUIElementCreateApplication(3001))
        let windowToken = AXElementToken(AXUIElementCreateApplication(3003))
        let firstChild = AXElementToken(AXUIElementCreateApplication(3004))
        let secondChild = AXElementToken(AXUIElementCreateApplication(3005))

        let clock = LockedState(ContinuousClock.now)
        let visitedSecond = LockedState(false)

        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.now = { clock.withLock { $0 } }
        backend.makeAppElement = { _ in appToken }
        backend.focusedElement = { _ in nil }
        backend.focusedWindow = { _ in windowToken }
        backend.elementRole = { _ in kAXStaticTextRole as String }
        backend.elementSubrole = { _ in nil }
        backend.elementChildren = { token in
            token == windowToken ? [firstChild, secondChild] : []
        }
        backend.elementStringAttribute = { token, attr in
            if token == windowToken && attr == (kAXDocumentAttribute as String) {
                return "file:///repo/DictationRuntime.swift"
            }
            if token == firstChild && attr == (kAXValueAttribute as String) {
                // Advance past the 150 ms budget mid-traversal.
                clock.withLock { $0 = $0.advanced(by: .milliseconds(200)) }
                return "FirstChildIdentifier"
            }
            if token == secondChild {
                visitedSecond.withLock { $0 = true }
                return "SecondChildShouldSkip"
            }
            return nil
        }

        let worker = ScreenVocabularyWorker(backend: backend)
        let snapshot = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: 3001, localizedName: "SlowApp"),
            generation: 11,
            budget: .milliseconds(150)
        )
        XCTAssertFalse(visitedSecond.withLock { $0 }, "Traversal must stop once budget expires")
        let texts = Set(snapshot?.terms.map(\.text) ?? [])
        XCTAssertTrue(texts.contains("DictationRuntime.swift"))
        XCTAssertFalse(texts.contains("SecondChildShouldSkip"))
    }

    @MainActor
    func testSlowBackendRunsOffMainWithoutStallingRunLoop() async {
        let ranOffMain = LockedState(true)
        let appToken = makeAppElement()
        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = {
            if Thread.isMainThread { ranOffMain.withLock { $0 = false } }
            return true
        }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in
            if Thread.isMainThread { ranOffMain.withLock { $0 = false } }
            Thread.sleep(forTimeInterval: 0.25)
            return appToken
        }
        backend.focusedElement = { _ in nil }
        backend.systemFocusedElement = { _ in nil }
        backend.focusedWindow = { _ in nil }
        backend.mainWindow = { _ in nil }
        backend.elementWindow = { _ in nil }
        backend.appWindows = { _ in [] }
        backend.elementParent = { _ in nil }

        let worker = ScreenVocabularyWorker(backend: backend)
        var ticks = 0
        var lastTick = CFAbsoluteTimeGetCurrent()
        var maxGapMs = 0.0
        var active = true
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            guard active else { return }
            let now = CFAbsoluteTimeGetCurrent()
            maxGapMs = max(maxGapMs, (now - lastTick) * 1000.0)
            lastTick = now
            ticks += 1
        }
        RunLoop.main.add(timer, forMode: .common)
        defer {
            active = false
            timer.invalidate()
        }

        _ = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: getpid(), localizedName: "SlowApp"),
            generation: 9
        )

        XCTAssertTrue(ranOffMain.withLock { $0 })
        XCTAssertGreaterThanOrEqual(ticks, 10)
        XCTAssertLessThan(maxGapMs, 100.0, "Main thread stalled for \(maxGapMs) ms")
    }

    func testWindowFallbacksResolveWhenFocusedWindowIsNil() async {
        // Fallback 1: mainWindow
        do {
            let appToken = AXElementToken(AXUIElementCreateApplication(4001))
            let mainWin = AXElementToken(AXUIElementCreateApplication(4002))
            var backend = ScreenVocabularyWorker.Backend.testingStub()
            backend.isProcessTrusted = { true }
            backend.isSecureEventInputEnabled = { false }
            backend.secureInputOwnerPID = { nil }
            backend.makeAppElement = { _ in appToken }
            backend.focusedElement = { _ in nil }
            backend.systemFocusedElement = { _ in nil }
            backend.focusedWindow = { _ in nil }
            backend.mainWindow = { _ in mainWin }
            backend.elementWindow = { _ in nil }
            backend.appWindows = { _ in [] }
            backend.elementRole = { _ in kAXWindowRole as String }
            backend.elementSubrole = { _ in nil }
            backend.elementChildren = { _ in [] }
            backend.elementStringAttribute = { token, attr in
                if token == mainWin && attr == (kAXTitleAttribute as String) {
                    return "ScreenVocabularyExtractorTests.swift — app"
                }
                return nil
            }
            let worker = ScreenVocabularyWorker(backend: backend)
            let snapshot = await worker.capture(
                appSnapshot: AccessibilityAppSnapshot(pid: 4001, localizedName: "ElectronApp"),
                generation: 1
            )
            let texts = Set(snapshot?.terms.map(\.text) ?? [])
            XCTAssertTrue(texts.contains("ScreenVocabularyExtractorTests.swift"))
            XCTAssertEqual(worker.lastCaptureDiagnosticsForTesting?.windowSource, .mainWindow)
            XCTAssertEqual(worker.lastCaptureDiagnosticsForTesting?.status, .ok)
        }

        // Fallback 2: focused element's AXWindow
        do {
            let appToken = AXElementToken(AXUIElementCreateApplication(4011))
            let focused = AXElementToken(AXUIElementCreateApplication(4012))
            let ancestorWin = AXElementToken(AXUIElementCreateApplication(4013))
            var backend = ScreenVocabularyWorker.Backend.testingStub()
            backend.isProcessTrusted = { true }
            backend.isSecureEventInputEnabled = { false }
            backend.secureInputOwnerPID = { nil }
            backend.makeAppElement = { _ in appToken }
            backend.focusedElement = { _ in focused }
            backend.focusedWindow = { _ in nil }
            backend.mainWindow = { _ in nil }
            backend.elementWindow = { token in token == focused ? ancestorWin : nil }
            backend.appWindows = { _ in [] }
            backend.elementRole = { _ in kAXTextAreaRole as String }
            backend.elementSubrole = { _ in nil }
            backend.elementChildren = { _ in [] }
            backend.elementStringAttribute = { token, attr in
                if token == ancestorWin && attr == (kAXTitleAttribute as String) {
                    return "AncestorWindowDoc.swift"
                }
                return nil
            }
            let worker = ScreenVocabularyWorker(backend: backend)
            let snapshot = await worker.capture(
                appSnapshot: AccessibilityAppSnapshot(pid: 4011, localizedName: "Chrome"),
                generation: 2
            )
            let texts = Set(snapshot?.terms.map(\.text) ?? [])
            XCTAssertTrue(texts.contains("AncestorWindowDoc.swift"))
            XCTAssertEqual(worker.lastCaptureDiagnosticsForTesting?.windowSource, .focusedAncestorWindow)
        }

        // Fallback 3: appWindows.first
        do {
            let appToken = AXElementToken(AXUIElementCreateApplication(4021))
            let firstWin = AXElementToken(AXUIElementCreateApplication(4022))
            var backend = ScreenVocabularyWorker.Backend.testingStub()
            backend.isProcessTrusted = { true }
            backend.isSecureEventInputEnabled = { false }
            backend.secureInputOwnerPID = { nil }
            backend.makeAppElement = { _ in appToken }
            backend.focusedElement = { _ in nil }
            backend.systemFocusedElement = { _ in nil }
            backend.focusedWindow = { _ in nil }
            backend.mainWindow = { _ in nil }
            backend.elementWindow = { _ in nil }
            backend.appWindows = { _ in [firstWin] }
            backend.elementRole = { _ in kAXWindowRole as String }
            backend.elementSubrole = { _ in nil }
            backend.elementChildren = { _ in [] }
            backend.elementStringAttribute = { token, attr in
                if token == firstWin && attr == (kAXTitleAttribute as String) {
                    return "FirstAppWindowDoc.swift"
                }
                return nil
            }
            let worker = ScreenVocabularyWorker(backend: backend)
            let snapshot = await worker.capture(
                appSnapshot: AccessibilityAppSnapshot(pid: 4021, localizedName: "Browser"),
                generation: 3
            )
            let texts = Set(snapshot?.terms.map(\.text) ?? [])
            XCTAssertTrue(texts.contains("FirstAppWindowDoc.swift"))
            XCTAssertEqual(worker.lastCaptureDiagnosticsForTesting?.windowSource, .firstAppWindow)
        }
    }

    func testFocusedAncestorSeedingFindsSiblingAndPrunesSecureSibling() async {
        let appToken = AXElementToken(AXUIElementCreateApplication(5001))
        let windowToken = AXElementToken(AXUIElementCreateApplication(5002))
        let parentContainer = AXElementToken(AXUIElementCreateApplication(5003))
        let focusedEditor = AXElementToken(AXUIElementCreateApplication(5004))
        let safeSibling = AXElementToken(AXUIElementCreateApplication(5005))
        let secureSibling = AXElementToken(AXUIElementCreateApplication(5006))

        let secureReads = LockedState(0)

        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in appToken }
        backend.focusedElement = { _ in focusedEditor }
        backend.focusedWindow = { _ in windowToken }
        backend.elementParent = { token in
            if token == focusedEditor { return parentContainer }
            return nil
        }
        backend.elementRole = { token in
            if token == secureSibling { return kAXTextFieldRole as String }
            return kAXStaticTextRole as String
        }
        backend.elementSubrole = { token in
            token == secureSibling ? (kAXSecureTextFieldSubrole as String) : nil
        }
        backend.elementChildren = { token in
            // Window children intentionally empty so only ancestor seeding reaches siblings.
            if token == windowToken { return [] }
            if token == parentContainer { return [secureSibling, safeSibling] }
            if token == secureSibling {
                secureReads.withLock { $0 += 1 }
                return []
            }
            return []
        }
        backend.elementStringAttribute = { token, attr in
            if token == secureSibling {
                secureReads.withLock { $0 += 1 }
                return "SecretSiblingValue"
            }
            if token == safeSibling && attr == (kAXValueAttribute as String) {
                return "SeededSiblingSymbol"
            }
            return nil
        }

        let worker = ScreenVocabularyWorker(backend: backend)
        let snapshot = await worker.capture(
            appSnapshot: AccessibilityAppSnapshot(pid: 5001, localizedName: "ElectronEditor"),
            generation: 7
        )
        let texts = Set(snapshot?.terms.map(\.text) ?? [])
        XCTAssertEqual(secureReads.withLock { $0 }, 0, "Secure sibling discovered via ancestor seeding must be pruned")
        XCTAssertFalse(texts.contains("SecretSiblingValue"))
        XCTAssertTrue(texts.contains("SeededSiblingSymbol"))
    }

    func testCaptureDiagnosticsRecordStatuses() async {
        // Untrusted
        do {
            var b = ScreenVocabularyWorker.Backend.testingStub()
            b.isProcessTrusted = { false }
            let w = ScreenVocabularyWorker(backend: b)
            let res = await w.capture(appSnapshot: AccessibilityAppSnapshot(pid: 6001, localizedName: "A"), generation: 1)
            XCTAssertNil(res)
            XCTAssertEqual(w.lastCaptureDiagnosticsForTesting?.status, .untrusted)
        }
        // Global secure input
        do {
            var b = ScreenVocabularyWorker.Backend.testingStub()
            b.isProcessTrusted = { true }
            b.isSecureEventInputEnabled = { true }
            b.secureInputOwnerPID = { nil }
            let w = ScreenVocabularyWorker(backend: b)
            let res = await w.capture(appSnapshot: AccessibilityAppSnapshot(pid: 6002, localizedName: "A"), generation: 2)
            XCTAssertNil(res)
            XCTAssertEqual(w.lastCaptureDiagnosticsForTesting?.status, .secureInput)
        }
        // Focused secure field
        do {
            let f = AXElementToken(AXUIElementCreateApplication(6003))
            var b = ScreenVocabularyWorker.Backend.testingStub()
            b.isProcessTrusted = { true }
            b.isSecureEventInputEnabled = { false }
            b.secureInputOwnerPID = { nil }
            b.focusedElement = { _ in f }
            b.elementRole = { _ in kAXTextFieldRole as String }
            b.elementSubrole = { _ in kAXSecureTextFieldSubrole as String }
            let w = ScreenVocabularyWorker(backend: b)
            let res = await w.capture(appSnapshot: AccessibilityAppSnapshot(pid: 6003, localizedName: "A"), generation: 3)
            XCTAssertNil(res)
            XCTAssertEqual(w.lastCaptureDiagnosticsForTesting?.status, .secureFocused)
        }
        // No window
        do {
            var b = ScreenVocabularyWorker.Backend.testingStub()
            b.isProcessTrusted = { true }
            b.isSecureEventInputEnabled = { false }
            b.secureInputOwnerPID = { nil }
            b.focusedElement = { _ in nil }
            b.systemFocusedElement = { _ in nil }
            b.focusedWindow = { _ in nil }
            b.mainWindow = { _ in nil }
            b.appWindows = { _ in [] }
            let w = ScreenVocabularyWorker(backend: b)
            let res = await w.capture(appSnapshot: AccessibilityAppSnapshot(pid: 6004, localizedName: "A"), generation: 4)
            XCTAssertNil(res)
            XCTAssertEqual(w.lastCaptureDiagnosticsForTesting?.status, .noWindow)
        }
        // Empty extracted vocabulary
        do {
            let win = AXElementToken(AXUIElementCreateApplication(6005))
            var b = ScreenVocabularyWorker.Backend.testingStub()
            b.isProcessTrusted = { true }
            b.isSecureEventInputEnabled = { false }
            b.secureInputOwnerPID = { nil }
            b.focusedElement = { _ in nil }
            b.systemFocusedElement = { _ in nil }
            b.focusedWindow = { _ in win }
            b.elementRole = { _ in kAXWindowRole as String }
            b.elementSubrole = { _ in nil }
            b.elementChildren = { _ in [] }
            b.elementStringAttribute = { _, _ in "" }
            let w = ScreenVocabularyWorker(backend: b)
            let res = await w.capture(appSnapshot: AccessibilityAppSnapshot(pid: 6005, localizedName: "A"), generation: 5)
            XCTAssertNil(res)
            XCTAssertEqual(w.lastCaptureDiagnosticsForTesting?.status, .empty)
        }
    }
}
