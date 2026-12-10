import SwiftUI
import AppKit

@main
struct DiskCleanerApp: App {
    init() { NSApplication.shared.setActivationPolicy(.regular) }
    var body: some Scene {
        WindowGroup("Disk Cleaner") {
            TabView {
                CleanerView().tabItem { Text("Cleaner") }
                DedupView().tabItem { Text("Duplicates") }
            }.frame(minWidth: 820, minHeight: 560)
        }
    }
}

struct CleanerView: View {
    @StateObject var store = Store()
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Scan") { store.scan() }.disabled(store.scanning)
                Button("Scan other users (admin)") { store.scanOtherUsers() }.disabled(store.scanning)
                if store.scanning { ProgressView(value: store.progress).frame(width: 160) }
                Text(store.status).foregroundStyle(.secondary)
                Spacer()
            }.padding(8)
            HStack {
                Text(store.adminStatus.isEmpty ? "Scan other users only reads (one password prompt); nothing is deleted until you select items and confirm." : store.adminStatus)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }.padding(.horizontal, 8).padding(.bottom, 4)
            Divider()
            List(store.tree, children: \.children) { n in
                Row(node: n, store: store)
            }
            if !store.log.isEmpty {
                Divider()
                ScrollView { Text(store.log).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 70)
            }
            Divider()
            HStack {
                Text("Selected: \(fmt(store.selectedSize)) (\(store.selectedLeaves.count) items)").bold()
                Spacer()
                Button("Delete permanently…") { store.clean(permanent: true) }
                Button("Move to Trash") { store.clean(permanent: false) }.keyboardShortcut(.defaultAction)
            }.padding(8).disabled(store.scanning || store.selectedLeaves.isEmpty)
        }
    }
}

struct Row: View {
    let node: Node
    @ObservedObject var store: Store
    var body: some View {
        HStack {
            Toggle("", isOn: store.binding(for: node)).labelsHidden()
                .disabled({ if case .none = node.action { return true } else { return false } }())
            VStack(alignment: .leading, spacing: 1) {
                Text(node.name).lineLimit(1)
                if let p = node.path { PathText(path: p) } else if let t = node.note { PathText(path: t) }
                if node.path != nil, let t = node.note { Text(t).font(.caption2).foregroundStyle(.orange).lineLimit(1) }
            }
            if node.needsAdmin { Text("admin").font(.caption2).padding(2).background(.orange.opacity(0.3)).clipShape(RoundedRectangle(cornerRadius: 3)) }
            Spacer()
            if !node.detail.isEmpty { Text(node.detail).font(.caption).foregroundStyle(.secondary) }
            Text(fmt(node.size)).monospacedDigit().frame(width: 90, alignment: .trailing)
        }
        .help(node.path ?? node.name)
        .contextMenu { if let p = node.path { Button("Reveal in Finder") { store.reveal(node) }; Button("Copy Path") { copyPath(p) } } }
    }
}

func copyPath(_ p: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(p, forType: .string) }

struct PathText: View {
    let path: String
    var body: some View {
        Text(path).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
    }
}

// MARK: - Duplicates

struct DupFile: Decodable, Identifiable { let path: String; let owner: String; let ro: Bool; let canonical: Bool; let dev: Int; var id: String { path } }
struct DupGroup: Decodable, Identifiable {
    let id: String; let size: Int64; let wasted: Int64; let same_dev: Bool; let all_readonly: Bool
    let owners: [String]; let method: String; let canonical: String; let files: [DupFile]
}
struct RootSum: Decodable, Identifiable { let root: String; let dup_files: Int; let wasted: Int64; let already_deduped: Int; var id: String { root } }
struct AnalyzeResult: Decodable {
    let reclaimable_bytes: Int64; let duplicate_files: Int; let group_count: Int
    let already_deduped_files: Int; let scanned_files: Int; let truncated: Bool
    let roots_summary: [RootSum]; let groups: [DupGroup]
}
struct ApplyResult: Decodable { let dry_run: Bool; let applied_files: Int; let applied_bytes: Int64; let skipped: Int; let skipped_detail: [String]; let failed: Int; let failures: [String] }

