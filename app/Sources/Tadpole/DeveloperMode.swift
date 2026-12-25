import Foundation
import TadpoleCore

@MainActor
enum DeveloperMode {
    static func feed(_ file: URL, _ options: DeveloperOptions) async -> Int32 {
        let started = Date()
        func say(_ text: String) { print(String(format: "%7.2f  ", Date().timeIntervalSince(started)) + text) }
        let folder = options.dataDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("tadpole-feed-\(UUID().uuidString)")
        defer { if options.dataDirectory == nil { try? FileManager.default.removeItem(at: folder) } }
        do {
            let paths = Paths(root: folder)
            let store = try HistoryStore(paths: paths)
            let suite = "com.alldeploy.tadpole.feed"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            let engines = options.engines(paths: paths, defaults: defaults)
            let connection: any Connection = options.connection ?? engines
            var center: DictationCenter!
            var stopped = Date()
            let input = try WAVInput(url: file, speed: options.speed) {
                Task { @MainActor in say("end of file, stopping"); stopped = Date(); center.stop() }
            }
            center = DictationCenter(paths: paths, store: store, environment: .init(
                makeInput: { input }, connection: connection, deliver: { _, _, _ in .pasted }))
            var notes = Set<AnyHashable>()
            let box = center.box
            let watchNote = box.$note.removeDuplicates().sink { if let note = $0 { say("note: \(note)") } }
            let watchWords = box.$words.removeDuplicates().sink { if !$0.isEmpty { say("live: ...\($0.suffix(90))") } }
            let watchProgress = box.$progress.sink { progress in
                guard let fraction = progress.fraction else { return }
                let text = "progress: \(Int(fraction * 100)) %, \(ProgressEstimator.text(secondsLeft: progress.secondsLeft) ?? "no estimate yet")"
                if notes.insert(text).inserted { say(text) }
            }
            defer { watchNote.cancel(); watchWords.cancel(); watchProgress.cancel() }
            let result: Result<String, Failure> = await withCheckedContinuation { continuation in
                center.onFinished = { _, result, _ in continuation.resume(returning: result) }
                say(String(format: "recording %.1f s of audio", input.seconds))
                center.start()
            }
            await engines.stop()
            let entry = try store.entries().first
            say(String(format: "finished %.2f s after stop, %d samples, history status: %@", Date().timeIntervalSince(stopped),
                       entry?.samples ?? 0, entry?.status.rawValue ?? "none"))
            switch result {
            case .success(let text): print(text); return 0
            case .failure(let failure): print("failed: \(failure.message)"); return 1
            }
        } catch {
            print("error: \(error.localizedDescription)")
            return 2
        }
    }
}
