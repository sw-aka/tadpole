import Foundation
import SQLite3

public enum RecordingStatus: String, Sendable {
    case recording, transcribing, done, failed, cancelled
    /// Work on it is going on, so it must not be removed.
    public var isActive: Bool { self == .recording || self == .transcribing }
}

public struct HistoryEntry: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var created: Date
    public var samples: Int
    public var status: RecordingStatus
    /// Kept while a recording is transcribed again. Empty means no speech was found.
    public var text: String?
    public var problem: String?
    public var hasAudio: Bool
    /// End of the recording. Text and audio are kept from then on.
    public var ended: Date
    /// Something that stays true whatever happens to the text, such as a recording cut short.
    public var remark: String?
    /// The same end on the time of `HistoryClock`, which decides when it expires. The start, while it is recorded.
    var kept: HistoryClock.Mark?

    public var seconds: Double { Double(samples) / Double(sampleRate) }
}

public struct Retention: Equatable, Sendable {
    public var textDays: Int
    public var audioHours: Int
    public init(textDays: Int = 7, audioHours: Int = 24) {
        self.textDays = textDays
        self.audioHours = audioHours
    }
}

/// The list of recordings in SQLite, next to the audio files. Safe to use from any thread.
public final class HistoryStore: @unchecked Sendable {
    private let paths: Paths
    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?
    private let claimLock = NSLock()
    private var claimed = Set<UUID>()
    static let repairAttempts = 3
    static let interrupted = "Tadpole ended before this was transcribed."
    static let keptText = "No speech was found this time. The earlier text is kept."
    private var failedRepairs: [UUID: Int] = [:]
    private var clock: HistoryClock?
    /// Tests set their own.
    var moment: () -> Moment = Moment.now
    /// For the user, as long as a damaged history is there. It still has texts that no other page shows. The newest, if there are several.
    public var notice: String? {
        // Its journal has texts too, and stays if somebody deletes only the history itself.
        let all = (try? damagedFiles()) ?? [], files = all.filter { $0.pathExtension == "sqlite" }
        return (files.isEmpty ? all : files).max { $0.path < $1.path }.map {
            "The history was damaged, so Tadpole started a new one. The old file is kept until its texts expire: \(($0.path as NSString).abbreviatingWithTildeInPath)"
        }
    }
    /// Called after every change, on the thread that made it.
    public var onChange: (@Sendable () -> Void)?

    public init(paths: Paths, busyTimeout: Int32 = 1000) throws {
        self.paths = paths
        try paths.prepare()
        // Twice, because the disk may fail for a moment, and a good history must not be set aside.
        if try !open(busyTimeout), try !open(busyTimeout) {
            try setAside()
            guard try open(busyTimeout) else { throw failure("open") }
        }
    }

    /// False if the history is damaged. Another problem, such as a locked file, is no reason to start anew.
    private func open(_ busyTimeout: Int32) throws -> Bool {
        sqlite3_close_v2(db)
        db = nil
        do {
            try connect(busyTimeout)
            // Damage further back would only show later, when nothing can be read or expire any more. Before anything is written.
            let answer = try steps("PRAGMA quick_check(1)", []) { sqlite3_column_text($0, 0).map { String(cString: $0) } ?? "" }.first ?? ""
            if answer != "ok" {
                guard let code = answer.range(of: "error code=").flatMap({ Int32(answer[$0.upperBound...].prefix { $0.isNumber }) }),
                      !Self.isDamage(code) else { return false }
                throw Failure.local("History database (check): \(answer)")
            }
            try prepareTable()
            return true
        } catch {
            guard Self.isDamage(sqlite3_errcode(db)) else { throw error }
            return false
        }
    }

    private static func isDamage(_ code: Int32) -> Bool { [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) }

    private func connect(_ busyTimeout: Int32) throws {
        // SQLite creates its files with the mode of the database, so set that first. It may also have become read-only.
        chmod(paths.database.path, 0o600)
        let fd = Darwin.open(paths.database.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RecordingFileError.system("Could not open the history", errno) }
        fchmod(fd, 0o600)
        close(fd)
        guard sqlite3_open_v2(paths.database.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw failure("open") }
        sqlite3_busy_timeout(db, busyTimeout)
        // Deleted text is overwritten, not just marked free.
        try run("PRAGMA secure_delete = ON")
    }

