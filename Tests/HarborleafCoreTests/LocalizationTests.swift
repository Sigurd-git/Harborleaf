import XCTest
@testable import HarborleafCore

final class LocalizationTests: XCTestCase {
    func testMessageLanguageAndInterpolation() {
        let chinese = HarborleafLocalizer(language: .simplifiedChinese)
        let english = HarborleafLocalizer(language: .english)
        let name = "Lab %1$@ 文件"
        let message: HarborleafText = "上传到“\(name)”？"

        XCTAssertEqual(chinese(message), "上传到“\(name)”？")
        XCTAssertEqual(english(message), "Upload to “\(name)”?")
        XCTAssertEqual(english("已释放 \(3) 个文件的本机副本，约 \("10 MB")。"),
                       "Freed about 10 MB by removing local copies of 3 files.")
        XCTAssertEqual(english("语言"), "Language")
    }

    func testFallbackPreservesLiteralPercentAndArguments() {
        let english = HarborleafLocalizer(language: .english)
        XCTAssertEqual(english("Untranslated: \("50%") / 100%"), "Untranslated: 50% / 100%")
    }
}
