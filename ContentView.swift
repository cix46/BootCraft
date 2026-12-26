import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Foundation
import Combine

// MARK: - Uygulama

@main
struct BootCraftApp: App {
    var body: some Scene {
        WindowGroup("BootCraft — Windows USB Hazırlayıcı") {
            ContentView()
        }
        .defaultSize(width: 740, height: 690)
    }
}

// MARK: - Modeller

nonisolated enum FileSystem: String, CaseIterable, Identifiable, Sendable {
    case fat32 = "FAT32", ntfs = "NTFS", exfat = "exFAT"
    var id: String { rawValue }
}

nonisolated enum BootMode: String, CaseIterable, Identifiable, Sendable {
    case uefi = "UEFI", legacy = "Legacy BIOS", both = "UEFI + Legacy"
    var id: String { rawValue }
}

nonisolated enum WriteMode: String, CaseIterable, Identifiable, Sendable {
    case full = "Tam Kurulum"
    case bootOnly = "Sadece Boot (2 Disk)"
    var id: String { rawValue }
}

nonisolated struct Disk: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let totalBytes: Int64
}

nonisolated struct WimEdition: Identifiable, Hashable, Sendable {
    let index: Int
    let name: String
    let arch: String
    let sizeText: String

    var id: Int { index }

    var label: String {
        if index == 0 { return name }
        var parts = ["[\(index)] \(name)"]
        if !arch.isEmpty { parts.append(arch) }
        if !sizeText.isEmpty { parts.append(sizeText) }
        return parts.joined(separator: " • ")
    }
}

nonisolated enum LogKind: Sendable { case info, ok, warn, error }

nonisolated struct LogLine: Identifiable, Sendable {
    let id = UUID()
    let time: String
    let text: String
    let kind: LogKind
}

// MARK: - Yardımcılar

nonisolated struct Fail: LocalizedError, Sendable {
    let msg: String
    init(_ m: String) { msg = m }
    var errorDescription: String? { msg }
}

extension StringProtocol {
    nonisolated var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

nonisolated func q(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

nonisolated final class LineTailBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    init() {}

    func push(_ line: String) {
        lock.lock()
        lines.append(line)
        if lines.count > 15 { lines.removeFirst() }
        lock.unlock()
    }

    func dump() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}

nonisolated final class ProcessController: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [Process] = []
    private var cancelled = false

    init() {}

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func reset() {
        lock.lock()
        cancelled = false
        processes.removeAll()
        lock.unlock()
    }

    func register(_ p: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        processes.append(p)
        return true
    }

    func unregister(_ p: Process) {
        lock.lock()
        processes.removeAll { $0 === p }
        lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        cancelled = true
        let active = processes
        lock.unlock()

        for p in active where p.isRunning {
            let pid = p.processIdentifier
            let killer = Process()
            killer.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            killer.arguments = ["-TERM", "-P", "\(pid)"]
            try? killer.run()
            killer.waitUntilExit()
            p.terminate()
        }
    }
}

nonisolated func run(_ exec: String, _ args: [String], controller: ProcessController? = nil) async throws -> String {
    try await Task.detached(priority: .userInitiated) {
        if controller?.isCancelled == true { throw CancellationError() }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exec)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        if let controller, !controller.register(p) {
            throw CancellationError()
        }
        defer { controller?.unregister(p) }

        do {
            try p.run()
        } catch {
            throw Fail("Komut başlatılamadı (\(exec)): \(error.localizedDescription)")
        }

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let outTask = Task.detached { outHandle.readDataToEndOfFile() }
        let errTask = Task.detached { errHandle.readDataToEndOfFile() }

        p.waitUntilExit()

        let out = String(decoding: await outTask.value, as: UTF8.self)
        let err = String(decoding: await errTask.value, as: UTF8.self)

        if controller?.isCancelled == true {
            throw CancellationError()
        }

        guard p.terminationStatus == 0 else {
            let msg = [err.trimmed, out.trimmed].filter { !$0.isEmpty }.joined(separator: "\n")
            throw Fail(msg.isEmpty ? "Komut başarısız (\(exec), kod: \(p.terminationStatus))" : msg)
        }
        return out
    }.value
}

nonisolated func runStream(
    _ exec: String,
    _ args: [String],
    controller: ProcessController? = nil,
    onLine: @escaping @Sendable (String) -> Void
) async throws {
    try await Task.detached(priority: .userInitiated) {
        if controller?.isCancelled == true { throw CancellationError() }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exec)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        if let controller, !controller.register(p) {
            throw CancellationError()
        }
        defer { controller?.unregister(p) }

        do {
            try p.run()
        } catch {
            throw Fail("Komut başlatılamadı (\(exec)): \(error.localizedDescription)")
        }

        let tail = LineTailBox()

        @Sendable
        func drain(_ handle: FileHandle) {
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let idx = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                    let slice = buffer[buffer.startIndex..<idx]
                    buffer.removeSubrange(buffer.startIndex...idx)
                    let text = String(decoding: slice, as: UTF8.self).trimmed
                    if !text.isEmpty {
                        tail.push(text)
                        onLine(text)
                    }
                }
            }
            if !buffer.isEmpty {
                let text = String(decoding: buffer, as: UTF8.self).trimmed
                if !text.isEmpty {
                    tail.push(text)
                    onLine(text)
                }
            }
        }

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let outTask = Task.detached { drain(outHandle) }
        let errTask = Task.detached { drain(errHandle) }

        p.waitUntilExit()
        _ = await outTask.value
        _ = await errTask.value

        if controller?.isCancelled == true {
            throw CancellationError()
        }

        guard p.terminationStatus == 0 else {
            let errText = tail.dump()
            throw Fail(errText.isEmpty ? "Komut başarısız (\(exec), kod: \(p.terminationStatus))" : errText)
        }
    }.value
}

