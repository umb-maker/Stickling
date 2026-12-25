import AppKit
import ServiceManagement

let args = CommandLine.arguments

// Headless check of the move from the old name, on copies in a scratch folder:
//   Stickling --migration-selftest /tmp/x
if let i = args.firstIndex(of: "--migration-selftest"), i + 1 < args.count {
    MainActor.assumeIsolated {
        let root = URL(fileURLWithPath: args[i + 1], isDirectory: true), fm = FileManager.default
        func check(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { exit(1) } }
        let support = root.appendingPathComponent("Support"), cloud = root.appendingPathComponent("CloudDocs")
        let oldLocal = support.appendingPathComponent("Foglietti"), oldCloud = cloud.appendingPathComponent("Foglietti")
        let newLocal = support.appendingPathComponent("Stickling"), newCloud = cloud.appendingPathComponent("Stickling")
        for d in [oldLocal, oldCloud] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try? Data("local".utf8).write(to: oldLocal.appendingPathComponent("foglietti.json"))
        try? Data("local backup".utf8).write(to: oldLocal.appendingPathComponent("foglietti.backup.json"))
        try? Data("cloud".utf8).write(to: oldCloud.appendingPathComponent("foglietti.json"))
        let suite = "com.umbertocaputo.stickling.migration-selftest"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        let old: [String: Any] = ["dataDirectory": oldCloud.path, "welcomeShown": true, "recentEmoji": ["😀"]]
        LegacyMigration.runIfNeeded(defaults: d, test: true, support: support, local: newLocal, iCloudRoot: cloud, oldPreferences: old)
        let read = { (u: URL) in (try? String(contentsOf: u, encoding: .utf8)) ?? "" }
        check(read(newLocal.appendingPathComponent("stickling.json")) == "local", "local notes copied to the new name")
        check(read(newLocal.appendingPathComponent("stickling.backup.json")) == "local backup", "local backup copied")
        check(read(newCloud.appendingPathComponent("stickling.json")) == "cloud", "iCloud Drive notes copied")
        check(d.string(forKey: "dataDirectory") == newCloud.path, "iCloud Drive location points to the new folder")
        check(fm.fileExists(atPath: oldLocal.appendingPathComponent("foglietti.json").path), "old files are left in place")
        check(d.stringArray(forKey: "recentEmoji") == ["😀"], "preferences carried over")
        check(!d.bool(forKey: "welcomeShown"), "welcome window shows again for permissions")
        check(d.bool(forKey: LegacyMigration.migratedKey), "welcome window knows about the rename")
        try? Data("changed".utf8).write(to: newLocal.appendingPathComponent("stickling.json"))
        d.set(false, forKey: "legacyMigrationDone")
        LegacyMigration.runIfNeeded(defaults: d, test: true, support: support, local: newLocal, iCloudRoot: cloud, oldPreferences: old)
        check(read(newLocal.appendingPathComponent("stickling.json")) == "changed", "a second run never overwrites newer notes")
        d.removePersistentDomain(forName: suite)
        exit(0)
    }
}

// first launch after the rename: bring notes and preferences over from the old name
MainActor.assumeIsolated { LegacyMigration.runIfNeeded() }

// Try the assistant from the terminal (read-only unless the question asks to create something):
// Stickling --ask "question"
if let i = args.firstIndex(of: "--ask"), i + 1 < args.count, #available(macOS 26.0, *) {
    let q = args[i + 1]
    let done = DispatchSemaphore(value: 0)
    Task { @MainActor in
        do { print(try await AIEngine.ask(q)) } catch { print(AIAvailability.message(for: error)) }
        NoteStore.shared.saveNow()
        done.signal()
    }
    while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    exit(0)
}

// Login-item status (for checks from the terminal):  Stickling --login-status
if args.contains("--login-status") {
    let st = SMAppService.mainApp.status
    print(["notRegistered", "enabled", "requiresApproval", "notFound"][min(st.rawValue, 3)])
    exit(0)
}

