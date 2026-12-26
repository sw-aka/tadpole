import CoreAudio
import Foundation
import IOKit
import TadpoleCore

struct AudioDevice: Equatable, Identifiable {
    var id: AudioDeviceID
    var uid: String
    var name: String
    var isBuiltIn: Bool
    /// Made by an app, for example for calls, or the iPhone of the user. Most of the time it has no sound, or is somewhere else.
    var isVirtual = false
    /// Bluetooth, or a group that can contain it. Such a headset may change to its call mode when it is used, which spoils music.
    var mayBeWireless = false
    /// The one that is switched off while the lid is closed. A headset in the socket is built in for macOS too, but works then.
    var isInLid: Bool { isBuiltIn && uid == "BuiltInMicrophoneDevice" }

    enum Reason { case chosen, missing, lidClosed }
    /// `reason`: why it is this one.
    struct Pick: Equatable {
        var device: AudioDevice
        var reason: Reason
    }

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
                               isVirtual: [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeContinuityCaptureWired,
                                           kAudioDeviceTransportTypeContinuityCaptureWireless].contains(transport),
                               mayBeWireless: [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeAggregate,
                                               kAudioDeviceTransportTypeAutoAggregate, kAudioDeviceTransportTypeUnknown].contains(transport))
        }
    }

    /// The chosen microphone, or the best one that is there: built-in, then the system default, then any real one.
    static func resolve(_ choice: MicrophoneChoice, excluding dead: AudioDeviceID? = nil) -> Pick? {
        let all = inputs().filter { $0.id != dead && isAlive($0.id) }
        return pick(choice, from: all, standard: value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice),
                    isLidClosed: isLidClosed)
    }

    /// False on a Mac without a lid.
    static var isLidClosed: Bool {
        let power = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard power != 0 else { return false }
        defer { IOObjectRelease(power) }
        return IORegistryEntryCreateCFProperty(power, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool ?? false
    }

    static func pick(_ choice: MicrophoneChoice, from all: [AudioDevice], standard: AudioDeviceID?, isLidClosed: Bool = false) -> Pick? {
        let wanted: AudioDevice?
        switch choice {
        case .builtIn: wanted = all.first(where: \.isBuiltIn)
        case .systemDefault: wanted = all.first { $0.id == standard }
        case .device(let uid): wanted = all.first { $0.uid == uid }
        }
        if let wanted, !(isLidClosed && wanted.isInLid) { return Pick(device: wanted, reason: .chosen) }
        let working = isLidClosed ? all.filter { !$0.isInLid } : all
        guard let other = working.first(where: \.isBuiltIn) ?? working.first(where: { $0.id == standard }) ?? working.first(where: { !$0.isVirtual }) else {
            // Better than none: the lid may open.
            return (wanted ?? all.first(where: \.isInLid)).map { Pick(device: $0, reason: wanted == nil ? .missing : .chosen) }
        }
        // The chosen one may be gone, and the lid then rules out the one that would replace it.
        let isBecauseOfLid = isLidClosed && (wanted != nil || pick(choice, from: all, standard: standard)?.device.isInLid == true)
        // A Mac without its own microphone quietly uses the default one.
        return Pick(device: other, reason: isBecauseOfLid ? .lidClosed : choice == .builtIn ? .chosen : .missing)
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
