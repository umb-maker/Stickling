import AppKit
import Combine

/// Single source of truth: notes, themes and preferences, saved in a readable JSON file.
/// The file can live in iCloud Drive: then it is checked continuously and
/// changes made on another Mac are merged note by note (the most recent wins).
@MainActor
final class NoteStore: ObservableObject {
    static let shared = NoteStore()

    @Published var notes: [Note] = [] { didSet { changed(notesChanged: true) } }
    @Published var themes: [Theme] = [] { didSet { if themes != oldValue { prefsUpdated = Date(); changed() } } }
    /// Master-password check data for protected notes (no key inside).
    @Published var vault: VaultInfo? { didSet { changed() } }
    @Published var settings = AppSettings() { didSet { if settings != oldValue { prefsUpdated = Date(); changed(); onSettingsChange?() } } }
    /// When settings or themes last changed: on sync the most recent ones win.
    private var prefsUpdated = Date.distantPast
    /// Permanently deleted notes: needed so another Mac doesn't bring them back.
    private var tombstones: [UUID: Date] = [:]

    /// Called (asynchronously, coalesced) when notes change, to sync the windows.
    var onNotesChange: (() -> Void)?
    var onSettingsChange: (() -> Void)?

    @Published private(set) var directory: URL
    @Published private(set) var lastSync: Date?
    var fileURL: URL { directory.appendingPathComponent("stickling.json") }

    nonisolated static let localDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Stickling", isDirectory: true)
    nonisolated static let iCloudRoot = URL(fileURLWithPath: NSString(string: "~/Library/Mobile Documents/com~apple~CloudDocs").expandingTildeInPath)
    static let iCloudDirectory = iCloudRoot.appendingPathComponent("Stickling", isDirectory: true)
    static var iCloudAvailable: Bool { FileManager.default.fileExists(atPath: iCloudRoot.path) }
    var usesICloud: Bool { directory.standardizedFileURL == Self.iCloudDirectory.standardizedFileURL }

    private static let locationKey = "dataDirectory"
    private var loading = false
    private var saveTask: Task<Void, Never>?
    private var syncScheduled = false
    private var backedUp = false
    private var saveFailed = false
    /// The file is there but can't be read now (e.g. iCloud is offline): never write over it.
    private(set) var unreadable = false
    var warn: (String, String) -> Void = { NSAlert.simple($0, info: $1) }
    /// Problem found while reading the file at launch: what to tell the user.
    private(set) var damagedFileMessage: String?
    private var lastWritten: Data?
    private var knownModDate: Date?
    private var watchTimer: Timer?

    private struct Persisted: Codable {
        var version = 2
        var notes: [Note]
        var themes: [Theme]
        var settings: AppSettings
        var tombstones: [UUID: Date]? = nil
        var vault: VaultInfo? = nil
        var prefsUpdated: Date? = nil
    }

