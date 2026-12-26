import SwiftUI
import AppKit
import Foundation

// MARK: - 资源路径
enum Paths {
    static var scriptsDir: String { Bundle.main.resourcePath.map { $0 + "/scripts" } ?? "" }
    static let python = "/usr/bin/python3"
    static var vendor: String { scriptsDir + "/_vendor" }
    static var sshKey: String { scriptsDir + "/ssh/id_tesla" }
}

// MARK: - 数据模型
struct NicInfo: Decodable, Identifiable {
    let name: String; let ip: String; let mac: String
    var id: String { name }
    var label: String { "\(name) | \(ip) | \(mac.isEmpty ? "--" : mac)" }
}

struct DiskInfo: Decodable, Identifiable {
    let device: String
    let model: String?
    let sectors: Int?
    let size_gb: Double?
    let bps: Int?
    let lba: Int?
    var id: String { device }
    var label: String {
        let m = model ?? "外接盘"
        let gb = size_gb.map { String(format: "%.1f GB", $0) } ?? "?"
        let sec = sectors.map { "\($0) 扇区" } ?? "?"
        return "\(device) | \(m) | \(gb) | \(sec)"
    }
}

struct CfgItem: Decodable, Identifiable {
    let key: String; let kind: String; let module: String; let desc: String
    let def: String; let current: String; let initial: String?
    let changed: Bool; let editable: Bool
    var id: String { key }
    enum CodingKeys: String, CodingKey {
        case key, kind, module, desc, current, initial, changed, editable
        case def = "default"
    }
}

struct CfgDump: Decodable {
    let tunnel: Bool; let offline: Bool
    let total: Int; let editable: Int; let changed: Int
    let items: [CfgItem]
}

struct FileEntry: Decodable, Identifiable {
    let name: String; let path: String; let isDir: Bool
    let size: Int; let mode: String; let mtime: String?
    var id: String { path }
}

// MARK: - 后端
@MainActor
final class Backend: ObservableObject {
    // 服务状态
    @Published var httpUp = false
    @Published var sshUp = false
    @Published var tunnelUp = false
    @Published var servicesRunning = false
    @Published var statusLine = "未启动"
    @Published var logs = "（暂无日志）"

    // 网卡 / 磁盘
    @Published var nics: [NicInfo] = []
    @Published var selectedNic = ""
    @Published var disks: [DiskInfo] = []
    @Published var selectedDisk = ""
    @Published var usbMsg = ""
    @Published var busy = false

    // 配置页
    @Published var cfg: CfgDump?
    @Published var cfgLoading = false
    @Published var cfgMsg = ""

    // 自定义命令
    @Published var cmdOutput = "（等待命令）"
    @Published var cmdHistory: [String] = []

    // 文件管理
    @Published var files: [FileEntry] = []
    @Published var filePath = "/"
    @Published var fileMsg = ""
    @Published var fileText = ""

    private var agentProc: Process?
    private var revProc: Process?

