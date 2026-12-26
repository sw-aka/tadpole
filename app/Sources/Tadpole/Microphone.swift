import AudioToolbox
import CoreAudio
import Foundation
import Synchronization
import TadpoleCore

/// Single writer, single reader. The audio thread only copies into it: no locks, no allocation.
private final class SampleRing {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    /// Mixes all channels into one. Drops the block if the reader fell far behind.
    func write(_ channels: UnsafeMutableAudioBufferListPointer, frames: Int) {
        let start = head.load(ordering: .relaxed)
        guard start - tail.load(ordering: .acquiring) + frames <= capacity, channels.count > 0 else { return }
        let scale = 1 / Float(channels.count)
        for channel in 0..<channels.count {
            guard let data = channels[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
            for frame in 0..<frames {
                let slot = (start + frame) % capacity
                storage[slot] = channel == 0 ? data[frame] * scale : storage[slot] + data[frame] * scale
            }
        }
        head.store(start + frames, ordering: .releasing)
    }

    func read() -> [Float] {
        let start = tail.load(ordering: .relaxed)
        let count = head.load(ordering: .acquiring) - start
        guard count > 0 else { return [] }
        let result = [Float](unsafeUninitializedCapacity: count) { buffer, used in
            for index in 0..<count { buffer[index] = storage[(start + index) % capacity] }
            used = count
        }
        tail.store(start + count, ordering: .releasing)
        return result
    }
}

private struct AudioError: Error { var status: OSStatus }

/// One device that can be recorded from, set up but not running until `start`.
protocol InputDevice: AnyObject {
    var device: AudioDevice { get }
    var rate: Double { get }
    func start() throws
    func stop()
    /// What has arrived since the last time.
    func read() -> [Float]
}

/// What `Microphone` needs from Core Audio. Tests use their own, so that they never touch a real microphone.
struct AudioHardware: Sendable {
    var resolve: @Sendable (_ choice: MicrophoneChoice, _ excluding: AudioDeviceID?) -> AudioDevice.Pick?
    var rate: @Sendable (AudioDeviceID) -> Double
    var isAlive: @Sendable (AudioDeviceID) -> Bool
    var open: @Sendable (AudioDevice) throws -> InputDevice
    /// Calls back on the queue when the device goes away or changes its rate. Returns how to end that.
    var watch: @Sendable (AudioDeviceID, DispatchQueue, @escaping () -> Void) -> () -> Void
    /// The same for the list of devices and the default one.
    var watchList: @Sendable (DispatchQueue, @escaping () -> Void) -> () -> Void

    static let system = AudioHardware(resolve: { AudioDevice.resolve($0, excluding: $1) }, rate: AudioDevice.rate, isAlive: AudioDevice.isAlive,
                                      open: { try InputUnit($0) }, watch: { device, queue, action in
        AudioHardware.listen(device, [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate], queue, action)
    }, watchList: { queue, action in
        AudioHardware.listen(AudioObjectID(kAudioObjectSystemObject), [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices], queue, action)
    })

    private static func listen(_ object: AudioObjectID, _ watched: [AudioObjectPropertySelector], _ queue: DispatchQueue, _ action: @escaping () -> Void) -> () -> Void {
        let block: AudioObjectPropertyListenerBlock = { _, _ in action() }
        for selector in watched {
            var address = AudioDevice.property(selector)
            AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
        }
        return {
            for selector in watched {
                var address = AudioDevice.property(selector)
                AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
            }
        }
    }
}

/// A Core Audio input unit.
private final class InputUnit: InputDevice {
    let device: AudioDevice
    let rate: Double
    private let ring: SampleRing
    private let unit: AudioUnit
    private let buffers: UnsafeMutableAudioBufferListPointer
    private static let maximumFrames: UInt32 = 8192

