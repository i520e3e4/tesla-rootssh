import Foundation

// MARK: - 原生写盘（不经 python 子进程）
//
// 为什么必须在 App 二进制里做：
// TCC 的授权归属是「真正发起 open() 的那个进程」。日志实测显示，经 python 子进程
// 写 /dev/rdiskN 时 tccd 记录的 responsible_path 是 python3.13 而不是 RootSSH.app，
// 于是用户在「完全磁盘访问」里给 RootSSH.app 勾选再多也不生效——那条路径压根不在
// RootSSH.app 的授权名下。把 open/write 搬进本进程后归属即 RootSSH.app，
// 用户已有的 FDA 授权直接生效。
//
// 落点算法与 usbdisk.py 的 _payload_offset 一致：
//   off = (total / 512 - 2) * 512;  sectorOff = off / bps * bps
// 即「总 512B 扇区数 - 2」，再按设备真实扇区大小对齐（4Kn 盘同样正确）。

enum DiskWriter {

    static let sig = Array("Intel Raid ISM Cfg Sig. ".utf8)

    // DKIOCGETBLOCKSIZE  = _IOR('d', 24, uint32_t)
    // DKIOCGETBLOCKCOUNT = _IOR('d', 25, uint64_t)
    static let IOC_BLOCKSIZE: UInt = 0x4004_6418
    static let IOC_BLOCKCOUNT: UInt = 0x4008_6419

    /// 构造 512 字节载荷扇区（与 usbdisk.build_payload_sector 等价）
    static func buildPayload(_ cmd: String) -> [UInt8]? {
        var b = sig
        b.append(0x0A)
        b.append(contentsOf: Array("E:REMOVE_CMD=".utf8))
        b.append(contentsOf: Array(cmd.utf8))
        b.append(0x0A)
        guard b.count <= 512 else { return nil }
        b.append(contentsOf: [UInt8](repeating: 0, count: 512 - b.count))
        return b
    }

    /// 设备总字节数与逻辑扇区大小，走 ioctl 而非 WMI/diskutil 猜测
    static func geometry(_ dev: String) -> (total: Int, bps: Int)? {
        let fd = open(dev, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var bps: UInt32 = 0
        guard ioctl(fd, IOC_BLOCKSIZE, &bps) == 0, bps > 0 else { return nil }
        var count: UInt64 = 0
        guard ioctl(fd, IOC_BLOCKCOUNT, &count) == 0, count > 0 else { return nil }
        return (Int(count) * Int(bps), Int(bps))
    }

    /// 载荷落点（扇区字节偏移、扇区内偏移、LBA）
    static func payloadOffset(total: Int, bps: Int) -> (off: Int, inSector: Int, lba: Int) {
        let o = (total / 512 - 2) * 512
        let sectorOff = o / bps * bps
        return (sectorOff, o - sectorOff, sectorOff / bps)
    }

    /// 两条设备路径都试。raw(/dev/rdiskN) 与 buffered(/dev/diskN) 是独立的打开路径，
    /// 某些 USB 桥接芯片 / 虚拟盘只允许其中一条可写。
    struct Opened { var fd: Int32?; var path: String; var errs: [String] }

    static func openRW(_ dev: String) -> Opened {
        let base = dev.replacingOccurrences(of: "/dev/rdisk", with: "disk")
        let raw = dev.hasPrefix("/dev/rdisk") ? dev
                  : dev.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
        var errs: [String] = []
        for p in (raw == base ? [base] : [raw, base]) {
            let fd = open(p, O_RDWR)
            if fd >= 0 { return Opened(fd: fd, path: p, errs: errs) }
            errs.append("\(p) -> \(String(cString: strerror(errno)))(\(errno))")
        }
        return Opened(fd: nil, path: "", errs: errs)
    }

    /// 写整盘前必须先卸载该盘的所有卷：卷处于挂载状态时，即使 root 打开
    /// /dev/rdiskN 也会拿到 Resource busy / Operation not permitted。
    @discardableResult
    static func unmount(_ dev: String) -> String {
        let base = dev.replacingOccurrences(of: "/dev/rdisk", with: "disk")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        p.arguments = ["unmountDisk", "force", base]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return "调用 diskutil 失败" }
        p.waitUntilExit()
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 本 App 的签名身份。ad-hoc 签名的 TCC 授权按 CDHash 校验，
    /// 每次重新构建 CDHash 都会变，旧授权就匹配不上了——这是
    /// 「已在完全磁盘访问里勾选却仍被拒」最常见的原因。
    static func signatureInfo() -> (cdhash: String, adhoc: Bool, id: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["-dv", "--verbose=4", Bundle.main.bundlePath]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return ("", true, "") }
        p.waitUntilExit()
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        let s = String(data: d, encoding: .utf8) ?? ""
        var cd = "", adhoc = false, id = ""
        for line in s.split(separator: "\n") {
            if line.hasPrefix("CDHash=") { cd = String(line.dropFirst(7)) }
            if line.contains("Signature=adhoc") { adhoc = true }
            if line.hasPrefix("Identifier=") { id = String(line.dropFirst(11)) }
        }
        return (cd, adhoc, id)
    }

