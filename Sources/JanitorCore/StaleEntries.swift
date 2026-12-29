import Foundation

/// Folders that only grow: their old entries go, the folder stays.
enum StaleJanitor {
    enum Rule: Equatable {
        /// Entries not modified for this many days.
        case idle(Double)
        /// The oldest entries, until the folder fits this many GB.
        case cap(Double)
    }

    struct Entry {
        var path: String
        var bytes: Int64
        var modified: Date
    }

    /// An entry this new may still be being written, whatever the cap says.
    static let minAge: TimeInterval = 86400

    /// rustc's caches in a Cargo target folder: `<profile>/incremental` and
    /// `<triple>/<profile>/incremental`. A crate it recompiles gets a new entry; one it
    /// does not only compiles slower the next time.
    static func incrementalFolders(in target: String) -> [String] {
        func dirs(_ path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
                .map { path + "/" + $0 }.filter(FS.isDirectory)
        }
        let profiles = dirs(target)
        return (profiles + profiles.flatMap(dirs)).map { $0 + "/incremental" }.filter(FS.isDirectory)
    }

    static func isCargoTarget(_ path: String) -> Bool {
        HomeScan.isTaggedCache(path) || FS.exists((path as NSString).deletingLastPathComponent + "/Cargo.toml")
    }

    /// The Cargo target folder an `incremental` folder sits in, or nil.
    static func cargoTarget(of incremental: String) -> String? {
        guard (incremental as NSString).lastPathComponent == "incremental" else { return nil }
        let profile = (incremental as NSString).deletingLastPathComponent
        let up = (profile as NSString).deletingLastPathComponent
        return [up, (up as NSString).deletingLastPathComponent].first(where: isCargoTarget)
    }

    /// `~` is the home folder; a final `/*` means every folder in there.
    static func expand(_ pattern: String) -> [String] {
        let path = pattern.hasPrefix("~/") ? Paths.home.path + pattern.dropFirst() : pattern
        guard path.hasSuffix("/*") else { return [FS.canonical(FS.normalize(path))].filter(FS.isDirectory) }
        let dir = FS.canonical(FS.normalize(String(path.dropLast(2))))
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
            .map { dir + "/" + $0 }.filter(FS.isDirectory)
    }

    static func folders(_ cfg: Config, cargoTargets: [String]) -> [(path: String, rule: Rule)] {
        let configured = cfg.cacheCapsGB.map { ($0.key, Rule.cap($0.value)) } + cfg.expiringFolders.map { ($0.key, Rule.idle($0.value)) }
        // Cargo tags `target/<triple>` as well, so a folder can be reached twice.
        return Set(cargoTargets.flatMap(incrementalFolders)).sorted().map { ($0, .idle(cfg.incrementalIdleDays)) }
            + configured.sorted { $0.0 < $1.0 }.flatMap { pattern, rule in expand(pattern).map { ($0, rule) } }
    }

    static func entries(_ folder: String) -> [Entry] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted().compactMap { name in
            let path = folder + "/" + name
            guard name != ".DS_Store", !FS.isSymlink(path), let use = FS.usage(path) else { return nil }
            return Entry(path: path, bytes: use.bytes, modified: use.newest)
        }
    }

    static func stale(_ entries: [Entry], _ rule: Rule, now: Date) -> [Entry] {
        switch rule {
        case .idle(let days):
            return entries.filter { $0.modified <= now.addingTimeInterval(-days * 86400) }
        case .cap(let gb):
            var over = entries.reduce(0) { $0 + $1.bytes } - Int64(gb * 1e9)
            return entries.sorted { $0.modified < $1.modified }.filter { e in
                guard over > 0, e.modified <= now.addingTimeInterval(-minAge) else { return false }
                over -= e.bytes
                return true
            }
        }
    }

    /// The entries of `folder` that go now; anything kept or in use stays.
    static func removable(_ folder: String, _ rule: Rule, _ cfg: Config, guards: Guards, now: Date) -> (stale: [Entry], total: Int) {
        // A build reads the checkouts of its dependencies file by file, and reading leaves no trace.
        if folder.contains("/.cargo/"), guards.isRunning("cargo") { return ([], 0) }
        let all = entries(folder)
        let commands = guards.commands.filter { $0.contains(folder + "/") }
        return (stale(all, rule, now: now).filter { e in
            !cfg.isKept(e.path) && guards.veto(e.path) == nil && !commands.contains { $0.contains(e.path + "/") }
        }, all.count)
    }

    static func plan(_ cfg: Config, guards: Guards, now: Date, folders: [(path: String, rule: Rule)],
                     skips: inout [Skip]) -> [Action] {
        folders.compactMap { folder, rule -> Action? in
            let (old, total) = removable(folder, rule, cfg, guards: guards, now: now)
            // Under a pinned folder every entry is kept, which leaves nothing to say so.
            if cfg.keep.contains(where: { folder == FS.canonical(FS.normalize($0)) }) {
                skips.append(Skip(category: .stale, target: folder, reason: "kept", kept: true))
            }
            guard !old.isEmpty else { return nil }
            let why: String
            switch rule {
            case .idle(let days): why = "untouched for over \(days.formatted()) days"
            case .cap(let gb): why = "the oldest, to fit \(gb.formatted()) GB"
            }
            return Action(category: .stale, target: folder, reason: "\(old.count) of \(total) entries, \(why)",
                          bytes: old.reduce(0) { $0 + $1.bytes }, status: .planned)
        }
    }

    static func execute(_ a: Action, _ rule: Rule, _ cfg: Config, guards: Guards, now: Date) -> Action {
        var a = a
        var errors: [String] = []
        a.bytes = 0
        for e in removable(a.target, rule, cfg, guards: guards, now: now).stale {
            do {
                try FS.remove(e.path)
                a.bytes += e.bytes
            } catch {
                errors.append("\(error)")
            }
        }
        a.status = errors.isEmpty ? .removed : .failed
        a.error = errors.isEmpty ? nil : errors.prefix(3).joined(separator: "; ")
        return a
    }
}