    init(_ device: AudioDevice) throws {
        self.device = device
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var made: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description) else { throw AudioError(status: kAudioUnitErr_FailedInitialization) }
        try Self.check(AudioComponentInstanceNew(component, &made))
        let unit = made!
        self.unit = unit
        var format = AudioStreamBasicDescription()
        do {
            func set<T: BitwiseCopyable>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: T) throws {
                var value = value
                try Self.check(AudioUnitSetProperty(unit, property, scope, element, &value, UInt32(MemoryLayout<T>.size)))
            }
            try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
            try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
            try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device.id)
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &format, &size))
            guard format.mSampleRate > 0, format.mChannelsPerFrame > 0 else { throw AudioError(status: kAudioUnitErr_FormatNotSupported) }
            format = AudioStreamBasicDescription(mSampleRate: format.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                                 mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                                 mChannelsPerFrame: format.mChannelsPerFrame, mBitsPerChannel: 32, mReserved: 0)
            try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format)
            try set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, Self.maximumFrames)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        rate = format.mSampleRate
        // Ten seconds, in case the reading side is held up.
        ring = SampleRing(capacity: Int(rate) * 10)
        buffers = AudioBufferList.allocate(maximumBuffers: Int(format.mChannelsPerFrame))
        for index in 0..<buffers.count {
            buffers[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: Self.maximumFrames * 4,
                                         mData: .allocate(byteCount: Int(Self.maximumFrames) * 4, alignment: 16))
        }
        var callback = AURenderCallbackStruct(inputProc: { context, flags, time, bus, frames, _ in
            Unmanaged<InputUnit>.fromOpaque(context).takeUnretainedValue().render(flags, time, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        try Self.check(AudioUnitInitialize(unit))
    }

    deinit {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        for buffer in buffers { buffer.mData?.deallocate() }
        free(buffers.unsafeMutablePointer)
    }

    func start() throws { try Self.check(AudioOutputUnitStart(unit)) }
    func stop() { AudioOutputUnitStop(unit) }
    func read() -> [Float] { ring.read() }

    /// Runs on the audio thread.
    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                        _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard frames <= Self.maximumFrames else { return kAudioUnitErr_TooManyFramesToProcess }
        for index in 0..<buffers.count { buffers[index].mDataByteSize = frames * 4 }
        let status = AudioUnitRender(unit, flags, time, bus, frames, buffers.unsafeMutablePointer)
        if status == noErr { ring.write(buffers, frames: Int(frames)) }
        return status
    }

    private static func check(_ status: OSStatus) throws { if status != noErr { throw AudioError(status: status) } }
}

/// Records from the chosen microphone. If it disappears, changes its rate, delivers nothing or is in a closed lid, recording goes
/// on with the best microphone that is left. One that only sends zeros may be muted on purpose, so that is only said.
final class Microphone: AudioInput, @unchecked Sendable {
    private let queue = DispatchQueue(label: "tadpole.microphone", qos: .userInteractive)
    private let choice: MicrophoneChoice
    private let hardware: AudioHardware
    private var unit: InputDevice?
    private var handler: (@Sendable (AudioInputEvent) -> Void)?
    private var timer: DispatchSourceTimer?
    private var lastAudio = uptime()
    private var nextTry: TimeInterval = 0
    private var hadAudio = false
    /// Something came from the device since it was opened.
    private var isDelivering = false
    /// When to look for a better microphone again, while this one is silent.
    private var nextLook: TimeInterval = 0
    /// Reopenings since the last sound, because of silence or a microphone that could not be opened.
    private var attempts = 0
    /// The device of the last attempt, also if it could not be opened.
    private var tried: AudioDevice?
    /// It is not the chosen microphone, but the one used instead.
    private var isReplacement = false
    /// A device that stayed quiet or could not be opened. It is only used again if no other one works.
    private var skipped: AudioDeviceID?
    /// Changes of the rate since the last sound at the right rate. A device that never settles counts as quiet in the end.
    private var rateChanges = 0
    private static let maximumRateChanges = 5
    /// The device that was given up for that. It may be opened again, but it does not work until it has sent sound.
    private var unsettled: AudioDeviceID?
    private var silence = SilenceCheck()
    private var notice: AudioNotice?
    /// What there is to say while the open microphone works: nothing, or which one is used.
    private var usual: AudioNotice?
    private var endWatch: (() -> Void)?
    /// Only between `prepare` and `start`.
    private var endListWatch: (() -> Void)?

    init(_ choice: MicrophoneChoice, hardware: AudioHardware = .system) {
        self.choice = choice
        self.hardware = hardware
    }

    deinit {
        unwatch()
        endListWatch?()
    }

    /// Does the slow part ahead of time. Does not open the microphone.
    func prepare() {
        queue.async { [self] in
            guard unit == nil, handler == nil else { return }
            unit = hardware.resolve(choice, nil).flatMap { try? hardware.open($0.device) }
            endListWatch = hardware.watchList(queue) { [weak self] in self?.prepareAgain() }
            watchPrepared()
        }
    }

    private func watchPrepared() {
        unwatch()
        endWatch = unit.map { hardware.watch($0.device.id, queue) { [weak self] in self?.prepareAgain() } }
    }

    /// Another microphone, or another rate. Otherwise the next recording would have to do the slow part. Nobody pressed a key, so
    /// a wireless headset is left alone: it only takes a moment longer when it is needed.
    private func prepareAgain() {
        guard handler == nil, let device = hardware.resolve(choice, nil)?.device, !device.mayBeWireless,
              unit?.device != device || unit?.rate != hardware.rate(device.id) else { return }
        unit = try? hardware.open(device)
        watchPrepared()
    }

