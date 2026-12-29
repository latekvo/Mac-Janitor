import Foundation

public enum FS {
    static func lstatInfo(_ path: String) -> stat? {
        var st = stat()
        return lstat(path, &st) == 0 ? st : nil
    }

    static func mtime(_ st: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }

    /// When the inode last changed, renames included.
    static func ctime(_ st: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(st.st_ctimespec.tv_sec))
    }

    public static func exists(_ path: String) -> Bool { lstatInfo(path) != nil }

    /// Symlink-free absolute spelling, so paths from git and from directory
    /// listings compare equal (`/var` vs `/private/var`). Unchanged if missing.
    public static func canonical(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }

    public static func isSymlink(_ path: String) -> Bool {
        guard let st = lstatInfo(path) else { return false }
        return st.st_mode & S_IFMT == S_IFLNK
    }

    public static func isDirectory(_ path: String) -> Bool {
        guard let st = lstatInfo(path) else { return false }
        return st.st_mode & S_IFMT == S_IFDIR
    }

    /// Depth-first walk that never follows symlinks. `visit` returns false to
    /// skip a directory's contents; `stop` set to true ends the walk. Paths in
    /// `skipping` are not even stat'ed.
    static func walk(_ root: String, skipping: Set<String> = [],
                     _ visit: (_ path: String, _ name: String, _ st: stat, _ stop: inout Bool) -> Bool) {
        var stack = [root]
        var stop = false
        while let dir = stack.popLast(), !stop {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in names {
                let path = dir + "/" + name
                guard !skipping.contains(path), let st = lstatInfo(path) else { continue }
                let descend = visit(path, name, st, &stop)
                if stop { return }
                if descend && st.st_mode & S_IFMT == S_IFDIR { stack.append(path) }
            }
        }
    }

    /// Where every volume is mounted, read from the kernel's cached list (no mount is asked).
    static func mountPoints() -> Set<String> {
        var list: UnsafeMutablePointer<statfs>?
        let n = Int(getmntinfo(&list, MNT_NOWAIT))
        guard n > 0, let list else { return [] }
        return Set((0..<n).map { i in
            withUnsafeBytes(of: list[i].f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        })
    }

    /// Newest modification time of `root` and everything under it. With
    /// `newerThan`, returns as soon as one entry beats it, which is all a threshold check needs.
    public static func newestMTime(_ root: String, newerThan cutoff: Date? = nil) -> Date? {
        guard let rootSt = lstatInfo(root) else { return nil }
        var newest = mtime(rootSt)
        if let cutoff, newest > cutoff { return newest }
        walk(root) { _, _, st, stop in
            let m = mtime(st)
            if m > newest { newest = m }
            if let cutoff, m > cutoff { stop = true }
            return true
        }
        return newest
    }

    /// Like `newestMTime`, but a file read also counts. Directory access times are
    /// ignored: listing one, as this walk does, sets them.
    public static func lastUsed(_ root: String, newerThan cutoff: Date? = nil) -> Date? {
        func used(_ st: stat) -> Date {
            guard st.st_mode & S_IFMT != S_IFDIR else { return mtime(st) }
            return max(mtime(st), Date(timeIntervalSince1970: TimeInterval(st.st_atimespec.tv_sec)))
        }
        guard let rootSt = lstatInfo(root) else { return nil }
        var newest = used(rootSt)
        if let cutoff, newest > cutoff { return newest }
        walk(root) { _, _, st, stop in
            newest = max(newest, used(st))
            if let cutoff, newest > cutoff { stop = true }
            return true
        }
        return newest
    }

    /// Allocated bytes under `root`, counting each hard-linked inode once.
    /// Stops at mount points: another volume's bytes are not freed with `root`.
    public static func allocatedSize(_ root: String) -> Int64 { usage(root)?.bytes ?? 0 }

    /// `allocatedSize` and `newestMTime` in one walk.
    static func usage(_ root: String) -> (bytes: Int64, newest: Date)? {
        guard let rootSt = lstatInfo(root) else { return nil }
        var total = Int64(rootSt.st_blocks) * 512
        var newest = mtime(rootSt)
        if rootSt.st_mode & S_IFMT != S_IFDIR { return (total, newest) }
        var seen = Set<UInt64>()
        walk(root, skipping: mountPoints()) { _, _, st, _ in
            newest = max(newest, mtime(st))
            if st.st_nlink > 1 && st.st_mode & S_IFMT != S_IFDIR {
                if !seen.insert(st.st_ino).inserted { return true }
            }
            total += Int64(st.st_blocks) * 512
            return true
        }
        return (total, newest)
    }

    /// Resolves `.` and `..` without touching the disk. Unlike
    /// `NSString.standardizingPath` it keeps `/private`, which that strips from `/private/tmp`.
    public static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for c in path.split(separator: "/") {
            if c == "." { continue }
            if c == ".." { _ = parts.popLast(); continue }
            parts.append(c)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Absolute target of a symlink, one hop: a relative target is resolved against
    /// the link's canonical directory, but a link to a link is not followed.
    public static func linkTarget(_ path: String) -> String? {
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
        let abs = dest.hasPrefix("/") ? dest : canonical((path as NSString).deletingLastPathComponent) + "/" + dest
        let target = normalize(abs)
        return canonical((target as NSString).deletingLastPathComponent) + "/" + (target as NSString).lastPathComponent
    }

    /// Removed paths wait here for `purge`. Unlinking a tree costs a metadata update per
    /// file, minutes for a big one; renaming it here, on the same volume, is one.
    static var purgeDir = Paths.support.appendingPathComponent("purge").path

    /// While set, `remove` renames into `purgeDir` and leaves the unlinking to `purge`.
    public static var deferRemoval = false

    /// Removes a file, symlink (not its target) or directory tree.
    public static func remove(_ path: String) throws {
        try Safety.check(path)
        if deferRemoval {
            try? FileManager.default.createDirectory(atPath: purgeDir, withIntermediateDirectories: true)
            // Fails across volumes, among others; then it is removed in place.
            if rename(path, purgeDir + "/" + UUID().uuidString) == 0 { return }
        }
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            // Read-only entries (some package caches) defeat removeItem; rm copes.
            let r = Shell.run(["/bin/rm", "-rf", "--", path], timeout: 1800)
            if !r.ok || exists(path) { throw JanitorError("could not remove \(path): \(r.stderr)") }
        }
    }
}

