import Foundation

enum NodeAction {
    case path            // trash / delete the path
    case contents        // delete only the contents of the path (always permanent)
    case simDevice(String)
    case simRuntime(String)
    case command([String])   // run an executable (as the user) with arguments
    case none
}

final class Node: Identifiable {
    let id: String
    var name: String
    var path: String?
    var size: Int64 = 0
    var detail: String = ""
    var children: [Node]?
    var action: NodeAction = .path
    var needsAdmin = false
    var preChecked = false
    var note: String?
    init(id: String? = nil, name: String, path: String? = nil, detail: String = "", children: [Node]? = nil) {
        self.id = id ?? path ?? UUID().uuidString
        self.name = name; self.path = path; self.detail = detail; self.children = children
    }
    var leaves: [Node] {
        if let c = children, !c.isEmpty { return c.flatMap { $0.leaves } }
        return [self]
    }
}

func home() -> String { NSHomeDirectory() }
func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }
func contents(_ p: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: p)) ?? []).sorted().map { (p as NSString).appendingPathComponent($0) }
}
func mtime(_ p: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date
}
func allocatedSize(_ path: String) -> Int64 {
    let url = URL(fileURLWithPath: path)
    let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
    var total: Int64 = 0
    if let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true {
        return Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
    }
    guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true }) else { return 0 }
    for case let u as URL in en {
        if let v = try? u.resourceValues(forKeys: keys), v.isRegularFile == true {
            total += Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
        }
    }
    return total
}
func dtStr(_ d: Date?) -> String {
    guard let d else { return "" }
    let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
    return f.string(from: d)
}
func isDir(_ p: String) -> Bool { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: p, isDirectory: &d) && d.boolValue }
func numericNewest(_ names: [String]) -> String? { names.max { $0.compare($1, options: .numeric) == .orderedAscending } }
func brewPath() -> String? { ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { exists($0) } }
func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
func dateStr(_ d: Date?) -> String {
    guard let d else { return "" }
    let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none
    return f.string(from: d)
}

@discardableResult
func run(_ exe: String, _ args: [String]) -> (Int32, Data) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
    do { try p.run() } catch { return (-1, Data()) }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, d)
}
func xcrun(_ args: [String]) -> (Int32, Data) { run("/usr/bin/xcrun", args) }

func pathItem(_ p: String, name: String? = nil, checked: Bool = false, admin: Bool = false, dated: Bool = true) -> Node {
    let n = Node(name: name ?? (p as NSString).lastPathComponent, path: p, detail: dated ? dateStr(mtime(p)) : "")
    n.preChecked = checked; n.needsAdmin = admin
    return n
}