    // MARK: 执行
    nonisolated static func run(_ cmd: String, env: [String: String]? = nil) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        if let env = env {
            var e = ProcessInfo.processInfo.environment
            for (k, v) in env { e[k] = v }
            p.environment = e
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (1, "run error: \(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    nonisolated static func runAsync(_ cmd: String, env: [String: String]? = nil) async -> (Int32, String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: Backend.run(cmd, env: env))
            }
        }
    }

    nonisolated static func q(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// AppleScript 的字符串字面量必须用双引号，且内部反斜杠与双引号要转义。
    /// 直接把 shell 的单引号形式塞进 `do shell script ...` 会报 -2741 语法错误。
    nonisolated static func osaq(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                  .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// 把 make_usb.py 的 JSON 结果转成用户能直接看懂的提示。
    /// 关键：不要把整段 JSON 塞进界面（会被截断，恰好丢掉最有用的字段）。
    nonisolated static func friendly(_ o: String) -> String {
        guard let s = o.range(of: "{"),
              let d = String(o[s.lowerBound...]).data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return String(o.suffix(300))
        }
        let msg = (j["msg"] as? String) ?? ""
        let log = (j["diag_log"] as? String) ?? ""
        var out = msg.isEmpty ? "写盘失败（未返回原因）" : msg
        if let euid = j["euid"] as? Int { out += "\n（进程 euid=\(euid)）" }
        if !log.isEmpty { out += "\n诊断日志：\(log)" }
        return out
    }

    func pyScript(_ name: String, _ args: [String] = []) async -> (Int32, String) {
        let a = args.map(Backend.q).joined(separator: " ")
        let cmd = "cd \(Backend.q(Paths.scriptsDir)) && \(Paths.python) \(Backend.q(name)) \(a)"
        return await Backend.runAsync(cmd, env: ["PYTHONPATH": Paths.vendor])
    }

    // MARK: 服务
    private func launch(_ script: String) -> Process? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Paths.python)
        p.arguments = [Paths.scriptsDir + "/" + script]
        p.currentDirectoryURL = URL(fileURLWithPath: Paths.scriptsDir)
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = Paths.vendor
        p.environment = env
        let logPath = Paths.scriptsDir + "/" + script + ".out"
        FileManager.default.createFile(atPath: logPath, contents: nil)
        if let fh = FileHandle(forWritingAtPath: logPath) {
            p.standardOutput = fh; p.standardError = fh
        }
        do { try p.run(); return p } catch { return nil }
    }

    func startServices(silent: Bool = false) async {
        guard !Paths.scriptsDir.isEmpty else { statusLine = "资源缺失"; return }
        statusLine = "启动中…"
        stopServices(quiet: true)
        _ = await pyScript("make_fixip.py", ["--nics", selectedNic])
        agentProc = launch("agent_server.py")
        revProc = launch("rev_ssh_server.py")
        servicesRunning = true
        statusLine = "后台服务已就绪：HTTP 8000 / 反向 SSH 2222"
        refreshStatus()
    }

    func stopServices(quiet: Bool = false) {
        agentProc?.terminate(); agentProc = nil
        revProc?.terminate(); revProc = nil
        _ = Backend.run("pkill -f agent_server.py; pkill -f rev_ssh_server.py")
        servicesRunning = false
        if !quiet { statusLine = "已停止后台服务" }
        refreshStatus()
    }

    func refreshStatus() {
        let (_, o1) = Backend.run("lsof -nP -iTCP:8000 -sTCP:LISTEN 2>/dev/null | grep -c Python")
        httpUp = (Int(o1.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0
        let (_, o2) = Backend.run("lsof -nP -iTCP:2222 -sTCP:LISTEN 2>/dev/null | grep -c Python")
        sshUp = (Int(o2.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0
        let (rc3, _) = Backend.run("nc -z -G 1 127.0.0.1 2200 2>/dev/null")
        tunnelUp = (rc3 == 0)
    }
}

extension Backend {
    // MARK: 网卡 / 磁盘
    func refreshNics() async {
        let (rc, o) = await pyScript("netinfo.py", ["--json"])
        guard rc == 0, let d = o.data(using: .utf8),
              let arr = try? JSONDecoder().decode([NicInfo].self, from: d) else { return }
        nics = arr
        if selectedNic.isEmpty || !arr.contains(where: { $0.ip == selectedNic }) {
            selectedNic = arr.first(where: { $0.ip == arr.first?.ip })?.ip ?? (arr.first?.ip ?? "")
        }
    }

    func refreshDisks() async {
        let (rc, o) = await pyScript("make_usb.py", ["--info"])
        guard rc == 0, let d = o.data(using: .utf8),
              let arr = try? JSONDecoder().decode([DiskInfo].self, from: d) else { return }
        disks = arr
        if !arr.contains(where: { $0.device == selectedDisk }) {
            selectedDisk = arr.first?.device ?? ""
        }
    }

    // MARK: 一键制作 U 盘并启动 SSH
    func createUSB() async {
        guard !selectedDisk.isEmpty else { usbMsg = "⚠️ 先选择 U 盘（点“刷新 U 盘”）"; return }
        let ip = selectedNic.isEmpty ? (nics.first?.ip ?? "") : selectedNic
        guard !ip.isEmpty else { usbMsg = "⚠️ 未探测到电脑 IP，请检查网络"; return }
        busy = true
        usbMsg = "① 准备后台服务…"
        await startServices(silent: true)
        usbMsg = "② 只写末 512 字节到 \(selectedDisk)，请输入系统密码…"
        // 用 App 自身二进制写盘（不是 python）：TCC 的授权归属是真正执行 open() 的进程，
        // 走 python 时归属 python3.13，用户在「完全磁盘访问」里给 RootSSH.app 勾选不生效。
        let exe = Bundle.main.executablePath ?? Paths.scriptsDir + "/../MacOS/RootSSH"
        let inner = "\(Backend.q(exe)) --write-tail \(Backend.q(selectedDisk)) \(Backend.q(ip))"
        let osa = "do shell script \(Backend.osaq(inner)) with administrator privileges"
        let (rc, o) = Backend.run("osascript -e \(Backend.q(osa))")
        busy = false
        if o.contains("-128") { usbMsg = "已取消写入。"; return }
        if rc == 0 && o.contains("\"ok\": true") {
            usbMsg = "✅ 制作成功：只写末 512 字节，未清空 U 盘。插到车机 USB 口，等 3~5 秒再拔掉。"
        } else {
            usbMsg = "❌ 制作失败：\n\(Backend.friendly(o))"
        }
    }

    func inspectDisk() async {
        guard !selectedDisk.isEmpty else { usbMsg = "⚠️ 先选择 U 盘"; return }
        let py = "\(Paths.python) \(Backend.q(Paths.scriptsDir + "/make_usb.py")) --inspect \(Backend.q(selectedDisk))"
        let script = "cd \(Backend.q(Paths.scriptsDir)) && " + py
        let osa = "do shell script \(Backend.osaq(script)) with administrator privileges"
        let (_, o) = Backend.run("osascript -e \(Backend.q(osa))")
        usbMsg = "扇区检查：\n" + o
    }

    func restoreDisk() async {
        guard !selectedDisk.isEmpty else { usbMsg = "⚠️ 先选择 U 盘"; return }
        let py = "\(Paths.python) \(Backend.q(Paths.scriptsDir + "/make_usb.py")) --restore \(Backend.q(selectedDisk))"
        let script = "cd \(Backend.q(Paths.scriptsDir)) && " + py
        let osa = "do shell script \(Backend.osaq(script)) with administrator privileges"
        let (_, o) = Backend.run("osascript -e \(Backend.q(osa))")
        usbMsg = "恢复原扇区：\n" + o
    }

    // MARK: Root SSH
    func openRootSSH() {
        let inner = "ssh -i \(Paths.sshKey) -p 2200 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1"
        let esc = inner.replacingOccurrences(of: "\"", with: "\\\"")
        let osa = "tell application \"Terminal\" to do script \"\(esc)\"\ntell application \"Terminal\" to activate"
        _ = Backend.run("osascript -e \(Backend.q(osa))")
    }

    // MARK: 日志
    func refreshLogs() {
        let (_, o) = Backend.run("cd \(Backend.q(Paths.scriptsDir)) && tail -n 40 rev_ssh_server.py.out agent_server.py.out rev_ssh.log agent_srv.log 2>/dev/null")
        logs = o.isEmpty ? "（暂无日志）" : o
    }

    // MARK: 车机配置开关
    func loadConfig() async {
        cfgLoading = true; cfgMsg = "正在读取内置配置表 / 车机当前值…"
        let (rc, o) = await pyScript("car_config.py", ["--dump"])
        cfgLoading = false
        guard rc == 0, let d = o.data(using: .utf8),
              let dump = try? JSONDecoder().decode(CfgDump.self, from: d) else {
            cfgMsg = "读取失败"; return
        }
        cfg = dump
        cfgMsg = dump.offline ? "离线：内置配置表已载入（写入需隧道连通）" : "已从车机读取当前值"
        if dump.offline {
            cfgMsg = "离线：内置配置表已载入，隧道连通后自动读取车机当前值"
        } else {
            cfgMsg = "已读取车机当前值（共 \(dump.total) 项，可改 \(dump.editable)）"
        }
    }

    func writeConfig(_ key: String, _ value: String) async {
        cfgMsg = "写入 \(key) = \(value) …"
        let (rc, o) = await pyScript("car_config.py", ["--write", key, value])
        guard rc == 0, let d = o.data(using: .utf8),
              let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            cfgMsg = "写入失败"; return
        }
        if (r["ok"] as? Bool) == true {
            cfgMsg = "✅ \(key) 已写入并回读校验通过"
        } else {
            cfgMsg = "❌ 写入未生效：\(r["msg"] as? String ?? "sdv 返回异常")"
        }
        await loadConfig()
    }

    func restoreConfig(_ key: String) async {
        cfgMsg = "还原 \(key) 初读值…"
        let (rc, o) = await pyScript("car_config.py", ["--restore", key])
        if rc == 0 { cfgMsg = "已还原 \(key)" }
        _ = o
        await loadConfig()
    }

    func exportConfig(dest: String) async {
        let (rc, o) = await pyScript("car_config.py", ["--export", dest])
        _ = o
        cfgMsg = rc == 0 ? "已导出到：\(dest)" : "导出失败"
    }
}

extension Backend {
    // 车机上执行（经反向 SSH 隧道 2200）
    func ssh(_ inner: String) async -> (Int32, String) {
        let s = "cd \(Backend.q(Paths.scriptsDir)) && ssh -i ssh/id_tesla -p 2200 " +
                "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 " +
                "root@127.0.0.1 \(Backend.q(inner))"
        return await Backend.runAsync(s)
    }

    // MARK: 自定义命令
    func runRemote(_ cmd: String) async {
        let c = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        if !cmdHistory.contains(c) { cmdHistory.insert(c, at: 0) }
        let (rc, o) = await ssh(c)
        let tag = rc != 0 ? "\n[exit \(rc)]" : ""
        cmdOutput += "\n\n$ \(c)\n\(o)\(tag)"
    }

    // MARK: 文件管理
    func listFiles(_ path: String) async {
        filePath = path
        let inner = "cd \(Backend.q(path)) 2>/dev/null && for f in * .*; do " +
            "case \"$f\" in .|..) continue;; esac; [ -e \"$f\" ] || continue; " +
            "if [ -d \"$f\" ]; then t=d; else t=f; fi; " +
            "sz=$(wc -c <\"$f\" 2>/dev/null); echo \"$t|$sz|$f\"; done"
        let (rc, o) = await ssh(inner)
        guard rc == 0 else { fileMsg = "无法进入 \(path)"; files = []; return }
        var out: [FileEntry] = []
        var p = path
        if !p.hasSuffix("/") { p += "/" }
        for line in o.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let isDir = parts[0] == "d"
            let sz = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            let name = String(parts[2])
            if name.isEmpty { continue }
            out.append(FileEntry(name: name, path: p + name, isDir: isDir, size: sz, mode: "", mtime: nil))
        }
        out.sort { ($0.isDir ? 0 : 1, $0.name) < ($1.isDir ? 0 : 1, $1.name) }
        files = out
        fileMsg = "\(path)（\(out.count) 项）"
    }

    func readFile(_ path: String) async {
        let (rc, o) = await ssh("stat -c '%s' \(Backend.q(path)) 2>/dev/null; echo __CUT__; cat \(Backend.q(path))")
        if rc != 0 { fileMsg = "读取失败"; return }
        let segs = o.components(separatedBy: "__CUT__")
        let head = (segs.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let size = Int(head.split(separator: "\n").last.map(String.init) ?? "") ?? 0
        var body = segs.count > 1 ? segs[1] : ""
        if body.hasPrefix("\n") { body.removeFirst() }
        if size > 2_000_000 { fileMsg = "文件超过 2 MB，请用导出"; return }
        fileText = body
        fileMsg = "已打开 \(path)"
    }

    func saveFile(_ path: String) async {
        let b64 = Data(fileText.utf8).base64EncodedString()
        let (rc, o) = await ssh("cp -f \(Backend.q(path)) \(Backend.q(path + ".bak")) 2>/dev/null; echo \(Backend.q(b64)) | base64 -d > \(Backend.q(path))")
        fileMsg = rc == 0 ? "已保存（原文件备份为 .bak）" : "保存失败：\(o)"
    }

    func exportFile(_ path: String) async {
        let (rc, o) = await ssh("base64 \(Backend.q(path)) 2>/dev/null")
        guard rc == 0 else { fileMsg = "导出失败"; return }
        let b64 = o.replacingOccurrences(of: "\n", with: "")
        guard let data = Data(base64Encoded: b64) else { fileMsg = "导出解码失败"; return }
        let name = (path as NSString).lastPathComponent
        let dest = NSHomeDirectory() + "/Desktop/" + name
        try? data.write(to: URL(fileURLWithPath: dest))
        fileMsg = "已导出到：\(dest)"
    }

    func uploadFile(localPath: String, remoteDir: String) async {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: localPath)) else { fileMsg = "读取本地文件失败"; return }
        let b64 = data.base64EncodedString()
        let name = (localPath as NSString).lastPathComponent
        var dir = remoteDir; if !dir.hasSuffix("/") { dir += "/" }
        let (rc, _) = await ssh("echo \(Backend.q(b64)) | base64 -d > \(Backend.q(dir + name))")
        fileMsg = rc == 0 ? "已上传到 \(dir + name)" : "上传失败"
        await listFiles(remoteDir)
    }
}