extension FS {
    /// Unlinks what `remove` deferred. Detached, it outlives this process and inherits
    /// none of its descriptors: not the run lock, nor the stdout a caller reads to EOF.
    public static func purge(detached: Bool) {
        let entries = ((try? FileManager.default.contentsOfDirectory(atPath: purgeDir)) ?? []).map { purgeDir + "/" + $0 }
        guard !entries.isEmpty else { return }
        guard detached else {
            Shell.run(["/bin/rm", "-rf", "--"] + entries, timeout: 3600)
            return
        }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        for fd: Int32 in 0...2 { posix_spawn_file_actions_addopen(&files, fd, "/dev/null", O_RDWR, 0) }
        let argv = (["/bin/rm", "-rf", "--"] + entries).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid = pid_t()
        if posix_spawn(&pid, "/bin/rm", &files, &attr, argv, environ) != 0 {
            Shell.run(["/bin/rm", "-rf", "--"] + entries, timeout: 3600)
        }
    }
}

public struct JanitorError: Error, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Last line of defence: refuses paths whose removal could be catastrophic,
/// whatever rule produced them.
public enum Safety {
    public static var protectedPaths: [String] = []

    public static func check(_ raw: String) throws {
        let path = FS.normalize(raw)
        let home = Paths.home.path
        guard path.hasPrefix("/"), path.split(separator: "/").count >= 3 else {
            throw JanitorError("refusing to remove shallow path \(path)")
        }
        for p in [home, home + "/dev", home + "/dev/engineering", "/private/tmp", "/tmp"] + protectedPaths {
            if path == p || p.hasPrefix(path + "/") {
                throw JanitorError("refusing to remove \(path): it is or contains \(p)")
            }
        }
    }
}
