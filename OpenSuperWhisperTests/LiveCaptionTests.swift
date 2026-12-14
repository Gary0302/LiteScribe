import XCTest
@testable import OpenSuperWhisper

/// The live preview (1.2.0): the streaming model's running transcript is cut
/// into finished sentences that never change, and written like a transcript.
/// Samples are the model's real output on the synthetic test lecture.
final class LiveCaptionTests: XCTestCase {
    // The running transcript, as the model grows it chunk by chunk.
    private let steps = [
        "好, 我们今天来看机器学习的基本概念。 首先什么是 Training Data",
        "好, 我们今天来看机器学习的基本概念。 首先什么是 Training Data Quan Test Data? 我们会把资料分成两个部分",
        "好, 我们今天来看机器学习的基本概念。 首先什么是 Training Data Quan Test Data? 我们会把资料分成两个部分, 一部分拿来训练 Model, 另一部分拿来评估。 如果 MOD",
    ]

    func testSentencesAreGivenOutOnceAndTheRestStaysOpen() {
        var segmenter = LiveSegmenter()
        var first = segmenter.update(steps[0])
        XCTAssertEqual(first.finished, ["好, 我们今天来看机器学习的基本概念。"])
        XCTAssertEqual(first.tail, "首先什么是 Training Data")

        first = segmenter.update(steps[1])
        XCTAssertEqual(first.finished, ["首先什么是 Training Data Quan Test Data?"])
        XCTAssertEqual(first.tail, "我们会把资料分成两个部分")

        let third = segmenter.update(steps[2])
        XCTAssertEqual(third.finished, ["我们会把资料分成两个部分, 一部分拿来训练 Model, 另一部分拿来评估。"])
        XCTAssertEqual(third.tail, "如果 MOD")

        // The same transcript again gives nothing new.
        XCTAssertEqual(segmenter.update(steps[2]).finished, [])
    }

    func testAPeriodEndsASentenceOnlyWhenWordsFollowIt() {
        var segmenter = LiveSegmenter()
        var result = segmenter.update("Overfitting means the model memorizes the noise.")
        XCTAssertEqual(result.finished, [])
        result = segmenter.update("Overfitting means the model memorizes the noise. Next one")
        XCTAssertEqual(result.finished, ["Overfitting means the model memorizes the noise."])
        XCTAssertEqual(result.tail, "Next one")
        // A decimal point is not an ending.
        var numbers = LiveSegmenter()
        XCTAssertEqual(numbers.update("pi is 3.14 and more").finished, [])
    }

    func testAPauseFinishesTheOpenSentence() {
        var segmenter = LiveSegmenter()
        let text = "这周的作业请大家用 Python 实作 gradient descent 下礼拜五之前上传到课程网站"
        XCTAssertEqual(segmenter.update(text).finished, [])
        XCTAssertEqual(segmenter.commitTail(text), text)
        XCTAssertNil(segmenter.commitTail(text))
        // Words after the pause start a new sentence.
        XCTAssertEqual(segmenter.update(text + " so far okay").tail, "so far okay")
    }

    func testARunOnSentenceIsCutAfterItsLastComma() {
        var segmenter = LiveSegmenter()
        segmenter.maxTail = 30
        let text = "每一步都沿着梯度的反方向更新, learning rate 决定步伐的大小, 太大会发散"
        let result = segmenter.update(text)
        XCTAssertEqual(result.finished, ["每一步都沿着梯度的反方向更新, learning rate 决定步伐的大小,"])
        XCTAssertEqual(result.tail, "太大会发散")
    }

    func testTextIsWrittenLikeATranscript() {
        XCTAssertEqual(LiveTextStyle.clean("好, 我们今天来看机器学习的基本概念。", script: .traditional, autocorrect: false),
                       "好，我們今天來看機器學習的基本概念。")
        XCTAssertEqual(LiveTextStyle.clean("首先什么是 Training Data Quan Test Data?", script: .traditional, autocorrect: false),
                       "首先什麼是 Training Data Quan Test Data?")
        XCTAssertEqual(LiveTextStyle.clean("如果 model 在 training set 上很差, 这就叫做 overfitting", script: .traditional, autocorrect: false),
                       "如果 model 在 training set 上很差，這就叫做 overfitting")
        // English keeps its own marks; decimals are left alone.
        XCTAssertEqual(LiveTextStyle.fullWidthPunctuation("Any questions so far? Okay, 3.14"), "Any questions so far? Okay, 3.14")
        XCTAssertEqual(LiveTextStyle.clean("我们的目标是找到最好的权重", script: .original, autocorrect: false),
                       "我们的目标是找到最好的权重")
    }

    func testTheAutoTargetTranslatesEachSentenceTheOtherWay() {
        XCTAssertEqual(LiveTranslationChoice.target(for: "如果 model 在 training set 上很差。", setting: "auto"), "en")
        XCTAssertEqual(LiveTranslationChoice.target(for: "Let's look at a quick example on the slide.", setting: "auto"), "zh-Hant")
        // A sentence already in the chosen language stays as it is.
        XCTAssertNil(LiveTranslationChoice.target(for: "Let's look at a quick example on the slide.", setting: "en"))
        XCTAssertEqual(LiveTranslationChoice.target(for: "解決的方法有很多。", setting: "ja"), "ja")
        XCTAssertNil(LiveTranslationChoice.target(for: "3.14", setting: "auto"))
    }
}
