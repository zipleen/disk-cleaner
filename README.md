# Disk Cleaner

Small SwiftUI macOS app that scans developer junk and lets you trash/delete selected items.

Build: `./build.sh` (swift build + wraps DiskCleaner.app, ad-hoc signed). Run: `open DiskCleaner.app`.

## Categories
1. Xcode DerivedData  2. Simulator devices (unavailable pre-checked; deleted via `simctl delete`) + Simulator caches
3. Simulator runtimes (`simctl runtime delete`) + legacy /Library runtimes (admin)
4. Device support (all but newest per platform pre-checked)
5. Xcode leftovers (Archives, Products, caches, logs, CommandLineTools (admin), other Xcode apps, ...)
6. Temp: /private/tmp entries owned by you (older than 1 day pre-checked), $TMPDIR older than 3 days
7. Other dev caches (unchecked) and Trash (empty = permanent)

8. Claude Code & app leftovers: /private/tmp/claude-<uid>/s/* sessions (older than 6 h pre-checked), old CLI versions (all but newest / in-use),
   ShipIt cache (pre-checked), other com.anthropic.* caches, ~/.claude/projects (conversation history, unchecked)
9. Toolchains & environments: Gradle dists (all but newest pre-checked), Android emulator/system-images, rustup toolchains, nvm Node versions (all but newest), ~/.venvs
10. Other users: readable caches per account; toolbar button "Scan other users (admin)" runs one read-only admin script (`Scripts/scan_users.py`, one password prompt) and lists per user: DerivedData projects (with workspace path), simulator devices (name/runtime/state), device support, archives, caches >= 20 MB, Trash and big Downloads, each with size/date/path. Nothing is pre-checked; selected items are deleted by a single admin `rm -rf` (paths validated to be inside another user's home).
Other dev caches also gained SwiftPM artifacts/repositories, clang module cache (pre-checked), CoreDevice, `*-target` build dirs and a "brew cleanup" action (`brew cleanup --prune=all`).

Nothing is removed without clicking a button and confirming. Right-click a row to reveal in Finder.

## Duplicates tab
`Scripts/dedup.py` (bundled into Resources) walks the checked roots (presets for each user's package caches, Xcode DeviceSupport,
Downloads/Documents/Pictures, ~/.cache/*, `*-assets*` folders in home, ~/.local/share/claude/versions (new ones enabled for your own account only), plus custom folders via "Add Folder…", persisted in UserDefaults), groups regular files by size,
64 KB quick hash, then full sha256, and skips files that already share an inode. Options: minimum size (default 4 KB) and exclude patterns.
Groups are listed biggest-waste first with per-group checkboxes. Apply methods (chosen automatically, overridable):
- **APFS clone**: duplicate replaced with a copy-on-write clone (temp file + atomic rename), owner/group/mode/mtime restored; files stay independent.
- **Hard link**: only for groups where every file is read-only (e.g. Go module cache) with a single owner.
Same volume required; sha256 is re-verified before each replacement. Dry run is on by default. Admin rights are requested only if a
selected root is outside your home. CLI: `python3 Scripts/dedup.py analyze --roots ~/go/pkg/mod`.