struct DupRoot: Identifiable, Codable, Hashable {
    var path: String; var enabled: Bool; var preset: Bool; var excludes: [String] = []
    var id: String { path }
    var needsAdmin: Bool { !(path == NSHomeDirectory() || path.hasPrefix(NSHomeDirectory() + "/")) }
}

enum MethodOverride: String, CaseIterable, Identifiable { case auto = "Auto", clone = "APFS clone", hardlink = "Hard link"; var id: String { rawValue } }

@MainActor
final class DedupModel: ObservableObject {
    @Published var roots: [DupRoot] = []
    @Published var result: AnalyzeResult?
    @Published var picked: Set<String> = []
    @Published var busy = false
    @Published var message = "Select roots and press Analyze."
    @Published var dryRun = true
    @Published var minSizeKB = 4
    @Published var excludeText = ".DS_Store, *.sock, node_modules/.cache"
    @Published var override: MethodOverride = .auto
    @Published var applyLog = ""
    let sizes = [1, 4, 16, 64, 256, 1024]

    init() { loadRoots() }

    private func presets() -> [DupRoot] {
        let fm = FileManager.default
        var out: [DupRoot] = []
        let users = ((try? fm.contentsOfDirectory(atPath: "/Users")) ?? []).filter { $0 != "Shared" && !$0.hasPrefix(".") }.sorted()
        for u in users {
            let h = "/Users/\(u)"
            var cands: [(String, Bool, [String])] = [
                ("go/pkg/mod", true, ["\(h)/go/pkg/mod/cache"]), (".npm/_cacache", true, []), (".gradle/caches", true, []),
                (".cargo/registry", true, []), (".m2/repository", true, []), ("Library/Caches/org.swift.swiftpm", true, []),
                (".cocoapods", true, []), ("Downloads", false, []), ("Documents", false, []), ("Pictures", false, [])]
            let xc = "\(h)/Library/Developer/Xcode"
            for d in ((try? fm.contentsOfDirectory(atPath: xc)) ?? []).sorted() where d.hasSuffix("DeviceSupport") {
                cands.append(("Library/Developer/Xcode/\(d)", true, []))
            }
            let mine = h == NSHomeDirectory()
            for d in ((try? fm.contentsOfDirectory(atPath: "\(h)/.cache")) ?? []).sorted() where isDir("\(h)/.cache/\(d)") {
                cands.append((".cache/\(d)", mine, []))
            }
            for d in ((try? fm.contentsOfDirectory(atPath: h)) ?? []).sorted() where d.contains("-assets") && isDir("\(h)/\(d)") {
                cands.append((d, mine, []))
            }
            cands.append((".local/share/claude/versions", mine, []))
            for (rel, on, ex) in cands {
                var isDir: ObjCBool = false
                let p = "\(h)/\(rel)"
                if fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { out.append(DupRoot(path: p, enabled: on, preset: true, excludes: ex)) }
            }
        }
        return out
    }