// Headless check of protected-note encryption, only on a separate data folder:
//   Stickling --data-dir /tmp/x --vault-selftest
if args.contains("--vault-selftest"), args.contains("--data-dir") {
    MainActor.assumeIsolated {
        let store = NoteStore.shared, vault = Vault.shared
        func check(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { exit(1) } }
        let secret = "Bank PIN 4711 — top secret"
        var n = Note()
        n.setText(NSAttributedString(string: secret))
        store.notes = [n]
        store.saveNow(skipMerge: true)
        // a session backup taken while the note was still in plain text
        try? FileManager.default.copyItem(at: store.fileURL, to: store.backupURL)
        try! vault.setUp(password: "correct horse", useTouchID: nil)
        store.update(n.id) { try? $0.protect() }
        store.rewriteBackup()
        let backup = (try? String(contentsOf: store.backupURL, encoding: .utf8)) ?? ""
        check(!backup.contains("4711"), "backup no longer holds the plain text after protecting")
        let file = (try? String(contentsOf: store.fileURL, encoding: .utf8)) ?? ""
        check(!file.contains("4711") && !file.contains("top secret"), "secret text is not in the data file")
        check(store.note(n.id)?.plainText == "" && store.note(n.id)?.isProtected == true, "note keeps no plain text")
        vault.lock()
        check(store.note(n.id)?.readable == nil, "locked note can't be read")
        check(!vault.unlock(password: "wrong"), "wrong password is rejected")
        let realVault = store.vault
        store.vault?.rounds = 5
        check(!vault.unlock(password: "correct horse"), "tampered vault data is rejected")
        store.vault = realVault
        check(vault.unlock(password: "correct horse"), "right password unlocks")
        check(store.note(n.id)?.readable?.plainText == secret, "unlocked note reads back intact")
        // another Mac writes an older, unprotected copy with a newer date: protection must win
        store.saveNow(skipMerge: true)
        if var json = try? JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any],
           var notes = json["notes"] as? [[String: Any]] {
            notes[0]["cipher"] = nil
            notes[0]["plainText"] = secret
            notes[0]["modified"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
            json["notes"] = notes
            Thread.sleep(forTimeInterval: 1.1)   // a different modification date on disk
            try? JSONSerialization.data(withJSONObject: json).write(to: store.fileURL)
            store.checkForExternalChanges()
        }
        check(store.note(n.id)?.isProtected == true, "an unprotected copy from another Mac doesn't replace the protected note")
        store.update(n.id) { try? $0.removeProtection() }
        check(store.note(n.id)?.plainText == secret && store.note(n.id)?.isProtected == false, "removing protection restores the text")
        exit(0)
    }
}

