# Mac Janitor

Keeps the disk from filling up with agent leftovers, build output, caches and the Trash. One LaunchAgent wakes the
`janitor` CLI hourly; it runs every 6 hours, or at once when free space drops
below 20 GB. A menu-bar applet previews what would go, cleans on demand and holds
the settings.

## What it removes

| What | When |
|---|---|
| `node_modules` in worktrees | the worktree is untouched for 3 days |
| A worktree, whole | merged into main with nothing left to push (and idle 1 day), or its PR is open and it is untouched for 3 days, or it is untouched for 30 days |
| Docker images | no container uses them and they arrived locally over 7 days ago |
| Android emulators (AVDs) | unused for 7 days |
| Claude Code scratchpads (`/private/tmp/claude-<uid>/<project>/<session>`) | untouched for 3 days |
| Android system images | no AVD uses them and no emulator read them for 7 days |
| Build output: `node_modules`, `.next` (beside `package.json`), `Pods` (beside a `Podfile`), Gradle `build`, `.gradle` and `.cxx`, Xcode `build` (beside a project), Cargo `target`, SwiftPM `.build` | it sits in a git checkout outside hidden folders, and neither it nor that checkout changed for 14 days |
| The same in a worktree, or any folder its tool tagged as a cache (`CACHEDIR.TAG`), whatever its name | unchanged for 3 days in a worktree, 14 elsewhere |
| rustc's incremental caches in a Cargo `target`, also of a project being worked on | the crate was not recompiled for 2 days |
| The oldest entries of caches their tools let grow: uv's packages, Gradle's build cache, Cargo's git checkouts | the cache is over 10, 5 and 2 GB (per repo) |
| Colima disks left behind by a deleted machine; Tart machines and images | unused for 2 days; for 7 days |
| Entries of the folders in `expiringFolders` (none by default), e.g. test recordings | untouched for as many days as set there |
| Cache entries: each entry in `~/Library/Caches`, Xcode DerivedData and DeviceSupport, CoreSimulator caches, the pnpm store, Gradle caches, `~/.cache`, `~/.npm/_npx`, pub, bun and yarn caches, the `/var/folders` cache folder | nothing in it written or read for 30 days; `com.apple.*` entries are left to macOS |
| Items in the Trash | trashed over 7 days ago |
| Stale large files (over 0.5 GB) in the home folder, outside hidden folders, `~/Library` and packages; disk images and git packs are left alone | untouched (not even read) for 60 days. Only removed when picked in the applet, and then moved to the Trash |

Build output never includes worktree `node_modules`, or those of a repo with worktrees: the
worktree rules own them. Nor anything in a hidden folder or package, or, unless tagged as a cache, outside a git checkout:
editor extensions, tool installs (mise, yarn and bun globals) and SDKs ship `node_modules` that
no build makes again. Build output and large files are found in one walk of the visible home
folder, skipping `~/Library`, the Trash and the cache folders.

No walk enters `~/Music`, `~/Pictures` or `~/Movies/TV` (media libraries). The Trash, Desktop, Documents and
Downloads take Full Disk Access: add `MacJanitor.app` and `MacJanitor.app/Contents/MacOS/janitor`
under System Settings > Privacy & Security > Full Disk Access. Without it a run skips them and
reports an issue; it never makes macOS ask. `build-app.sh` signs both with your Apple Development
or Developer ID certificate (or `MACJANITOR_SIGN_IDENTITY`), so the grant survives rebuilds;
signed ad hoc, every rebuild is a new app to macOS.

Removing a big tree costs one metadata update per file, minutes for millions of them. A clean
from the applet therefore plans only the targets it acts on, without measuring them again, renames each into
`~/Library/Application Support/MacJanitor/purge` and returns; a detached `rm` frees the space
afterwards. Scheduled runs empty that folder themselves, so their report shows what they freed.

Worktrees are found by walking the home folder, skipping mounted volumes, `~/Library`,
the Trash, `~/.cocoapods` (spec repos of a million files) and `node_modules`: those
registered with any repo there, plus plain copies in
`<repo>-worktrees`. A worktree whose `.git` file points nowhere is never removed
whole, only its `node_modules`: its repo may have moved (the run reports the
`git worktree repair` that reconnects it) or sit where the run cannot read. The PR
rules need a GitHub remote. The main checkout and branches are never removed.

"Untouched" is the newest file modification time in the worktree, ignoring
`node_modules`, plus its git `HEAD` and `index`. Directory times are ignored, so
removing `node_modules` does not restart the clock.

## What it never removes

- Anything a running process has open or as its working directory (`lsof`).
- From the growing caches: an entry some process was started from, and Cargo's checkouts while `cargo` runs.
- Anything a LaunchAgent plist mentions.
- Anything in the keep list (the pin in the applet).
- A `node_modules` that another checkout's `node_modules` symlinks into, unless that
  checkout is itself idle or going (donor checkouts). Symlinked `node_modules` are
  never removed themselves: they free nothing.
- A git checkout of some other repo sitting in a worktree folder, or anything containing a checkout
  or a mounted volume.
- A worktree whose submodules hold commits no remote has, changes or untracked files: they live in
  the worktree's git dir and salvage cannot keep them.
- A worktree with over 50 MB of untracked files, too much to salvage.
- Running emulators, and images used by any container, including Docker Desktop's own.

Before a git worktree goes (plain copies get no salvage), uncommitted changes are saved as a patch, untracked files
up to 50 MB as a tarball, both in `~/Library/Application Support/MacJanitor/salvage/`
for 30 days. A commit that no branch or remote holds gets a
`refs/janitor/<name>-<time>` ref. Ignored files (build output, but also `.env.local`
or `.claude/settings.local.json`) are not kept.

## Layout

- `Sources/JanitorCore` - rules, guards, config, the run report
- `Sources/janitor` - the CLI launchd runs
- `Sources/MacJanitor` - the menu-bar applet
- `install/` - build, install and uninstall scripts

## Use

```sh
./install/install.sh                  # build, install the LaunchAgent, start the applet
.build/release/janitor run --dry-run  # print the plan, delete nothing
launchctl kickstart gui/$(id -u)/com.ignacy.mac-janitor   # wake the job now
./install/uninstall.sh
swift test
```

The report of the last real run is `~/Library/Application Support/MacJanitor/last-run.json`,
one line per run goes to `history.jsonl` beside it, and every action is logged to
`~/Library/Logs/mac-janitor.log`.

Settings live in `~/Library/Application Support/MacJanitor/config.json`, which holds
only the keys that differ from the defaults in `Sources/JanitorCore/Config.swift`,
e.g. `{"paused": true, "openPRIdleDays": 5, "disabled": ["avd"]}`. The applet edits it.
`cacheCapsGB` (GB) and `expiringFolders` (days) are set there by hand, keyed by folder; `~` and a final `/*`
(every folder in there) work: `{"expiringFolders": {"~/data/test-runs": 7}}`.
