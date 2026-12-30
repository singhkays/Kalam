import Foundation
import NaturalLanguage
import Testing
@testable import KalamTextEngine

@Suite struct LanguageTaggerRangeTests {
    @Test func cleanupPreservesTextWhenTaggerCannotReturnAWordRange() {
        let text = "Hi\n\u{2028}\u{200D} next"
        let result = TextCleanupEngine.production().clean(text, configuration: .defaults)
        #expect(result.text.utf8.elementsEqual(text.utf8))
        #expect(result.stats.properNounEdits == 0)
    }

    @Test func exactTokenCheckingUsesUTF16AfterEmoji() {
        let prefix = "👩🏽‍💻 "
        let text = prefix + "hello"
        let tagger = NLTagger(tagSchemes: [.tokenType])
        tagger.string = text
        let word = NSRange(location: prefix.utf16.count, length: 5)
        let partial = NSRange(location: word.location, length: 4)
        #expect(tagger.wordTag(atUTF16Offset: word.location, scheme: .tokenType, matching: word) == .word)
        #expect(tagger.wordTag(atUTF16Offset: word.location, scheme: .tokenType, matching: partial) == nil)
    }
}
