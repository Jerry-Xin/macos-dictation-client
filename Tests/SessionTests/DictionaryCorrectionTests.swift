import DictationContracts
import XCTest

final class DictionaryCorrectionTests: XCTestCase {
    func testReturnsAnEntireReplacementWord() {
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "Cloud", edited: "Claude"), "Claude")
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "Use ‘Cloud’.", edited: "Use ‘Claude’."), "Claude")
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "Use claude.", edited: "Use Claude."), "Claude")
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "你知道 Octo 系统吗？", edited: "你知道 OCTO 系统吗？"), "OCTO")
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "你知道Octo系统吗？", edited: "你知道OCTO系统吗？"), "OCTO")
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "Cloud Cloud", edited: "Cloud Claude"), "Claude")
    }

    func testRecognizesUnicodeWordsAndMixedScripts() {
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "Naive café", edited: "Naïve café"), "Naïve")
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "我推荐谷歌。", edited: "我推荐微软。"), "微软")
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "请打开Cloud。", edited: "请打开Claude。"), "Claude")
    }

    func testKeepsTheWholeChineseNameWhenSegmentationChanges() {
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "周梦琳", edited: "周梦林"), "周梦林")
        XCTAssertEqual(
            DictionaryCorrection.learnedTerm(
                original: "我同事的名字叫周梦琳。",
                edited: "我同事的名字叫周梦林。"
            ), "周梦林"
        )
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "姓名： 王晓琳。", edited: "姓名： 王晓林。"), "王晓林")
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "朋友的名字叫周梦琳。", edited: "同事的名字叫周梦林。"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "名字叫周梦琳。", edited: "名字叫周梦林！"))
    }

    func testLearnsAWholeNameWhenSeveralCharactersChange() {
        XCTAssertEqual(
            DictionaryCorrection.learnedTerm(
                original: "我还有一个好朋友叫周兮林，你知道吗？",
                edited: "我还有一个好朋友叫邵熙琳，你知道吗？"
            ), "邵熙琳"
        )
        XCTAssertEqual(
            DictionaryCorrection.learnedTerm(original: "她叫周琳。", edited: "她叫邵熙琳。"),
            "邵熙琳"
        )
        XCTAssertNil(DictionaryCorrection.learnedTerm(
            original: "我有一个朋友叫周兮林，你知道吗？",
            edited: "我有两个朋友叫邵熙琳，你知道吗？"
        ))
    }

    func testWordBoldDoesNotChangeWhichNameOrTermIsLearned() {
        XCTAssertEqual(
            DictionaryCorrection.learnedTerm(
                original: "我还有一个好朋友，他的名字叫周兮林。",
                edited: "我还有一个好朋友，他的名字叫**邵熙琳**。"
            ), "邵熙琳"
        )
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Use **Claude**."), "Claude")
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Claude.", edited: "Use **Claude**."))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Use **Claude**!"))
    }

    func testRejectsOtherChangesInTheSameEdit() {
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Try Claude."))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Use Claude!"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Use  Claude."))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Use Claude.\n"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Use Claude Code."))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Use."))
    }

    func testRejectsPunctuationDigitsAndPartialIdentifiers() {
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud!", edited: "Use Cloud?"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Version 2", edited: "Version 3"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Cloud.", edited: "Use Claude3."))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use cloud3.", edited: "Use claude3."))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use Ｃｌｏｕｄ３.", edited: "Use Ｃｌａｕｄｅ３."))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use cloud-cli.", edited: "Use claude-cli."))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Visit cloud.dev", edited: "Visit claude.dev"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Use #cloud.", edited: "Use #claude."))
    }

    func testRejectsEmptyUnchangedAndCanonicallyEquivalentEdits() {
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "", edited: "Claude"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Cloud", edited: ""))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "Cloud", edited: "Cloud"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "café", edited: "cafe\u{301}"))
    }
}

extension DictionaryCorrectionTests {
    func testRoleSubjectRecoversWholeNameThroughFillerAndDifferentTokenCounts() {
        let predicate = "是本次演示的对接负责人。"
        for original in ["看，周兮林", "邵西琳", "嗯，赵临"] {
            let result = DictionaryCorrection.evaluate(original: original + predicate, edited: "邵熙琳" + predicate)
            XCTAssertEqual(result.term, "邵熙琳")
            XCTAssertEqual(result.decision, .name)
        }
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: "林晓琳是项目联系人，", edited: "林晓霖是项目联系人，"), "林晓霖")
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "看，周兮林是项目联系人。", edited: "邵熙琳是项目负责人。"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "看，周兮林是项目联系人。", edited: "邵熙琳是项目联系人！"))
        XCTAssertNil(DictionaryCorrection.learnedTerm(original: "看，周兮林是项目联系人。", edited: "我们是项目联系人。"))
    }
}