nonisolated func copyFileWithProgress(
    from srcPath: String,
    to dstPath: String,
    controller: ProcessController? = nil,
    onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void
) async throws {
    try await Task.detached(priority: .userInitiated) {
        let fm = FileManager.default
        let total = (try? fm.attributesOfItem(atPath: srcPath)[.size] as? Int64) ?? 0
        guard let input = FileHandle(forReadingAtPath: srcPath) else {
            throw Fail("Kaynak dosya açılamadı: \(srcPath)")
        }
        defer { try? input.close() }

        if fm.fileExists(atPath: dstPath) {
            try fm.removeItem(atPath: dstPath)
        }
        guard fm.createFile(atPath: dstPath, contents: nil),
              let output = FileHandle(forWritingAtPath: dstPath) else {
            throw Fail("Hedef dosya oluşturulamadı: \(dstPath)")
        }
        defer { try? output.close() }

        let chunkSize = 4 * 1024 * 1024
        var copied: Int64 = 0
        var lastReport = Date.distantPast

        while true {
            if controller?.isCancelled == true || Task.isCancelled {
                throw CancellationError()
            }
            let data = try input.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
            try output.write(contentsOf: data)
            copied += Int64(data.count)

            let now = Date()
            if now.timeIntervalSince(lastReport) >= 0.35 || copied == total {
                lastReport = now
                let frac = total > 0 ? min(1.0, Double(copied) / Double(total)) : 0
                onProgress(frac, copied, total)
            }
        }
        try output.synchronize()
    }.value
}

// MARK: - İş Mantığı

@MainActor
final class USBMaker: ObservableObject {
    @Published var isoPath = ""
    @Published var isoSize = ""
    @Published var editions: [WimEdition] = [
        WimEdition(index: 0, name: "Tüm Sürümler (Tam ISO)", arch: "", sizeText: "")
    ]
    @Published var selectedEdition = 0
    @Published var inspectingISO = false

    @Published var disks: [Disk] = []
    @Published var selectedDisk = ""
    @Published var fs: FileSystem = .fat32
    @Published var boot: BootMode = .uefi
    @Published var writeMode: WriteMode = .full
    @Published var splitLargeWim = true
    @Published var compactESD = false

    @Published var usbUsedBytes: Int64 = 0
    @Published var usbTotalBytes: Int64 = 0
    @Published var usbStatsActive = false

    @Published var log: [LogLine] = []
    @Published var busy = false
    @Published var cancelling = false
    @Published var status = "Hazır"
    @Published var liveStep = ""
    @Published var progress: Double? = nil

    private var pendingLogLines: [(String, LogKind)] = []
    private var flushTask: Task<Void, Never>?
    private var runTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var lastCopyBucket = -1
    private let procController = ProcessController()

    var selectedDiskObj: Disk? {
        disks.first(where: { $0.id == selectedDisk })
    }

    var selectedDiskTitle: String {
        selectedDiskObj?.title ?? "/dev/\(selectedDisk)"
    }

