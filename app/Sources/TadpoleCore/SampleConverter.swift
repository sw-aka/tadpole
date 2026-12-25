import AVFAudio
import Foundation

/// Turns mono float audio of any rate into 16 kHz Int16, chunk by chunk. `finish` returns the samples
/// the resampler still holds, so nothing is lost at the end or when the microphone changes.
public final class SampleConverter {
    public let inputRate: Double
    private let converter: AVAudioConverter?
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat

    public init?(inputRate: Double) {
        guard inputRate > 0,
              let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate), channels: 1, interleaved: false)
        else { return nil }
        self.inputRate = inputRate
        inputFormat = input
        outputFormat = output
        if inputRate == Double(sampleRate) {
            converter = nil
        } else {
            guard let made = AVAudioConverter(from: input, to: output) else { return nil }
            made.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            converter = made
        }
    }

    public func convert(_ samples: [Float]) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        guard converter != nil else { return samples.map(Self.int16) }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return run(buffer)
    }

    public func finish() -> [Int16] { converter == nil ? [] : run(nil) }

    static func int16(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16(max(-32768, min(32767, (value * 32768).rounded())))
    }

    /// `nil` ends the stream and drains the resampler.
    private func run(_ input: AVAudioPCMBuffer?) -> [Int16] {
        guard let converter else { return [] }
        var pending = input
        var result: [Int16] = []
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 8192) else { return result }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if let buffer = pending {
                    pending = nil
                    state.pointee = .haveData
                    return buffer
                }
                state.pointee = input == nil ? .endOfStream : .noDataNow
                return nil
            }
            result.append(contentsOf: UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength)))
            if status != .haveData || output.frameLength == 0 { return result }
        }
    }
}
