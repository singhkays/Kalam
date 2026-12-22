import Testing
@testable import KalamTextEngine

@Test func languageGateAllowsEnglishOnAllModels() {
    #expect(HexLanguageGate.isEligible("Um, I think we should ship this tomorrow.", isEnglishOnlyModel: false))
    #expect(HexLanguageGate.isEligible("Um, hello.", isEnglishOnlyModel: false))
    #expect(HexLanguageGate.isEligible("Um, please open kalam app today.", isEnglishOnlyModel: false))
    #expect(HexLanguageGate.isEligible("Wait, Tuesday.", isEnglishOnlyModel: false))
    #expect(HexLanguageGate.isEligible("Let's review the pull request today.", isEnglishOnlyModel: true))
}

@Test func languageGateBlocksGermanSpanishFrenchOnMultilingualModels() {
    #expect(!HexLanguageGate.isEligible("Hallo, wir sollten das Meeting morgen um drei Uhr nachmittags planen.", isEnglishOnlyModel: false))
    #expect(!HexLanguageGate.isEligible("um 3", isEnglishOnlyModel: false))
    #expect(!HexLanguageGate.isEligible("um gato", isEnglishOnlyModel: false))
    #expect(!HexLanguageGate.isEligible("Hola, buenos días. Quiero enviar este correo electrónico mañana.", isEnglishOnlyModel: false))
    #expect(!HexLanguageGate.isEligible("Bonjour, je voudrais envoyer ce message demain matin à neuf heures.", isEnglishOnlyModel: false))
}

@Test func languageGateBlocksNonLatinScriptsEvenOnEnglishOnlyModel() {
    #expect(!HexLanguageGate.isEligible("你好，请帮我明天上午十点安排一个会议。", isEnglishOnlyModel: true))
    #expect(!HexLanguageGate.isEligible("こんにちは、明日の午前十時に会議を設定してください。", isEnglishOnlyModel: true))
    #expect(!HexLanguageGate.isEligible("مرحبا، يرجى إرسال التقرير غدا صباحا.", isEnglishOnlyModel: false))
    #expect(!HexLanguageGate.isEligible("Привет, давай встретимся завтра утром.", isEnglishOnlyModel: false))
}

@Test func languageGateBlocksEmptyAndNumbersOnly() {
    #expect(!HexLanguageGate.isEligible("", isEnglishOnlyModel: true))
    #expect(!HexLanguageGate.isEligible("   \n  ", isEnglishOnlyModel: true))
    #expect(!HexLanguageGate.isEligible("12345 67890", isEnglishOnlyModel: true))
}