    var usbUsageFraction: Double {
        guard usbTotalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usbUsedBytes) / Double(usbTotalBytes)))
    }

    var usbUsageText: String {
        let total = usbTotalBytes > 0 ? usbTotalBytes : (selectedDiskObj?.totalBytes ?? 0)
        guard total > 0 else { return "" }
        let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        if !usbStatsActive && usbUsedBytes == 0 {
            return "Kapasite: \(totalStr)"
        }
        let usedStr = ByteCountFormatter.string(fromByteCount: usbUsedBytes, countStyle: .file)
        let pct = Int((Double(usbUsedBytes) / Double(total)) * 100)
        return "\(usedStr) / \(totalStr) (%\(pct))"
    }

    var isConfigSupported: Bool {
        fs != .ntfs && boot != .legacy
    }

    var fullLogText: String {
        log.map { "[\($0.time)] \($0.text)" }.joined(separator: "\n")
    }

    private let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func add(_ text: String, _ kind: LogKind = .info) {
        flushPendingLogs()
        log.append(LogLine(time: timeFmt.string(from: Date()), text: text, kind: kind))
    }

    func enqueueLog(_ text: String, _ kind: LogKind = .info) {
        pendingLogLines.append((text, kind))
        if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                self?.flushPendingLogs()
            }
        }
    }

    func flushPendingLogs() {
        flushTask?.cancel()
        flushTask = nil
        guard !pendingLogLines.isEmpty else { return }
        let stamp = timeFmt.string(from: Date())
        let batch = pendingLogLines.map { LogLine(time: stamp, text: $0.0, kind: $0.1) }
        pendingLogLines.removeAll(keepingCapacity: true)
        log.append(contentsOf: batch)
    }

    func clearLog() {
        pendingLogLines.removeAll()
        log = []
    }

    private func startUSBMonitor(targetPath: String) {
        stopUSBMonitor()
        usbStatsActive = true
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.readUSBStats(at: targetPath)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func readUSBStats(at targetPath: String) async {
        let stats: (used: Int64, total: Int64)? = await Task.detached(priority: .utility) {
            guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: targetPath),
                  let total = (attrs[.systemSize] as? NSNumber)?.int64Value,
                  let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value,
                  total > 0 else {
                return nil
            }
            return (max(0, total - free), total)
        }.value

        if let stats {
            usbUsedBytes = stats.used
            usbTotalBytes = stats.total
        }
    }

    private func stopUSBMonitor() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    func sh(_ cmd: String, controlled: Bool = false) async throws -> String {
        try await run(
            "/bin/zsh",
            ["-fc", "export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; " + cmd],
            controller: controlled ? procController : nil
        )
    }

    func shStream(_ cmd: String, onLine: @escaping @Sendable (String) -> Void) async throws {
        try await runStream(
            "/bin/zsh",
            ["-fc", "export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; " + cmd],
            controller: procController,
            onLine: onLine
        )
    }

    func adminSh(_ cmd: String) async throws -> String {
        let full = "export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; " + cmd
        let esc = full
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return try await run(
            "/usr/bin/osascript",
            ["-e", "do shell script \"\(esc)\" with administrator privileges"],
            controller: procController
        )
    }

    private func parsePlist(_ raw: String) throws -> [String: Any] {
        let slice: String
        if let start = raw.range(of: "<?xml") ?? raw.range(of: "<plist"),
           let end = raw.range(of: "</plist>", options: .backwards) {
            slice = String(raw[start.lowerBound..<end.upperBound])
        } else {
            slice = raw
        }
        guard let data = slice.data(using: .utf8),
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Fail("diskutil plist çıktısı çözümlenemedi")
        }
        return plist
    }

    func setISO(_ url: URL) {
        isoPath = url.path
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        isoSize = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        selectedEdition = 0
        editions = [WimEdition(index: 0, name: "Tüm Sürümler (Tam ISO)", arch: "", sizeText: "")]
        add("ISO seçildi: \(url.lastPathComponent) (\(isoSize))")
        Task { await inspectISO(path: url.path) }
    }

    func inspectISO(path: String) async {
        guard !inspectingISO else { return }
        inspectingISO = true
        defer { inspectingISO = false }

        var mounted: String?
        do {
            add("ISO içeriği inceleniyor (Windows sürümleri taranıyor)…")
            let attachRaw = try await run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-plist", path])
            let attachPlist = try parsePlist(attachRaw)
            let entities = attachPlist["system-entities"] as? [[String: Any]] ?? []
            guard let m = entities.compactMap({ $0["mount-point"] as? String }).first(where: { $0.hasPrefix("/Volumes/") }) else {
                throw Fail("ISO geçici olarak bağlanamadı")
            }
            mounted = m

            guard let img = findInstallImage(in: m) else {
                throw Fail("ISO içinde sources/install.wim veya install.esd bulunamadı")
            }

            let hasWimlib = (try? await sh("command -v wimlib-imagex >/dev/null")) != nil
            if !hasWimlib {
                add("Sürüm listesi için wimlib-imagex henüz kurulu değil; işlem başlatılınca otomatik kurulabilir.", .warn)
                _ = try? await run("/usr/bin/hdiutil", ["detach", m, "-quiet"])
                return
            }

            let infoText = try await sh("wimlib-imagex info \(q(img.url.path))")
            let parsed = parseWimEditions(from: infoText)
            if !parsed.isEmpty {
                selectedEdition = 0
                editions = [WimEdition(index: 0, name: "Tüm Sürümler (Tam ISO)", arch: "", sizeText: "")] + parsed
                add("ISO içinde \(parsed.count) Windows sürümü bulundu:", .ok)
                for ed in parsed {
                    add("   • \(ed.label)")
                }
            }
        } catch {
            add("ISO sürüm taraması atlandı: \(error.localizedDescription)", .warn)
        }

        if let m = mounted {
            _ = try? await run("/usr/bin/hdiutil", ["detach", m, "-quiet"])
        }
    }

    private func parseWimEditions(from text: String) -> [WimEdition] {
        var result: [WimEdition] = []
        var idx: Int?
        var name = ""
        var arch = ""
        var bytes: Int64 = 0

        func flush() {
            guard let i = idx else { return }
            let cleanName = name.isEmpty ? "Sürüm \(i)" : name
            let sizeStr = bytes > 0 ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : ""
            result.append(WimEdition(index: i, name: cleanName, arch: arch, sizeText: sizeStr))
        }

        for rawLine in text.split(separator: "\n") {
            let line = String(rawLine)
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmed
            let val = parts[1].trimmed

            switch key {
            case "Index":
                flush()
                idx = Int(val)
                name = ""
                arch = ""
                bytes = 0
            case "Name":
                if name.isEmpty { name = val }
            case "Description":
                if name.isEmpty { name = val }
            case "Architecture":
                arch = val
            case "Total Bytes":
                bytes = Int64(val) ?? 0
            default:
                break
            }
        }
        flush()
        return result
    }

    func refreshDisks() async {
        do {
            let out = try await run("/usr/sbin/diskutil", ["list", "-plist", "physical"])
            let plist = try parsePlist(out)
            let wholeDisks = plist["WholeDisks"] as? [String] ?? []

            var found: [Disk] = []
            for id in wholeDisks where id.hasPrefix("disk") {
                guard let infoRaw = try? await run("/usr/sbin/diskutil", ["info", "-plist", "/dev/\(id)"]),
                      let info = try? parsePlist(infoRaw) else {
                    continue
                }

                let isWhole = (info["WholeDisk"] as? Bool) ?? false
                let deviceLocation = (info["DeviceLocation"] as? String) ?? ""
                let isInternal = (info["Internal"] as? Bool) ?? (deviceLocation != "External")
                let virtualOrPhysical = (info["VirtualOrPhysical"] as? String) ?? ""
                let isSystemImage = (info["SystemImage"] as? Bool) ?? false
                let isWritable = (info["WritableMedia"] as? Bool) ?? (info["Writable"] as? Bool) ?? true
                let totalSize = (info["TotalSize"] as? NSNumber)?.int64Value
                    ?? (info["Size"] as? NSNumber)?.int64Value
                    ?? 0

                guard isWhole,
                      !isInternal,
                      virtualOrPhysical != "Virtual",
                      !isSystemImage,
                      isWritable,
                      totalSize > 0 else {
                    continue
                }

                let rawName = (info["MediaName"] as? String)?.trimmed
                let ioName = (info["IORegistryEntryName"] as? String)?.trimmed
                let name = [rawName, ioName].compactMap { $0 }.first { !$0.isEmpty } ?? "Harici Disk"
                let proto = (info["BusProtocol"] as? String)?.trimmed ?? ""
                let sizeStr = ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
                let protoTag = proto.isEmpty ? "" : " • \(proto)"
                found.append(Disk(id: id, title: "\(name) (\(sizeStr)\(protoTag)) — /dev/\(id)", totalBytes: totalSize))
            }

            if !found.contains(where: { $0.id == selectedDisk }) {
                selectedDisk = found.first?.id ?? ""
                usbUsedBytes = 0
                usbStatsActive = false
            }
            disks = found
            usbTotalBytes = disks.first(where: { $0.id == selectedDisk })?.totalBytes ?? 0
            add("Harici diskler tarandı: \(found.count) disk bulundu.", found.isEmpty ? .warn : .ok)
        } catch {
            selectedDisk = ""
            disks = []
            usbUsedBytes = 0
            usbTotalBytes = 0
            usbStatsActive = false
            let msg = error.localizedDescription
            if msg.localizedCaseInsensitiveContains("not permitted") || msg.localizedCaseInsensitiveContains("sandbox") {
                add("Diskler listelenemedi (Sandbox engeli). Xcode → Signing & Capabilities içinden App Sandbox'ı kapatın. Detay: \(msg)", .error)
            } else {
                add("Disk listesi alınamadı: \(msg)", .error)
            }
        }
    }

    private func findMountPoint(for diskID: String, volumeName: String) async throws -> String {
        let out = try await run("/usr/sbin/diskutil", ["list", "-plist", "/dev/\(diskID)"], controller: procController)
        let plist = try parsePlist(out)
        let allDisks = plist["AllDisksAndPartitions"] as? [[String: Any]] ?? []

        for disk in allDisks {
            let partitions = disk["Partitions"] as? [[String: Any]] ?? []
            for part in partitions where (part["VolumeName"] as? String) == volumeName {
                if let mp = part["MountPoint"] as? String, mp.hasPrefix("/Volumes/") {
                    return mp
                }
            }
            if (disk["VolumeName"] as? String) == volumeName,
               let mp = disk["MountPoint"] as? String, mp.hasPrefix("/Volumes/") {
                return mp
            }
        }
        throw Fail("Biçimlendirilen USB bölümü bağlanamadı")
    }

    private func findInstallImage(in mountRoot: String) -> (url: URL, isESD: Bool)? {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: mountRoot)
        guard let topItems = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil),
              let sourcesDir = topItems.first(where: { $0.lastPathComponent.lowercased() == "sources" }),
              let sourceItems = try? fm.contentsOfDirectory(at: sourcesDir, includingPropertiesForKeys: nil) else {
            return nil
        }
        if let wim = sourceItems.first(where: { $0.lastPathComponent.lowercased() == "install.wim" }) {
            return (wim, false)
        }
        if let esd = sourceItems.first(where: { $0.lastPathComponent.lowercased() == "install.esd" }) {
            return (esd, true)
        }
        return nil
    }

    private func ensureWimlib() async throws {
        add("wimlib-imagex kontrol ediliyor…")
        let hasWimlib = (try? await sh("command -v wimlib-imagex >/dev/null", controlled: true)) != nil
        if procController.isCancelled { throw CancellationError() }
        if !hasWimlib {
            guard (try? await sh("command -v brew >/dev/null", controlled: true)) != nil else {
                throw Fail("WIM düzenleme/bölme için wimlib gerekli. Terminal'de kurun: brew install wimlib")
            }
            add("wimlib bulunamadı, Homebrew ile kuruluyor (biraz sürebilir)…", .warn)
            try await shStream("brew install wimlib") { [weak self] line in
                guard let maker = self else { return }
                Task { @MainActor in
                    maker.liveStep = line
                    maker.enqueueLog(line)
                }
            }
        }
        add("wimlib hazır", .ok)
    }

    func startMake() {
        guard !busy else { return }
        runTask = Task { await make() }
    }

    func cancelMake() {
        guard busy, !cancelling else { return }
        cancelling = true
        liveStep = "İşlem durduruluyor, temizlik yapılıyor…"
        add("Durdurma istendi, aktif süreçler sonlandırılıyor…", .warn)
        let controller = procController
        Task.detached {
            controller.cancelAll()
        }
        runTask?.cancel()
    }

    func make() async {
        guard !busy else { return }
        procController.reset()
        busy = true
        cancelling = false
        status = "Çalışıyor…"
        liveStep = "Hazırlanıyor…"
        progress = nil
        lastCopyBucket = -1
        usbUsedBytes = 0
        usbTotalBytes = selectedDiskObj?.totalBytes ?? 0
        usbStatsActive = false
        log = []
        defer {
            stopUSBMonitor()
            flushPendingLogs()
            busy = false
            cancelling = false
            liveStep = ""
            progress = nil
            runTask = nil
        }

        let id = selectedDisk
        let iso = isoPath
        let fsSel = fs
        let bootSel = boot
        let modeSel = writeMode
        let splitSel = splitLargeWim
        let useSolidESD = (modeSel == .full && fsSel == .exfat && compactESD)
        let edIndex = selectedEdition
        let edLabel = editions.first(where: { $0.index == edIndex })?.name ?? "Seçili Sürüm"
        let work = "/tmp/bootcraft-\(UUID().uuidString.prefix(8))"
        var mountedISO: String?

        do {
            guard !id.isEmpty, id.hasPrefix("disk"),
                  id.dropFirst(4).allSatisfy({ $0.isNumber }) else {
                throw Fail("Geçersiz disk seçimi")
            }
            guard FileManager.default.fileExists(atPath: iso) else {
                throw Fail("Seçilen ISO dosyası bulunamadı")
            }
            if fsSel == .ntfs {
                throw Fail("NTFS bu sürümde desteklenmiyor. FAT32 veya exFAT seçin.")
            }
            if bootSel == .legacy {
                throw Fail("Legacy BIOS önyükleme kodu bu sürümde desteklenmiyor. UEFI seçin.")
            }
            if bootSel == .both {
                add("Not: Legacy BIOS kodu yazılmayacak, USB yalnızca UEFI olarak açılır.", .warn)
            }

            // 2) ISO bağlama
            liveStep = "ISO bağlanıyor…"
            add("ISO bağlanıyor…")
            let attachRaw = try await run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-plist", iso], controller: procController)
            let attachPlist = try parsePlist(attachRaw)
            let entities = attachPlist["system-entities"] as? [[String: Any]] ?? []
            guard let m = entities.compactMap({ $0["mount-point"] as? String }).first(where: { $0.hasPrefix("/Volumes/") }) else {
                throw Fail("ISO bağlanamadı")
            }
            mountedISO = m
            add("ISO bağlandı: \(m)", .ok)

            // 3) UEFI dosyası kontrolü
            let efi = try await sh("find \(q(m)) -maxdepth 3 -iname bootx64.efi | head -n1", controlled: true).trimmed
            guard !efi.isEmpty else {
                throw Fail("Bu ISO UEFI ile önyüklenebilir değil (bootx64.efi bulunamadı)")
            }
            add("UEFI önyükleme dosyası doğrulandı", .ok)

            // 4) İmaj hazırlığı
            var sourcePath = ""
            var outputIsESD = false
            var needsSplit = false

            if modeSel == .bootOnly {
                add("Sadece Boot (2 Disk) modu seçildi — install.wim/esd USB'ye yazılmayacak (~1.3 GB).", .warn)
            } else {
                guard let installImg = findInstallImage(in: m) else {
                    throw Fail("sources/install.wim veya install.esd bulunamadı")
                }

                sourcePath = installImg.url.path
                outputIsESD = useSolidESD || (installImg.isESD && fsSel == .exfat && edIndex == 0)

                if useSolidESD {
                    try await ensureWimlib()
                    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
                    let outESD = work + "/install.esd"
                    let selector = edIndex > 0 ? "\(edIndex)" : "all"
                    add("Ultra sıkıştırma (ESD / LZMS): \(edIndex > 0 ? "[\(edIndex)] \(edLabel)" : "Tüm sürümler") hazırlanıyor…", .warn)
                    liveStep = "install.esd oluşturuluyor (LZMS solid)…"
                    try await shStream("wimlib-imagex export \(q(sourcePath)) \(selector) \(q(outESD)) --compress=LZMS --solid") { [weak self] line in
                        guard let maker = self else { return }
                        Task { @MainActor in
                            maker.liveStep = line
                            maker.enqueueLog("  \(line)")
                        }
                    }
                    flushPendingLogs()
                    sourcePath = outESD
                    let outSize = (try? FileManager.default.attributesOfItem(atPath: sourcePath)[.size] as? Int64) ?? 0
                    add("Sıkıştırılmış ESD hazırlandı: \(ByteCountFormatter.string(fromByteCount: outSize, countStyle: .file))", .ok)
                } else if installImg.isESD && fsSel == .exfat && edIndex == 0 {
                    add("Orijinal install.esd doğrudan exFAT diske kopyalanacak")
                } else if (edIndex > 0) || installImg.isESD {
                    try await ensureWimlib()
                    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
                    let outWim = work + "/install.wim"
                    let selector = edIndex > 0 ? "\(edIndex)" : "all"

                    if edIndex > 0 {
                        add("Seçilen sürüm ayıklanıyor: [\(edIndex)] \(edLabel) (LZX sıkıştırma)…", .warn)
                    } else {
                        add("install.esd → install.wim dönüştürülüyor…", .warn)
                    }

                    liveStep = "Windows imajı dışa aktarılıyor…"
                    try await shStream("wimlib-imagex export \(q(sourcePath)) \(selector) \(q(outWim)) --compress=LZX") { [weak self] line in
                        guard let maker = self else { return }
                        Task { @MainActor in
                            maker.liveStep = line
                            maker.enqueueLog("  \(line)")
                        }
                    }
                    flushPendingLogs()
                    sourcePath = outWim
                    let outSize = (try? FileManager.default.attributesOfItem(atPath: sourcePath)[.size] as? Int64) ?? 0
                    add("İmaj hazırlandı: \(ByteCountFormatter.string(fromByteCount: outSize, countStyle: .file))", .ok)
                } else {
                    add("install.wim (tüm sürümler) kullanılacak")
                }

                let wimSize = (try? FileManager.default.attributesOfItem(atPath: sourcePath)[.size] as? Int64) ?? 0
                let isOver4GB = !outputIsESD && wimSize > 4_000_000_000

                if fsSel == .fat32 && isOver4GB && !splitSel {
                    let sizeText = ByteCountFormatter.string(fromByteCount: wimSize, countStyle: .file)
                    throw Fail("İmaj boyutu (\(sizeText)) 4 GB'tan büyük. USB 32 GB olsa bile FAT32 tek dosyada en fazla 4 GB kabul eder. '4 GB üzeri imajı parçala' seçeneğini açın veya exFAT seçin.")
                }

                needsSplit = fsSel == .fat32 && isOver4GB && splitSel
                if needsSplit {
                    try await ensureWimlib()
                }
            }

            // 5) Hedef disk doğrulama
            liveStep = "Hedef disk doğrulanıyor…"
            add("Hedef disk doğrulanıyor…")
            let infoRaw = try await run("/usr/sbin/diskutil", ["info", "-plist", "/dev/\(id)"], controller: procController)
            let info = try parsePlist(infoRaw)
            let isInternal = (info["Internal"] as? Bool) ?? true
            let virtualOrPhysical = (info["VirtualOrPhysical"] as? String) ?? ""
            guard !isInternal, virtualOrPhysical != "Virtual" else {
                throw Fail("/dev/\(id) harici fiziksel bir disk değil. İşlem iptal edildi.")
            }

            // 6) Zorla ayırma + Biçimlendirme
            let fsName = fsSel == .fat32 ? "FAT32" : "ExFAT"
            liveStep = "/dev/\(id) bağlantısı kesiliyor ve biçimlendiriliyor (\(fsName))…"
            add("/dev/\(id) zorla ayrılıyor ve \(fsName) (MBR) olarak biçimlendiriliyor…", .warn)

            _ = try? await run("/usr/sbin/diskutil", ["unmountDisk", "force", "/dev/\(id)"], controller: procController)
            try? await Task.sleep(for: .milliseconds(500))

            let eraseCmd = "/usr/sbin/diskutil unmountDisk force /dev/\(id) ; /usr/sbin/diskutil eraseDisk \(fsName) WIN11 MBR /dev/\(id)"
            do {
                _ = try await run("/usr/sbin/diskutil", ["eraseDisk", fsName, "WIN11", "MBR", "/dev/\(id)"], controller: procController)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                _ = try await adminSh(eraseCmd)
            }

            let target = try await findMountPoint(for: id, volumeName: "WIN11")
            add("Biçimlendirme tamamlandı: \(target)", .ok)

            startUSBMonitor(targetPath: target)

            // 7) ISO dosyalarını kopyala
            liveStep = "Kurulum dosyaları kopyalanıyor…"
            add("Temel ISO dosyaları kopyalanıyor (install.* hariç)…")
            try await shStream(
                "set -o pipefail; COPYFILE_DISABLE=1 tar -C \(q(m)) --exclude='sources/install.*' --exclude='Sources/install.*' -cf - . | COPYFILE_DISABLE=1 tar -v --no-same-permissions --no-same-owner -C \(q(target)) -xf -"
            ) { [weak self] line in
                guard let maker = self else { return }
                var temp = line
                if temp.hasPrefix("x ") { temp.removeFirst(2) }
                if temp.hasPrefix("./") { temp.removeFirst(2) }
                let cleanText = temp
                guard !cleanText.isEmpty, cleanText != "." else { return }
                Task { @MainActor in
                    maker.liveStep = "Kopyalanıyor: \(cleanText)"
                    maker.enqueueLog("  ↳ \(cleanText)")
                }
            }
            flushPendingLogs()
            add("Temel kurulum dosyaları kopyalandı", .ok)

            // 8) Tam kurulum modunda install.wim / install.esd yazımı
            let targetSources = target + "/sources"
            try FileManager.default.createDirectory(atPath: targetSources, withIntermediateDirectories: true)

            if modeSel == .full {
                if needsSplit {
                    liveStep = "install.wim bölünüyor ve yazılıyor…"
                    add("install.wim 4 GB FAT32 sınırını aşıyor, install.swm parçalarına bölünerek yazılıyor…")
                    try await shStream("wimlib-imagex split \(q(sourcePath)) \(q(targetSources + "/install.swm")) 3800") { [weak self] line in
                        guard let maker = self else { return }
                        Task { @MainActor in
                            maker.liveStep = line
                            maker.enqueueLog("  \(line)")
                        }
                    }
                    flushPendingLogs()
                } else {
                    let targetFileName = outputIsESD ? "install.esd" : "install.wim"
                    add("\(targetFileName) USB'ye yazılıyor…")
                    lastCopyBucket = -1
                    try await copyFileWithProgress(
                        from: sourcePath,
                        to: targetSources + "/" + targetFileName,
                        controller: procController
                    ) { [weak self] frac, done, total in
                        guard let maker = self else { return }
                        let pct = Int(frac * 100)
                        let doneStr = ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
                        let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                        Task { @MainActor in
                            maker.progress = frac
                            maker.liveStep = "\(targetFileName) yazılıyor: %\(pct) (\(doneStr) / \(totalStr))"
                            let bucket = pct / 10
                            if bucket > maker.lastCopyBucket {
                                maker.lastCopyBucket = bucket
                                maker.add("  ↳ \(targetFileName) yazılıyor: %\(pct) (\(doneStr) / \(totalStr))")
                            }
                        }
                    }
                    progress = nil
                }
                add("Kurulum imajı yazımı tamamlandı", .ok)

                if edIndex > 0 {
                    let eiPath = targetSources + "/ei.cfg"
                    try "[Channel]\r\nRetail\r\n".write(toFile: eiPath, atomically: true, encoding: .utf8)
                    add("Tek sürüm uyumluluğu için sources/ei.cfg eklendi", .ok)
                }
            }

            // 9) Son ölçüm, temizlik ve çıkarma
            liveStep = "Disk eşitleniyor ve güvenli çıkarılıyor…"
            add("Önbellek eşitleniyor ve disk güvenli çıkarılıyor…")
            _ = try? await sh("sync")
            await readUSBStats(at: target)
            stopUSBMonitor()
            add("USB doluluk durumu: \(usbUsageText)", .ok)

            _ = try? await run("/usr/bin/hdiutil", ["detach", m, "-quiet"])
            mountedISO = nil
            try? FileManager.default.removeItem(atPath: work)
            _ = try? await run("/usr/sbin/diskutil", ["eject", "/dev/\(id)"])

            if modeSel == .bootOnly {
                add("1. Boot USB hazır! Şimdi orijinal ISO içindeki sources/install.wim dosyasını exFAT biçimli 2. diske kopyalayın.", .ok)
                add("Kurulum ekranında Shift+F10 açıp: X:\\sources\\setup.exe /InstallFrom:E:\\install.wim komutunu çalıştırın.", .info)
            } else {
                add("Tamamlandı! USB'yi bilgisayara takıp boot menüsünden (F12 / F11 / F8) UEFI olarak başlatabilirsiniz.", .ok)
            }
            status = "Tamamlandı"
        } catch is CancellationError {
            stopUSBMonitor()
            flushPendingLogs()
            add("İşlem kullanıcı tarafından durduruldu.", .warn)
            status = "Durduruldu"
            if let m = mountedISO {
                _ = try? await run("/usr/bin/hdiutil", ["detach", m, "-force", "-quiet"])
            }
            try? FileManager.default.removeItem(atPath: work)
        } catch {
            stopUSBMonitor()
            flushPendingLogs()
            if procController.isCancelled {
                add("İşlem kullanıcı tarafından durduruldu.", .warn)
                status = "Durduruldu"
            } else {
                add("Hata: \(error.localizedDescription)", .error)
                status = "Hata"
            }
            if let m = mountedISO {
                _ = try? await run("/usr/bin/hdiutil", ["detach", m, "-force", "-quiet"])
            }
            try? FileManager.default.removeItem(atPath: work)
        }
    }
}