    func start(_ handler: @escaping @Sendable (AudioInputEvent) -> Void) {
        queue.async { [self] in
            self.handler = handler
            lastAudio = uptime()
            // What was prepared may be out of date: other device, or other sample rate.
            let current = hardware.resolve(choice, nil)
            if let unit, unit.device != current?.device || hardware.rate(unit.device.id) != unit.rate { self.unit = nil }
            unwatch()
            open(current)
            endListWatch?()
            endListWatch = nil
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop(_ done: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            unwatch()
            unit?.stop()
            deliver()
            unit = nil
            handler = nil
            done()
        }
    }

    private func open(_ found: AudioDevice.Pick?) {
        nextTry = uptime() + 1
        isDelivering = false
        guard let found else {
            unit = nil
            return tell(.missing)
        }
        // One that was connected again has a new ID, but it is no other microphone.
        if tried?.uid != found.device.uid {
            // This one may be muted although the last one had sound.
            silence = SilenceCheck()
            let name = found.device.name
            usual = found.reason == .lidClosed ? .lidClosed(using: name) : tried.map { .switched(from: $0.name, to: name) } ?? (found.reason == .missing ? .fallback(using: name) : nil)
        }
        tried = found.device
        isReplacement = found.reason != .chosen
        do {
            // What was prepared may not work any more. The user is already talking, so a new one is made at once.
            if let prepared = unit, (try? prepared.start()) == nil { unit = nil }
            if unit == nil {
                unit = try hardware.open(found.device)
                try unit?.start()
            }
            // Bluetooth microphones can take seconds to deliver anything.
            nextTry = uptime() + (found.device.isBuiltIn ? 1.5 : 5)
            watch(found.device.id)
            tell(unsettled == found.device.id ? .cannotOpen(found.device.name) : usual)
        } catch {
            unit = nil
            tell(.cannotOpen(found.device.name))
        }
    }

    private func tick() {
        deliver()
        // No data for a second: the device died, the Mac slept, or another app reconfigured it.
        if uptime() - lastAudio > 1, uptime() >= nextTry { return reopen(isQuiet: true) }
        lookForBetter()
    }

    /// While this one is silent. Only if the lid was closed, or the chosen microphone is back: any other change could turn on a
    /// microphone although the user has muted this one.
    private func lookForBetter() {
        guard let unit, silence.length(at: lastAudio) > SilenceCheck.atStart, uptime() >= nextLook else { return }
        nextLook = uptime() + 1
        guard let better = hardware.resolve(choice, skipped), better.device.id != unit.device.id,
              better.reason == .chosen && isReplacement || better.reason == .lidClosed && unit.device.isInLid else { return }
        reopen(isQuiet: false)
    }

    /// `isQuiet`: nothing came from the device. One that only changed its rate is fine, and headsets can do that several times.
    private func reopen(isQuiet: Bool) {
        guard handler != nil else { return }
        unwatch()
        unit?.stop()
        deliver()
        // One that is not built in had 5 s to begin. Another 5 s would only lose more words.
        let isDead = unit != nil && !isDelivering && tried?.isBuiltIn == false
        unit = nil
        // The same device gets a second chance, for example after sleep. If it stays quiet, use another one.
        // A replacement that only changes its rate stays: the one before it did not work.
        if isQuiet {
            attempts += 1
            if attempts > 1 || isDead { skipped = tried?.id }
        }
        open(hardware.resolve(choice, skipped) ?? hardware.resolve(choice, nil))
    }

    private func deliver() {
        guard let unit, let handler else { return }
        let samples = unit.read()
        guard !samples.isEmpty else { return }
        let now = uptime()
        let missing = now - lastAudio - Double(samples.count) / unit.rate
        if hadAudio, missing > 0.3 { handler(.gap(seconds: missing)) }
        // A headset that is still connecting is not muted.
        if missing > 0.3, notice != .silent { silence.pause() }
        hadAudio = true
        isDelivering = true
        attempts = 0
        if skipped == unit.device.id { skipped = nil }
        if rateChanges > 0 || unsettled == unit.device.id, hardware.rate(unit.device.id) == unit.rate {
            rateChanges = 0
            if unsettled == unit.device.id { unsettled = nil }
        }
        lastAudio = now
        handler(.audio(samples, rate: unit.rate))
        let isSilent = silence.add(samples, at: now)
        guard unsettled != unit.device.id else { return }
        // Silence goes before the name of the microphone: words that are lost matter more.
        tell(isSilent ? .silent : usual)
    }

    private func tell(_ new: AudioNotice?) {
        guard new != notice else { return }
        notice = new
        handler?(.notice(new))
    }

    private func watch(_ device: AudioDeviceID) {
        let check: () -> Void = { [weak self] in
            guard let self, let unit = self.unit, unit.device.id == device else { return }
            if self.hardware.isAlive(device) {
                guard self.hardware.rate(device) != unit.rate else { return }
                self.rateChanges += 1
                if self.rateChanges > Self.maximumRateChanges { return self.giveUp() }
            }
            self.reopen(isQuiet: false)
        }
        endWatch = hardware.watch(device, queue, check)
        // Starting a headset can change its rate before anybody watches.
        queue.async(execute: check)
    }

    /// Its sound would have the wrong speed. The next tick goes on with another microphone, or tries this one again.
    private func giveUp() {
        unwatch()
        if let unit {
            unsettled = unit.device.id
            tell(.cannotOpen(unit.device.name))
        }
        unit?.stop()
        unit = nil
        attempts = max(attempts, 1)
        nextTry = uptime() + 0.5
    }

    private func unwatch() {
        endWatch?()
        endWatch = nil
    }
}
