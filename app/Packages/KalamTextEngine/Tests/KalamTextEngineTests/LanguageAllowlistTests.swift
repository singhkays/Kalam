import Testing
import KalamTextEngine

@Test func languageAllowlistModel() {
    let languages = ["English", "Greek", "Russian", "Ukrainian", "Bulgarian"]
    let classes = ["é", "４٢!🧭", "Ω", "Ж", "界", "!"]
    for ultra in [false, true] {
        for mask in 0..<32 {
            let selected = Set(languages.indices.filter { mask & (1 << $0) != 0 }.map { languages[$0] })
            let policy = LanguageAllowlist(languages: ultra ? selected : [])
            let bypass = !ultra || mask == 0
            let allowed = [true, true, bypass || mask & 2 != 0, bypass || mask & 28 != 0, bypass, true]
            for first in classes.indices {
                for second in classes.indices {
                    let pair = [first, second]
                    let raw = pair.map { classes[$0] }.joined()
                    let kept = pair.filter { allowed[$0] }.map { classes[$0] }.joined()
                    let expected = raw != kept && kept == "!" ? "" : kept
                    let result = policy.filter(raw)
                    #expect(result == expected)
                    #expect(policy.filter(result) == result)
                }
            }
        }
    }
}

@Test func languageAllowlistBoundaries() {
    let english = LanguageAllowlist(languages: ["English"])
    #expect(english.filter("aЖ b") == "a b")
    #expect(english.filter("hello 世界!") == "hello!")
    #expect(english.filter("cafe\u{301} Ж\u{301} ١٢٣.") == "cafe\u{301} ١٢٣.")
    #expect(english.filter("中文かな한글العربيةहिन्दी") == "")
    let mixed = "  Café Ελληνικά Привіт 42! 👩🏽‍💻\n"
    #expect(LanguageAllowlist(languages: ["Greek", "Ukrainian"]).filter(mixed) == mixed)
}

@Test func languageAllowlistDropsOnlyOrphanedPunctuation() {
    let english = LanguageAllowlist(languages: ["English"])
    #expect(english.filter("«Ж?!»\n世界。") == "")
    #expect(english.filter("…?!") == "…?!")
    #expect(english.filter("Ж ٤٢!") == "٤٢!")
    #expect(english.filter("Ж 🧭!") == "🧭!")
    #expect(english.filter("Ж A!") == "A!")
    #expect(LanguageAllowlist(languages: ["Russian"]).filter("Ж!") == "Ж!")
}