    static func backupDir() -> String {
        let d = NSHomeDirectory() + "/Library/Application Support/TeslaRootSSH/backups"
        try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }

    static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: Date())
    }

    static func esc(_ s: String) -> String {
        var o = ""
        for c in s.unicodeScalars {
            switch c {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            default: o.append(Character(c))
            }
        }
        return o
    }

    /// 写末扇区：备份 → 读整块 → 改尾部 512B → 写整块 → 关句柄重开回读校验
    /// 返回一行 JSON（供 osascript 回传给 GUI 解析）
    static func runJSON(dev: String, cmd: String) -> String {
        var ok = false, msg = "", lba = 0, backup = "", used = ""

        func done() -> String {
            return "{\"ok\": \(ok), \"msg\": \"\(esc(msg))\", \"lba\": \(lba), "
                 + "\"backup\": \"\(esc(backup))\", \"path\": \"\(esc(used))\", "
                 + "\"euid\": \(geteuid()), \"exe\": \"\(esc(Bundle.main.executablePath ?? ""))\"}"
        }

        guard let payload = buildPayload(cmd) else {
            msg = "命令过长：载荷超过 512 字节"; return done()
        }
        guard let g = geometry(dev) else {
            msg = "读不到设备几何信息（\(dev)）"; return done()
        }
        let (off, inSector, lbaV) = payloadOffset(total: g.total, bps: g.bps)
        lba = lbaV

        // 先卸载卷：挂载状态下即使 root 也会被拒
        _ = unmount(dev)

        let op = openRW(dev)
        guard let fd = op.fd else {
            msg = "两条写盘路径都被拒绝：" + op.errs.joined(separator: "；")
            if geteuid() == 0 {
                msg += "｜已是 root 仍被拒，说明 TCC 未覆盖本进程，请在「完全磁盘访问」"
                     + "勾选 RootSSH.app 后彻底退出重开"
            }
            return done()
        }
        let path = op.path
        used = path

        // 读原扇区并备份
        var orig = [UInt8](repeating: 0, count: g.bps)
        let n1 = pread(fd, &orig, g.bps, off_t(off))
        if n1 != g.bps {
            close(fd)
            msg = "读原扇区失败（\(path)，读到 \(n1)/\(g.bps) 字节）"
            return done()
        }
        backup = "\(dev.split(separator: "/").last ?? "disk")_LBA\(lba)_\(stamp()).bak"
        try? Data(orig).write(to: URL(fileURLWithPath: backupDir() + "/" + backup))

        // 改尾部 512 字节后整块写回
        var buf = orig
        for i in 0..<512 { buf[inSector + i] = payload[i] }
        let n2 = pwrite(fd, buf, g.bps, off_t(off))
        let werr = errno
        if n2 != g.bps {
            close(fd)
            msg = "写 \(path) 失败：\(String(cString: strerror(werr)))(\(werr))，写入 \(n2)/\(g.bps) 字节"
            return done()
        }
        fsync(fd)
        close(fd)

        // 关句柄重新打开再读，绕开页缓存
        let rfd = open(path, O_RDONLY)
        if rfd < 0 {
            msg = "回读打开失败：\(String(cString: strerror(errno)))"; return done()
        }
        var back = [UInt8](repeating: 0, count: g.bps)
        let n3 = pread(rfd, &back, g.bps, off_t(off))
        close(rfd)
        if n3 != g.bps {
            msg = "回读失败（\(n3)/\(g.bps) 字节）"; return done()
        }

        if let bad = (0..<512).first(where: { back[inSector + $0] != payload[$0] }) {
            // 校验失败 → 写回原扇区
            let fd2 = open(path, O_RDWR)
            if fd2 >= 0 {
                _ = pwrite(fd2, orig, g.bps, off_t(off)); fsync(fd2); close(fd2)
            }
            msg = "回读校验失败：第 \(bad) 字节不一致（读 0x\(String(format: "%02x", back[inSector + bad]))"
                + "，应 0x\(String(format: "%02x", payload[bad]))），已写回原扇区"
            return done()
        }

        ok = true
        msg = "已写入 LBA \(lba)"
        return done()
    }
}
