import AVFAudio
import Foundation

/// Plays an audio file into the recording path in real time, in place of a microphone.
public final class WAVInput: AudioInput, @unchecked Sendable {
    private let file: AVAudioFile
    private let speed: Double
    private let queue = DispatchQueue(label: "tadpole.wav-input")
    private let onEnd: (@Sendable () -> Void)?
    private var timer: DispatchSourceTimer?
    private var handler: (@Sendable (AudioInputEvent) -> Void)?

    public init(url: URL, speed: Double = 1, onEnd: (@Sendable () -> Void)? = nil) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        self.speed = speed
        self.onEnd = onEnd
    }

    public var seconds: Double { Double(file.length) / file.processingFormat.sampleRate }

    public func start(_ handler: @escaping @Sendable (AudioInputEvent) -> Void) {
        queue.async { [self] in
            self.handler = handler
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let started = DispatchTime.now()
            timer.schedule(deadline: started, repeating: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
                self.feed(upTo: AVAudioFramePosition(elapsed * self.speed * self.file.processingFormat.sampleRate))
            }
            self.timer = timer
            timer.resume()
        }
    }

    public func stop(_ done: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            handler = nil
            done()
        }
    }

    private func feed(upTo target: AVAudioFramePosition) {
        while file.framePosition < min(target, file.length) {
            let count = AVAudioFrameCount(min(min(target, file.length) - file.framePosition, 48_000))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count),
                  (try? file.read(into: buffer, frameCount: count)) != nil, buffer.frameLength > 0,
                  let channels = buffer.floatChannelData else { break }
            let n = Int(file.processingFormat.channelCount)
            let samples = (0..<Int(buffer.frameLength)).map { frame in
                (0..<n).reduce(Float(0)) { $0 + channels[$1][frame] } / Float(n)
            }
            handler?(.audio(samples, rate: file.processingFormat.sampleRate))
        }
        if file.framePosition >= file.length, timer != nil {
            timer?.cancel()
            timer = nil
            onEnd?()
        }
    }
}
