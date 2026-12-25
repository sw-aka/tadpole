import CoreAudio
import Foundation
import TadpoleCore

struct AudioDevice: Equatable, Identifiable {
    var id: AudioDeviceID
    var uid: String
    var name: String
    var isBuiltIn: Bool
    /// Made by an app, for example for calls. Most of the time it has no sound.
    var isVirtual = false

    static func inputs() -> [AudioDevice] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let ids: [AudioDeviceID] = array(system, kAudioHardwarePropertyDevices)
        return ids.compactMap { id in
            guard channels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let transport: UInt32 = value(id, kAudioDevicePropertyTransportType) ?? 0
            // macOS creates private aggregates of its own; they are not something to pick.
            if transport == kAudioDeviceTransportTypeAggregate, uid.hasPrefix("CADefaultDeviceAggregate") { return nil }
            return AudioDevice(id: id, uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid,
                               isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn,
                               isVirtual: transport == kAudioDeviceTransportTypeVirtual)
        }
    }

    /// The chosen microphone, or the best one that is there: built-in, then the system default, then any real one.
    static func resolve(_ choice: MicrophoneChoice, excluding dead: AudioDeviceID? = nil) -> (device: AudioDevice, isFallback: Bool)? {
        let all = inputs().filter { $0.id != dead && isAlive($0.id) }
        return pick(choice, from: all, standard: value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice))
    }

    static func pick(_ choice: MicrophoneChoice, from all: [AudioDevice], standard: AudioDeviceID?) -> (device: AudioDevice, isFallback: Bool)? {
        let wanted: AudioDevice?
        switch choice {
        case .builtIn: wanted = all.first(where: \.isBuiltIn)
        case .systemDefault: wanted = all.first { $0.id == standard }
        case .device(let uid): wanted = all.first { $0.uid == uid }
        }
        if let wanted { return (wanted, false) }
        guard let other = all.first(where: \.isBuiltIn) ?? all.first(where: { $0.id == standard }) ?? all.first(where: { !$0.isVirtual }) else { return nil }
        // A Mac without its own microphone quietly uses the default one.
        return (other, choice != .builtIn)
    }

    static func isAlive(_ id: AudioDeviceID) -> Bool { (value(id, kAudioDevicePropertyDeviceIsAlive) as UInt32?) == 1 }
    static func rate(_ id: AudioDeviceID) -> Double { value(id, kAudioDevicePropertyNominalSampleRate) ?? 0 }

    private static func channels(_ id: AudioDeviceID) -> Int {
        var address = property(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { memory.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, memory) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(memory.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func property(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = property(selector)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { buffer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer.baseAddress!) == noErr ? buffer[0] : nil
        }
    }

    private static func array<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [T] {
        var address = property(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        return Array(unsafeUninitializedCapacity: count) { buffer, used in
            let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer.baseAddress!)
            used = status == noErr ? min(count, Int(size) / MemoryLayout<T>.stride) : 0
        }
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = property(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var text: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &text) == noErr else { return nil }
        return text?.takeRetainedValue() as String?
    }
}
