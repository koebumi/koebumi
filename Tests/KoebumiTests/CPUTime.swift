import Foundation

/// このスレッドが計算に使った秒数の、3 回のうち最小。ほかのテストと同時に流したときの、順番待ちの時間が入らない
func cpuTime(_ body: () -> Void) -> Double {
    (0..<3).map { _ in
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        body()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
    }.min()!
}
