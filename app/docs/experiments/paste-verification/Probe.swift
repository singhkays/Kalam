import AppKit
import ApplicationServices
import Foundation

@main
@MainActor
struct PasteVerificationProbe {
    static func main() async throws {
        let mode = CommandLine.arguments[1]
        let iterations = Int(CommandLine.arguments[2])!
        let clock = ContinuousClock()
        let element = AXUIElementCreateSystemWide()
        let editor = mode == "appkit" ? NSTextView(frame: .zero) : nil
        editor?.isRichText = false
        let insertion = " Dictation 🚀. "
        let report = "bytes,fixture,mode,samples,median_us,p95_us,median_value_us,median_selection_us,median_set_us,median_other_us,reads"
        print(report)

        for bytes in [10_000, 100_000, 1_000_000, 5_000_000] {
            for (fixture, line) in [("ascii", "Alpha beta gamma.\n"), ("unicode", "Alpha café 🚀.\n")] {
                func documentPart(_ count: Int) -> String {
                    String(repeating: line, count: count / line.utf8.count)
                        + String(repeating: "x", count: count % line.utf8.count)
                }
                let prefix = documentPart((bytes - 3) / 2)
                let suffix = documentPart(bytes - 3 - prefix.utf8.count)
                let before = prefix + "old" + suffix
                let after = prefix + insertion + suffix
                let beforeBytes = Array(before.utf8)
                let afterBytes = Array(after.utf8)
                let selection = NSRange(location: prefix.utf16.count, length: 3)
                var wrote = false
                var reads = 0
                var valueTime = Duration.zero
                var selectionTime = Duration.zero
                var setTime = Duration.zero
                var strategies = PasteService.PasteStrategies()
                strategies.isProcessTrusted = { true }
                strategies.isSecureEventInputEnabled = { false }
                strategies.secureInputOwnerPID = { nil }
                strategies.axGetPid = { _ in 42 }
                strategies.bundleIDForPID = { _ in nil }
                strategies.getElementRole = { _ in "AXTextArea" }
                strategies.getElementSubrole = { _ in nil }
                strategies.getSelection = { _ in
                    let start = clock.now
                    defer { selectionTime += start.duration(to: clock.now) }
                    return editor?.accessibilitySelectedTextRange() ?? selection
                }
                strategies.getElementValue = { _ in
                    let start = clock.now
                    defer { valueTime += start.duration(to: clock.now) }
                    reads += 1
                    if let editor { return editor.accessibilityValue() }
                    if mode == "copy" { return String(decoding: wrote ? afterBytes : beforeBytes, as: UTF8.self) }
                    return wrote ? after : before
                }
                strategies.axSetSelectedText = { _, text in
                    let start = clock.now
                    defer { setTime += start.duration(to: clock.now) }
                    precondition(!wrote && text == insertion, "Unexpected AX write")
                    editor?.setAccessibilitySelectedText(text)
                    wrote = true
                    return .success
                }
                strategies.sleepMilliseconds = { _ in preconditionFailure("Immediate verification expected") }
                let service = PasteService(strategies: strategies)
                let destination = PasteService.Destination(pid: 42, name: "Probe", isAlive: { true })
                var elapsed: [Double] = []
                var value: [Double] = []
                var selections: [Double] = []
                var set: [Double] = []
                var other: [Double] = []
                let warmup = editor == nil ? 8 : 2
                for sample in 0..<(iterations + warmup) {
                    editor?.string = before
                    editor?.setSelectedRange(selection)
                    wrote = false
                    reads = 0
                    valueTime = .zero
                    selectionTime = .zero
                    setTime = .zero
                    let start = clock.now
                    try await service.paste(into: element, text: insertion, destination: destination)
                    let elapsedTime = start.duration(to: clock.now)
                    precondition(wrote && reads == 2, "Expected one write and two full reads")
                    if let editor { precondition(editor.string == after, "Unexpected editor contents") }
                    if sample >= warmup {
                        elapsed.append(microseconds(elapsedTime))
                        value.append(microseconds(valueTime))
                        selections.append(microseconds(selectionTime))
                        set.append(microseconds(setTime))
                        other.append(microseconds(elapsedTime - valueTime - selectionTime - setTime))
                    }
                }
                let values = [percentile(elapsed, 0.5), percentile(elapsed, 0.95), percentile(value, 0.5),
                              percentile(selections, 0.5), percentile(set, 0.5), percentile(other, 0.5)]
                let times = values.map { String(format: "%.2f", $0) }.joined(separator: ",")
                print("\(bytes),\(fixture),\(mode),\(iterations),\(times),2")
            }
        }
    }

    static func percentile(_ samples: [Double], _ fraction: Double) -> Double {
        samples.sorted()[Int(ceil(Double(samples.count) * fraction)) - 1]
    }

    static func microseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1e6 + Double(attoseconds) / 1e12
    }
}
