import Foundation
import Testing
@testable import Koebumi

/// Apple の音声認識の、確定した結果と確定前の結果のつなぎ方
@Suite struct ProgressiveTranscriptTests {
    @Test func tentativeResultsReplaceEachOtherUntilFinal() {
        var t = ProgressiveTranscript(unspaced: true)
        t.receive("あした", start: 0, end: 1, isFinal: false)
        t.receive("明日の会議", start: 0, end: 2, isFinal: false)
        #expect(t.confirmed == "" && t.tentative == "明日の会議")
        t.receive("明日の会議は", start: 0, end: 2.2, isFinal: true)
        #expect(t.confirmed == "明日の会議は" && t.tentative == "")
        t.receive("3時から", start: 2.2, end: 3, isFinal: false)
        #expect(t.confirmed == "明日の会議は" && t.tentative == "3時から")
    }

    @Test func finalKeepsTheTentativePartAfterIt() {
        var t = ProgressiveTranscript(unspaced: true)
        t.receive("一つ目。", start: 0, end: 1, isFinal: false)
        t.receive("二つ", start: 1, end: 2, isFinal: false)
        #expect(t.tentative == "一つ目。二つ")
        t.receive("1つ目。", start: 0, end: 1, isFinal: true)
        #expect(t.confirmed == "1つ目。" && t.tentative == "二つ")
        // 確定しないまま残った古い結果は、後ろが確定したら出さない
        t.receive("三つ", start: 3, end: 4, isFinal: true)
        #expect(t.confirmed == "1つ目。三つ" && t.tentative == "")
    }

    @Test func englishIsJoinedWithSpaces() {
        var t = ProgressiveTranscript(unspaced: false)
        t.receive("Hello there.", start: 0, end: 1, isFinal: true)
        t.receive(" How are", start: 1, end: 2, isFinal: false)
        #expect(t.confirmed + t.tentative == "Hello there. How are")
    }

    @Test func tentativePartIsDimmedWithoutARainbow() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var live = LiveTranscript()
        live.receive(.progress(confirmed: "明日の会議は", tentative: "3時から"), at: t0)
        #expect(live.text == "明日の会議は3時から" && live.tentativeFrom == 6)
        #expect(LiveTextStyle.at(t0 + 0.1, live: live, reduceMotion: false)
            == LiveTextStyle(shown: "明日の会議は3時から", markedFrom: 6, effect: .tentative))
        #expect(LiveTextStyle.animationEnd(live: live, reduceMotion: false) == nil)
        // 確定した部分が「…」で省かれても、薄くする位置は出している字の中で数える
        live.receive(.progress(confirmed: String(repeating: "あ", count: 60), tentative: "おわり"), at: t0 + 1)
        let long = LiveTextStyle.at(t0 + 1, live: live, reduceMotion: false)
        #expect(String(Array(long.shown)[long.markedFrom!...]) == "おわり")
        // 話し終えたら、すべて確定した文として扱う
        live.receive(.final("明日の会議は3時から。"), at: t0 + 2)
        #expect(live.tentativeFrom == nil && live.finalAt == t0 + 2)
        // 録音中の表示の認識から遅れて届いたもので、最後の文を書き換えない
        live.receive(.progress(confirmed: "明日の", tentative: "会議"), at: t0 + 3)
        #expect(live.text == "明日の会議は3時から。")
    }
}
