import Foundation
import SwiftUI
import AppKit

@MainActor
final class Store: ObservableObject {
    @Published var tree: [Node] = []
    @Published var selected: Set<String> = []
    @Published var scanning = false
    @Published var status = "Press Scan to start."
    @Published var progress: Double = 0
    @Published var log: String = ""
    var adminNodes: [Node] = []

    var selectedLeaves: [Node] { tree.flatMap { $0.leaves }.filter { selected.contains($0.id) } }
    var selectedSize: Int64 { selectedLeaves.reduce(0) { $0 + $1.size } }

    func scan() {
        guard !scanning else { return }
        scanning = true; progress = 0; status = "Looking for items…"; tree = []; selected = []
        Task.detached { [weak self] in
            let t = buildTree()
            let leaves = t.flatMap { $0.leaves }
            let work: [(Int, String)] = leaves.enumerated().compactMap { i, n in
                (n.size == 0 && n.path != nil) ? (i, n.path!) : nil
            }
            await MainActor.run { self?.status = "Measuring \(work.count) items…" }
            var done = 0
            await withTaskGroup(of: (Int, Int64).self) { g in
                var it = work.makeIterator()
                var running = 0
                func next() { if let w = it.next() { g.addTask { (w.0, allocatedSize(w.1)) }; running += 1 } }
                for _ in 0..<8 { next() }
                while let (i, s) = await g.next() {
                    leaves[i].size = s; done += 1
                    let d = done
                    await MainActor.run { self?.progress = Double(d) / Double(max(work.count, 1)) }
                    next()
                }
            }
            func total(_ n: Node) -> Int64 { n.children == nil ? n.size : n.children!.reduce(0) { $0 + total($1) } }
            for c in t { for ch in c.children ?? [] { ch.children = nil }; c.size = total(c) }
            for c in t { c.children?.sort { $0.size > $1.size } }
            let pre = Set(leaves.filter { $0.preChecked }.map { $0.id })
            await MainActor.run {
                guard let self else { return }
                self.tree = t; self.selected = pre; self.scanning = false; self.progress = 1
                self.mergeAdmin()
                self.status = "Found \(fmt(t.reduce(0) { $0 + $1.size })) in \(leaves.count) items."
            }
        }
    }

    /// Adds the admin-scanned nodes to the "Other users" category.
    func mergeAdmin() {
        guard !adminNodes.isEmpty else { return }
        let cat: Node
        if let c = tree.first(where: { $0.id == "cat:Other users" }) { cat = c } else {
            cat = Node(id: "cat:Other users", name: "Other users", children: [])
            cat.note = "Other accounts' caches (deleting needs admin)"
            tree.append(cat)
        }
        var kids = (cat.children ?? []).filter { k in !adminNodes.contains { $0.id == k.id } }
        kids += adminNodes
        kids.sort { $0.size > $1.size }
        cat.children = kids; cat.size = kids.reduce(0) { $0 + $1.size }
        tree = tree.map { $0 }
    }

    func scanOtherUsers() {
        guard !scanning else { return }
        scanning = true; status = "Waiting for administrator password…"
        let me = NSUserName()
        let script = "for u in /Users/*; do n=$(/usr/bin/basename \"$u\"); [ \"$n\" = Shared ] && continue; [ \"$n\" = " + shellQuote(me) + " ] && continue; "
            + "for p in \"$u/Library/Caches\" \"$u/Library/Developer/Xcode/DerivedData\" \"$u/Library/Developer/CoreSimulator/Devices\" \"$u\"/Library/Developer/Xcode/*DeviceSupport \"$u\"/.cache/* \"$u/.gradle/caches\" \"$u/go/pkg/mod/cache\"; do "
            + "[ -e \"$p\" ] && /usr/bin/du -sk \"$p\" 2>/dev/null; done; done; true"
        Task.detached { [weak self] in
            let r = runAdmin(script)
            await MainActor.run {
                guard let self else { return }
                self.scanning = false
                if let e = r.error { self.status = "Admin scan failed: " + e; return }
                var nodes: [Node] = []
                for line in (r.out ?? "").components(separatedBy: .newlines) {
                    let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let kb = Int64(parts[0].trimmingCharacters(in: .whitespaces)), kb > 0, parts[1].hasPrefix("/Users/") else { continue }
                    let comps = parts[1].split(separator: "/").map(String.init)
                    let rel = comps.dropFirst(2).joined(separator: "/")
                    let n = Node(name: "\(comps[1]): \(rel)", path: parts[1])
                    n.size = kb * 1024; n.needsAdmin = true
                    nodes.append(n)
                }
                self.adminNodes = nodes
                self.mergeAdmin()
                self.status = "Other users: \(nodes.count) admin-scanned items (\(fmt(nodes.reduce(0) { $0 + $1.size })))."
            }
        }
    }