// MARK: - 页签
enum Page: String, CaseIterable, Identifiable {
    case home, config, cmd, files, ai
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home:   return "U 盘 / SSH 通道"
        case .config: return "车机配置开关"
        case .cmd:    return "自定义命令"
        case .files:  return "文件管理"
        case .ai:     return "AI 帮改"
        }
    }
    var num: String {
        switch self {
        case .home: return "①"; case .config: return "②"; case .cmd: return "③"
        case .files: return "④"; case .ai: return "⑤"
        }
    }
    var icon: String {
        switch self {
        case .home:   return "externaldrive.connected.to.line.below"
        case .config: return "switch.2"
        case .cmd:    return "terminal"
        case .files:  return "folder"
        case .ai:     return "sparkles"
        }
    }
}

struct ContentView: View {
    @StateObject private var backend = Backend()
    @State private var page: Page? = Page(rawValue: ProcessInfo.processInfo.environment["ROOTSSH_PAGE"] ?? "") ?? .home

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Page.allCases) { p in
                    Button { page = p } label: {
                        HStack(spacing: 8) {
                            Image(systemName: p.icon).frame(width: 20)
                            Text("\(p.num) \(p.title)")
                            Spacer()
                        }
                        .padding(.vertical, 7).padding(.horizontal, 12)
                        .background(page == p ? Color.accentColor.opacity(0.16) : Color.clear)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                Spacer()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tesla 一键 Root + SSH 通道").font(.caption).bold()
                    Text("macOS 移植版 · 无卡密").font(.caption2).foregroundStyle(.secondary)
                }.padding(12)
            }
            .padding(.top, 10)
            .frame(width: 216)
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            Group {
                switch page ?? .home {
                case .home:   HomeView(backend: backend)
                case .config: ConfigView(backend: backend)
                case .cmd:    CmdView(backend: backend)
                case .files:  FilesView(backend: backend)
                case .ai:     AIView(backend: backend)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 1080, minHeight: 700)
        .onAppear {
            backend.refreshStatus()
            Task { await backend.refreshNics(); await backend.refreshDisks() }
            Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                Task { @MainActor in backend.refreshStatus() }
            }
        }
    }
}