    init(directory: URL? = nil) {
        let saved = UserDefaults.standard.string(forKey: Self.locationKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        // --data-dir <path>: use a separate set of notes (demos, screenshots, testing)
        let args = CommandLine.arguments
        let override = args.firstIndex(of: "--data-dir").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1], isDirectory: true) : nil }
        self.directory = directory ?? override ?? saved ?? Self.localDirectory
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        load()
    }

    // MARK: Reading

    private func readDisk() -> Persisted? {
        let placeholder = directory.appendingPathComponent(".stickling.json.icloud")
        if FileManager.default.fileExists(atPath: placeholder.path) {
            // iCloud evicted the file to save space: request it again
            try? FileManager.default.startDownloadingUbiquitousItem(at: fileURL)
        }
        // a folder still holding the file under the app's old name (e.g. picked before the rename)
        if !FileManager.default.fileExists(atPath: fileURL.path) { LegacyMigration.renameFiles(in: directory) }
        guard let data = try? Data(contentsOf: fileURL) else {
            unreadable = [fileURL, placeholder].contains { FileManager.default.fileExists(atPath: $0.path) }
            return nil
        }
        unreadable = false
        knownModDate = modDate()
        do {
            return try Self.decode(data)
        } catch {
            // unreadable file: set it aside instead of overwriting it, and don't let it replace the good backup
            let bad = directory.appendingPathComponent("stickling-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: fileURL, to: bad)
            backedUp = true
            damagedFileMessage = L("There was no readable backup. The damaged file was kept as %@.", bad.path)
            NSLog("Stickling: could not read data (\(error)); copy saved to \(bad.path)")
            return nil
        }
    }

    private static func decode(_ data: Data) throws -> Persisted {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { d in
            let c = try d.singleValueContainer()
            if let s = try? c.decode(String.self), let date = ISO8601DateFormatter().date(from: s) { return date }
            return Date(timeIntervalSinceReferenceDate: try c.decode(Double.self))
        }
        return try dec.decode(Persisted.self, from: data)
    }

    private func load() {
        loading = true
        defer { loading = false }
        var saved = readDisk()
        if saved == nil, damagedFileMessage != nil, let data = try? Data(contentsOf: backupURL), let p = try? Self.decode(data) {
            saved = p
            damagedFileMessage = L("Your notes were restored from the last backup: the latest changes may be missing. The damaged file was kept in the same folder.")
        }
        if unreadable {
            damagedFileMessage = L("The file with your notes can't be read right now: if it is in iCloud Drive, it may still be downloading. Your notes will appear as soon as it is available, and nothing will be written over them.")
        }
        if let p = saved {
            notes = p.notes; themes = p.themes; settings = p.settings; tombstones = p.tombstones ?? [:]; vault = p.vault
        }
        prefsUpdated = saved?.prefsUpdated ?? .distantPast
        defer { prefsUpdated = saved?.prefsUpdated ?? .distantPast }   // filling in themes below is not a user change
        if themes.isEmpty { themes = Theme.builtIns }
        // built-in themes added by an update: append them only once
        let seenKey = "seenBuiltInThemes"
        let seen = Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? Theme.builtIns.prefix(10).map(\.id.uuidString))
        for t in Theme.builtIns where !seen.contains(t.id.uuidString) && !themes.contains(where: { $0.id == t.id }) {
            themes.append(t)
        }
        UserDefaults.standard.set(Theme.builtIns.map(\.id.uuidString), forKey: seenKey)
    }

    private func modDate() -> Date? {
        (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    // MARK: Sync

    /// Periodically checks whether another copy of the app changed the file.
    func startWatching() {
        watchTimer?.invalidate()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in NoteStore.shared.checkForExternalChanges() }
        }
    }

    func checkForExternalChanges() {
        if saveFailed { saveNow(); return }   // keep trying
        guard unreadable || (modDate() != nil && modDate() != knownModDate) else { return }
        NotesManager.shared.flushAll()
        mergeFromDisk()
    }

    private func mergeFromDisk() {
        guard let remote = readDisk() else { return }
        // the most recent vault wins (e.g. master password changed on another Mac). Lock first: what is open
        // gets encrypted with the old key, and is converted at the next unlock (see Vault.convertOldNotes)
        if let rv = remote.vault, vault == nil || rv.updated > vault!.updated {
            if let v = vault, v.check != rv.check { Vault.shared.lock() }
            vault = rv
        }
        for (id, d) in remote.tombstones ?? [:] where (tombstones[id] ?? .distantPast) < d { tombstones[id] = d }

        var byID = Dictionary(notes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for r in remote.notes { byID[r.id] = byID[r.id].map { Self.merge(local: $0, remote: r) } ?? r }
        let merged = byID.values.filter { tombstones[$0.id] == nil }
        // keep the current order, new notes at the end
        let order = Dictionary(notes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let sorted = merged.sorted { (order[$0.id] ?? .max, $0.created) < (order[$1.id] ?? .max, $1.created) }
        if sorted != notes {
            let before = Dictionary(notes.map { ($0.id, $0.reminder) }, uniquingKeysWith: { a, _ in a })
            notes = sorted
            let after = Dictionary(uniqueKeysWithValues: sorted.map { ($0.id, $0.reminder) })
            for id in Set(before.keys).union(after.keys) where before[id] != after[id] { Reminders.shared.reschedule(id) }
        }

        let remotePrefs = remote.prefsUpdated ?? .distantPast, newestPrefs = max(prefsUpdated, remotePrefs)
        let takePrefs = remotePrefs >= prefsUpdated
        var themeByID = Dictionary(themes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if takePrefs { for t in remote.themes { themeByID[t.id] = t } }
        let mergedThemes = themes.map { themeByID[$0.id]! } + remote.themes.filter { t in !themes.contains { $0.id == t.id } }
        if mergedThemes != themes { themes = mergedThemes }
        if takePrefs, remote.settings != settings { settings = remote.settings }
        prefsUpdated = newestPrefs
        Vault.shared.convertOldNotes()
        lastSync = Date()
        saveNow(skipMerge: true)   // writes only if the merge differs from what is on disk
    }

    /// Text and state (reminder, style, trash…) are compared separately, so pinning a note here
    /// never discards what was typed on another Mac. Window position and visibility stay local.
    private static func merge(local: Note, remote: Note) -> Note {
        var n = local
        // never let an unprotected copy from another Mac silently replace a protected note
        if remote.modified > local.modified, !local.isProtected || remote.isProtected {
            n.content = remote.content; n.plainText = remote.plainText; n.cipher = remote.cipher; n.modified = remote.modified
        }
        // without `updated` on either side (files from before 1.6.1) the text's date decides, as it did then
        let state = (local.updated ?? .distantPast, remote.updated ?? .distantPast)
        if state.1 > state.0 || (local.updated == nil && remote.updated == nil && remote.modified > local.modified) {
            n.takeState(from: remote)
            n.updated = remote.updated
        }
        return n
    }

    // MARK: Writing

    private func changed(notesChanged: Bool = false) {
        guard !loading else { return }
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
        if notesChanged && !syncScheduled {
            syncScheduled = true
            Task { @MainActor [weak self] in
                self?.syncScheduled = false
                self?.onNotesChange?()
            }
        }
    }

    func saveNow(skipMerge: Bool = false) {
        saveTask?.cancel()
        if unreadable {
            mergeFromDisk()   // saves too, if the file is back
            if unreadable, !notes.isEmpty { reportSaveFailure(CocoaError(.fileReadUnknown)) }
            return
        }
        // if another Mac wrote in the meantime, merge first so its changes aren't overwritten
        if !skipMerge, let m = modDate(), knownModDate != nil, m != knownModDate {
            mergeFromDisk()
            return
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try enc.encode(Persisted(notes: notes, themes: themes, settings: settings,
                                            tombstones: tombstones.isEmpty ? nil : tombstones, vault: vault,
                                            prefsUpdated: prefsUpdated == .distantPast ? nil : prefsUpdated))
        } catch { reportSaveFailure(error); return }
        if data == lastWritten || data == (try? Data(contentsOf: fileURL)) {
            lastWritten = data
            knownModDate = modDate()
            return
        }
        if !backedUp, FileManager.default.fileExists(atPath: fileURL.path) {
            // one copy per session, in case something goes wrong
            try? FileManager.default.removeItem(at: backupURL)
            try? FileManager.default.copyItem(at: fileURL, to: backupURL)
            backedUp = true
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            lastWritten = data
            knownModDate = modDate()
            saveFailed = false
        } catch { reportSaveFailure(error) }
    }

    /// Warns once, until a save works again.
    private func reportSaveFailure(_ error: Error) {
        NSLog("Stickling: save failed: \(error)")
        guard !saveFailed else { return }
        saveFailed = true
        warn(L("Stickling couldn't save your notes."),
             L("Your latest changes are not on disk yet: don't quit. Free some space or check the folder %@. Stickling keeps trying.", directory.path)
                 + "\n\n" + error.localizedDescription)
    }

    /// With iCloud the backup stays on this Mac; otherwise it sits next to the data file.
    var backupURL: URL {
        let dir = usesICloud ? Self.localDirectory : directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("stickling.backup.json")
    }

    /// Replaces the backup with the current (encrypted) state: called when a note gets protected,
    /// so its old plain text doesn't survive in the backup until the next launch.
    func rewriteBackup() {
        saveNow(skipMerge: true)
        try? FileManager.default.removeItem(at: backupURL)
        try? FileManager.default.copyItem(at: fileURL, to: backupURL)
        backedUp = true
    }

    /// Moves the storage (e.g. to iCloud Drive). If notes are already there, they are merged.
    func moveData(to newDirectory: URL) {
        NotesManager.shared.flushAll()
        saveNow(skipMerge: true)
        directory = newDirectory
        try? FileManager.default.createDirectory(at: newDirectory, withIntermediateDirectories: true)
        knownModDate = nil
        lastWritten = nil
        if FileManager.default.fileExists(atPath: fileURL.path) {
            if usesICloud { prefsUpdated = .distantPast }   // joining a shared folder: its settings win
            mergeFromDisk()
        }
        saveNow(skipMerge: true)
        UserDefaults.standard.set(newDirectory.path, forKey: Self.locationKey)
    }

    // MARK: Note access

    func index(_ id: UUID) -> Int? { notes.firstIndex { $0.id == id } }
    func note(_ id: UUID) -> Note? { index(id).map { notes[$0] } }

    func update(_ id: UUID, _ body: (inout Note) -> Void) {
        guard let i = index(id) else { return }
        var n = notes[i]
        body(&n)
        guard n != notes[i] else { return }
        var probe = notes[i]
        probe.takeState(from: n)
        if probe != notes[i], n.updated == notes[i].updated { n.updated = Date() }
        notes[i] = n
    }

    func delete(_ id: UUID) {
        tombstones[id] = Date()
        notes.removeAll { $0.id == id }
    }

    func theme(_ id: UUID?) -> Theme? { themes.first { $0.id == id } }

    func styleForNewNote() -> NoteStyle {
        if settings.randomTheme, let t = themes.randomElement() { return t.style }
        return theme(settings.defaultThemeID)?.style ?? themes.first?.style ?? NoteStyle()
    }

    @discardableResult
    func saveTheme(named name: String, style: NoteStyle) -> Theme {
        let t = Theme(name: name.isEmpty ? L("Theme %ld", themes.count + 1) : name, style: style)
        themes.append(t)
        return t
    }
}