    func binding(for n: Node) -> Binding<Bool> {
        Binding(get: { [self] in n.leaves.allSatisfy { selected.contains($0.id) } },
                set: { [self] on in for l in n.leaves { if on { selected.insert(l.id) } else { selected.remove(l.id) } } })
    }

    func reveal(_ n: Node) {
        if let p = n.path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
    }

    func clean(permanent: Bool) {
        let items = selectedLeaves
        guard !items.isEmpty else { return }
        let a = NSAlert()
        a.messageText = permanent ? "Delete permanently?" : "Move to Trash?"
        a.informativeText = "\(items.count) items, \(fmt(selectedSize)).\(permanent ? " This cannot be undone." : "")\(items.contains { $0.needsAdmin } ? "\nAdmin items are deleted permanently and ask for your password." : "")"
        a.alertStyle = permanent ? .critical : .warning
        a.addButton(withTitle: permanent ? "Delete" : "Move to Trash"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        status = "Cleaning…"
        Task.detached { [weak self] in
            var errors: [String] = []
            for n in items {
                do { try perform(n, permanent: permanent) } catch { errors.append("\(n.name): \(error.localizedDescription)") }
            }
            await MainActor.run {
                self?.log = errors.joined(separator: "\n")
                self?.status = errors.isEmpty ? "Done." : "Done with \(errors.count) errors (see log)."
                self?.scanning = false
                self?.scan()
            }
        }
    }
}

struct CleanError: LocalizedError { let msg: String; var errorDescription: String? { msg } }

func perform(_ n: Node, permanent: Bool) throws {
    let fm = FileManager.default
    switch n.action {
    case .none: return
    case .simDevice(let u):
        if xcrun(["simctl", "delete", u]).0 != 0 { throw CleanError(msg: "simctl delete failed") }
    case .simRuntime(let id):
        if xcrun(["simctl", "runtime", "delete", id]).0 != 0 { throw CleanError(msg: "simctl runtime delete failed") }
    case .command(let argv):
        guard let exe = argv.first else { return }
        let r = run(exe, Array(argv.dropFirst()))
        if r.0 != 0 { throw CleanError(msg: "\(argv.joined(separator: " ")) failed (exit \(r.0))") }
    case .contents:
        guard let p = n.path else { return }
        for c in contents(p) { try? fm.removeItem(atPath: c) }
    case .path:
        guard let p = n.path else { return }
        if n.needsAdmin {
            let cmd = "/bin/rm -rf " + shellQuote(p)
            if let e = runAdmin(cmd).error { throw CleanError(msg: e) }
        } else if permanent {
            try fm.removeItem(atPath: p)
        } else {
            try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil)
        }
    }
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// Runs a shell command with administrator privileges (system password dialog).
func runAdmin(_ cmd: String) -> (out: String?, error: String?) {
    let esc = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    var err: NSDictionary?
    let r = NSAppleScript(source: "do shell script \"\(esc)\" with administrator privileges")?.executeAndReturnError(&err)
    if let err { return (nil, (err[NSAppleScript.errorMessage] as? String) ?? "AppleScript error") }
    return (r?.stringValue, nil)
}
