// Whether a process is recording from an audio input: micuse PID prints "off" (exit 0) or "ON" (exit 1).
// With no PID it lists every process that is.
import CoreAudio
import Foundation
func get<T: BitwiseCopyable>(_ o: AudioObjectID, _ sel: AudioObjectPropertySelector, _ v: inout T) -> Bool {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(o, &a, 0, nil, &size, &v) == noErr
}
let system = AudioObjectID(kAudioObjectSystemObject)
var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var size = UInt32(0)
guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { print("cannot read audio processes"); exit(2) }
var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &list) == noErr else { print("cannot read audio processes"); exit(2) }
var recording: [pid_t] = []
for p in list {
    var pid = pid_t(0), on = UInt32(0)
    if get(p, kAudioProcessPropertyPID, &pid), get(p, kAudioProcessPropertyIsRunningInput, &on), on != 0 { recording.append(pid) }
}
guard let pid = CommandLine.arguments.dropFirst().first.flatMap({ pid_t($0) }) else { print("\(list.count) audio processes, recording: \(recording)"); exit(0) }
print(recording.contains(pid) ? "ON" : "off")
exit(recording.contains(pid) ? 1 : 0)
