import XCTest
@testable import JanitorCore

/// Growing folders, VM disks and Cargo targets against a scratch tree.
final class StaleAndVMTests: XCTestCase {
    var root = ""
    let none = Guards(openPaths: [], launchAgentStrings: [])
    let tag = "Signature: 8a477f597d28d172789f06886806bc55\n# made by cargo"

    override func setUpWithError() throws {
        root = FS.canonical(FileManager.default.temporaryDirectory.path) + "/janitor-stale-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        Safety.protectedPaths = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    func make(_ path: String, _ text: String = "x", bytes: Int = 0, days: Double = 0) throws -> String {
        let full = root + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try (bytes > 0 ? Data(count: bytes) : Data(text.utf8)).write(to: URL(fileURLWithPath: full))
        if days > 0 { backdate(full, days: days) }
        return full
    }

    /// Sets access and modification times of `path` and everything under it.
    func backdate(_ path: String, days: Double) {
        let t = time_t(Date().addingTimeInterval(-days * 86400).timeIntervalSince1970)
        var times = [timeval(tv_sec: t, tv_usec: 0), timeval(tv_sec: t, tv_usec: 0)]
        FS.walk(path) { p, _, _, _ in lutimes(p, &times); return true }
        lutimes(path, &times)
    }

    func left(_ dir: String) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: root + "/" + dir)) ?? [])
    }

    func testOnlyStaleIncrementalCachesOfABusyTargetGo() throws {
        try make("app/Cargo.toml")
        try make("app/target/CACHEDIR.TAG", tag)
        for profile in ["debug", "wasm32-unknown-unknown/debug"] {
            try make("app/target/\(profile)/incremental/old-1/s-a/dep-graph.bin")
            try make("app/target/\(profile)/incremental/new-1/s-b/dep-graph.bin")
            try make("app/target/\(profile)/deps/libold.rlib")
            backdate(root + "/app/target/\(profile)/incremental/old-1", days: 3)
            backdate(root + "/app/target/\(profile)/deps", days: 3)
        }
        let cfg = Config()
        let folders = StaleJanitor.folders(cfg, cargoTargets: [root + "/app/target"]).filter { $0.path.hasPrefix(root) }
        XCTAssertEqual(folders.map(\.path), ["debug", "wasm32-unknown-unknown/debug"].map { root + "/app/target/\($0)/incremental" })
        XCTAssertEqual(StaleJanitor.cargoTarget(of: folders[1].path), root + "/app/target")
        var skips: [Skip] = []
        let plan = StaleJanitor.plan(cfg, guards: none, now: Date(), folders: folders, skips: &skips)
        XCTAssertEqual(plan.map(\.reason), Array(repeating: "1 of 2 entries, untouched for over 2 days", count: 2))
        for (a, f) in zip(plan, folders) {
            XCTAssertEqual(StaleJanitor.execute(a, f.rule, cfg, guards: none, now: Date()).status, .removed)
        }
        XCTAssertEqual(left("app/target/debug/incremental"), ["new-1"])
        XCTAssertEqual(left("app/target/debug/deps"), ["libold.rlib"])
    }

    func testCapRemovesTheOldestUntilTheFolderFitsButNothingFresh() throws {
        for (name, days) in [("a", 9.0), ("b", 5), ("c", 3), ("d", 0)] { try make("cache/\(name)", bytes: 4_000_000, days: days) }
        let entries = StaleJanitor.entries(root + "/cache")
        XCTAssertEqual(StaleJanitor.stale(entries, .cap(0.0095), now: Date()).map(\.path), ["a", "b"].map { root + "/cache/" + $0 })
        XCTAssertEqual(StaleJanitor.stale(entries, .cap(1), now: Date()).count, 0)
        // `d` alone is over this cap, and may still be being written.
        XCTAssertEqual(StaleJanitor.stale(entries, .cap(0.001), now: Date()).count, 3)
    }

    func testExpiringFolderLeavesKeptAndOpenEntries() throws {
        for name in ["gone", "pinned", "open"] {
            try make("runs/\(name)/video.mkv")
            backdate(root + "/runs/\(name)", days: 8)
        }
        try make("runs/recent/video.mkv")
        var cfg = Config()
        cfg.cacheCapsGB = [:]
        cfg.expiringFolders = [root + "/ru*": 1, root + "/runs": 7, root + "/missing": 7]
        cfg.keep = [root + "/runs/pinned"]
        let guards = Guards(openPaths: [root + "/runs/open/video.mkv"], launchAgentStrings: [])
        let folders = StaleJanitor.folders(cfg, cargoTargets: [])
        XCTAssertEqual(folders.map(\.path), [root + "/runs"])
        var skips: [Skip] = []
        let plan = StaleJanitor.plan(cfg, guards: guards, now: Date(), folders: folders, skips: &skips)
        XCTAssertEqual(plan.map(\.reason), ["1 of 4 entries, untouched for over 7 days"])
        let done = StaleJanitor.execute(plan[0], folders[0].rule, cfg, guards: guards, now: Date())
        XCTAssertEqual(done.status, .removed)
        XCTAssertEqual(left("runs"), ["pinned", "open", "recent"])

        cfg.keep = [root + "/runs"]
        XCTAssertEqual(StaleJanitor.plan(cfg, guards: none, now: Date(), folders: folders, skips: &skips).count, 0)
        XCTAssertEqual(skips.map(\.kept), [true])
    }

    func testCachesInUseStay() throws {
        for name in ["old", "served"] { try make("cache/uv/\(name)/bin/python", bytes: 4_000_000) }
        try make(".cargo/git/checkouts/rune/aaa/lib.rs", bytes: 4_000_000)
        for dir in ["cache/uv/old", "cache/uv/served", ".cargo/git/checkouts/rune/aaa"] { backdate(root + "/" + dir, days: 9) }
        func gone(_ folder: String, _ commands: [String]) -> [String] {
            StaleJanitor.removable(root + "/" + folder, .cap(0.001), Config(),
                                   guards: Guards(openPaths: [], launchAgentStrings: [], commands: commands), now: Date())
                .stale.map { ($0.path as NSString).lastPathComponent }
        }
        XCTAssertEqual(gone("cache/uv", ["\(root)/cache/uv/served/bin/python server.py"]), ["old"])
        XCTAssertEqual(gone(".cargo/git/checkouts/rune", ["/Users/x/.rustup/toolchains/stable/bin/cargo build"]), [])
        XCTAssertEqual(gone(".cargo/git/checkouts/rune", ["vim cargo"]), ["aaa"])
    }

    func testStarNamesEveryFolderInside() throws {
        try make("git/checkouts/rune/aaa/lib.rs")
        try make("git/checkouts/zed/bbb/lib.rs")
        try make("git/checkouts/file")
        XCTAssertEqual(StaleJanitor.expand(root + "/git/checkouts/*"), ["rune", "zed"].map { root + "/git/checkouts/" + $0 })
        XCTAssertEqual(StaleJanitor.expand("~/surely/not/there"), [])
    }

    func testRunRemovesStaleEntriesByNameToo() throws {
        try make("home/app/.git/HEAD", "ref: refs/heads/main")
        try make("home/app/Cargo.toml")
        try make("home/app/target/CACHEDIR.TAG", tag)
        try make("home/app/target/debug/incremental/old/x")
        backdate(root + "/home/app/target/debug/incremental/old", days: 5)
        var cfg = Config()
        cfg.worktreeSearchRoot = root + "/home"
        cfg.disabled = Category.allCases.filter { ![.build, .stale].contains($0) }
        cfg.cacheCapsGB = [:]
        let folder = root + "/home/app/target/debug/incremental"
        let planned = try Janitor.run(cfg, dryRun: true)
        XCTAssertEqual(planned.actions.map(\.id), ["stale:\(folder)"])
        XCTAssertEqual(try Janitor.run(cfg, dryRun: true, only: ["stale:\(folder)"]).actions.map(\.id), ["stale:\(folder)"])
        XCTAssertEqual(try Janitor.run(cfg, dryRun: true, only: ["stale:\(root)/home/app"]).actions.count, 0)
    }

    func testBuildOutputInAWorktreeGoesSooner() throws {
        for p in ["app", "app-worktrees/fix"] {
            try make("\(p)/.git/HEAD", "ref: refs/heads/main")
            try make("\(p)/Cargo.toml")
            try make("\(p)/target/debug/bin")
            backdate(root + "/" + p, days: 4)
        }
        // A target folder under a name of its own, and a virtual environment, which is no output.
        try make("app-worktrees/target-smooth/CACHEDIR.TAG", tag)
        try make("envs/ml/CACHEDIR.TAG", tag)
        try make("envs/ml/pyvenv.cfg")
        try make("envs/fake/CACHEDIR.TAG", "not the signature")
        for p in ["app-worktrees/target-smooth", "envs"] { backdate(root + "/" + p, days: 40) }
        let scan = HomeScan.scan(root, skipping: [], largeFileBytes: nil)
        var skips: [Skip] = []
        let plan = BuildJanitor.plan(Config(), guards: none, now: Date(), scan: scan, owner: { _ in nil }, skips: &skips)
        XCTAssertEqual(plan.map(\.target), ["app-worktrees/fix/target", "app-worktrees/target-smooth"].map { root + "/" + $0 })
    }

    func testDiskOfADeletedColimaMachineGoesWithItsNote() throws {
        for name in ["colima", "colima-gone", "colima-recent", "colima-busy"] {
            try make("colima/_lima/_disks/\(name)/datadisk", days: name == "colima-recent" ? 1 : 9)
            try make("colima/_store/\(name).json", "{}")
            backdate(root + "/colima/_lima/_disks/\(name)", days: name == "colima-recent" ? 1 : 9)
        }
        try make("colima/_lima/colima/lima.yaml")
        try make("colima/_lima/_disks/colima-busy/in_use_by")
        var cfg = Config()
        cfg.colimaHome = root + "/colima"
        cfg.tartHome = root + "/tart"
        var skips: [Skip] = []
        let plan = VMJanitor.plan(cfg, guards: none, now: Date(), skips: &skips)
        XCTAssertEqual(plan.map(\.target), [root + "/colima/_lima/_disks/colima-gone"])
        XCTAssertEqual(plan.first?.reason, "its machine was deleted; unused for 9 days")
        XCTAssertEqual(VMJanitor.execute(plan[0]).status, .removed)
        XCTAssertEqual(left("colima/_lima/_disks"), ["colima", "colima-recent", "colima-busy"])
        XCTAssertEqual(left("colima/_store"), ["colima.json", "colima-recent.json", "colima-busy.json"])
    }

    func testUnusedTartMachinesAndImagesGoWithTheirTags() throws {
        let repo = "tart/cache/OCIs/ghcr.io/cirruslabs/macos"
        try make("tart/vms/idle/disk.img", days: 9)
        // Listing machines reads this; it does not make one used.
        try make("tart/vms/idle/config.json")
        try make("tart/vms/used/disk.img", days: 1)
        let running = try make("tart/vms/running/disk.img", days: 9)
        try make("\(repo)/sha256:old/disk.img", days: 9)
        try make("\(repo)/sha256:new/disk.img", days: 1)
        // Cloned yesterday, which leaves the image's disk as it was.
        try make("\(repo)/sha256:cloned/disk.img", days: 9)
        for (dir, days) in [("tart/vms/idle", 9.0), ("tart/vms/running", 9), ("\(repo)/sha256:old", 9), ("\(repo)/sha256:cloned", 1)] {
            let t = time_t(Date().addingTimeInterval(-days * 86400).timeIntervalSince1970)
            var times = [timeval(tv_sec: t, tv_usec: 0), timeval(tv_sec: t, tv_usec: 0)]
            lutimes(root + "/" + dir, &times)
        }
        for (t, d) in [("v1", "sha256:old"), ("latest", "sha256:new")] {
            try FileManager.default.createSymbolicLink(atPath: "\(root)/\(repo)/\(t)", withDestinationPath: "\(root)/\(repo)/\(d)")
        }
        var cfg = Config()
        cfg.colimaHome = root + "/colima"
        cfg.tartHome = root + "/tart"
        var skips: [Skip] = []
        let plan = VMJanitor.plan(cfg, guards: Guards(openPaths: [running], launchAgentStrings: []), now: Date(), skips: &skips)
        XCTAssertEqual(plan.map(\.target), [root + "/tart/vms/idle", "\(root)/\(repo)/sha256:old"])
        XCTAssertEqual(skips.map(\.target), [root + "/tart/vms/running"])
        plan.forEach { XCTAssertEqual(VMJanitor.execute($0).status, .removed) }
        XCTAssertEqual(left("tart/vms"), ["used", "running"])
        XCTAssertEqual(left(repo), ["sha256:new", "sha256:cloned", "latest"])
    }
}
