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
    @Published var adminStatus = ""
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

    /// Adds the admin-scanned user groups to the "Other users" category.
    func mergeAdmin() {
        guard !adminNodes.isEmpty else { return }
        let cat: Node
        if let c = tree.first(where: { $0.id == "cat:Other users" }) { cat = c } else {
            cat = Node(id: "cat:Other users", name: "Other users", children: [])
            cat.note = "Other accounts' caches (deleting needs admin)"
            tree.append(cat)
        }
        let prefixes = adminNodes.compactMap { $0.path }
        var kids = (cat.children ?? []).filter { k in
            !adminNodes.contains { $0.id == k.id } && !prefixes.contains { k.path?.hasPrefix($0) == true }
        }
        kids += adminNodes
        kids.sort { $0.size > $1.size }
        cat.children = kids; cat.size = kids.reduce(0) { $0 + $1.size }
        tree = tree.map { $0 }
    }

    func scanOtherUsers() {
        guard !scanning else { return }
        guard let script = Bundle.main.path(forResource: "scan_users", ofType: "py") else { adminStatus = "scan_users.py not found in app bundle."; return }
        scanning = true; status = ""; adminStatus = "Scan other users: waiting for administrator password…"
        let cmd = "DC_SKIP_USER=" + shellQuote(NSUserName()) + " /usr/bin/python3 -I " + shellQuote(script)
        Task.detached { [weak self] in
            let r = runAdmin(cmd)
            await MainActor.run {
                guard let self else { return }
                self.scanning = false
                if let e = r.error { self.adminStatus = "Scan other users failed: " + e; return }
                let nodes = parseUserScan(r.out ?? "")
                self.adminNodes = nodes
                self.mergeAdmin()
                let items = nodes.reduce(0) { $0 + $1.leaves.count }
                self.adminStatus = "Scan other users: \(nodes.count) users, \(items) items, \(fmt(nodes.reduce(0) { $0 + $1.size }))."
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
            let me = NSUserName()
            let batch = items.filter { $0.needsAdmin && ($0.path ?? "").hasPrefix("/Users/") }
            let batchIDs = Set(batch.map { $0.id })
            if !batch.isEmpty {
                do {
                    let paths = try batch.map { try validatedUserPath($0.path ?? "", me: me) }
                    let cmd = "/bin/rm -rf " + paths.map(shellQuote).joined(separator: " ")
                    if let e = runAdmin(cmd).error { errors.append("Other users: " + e) }
                } catch { errors.append("Other users: \(error.localizedDescription)") }
            }
            for n in items where !batchIDs.contains(n.id) {
                do { try perform(n, permanent: permanent) } catch { errors.append("\(n.name): \(error.localizedDescription)") }
            }
            await MainActor.run {
                self?.log = errors.joined(separator: "\n")
                self?.status = errors.isEmpty ? "Done." : "Done with \(errors.count) errors (see log)."
                self?.scanning = false
                if !batch.isEmpty { self?.adminNodes = []; self?.adminStatus = "Other users changed: scan them again to refresh." }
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

/// Refuses anything that is not strictly inside another user's home folder.
func validatedUserPath(_ p: String, me: String) throws -> String {
    let comps = p.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    // ["", "Users", user, x, ...]
    guard p.hasPrefix("/Users/"), comps.count >= 4, !comps[2].isEmpty, comps[2] != me, comps[2] != "Shared", !comps[2].hasPrefix("."),
          !comps.contains(".."), !comps.dropFirst().contains(""), !p.contains("\n") else {
        throw CleanError(msg: "Refusing to delete suspicious path: " + p)
    }
    return p
}

let userKinds: [(id: String, title: String, note: String?)] = [
    ("derived", "Xcode DerivedData", "rebuilds automatically"),
    ("sim", "Simulator devices", "installed test apps & data"),
    ("devsupport", "Xcode device support", "re-created when the device is connected"),
    ("archives", "Xcode Archives", nil),
    ("caches", "Caches", "rebuilds automatically"),
    ("trash", "Trash", "your call"),
    ("downloads", "Downloads (>= 200 MB)", "your call"),
]

/// Turns the JSON lines of scan_users.py into user -> kind -> item nodes.
func parseUserScan(_ out: String) -> [Node] {
    var byUser: [String: [String: [Node]]] = [:]
    for line in out.components(separatedBy: .newlines) {
        guard let d = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let user = o["user"] as? String, let kind = o["kind"] as? String, let path = o["path"] as? String,
              let size = (o["size"] as? NSNumber)?.int64Value, path.hasPrefix("/Users/\(user)/") else { continue }
        let n = Node(name: (o["name"] as? String) ?? (path as NSString).lastPathComponent, path: path)
        n.size = size; n.needsAdmin = true
        let m = (o["mtime"] as? Double).map { Date(timeIntervalSince1970: $0) }
        let det = (o["detail"] as? String) ?? ""
        n.detail = dateStr(m)
        let kn = userKinds.first { $0.id == kind }?.note
        switch kind {
        case "derived": n.note = [kn, det.isEmpty ? nil : "project: " + det].compactMap { $0 }.joined(separator: " - ")
        case "sim": n.note = [kn, "id " + det].compactMap { $0 }.joined(separator: " - ")
        default: n.note = kn
        }
        byUser[user, default: [:]][kind, default: []].append(n)
    }
    var result: [Node] = []
    for (user, kinds) in byUser {
        var groups: [Node] = []
        for k in userKinds {
            guard var items = kinds[k.id], !items.isEmpty else { continue }
            items.sort { $0.size > $1.size }
            let g = Node(id: "ou:\(user):\(k.id)", name: k.title, children: items)
            g.size = items.reduce(0) { $0 + $1.size }; g.note = k.note
            groups.append(g)
        }
        groups.sort { $0.size > $1.size }
        let u = Node(id: "ou:\(user)", name: user, path: "/Users/\(user)/", children: groups)
        u.size = groups.reduce(0) { $0 + $1.size }
        result.append(u)
    }
    return result.sorted { $0.size > $1.size }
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
