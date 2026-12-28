import CoreAudio
import Foundation
// 音を扱っているアプリの一覧を、録音も許可もなしで読めるかを確かめる（読むだけ）
func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { .init(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
func read<T>(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ v: T) -> T? { var a = addr(s), v = v, n = UInt32(MemoryLayout<T>.size); return AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr ? v : nil }
func bundle(_ o: AudioObjectID) -> String { var a = addr(kAudioProcessPropertyBundleID), n = UInt32(MemoryLayout<CFString?>.size); var s: CFString? = nil
    let r = withUnsafeMutablePointer(to: &s) { AudioObjectGetPropertyData(o, &a, 0, nil, &n, $0) }; return r == noErr ? (s as String? ?? "") : "error \(r)" }
var a = addr(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
let start = ContinuousClock.now
AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids)
var inputs = 0, helpers = 0
for id in ids { let b = bundle(id); if read(id, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1 { inputs += 1; print("input:", b) }; if b.lowercased().contains("helper") { helpers += 1 } }
print("objects", ids.count, "input", inputs, "helper", helpers, "took", ContinuousClock.now - start)
