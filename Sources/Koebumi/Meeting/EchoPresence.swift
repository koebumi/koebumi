import Foundation

/// スピーカーの音がマイクに回り込んでいるかの、今の見立て。確定の文の読み手（MeetingEchoReducer）が約 3 秒ごとに測ったものを、
/// 仮の文と質問の部品の読み手（LiveAudioReader）が使う。新しくは測らない。会議ごとに 1 つ作る。
///
/// イヤホンかもしれない出口だけで鳴っていて（AudioOutlet）、回り込みが「ない」とはっきり測れている間だけ isAbsent になる。
/// 分からないときは「ある」と同じ扱いで、マイクを無音にする
final class EchoPresence: @unchecked Sendable {
    /// 1 区切り（約 3 秒）分の結果
    struct Judgement {
        /// 調べた範囲（読み始めた位置からのサンプル数）
        var range: Range<Int>
        /// 引いた音の量（EchoCancelled）。相手が話すほど大きい
        var weight: Float
        /// ここまでの音から、回り込みがないとはっきり言えるか
        var isAbsent: Bool
    }

    /// 相手がこれだけ話した区切りを、これだけ聞くまでは決めない。
    /// 計算で作った、回り込みのある 32 条件を、7 秒ずつずらした 1,161 か所から読み始めると、数えずに決めれば 198 か所、
    /// 量を見ずに 4 区切りなら 6 か所で誤って開いた（相手の側に雑音だけが続き、まだ誰も話していないとき）。この組なら 0
    private static let enoughWeight: Float = 4000, enough = 4
    /// 見立てが、読んでいる位置よりこれだけ古ければ使わない（サンプル数）。確定の側は、いつもは 3〜7 秒、認識を待つ間はさらに遅れる
    private static let stale = 10 * AudioFileReader.sampleRate

    private struct State {
        var source = 0
        var mayBeEarphones = false
        /// 音の出口かマイクが最後に替わった位置。ここより前から始まる区切りは数えない
        var changed = 0
        var heard = 0
        var isAbsent = false
        var judged = 0
    }

    private let state = Locked(State())

    /// 確定の側が position（サンプル数）から読み始める。結果を渡す関数を返す。前の読み手の分は、遅れて届いても使わない
    func begin(from position: Int) -> (Judgement) -> Void {
        let source = state.withLock {
            $0 = State(source: $0.source + 1, mayBeEarphones: $0.mayBeEarphones, changed: $0.changed)
            return $0.source
        }
        return { [state] judgement in
            state.withLock {
                guard $0.source == source else { return }
                $0.isAbsent = judgement.isAbsent
                $0.judged = position + judgement.range.upperBound
                if judgement.weight > Self.enoughWeight, position + judgement.range.lowerBound >= $0.changed { $0.heard += 1 }
            }
        }
    }

    /// 音の出口かマイクが time 秒に替わった。mayBeEarphones は、出口が替わったときだけ渡す
    func devicesChanged(at time: TimeInterval, mayBeEarphones: Bool? = nil) {
        state.withLock {
            if let mayBeEarphones { $0.mayBeEarphones = mayBeEarphones }
            $0.changed = Int(time * MeetingTimeline.rate)
            $0.heard = 0
        }
    }

    /// position（サンプル数）のあたりで、回り込みがないと分かっているか
    func isAbsent(at position: Int) -> Bool {
        state.withLock { $0.mayBeEarphones && $0.heard >= Self.enough && $0.isAbsent && position - $0.judged <= Self.stale }
    }
}