// MARK: - ① U 盘 / SSH 通道
struct HomeView: View {
    @ObservedObject var backend: Backend
    @State private var timer: Timer?

    private var curNic: NicInfo? { backend.nics.first { $0.ip == backend.selectedNic } }
    private var curDisk: DiskInfo? { backend.disks.first { $0.device == backend.selectedDisk } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tesla 一键 Root + SSH 通道").font(.largeTitle).bold()
                    Text("一键制作 U 盘触发盘、启动 HTTP + 反向 SSH；SSH 连通后自动读取车机配置表并生成可改开关。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("网卡").frame(width: 44, alignment: .leading)
                            Picker("", selection: $backend.selectedNic) {
                                if backend.nics.isEmpty { Text("未检测到网卡").tag("") }
                                ForEach(backend.nics) { n in Text(n.label).tag(n.ip) }
                            }.labelsHidden()
                            Button("刷新") { Task { await backend.refreshNics() } }
                        }
                        Text("电脑 IP：\(curNic?.ip ?? "—")    MAC：\(curNic?.mac ?? "—")    （自动尝试全部 IP）")
                            .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    }.padding(4)
                } label: { Label("1. 电脑网络（车机必须和电脑在同一个 Wi-Fi）", systemImage: "wifi") }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("U 盘").frame(width: 44, alignment: .leading)
                            Picker("", selection: $backend.selectedDisk) {
                                if backend.disks.isEmpty { Text("未检测到外接盘").tag("") }
                                ForEach(backend.disks) { d in Text(d.label).tag(d.device) }
                            }.labelsHidden()
                            Button("刷新 U 盘") { Task { await backend.refreshDisks() } }
                        }
                        Text("目标 LBA = \(curDisk?.lba.map(String.init) ?? "—")（总扇区 \(curDisk?.sectors.map(String.init) ?? "—") - 2，扇区 \(curDisk?.bps.map(String.init) ?? "512") 字节），只写末尾 512 字节，不会清空文件")
                            .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("扇区检查") { Task { await backend.inspectDisk() } }
                            Button("恢复 U 盘原扇区") { Task { await backend.restoreDisk() } }
                        }
                    }.padding(4)
                } label: { Label("2. 专用 U 盘（只写末尾 N-2 扇区，不会清空现有文件）", systemImage: "sdcard") }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Button {
                                Task { await backend.createUSB() }
                            } label: { Label("一键制作 U 盘并启动 SSH", systemImage: "bolt.fill").frame(minWidth: 180) }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .disabled(backend.busy || backend.selectedDisk.isEmpty)

                            Button("只启动 SSH 通道") { Task { await backend.startServices() } }
                                .controlSize(.large)
                            Button("进入 Root SSH") { backend.openRootSSH() }
                                .controlSize(.large).disabled(!backend.tunnelUp)
                            Button("检查状态") { backend.refreshStatus() }.controlSize(.large)
                        }
                        HStack(spacing: 8) {
                            Button(role: .destructive) { backend.stopServices() } label: { Text("停止后台服务") }
                            Text(statusText).font(.callout)
                        }.padding(.top, 2)
                        if backend.busy { ProgressView().controlSize(.small) }
                        if !backend.usbMsg.isEmpty {
                            Text(backend.usbMsg).font(.callout).foregroundStyle(.secondary)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Text("日志").font(.caption).foregroundStyle(.secondary)
                        ScrollView {
                            Text(backend.logs).font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(8)
                        }
                        .frame(height: 210)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    }.padding(4)
                } label: { Label("3. 一键操作", systemImage: "gearshape.2") }

                Text("用法：插好专用 U 盘 → 点「一键制作」→ 把 U 盘插到车机等 3~5 秒再拔掉 → 通道连通后自动读取配置。电脑和车机必须在同一个可互通的 Wi-Fi；换 Wi-Fi 后要重新制作一次 U 盘。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(22)
        }
        .onAppear {
            backend.refreshLogs()
            timer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: true) { _ in
                Task { @MainActor in backend.refreshLogs() }
            }
        }
        .onDisappear { timer?.invalidate() }
    }

    private var statusText: String {
        "HTTP 8000：\(backend.httpUp ? "正常" : "未启动")   |   反向 SSH 2222：\(backend.sshUp ? "正常" : "未启动")   |   车机隧道 2200：\(backend.tunnelUp ? "已连通" : "未连接")"
    }
}