// Headless check of the bugs fixed in 1.6.1 (data loss, sync between Macs), only on a separate data folder:
//   Stickling --data-dir /tmp/x --regression-selftest
if args.contains("--regression-selftest"), let i = args.firstIndex(of: "--data-dir"), i + 1 < args.count {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.accessory)
        let root = URL(fileURLWithPath: args[i + 1], isDirectory: true).appendingPathComponent("regression-\(UUID().uuidString)"), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = NoteStore.shared, vault = Vault.shared
        var failed = false
        func check(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { failed = true } }
        func pause(_ s: Double = 0.02) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func note(_ text: String, _ configure: (inout Note) -> Void = { _ in }) -> Note {
            var n = Note()
            n.modified = Date(timeIntervalSinceNow: -1000)
            n.setText(NSAttributedString(string: text, attributes: n.style.typingAttributes))
            configure(&n)
            return n
        }

        // damaged and unreadable files
        let damaged = root.appendingPathComponent("damaged")
        let first = NoteStore(directory: damaged)
        first.notes = [note("precious")]
        first.rewriteBackup()
        try! Data("{broken".utf8).write(to: first.fileURL)
        let second = NoteStore(directory: damaged)
        check(second.notes.first?.plainText == "precious" && second.damagedFileMessage != nil, "a damaged file is replaced by the backup")
        second.notes.append(note("new"))
        second.saveNow()
        check((try? String(contentsOf: second.backupURL, encoding: .utf8))?.contains("precious") == true, "the good backup survives a damaged file")

        try! fm.setAttributes([.posixPermissions: 0], ofItemAtPath: second.fileURL.path)
        let offline = NoteStore(directory: damaged)
        var warnings = 0
        offline.warn = { _, _ in warnings += 1 }
        offline.notes = [note("typed meanwhile")]
        offline.saveNow(); offline.saveNow()
        check(offline.unreadable && warnings == 1, "a file that can't be read is reported once")
        try! fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: second.fileURL.path)
        offline.checkForExternalChanges()
        check(Set(NoteStore(directory: damaged).notes.map(\.plainText)) == ["precious", "new", "typed meanwhile"], "and is merged, not overwritten, when it is back")

        let full = NoteStore(directory: root.appendingPathComponent("full"))
        warnings = 0
        full.warn = { _, _ in warnings += 1 }
        try! fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: full.directory.path)
        full.notes = [note("a")]; full.saveNow(); full.saveNow()
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: full.directory.path)
        check(warnings == 1, "a failed save is reported once")
        full.checkForExternalChanges()
        check(NoteStore(directory: full.directory).notes.count == 1, "and tried again until it works")

        // two Macs on the same file; dates on disk have a resolution of one second
        let shared = root.appendingPathComponent("shared"), n = note("text")
        let a = NoteStore(directory: shared)
        a.notes = [n]
        a.saveNow()
        let b = NoteStore(directory: shared)
        let tomorrow = Date(timeIntervalSinceNow: 86_400)
        a.update(n.id) { $0.reminder = tomorrow; $0.archived = true }
        b.update(n.id) { $0.setText(NSAttributedString(string: "typed on B")); $0.modified = Date(timeIntervalSinceNow: 5) }
        a.saveNow(); pause(); b.saveNow(); pause(); a.checkForExternalChanges()
        for (s, name) in [(a, "first"), (b, "second")] {
            let m = s.note(n.id)!
            check(m.plainText == "typed on B" && m.reminder != nil && m.archived, "text and reminder changed on different Macs both reach the \(name)")
        }
        a.settings.trashDays = 99
        a.saveNow(); pause(); b.checkForExternalChanges()
        check(b.settings.trashDays == 99, "settings reach the other Mac")
        pause(1.1); b.settings.trashDays = 50
        pause(); try! fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 9)], ofItemAtPath: a.fileURL.path)
        b.saveNow()
        check(b.settings.trashDays == 50, "a newer setting isn't lost to an older one")

        // a note window: dates, restyling, undo, screens, AI
        let list = note("☐ Milk") { $0.frame = CGRect(x: 60_000, y: 60_000, width: 260, height: 240) }
        store.notes = [list]
        let c = NoteWindowController(note: list), tv = c.textView
        c.flush(); c.flush()
        check(store.note(list.id)!.modified == list.modified, "a note with a checkbox keeps its date when nothing changed")
        c.show(focus: false); pause(0.1)
        check(NSScreen.screens.isEmpty || NSScreen.screens.contains { $0.frame.intersects(c.window!.frame) }, "a note from a missing monitor opens on screen")
        check(store.note(list.id)!.frame == list.frame, "and keeps its saved position")
        store.update(list.id) { $0.style.fontSize = 20 }
        c.apply(store.note(list.id)!); c.flush()
        check(store.note(list.id)!.modified == list.modified && store.note(list.id)!.content != list.content, "restyling saves the text without moving its date")
        let r = tv.layoutManager!.boundingRect(forGlyphRange: NSRange(location: 0, length: 1), in: tv.textContainer!)
        let p = tv.convert(NSPoint(x: r.midX + tv.textContainerOrigin.x, y: r.midY + tv.textContainerOrigin.y), to: nil)
        tv.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: c.window!.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        pause()
        check(tv.string == "☑ Milk", "a click ticks the checkbox")
        tv.undoManager?.undo()
        check(tv.string == "☐ Milk", "undo unticks it")
        c.flush()
        check(store.note(list.id)!.modified > list.modified, "a real edit moves the date")
        tv.string = String(repeating: "x", count: 50) + "TAIL"
        c.aiRead = NoteWindowController.readable(tv.string as NSString, NSRange(location: 0, length: 54), limit: 50)
        c.applyAI("short", replace: true)
        check(tv.string == "shortTAIL", "the AI replaces only the part it read")
        c.window?.orderOut(nil)

        // master password changed on another Mac while this one is unlocked
        try! vault.setUp(password: "password-old", useTouchID: nil)
        let oldInfo = store.vault!
        try! vault.changePassword(old: "password-old", new: "password-new")
        let newInfo = store.vault!
        store.vault = oldInfo
        vault.unlock(password: "password-old")
        var secret = note("secret")
        try! secret.protect()
        store.notes = [secret]
        store.saveNow(skipMerge: true)
        var json = try! JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as! [String: Any]
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        var changed = newInfo
        changed.updated = Date(timeIntervalSinceNow: 60)
        json["vault"] = try! JSONSerialization.jsonObject(with: enc.encode(changed))
        try! JSONSerialization.data(withJSONObject: json).write(to: store.fileURL)
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 9)], ofItemAtPath: store.fileURL.path)
        store.checkForExternalChanges()
        check(!vault.isUnlocked, "a password changed on another Mac locks the notes here")
        check(vault.unlock(password: "password-new") && store.note(secret.id)?.readable?.plainText == "secret", "text saved with the old password opens with the new one")
        vault.lock()
        try? fm.removeItem(at: root)
        exit(failed ? 1 : 0)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
