import XCTest
@testable import BlurtCore

final class DictationRepeatsTests: XCTestCase {
    private typealias Take = (heard: String, typed: String)
    private let one: Take = ("在利尼尔上建一个任务", "在 Linear 上建一个任务。")

    func testANamePutRightInThreeDictationsIsDue() {
        let earlier: [Take] = [("打开利尼尔看一下", "打开 Linear 看一下。"), ("今天天气不错", "今天天气不错。"), ("把立尼尔的链接发我", "把 Linear 的链接发我。")]
        XCTAssertTrue(DictationRepeats.due(one, earlier: Array(earlier.prefix(2))).isEmpty)           // two so far
        let due = DictationRepeats.due(one, earlier: earlier)
        XCTAssertEqual(due.map(\.fixed), ["Linear"])
        XCTAssertEqual(due.first?.heard, ["利尼尔"])                                                   // heard twice; 立尼尔 once
        // nothing put right in the newest one: nothing is learned from the others
        XCTAssertTrue(DictationRepeats.due(("打开 Linear", "打开 Linear。"), earlier: earlier + [one]).isEmpty)
    }

    func testANameOnlyWrittenAnotherWay() {
        // heard right every time and written another way: polish does that by itself
        let app: [Take] = [("这个 A P P 不错", "这个 App 不错。"), ("打开 A P P", "打开 App。"), ("那个 A P P呃 卡住了", "那个 App 卡住了。")]
        XCTAssertTrue(DictationRepeats.due(app[0], earlier: app).isEmpty)
        // an ordinary word it begins with is no mishearing of it: every "Agent" would be hinted as AGENTS
        let agents: [Take] = [("看一下 Agent 文件", "看一下 AGENTS 文件。"), ("改 Agent 文件", "改 AGENTS 文件。"), ("读 Agent 文件", "读 AGENTS 文件。")]
        XCTAssertTrue(DictationRepeats.due(agents[0], earlier: agents, isCommonWord: { $0 == "Agent" }).isEmpty)
        // misheard once and written another way twice: the recogniser needs the word
        let due = DictationRepeats.due(one, earlier: [("用 linear 的分支名", "用 Linear 的分支名。"), ("参考 linear 的设计", "参考 Linear 的设计。")])
        XCTAssertEqual(due.map(\.fixed), ["Linear"])
        XCTAssertEqual(due.first?.heard, ["利尼尔"])
    }

    func testAnOrdinaryHomophoneIsNoName() {
        XCTAssertTrue(DictationRepeats.names(heard: "这个可以签过去", typed: "这个可以迁过去。").isEmpty)
    }

    func testAWordBesideItStaysOut() {
        let due = DictationRepeats.due(("用 Cloud 写", "用 Claude 写。"), earlier: [("打开呃 Cloud 看看", "打开 Claude 看看。"), ("问 呃 Cloud 吧", "问 Claude 吧。"),
                                                                                ("问 Cloud 吧", "问 Claude 吧。")])
        XCTAssertEqual(due.first?.heard, ["Cloud"])
    }
}
