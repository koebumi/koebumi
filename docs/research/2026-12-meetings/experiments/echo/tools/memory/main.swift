import Foundation
// 書き起こしと同じように、半秒ずつ読んで渡し、結果は捨てる
let a = CommandLine.arguments, m = FileHandle(forReadingAtPath: a[1])!, s = FileHandle(forReadingAtPath: a[2])!, r = MeetingEchoReducer()
func read(_ f: FileHandle) -> [Float] { (try! f.read(upToCount: 16000) ?? Data()).withUnsafeBytes { $0.bindMemory(to: Int16.self).map { Float($0) / 32768 } } }
try! m.seek(toOffset: 44); try! s.seek(toOffset: 44)
var n = 0
while autoreleasepool(invoking: { let x = read(m); if x.isEmpty { return false }; n += r.process(microphone: x, system: read(s)).count; return true }) {}
n += r.finish().count
print(n)