// MARK: - Seçilebilir Log Görünümü

struct LogTextView: NSViewRepresentable {
    let lines: [LogLine]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = true
        tv.importsGraphics = false
        tv.usesFindBar = true
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.textContainerInset = NSSize(width: 12, height: 10)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        scroll.documentView = tv
        context.coordinator.textView = tv
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let tv = context.coordinator.textView,
              let storage = tv.textStorage else { return }

        let count = lines.count
        let prevCount = context.coordinator.renderedCount
        let currentFirstID = lines.first?.id

        if count == 0 {
            if !context.coordinator.showingPlaceholder {
                storage.setAttributedString(placeholderAttributed())
                context.coordinator.showingPlaceholder = true
                context.coordinator.renderedCount = 0
                context.coordinator.firstID = nil
            }
            return
        }

        if context.coordinator.showingPlaceholder
            || count < prevCount
            || context.coordinator.firstID != currentFirstID {
            storage.setAttributedString(buildAttributed(for: lines, startAtZero: true))
            context.coordinator.showingPlaceholder = false
            context.coordinator.renderedCount = count
            context.coordinator.firstID = currentFirstID
            tv.scrollToEndOfDocument(nil)
            return
        }

        if count > prevCount {
            let newSlice = Array(lines[prevCount..<count])
            storage.append(buildAttributed(for: newSlice, startAtZero: prevCount == 0))
            context.coordinator.renderedCount = count
            tv.scrollToEndOfDocument(nil)
        }
    }

    private func placeholderAttributed() -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        return NSAttributedString(
            string: "Hazır. İşlemi başlatmak için 'USB'yi Hazırla' butonuna tıklayın.",
            attributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.45)]
        )
    }

    private func buildAttributed(for slice: [LogLine], startAtZero: Bool) -> NSAttributedString {
        let attr = NSMutableAttributedString()
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2.5

        for (idx, line) in slice.enumerated() {
            let prefix = (startAtZero && idx == 0) ? "" : "\n"
            attr.append(NSAttributedString(
                string: "\(prefix)[\(line.time)] ",
                attributes: [
                    .font: font,
                    .foregroundColor: NSColor.white.withAlphaComponent(0.45),
                    .paragraphStyle: para
                ]
            ))
            attr.append(NSAttributedString(
                string: line.text,
                attributes: [
                    .font: font,
                    .foregroundColor: nsColor(for: line.kind),
                    .paragraphStyle: para
                ]
            ))
        }
        return attr
    }

    private func nsColor(for kind: LogKind) -> NSColor {
        switch kind {
        case .info:  return NSColor.white.withAlphaComponent(0.92)
        case .ok:    return NSColor.systemGreen
        case .warn:  return NSColor.systemYellow
        case .error: return NSColor.systemRed
        }
    }

    @MainActor
    final class Coordinator {
        weak var textView: NSTextView?
        var renderedCount = 0
        var firstID: UUID?
        var showingPlaceholder = false
    }
}