    func loadRoots() {
        let d = UserDefaults.standard
        let custom = (d.data(forKey: "dupCustomRoots").flatMap { try? JSONDecoder().decode([DupRoot].self, from: $0) }) ?? []
        let state = d.dictionary(forKey: "dupPresetState") as? [String: Bool] ?? [:]
        var ps = presets(); for i in ps.indices { if let s = state[ps[i].path] { ps[i].enabled = s } }
        roots = ps + custom
    }
    func saveRoots() {
        let d = UserDefaults.standard
        d.set(try? JSONEncoder().encode(roots.filter { !$0.preset }), forKey: "dupCustomRoots")
        d.set(Dictionary(uniqueKeysWithValues: roots.filter { $0.preset }.map { ($0.path, $0.enabled) }), forKey: "dupPresetState")
    }
    func addFolders() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
        guard p.runModal() == .OK else { return }
        for u in p.urls where !roots.contains(where: { $0.path == u.path }) { roots.append(DupRoot(path: u.path, enabled: true, preset: false)) }
        saveRoots()
    }
    func remove(_ r: DupRoot) { roots.removeAll { $0 == r }; saveRoots() }
    func toggle(_ r: DupRoot, _ on: Bool) { if let i = roots.firstIndex(where: { $0.id == r.id }) { roots[i].enabled = on; saveRoots() } }

    var enabledRoots: [DupRoot] { roots.filter { $0.enabled } }
    var needsAdmin: Bool { enabledRoots.contains { $0.needsAdmin } }

    func runScript(_ args: String) -> (out: String?, error: String?) {
        guard let script = Bundle.main.path(forResource: "dedup", ofType: "py") else { return (nil, "dedup.py not found in bundle.") }
        let cmd = "/usr/bin/python3 \(shellQuote(script)) \(args)"
        if needsAdmin { return runAdmin(cmd) }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", cmd]
        let o = Pipe(), e = Pipe(); p.standardOutput = o; p.standardError = e
        do { try p.run() } catch { return (nil, error.localizedDescription) }
        let data = o.fileHandleForReading.readDataToEndOfFile(); let ed = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus != 0 { return (nil, String(data: ed, encoding: .utf8) ?? "script failed") }
        return (String(data: data, encoding: .utf8), nil)
    }

    func analyze() {
        let rs = enabledRoots
        guard !rs.isEmpty else { message = "No roots selected."; return }
        var ex = excludeText.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for r in rs { ex += r.excludes }
        let args = "analyze --min-size \(minSizeKB * 1024) --roots " + rs.map { shellQuote($0.path) }.joined(separator: " ")
            + (ex.isEmpty ? "" : " --exclude " + ex.map(shellQuote).joined(separator: " "))
        busy = true; message = needsAdmin ? "Scanning (admin password required)…" : "Scanning…"
        Task.detached { [weak self] in
            let r = await self?.runScript(args)
            await MainActor.run {
                guard let self, let r else { return }
                self.busy = false
                if let e = r.error { self.message = e; return }
                if let d = r.out?.data(using: .utf8), let res = try? JSONDecoder().decode(AnalyzeResult.self, from: d) {
                    self.result = res; self.picked = Set(res.groups.map { $0.id })
                    self.message = "Scanned \(res.scanned_files) files; \(res.already_deduped_files) already deduped."
                        + (res.truncated ? " Showing top 3000 groups." : "")
                } else { self.message = "Could not parse script output." }
            }
        }
    }

    func effectiveMethod(_ g: DupGroup) -> String {
        switch override {
        case .auto: return g.method
        case .clone: return "clone"
        case .hardlink: return (g.all_readonly && g.owners.count == 1) ? "hardlink" : "clone"
        }
    }
    func label(_ m: String) -> String { m == "hardlink" ? "Hard link" : "APFS clone" }
    var pickedGroups: [DupGroup] { (result?.groups ?? []).filter { picked.contains($0.id) } }
    var pickedBytes: Int64 { pickedGroups.reduce(0) { $0 + $1.wasted } }

    func confirmApply() {
        let gs = pickedGroups; guard !gs.isEmpty else { return }
        let a = NSAlert()
        a.messageText = dryRun ? "Run dry-run?" : "Deduplicate \(gs.count) groups?"
        a.informativeText = dryRun ? "Dry run: nothing will be modified." :
            "Duplicates (\(fmt(pickedBytes))) will be replaced with APFS clones (independent files) or hard links (read-only files only). Contents are re-verified before each replacement." + (needsAdmin ? "\nRequires your administrator password." : "")
        a.addButton(withTitle: "Run"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let plan: [String: Any] = ["groups": gs.map { g in
            ["method": effectiveMethod(g), "canonical": g.canonical, "targets": g.files.filter { !$0.canonical }.map { $0.path }] as [String: Any] }]
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dedup-plan-\(UUID().uuidString).json")
        guard let data = try? JSONSerialization.data(withJSONObject: plan), (try? data.write(to: url)) != nil else { message = "Could not write plan."; return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let args = "apply --plan \(shellQuote(url.path))" + (dryRun ? " --dry-run" : "")
        let dry = dryRun
        busy = true; message = "Applying…"
        Task.detached { [weak self] in
            let r = await self?.runScript(args)
            try? FileManager.default.removeItem(at: url)
            await MainActor.run {
                guard let self, let r else { return }
                self.busy = false
                if let e = r.error { self.message = e; return }
                if let d = r.out?.data(using: .utf8), let res = try? JSONDecoder().decode(ApplyResult.self, from: d) {
                    self.message = (dry ? "Dry run: would process " : "Processed ") + "\(res.applied_files) files (\(fmt(res.applied_bytes))), \(res.skipped) skipped, \(res.failed) failed."
                    self.applyLog = (res.skipped_detail + res.failures).joined(separator: "\n")
                    if !dry { self.analyze() }
                } else { self.message = "Could not parse script output." }
            }
        }
    }
}

struct DedupView: View {
    @StateObject var m = DedupModel()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Duplicate files — replaced by APFS clones or hard links; nothing is deleted.").font(.headline)
            HStack(alignment: .top) {
                List {
                    ForEach(m.roots) { r in
                        HStack {
                            Toggle("", isOn: Binding(get: { r.enabled }, set: { m.toggle(r, $0) })).labelsHidden()
                            PathText(path: r.path)
                            if r.needsAdmin { Text("needs admin").font(.caption2).padding(2).background(.orange.opacity(0.3)).clipShape(RoundedRectangle(cornerRadius: 3)) }
                            Spacer()
                            if !r.preset { Button { m.remove(r) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless) }
                        }
                    }
                }.frame(minHeight: 90, maxHeight: 150)
                VStack(alignment: .leading) {
                    Button("Add Folder…") { m.addFolders() }
                    HStack { Text("Min size"); Picker("", selection: $m.minSizeKB) { ForEach(m.sizes, id: \.self) { Text($0 >= 1024 ? "\($0 / 1024) MB" : "\($0) KB").tag($0) } }.labelsHidden().frame(width: 90) }
                    TextField("Exclude (comma separated)", text: $m.excludeText).frame(width: 260)
                }
            }
            HStack {
                Button("Analyze") { m.analyze() }
                Picker("Method", selection: $m.override) { ForEach(MethodOverride.allCases) { Text($0.rawValue).tag($0) } }.frame(width: 220)
                Toggle("Dry run", isOn: $m.dryRun)
                Button("Apply selected (\(fmt(m.pickedBytes)))") { m.confirmApply() }.disabled(m.pickedGroups.isEmpty)
                if m.busy { ProgressView().controlSize(.small) }
                Spacer()
            }.disabled(m.busy)
            Text(m.message).foregroundStyle(.secondary)
            if !m.applyLog.isEmpty { ScrollView { Text(m.applyLog).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 60) }
            if let r = m.result {
                Text("Reclaimable: \(fmt(r.reclaimable_bytes)) in \(r.duplicate_files) duplicate files (\(r.group_count) groups)").bold()
                ForEach(r.roots_summary) { s in
                    HStack { PathText(path: s.root); Text("\(s.dup_files) dups, \(fmt(s.wasted)), \(s.already_deduped) already deduped").font(.caption) }
                }
                List(r.groups) { g in
                    DisclosureGroup {
                        ForEach(g.files) { f in
                            HStack {
                                PathText(path: f.path)
                                Text(f.owner + (f.ro ? " ro" : "")).font(.caption2).foregroundStyle(.secondary)
                                if f.canonical { Text("keep").font(.caption2).foregroundStyle(.green) }
                                if f.dev != g.files.first(where: { $0.canonical })?.dev { Text("other volume").font(.caption2).foregroundStyle(.orange) }
                            }.contextMenu { Button("Copy Path") { copyPath(f.path) }; Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)]) } }
                        }
                    } label: {
                        HStack {
                            Toggle("", isOn: Binding(get: { m.picked.contains(g.id) }, set: { if $0 { m.picked.insert(g.id) } else { m.picked.remove(g.id) } })).labelsHidden()
                            VStack(alignment: .leading, spacing: 1) {
                                Text((g.canonical as NSString).lastPathComponent).lineLimit(1)
                                PathText(path: g.canonical)
                            }
                            Spacer()
                            Text("\(g.files.count) files").font(.caption).foregroundStyle(.secondary)
                            Text(m.label(m.effectiveMethod(g))).font(.caption2).padding(2).background(.blue.opacity(0.2)).clipShape(RoundedRectangle(cornerRadius: 3))
                            Text(fmt(g.wasted)).monospacedDigit().frame(width: 90, alignment: .trailing)
                        }.contextMenu { Button("Copy Path") { copyPath(g.canonical) } }
                    }
                }
            }
            Spacer(minLength: 0)
        }.padding()
    }
}