// MARK: - ② 车机配置开关
struct ConfigView: View {
    @ObservedObject var backend: Backend
    @State private var search = ""
    @State private var kindFilter = "全部大类"
    @State private var moduleFilter = "全部模块"
    @State private var editableOnly = true
    @State private var liveMonitor = false
    @State private var selectedKey: String?
    @State private var timer: Timer?

    private var items: [CfgItem] { backend.cfg?.items ?? [] }
    private var kinds: [String] { ["全部大类"] + Array(Set(items.map { $0.kind })).sorted() }
    private var modules: [String] { ["全部模块"] + Array(Set(items.map { $0.module })).sorted() }
    private var filtered: [CfgItem] {
        items.filter { it in
            (kindFilter == "全部大类" || it.kind == kindFilter) &&
            (moduleFilter == "全部模块" || it.module == moduleFilter) &&
            (!editableOnly || it.editable) &&
            (search.isEmpty || it.key.localizedCaseInsensitiveContains(search)
             || it.desc.contains(search) || it.module.contains(search))
        }
    }
    private var selectedItem: CfgItem? { items.first { $0.key == selectedKey } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("车机配置开关").font(.largeTitle).bold()
            Text("SSH 通道连通后自动读取车机全量配置表并生成可改开关。")
                .font(.subheadline).foregroundStyle(.secondary)

            // 工具条
            HStack(spacing: 10) {
                Text("搜索").foregroundStyle(.secondary)
                TextField("键名 / 中文说明 / 模块", text: $search)
                    .textFieldStyle(.roundedBorder).frame(width: 220)
                Picker("", selection: $kindFilter) { ForEach(kinds, id: \.self) { Text($0) } }
                    .labelsHidden().frame(width: 120)
                Picker("", selection: $moduleFilter) { ForEach(modules, id: \.self) { Text($0) } }
                    .labelsHidden().frame(width: 140)
                Toggle("只看可改", isOn: $editableOnly)
                Toggle("实时监听", isOn: $liveMonitor)
                Spacer()
                Button { Task { await backend.loadConfig() } } label: { Label("重新读取", systemImage: "arrow.clockwise") }
            }

            // 状态行
            HStack {
                Text(backend.cfgMsg.isEmpty ? "离线：内置配置表已载入，SSH 通道连通后自动读取车机当前值" : backend.cfgMsg)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let c = backend.cfg {
                    Text("显示 \(filtered.count)/\(c.total)   |   可改 \(c.editable)   |   已改 \(c.changed)")
                        .font(.caption).bold()
                }
                if backend.cfgLoading { ProgressView().controlSize(.small) }
            }

            // 表格
            Table(filtered, selection: $selectedKey) {
                TableColumn("可改") { it in Text(it.editable ? "是" : "否").foregroundStyle(it.editable ? .primary : .secondary) }.width(44)
                TableColumn("原始键名") { it in Text(it.key).font(.system(.caption, design: .monospaced)) }.width(min: 240, ideal: 300)
                TableColumn("当前值") { it in Text(valText(it.current)).foregroundStyle(valColor(it.current)) }.width(80)
                TableColumn("中文说明") { it in Text(it.desc) }
                TableColumn("模块") { it in Text(it.module).foregroundStyle(.secondary) }.width(90)
            }
            .frame(minHeight: 260)

            // 选中项操作区
            GroupBox {
                if let it = selectedItem {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(it.key).font(.headline).textSelection(.enabled)
                        Text("[\(it.kind) / \(it.module)] \(it.desc)")
                            .font(.callout).foregroundStyle(.secondary)
                        HStack(spacing: 20) {
                            Text("车机当前值：\(valText(it.current))").font(.callout)
                            Text("初读值：\(it.initial.map(valText) ?? "尚未读取车机")").font(.callout).foregroundStyle(.secondary)
                            if it.changed { Text("已改动").font(.caption).foregroundStyle(.orange) }
                        }
                        HStack(spacing: 10) {
                            Button { Task { await backend.writeConfig(it.key, "true") } }
                                label: { Text("✓ 已打开 (true)").frame(minWidth: 110) }
                                .buttonStyle(.borderedProminent).tint(it.current.lowercased() == "true" ? .green : .gray)
                            Button { Task { await backend.writeConfig(it.key, "false") } }
                                label: { Text("关闭 (false)").frame(minWidth: 110) }
                                .buttonStyle(.borderedProminent).tint(it.current.lowercased() == "false" ? .red : .gray)
                            Spacer()
                        }
                        HStack(spacing: 10) {
                            Button("还原此项初读值") { Task { await backend.restoreConfig(it.key) } }
                                .disabled(it.initial == nil)
                            Button("一键还原初读值") { Task { await restoreAll() } }
                            Button("导出当前表") { exportTable() }
                        }
                        Text("改动前自动记录旧值，初读值保存在 backups；部分派生开关重启后可能自动恢复。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("选中上方任意一项，即可改开关 / 还原 / 导出。")
                        .foregroundStyle(.secondary).padding(10)
                }
            }

            if !backend.cfgMsg.isEmpty {
                Text(backend.cfgMsg).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .onAppear {
            if backend.cfg == nil { Task { await backend.loadConfig() } }
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                Task { @MainActor in
                    if liveMonitor, backend.tunnelUp { await backend.loadConfig() }
                }
            }
        }
        .onDisappear { timer?.invalidate() }
    }

    private func restoreAll() async {
        guard let c = backend.cfg else { return }
        for it in c.items where it.changed {
            await backend.restoreConfig(it.key)
        }
        await backend.loadConfig()
    }

    private func exportTable() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "车机配置表.csv"
        p.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/Desktop")
        if p.runModal() == .OK, let url = p.url {
            Task { await backend.exportConfig(dest: url.path) }
        }
    }

