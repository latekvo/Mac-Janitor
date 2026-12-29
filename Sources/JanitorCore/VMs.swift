import Foundation

/// Disks of virtual machines: Colima and Lima disks whose machine was deleted, and Tart
/// machines and images nobody ran for `vmUnusedDays`.
enum VMJanitor {
    private static func dirs(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
            .map { path + "/" + $0 }.filter(FS.isDirectory)
    }

    /// `colima delete` leaves the disk of the machine it deletes in `_disks`, under the
    /// machine's name, unless told `--data`.
    static func orphanDisks(limaHome: String) -> [String] {
        dirs(limaHome + "/_disks").filter { disk in
            !FS.exists(limaHome + "/" + (disk as NSString).lastPathComponent) && !FS.exists(disk + "/in_use_by")
        }
    }

    /// Machines, and the pulled images they are cloned from.
    static func tartMachines(_ home: String) -> [String] {
        var images: [String] = []
        FS.walk(home + "/cache/OCIs") { path, name, st, _ in
            guard st.st_mode & S_IFMT == S_IFDIR, name.hasPrefix("sha256:") else { return true }
            images.append(path)
            return false
        }
        return dirs(home + "/vms") + images.sorted()
    }

    /// When the machine last ran, by its disk: listing machines reads their other files.
    static func lastRun(_ dir: String) -> Date? {
        ["datadisk", "disk.img"].compactMap { FS.lastUsed(dir + "/" + $0) }.max()
    }

    static func plan(_ cfg: Config, guards: Guards, now: Date, skips: inout [Skip]) -> [Action] {
        let cutoff = now.addingTimeInterval(-cfg.vmUnusedDays * 86400)
        let found = cfg.limaHomes.map(FS.canonical).flatMap(orphanDisks).map { ($0, "its machine was deleted; ") }
            + tartMachines(FS.canonical(cfg.tartHome)).map { ($0, "") }
        return found.compactMap { dir, why -> Action? in
            guard let last = lastRun(dir), last <= cutoff else { return nil }
            return planPath(.vm, dir, reason: "\(why)unused for \(days(last, now)) days", cfg: cfg, guards: guards, skips: &skips)
        }
    }

    static func execute(_ a: Action) -> Action {
        let done = removePath(a)
        guard done.status == .removed else { return done }
        let parent = (a.target as NSString).deletingLastPathComponent
        let name = (a.target as NSString).lastPathComponent
        if (parent as NSString).lastPathComponent == "_disks" {
            // Colima's note that the disk is formatted; a new machine of that name must format its own.
            let colima = ((parent as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            let note = "\(colima)/_store/\(name).json"
            if FS.exists(note) { try? FS.remove(note) }
        } else {
            // A tag is a symlink to the image it names.
            for tag in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
            where FS.linkTarget(parent + "/" + tag) == a.target { try? FS.remove(parent + "/" + tag) }
        }
        return done
    }
}