    private func prepareTable() throws {
        try run("""
            CREATE TABLE IF NOT EXISTS recordings(
              id TEXT PRIMARY KEY, created REAL NOT NULL, samples INTEGER NOT NULL DEFAULT 0,
              status TEXT NOT NULL, text TEXT, problem TEXT)
            """)
        let columns = try steps("SELECT name FROM pragma_table_info('recordings')", []) { String(cString: sqlite3_column_text($0, 0)) }
        if !columns.contains("ended") { try run("ALTER TABLE recordings ADD COLUMN ended REAL") }
        if !columns.contains("remark") { try run("ALTER TABLE recordings ADD COLUMN remark TEXT") }
        if !columns.contains("kept") { try run("ALTER TABLE recordings ADD COLUMN kept TEXT") }
        try run("CREATE INDEX IF NOT EXISTS recordings_created ON recordings(created)")
    }

    deinit { sqlite3_close_v2(db) }

    private static let damagedPrefix = "history-damaged-"

    /// Makes room for a new history. Nothing is lost: the old file keeps its content, and the audio is found by `recover`.
    private func setAside() throws {
        sqlite3_close_v2(db)
        db = nil
        let new = paths.root.appendingPathComponent("\(Self.damagedPrefix)\(Int(Date().timeIntervalSince1970)).sqlite")
        // The journal first: it must never be applied to the new history.
        for part in ["-journal", "-wal", "-shm", ""] {
            guard renamex_np(paths.database.path + part, new.path + part, UInt32(RENAME_EXCL)) == 0 || part != "" && errno == ENOENT else {
                throw RecordingFileError.system("Could not set the damaged history aside", errno)
            }
        }
    }

