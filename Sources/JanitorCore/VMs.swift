import Foundation

/// Disks of virtual machines: Colima disks whose machine was deleted, and Tart machines
/// and images nobody ran for `vmUnusedDays`.
enum VMJanitor {
    private static func dirs(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
            .map { path + "/" + $0 }.filter(FS.isDirectory)
    }

    /// How long the disk of a deleted machine stays, in case the machine comes back.
    static let orphanDays = 2.0

    /// `colima delete` leaves the disk of the machine it deletes in `_disks`, under the
    /// machine's name, unless told `--data`. Not so in Lima, where any machine can use a
    /// disk of any name.
    static func orphanDisks(colimaHome: String) -> [String] {
        let lima = colimaHome + "/_lima"
        return dirs(lima + "/_disks").filter { disk in
            !FS.exists(lima + "/" + (disk as NSString).lastPathComponent) && !FS.exists(disk + "/in_use_by")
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

    /// By its disk, and by the access time Tart sets on the folder of a machine or image it uses.
    static func lastRun(_ dir: String) -> Date? {
        guard let disk = ["datadisk", "disk.img"].compactMap({ FS.lastUsed(dir + "/" + $0) }).max(),
              let st = FS.lstatInfo(dir) else { return nil }
        return max(disk, Date(timeIntervalSince1970: TimeInterval(st.st_atimespec.tv_sec)))
    }

    static func plan(_ cfg: Config, guards: Guards, now: Date, skips: inout [Skip]) -> [Action] {
        let found = orphanDisks(colimaHome: FS.canonical(cfg.colimaHome)).map { ($0, "its machine was deleted; ", orphanDays) }
            + tartMachines(FS.canonical(cfg.tartHome)).map { ($0, "", cfg.vmUnusedDays) }
        return found.compactMap { dir, why, idle -> Action? in
            guard let last = lastRun(dir), last <= now.addingTimeInterval(-idle * 86400) else { return nil }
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