// MARK: - Arayüz

struct ContentView: View {
    @StateObject private var m = USBMaker()
    @State private var confirm = false
    @State private var droppingISO = false
    @State private var copiedLog = false

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider().opacity(0.4)

            ScrollView {
                VStack(spacing: 10) {
                    isoSection
                    diskSection
                    optionsSection
                    warning
                    logSection
                }
                .padding(16)
            }

            Divider().opacity(0.4)

            footer
        }
        .frame(minWidth: 660, idealWidth: 740, minHeight: 520, idealHeight: 690)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await m.refreshDisks() }
        .confirmationDialog(
            "Disk Kalıcı Olarak Silinecek",
            isPresented: $confirm,
            titleVisibility: .visible
        ) {
            Button("Diski Sil ve Yaz", role: .destructive) { m.startMake() }
            Button("Vazgeç", role: .cancel) {}
        } message: {
            Text("\(m.selectedDiskTitle) tamamen silinecek ve Windows kurulum USB'si olarak hazırlanacak.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Color.accentColor.opacity(0.9), Color.blue.opacity(0.75)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .frame(width: 40, height: 40)
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("BootCraft")
                    .font(.title3.bold())
                Text("macOS için UEFI Windows USB Kurulum Medyası Hazırlayıcı")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            statusPill
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(m.status)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(statusColor.opacity(0.14)))
        .foregroundStyle(statusColor)
    }

    private var statusColor: Color {
        if m.busy { return .blue }
        if m.status == "Hata" { return .red }
        if m.status == "Durduruldu" { return .orange }
        if m.status == "Tamamlandı" { return .green }
        return .secondary
    }

    private func card<C: View>(
        _ title: String,
        _ symbol: String,
        @ViewBuilder trailing: () -> some View = { EmptyView() },
        @ViewBuilder content: () -> C
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                trailing()
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
        )
    }

    private var isoSection: some View {
        card("ISO DOSYASI VE SÜRÜM SEÇİMİ", "opticaldisc") {
            HStack(spacing: 12) {
                Image(systemName: m.isoPath.isEmpty ? "doc.badge.plus" : "doc.fill")
                    .font(.title2)
                    .foregroundStyle(m.isoPath.isEmpty ? Color.secondary : Color.accentColor)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text(m.isoPath.isEmpty
                         ? "ISO seçilmedi (tıklayın veya .iso dosyasını buraya sürükleyin)"
                         : URL(fileURLWithPath: m.isoPath).lastPathComponent)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if !m.isoPath.isEmpty {
                        Text("\(m.isoPath) • \(m.isoSize)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }

                Spacer()

                Button("ISO Seç…") { pickISO() }
                    .controlSize(.regular)
                    .disabled(m.busy)
            }

            if !m.isoPath.isEmpty {
                Divider().opacity(0.4)
                HStack(spacing: 10) {
                    Text("Windows Sürümü:")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    if m.inspectingISO {
                        ProgressView().controlSize(.small)
                        Text("ISO içindeki sürümler taranıyor…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Windows Sürümü", selection: Binding(
                            get: { m.selectedEdition },
                            set: { v in Task { @MainActor in if m.selectedEdition != v { m.selectedEdition = v } } }
                        )) {
                            ForEach(m.editions) { Text($0.label).tag($0.index) }
                        }
                        .labelsHidden()
                        .disabled(m.busy || m.writeMode == .bootOnly)
                    }
                    Spacer()
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.accentColor, lineWidth: droppingISO ? 2 : 0)
        )
        .onDrop(of: [.fileURL], isTargeted: $droppingISO) { providers in
            guard !m.busy,
                  let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
                return false
            }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data,
                      let url = URL(dataRepresentation: data, relativeTo: nil),
                      url.pathExtension.lowercased() == "iso" else { return }
                Task { @MainActor in m.setISO(url) }
            }
            return true
        }
    }

    private var diskSection: some View {
        card("HEDEF USB DİSK", "externaldrive.connected.to.line.below") {
            HStack(spacing: 12) {
                if m.disks.isEmpty {
                    Image(systemName: "externaldrive.badge.xmark")
                        .foregroundStyle(.secondary)
                    Text("Harici USB disk bulunamadı. Diski takıp Yenile'ye basın.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Disk", selection: Binding(
                        get: { m.selectedDisk },
                        set: { v in
                            Task { @MainActor in
                                if m.selectedDisk != v {
                                    m.selectedDisk = v
                                    m.usbUsedBytes = 0
                                    m.usbStatsActive = false
                                    m.usbTotalBytes = m.disks.first(where: { $0.id == v })?.totalBytes ?? 0
                                }
                            }
                        }
                    )) {
                        ForEach(m.disks) { Text($0.title).tag($0.id) }
                    }
                    .labelsHidden()
                    .disabled(m.busy)
                }

                Spacer()

                Button {
                    Task { await m.refreshDisks() }
                } label: {
                    Label("Yenile", systemImage: "arrow.clockwise")
                }
                .controlSize(.regular)
                .disabled(m.busy)
            }

            if !m.selectedDisk.isEmpty && !m.usbUsageText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("USB Doluluk Sayacı")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(m.usbUsageText)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(m.usbUsageFraction > 0.9 ? .orange : .primary)
                    }
                    ProgressView(value: m.usbUsageFraction)
                        .progressViewStyle(.linear)
                        .tint(m.usbUsageFraction > 0.9 ? .orange : .accentColor)
                }
                .padding(.top, 2)
            }
        }
    }

    private var optionsSection: some View {
        card("BİÇİM VE YAZDIRMA MODU", "slider.horizontal.3") {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Dosya Sistemi")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Dosya Sistemi", selection: Binding(
                        get: { m.fs },
                        set: { v in Task { @MainActor in if m.fs != v { m.fs = v } } }
                    )) {
                        ForEach(FileSystem.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(m.busy)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 5) {
                    Text("Önyükleme Modu")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Önyükleme Modu", selection: Binding(
                        get: { m.boot },
                        set: { v in Task { @MainActor in if m.boot != v { m.boot = v } } }
                    )) {
                        ForEach(BootMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(m.busy)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Yazdırma Modu")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Yazdırma Modu", selection: Binding(
                        get: { m.writeMode },
                        set: { v in Task { @MainActor in if m.writeMode != v { m.writeMode = v } } }
                    )) {
                        ForEach(WriteMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(m.busy)
                }
                .frame(width: 280, alignment: .leading)

                Spacer(minLength: 8)

                if m.writeMode == .full && m.fs == .fat32 {
                    Toggle("4 GB üzeri imajları parçala (install.swm)", isOn: Binding(
                        get: { m.splitLargeWim },
                        set: { v in Task { @MainActor in if m.splitLargeWim != v { m.splitLargeWim = v } } }
                    ))
                    .font(.callout)
                    .disabled(m.busy)
                }

                if m.writeMode == .full && m.fs == .exfat {
                    Toggle("Ultra Sıkıştırma (install.esd)", isOn: Binding(
                        get: { m.compactESD },
                        set: { v in Task { @MainActor in if m.compactESD != v { m.compactESD = v } } }
                    ))
                    .font(.callout)
                    .disabled(m.busy)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Label(bootHint, systemImage: m.boot == .legacy ? "xmark.octagon.fill" : "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(m.boot == .legacy ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Label(fsHint, systemImage: fsHintIsWarning ? "exclamationmark.circle" : "info.circle")
                    .font(.caption)
                    .foregroundStyle(fsHintColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var bootHint: String {
        switch m.boot {
        case .uefi:
            return "UEFI: Windows 11 ve üzeri sürümler ile yeni nesil anakartlarda güvenli ve sorunsuz çalışır (FreeDOS laptoplara kurulum için idealdir)."
        case .both:
            return "UEFI + Legacy: Legacy önyükleme kodu yazılmaz; USB yalnızca UEFI destekli Windows 11 ve yeni anakartlarda açılır."
        case .legacy:
            return "Legacy BIOS bu sürümde desteklenmiyor. Windows 11 ve yeni anakartlar için UEFI seçin."
        }
    }

    private var fsHint: String {
        if m.fs == .ntfs {
            return "NTFS bu sürümde desteklenmiyor. FAT32 veya exFAT seçin."
        }
        if m.writeMode == .bootOnly {
            return "Sadece Boot (2 Disk): USB'ye yalnızca önyükleme dosyaları (~1.3 GB) yazılır; install.wim 2. diske atılır."
        }
        if m.fs == .fat32 {
            return m.splitLargeWim
                ? "FAT32 (Önerilen): Tüm UEFI anakartlarla %100 uyumludur. USB 32 GB olsa bile FAT32 tek dosya sınırı (4 GB) nedeniyle büyük imajlar otomatik bölünür."
                : "Dikkat: USB 32 GB olsa bile FAT32 tek dosyada en fazla 4 GB destekler. Bölme kapalıyken 4 GB üzeri imaj kopyalanamaz; tek parça için exFAT seçin."
        }
        return m.compactESD
            ? "exFAT + ESD: Dosya bölmez; ancak FreeDOS ve birçok laptopun UEFI menüsü exFAT USB'yi görmeyebilir."
            : "exFAT: 4 GB dosya sınırı olmadan tek parça yazar; ancak birçok laptopun UEFI menüsü exFAT'ı görmeyebilir."
    }

    private var fsHintIsWarning: Bool {
        m.fs == .ntfs || (m.fs == .fat32 && m.writeMode == .full && !m.splitLargeWim)
    }

    private var fsHintColor: Color {
        if m.fs == .ntfs { return .red }
        if m.fs == .fat32 && m.writeMode == .full && !m.splitLargeWim { return .orange }
        return .secondary
    }

    private var warning: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Veri Silme Uyarısı")
                    .font(.callout.weight(.semibold))
                Text(m.selectedDisk.isEmpty
                     ? "Devam etmek için bir USB disk seçin. Seçilen diskteki tüm veriler kalıcı olarak silinecektir."
                     : "\(m.selectedDiskTitle) üzerindeki tüm veriler kalıcı olarak silinecektir.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.orange.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.orange.opacity(0.3), lineWidth: 1)
                )
        )
    }

    private var logSection: some View {
        card("İŞLEM GÜNLÜĞÜ (ADIM ADIM)", "terminal") {
            HStack(spacing: 8) {
                Button {
                    copyAllLogs()
                } label: {
                    Label(copiedLog ? "Kopyalandı" : "Tümünü Kopyala",
                          systemImage: copiedLog ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(m.log.isEmpty)

                Button {
                    m.clearLog()
                } label: {
                    Label("Temizle", systemImage: "trash")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(m.log.isEmpty || m.busy)
            }
        } content: {
            LogTextView(lines: m.log)
                .frame(height: 145)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(red: 0.09, green: 0.10, blue: 0.12))
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if let prog = m.progress, m.busy {
                ProgressView(value: prog)
                    .progressViewStyle(.linear)
            }

            HStack(spacing: 12) {
                if m.busy {
                    ProgressView()
                        .controlSize(.small)
                    Text(m.liveStep.isEmpty ? "İşlem sürüyor…" : m.liveStep)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(m.isoPath.isEmpty || m.selectedDisk.isEmpty
                         ? "Başlamak için ISO dosyası ve USB disk seçin."
                         : "Hazır • \(m.fs.rawValue) / \(m.writeMode.rawValue)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if m.busy {
                    Button(role: .destructive) {
                        m.cancelMake()
                    } label: {
                        Label(m.cancelling ? "Durduruluyor…" : "Durdur", systemImage: "stop.fill")
                            .frame(minWidth: 130)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)
                    .disabled(m.cancelling)
                } else {
                    Button {
                        confirm = true
                    } label: {
                        Label("USB'yi Hazırla", systemImage: "externaldrive.badge.plus")
                            .frame(minWidth: 150)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(m.busy || m.isoPath.isEmpty || m.selectedDisk.isEmpty || !m.isConfigSupported)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func copyAllLogs() {
        guard !m.log.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(m.fullLogText, forType: .string)
        copiedLog = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copiedLog = false
        }
    }

    private func pickISO() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .data]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in m.setISO(url) }
        }
    }
}
