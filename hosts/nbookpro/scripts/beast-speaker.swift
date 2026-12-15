// Adds a "beast" Multi-Output device wrapping BlackHole 2ch, so Meet lists "beast" as a speaker.
// Idempotent; the device is public, so coreaudiod keeps it after this exits.
import CoreAudio

func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ value: inout T) -> OSStatus {
  var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  var size = UInt32(MemoryLayout<T>.size)
  return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value)
}

func uids() -> [String] {
  var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  var size: UInt32 = 0
  AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
  var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
  AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
  return ids.compactMap { id in
    var uid: Unmanaged<CFString>?
    return prop(id, kAudioDevicePropertyDeviceUID, &uid) == noErr ? uid?.takeRetainedValue() as String? : nil
  }
}

let uid = "nic-os.meet-headset.beast", blackhole = "BlackHole2ch_UID"
let present = uids()
if present.contains(uid) { exit(0) }
guard present.contains(blackhole) else { print("BlackHole 2ch not loaded (sudo killall coreaudiod?)"); exit(1) }
let desc: [String: Any] = [
  kAudioAggregateDeviceNameKey: "beast",
  kAudioAggregateDeviceUIDKey: uid,
  kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: blackhole]],
  kAudioAggregateDeviceMainSubDeviceKey: blackhole,
  kAudioAggregateDeviceIsStackedKey: 1,
  kAudioAggregateDeviceIsPrivateKey: 0,
]
var id = AudioDeviceID(0)
let status = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id)
print(status == noErr ? "created beast (\(id))" : "failed: \(status)")
exit(status == noErr ? 0 : 1)
