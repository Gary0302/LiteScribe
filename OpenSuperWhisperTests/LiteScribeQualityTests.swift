import XCTest
@testable import OpenSuperWhisper

/// End-to-end quality check of LiteScribe's transcription defaults on a
/// 6-minute mixed Mandarin/English recording (synthetic lecture: English
/// intro, code-switched Chinese, English-only part, silence gaps).
///
/// Needs the full Turbo model and the test audio; skipped when absent:
///   /tmp/ls-whisper-test/models/ggml-large-v3-turbo.bin
///   /tmp/ls-whisper-test/wav/L_long.wav
final class LiteScribeQualityTests: XCTestCase {
    private let modelPath = "/tmp/ls-whisper-test/models/ggml-large-v3-turbo.bin"
    private let audioPath = "/tmp/ls-whisper-test/wav/L_long.wav"

    private let probes: [(name: String, pattern: String, count: Int)] = [
        ("midterm exam", "midterm exam", 2),
        ("開始今天的內容", "開始今天的內容|开始今天的内容", 2),
        ("大家好", "大家好", 2),
        ("Adam", "adam", 2),
        ("曲線", "曲線|曲线", 2),
        ("實務上", "實務上|實物上|实务上|实物上", 2),
        ("attention is all you need", "attention is all you need", 1),
        ("minute break", "minute break", 1),
        ("投影片", "投影片|頭影片|头影片", 1),
        ("重點", "重點|重点", 1),
        ("convolutional neural network", "convolutional neural network", 1),
        ("small translations", "small translations", 1),
        ("office hours", "office hours", 1),
        ("course forum", "course forum", 1),
        ("神經元", "神經元|神经元", 2),
        ("下禮拜見", "下禮拜見|下礼拜见", 1),
    ]

    func testDefaultsKeepEnglishAndChineseInALongMixedRecording() async throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: modelPath)
                          && FileManager.default.fileExists(atPath: audioPath),
                          "full Turbo model / long test audio not present")
        let engine = WhisperEngine(modelPath: modelPath)
        try await engine.initialize()

        var settings = Settings()
        settings.selectedLanguage = "zh"
        settings.initialPrompt = TranscriptionDefaults.chineseEnglishPrompt
        settings.showTimestamps = false
        settings.useBeamSearch = false
        settings.chineseScript = .traditional

        let started = Date()
        let raw = try await engine.transcribeAudio(url: URL(fileURLWithPath: audioPath), settings: settings)
        let text = settings.chineseScript.convert(raw)
        let elapsed = Date().timeIntervalSince(started)
        print("[LiteScribe quality] \(text.count) chars in \(String(format: "%.1f", elapsed)) s\n\(text)")

        let lower = text.lowercased()
        var missing: [String] = []
        for probe in probes {
            let regex = try NSRegularExpression(pattern: probe.pattern)
            let found = regex.numberOfMatches(in: lower, range: NSRange(lower.startIndex..., in: lower))
            if found < probe.count { missing.append("\(probe.name) \(found)/\(probe.count)") }
        }
        XCTAssertLessThanOrEqual(missing.count, 1, "missing: \(missing)")

        for marker in ["點贊", "点赞", "訂閱", "字幕", "感謝觀看", "感谢观看", "YoYo"] {
            XCTAssertFalse(text.contains(marker), "hallucination: \(marker)")
        }
        XCTAssertFalse(text.contains("\u{FFFD}"), "broken UTF-8 in output")
        let simplified = Set("们这个说来时会对为发里后没问题间实现进经过还开关习数据练训测试网络变随机让觉应该员动种调简单并画线请业礼观谢")
        let simplifiedHits = text.filter { simplified.contains($0) }
        XCTAssertTrue(simplifiedHits.isEmpty, "simplified characters left: \(String(simplifiedHits.prefix(40)))")
    }
}