    private func valText(_ v: String) -> String {
        let l = v.lowercased()
        if l == "true" || l == "1" { return "开 (true)" }
        if l == "false" || l == "0" { return "关 (false)" }
        return v
    }
    private func valColor(_ v: String) -> Color {
        let l = v.lowercased()
        if l == "true" || l == "1" { return .green }
        if l == "false" || l == "0" { return .secondary }
        return .primary
    }
}

// MARK: - ③ 自定义命令
struct CmdView: View {
    @ObservedObject var backend: Backend
    @State private var input = ""
    @State private var hi = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自定义命令").font(.largeTitle).bold()
            Text("输入任意单行 Linux 命令，按 Enter 或点「发送 (Enter)」，通过 SSH 在车机上执行，输出/报错实时显示。")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text("快捷填入：").foregroundStyle(.secondary)
                Button("系统信息") { input = "cat /proc/version" }
                Button("磁盘空间") { input = "df" }
                Button("内存信息") { input = "cat /proc/meminfo" }
                Button("配置表") { input = "/usr/local/bin/ldvs | head -n 30" }
                Spacer()
                Button("停止") { backend.cmdOutput += "\n[已请求停止]" }.disabled(!backend.tunnelUp)
            }
            HStack(spacing: 8) {
                TextField("输入车机命令，如：cat /proc/version", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { send() }
                    .onKeyPress(.upArrow) {
                        if hi < backend.cmdHistory.count { hi += 1; input = backend.cmdHistory[hi - 1] }
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        if hi > 1 { hi -= 1; input = backend.cmdHistory[hi - 1] } else { hi = 0; input = "" }
                        return .handled
                    }
                Button { send() } label: { Label("发送 (Enter)", systemImage: "paperplane.fill") }
                    .buttonStyle(.borderedProminent)
                    .disabled(input.isEmpty || !backend.tunnelUp)
            }
            ScrollView {
                Text(backend.cmdOutput).font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(20)
    }

    private func send() {
        let c = input; input = ""; hi = 0
        Task { await backend.runRemote(c) }
    }
}

// MARK: - ④ 文件管理
struct FilesView: View {
    @ObservedObject var backend: Backend
    @State private var pathField = "/home/tesla"
    @State private var selID: String?