    /// With their journals.
    private func damagedFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: paths.root.path).filter { $0.hasPrefix(Self.damagedPrefix) }.map(paths.root.appendingPathComponent)
    }

    /// All of them. When the user does not want to wait until its texts expire.
    public func deleteDamaged() throws {
        lock.lock(); defer { lock.unlock() }
        defer { onChange?() }
        for file in try damagedFiles() { try Paths.remove(file) }
    }

    // MARK: Changes

    public func add(_ id: UUID, created: Date, status: RecordingStatus = .recording, samples: Int = 0, ended: Date? = nil, problem: String? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        try change("INSERT OR IGNORE INTO recordings(id, created, samples, status, problem, ended, kept) VALUES(?,?,?,?,?,?,?)",
                   [key(id), created.timeIntervalSince1970, samples, status.rawValue, problem, ended?.timeIntervalSince1970, mark(ended ?? created, nil).stored])
    }

    /// Set when a recording begins and again when it ends, so a clock that is wrong for a while says nothing about it.
    private func mark(_ date: Date, _ earlier: HistoryClock.Mark?) throws -> HistoryClock.Mark {
        let clock = try look(), mark = clock.mark(date)
        return earlier.map { clock.later(mark, $0) } ?? mark
    }

    /// What is needed to write an entry even if an earlier write for it failed.
    public struct Details: Codable, Sendable {
        public var created: Date
        public var samples: Int
        public var ended: Date?
        public var remark: String?
        public init(created: Date, samples: Int, ended: Date? = nil, remark: String? = nil) {
            self.created = created
            self.samples = samples
            self.ended = ended
            self.remark = remark
        }
    }

    public func setStatus(_ id: UUID, _ status: RecordingStatus, _ details: Details? = nil) throws {
        try write(id, details, status: "?", [status.rawValue], text: "text", problem: nil)
    }

    /// An entry that already has text keeps it when transcribing again finds none.
    public func finish(_ id: UUID, text: String, _ details: Details? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        if text.allSatisfy(\.isWhitespace), let old = try entry(id)?.text, !old.allSatisfy(\.isWhitespace) {
            return try fail(id, problem: Self.keptText, details)
        }
        try write(id, details, status: "'done'", [], text: "excluded.text", newText: text, problem: nil)
    }

    /// An entry that already has text keeps it when transcribing again fails.
    public func fail(_ id: UUID, problem: String, _ details: Details? = nil) throws {
        try write(id, details, status: "CASE WHEN COALESCE(text,'')<>'' THEN 'done' ELSE 'failed' END", [], text: "text", problem: problem)
    }

    /// Updates an entry. With details it also creates a missing one; without, a missing one is an error.
    private func write(_ id: UUID, _ details: Details?, status: String, _ statusValue: [Any?], text: String, newText: String? = nil, problem: String?) throws {
        lock.lock(); defer { lock.unlock() }
        let sql: String, values: [Any?]
        if let details {
            // Transcribing again changes nothing about its age.
            let old = try entry(id), kept = try old != nil && details.ended == nil ? old?.kept : mark(details.ended ?? details.created, old?.kept)
            let inserted = status == "?" ? (statusValue[0] as! String) : (newText == nil ? "failed" : "done")
            sql = """
                INSERT INTO recordings(id, created, samples, status, text, problem, ended, remark, kept) VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET status=\(status), samples=excluded.samples, text=\(text), problem=excluded.problem,
                  ended=COALESCE(excluded.ended, ended), remark=COALESCE(excluded.remark, remark), kept=excluded.kept
                """
            values = [key(id), details.created.timeIntervalSince1970, details.samples, inserted, newText, problem,
                      details.ended?.timeIntervalSince1970, details.remark, kept?.stored] + statusValue
        } else {
            sql = "UPDATE recordings SET status=\(status), text=\(newText == nil ? "text" : "?"), problem=? WHERE id=?"
            values = statusValue + (newText.map { [$0] } ?? []) + [problem, key(id)]
        }
        try run(sql, values)
        guard sqlite3_changes(db) == 1 else { throw Failure.local("History database: the recording is missing.") }
        onChange?()
    }

    /// Removes text and audio. Refuses while the recording is in use.
    @discardableResult
    public func delete(_ id: UUID) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let entry = try entry(id), !entry.status.isActive else { return false }
        try remove(id)
        return true
    }

    /// Forgets a recording that never got any audio.
    public func discard(_ id: UUID) throws { try remove(id) }

    private func remove(_ id: UUID) throws {
        try removeAudio(id)
        try change("DELETE FROM recordings WHERE id=?", [key(id)])
    }

    private func removeAudio(_ id: UUID) throws { try Paths.remove(paths.recording(id)) }

    // MARK: Reading

    public func entries(search: String = "") throws -> [HistoryEntry] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        let filter = words.isEmpty ? "" : "WHERE " + words.map { _ in "text LIKE ? ESCAPE '\\'" }.joined(separator: " AND ")
        let patterns = words.map { word in
            "%" + word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        }
        return try query("SELECT id, created, samples, status, text, problem, ended, remark, kept FROM recordings \(filter) ORDER BY created DESC, rowid DESC", patterns)
    }

    public func entry(_ id: UUID) throws -> HistoryEntry? {
        try query("SELECT id, created, samples, status, text, problem, ended, remark, kept FROM recordings WHERE id=?", [key(id)]).first
    }

    public func audioURL(_ id: UUID) -> URL { paths.recording(id) }

    // MARK: Expiry and recovery

    /// A clock that cannot be saved counts until the app ends.
    private func look() throws -> HistoryClock {
        let now = moment()
        var new = HistoryClock(now)
        if let clock { new = clock } else if try !steps("SELECT 1 FROM sqlite_master WHERE name='clock'", [], { _ in () }).isEmpty,
            let state = try steps("SELECT state FROM clock", [], { sqlite3_column_text($0, 0).map { String(cString: $0) } }).first ?? nil,
            let saved = try? JSONDecoder().decode(HistoryClock.self, from: Data(state.utf8)) { new = saved }
        new.look(now)
        let isFirst = clock == nil
        clock = new
        // Also before the first purge: without it, the next start would begin again with a clock that may be wrong then.
        if isFirst { save(new) }
        return new
    }

    private func save(_ clock: HistoryClock) {
        // Not when the history is opened: that has to work on a full disk.
        try? run("CREATE TABLE IF NOT EXISTS clock(id INTEGER PRIMARY KEY, state TEXT NOT NULL)")
        if let state = try? JSONEncoder().encode(clock) { try? run("INSERT OR REPLACE INTO clock(id, state) VALUES(1,?)", [String(decoding: state, as: UTF8.self)]) }
    }

    /// Drops old audio and old text, then entries with neither. Recordings in use are never touched.
    /// Audio that cannot be deleted does not hold up the rest. Its error comes at the end.
    public func purge(_ retention: Retention) throws {
        lock.lock(); defer { lock.unlock() }
        var clock = try look()
        let files = Result { try expiringFiles() }
        if case .success(let files) = files { clock.see(files: files.map(\.name)) }
        self.clock = clock
        save(clock)
        let audioTime = Double(max(retention.audioHours, 0)) * 3600, textTime = Double(max(retention.textDays, 0)) * 86400
        var failed: Error?
        let before = sqlite3_total_changes(db)
        var hasRemoved = false
        // Audio that goes changes no row, and it stays gone if a later step fails.
        defer { if hasRemoved || sqlite3_total_changes(db) != before { onChange?() } }
        // All in one step. Otherwise each entry waits for the disk, and the list is read again for each.
        try run("BEGIN")
        do {
            for var entry in try entries() where !entry.status.isActive {
                // Made by a version without this time, so only its date tells. A full disk must not keep old audio.
                if entry.kept == nil, clock.isInDoubt { continue }
                let start = entry.kept ?? clock.mark(entry.ended)
                if entry.kept == nil { try? run("UPDATE recordings SET kept=? WHERE id=?", [start.stored, key(entry.id)]) }
                if entry.hasAudio, clock.hasPassed(audioTime, since: start) {
                    do {
                        try removeAudio(entry.id)
                        entry.hasAudio = false
                        hasRemoved = true
                    } catch { failed = failed ?? error }
                }
                let isTextOver = clock.hasPassed(textTime, since: start)
                if !entry.hasAudio, isTextOver || (entry.text ?? "").isEmpty {
                    try run("DELETE FROM recordings WHERE id=?", [key(entry.id)])
                } else if entry.text != nil, isTextOver {
                    try run("UPDATE recordings SET text=NULL WHERE id=?", [key(entry.id)])
                }
            }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        do {
            for file in try files.get() where clock.hasPassed(textTime, file: file.name) {
                try Paths.remove(file.url)
                hasRemoved = true
            }
        } catch { failed = failed ?? error }
        if let failed { throw failed }
    }

    /// Texts outside the history: what was set aside. They normally only live until the next start, except a damaged history.
    /// The date is part of the name, so one that is written again starts anew. Whether it is right does not matter.
    private func expiringFiles() throws -> [(name: String, url: URL)] {
        try (damagedFiles() + [paths.unsaved, unsavedPart]).compactMap { url in
            guard let written = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date else { return nil }
            return ("\(url.lastPathComponent) \(written.timeIntervalSince1970)", url)
        }
    }

    // MARK: Texts that history did not take

    struct Unsaved: Codable, Sendable {
        var id: UUID
        var text: String
        var details: Details
    }

    /// The app has to end, so these texts go into a file next to the history. The next start takes them.
    func putAside(_ texts: [Unsaved]) throws {
        lock.lock(); defer { lock.unlock() }
        let earlier = try unsavedTexts().filter { old in !texts.contains { $0.id == old.id } }
        let new = unsavedPart
        try Paths.remove(new)
        guard FileManager.default.createFile(atPath: new.path, contents: try JSONEncoder().encode(earlier + texts), attributes: [.posixPermissions: 0o600]) else {
            throw RecordingFileError.system("Could not save the text", errno)
        }
        do {
            try Paths.flush(new)
            guard rename(new.path, paths.unsaved.path) == 0 else { throw RecordingFileError.system("Could not save the text", errno) }
        } catch {
            try? Paths.remove(new)
            throw error
        }
    }

    private var unsavedPart: URL { paths.unsaved.appendingPathExtension("new") }

    private func unsavedTexts() throws -> [Unsaved] {
        guard access(paths.unsaved.path, F_OK) == 0 else { return [] }
        // One that cannot be read now may be fine later. One that is damaged has nothing for anybody.
        let data = try Data(contentsOf: paths.unsaved)
        return (try? JSONDecoder().decode([Unsaved].self, from: data)) ?? []
    }

    private func takeUnsaved() throws {
        for item in try unsavedTexts() { try finish(item.id, text: item.text, item.details) }
        try Paths.remove(paths.unsaved)
    }

    /// Marks a recording as made or used by this run, so that `recover` leaves it alone. Never waits for the database.
    public func claim(_ id: UUID) { claimLock.withLock { _ = claimed.insert(id) } }

    /// Run at start: whatever was in progress when the app last ended becomes a failed recording,
    /// also when only its audio file is left. After an error it can run again at any time.
    /// A file that cannot be repaired stays for the next attempt. After a few, it becomes a failed recording
    /// as it is, so that it can be transcribed, deleted and expire. Only a file without sound is deleted.
    public func recover(now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        // First, because their entries still look unfinished.
        try takeUnsaved()
        let problem = Self.interrupted
        var known = Set<UUID>()
        var unrepaired: Error?
        /// Runs `settle` with the length and end of the file, unless it has to wait for the next attempt.
        func recover(_ id: UUID, _ settle: (_ samples: Int?, _ ended: Date?, _ problem: String, _ isLast: Bool) throws -> Void) throws {
            let url = paths.recording(id)
            do {
                guard access(url.path, F_OK) == 0 else { return try settle(0, nil, problem, false) }
                let (samples, ended) = try RecordingFile.repairKeepingDate(url)
                try settle(samples, ended, problem, false)
            } catch let error as RecordingFileError {
                let count = (failedRepairs[id] ?? 0) + 1
                failedRepairs[id] = count
                guard count >= Self.repairAttempts else { unrepaired = unrepaired ?? error; return }
                let ended = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
                try settle(RecordingFile.length(url), ended, "\(problem) \(error.localizedDescription).", true)
            }
        }
        for entry in try entries() {
            known.insert(entry.id)
            guard entry.status.isActive, !isClaimed(entry.id) else { continue }
            try recover(entry.id) { samples, ended, problem, isLast in
                if samples == 0, (entry.text ?? "").isEmpty, !isLast { return try remove(entry.id) }
                try fail(entry.id, problem: problem, Details(created: entry.created, samples: samples ?? entry.samples, ended: entry.status == .recording ? ended : nil))
            }
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: paths.recordings.path) where name.hasSuffix(".wav") {
            guard let id = UUID(uuidString: String(name.dropLast(4))), !known.contains(id), !isClaimed(id) else { continue }
            let created = (try? FileManager.default.attributesOfItem(atPath: paths.recording(id).path)[.creationDate] as? Date) ?? now
            try recover(id) { samples, ended, problem, isLast in
                if samples == 0, !isLast { return try removeAudio(id) }
                try add(id, created: created, status: .failed, samples: samples ?? 0, ended: ended, problem: problem)
            }
        }
        if let unrepaired { throw unrepaired }
    }

    private func isClaimed(_ id: UUID) -> Bool { claimLock.withLock { claimed.contains(id) } }

    // MARK: SQLite

    private func key(_ id: UUID) -> String { id.uuidString.lowercased() }

    private func failure(_ action: String) -> Failure {
        .local("History database (\(action)): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "not open")")
    }

    private func change(_ sql: String, _ values: [Any?]) throws {
        try run(sql, values)
        onChange?()
    }

    private func run(_ sql: String, _ values: [Any?] = []) throws {
        _ = try steps(sql, values) { _ in () }
    }

    private func query(_ sql: String, _ values: [Any?]) throws -> [HistoryEntry] {
        try steps(sql, values) { row in
            func text(_ column: Int32) -> String? { sqlite3_column_text(row, column).map { String(cString: $0) } }
            guard let id = UUID(uuidString: text(0) ?? "") else { return nil }
            let created = Date(timeIntervalSince1970: sqlite3_column_double(row, 1)), samples = Int(sqlite3_column_int64(row, 2))
            let ended = sqlite3_column_type(row, 6) == SQLITE_NULL ? created.addingTimeInterval(Double(samples) / Double(sampleRate))
                : Date(timeIntervalSince1970: sqlite3_column_double(row, 6))
            return HistoryEntry(id: id, created: created, samples: samples, status: RecordingStatus(rawValue: text(3) ?? "") ?? .failed,
                                text: text(4), problem: text(5), hasAudio: access(self.paths.recording(id).path, F_OK) == 0,
                                ended: ended, remark: text(7), kept: text(8).flatMap(HistoryClock.Mark.init(stored:)))
        }.compactMap { $0 }
    }

    private func steps<T>(_ sql: String, _ values: [Any?], _ map: (OpaquePointer) -> T) throws -> [T] {
        lock.lock(); defer { lock.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure("prepare") }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case let text as String: sqlite3_bind_text(statement, position, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case let number as Int: sqlite3_bind_int64(statement, position, Int64(number))
            case let number as Double: sqlite3_bind_double(statement, position, number)
            default: sqlite3_bind_null(statement, position)
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(map(statement))
            case SQLITE_DONE: return rows
            default: throw failure("write")
            }
        }
    }
}