/// Builds the whole tree (without sizes except where known).
func buildTree() -> [Node] {
    let h = home()
    let fm = FileManager.default
    var cats: [Node] = []
    let dev = h + "/Library/Developer"
    func cat(_ name: String, _ items: [Node]) {
        guard !items.isEmpty else { return }
        let n = Node(id: "cat:" + name, name: name, children: items)
        let notes: [String: String] = [
            "Xcode DerivedData": dev + "/Xcode/DerivedData",
            "Simulator devices": dev + "/CoreSimulator/Devices",
            "Simulator runtimes / SDKs": "CoreSimulator runtimes and cryptex images (via simctl)",
            "Device support": dev + "/Xcode/*DeviceSupport",
            "Xcode leftovers": "Old Xcode archives, caches and leftovers (several folders)",
            "Temp (/private/tmp)": "/private/tmp",
            "$TMPDIR older than 3 days": NSTemporaryDirectory(),
            "Other dev caches": "Package-manager and tool caches (npm, gradle, cargo, pip, …)",
            "Claude Code & app leftovers": "Session scratch dirs, old CLI versions, app caches, conversation history",
            "Toolchains & environments": "Old toolchains, Gradle dists, Node versions, venvs, Android emulator images",
            "Other users": "Other accounts' caches (deleting needs admin)"]
        n.note = notes[name]
        cats.append(n)
    }

    // 1 DerivedData
    cat("Xcode DerivedData", contents(dev + "/Xcode/DerivedData").filter { !$0.hasSuffix("ModuleCache.noindex") || true }.map { pathItem($0, checked: true) })

    // 2 Simulator devices
    var sims: [Node] = []
    if let obj = (try? JSONSerialization.jsonObject(with: xcrun(["simctl", "list", "devices", "--json"]).1)) as? [String: Any],
       let devs = obj["devices"] as? [String: [[String: Any]]] {
        for (rt, list) in devs.sorted(by: { $0.key < $1.key }) {
            let rtName = rt.components(separatedBy: "SimRuntime.").last?.replacingOccurrences(of: "-", with: " ") ?? rt
            for d in list {
                guard let udid = d["udid"] as? String else { continue }
                let avail = (d["isAvailable"] as? Bool) ?? true
                let path = dev + "/CoreSimulator/Devices/" + udid
                let n = Node(id: "sim:" + udid, name: "\(d["name"] as? String ?? udid) — \(rtName)", path: path,
                             detail: "\(d["state"] as? String ?? "")\(avail ? "" : " · UNAVAILABLE")")
                n.action = .simDevice(udid); n.preChecked = !avail
                sims.append(n)
            }
        }
    }
    let sc = dev + "/CoreSimulator/Caches"
    if exists(sc) { sims.append(pathItem(sc, name: "Simulator caches")) }
    cat("Simulator devices", sims)

    // 3 Runtimes
    var rts: [Node] = []
    if let obj = (try? JSONSerialization.jsonObject(with: xcrun(["simctl", "runtime", "list", "--json"]).1)) as? [String: Any] {
        for (key, v) in obj {
            guard let d = v as? [String: Any] else { continue }
            let ident = (d["identifier"] as? String) ?? key
            let plat = (d["platformIdentifier"] as? String)?.components(separatedBy: ".").last ?? (d["runtimeIdentifier"] as? String ?? "runtime")
            let ver = d["version"] as? String ?? ""
            let n = Node(id: "rt:" + ident, name: "\(plat) \(ver) (\(d["build"] as? String ?? ""))",
                         detail: "\(d["state"] as? String ?? "")\((d["deletable"] as? Bool) == false ? " · not deletable" : "")")
            n.size = (d["sizeBytes"] as? NSNumber)?.int64Value ?? 0
            n.action = ((d["deletable"] as? Bool) == false) ? .none : .simRuntime(ident)
            rts.append(n)
        }
        rts.sort { $0.name < $1.name }
    }
    for p in contents("/Library/Developer/CoreSimulator/Profiles/Runtimes") {
        rts.append(pathItem(p, name: "Legacy: " + (p as NSString).lastPathComponent, admin: true))
    }
    cat("Simulator runtimes / SDKs", rts)

    // 4 Device support
    var ds: [Node] = []
    for plat in ["iOS", "tvOS", "watchOS", "visionOS", "macOS"] {
        let kids = contents("\(dev)/Xcode/\(plat) DeviceSupport")
        let newest = kids.map { ($0 as NSString).lastPathComponent }.max { $0.compare($1, options: .numeric) == .orderedAscending }
        for k in kids {
            let nm = (k as NSString).lastPathComponent
            ds.append(pathItem(k, name: "\(plat) \(nm)", checked: nm != newest))
        }
    }
    cat("Device support", ds)

    // 5 Xcode leftovers
    var lo: [Node] = []
    let leftPaths = [dev + "/Xcode/Archives", dev + "/Xcode/Products", h + "/Library/Caches/com.apple.dt.Xcode",
                     dev + "/XCPGDevices", dev + "/Xcode/UserData/Previews", dev + "/Xcode/UserData/IB Support",
                     h + "/Library/Logs/CoreSimulator", dev + "/Xcode/iOS Device Logs", dev + "/DeveloperDiskImages"]
    for p in leftPaths where exists(p) { lo.append(pathItem(p)) }
    for p in contents(dev + "/Xcode") where p.hasSuffix(".xcdevicesupport") { lo.append(pathItem(p)) }
    if exists("/Library/Developer/CommandLineTools") { let n = pathItem("/Library/Developer/CommandLineTools", admin: true); n.note = "Not needed while Xcode.app is installed"; lo.append(n) }
    let sel = String(data: run("/usr/bin/xcode-select", ["-p"]).1, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    for p in contents("/Applications") where (p as NSString).lastPathComponent.hasPrefix("Xcode") && p.hasSuffix(".app") {
        if !sel.hasPrefix(p + "/") { lo.append(pathItem(p, name: "Other Xcode: " + (p as NSString).lastPathComponent)) }
    }
    cat("Xcode leftovers", lo)

    // 6 Temp
    var tmp: [Node] = []
    let uid = getuid()
    let lc0 = h + "/Library/Caches"
    for p in contents("/private/tmp") {
        if (p as NSString).lastPathComponent == "claude-\(uid)" { continue }   // broken down in the Claude category
        guard let a = try? fm.attributesOfItem(atPath: p), (a[.ownerAccountID] as? NSNumber)?.uint32Value == uid,
              (a[.type] as? FileAttributeType) != .typeSocket else { continue }
        let age = Date().timeIntervalSince(a[.modificationDate] as? Date ?? Date())
        let n = pathItem(p, checked: age > 86400); n.detail = "modified " + dateStr(a[.modificationDate] as? Date)
        tmp.append(n)
    }
    cat("Temp (/private/tmp)", tmp)
    let td = NSTemporaryDirectory()
    var tt: [Node] = []
    for p in contents(td) {
        if let m = mtime(p), Date().timeIntervalSince(m) > 3 * 86400 { tt.append(pathItem(p)) }
    }
    cat("$TMPDIR older than 3 days", tt)

    // 6b Claude Code & app leftovers
    var cl: [Node] = []
    let ct = "/private/tmp/claude-\(uid)"
    for p in contents(ct + "/s") {
        var newest = mtime(p) ?? .distantPast
        if let sm = mtime(p + "/scratchpad"), sm > newest { newest = sm }
        let n = pathItem(p, name: "Session scratch " + (p as NSString).lastPathComponent, checked: Date().timeIntervalSince(newest) > 6 * 3600)
        n.detail = "modified " + dtStr(newest)
        cl.append(n)
    }
    if exists(ct + "/bash-edit-diff") { let n = pathItem(ct + "/bash-edit-diff"); n.detail = "modified " + dtStr(mtime(ct + "/bash-edit-diff")); cl.append(n) }
    let vdir = h + "/.local/share/claude/versions"
    let vnames = contents(vdir).map { ($0 as NSString).lastPathComponent }
    let newestV = numericNewest(vnames)
    let inUse = URL(fileURLWithPath: h + "/.local/bin/claude").resolvingSymlinksInPath().path
    for v in vnames {
        let p = vdir + "/" + v
        let used = URL(fileURLWithPath: p).resolvingSymlinksInPath().path == inUse
        let n = pathItem(p, name: "Claude CLI " + v, checked: v != newestV && !used)
        n.note = used ? "In use (~/.local/bin/claude)" : (v == newestV ? "Newest version" : nil)
        cl.append(n)
    }
    let ship = lc0 + "/com.anthropic.claudefordesktop.ShipIt"
    if exists(ship) { cl.append(pathItem(ship, name: "Claude desktop updater cache (ShipIt)", checked: true)) }
    for p in contents(lc0) where (p as NSString).lastPathComponent.hasPrefix("com.anthropic.") && p != ship { cl.append(pathItem(p)) }
    for p in contents(h + "/.claude/projects") {
        let n = pathItem(p, name: "Project " + (p as NSString).lastPathComponent)
        n.detail = "conversation history · " + dateStr(mtime(p))
        cl.append(n)
    }
    cat("Claude Code & app leftovers", cl)

    // 7 other caches
    var oc: [Node] = []
    let lc = h + "/Library/Caches"
    let brew = brewPath()
    var cp = ["pip", "org.swift.swiftpm/artifacts", "org.swift.swiftpm/repositories", "go-build", "Yarn", "CocoaPods"].map { lc + "/" + $0 }
    if brew == nil { cp.append(lc + "/Homebrew") }
    cp += contents(lc).filter { ($0 as NSString).lastPathComponent.hasPrefix("com.apple.dt.") && !$0.hasSuffix("com.apple.dt.Xcode") }
    cp += [h + "/.npm/_cacache", h + "/.gradle/caches", h + "/.cocoapods/repos", h + "/.cargo/registry",
           h + "/go/pkg/mod/cache/download", dev + "/Xcode/DocumentationCache",
           h + "/Library/Application Support/Claude/vm_bundles", h + "/Library/Application Support/Claude/Cache",
           h + "/Library/Application Support/Claude/Code Cache", h + "/Library/Containers/com.apple.CoreDevice.CoreDeviceService"]
    cp += contents(h + "/.cache")
    for p in cp where exists(p) { oc.append(pathItem(p, dated: false)) }
    // clang module cache (rebuilds automatically)
    let clang = ((NSTemporaryDirectory() as NSString).standardizingPath as NSString).deletingLastPathComponent + "/C/clang"
    if exists(clang) { oc.append(pathItem(clang, name: "clang module cache", checked: true, dated: false)) }
    // build outputs cached under ~/Library/Caches
    for p in contents(lc) {
        let nm = (p as NSString).lastPathComponent
        if nm.hasSuffix("-target") || isDir(p + "/target") { oc.append(pathItem(p, name: nm + " (build output?)")) }
    }
    if let brew {
        let cache = (String(data: run(brew, ["--cache"]).1, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let n = Node(id: "cmd:brew-cleanup", name: "brew cleanup", path: cache.isEmpty || !exists(cache) ? nil : cache, detail: "brew cleanup --prune=all")
        n.action = .command([brew, "cleanup", "--prune=all"]); n.note = "Size is an estimate (Homebrew cache)"
        oc.append(n)
    }
    if exists(h + "/.Trash") {
        let t = Node(name: "Empty Trash (permanent)", path: h + "/.Trash"); t.action = .contents
        oc.append(t)
    }
    cat("Other dev caches", oc)

    // 8 Toolchains & environments
    var tcs: [Node] = []
    let gd = h + "/.gradle/wrapper/dists"
    let gdists = contents(gd)
    let newestG = numericNewest(gdists.map { ($0 as NSString).lastPathComponent })
    for p in gdists { let nm = (p as NSString).lastPathComponent; tcs.append(pathItem(p, name: "Gradle dist " + nm, checked: nm != newestG)) }
    for p in [h + "/Library/Android/sdk/emulator", h + "/Library/Android/sdk/system-images"] where exists(p) { tcs.append(pathItem(p, dated: false)) }
    let rdef = ((try? String(contentsOfFile: h + "/.rustup/settings.toml", encoding: .utf8)) ?? "")
        .split(separator: "\n").first { $0.hasPrefix("default_toolchain") }?.split(separator: "\"").dropFirst().first.map(String.init)
    for p in contents(h + "/.rustup/toolchains") {
        let nm = (p as NSString).lastPathComponent
        let n = pathItem(p, name: "Rust toolchain " + nm)
        n.note = nm == rdef ? "Default toolchain" : "Non-default toolchain"
        tcs.append(n)
    }
    let nvmDir = h + "/.nvm/versions/node"
    let nodes = contents(nvmDir).map { ($0 as NSString).lastPathComponent }
    let newestN = numericNewest(nodes)
    let nvmDef = ((try? String(contentsOfFile: h + "/.nvm/alias/default", encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    for v in nodes {
        let isDef = !nvmDef.isEmpty && v.hasPrefix(nvmDef.hasPrefix("v") ? nvmDef : "v" + nvmDef)
        let n = pathItem(nvmDir + "/" + v, name: "Node " + v, checked: v != newestN && !isDef)
        n.note = isDef ? "nvm default alias" : nil
        tcs.append(n)
    }
    for p in contents(h + "/.venvs") { tcs.append(pathItem(p, name: "venv " + (p as NSString).lastPathComponent)) }
    cat("Toolchains & environments", tcs)

    // 9 Other users (readable without admin; the toolbar button adds the rest)
    var ou: [Node] = []
    let me = NSUserName()
    for u in contents("/Users") {
        let un = (u as NSString).lastPathComponent
        if un == me || un == "Shared" || un.hasPrefix(".") { continue }
        var cands = contents(u + "/.cache") + [u + "/go/pkg/mod/cache", u + "/.npm", u + "/.gradle/caches"]
        cands = cands.filter { exists($0) && fm.isReadableFile(atPath: $0) }
        for p in cands {
            let n = pathItem(p, name: un + ": " + p.dropFirst(u.count + 1), admin: true)
            ou.append(n)
        }
    }
    cat("Other users", ou)
    return cats
}