    private var selectedFile: FileEntry? { backend.files.first { $0.path == selID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("文件管理").font(.largeTitle).bold()
            Text("浏览 / 编辑 / 导出 / 上传车机文件（需隧道连通）。保存前自动生成 .bak 备份。")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("↑ 上一级") { up() }
                Button("刷新") { Task { await backend.listFiles(backend.filePath) } }
                TextField("路径，如 /home/tesla", text: $pathField)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await backend.listFiles(pathField) } }
                Button("前往") { Task { await backend.listFiles(pathField) } }
            }
            HStack(spacing: 8) {
                Text("常用：").foregroundStyle(.secondary)
                ForEach(["/", "/home/tesla", "/etc", "/usr/local/bin", "/tmp"], id: \.self) { p in
                    Button(p) { pathField = p; Task { await backend.listFiles(p) } }.controlSize(.small)
                }
                Spacer()
                Button("导出选中") {
                    if let f = selectedFile, !f.isDir { Task { await backend.exportFile(f.path) } }
                }.disabled((selectedFile?.isDir ?? true))
                Button("上传文件…") { upload() }
            }
            Text(backend.fileMsg).font(.caption).foregroundStyle(.secondary)
            HSplitView {
                List(backend.files, selection: $selID) { f in
                    Label(f.isDir ? f.name : f.name, systemImage: f.isDir ? "folder" : "doc.text")
                        .onTapGesture(count: 2) { open(f) }
                        .tag(f.path)
                }
                .frame(minWidth: 260, idealWidth: 300)
                VStack(spacing: 0) {
                    HStack {
                        Text(selectedFile?.name ?? "（双击左侧文件打开 / 文件夹进入）").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("保存") {
                            if let f = selectedFile, !f.isDir { Task { await backend.saveFile(f.path) } }
                        }.disabled(selectedFile == nil || (selectedFile?.isDir ?? true))
                            .controlSize(.small)
                    }.padding(6)
                    Divider()
                    TextEditor(text: $backend.fileText)
                        .font(.system(.body, design: .monospaced))
                }
                .frame(minWidth: 420)
            }
        }
        .padding(20)
        .onAppear { Task { await backend.listFiles(pathField) } }
    }

    private func up() {
        let par = (backend.filePath as NSString).deletingLastPathComponent
        let np = par.isEmpty ? "/" : par
        pathField = np
        Task { await backend.listFiles(np) }
    }
    private func open(_ f: FileEntry) {
        if f.isDir { pathField = f.path; Task { await backend.listFiles(f.path) } }
        else { Task { await backend.readFile(f.path) } }
    }
    private func upload() {
        let p = NSOpenPanel(); p.allowsMultipleSelection = false
        if p.runModal() == .OK, let u = p.url {
            Task { await backend.uploadFile(localPath: u.path, remoteDir: backend.filePath) }
        }
    }
}

// MARK: - ⑤ AI 帮改
struct AIView: View {
    @ObservedObject var backend: Backend
    @AppStorage("ai_base") private var base = "https://你的中转/v1"
    @AppStorage("ai_key") private var key = ""
    @AppStorage("ai_model") private var model = ""
    @State private var req = ""
    @State private var candidates: [CfgItem] = []
    @State private var picked = Set<String>()
    @State private var msg = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("AI 帮改").font(.largeTitle).bold()
                Text("用你自己的 OpenAI 兼容 API 中转。AI 只从内置候选里选可改项，写入仍走车机 sdv，并回读校验；车机离线时不能写入。")
                    .font(.subheadline).foregroundStyle(.secondary)

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack { Text("中转地址").frame(width: 66, alignment: .leading)
                            TextField("https://你的中转/v1", text: $base).textFieldStyle(.roundedBorder) }
                        HStack { Text("API Key").frame(width: 66, alignment: .leading)
                            TextField("sk-...", text: $key).textFieldStyle(.roundedBorder) }
                        HStack { Text("模型").frame(width: 66, alignment: .leading)
                            TextField("自动 / 不填", text: $model).textFieldStyle(.roundedBorder) }
                        HStack(spacing: 8) {
                            Button("自动检测模型和推理等级") { test() }
                            Button("测试连接") { test() }
                            Button("填入示例") {
                                base = "https://你的中转/v1"; key = "sk-填你自己的"; model = ""
                                msg = "示例仅用于看界面，请换成真实配置"
                            }
                            Spacer()
                        }
                    }.padding(6)
                } label: { Label("API 配置（只保存在本机，不打包进 EXE，不上传）", systemImage: "key") }

                HStack(spacing: 8) {
                    Text("需求").frame(width: 44, alignment: .leading)
                    TextField("例如：打开摄像头实时查看 / 把语言改成英文", text: $req)
                        .textFieldStyle(.roundedBorder).onSubmit { match() }
                    Button("匹配候选") { match() }.buttonStyle(.borderedProminent)
                }
                HStack(spacing: 8) {
                    Text("快捷：").foregroundStyle(.secondary)
                    Button("摄像头实时查看") { req = "摄像头实时查看"; match() }
                    Button("改成英文") { req = "把语言改成英文"; match() }
                    Button("语音助手") { req = "语音助手"; match() }
                }
                if !msg.isEmpty { Text(msg).font(.caption).foregroundStyle(.secondary) }

                if !candidates.isEmpty {
                    Text("匹配到 \(candidates.count) 个候选（勾选后点确认写入）").font(.callout).bold()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(candidates) { it in
                                HStack {
                                    Toggle("", isOn: Binding(
                                        get: { picked.contains(it.key) },
                                        set: { on in if on { picked.insert(it.key) } else { picked.remove(it.key) } }))
                                        .labelsHidden()
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(it.key).font(.system(.caption, design: .monospaced))
                                        Text(it.desc).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(it.current).font(.caption).foregroundStyle(.secondary)
                                }.padding(4)
                            }
                        }
                    }.frame(maxHeight: 220)
                    Button("确认写入（\(picked.count) 项）") {
                        let ks = Array(picked)
                        Task {
                            for k in ks { await backend.writeConfig(k, "true") }
                            msg = "已写入 \(ks.count) 项"
                        }
                    }.buttonStyle(.borderedProminent).disabled(picked.isEmpty || !backend.tunnelUp)
                }
            }.padding(20)
        }
        .onAppear { if backend.cfg == nil { Task { await backend.loadConfig() } } }
    }

    private func match() {
        let q = req.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return }
        let words = q.lowercased().split(whereSeparator: { " ，,;；/、".contains($0) }).map(String.init)
        let items = backend.cfg?.items ?? []
        candidates = items.filter { it in
            let hay = (it.key + " " + it.desc + " " + it.module).lowercased()
            if words.contains(where: { w in !w.isEmpty && hay.contains(w) }) { return true }
            if q.contains("摄像头") && it.key.lowercased().contains("camera") { return true }
            if q.contains("语音") && it.desc.contains("语音") { return true }
            if q.contains("召唤") && it.desc.contains("召唤") { return true }
            return false
        }
        picked = Set(candidates.prefix(3).map { $0.key })
        msg = "匹配到 \(candidates.count) 个候选"
    }

    private func test() {
        let u = base.hasSuffix("/") ? base + "models" : base + "/models"
        guard let url = URL(string: u) else { msg = "中转地址无效"; return }
        var r = URLRequest(url: url)
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        Task {
            do {
                let (data, resp) = try await URLSession.shared.data(for: r)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                await MainActor.run { msg = code == 200 ? "连接成功（返回 \(data.count) 字节）" : "HTTP \(code)" }
            } catch {
                await MainActor.run { msg = "连接失败：\(error.localizedDescription)" }
            }
        }
    }
}

