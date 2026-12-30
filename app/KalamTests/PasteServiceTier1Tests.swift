import AppKit
import XCTest
@testable import Kalam_test
import ApplicationServices

/// Task 5 (K-56) Tier-1 injection tests — headless, no real AX or pasteboard.
/// Each scenario must result in EXACTLY ONE insertion (AX verified OR Cmd+V),
/// never double-insert, and secure/PID cases must hold without pasteboard exposure.

@MainActor
final class PasteServiceTier1Tests: XCTestCase {
    func testProfileModifierSettleAfterActivationWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["KALAM_PROFILE_MODIFIERS"] == "1" else {
            throw XCTSkip("Optional wall-clock modifier probe")
        }
        // Exercise real scheduler sleeps with simulated key states and dispatch.
        for retry in [false, true] {
            for release in [0, 37, 117, 240, 400] {
                var elapsed: [Int] = []
                var posts = 0
                for _ in 0..<3 {
                    var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
                    var activated = !retry
                    var firstQuery: ContinuousClock.Instant?
                    s.frontmostPID = { activated ? 42 : 41 }
                    s.activeModifierFlags = {
                        let start = firstQuery ?? .now
                        firstQuery = start
                        return start.duration(to: .now) < .milliseconds(release) ? .maskCommand : []
                    }
                    s.axSetSelectedText = { _, _ in .attributeUnsupported }
                    s.postUnicodeText = { _ in
                        if let start = firstQuery { XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(release)) }
                        posts += 1
                        return true
                    }
                    let service = PasteService(strategies: s)
                    do {
                        if retry {
                            try await service.pasteAfterActivation("sample", destination: .init(pid: 42, name: "Editor", isAlive: { true }),
                                bringToFront: { _ in activated = true; return true })
                        } else {
                            try await service.paste("sample", preferPid: 42, pidPostingEnabled: false,
                                keyEventSettleDelayMs: 60, keyEventSettleElapsedMs: 700)
                        }
                    } catch PasteServiceError.modifiersHeld {}
                    let start = try XCTUnwrap(firstQuery)
                    elapsed.append(Int(start.duration(to: .now).millisecondsDouble))
                }
                print("Settle retry=\(retry) releaseMs=\(release) medianMs=\(elapsed.sorted()[1]) posts=\(posts)")
            }
        }
    }

    func testActivatedRetryWaitsForLastModifierAndHoldsLatchedKeys() async throws {
        for release in [0, 37, 117, 240, 250, 251, Int.max] {
            var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
            let start = ContinuousClock.now
            var elapsed = 0
            var activated = false
            var posts = 0
            s.frontmostPID = { activated ? 42 : 41 }
            s.now = { start }
            s.sleepMilliseconds = { elapsed += $0 }
            s.activeModifierFlags = {
                if elapsed < min(release, 30) { return [.maskCommand, .maskShift] }
                return elapsed < release ? .maskShift : []
            }
            s.axSetSelectedText = { _, _ in .attributeUnsupported }
            s.postUnicodeText = { _ in
                XCTAssertTrue(activated)
                XCTAssertGreaterThanOrEqual(elapsed, release)
                posts += 1
                return true
            }
            do {
                try await PasteService(strategies: s).pasteAfterActivation(
                    "sample", destination: .init(pid: 42, name: "Editor", isAlive: { true }),
                    bringToFront: { _ in activated = true; return true }
                )
            } catch PasteServiceError.modifiersHeld { XCTAssertGreaterThan(release, 250) }
            XCTAssertTrue(activated)
            XCTAssertEqual(posts, release <= 250 ? 1 : 0)
            XCTAssertEqual(elapsed, release > 250 ? 250 : ((release + 9) / 10) * 10)
        }
    }

    func testRefusedWriteTimeoutHoldsWithoutDispatchingAnyPaste() async throws {
        let board = isolatedPasteboard()
        let originalCount = board.changeCount
        var strategies = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: board)
        strategies.contentKind = { _ in .native }
        strategies.setMessagingTimeout = { _, _ in }
        var backend = AccessibilityWorker.Backend()
        backend.setMessagingTimeout = { _, _ in false }
        backend.setSelectedText = { _, _ in XCTFail("Unexpected insert"); return .success }
        strategies.accessibilityWorker = AccessibilityWorker(backend: backend)
        do {
            try await PasteService(strategies: strategies).paste("updated", preferPid: 42, pidPostingEnabled: false)
            XCTFail("A refused timeout must stop before dispatch")
        } catch PasteServiceError.uncertainContent {}
        XCTAssertEqual(board.changeCount, originalCount)
    }

    func testIdenticalSelectionConfirmedOnlyAfterCaretCollapses() async throws {
        let element = AXUIElementCreateSystemWide()
        var s = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var selection = NSRange(location: 0, length: 5)
        s.getElementValue = { _ in "hello" }
        s.getSelection = { _ in selection }
        s.axSetSelectedText = { _, _ in
            selection = NSRange(location: 5, length: 0)
            return .success
        }
        try await PasteService(strategies: s).paste("hello", preferPid: 42, pidPostingEnabled: false)
    }

    func testCapturedTimeoutSurvivesActivationAndClipboardFallback() async throws {
        let element = AXUIElementCreateSystemWide()
        let board = isolatedPasteboard()
        board.clearContents()
        board.setString("prior", forType: .string)
        let destination = PasteService.Destination(pid: 42, name: "App", isAlive: { true })
        var s = axStrategies(element: element, pasteboard: board)
        var pid: pid_t = 81
        var probes = 0
        var posts = 0
        s.frontmostPID = { pid }
        s.contentKind = { _ in probes += 1; return probes == 1 ? .uncertain : .native }
        s.getSelection = { _ in XCTFail("Unexpected selection read"); return nil }
        s.getElementValue = { _ in XCTFail("Unexpected value read"); return nil }
        s.axSetSelectedText = { _, _ in XCTFail("Unexpected AX write"); return .failure }
        s.postUnicodeText = { _ in false }
        s.postCmdV = { _ in posts += 1; return false }
        let service = PasteService(strategies: s)
        do {
            try await service.paste(into: element, text: "fixture", destination: destination)
            XCTFail("Expected uncertain classification")
        } catch PasteServiceError.uncertainContent {}
        do {
            try await service.pasteAfterActivation("fixture", destination: destination, expectedElement: element,
                bringToFront: { _ in pid = 42; return true }, uncertainContent: true)
            XCTFail("Expected all methods to decline")
        } catch PasteServiceError.pasteExecutionFailed {}
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(board.string(forType: .string), "prior")
    }


    func testMultiKeyReleaseTimingAndCleanFloor() async throws {
        // Last key up, time since PTT release, configured delay, expected sleep, posts.
        for (release, age, configured, expected, posts) in [
            (0, 700, 60, 0, 1), (0, 0, 60, 12, 1), (10, 0, 60, 12, 1),
            (117, 700, 60, 120, 1), (240, 700, 60, 240, 1), (250, 700, 60, 250, 1),
            (251, 700, 60, 250, 0), (299, 700, 320, 300, 1)
        ] {
            var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
            let start = ContinuousClock.now
            var elapsed = 0
            var count = 0
            s.now = { start }
            s.sleepMilliseconds = { elapsed += $0 }
            s.activeModifierFlags = {
                if elapsed < release / 2 { return [.maskControl, .maskCommand] }
                return elapsed < release ? .maskControl : []
            }
            s.axSetSelectedText = { _, _ in .attributeUnsupported }
            s.postUnicodeText = { _ in count += 1; return true }
            let delay = PasteService.frontmostSettleDelayMs(target: .frontmost, configuredDelayMs: configured,
                elapsedSinceKeyUpMs: age, activeModifierFlags: s.activeModifierFlags())
            do {
                try await PasteService(strategies: s).paste("sample", preferPid: 42, pidPostingEnabled: false,
                    keyEventSettleDelayMs: delay, keyEventSettleElapsedMs: age)
            } catch PasteServiceError.modifiersHeld { XCTAssertEqual(posts, 0) }
            XCTAssertEqual(elapsed, expected, "Last release at \(release) ms")
            XCTAssertEqual(count, posts)
        }
    }

    func testModifierDuringClipboardWaitSuppressesBothPostsAndRestoresBoard() async throws {
        let board = isolatedPasteboard()
        board.clearContents()
        board.setString("prior", forType: .string)
        var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: board)
        var held = false
        s.axSetSelectedText = { _, _ in .attributeUnsupported }
        s.postUnicodeText = { _ in false }
        s.postCmdVToPid = { _, _ in XCTFail("Unexpected PID post"); return false }
        s.afterClipboardWrite = { held = true }
        s.activeModifierFlags = { held ? .maskAlternate : [] }
        do {
            try await PasteService(strategies: s).paste("fixture", preferPid: 42, pidPostingEnabled: true)
            XCTFail("Expected a hold")
        } catch PasteServiceError.modifiersHeld {}
        XCTAssertTrue(held)
        XCTAssertEqual(board.string(forType: .string), "prior")
    }


    func testUncertainClassificationSkipsReadsAndRevalidatesField() async throws {
        for safe in [true, false] {
            let element = AXUIElementCreateSystemWide()
            var s = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var classified = false
            var posts = 0
            s.activeModifierFlags = { [] }
            s.contentKind = { _ in classified = true; return .uncertain }
            s.getElementRole = { _ in classified && !safe ? nil : "AXTextArea" }
            s.getElementValue = { _ in XCTFail("Read after timeout"); return nil }
            s.getSelection = { _ in XCTFail("Selection after timeout"); return nil }
            s.axSetSelectedText = { _, _ in XCTFail("Unexpected AX write"); return .failure }
            s.postUnicodeText = { text in posts += 1; XCTAssertEqual(text, "Original."); return true }
            do {
                try await PasteService(strategies: s).paste("Original.")
                XCTAssertTrue(safe)
            } catch PasteServiceError.frontmostChanged { XCTAssertFalse(safe) }
            XCTAssertEqual(posts, safe ? 1 : 0)
        }
    }

    func testForcedPasteUsesSearchFormattingWithoutReadingFullValue() async throws {
        var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
        s.forcePaste = { _ in true }
        s.activeModifierFlags = { [] }
        s.getElementSubrole = { _ in kAXSearchFieldSubrole }
        s.getElementValue = { _ in XCTFail("Document read"); return nil }
        s.axSetSelectedText = { _, _ in XCTFail("AX write"); return .failure }
        s.postUnicodeText = { XCTAssertEqual($0, "Query"); return true }
        try await PasteService(strategies: s).paste("Query.")
    }

    func testModifierHeldAcrossLongASRAndManualRetryBlocksPosts() async throws {
        let delay = PasteService.frontmostSettleDelayMs(target: .frontmost, configuredDelayMs: 60,
            elapsedSinceKeyUpMs: 700, activeModifierFlags: .maskCommand)
        XCTAssertGreaterThanOrEqual(delay, 250)
        for retry in [true, false] {
            var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
            var posts = 0
            var slept = 0
            let start = ContinuousClock.now
            s.now = { start }
            s.activeModifierFlags = { .maskCommand }
            s.sleepMilliseconds = { slept += $0 }
            s.axSetSelectedText = { _, _ in .attributeUnsupported }
            s.postUnicodeText = { _ in posts += 1; return true }
            let service = PasteService(strategies: s)
            do {
                if retry {
                    try await service.pasteAfterActivation("sample", destination: .init(pid: 42, name: "App", isAlive: { true }),
                        bringToFront: { _ in true })
                } else {
                    try await service.paste("sample", preferPid: 42, pidPostingEnabled: false,
                                            keyEventSettleDelayMs: delay, keyEventSettleElapsedMs: 700)
                }
                XCTFail("Must hold until release")
            } catch PasteServiceError.modifiersHeld {}
            XCTAssertEqual(posts, 0)
            XCTAssertEqual(slept, 250)
        }
    }

    func testNewModifierBetweenUnicodeBurstsPreventsReplay() async throws {
        var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
        var posts = 0
        s.activeModifierFlags = { posts > 0 ? .maskShift : [] }
        s.sleepMilliseconds = { _ in }
        s.axSetSelectedText = { _, _ in .attributeUnsupported }
        s.postUnicodeText = nil
        s.postUnicodeChunk = { _ in posts += 1; return true }
        do {
            try await PasteService(strategies: s).paste(String(repeating: "a", count: 70))
            XCTFail("Expected interrupted delivery")
        } catch PasteServiceError.deliveryUnconfirmed {}
        XCTAssertEqual(posts, 1)
    }

    func testUnconfirmedSearchRetryUsesPrefixWithoutReadingDocument() async throws {
        var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
        s.getElementSubrole = { _ in kAXSearchFieldSubrole }
        s.getElementValue = { _ in XCTFail("Unexpected full document"); return nil }
        s.getSelection = { _ in NSRange(location: 9, length: 0) }
        var backend = AccessibilityWorker.Backend()
        backend.stringForRange = { _, _ in "We should" }
        s.accessibilityWorker = AccessibilityWorker(backend: backend)
        s.activeModifierFlags = { [] }
        s.axSetSelectedText = { _, _ in XCTFail("Unexpected retry write"); return .failure }
        var posted: [String] = []
        s.postUnicodeText = { posted.append($0); return true }
        let held = PasteService.HeldTranscript(session: UUID(), text: "Ship it.",
            destination: .init(pid: 42, name: "App", isAlive: { true }), holdReason: .deliveryUnconfirmed)
        try await held.deliver(using: PasteService(strategies: s), bringToFront: { _ in true })
        XCTAssertEqual(posted, [" ship it"])
    }

    func testSecureInputRefusesClipboardPrefetch() {
        let board = isolatedPasteboard()
        board.clearContents()
        board.setString("fixture", forType: .string)
        var s = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: board)
        s.isSecureEventInputEnabled = { true }
        XCTAssertNil(PasteService(strategies: s).prefetchClipboardSnapshotForNonAX(targetElement: nil, destinationPID: 42))
        s.isSecureEventInputEnabled = { false }
        s.secureInputOwnerPID = { 42 }
        XCTAssertNil(PasteService(strategies: s).prefetchClipboardSnapshotForNonAX(targetElement: nil, destinationPID: 42))
    }

    func testDescendantFallbackRevalidatesBeforeFirstPost() async throws {
        for change in ["none", "pid", "secure", "terminated"] {
            let element = AXUIElementCreateSystemWide()
            var s = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var changed = false
            var posts = 0
            s.activeModifierFlags = { [] }
            s.frontmostPID = { changed && change == "pid" ? 43 : 42 }
            s.isSecureEventInputEnabled = { changed && change == "secure" }
            s.resolveFocusedElement = { _ in
                .success(.init(element: element, appName: "Editor", strategy: "focused window descendant search"))
            }
            s.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(.init(reason: "no direct focus")) }
            s.isElementFocused = { _ in changed = true; return true }
            s.axSetSelectedText = { _, _ in .attributeUnsupported }
            s.postUnicodeText = { _ in posts += 1; return true }
            do {
                try await PasteService(strategies: s).paste("hello", preferPid: 42, pidPostingEnabled: false,
                    targetIsAlive: { !(changed && change == "terminated") }, expectedElement: element)
                XCTAssertEqual(change, "none")
            } catch PasteServiceError.frontmostChanged { XCTAssertEqual(change, "pid") }
              catch PasteServiceError.secureInputActive { XCTAssertEqual(change, "secure") }
              catch PasteServiceError.destinationUnavailable { XCTAssertEqual(change, "terminated") }
            XCTAssertTrue(changed)
            XCTAssertEqual(posts, change == "none" ? 1 : 0, change)
        }
    }

    private func isolatedPasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("Tier1Tests.\(UUID().uuidString)"))
    }

    func testCaretContextModel() async throws {
        let board = isolatedPasteboard()
        for field in ["ordinary", "search", "secure"] {
            for full in [false, true] {
                for caret in [0, 1, 79, 80, 81, 1000, NSNotFound, -1] {
                    for reply in ["exact", "short", "unsupported"] {
                        var backend = AccessibilityWorker.Backend()
                        let readable = field != "secure"
                        let eligible = caret > 0 && caret != NSNotFound
                        let prefix = String(repeating: "a", count: eligible ? caret : 0)
                        backend.elementValue = { _ in
                            XCTAssertTrue(readable)
                            return full ? prefix : nil
                        }
                        backend.elementSelection = { _ in
                            XCTAssertTrue(readable)
                            return NSRange(location: caret, length: 0)
                        }
                        backend.stringForRange = { _, range in
                            XCTAssertFalse(Thread.isMainThread)
                            XCTAssertTrue(readable && !full && eligible)
                            XCTAssertEqual(range, NSRange(location: max(0, caret - 80), length: min(80, caret)))
                            switch reply {
                            case "exact": return String(prefix.suffix(80))
                            case "short": return String(prefix.suffix(80).dropLast())
                            default: return nil
                            }
                        }
                        var strategies = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: board)
                        strategies.accessibilityWorker = AccessibilityWorker(backend: backend)
                        strategies.getElementValue = nil
                        strategies.getSelection = nil
                        strategies.getElementSubrole = { _ in
                            switch field {
                            case "search": return kAXSearchFieldSubrole
                            case "secure": return kAXSecureTextFieldSubrole
                            default: return nil
                            }
                        }
                        let spaced = eligible && (full || reply == "exact")
                        let expected = (spaced ? " and more" : "And more") + (field == "search" ? "" : ".")
                        strategies.axSetSelectedText = { _, text in
                            XCTAssertTrue(readable)
                            XCTAssertEqual(text, expected)
                            return .attributeUnsupported
                        }
                        strategies.postUnicodeText = { text in
                            XCTAssertEqual(text, expected)
                            return true
                        }
                        do {
                            try await PasteService(strategies: strategies).paste("And more.", preferPid: 42, pidPostingEnabled: false)
                            XCTAssertTrue(readable)
                        } catch PasteServiceError.secureField {
                            XCTAssertFalse(readable)
                        }
                    }
                }
            }
        }
    }

    func testWebEditorWithEmptyValueAndZeroOffsetPreservesTranscription() async throws {
        var strategies = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
        strategies.contentKind = { _ in .web }
        strategies.getElementValue = { _ in "" }
        strategies.getSelection = { _ in NSRange(location: 0, length: 0) }
        var backend = AccessibilityWorker.Backend()
        backend.stringForRange = { _, _ in XCTFail("No range precedes offset zero"); return nil }
        strategies.accessibilityWorker = AccessibilityWorker(backend: backend)
        strategies.axSetSelectedText = { _, _ in XCTFail("Unexpected web AX write"); return .failure }
        var posted: [String] = []
        strategies.postUnicodeText = { posted.append($0); return true }

        try await PasteService(strategies: strategies).paste("And more.", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(posted, ["And more."])
    }

    func testWebSearchUsesRangeWhenValueUnavailable() async throws {
        var strategies = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
        strategies.contentKind = { _ in .web }
        strategies.getElementSubrole = { _ in kAXSearchFieldSubrole }
        strategies.getElementValue = { _ in nil }
        strategies.getSelection = { _ in NSRange(location: 9, length: 0) }
        var backend = AccessibilityWorker.Backend()
        backend.stringForRange = { _, _ in "We should" }
        strategies.accessibilityWorker = AccessibilityWorker(backend: backend)
        strategies.axSetSelectedText = { _, _ in XCTFail("Unexpected web AX write"); return .failure }
        strategies.postUnicodeText = { text in
            XCTAssertEqual(text, " and more")
            return true
        }
        try await PasteService(strategies: strategies).paste("And more.", preferPid: 42, pidPostingEnabled: false)
    }

    func testSearchFieldFormatsAXAndUnicodeFallback() async throws {
        var strategies = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: isolatedPasteboard())
        strategies.getElementSubrole = { _ in kAXSearchFieldSubrole }
        strategies.axSetSelectedText = { _, text in
            XCTAssertEqual(text, "quarterly budget 2026")
            return .attributeUnsupported
        }
        strategies.postUnicodeText = { text in
            XCTAssertEqual(text, "quarterly budget 2026")
            return true
        }
        try await PasteService(strategies: strategies).paste("quarterly budget 2026.", preferPid: 42, pidPostingEnabled: false)
    }

    func testUnreadableInitialValueStopsAfterSuccessfulWrite() async throws {
        let board = isolatedPasteboard()
        let originalChangeCount = board.changeCount
        var strategies = axStrategies(element: AXUIElementCreateSystemWide(), pasteboard: board)
        var reads = 0
        var writes = 0
        strategies.getElementValue = { _ in
            reads += 1
            return reads == 1 ? nil : "updated"
        }
        var selectionReads = 0
        strategies.getSelection = { _ in
            selectionReads += 1
            return NSRange(location: 3, length: 0)
        }
        var backend = AccessibilityWorker.Backend()
        backend.stringForRange = { _, range in
            XCTAssertEqual(range, NSRange(location: 0, length: 3))
            return "😀a"
        }
        strategies.accessibilityWorker = AccessibilityWorker(backend: backend)
        strategies.axSetSelectedText = { _, text in
            XCTAssertEqual(text, " updated")
            writes += 1
            return .success
        }
        strategies.sleepMilliseconds = { _ in XCTFail("Cannot verify without the original value") }

        do {
            try await PasteService(strategies: strategies).paste("updated", preferPid: 42, pidPostingEnabled: false)
            XCTFail("Delivery must remain unconfirmed")
        } catch PasteServiceError.deliveryUnconfirmed {}
        XCTAssertEqual(selectionReads, 1)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(board.changeCount, originalChangeCount)
    }

    func testSuccessfulSetWithUnchangedPrefilledValueDoesNotFallThrough() async throws {
        let pasteboard = isolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let originalChangeCount = pasteboard.changeCount
        let element = AXUIElementCreateSystemWide()
        var setCalls = 0
        var posts = 0
        var strategies = axStrategies(element: element, pasteboard: pasteboard)
        strategies.axSetSelectedText = { _, _ in setCalls += 1; return .success }
        strategies.getElementValue = { _ in "hello verified was already here" }
        strategies.postUnicodeText = { _ in posts += 1; return false }
        strategies.postCmdV = { _ in posts += 1; return true }
        let service = PasteService(strategies: strategies)
        do {
            try await service.paste("hello verified", preferPid: 42, pidPostingEnabled: false)
            XCTFail("An unchanged prefilled value cannot confirm delivery")
        } catch PasteServiceError.deliveryUnconfirmed {}
        XCTAssertEqual(setCalls, 1)
        XCTAssertEqual(posts, 0)
        XCTAssertEqual(pasteboard.changeCount, originalChangeCount)
    }

    func testInsertPreservesPrefilledValueAroundSelection() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var document = "Before replace after"
        var setCalls = 0
        strategies.getElementValue = { _ in document }
        strategies.getSelection = { _ in NSRange(location: 7, length: 7) }
        strategies.axSetSelectedText = { target, text in
            XCTAssertTrue(target === element)
            setCalls += 1
            document = "Before \(text) after"
            return .success
        }
        try await PasteService(strategies: strategies).paste("dictation", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(document, "Before dictation after")
        XCTAssertEqual(setCalls, 1)
    }

    func testAXVerificationChecksEntireDocumentDuringConcurrentEdits() async throws {
        for changesPrefix in [true, false] {
            let element = AXUIElementCreateSystemWide()
            let board = isolatedPasteboard()
            let originalChangeCount = board.changeCount
            var strategies = axStrategies(element: element, pasteboard: board)
            let prefix = "a" + String(repeating: "α", count: 10_000)
            let suffix = String(repeating: "β", count: 10_000) + "z"
            let before = prefix + "🚀" + suffix
            let text = "🪐"
            let after = changesPrefix
                ? "b" + prefix.dropFirst() + text + suffix
                : prefix + text + suffix.dropLast() + "y"
            var writes = 0
            var reads = 0
            var backoff: [Int] = []
            strategies.getElementValue = { _ in
                reads += 1
                return writes == 0 ? before : after
            }
            strategies.getSelection = { _ in NSRange(location: prefix.utf16.count, length: 2) }
            strategies.axSetSelectedText = { _, _ in writes += 1; return .success }
            strategies.sleepMilliseconds = { backoff.append($0) }

            do {
                try await PasteService(strategies: strategies).paste(text, preferPid: 42, pidPostingEnabled: false)
                XCTFail("An edit outside the selection leaves delivery unconfirmed")
            } catch PasteServiceError.deliveryUnconfirmed {}
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(reads, 1 + PasteService.verifyBackoffDelaysMs.count)
            XCTAssertEqual(backoff, Array(PasteService.verifyBackoffDelaysMs.dropFirst()))
            XCTAssertEqual(board.changeCount, originalChangeCount)
        }
    }

    func testAXVerificationUsesUTF16SelectionAndAcceptsCanonicalReadback() async throws {
        let prefix = "🚀، Καλημέρα "
        let before = prefix + "🤖" + " suffix"
        for after in [prefix + "é suffix", prefix + "e\u{301} suffix"] {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var document = before
            strategies.getElementValue = { _ in document }
            strategies.getSelection = { _ in NSRange(location: prefix.utf16.count, length: 2) }
            strategies.axSetSelectedText = { _, _ in document = after; return .success }
            strategies.sleepMilliseconds = { _ in XCTFail("Expected immediate verification") }

            try await PasteService(strategies: strategies).paste("é", preferPid: 42, pidPostingEnabled: false)
        }
    }

    func testAXVerificationWithUnavailableSelectionRequiresWholeValueMatch() async throws {
        let element = AXUIElementCreateSystemWide()
        let board = isolatedPasteboard()
        let originalChangeCount = board.changeCount
        var strategies = axStrategies(element: element, pasteboard: board)
        var writes = 0
        strategies.getElementValue = { _ in writes == 0 ? "original" : "prefix dictation suffix" }
        strategies.axSetSelectedText = { _, _ in writes += 1; return .success }
        strategies.sleepMilliseconds = { _ in }

        do {
            try await PasteService(strategies: strategies).paste("dictation", preferPid: 42, pidPostingEnabled: false)
            XCTFail("A substring cannot confirm delivery without a selection")
        } catch PasteServiceError.deliveryUnconfirmed {}
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(board.changeCount, originalChangeCount)
    }

    func testAXMessagingFailureAfterPossibleWriteSuppressesFallback() async throws {
        let element = AXUIElementCreateSystemWide()
        let board = isolatedPasteboard()
        let originalChangeCount = board.changeCount
        var strategies = axStrategies(element: element, pasteboard: board)
        var writes = 0
        var reads = 0
        strategies.getElementValue = { _ in
            reads += 1
            return writes == 0 ? "original" : "dictation"
        }
        strategies.axSetSelectedText = { _, _ in writes += 1; return .cannotComplete }
        strategies.sleepMilliseconds = { _ in XCTFail("An ambiguous AX error exits immediately") }

        do {
            try await PasteService(strategies: strategies).paste("dictation", preferPid: 42, pidPostingEnabled: false)
            XCTFail("An ambiguous write leaves delivery unconfirmed")
        } catch PasteServiceError.deliveryUnconfirmed {}
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(board.changeCount, originalChangeCount)
    }

    func testCancellationAfterSuccessfulAXWriteSuppressesFallback() async throws {
        let pasteboard = isolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: pasteboard)
        var written: [String] = []
        strategies.axSetSelectedText = { target, text in
            XCTAssertTrue(target === element)
            written.append(text)
            withUnsafeCurrentTask { $0?.cancel() }
            return .success
        }
        let service = PasteService(strategies: strategies)
        let task = Task { try await service.paste("dictation", preferPid: 42, pidPostingEnabled: false) }
        do {
            try await task.value
            XCTFail("Canceled readback leaves delivery unconfirmed")
        } catch PasteServiceError.deliveryUnconfirmed {}
        XCTAssertEqual(written, ["dictation"])
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    func testDefinitiveAXRefusalAllowsOneCmdV() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var sets = 0
        var posts = 0
        strategies.axSetSelectedText = { _, _ in sets += 1; return .attributeUnsupported }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in posts += 1; return true }
        try await PasteService(strategies: strategies).paste("dictation", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(sets, 1)
        XCTAssertEqual(posts, 1)
    }

    private func axStrategies(element: AXUIElement, pasteboard: NSPasteboard) -> PasteService.PasteStrategies {
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { 42 }
        strategies.axGetPid = { _ in 42 }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.getElementSubrole = { _ in nil }
        strategies.getSelection = { _ in nil }
        strategies.getElementValue = { _ in "before" }
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "Editor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "Editor", strategy: "test"))
        }
        strategies.postUnicodeText = { _ in XCTFail("Unexpected global unicode post"); return false }
        strategies.postCmdV = { _ in XCTFail("Unexpected Cmd+V"); return false }
        strategies.pasteboard = pasteboard
        strategies.restoreDelay = 0
        return strategies
    }

    // Secure field refusal BEFORE pasteboard exposure — no clipboard write, hold.
    func testSecureFieldRefusalBeforePasteboardExposure() async {
        let pasteboard = isolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("user-clip", forType: .string)
        let startChange = pasteboard.changeCount

        let fakeElement = AXUIElementCreateSystemWide()
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in XCTFail("unicode must not be attempted on secure field"); return false }
        strategies.postCmdV = { _ in XCTFail("CmdV must not be posted on secure field"); return false }
        strategies.pasteboard = pasteboard
        strategies.resolveFocusedElement = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "SecureApp", strategy: "test")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "SecureApp", strategy: "test")) }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.getElementSubrole = { _ in "AXSecureTextField" }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.axGetPid = { _ in nil }
        strategies.frontmostPID = { nil }

        let service = PasteService(strategies: strategies)
        do {
            try await service.paste("secret", preferPid: nil, pidPostingEnabled: false)
            XCTFail("secure field must throw")
        } catch PasteServiceError.secureField {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(pasteboard.changeCount, startChange, "secure field must not touch pasteboard")
        XCTAssertEqual(pasteboard.string(forType: .string), "user-clip")
    }

    // Secure input global refusal before pasteboard — IsSecureEventInputEnabled true
    func testSecureInputGlobalRefusal() async {
        let pasteboard = isolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("user", forType: .string)
        let start = pasteboard.changeCount

        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { true }
        strategies.secureInputOwnerPID = { nil }
        strategies.pasteboard = pasteboard

        let service = PasteService(strategies: strategies)
        do {
            try await service.paste("hello", preferPid: nil, pidPostingEnabled: false)
            XCTFail("must throw secureInputActive")
        } catch PasteServiceError.secureInputActive {
        } catch { XCTFail("wrong error \(error)") }
        XCTAssertEqual(pasteboard.changeCount, start)
    }

    // PID mismatch → hold, never blind Cmd+V, no pasteboard
    func testPIDMismatchHoldsWithoutPasteboard() async {
        let pasteboard = isolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("orig", forType: .string)
        let start = pasteboard.changeCount

        let fakeElement = AXUIElementCreateSystemWide()
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in XCTFail("must not post unicode on PID mismatch"); return false }
        strategies.postCmdV = { _ in XCTFail("must not CmdV on PID mismatch"); return false }
        strategies.pasteboard = pasteboard
        strategies.resolveFocusedElement = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "App", strategy: "test")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "App", strategy: "test")) }
        strategies.axGetPid = { _ in 999 }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { 123 } // not used here, element PID is checked
        strategies.getElementValue = { _ in nil }
        strategies.axSetSelectedText = { _, _ in .success }

        let service = PasteService(strategies: strategies)
        do {
            try await service.paste("hello", preferPid: 123, pidPostingEnabled: false)
            XCTFail("PID mismatch must throw")
        } catch PasteServiceError.pidMismatch {
        } catch { XCTFail("wrong \(error)") }
        XCTAssertEqual(pasteboard.changeCount, start)
    }

    // Frontmost re-check after AX window: captured PID != current frontmost → hold, no global
    func testFrontmostChangedHolds() async {
        let pasteboard = isolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("orig", forType: .string)
        let start = pasteboard.changeCount

        let fakeElement = AXUIElementCreateSystemWide()
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in XCTFail("must not unicode after frontmost changed"); return false }
        strategies.postCmdV = { _ in XCTFail("must not CmdV after frontmost changed"); return false }
        strategies.pasteboard = pasteboard
        // Tier-1 will fail verification (so we reach frontmost check)
        strategies.resolveFocusedElement = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "App", strategy: "test")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "App", strategy: "test")) }
        strategies.axGetPid = { _ in 42 }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.axSetSelectedText = { _, _ in .success }
        strategies.getElementValue = { _ in "old" } // lie → verification fails
        strategies.setMessagingTimeout = { _, _ in }
        // After AX window, frontmost is now 99, captured was 42 → mismatch
        strategies.frontmostPID = { 99 }

        let service = PasteService(strategies: strategies)
        do {
            try await service.paste("hello", preferPid: 42, pidPostingEnabled: false)
            XCTFail("must throw frontmostChanged")
        } catch PasteServiceError.frontmostChanged {
        } catch { XCTFail("wrong \(error)") }
        XCTAssertEqual(pasteboard.changeCount, start)
    }

    // Slow SET with override: SET takes > global timeout but with override it succeeds via AX alone, exactly once.
    func testSlowSetWithOverrideSucceedsViaAXOnly() async throws {
        let pasteboard = isolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("orig", forType: .string)

        let fakeElement = AXUIElementCreateSystemWide()
        var axSetCalls = 0
        var cmdVCalls = 0

        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in cmdVCalls += 1; return true }
        strategies.pasteboard = pasteboard
        strategies.restoreDelay = 0
        strategies.resolveFocusedElement = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "SlowApp", strategy: "test")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "SlowApp", strategy: "test")) }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { nil }
        strategies.axGetPid = { _ in nil }
        strategies.getElementRole = { _ in "AXTextField" }
        // Simulate slow SET that still succeeds, and value eventually matches
        strategies.axSetSelectedText = { _, _ in
            axSetCalls += 1
            // Simulate 100ms delay inside SET (slow app)
            Thread.sleep(forTimeInterval: 0.1)
            return .success
        }
        var pollCount = 0
        strategies.getElementValue = { _ in
            pollCount += 1
            // First poll returns old, second returns expected
            return pollCount >= 2 ? "slow text" : "old"
        }
        strategies.setMessagingTimeout = { _, _ in }

        // Set override to 1500 ms (1.5s) so the slow app is covered
        UserDefaults.standard.set(1500, forKey: "internal.paste.setVerifyTimeoutOverrideMs")
        defer { UserDefaults.standard.removeObject(forKey: "internal.paste.setVerifyTimeoutOverrideMs") }

        let service = PasteService(strategies: strategies)
        try await service.paste("slow text", preferPid: nil, pidPostingEnabled: false)

        XCTAssertEqual(axSetCalls, 1)
        XCTAssertEqual(cmdVCalls, 0, "with override, slow SET should succeed via AX only, no CmdV fallback")
    }

    // AppQuirks forcePaste: bundle in table skips Tier-1, goes directly to global (exactly one)
    func testAppQuirksForcePasteSkipsTier1() async throws {
        // We cannot inject a real bundleID into the static table (it's empty), but we can test
        // the helper directly and verify that when shouldForcePaste is true, Tier-1 is not called.
        XCTAssertFalse(AppQuirks.shouldForcePaste(bundleID: "com.apple.TextEdit"), "empty table must not force")
        XCTAssertFalse(AppQuirks.shouldForcePaste(bundleID: nil))
        // Governance: table is empty, so this test just pins the empty state.
        // A future entry would be tested by adding it to the table and verifying that
        // pasting into that app skips the AX SET (mocked to fail) and goes to CmdV.
        let fakeElement = AXUIElementCreateSystemWide()
        var axSetCalls = 0
        var cmdVCalls = 0
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in cmdVCalls += 1; return true }
        strategies.pasteboard = isolatedPasteboard()
        strategies.resolveFocusedElement = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "TextEdit", strategy: "test")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "TextEdit", strategy: "test")) }
        strategies.axSetSelectedText = { _, _ in axSetCalls += 1; return .success }
        strategies.getElementValue = { _ in axSetCalls == 0 ? "" : "hello" }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { nil }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.axGetPid = { _ in nil }
        // Even though element would succeed, if the bundle were in quirks, we would skip.
        // Since table is empty, we expect Tier-1 to be attempted.
        let service = PasteService(strategies: strategies)
        try await service.paste("hello", preferPid: nil, pidPostingEnabled: false)
        XCTAssertEqual(axSetCalls, 1, "without quirk, Tier-1 is attempted")
        XCTAssertEqual(cmdVCalls, 0, "Tier-1 success means no CmdV")
    }

    // Captured-element secure refusal
    func testCapturedElementSecureFieldThrows() async {
        let fakeElement = AXUIElementCreateSystemWide()
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.getElementSubrole = { _ in "AXSecureTextField" }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        let service = PasteService(strategies: strategies)
        do {
            try await service.paste(into: fakeElement, text: "secret")
            XCTFail("must throw secureField")
        } catch PasteServiceError.secureField {
        } catch { XCTFail("wrong \(error)") }
    }

    // Captured-element verified success exactly once
    func testCapturedElementVerifiedSuccess() async throws {
        let fakeElement = AXUIElementCreateSystemWide()
        var setCalls = 0
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.axSetSelectedText = { _, _ in setCalls += 1; return .success }
        strategies.getElementValue = { _ in setCalls == 0 ? "" : "captured hello" }
        strategies.setMessagingTimeout = { _, _ in }
        let service = PasteService(strategies: strategies)
        try await service.paste(into: fakeElement, text: "captured hello")
        XCTAssertEqual(setCalls, 1)
    }

    func testImmediateAXReadbackConfirmsWithZeroSleeps() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var document = ""
        var recordedSleeps: [Int] = []
        strategies.getElementValue = { _ in document }
        strategies.axSetSelectedText = { _, text in
            document = text
            return .success
        }
        strategies.sleepMilliseconds = { ms in
            recordedSleeps.append(ms)
        }

        try await PasteService(strategies: strategies).paste("instant", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(document, "instant")
        XCTAssertEqual(recordedSleeps, [], "synchronous AX update must confirm on immediate probe without sleeping")
    }

    func testDelayedAXReadbackUsesEscalatingBackoffUpToFull120msBudget() async throws {
        // Succeed on probe 2 (after 8 ms sleep)
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var document = "old"
            var readCount = 0
            var recordedSleeps: [Int] = []
            strategies.getElementValue = { _ in
                readCount += 1
                // Read 1 = before; Read 2 = probe 0ms (stale); Read 3 = probe 8ms (updated)
                return readCount >= 3 ? "updated" : document
            }
            strategies.axSetSelectedText = { _, _ in .success }
            strategies.sleepMilliseconds = { ms in
                recordedSleeps.append(ms)
            }
            try await PasteService(strategies: strategies).paste("updated", preferPid: 42, pidPostingEnabled: false)
            XCTAssertEqual(recordedSleeps, [8])
        }

        // Succeed on probe 5 (after full escalating backoff [8, 20, 40, 52])
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var readCount = 0
            var recordedSleeps: [Int] = []
            strategies.getElementValue = { _ in
                readCount += 1
                // Read 1 = before; Reads 2..5 = probes 1..4; Read 6 = probe 5
                return readCount >= 6 ? "updated" : "old"
            }
            strategies.axSetSelectedText = { _, _ in .success }
            strategies.sleepMilliseconds = { ms in
                recordedSleeps.append(ms)
            }
            try await PasteService(strategies: strategies).paste("updated", preferPid: 42, pidPostingEnabled: false)
            XCTAssertEqual(recordedSleeps, [8, 20, 40, 52])
            XCTAssertEqual(recordedSleeps.reduce(0, +), 120)
        }

        // Never matches: throws deliveryUnconfirmed after full 120 ms backoff
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var recordedSleeps: [Int] = []
            strategies.getElementValue = { _ in "old" }
            strategies.axSetSelectedText = { _, _ in .success }
            strategies.sleepMilliseconds = { ms in
                recordedSleeps.append(ms)
            }
            do {
                try await PasteService(strategies: strategies).paste("updated", preferPid: 42, pidPostingEnabled: false)
                XCTFail("unchanged value must throw deliveryUnconfirmed")
            } catch PasteServiceError.deliveryUnconfirmed {}
            XCTAssertEqual(recordedSleeps, [8, 20, 40, 52])
            XCTAssertEqual(recordedSleeps.reduce(0, +), 120)
        }
    }

    func testTier1AXSkipsKeyEventSettleDelayAndFallbackAppliesIt() async throws {
        // 1. Native AX succeeds immediately → zero keyEventSettleDelayMs sleep
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var readCount = 0
            var recordedSleeps: [Int] = []
            strategies.getElementValue = { _ in
                readCount += 1
                return readCount == 1 ? "" : "hello"
            }
            strategies.axSetSelectedText = { _, _ in .success }
            strategies.postUnicodeText = { _ in XCTFail("should not fall back to Unicode"); return false }
            strategies.sleepMilliseconds = { ms in recordedSleeps.append(ms) }

            try await PasteService(strategies: strategies).paste(
                "hello",
                preferPid: 42,
                pidPostingEnabled: false,
                keyEventSettleDelayMs: 60
            )
            XCTAssertTrue(recordedSleeps.isEmpty)
        }

        // 2. A permanently held key gets the release budget, then a retry.
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var recordedSleeps: [Int] = []
            strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
            let start = ContinuousClock.now
            strategies.now = { start }
            strategies.activeModifierFlags = { .maskCommand }
            strategies.sleepMilliseconds = { ms in recordedSleeps.append(ms) }
            do {
                try await PasteService(strategies: strategies).paste(
                    "hello", preferPid: 42, pidPostingEnabled: false, keyEventSettleDelayMs: 60
                )
                XCTFail("Unexpected delivery")
            } catch PasteServiceError.modifiersHeld {}
            XCTAssertEqual(recordedSleeps.reduce(0, +), 250)
        }

        // 3. Clean HID modifiers + >= 12 ms elapsed since key-up → zero settle wait
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var recordedSleeps: [Int] = []
            strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
            strategies.postUnicodeText = { _ in true }
            strategies.activeModifierFlags = { [] }
            strategies.sleepMilliseconds = { ms in recordedSleeps.append(ms) }

            let delayMs = PasteService.frontmostSettleDelayMs(
                target: .frontmost,
                configuredDelayMs: 60,
                elapsedSinceKeyUpMs: 15,
                activeModifierFlags: []
            )
            XCTAssertEqual(delayMs, 0)

            try await PasteService(strategies: strategies).paste(
                "hello",
                preferPid: 42,
                pidPostingEnabled: false,
                keyEventSettleDelayMs: delayMs,
                keyEventSettleElapsedMs: 15
            )
            XCTAssertTrue(recordedSleeps.isEmpty)
        }

        // 4. Held modifier clears mid-wait → exits early once clean and >= 12 ms elapsed
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var recordedSleeps: [Int] = []
            var polls = 0
            strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
            strategies.postUnicodeText = { _ in true }
            strategies.activeModifierFlags = {
                polls += 1
                // Held during first check, cleared after first 10 ms sleep slice
                return polls == 1 ? .maskCommand : []
            }
            strategies.sleepMilliseconds = { ms in recordedSleeps.append(ms) }

            try await PasteService(strategies: strategies).paste(
                "hello",
                preferPid: 42,
                pidPostingEnabled: false,
                keyEventSettleDelayMs: 60,
                keyEventSettleElapsedMs: 5
            )
            // First slice (10 ms) reaches 15 ms total elapsed and sees clean flags on check 2 → exits early at 10 ms
            XCTAssertEqual(recordedSleeps, [10])
        }

        // 5. Early non-AX clipboard prefetch respects targetElement guard
        do {
            let pasteboard = isolatedPasteboard()
            pasteboard.clearContents()
            pasteboard.setString("saved-clip", forType: .string)
            let element = AXUIElementCreateSystemWide()
            let strategies = axStrategies(element: element, pasteboard: pasteboard)
            let service = PasteService(strategies: strategies)
            XCTAssertNotNil(service.prefetchClipboardSnapshotForNonAX(targetElement: nil, destinationPID: 42))
            XCTAssertNil(service.prefetchClipboardSnapshotForNonAX(targetElement: element, destinationPID: 42))
        }
    }

    // MARK: - Smart Spacing & Mid-Sentence Continuation Casing (§4.1)

    func testSmartSpacingAXInsertPrependsSpaceWithoutExtraReads() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var document = "hello"
        var valueReads = 0
        var selectionReads = 0
        strategies.getElementValue = { _ in
            valueReads += 1
            return document
        }
        strategies.getSelection = { _ in
            selectionReads += 1
            return NSRange(location: 5, length: 0)
        }
        strategies.axSetSelectedText = { _, inserted in
            document += inserted
            return .success
        }

        try await PasteService(strategies: strategies).paste("world", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(document, "hello world")
        // 1 baseline read + 1 immediate readback verify; 1 selection read. Zero extra AX IPC.
        XCTAssertEqual(valueReads, 2)
        XCTAssertEqual(selectionReads, 1)
    }

    func testSmartSpacingAXInsertDoesNotDoubleSpace() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var document = "hello "
        strategies.getElementValue = { _ in document }
        strategies.getSelection = { _ in NSRange(location: 6, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            document += inserted
            return .success
        }

        try await PasteService(strategies: strategies).paste("world", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(document, "hello world")
    }

    func testSmartSpacingMidSentenceLowercasesAndRespectsProtectedWords() async throws {
        // 1. Mid-sentence verb lowercased
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var document = "We should"
            strategies.getElementValue = { _ in document }
            strategies.getSelection = { _ in NSRange(location: 9, length: 0) }
            strategies.axSetSelectedText = { _, inserted in
                document += inserted
                return .success
            }

            try await PasteService(strategies: strategies).paste("Ship it.", preferPid: 42, pidPostingEnabled: false)
            XCTAssertEqual(document, "We should ship it.")
        }

        // 2. Protected Custom Dictionary term stays capitalized
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var document = "Use "
            strategies.getElementValue = { _ in document }
            strategies.getSelection = { _ in NSRange(location: 4, length: 0) }
            strategies.axSetSelectedText = { _, inserted in
                document += inserted
                return .success
            }

            try await PasteService(strategies: strategies).paste(
                "Mint today.",
                preferPid: 42,
                pidPostingEnabled: false,
                protectedLeadingWords: ["mint"]
            )
            XCTAssertEqual(document, "Use Mint today.")
        }
    }

    func testSmartSpacingSkipsNonEmptySelection() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var document = "We should replace"
        var insertedText: String?
        strategies.getElementValue = { _ in document }
        strategies.getSelection = { _ in NSRange(location: 10, length: 7) }
        strategies.axSetSelectedText = { _, inserted in
            insertedText = inserted
            document = "We should " + inserted
            return .success
        }

        try await PasteService(strategies: strategies).paste("Ship it.", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(insertedText, "Ship it.")
        XCTAssertEqual(document, "We should Ship it.")
    }

    func testSmartSpacingCarriesAdjustedTextToUnicodeAndCmdVOnAXRefusal() async throws {
        // 1. AX refusal -> Unicode fallback receives adjusted text without re-reading AX
        do {
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
            var valueReads = 0
            var selectionReads = 0
            var postedUnicode: String?
            strategies.getElementValue = { _ in
                valueReads += 1
                return "We should"
            }
            strategies.getSelection = { _ in
                selectionReads += 1
                return NSRange(location: 9, length: 0)
            }
            strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
            strategies.postUnicodeText = { text in
                postedUnicode = text
                return true
            }
            strategies.postCmdV = { _ in XCTFail("Unexpected Cmd+V"); return false }

            try await PasteService(strategies: strategies).paste("Ship it.", preferPid: 42, pidPostingEnabled: false)
            XCTAssertEqual(postedUnicode, " ship it.")
            XCTAssertEqual(valueReads, 1)
            XCTAssertEqual(selectionReads, 1)
        }

        // 2. AX refusal + Unicode decline -> Cmd+V receives adjusted text without re-reading AX
        do {
            let board = isolatedPasteboard()
            board.clearContents()
            board.setString("orig", forType: .string)
            let element = AXUIElementCreateSystemWide()
            var strategies = axStrategies(element: element, pasteboard: board)
            var valueReads = 0
            var selectionReads = 0
            var clipboardPayload: String?
            strategies.getElementValue = { _ in
                valueReads += 1
                return "We should"
            }
            strategies.getSelection = { _ in
                selectionReads += 1
                return NSRange(location: 9, length: 0)
            }
            strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
            strategies.postUnicodeText = { _ in false }
            strategies.postCmdV = { _ in
                clipboardPayload = board.string(forType: .string)
                return true
            }

            try await PasteService(strategies: strategies).paste("Ship it.", preferPid: 42, pidPostingEnabled: false)
            XCTAssertEqual(clipboardPayload, " ship it.")
            XCTAssertEqual(valueReads, 1)
            XCTAssertEqual(selectionReads, 1)
        }
    }

    func testSmartSpacingLateAXFallbackDoesNotDoubleSpace() async throws {
        let fallbackElement = AXUIElementCreateApplication(42)
        var strategies = axStrategies(element: fallbackElement, pasteboard: isolatedPasteboard())
        var document = "We should"
        var setPayloads: [String] = []
        var recheckCalls = 0

        // Initial focus unresolved (partial-AX app), then resolved during late axFallback.
        strategies.resolveFocusedElement = { _ in
            .failure(AccessibilityFocusResolutionError(reason: "not yet resolved"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            recheckCalls += 1
            // Return element only on the post-clipboard recheck (after Unicode declined).
            if recheckCalls >= 2 {
                return .success(AccessibilityFocusedElementResolution(element: fallbackElement, appName: "Editor", strategy: "test"))
            }
            return .failure(AccessibilityFocusResolutionError(reason: "not yet resolved"))
        }
        strategies.getElementValue = { _ in document }
        strategies.getSelection = { _ in NSRange(location: document.utf16.count, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            setPayloads.append(inserted)
            document += inserted
            return .success
        }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in false }

        try await PasteService(strategies: strategies).paste("Ship it.", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(setPayloads, [" ship it."])
        XCTAssertEqual(document, "We should ship it.")
    }

    func testSmartSpacingCapturedElementPasteAppliesSpacingAndVerifies() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var document = "We should"
        strategies.getElementValue = { _ in document }
        strategies.getSelection = { _ in NSRange(location: 9, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            document += inserted
            return .success
        }

        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        try await PasteService(strategies: strategies).paste(into: element, text: "Ship it.", destination: destination)
        XCTAssertEqual(document, "We should ship it.")
    }

    func testSmartSpacingSecureFieldRejectsBeforeReadingValue() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        strategies.getElementSubrole = { _ in kAXSecureTextFieldSubrole }
        strategies.getElementValue = { _ in
            XCTFail("Secure field value must never be read")
            return "secret"
        }
        strategies.getSelection = { _ in
            XCTFail("Secure field selection must never be read")
            return NSRange(location: 6, length: 0)
        }

        do {
            try await PasteService(strategies: strategies).paste("world", preferPid: 42, pidPostingEnabled: false)
            XCTFail("Secure field must throw")
        } catch PasteServiceError.secureField {}
    }

    func testSmartSpacingHeldTranscriptRetryDoesNotDoubleSpace() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var document = "We should"
        var attempt = 0
        var setPayloads: [String] = []
        strategies.getElementValue = { _ in document }
        strategies.getSelection = { _ in NSRange(location: 9, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            attempt += 1
            setPayloads.append(inserted)
            if attempt == 1 {
                return .attributeUnsupported
            }
            document += inserted
            return .success
        }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in false }

        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        let held = PasteService.HeldTranscript(
            session: UUID(),
            text: "Ship it.",
            destination: destination,
            protectedLeadingWords: []
        )
        let service = PasteService(strategies: strategies)
        do {
            try await held.deliver(using: service, bringToFront: { _ in true })
            XCTFail("First attempt must fail")
        } catch PasteServiceError.pasteExecutionFailed {}

        try await held.deliver(using: service, bringToFront: { _ in true })
        XCTAssertEqual(setPayloads, [" ship it.", " ship it."])
        XCTAssertEqual(document, "We should ship it.")
    }

    func testWebContentElementSkipsTier1AXWriteAppliesSmartSpacingAndUsesUnicode() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var axSetCalls = 0
        var postedUnicode: String?
        strategies.contentKind = { _ in .web }
        strategies.getElementValue = { _ in XCTFail("Web spacing must not read the document"); return "We should" }
        var backend = AccessibilityWorker.Backend()
        backend.stringForRange = { _, _ in "We should" }
        strategies.accessibilityWorker = AccessibilityWorker(backend: backend)
        strategies.getSelection = { _ in NSRange(location: 9, length: 0) }
        strategies.axSetSelectedText = { _, _ in
            axSetCalls += 1
            XCTFail("Web/Electron elements must skip Tier-1 AX write")
            return .success
        }
        strategies.postUnicodeText = { text in
            postedUnicode = text
            return true
        }
        strategies.postCmdV = { _ in
            XCTFail("Unexpected Cmd+V")
            return false
        }

        try await PasteService(strategies: strategies).paste("Ship it.", preferPid: 42, pidPostingEnabled: false)
        XCTAssertEqual(axSetCalls, 0)
        XCTAssertEqual(postedUnicode, " ship it.")
    }

    func testWebContentCapturedElementDeclinesAXSoCallerFallsBack() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var axSetCalls = 0
        strategies.contentKind = { _ in .web }
        strategies.axSetSelectedText = { _, _ in
            axSetCalls += 1
            XCTFail("Web/Electron captured element must skip Tier-1 AX write")
            return .success
        }

        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        do {
            try await PasteService(strategies: strategies).paste(into: element, text: "hello", destination: destination)
            XCTFail("Expected pasteExecutionFailed so caller falls back")
        } catch PasteServiceError.pasteExecutionFailed {}
        XCTAssertEqual(axSetCalls, 0)
    }

    func testDeliveryUnconfirmedHeldTranscriptRetrySkipsTier1AXAndUsesUnicode() async throws {
        let element = AXUIElementCreateSystemWide()
        var strategies = axStrategies(element: element, pasteboard: isolatedPasteboard())
        var axSetCalls = 0
        var unicodeCalls = 0
        var postedUnicode: String?
        strategies.axSetSelectedText = { _, _ in
            axSetCalls += 1
            XCTFail("deliveryUnconfirmed retry must skip Tier-1 AX write")
            return .success
        }
        strategies.postUnicodeText = { text in
            unicodeCalls += 1
            postedUnicode = text
            return true
        }
        strategies.postCmdV = { _ in
            XCTFail("Unexpected Cmd+V")
            return false
        }

        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        let held = PasteService.HeldTranscript(
            session: UUID(),
            text: "hello",
            destination: destination,
            holdReason: .deliveryUnconfirmed
        )
        try await held.deliver(using: PasteService(strategies: strategies), bringToFront: { _ in true })
        XCTAssertEqual(axSetCalls, 0)
        XCTAssertEqual(unicodeCalls, 1)
        XCTAssertEqual(postedUnicode, "hello")
    }

    func testIsWebContentElementDetectionRules() {
        XCTAssertEqual(
            AccessibilityWorker.classify(
                attributeNames: ["AXRole", "AXDOMClassList"],
                roleAtDepth: { _ in XCTFail("Should return early on DOM attribute"); return nil }
            ), .web
        )
        XCTAssertEqual(
            AccessibilityWorker.classify(
                attributeNames: ["AXDOMIdentifier"],
                roleAtDepth: { _ in XCTFail("Should return early on DOM attribute"); return nil }
            ), .web
        )
        XCTAssertEqual(
            AccessibilityWorker.classify(
                attributeNames: ["ChromeAXNodeId"],
                roleAtDepth: { _ in XCTFail("Should return early on DOM attribute"); return nil }
            ), .web
        )
        XCTAssertEqual(
            AccessibilityWorker.classify(
                attributeNames: nil,
                roleAtDepth: { depth in
                    switch depth {
                    case 0: return "AXTextArea"
                    case 1: return "AXGroup"
                    case 2: return "AXWebArea"
                    default: return nil
                    }
                }
            ), .web
        )
        XCTAssertEqual(
            AccessibilityWorker.classify(
                attributeNames: nil,
                roleAtDepth: { depth in
                    switch depth {
                    case 0: return "AXTextArea"
                    case 1: return "AXScrollArea"
                    case 2: return kAXWindowRole
                    case 3: return "AXWebArea"
                    default: return nil
                    }
                }
            ), .native
        )
        XCTAssertEqual(
            AccessibilityWorker.classify(
                attributeNames: nil,
                roleAtDepth: { _ in "AXGroup" },
                maxAncestorDepth: 3
            ), .uncertain
        )
    }
}