// MARK: - App
@main
struct RootSSHApp: App {
    init() {
        // 隐藏子命令：以 RootSSH.app 自身身份写盘（TCC 归属才会是本 App）。
        // 用法：RootSSH --write-tail /dev/rdiskN "IP1 IP2" [--no-root-check]
        let a = CommandLine.arguments
        if a.count >= 3, a[1] == "--write-tail" {
            let ips = a.count >= 4 ? a[3] : ""
            print(DiskWriter.runJSON(dev: a[2], cmd: RootSSHApp.triggerCmd(ips)))
            exit(0)
        }
        if a.count >= 2, a[1] == "--write-probe" {
            // 只探测能否以写方式打开整盘设备，不写入任何字节；顺带报告签名身份
            let dev = a.count >= 3 ? a[2] : ""
            let r = DiskWriter.openRW(dev)
            let s = DiskWriter.signatureInfo()
            let euid = geteuid()
            var hint = ""
            if r.fd == nil {
                if euid == 0 {
                    hint = "已是 root 仍被拒 → 本 App 的完全磁盘访问授权无效或未生效。"
                         + "ad-hoc 签名每次重新构建 CDHash 都会变，旧授权条目会显示勾选但匹配不上。"
                         + "请先在「完全磁盘访问」里删掉所有 RootSSH 条目，重新添加当前 App，然后彻底退出重开。"
                } else {
                    hint = "当前不是 root（euid=\(euid)）。整盘设备对非 root 一律 EPERM，请用管理员权限运行。"
                }
            }
            let exe = DiskWriter.esc(Bundle.main.executablePath ?? "")
            let cd = DiskWriter.esc(s.cdhash)
            let bid = DiskWriter.esc(s.id)
            let pp = DiskWriter.esc(r.path)
            let er = DiskWriter.esc(r.errs.joined(separator: "；"))
            let ht = DiskWriter.esc(hint)
            let okv = (r.fd != nil)
            let isroot = (euid == 0)
            var j = "{"
            j += "\"euid\": \(euid), "
            j += "\"is_root\": \(isroot), "
            j += "\"exe\": \"\(exe)\", "
            j += "\"cdhash\": \"\(cd)\", "
            j += "\"adhoc\": \(s.adhoc), "
            j += "\"bundle_id\": \"\(bid)\", "
            j += "\"ok\": \(okv), "
            j += "\"path\": \"\(pp)\", "
            j += "\"errs\": \"\(er)\", "
            j += "\"hint\": \"\(ht)\"}"
            print(j)
            if let f = r.fd { close(f) }
            exit(0)
        }
    }

    /// 与 make_usb.py 的 trigger_cmd 完全一致
    static func triggerCmd(_ ips: String) -> String {
        let list = ips.split(separator: " ").joined(separator: " ")
        return "/bin/sh -c 'for H in \(list); do "
             + "curl -fsS -m 3 -o /home/tesla/fixip.sh http://$H:8000/fixip.sh && break; "
             + "done; chmod 755 /home/tesla/fixip.sh && sh /home/tesla/fixip.sh'"
    }

    var body: some Scene {
        WindowGroup { ContentView() }
            .defaultSize(width: 1220, height: 800)
            .windowResizability(.contentMinSize)
    }
}
