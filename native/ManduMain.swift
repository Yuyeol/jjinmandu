import AppKit
import WebKit
import Darwin

private enum Defaults {
    static let x = "panel.origin.x"
    static let y = "panel.origin.y"
    static let screenPounce = "pet.screenPounce.enabled"
    static let resourceAlert = "pet.resourceAlert.enabled"
    static let sound = "pet.sound.enabled"
    static let manualHide = "pet.manuallyHidden"
    static let roam = "pet.roam.enabled"
    static let catX = "panel.cat.x"
    static let guideDone = "pet.guide.done"
    static let guideShown = "pet.guide.shown"
}


// Four source tiers exactly match mac-assi's status/animation mapping.
// Mandu has two authored alarm motions: yellow and orange share the warning
// motion, and only the red tier gets the danger motion and play lock.
private enum ResourceTier: Int {
    case green = 0, yellow, orange, red

    var key: String {
        switch self {
        case .green: return "green"
        case .yellow: return "yellow"
        case .orange: return "orange"
        case .red: return "red"
        }
    }

    var bottleLevel: Int { self == .red ? 2 : self == .green ? 0 : 1 }

    static func memory(_ level: String?) -> Self {
        switch level {
        case "yellow": return .yellow
        case "orange": return .orange
        case "red": return .red
        default: return .green
        }
    }

    static func thermal(_ state: String?) -> Self {
        switch state {
        case "fair": return .yellow
        case "serious": return .orange
        case "critical": return .red
        default: return .green
        }
    }
}

// Read only aggregate host counters. No process enumeration, helper, history file,
// subprocess, network service or extra permission is required. Each sample is
// represented as a snapshot; nil means unavailable, never a fabricated 0 or °C.
private struct ResourceSnapshot {
    var cpu: Double?
    var memoryUsedGB: Double?
    var memoryTotalGB: Double?
    var memoryPressure: String?
    var memoryLevel: String?
    var thermal: String?

    var cpuTier: ResourceTier {
        guard let cpu else { return .green }
        return cpu >= 85 ? .red : cpu >= 65 ? .orange : cpu >= 40 ? .yellow : .green
    }

    var tier: ResourceTier {
        ResourceTier(rawValue: max(cpuTier.rawValue, ResourceTier.memory(memoryLevel).rawValue,
                                   ResourceTier.thermal(thermal).rawValue)) ?? .green
    }

    var reason: String {
        let level = tier
        guard level != .green else { return "" }
        if ResourceTier.memory(memoryLevel) == level { return "메모리 압력이 높아요" }
        if ResourceTier.thermal(thermal) == level {
            return level == .yellow ? "맥이 조금 따뜻해요" : "맥이 뜨거워요"
        }
        return "CPU 사용률이 높아요"
    }

    func payload(enabled: Bool, level: Int, reason: String, ranks: ResourceProcessRanks? = nil) -> String? {
        let percent: Double? = memoryTotalGB.flatMap { total in
            total > 0 ? memoryUsedGB.map { $0 * 100 / total } : nil
        }
        func value(_ raw: Any?) -> Any { raw ?? NSNull() }
        let object: [String: Any] = [
            "enabled": enabled, "level": level, "reason": reason,
            "label": level == 2 ? "위험" : level == 1 ? "주의" : "정상",
            "alertTier": enabled ? tier.key : ResourceTier.green.key,
            "cpu": value(cpu), "cpuLevel": value(cpu.map { _ in cpuTier.key }), "memoryPct": value(percent),
            "memoryUsedGB": value(memoryUsedGB), "memoryTotalGB": value(memoryTotalGB),
            "memoryPressure": value(memoryPressure), "memoryLevel": value(memoryLevel), "thermal": value(thermal), "tempC": NSNull(),
            "top_groups": ranks?.memory.map { ["name": $0.name, "used_mb": $0.usedMB] as [String: Any] } ?? [],
            "top_cpu_groups": ranks?.cpu.map { ["name": $0.name, "cpu_pct": $0.cpuPct] as [String: Any] } ?? []
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

private enum ResourcePolicy {
    // The reference mac-assi system status loop is a five-second CPU/memory
    // snapshot, separate from its notification-driven thermal updates.
    static let sampleInterval: TimeInterval = 5

    static func memoryLevel(pressure: String?, scalar: UInt64?) -> String? {
        switch pressure {
        case "normal": return "green"
        case "warning": return (scalar ?? 100) < 10 ? "orange" : "yellow"
        case "critical": return "red"
        default: return nil
        }
    }

    static func cpuPercent(busy: UInt64, total: UInt64, previousBusy: UInt64, previousTotal: UInt64) -> Double? {
        // Like mac-assi cpu.rs: aggregate user + system + nice relative to
        // all counters, with saturating deltas and f32-normalized classification.
        guard total > previousTotal else { return nil }
        let delta = busy >= previousBusy ? busy - previousBusy : 0
        let ratio = min(1, Double(delta) / Double(total - previousTotal))
        return Double(Float(ratio) * 100)
    }

    static func smokeCheck() -> Bool {
        func sample(_ cpu: Double?, _ memory: String? = "green", _ thermal: String? = "nominal") -> (ResourceTier, Int) {
            let snapshot = ResourceSnapshot(cpu: cpu, memoryLevel: memory, thermal: thermal)
            return (snapshot.tier, snapshot.tier.bottleLevel)
        }
        let almostRed = cpuPercent(busy: 8498, total: 10000, previousBusy: 0, previousTotal: 1)
        let atRed = cpuPercent(busy: 850, total: 1000, previousBusy: 0, previousTotal: 0)
        return Self.sampleInterval == 5 &&
            sample(nil) == (.green, 0) && sample(39.99) == (.green, 0) &&
            sample(40) == (.yellow, 1) && sample(50) == (.yellow, 1) &&
            sample(64.99) == (.yellow, 1) && sample(65) == (.orange, 1) &&
            sample(almostRed) == (.orange, 1) && sample(atRed) == (.red, 2) &&
            sample(88) == (.red, 2) && sample(20, "orange") == (.orange, 1) &&
            sample(42, "red") == (.red, 2) && sample(20, "green", "fair") == (.yellow, 1) &&
            sample(20, "yellow", "serious") == (.orange, 1) &&
            sample(68, "yellow", "critical") == (.red, 2) &&
            sample(20) == (.green, 0) &&
            memoryLevel(pressure: "warning", scalar: 9) == "orange" &&
            memoryLevel(pressure: "warning", scalar: 10) == "yellow" &&
            memoryLevel(pressure: "warning", scalar: nil) == "yellow" &&
            cpuPercent(busy: 100, total: 100, previousBusy: 100, previousTotal: 100) == nil
    }
}

@MainActor
private final class ResourceMonitor {
    private var timer: Timer?
    private var source: DispatchSourceMemoryPressure?
    private var eventPressure: String?
    private var previous: host_cpu_load_info_data_t?
    private var snapshot = ResourceSnapshot()
    var onChange: ((ResourceSnapshot, Int, String) -> Void)?
    var active: Bool { timer != nil }

    func start() {
        guard !active else { publish(); return }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let events = self.source?.data, !events.isEmpty else { return }
                self.eventPressure = events.contains(.critical) ? "critical" :
                    events.contains(.warning) ? "warning" : "normal"
                // Used only if sysctl is unavailable at the next scheduled
                // sample. The app does not run a second memory-alert clock.
            }
        }
        source = pressure
        pressure.resume()
        let t = Timer(timeInterval: ResourcePolicy.sampleInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sampleHost() }
        }
        t.tolerance = 0.2
        timer = t
        readThermal() // Apple requires reading thermalState before observing.
        sampleHost() // first read is immediate; CPU needs one 5s interval
        RunLoop.main.add(t, forMode: .common)
        NotificationCenter.default.addObserver(self, selector: #selector(thermalChanged),
            name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
    }

    func stop(reset: Bool = true) {
        timer?.invalidate()
        timer = nil
        source?.cancel()
        source = nil
        NotificationCenter.default.removeObserver(self, name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        eventPressure = nil
        previous = nil
        snapshot.cpu = nil
        if reset { snapshot = ResourceSnapshot() }
    }

    @objc nonisolated private func thermalChanged() {
        // ProcessInfo may post from a non-main thread.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.readThermal()
            self.publish()
        }
    }

    func publish() { onChange?(snapshot, snapshot.tier.bottleLevel, snapshot.reason) }

    private func sampleHost() {
        guard active else { return }
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        snapshot.cpu = sampleCPU(host)
        let ram = Self.memory(host)
        snapshot.memoryUsedGB = ram?.used
        snapshot.memoryTotalGB = ram?.total
        let pressure = Self.pressure() ?? eventPressure
        snapshot.memoryPressure = pressure
        snapshot.memoryLevel = ResourcePolicy.memoryLevel(pressure: pressure,
            scalar: pressure == "warning" ? Self.scalar("vm.memory_pressure") : nil)
        publish()
    }

    private func readThermal() {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: snapshot.thermal = "nominal"
        case .fair: snapshot.thermal = "fair"
        case .serious: snapshot.thermal = "serious"
        case .critical: snapshot.thermal = "critical"
        @unknown default: snapshot.thermal = nil
        }
    }

    private static func scalar(_ name: String) -> UInt64? {
        // Both Darwin pressure counters are unsigned/nonnegative on macOS.
        var flags: UInt64 = 0
        var bytes = MemoryLayout.size(ofValue: flags)
        guard sysctlbyname(name, &flags, &bytes, nil, 0) == 0, bytes == 4 || bytes == 8 else { return nil }
        return flags
    }

    private static func pressure() -> String? {
        switch scalar("kern.memorystatus_vm_pressure_level") {
        case 1: return "normal"
        case 2: return "warning"
        case 4: return "critical"
        default: return nil
        }
    }

    private func sampleCPU(_ host: mach_port_t) -> Double? {
        var now = host_cpu_load_info_data_t()
        let capacity = MemoryLayout.size(ofValue: now) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &now) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == capacity else { previous = nil; return nil }
        defer { previous = now }
        guard let old = previous else { return nil }
        let a = now.cpu_ticks, b = old.cpu_ticks
        let busy = UInt64(a.0) + UInt64(a.1) + UInt64(a.3)
        let previousBusy = UInt64(b.0) + UInt64(b.1) + UInt64(b.3)
        return ResourcePolicy.cpuPercent(busy: busy, total: busy + UInt64(a.2),
                                         previousBusy: previousBusy, previousTotal: previousBusy + UInt64(b.2))
    }

    private static func memory(_ host: mach_port_t) -> (used: Double, total: Double)? {
        var stats = vm_statistics64_data_t()
        let capacity = MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &stats) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == capacity else { return nil }
        let total = ProcessInfo.processInfo.physicalMemory
        let page = sysconf(_SC_PAGESIZE)
        guard total > 0, page > 0 else { return nil }
        // The reference uses total - ((free - speculative) + external).
        let free = UInt64(stats.free_count) > UInt64(stats.speculative_count)
            ? UInt64(stats.free_count) - UInt64(stats.speculative_count) : 0
        let available = (free + UInt64(stats.external_page_count)) * UInt64(page)
        let used = total > available ? total - available : 0
        let mib: UInt64 = 1_048_576
        return (Double(used / mib) / 1024, Double(total / mib) / 1024)
    }
}


private struct ResourceProcessSample {
    let pid: Int32
    let responsiblePID: Int32
    let name: String
    let bytes: UInt64
    let cpuNS: UInt64
}

private struct ResourceProcessRanks: Sendable {
    struct Memory: Sendable { let name: String; let usedMB: UInt64 }
    struct CPU: Sendable { let name: String; let cpuPct: Float }
    var memory: [Memory] = []
    var cpu: [CPU] = []

    static func saturatedSum(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }

    static func bundleName(_ path: String) -> String? {
        guard let suffix = path.range(of: ".app/") else { return nil }
        let root = path[..<suffix.lowerBound]
        return root.lastIndex(of: "/").map { String(root[root.index(after: $0)...]) } ?? String(root)
    }

    // Keep these rankings equivalent to mac-assi sysmon (same counters, responsible
    // application ID, 5s × online logical cores, and physical footprint in MiB).
    static func aggregate(previous: [Int32: UInt64], samples: [ResourceProcessSample], cores: UInt64) -> Self {
        struct Metric { let name: String; var count: UInt64 }
        let parentNames = Dictionary(samples.map { ($0.pid, $0.name) }, uniquingKeysWith: { _, newest in newest })
        var memory: [Int32: Metric] = [:], cpu: [Int32: Metric] = [:]
        let denom = ResourcePolicy.sampleInterval * 1_000_000_000 * Double(cores)
        for s in samples {
            let key = s.responsiblePID > 0 ? s.responsiblePID : s.pid
            let name = parentNames[key] ?? s.name
            let footprint = saturatedSum(memory[key]?.count ?? 0, s.bytes)
            memory[key] = Metric(name: memory[key]?.name ?? name, count: footprint)
            if denom > 0, let prior = previous[s.pid], s.cpuNS > prior {
                let delta = saturatedSum(cpu[key]?.count ?? 0, s.cpuNS - prior)
                cpu[key] = Metric(name: cpu[key]?.name ?? name, count: delta)
            }
        }
        let memoryTop = memory.sorted {
            $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key
        }.prefix(3).map { Memory(name: $0.value.name, usedMB: $0.value.count / 1_048_576) }
        let rawCPU: [(pid: Int32, name: String, pct: Float)] = cpu.map { key, metric in
            let pct = Float(Double(metric.count) / denom * 100)
            return (pid: key, name: metric.name, pct: pct)
        }
        let sortedCPU = rawCPU.sorted { lhs, rhs in
            lhs.pct != rhs.pct ? lhs.pct > rhs.pct : lhs.pid < rhs.pid
        }
        let cpuTop = sortedCPU.prefix(3).map { CPU(name: $0.name, cpuPct: $0.pct) }
        return Self(memory: memoryTop, cpu: cpuTop)
    }

    static func smokeCheck() -> Bool {
        let mb: UInt64 = 1_048_576
        let ten: UInt64 = 1_000_000_000
        let fixture = [
            ResourceProcessSample(pid: 1, responsiblePID: 1, name: "Parent", bytes: 100*mb + 900, cpuNS: 3*ten),
            ResourceProcessSample(pid: 2, responsiblePID: 1, name: "Helper", bytes: 250*mb, cpuNS: 9*ten),
            ResourceProcessSample(pid: 3, responsiblePID: 3, name: "Independent", bytes: 300*mb, cpuNS: 7*ten),
            ResourceProcessSample(pid: 4, responsiblePID: 99, name: "MissingOwner", bytes: 333*mb, cpuNS: 2*ten),
            ResourceProcessSample(pid: 5, responsiblePID: 0, name: "Fallback", bytes: 10*mb, cpuNS: 4*ten),
            ResourceProcessSample(pid: 6, responsiblePID: 1, name: "NewHelper", bytes: mb, cpuNS: 9*ten),
            ResourceProcessSample(pid: 7, responsiblePID: 1, name: "ResetCounter", bytes: mb, cpuNS: 100)
        ]
        let r = aggregate(previous: [1:ten,2:7*ten,3:4*ten,4:ten,5:3*ten+100,7:999], samples: fixture, cores: 8)
        let empty = aggregate(previous: [:], samples: fixture, cores: 8)
        return r.memory.map(\.name) == ["Parent","MissingOwner","Independent"] &&
            r.memory.map(\.usedMB) == [352,333,300] &&
            r.cpu.map(\.name) == ["Parent","Independent","MissingOwner"] &&
            r.cpu.map(\.cpuPct) == [10,7.5,2.5] && empty.cpu.isEmpty &&
            bundleName("/Applications/Foo.app/Contents/Frameworks/Helper.app/Contents/MacOS/tool") == "Foo" &&
            bundleName("/usr/bin/foo") == nil
    }
}

// All process calls run serially on this utility queue, only while an explicit
// status panel session is open. It exposes read-only rankings, never paths/PIDs.
private final class ResourceProcessReader: @unchecked Sendable {
    private typealias Responsible = @convention(c) (Int32) -> Int32
    private let worker = DispatchQueue(label: "local.manducat.panel-usage", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var session: UUID?
    private var previous: [Int32: UInt64] = [:]
    private lazy var owner: Responsible? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: Responsible.self)
    }()
    private lazy var timebase: (UInt64, UInt64) = {
        var t = mach_timebase_info_data_t()
        _ = mach_timebase_info(&t)
        return (max(1, UInt64(t.numer)), max(1, UInt64(t.denom)))
    }()
    private lazy var cores: UInt64 = UInt64(max(1, sysconf(_SC_NPROCESSORS_ONLN)))

    func start(session key: UUID, consume: @escaping @Sendable (UUID, ResourceProcessRanks) -> Void) {
        worker.async { [weak self] in
            guard let self else { return }
            self.reset()
            self.session = key
            let timer = DispatchSource.makeTimerSource(queue: self.worker)
            timer.setEventHandler { [weak self] in
                guard let self, self.session == key else { return }
                let samples = self.collect()
                let ranks = ResourceProcessRanks.aggregate(previous: self.previous, samples: samples, cores: self.cores)
                self.previous = Dictionary(samples.map { ($0.pid, $0.cpuNS) }, uniquingKeysWith: { _, newest in newest })
                consume(key, ranks)
            }
            self.timer = timer
            timer.schedule(deadline: .now(), repeating: .seconds(Int(ResourcePolicy.sampleInterval)), leeway: .milliseconds(200))
            timer.resume()
        }
    }

    func stop() { worker.async { [weak self] in self?.reset() } }

    private func reset() {
        timer?.cancel()
        timer = nil
        session = nil
        previous = [:]
    }

    private func collect() -> [ResourceProcessSample] {
        let expectedBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        let size = MemoryLayout<Int32>.stride
        guard expectedBytes > 0, expectedBytes <= Int32.max / 2 else { return [] }
        let capacity = max(1, 2 * Int(expectedBytes) / size)
        var pids = [Int32](repeating: 0, count: capacity)
        let filled = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0, Int(filled) <= capacity * size else { return [] }
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
        var names = [UInt8](repeating: 0, count: 4096)
        return pids.prefix(Int(filled) / size).compactMap { pid in
            guard pid > 0 else { return nil } // no kernel pid, no trailing zero.
            var bsd = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize else { return nil }
            func nameString<T>(_ cChars: T) -> String {
                withUnsafeBytes(of: cChars) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            }
            let fullName = nameString(bsd.pbi_name)
            var name = fullName.isEmpty ? nameString(bsd.pbi_comm) : fullName
            let pathSize = names.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
            if pathSize > 0, Int(pathSize) <= names.count,
               let path = String(bytes: names.prefix(Int(pathSize)).prefix(while: { $0 != 0 }), encoding: .utf8),
               let bundle = ResourceProcessRanks.bundleName(path) { name = bundle }

            var usage = rusage_info_v2()
            let readUsage = withUnsafeMutablePointer(to: &usage) { p in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            }
            var time: UInt64 = 0
            var task = proc_taskinfo()
            if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, taskSize) == taskSize {
                let ticks = ResourceProcessRanks.saturatedSum(task.pti_total_user, task.pti_total_system)
                let (numer, denom) = timebase
                let (scaled, overflow) = ticks.multipliedReportingOverflow(by: numer)
                time = (overflow ? UInt64.max : scaled) / denom
            }
            let accountablePID = owner?(pid) ?? pid
            return ResourceProcessSample(pid: pid, responsiblePID: accountablePID > 0 ? accountablePID : pid,
                                         name: name, bytes: readUsage == 0 ? usage.ri_phys_footprint : 0, cpuNS: time)
        }
    }
}



private struct BodyGrab {
    let token: Int
    let press: NSPoint
    let origin: NSPoint
    func target(_ cursor: NSPoint) -> NSPoint {
        NSPoint(x: origin.x + cursor.x - press.x, y: origin.y + cursor.y - press.y)
    }
}

private final class PetPanel: NSPanel {
    // An actual button-down in this panel is required. Renderer messages never
    // supply a screen coordinate; only AppKit can move the desktop window.
    private(set) var leftPress: NSPoint?
    /// 만두를 오른쪽 클릭하면 메뉴 막대와 같은 메뉴를 띄운다. 몸 밖은 창이 클릭을 받지 않으므로 여기까지 오지 않는다.
    var onMenu: ((NSPoint) -> Void)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            onMenu?(convertPoint(toScreen: event.locationInWindow))
            return
        }
        if event.type == .leftMouseDown { leftPress = convertPoint(toScreen: event.locationInWindow) }
        super.sendEvent(event)
        if event.type == .leftMouseUp { leftPress = nil }
    }

    var moving = false
    override var canBecomeKey: Bool { moving }
    override var canBecomeMain: Bool { false }
}

private final class PetWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class MoveView: NSView {
    var onShift: ((NSPoint) -> Void)?
    var onDone: (() -> Void)?
    var onDragBegin: (() -> Void)?
    var onDragEnd: ((Bool) -> Void)?
    private var startMouse: NSPoint?
    private var startOrigin: NSPoint?
    private var dragging = false
    private let dragThreshold: CGFloat = 4
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor(red: 0.35, green: 0.21, blue: 0.16, alpha: 0.76).setStroke()
        let frame = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 15, yRadius: 15)
        frame.lineWidth = 2
        let dashes: [CGFloat] = [6, 4]
        dashes.withUnsafeBufferPointer { frame.setLineDash($0.baseAddress, count: $0.count, phase: 0) }
        frame.stroke()
        let label = NSAttributedString(string: "드래그해 옮기기  ·  Esc로 완료", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
        let size = label.size()
        let bg = NSRect(x: (bounds.width - size.width) / 2 - 10, y: bounds.height - 36,
                        width: size.width + 20, height: 23)
        NSColor(red: 0.27, green: 0.17, blue: 0.14, alpha: 0.92).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 8, yRadius: 8).fill()
        label.draw(at: NSPoint(x: bg.minX + 10, y: bg.minY + 4))
    }
    // Global AppKit points keep the gesture stable as its own panel moves.
    func startDrag(at screenPoint: NSPoint, origin: NSPoint) {
        finishDrag(cancelled: true)
        guard screenPoint.x.isFinite, screenPoint.y.isFinite, origin.x.isFinite, origin.y.isFinite else { return }
        startMouse = screenPoint
        startOrigin = origin
    }

    @discardableResult
    func updateDrag(to screenPoint: NSPoint) -> Bool {
        guard let startMouse, let startOrigin, screenPoint.x.isFinite, screenPoint.y.isFinite else { return false }
        let dx = screenPoint.x - startMouse.x, dy = screenPoint.y - startMouse.y
        if !dragging {
            guard hypot(dx, dy) >= dragThreshold else { return false }
            dragging = true
            onDragBegin?()
        }
        onShift?(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
        return true
    }

    func finishDrag(cancelled: Bool) {
        let wasDragging = dragging
        dragging = false
        startMouse = nil
        startOrigin = nil
        if wasDragging { onDragEnd?(cancelled) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let origin = window?.frame.origin else { return }
        startDrag(at: NSEvent.mouseLocation, origin: origin)
    }
    override func mouseDragged(with event: NSEvent) {
        if updateDrag(to: NSEvent.mouseLocation) { NSCursor.closedHand.set() }
    }
    override func mouseUp(with event: NSEvent) {
        finishDrag(cancelled: false)
        NSCursor.openHand.set()
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            finishDrag(cancelled: true)
            onDone?()
        } else { super.keyDown(with: event) }
    }

    static func smokeCheck() -> Bool {
        let v = MoveView(frame: .zero)
        var starts = 0, ends: [Bool] = [], points: [NSPoint] = []
        v.onDragBegin = { starts += 1 }
        v.onDragEnd = { ends.append($0) }
        v.onShift = { points.append($0) }
        let origin = NSPoint(x: 100, y: 200), cursor = NSPoint(x: 300, y: 400)
        v.startDrag(at: cursor, origin: origin)
        guard !v.updateDrag(to: NSPoint(x: 303, y: 400)), starts == 0, points.isEmpty else { return false }
        v.finishDrag(cancelled: false)
        guard ends.isEmpty, !v.updateDrag(to: NSPoint(x: 330, y: 410)) else { return false }

        v.startDrag(at: cursor, origin: origin)
        guard v.updateDrag(to: NSPoint(x: 304, y: 400)),
              v.updateDrag(to: NSPoint(x: 320, y: 410)), starts == 1,
              points == [NSPoint(x: 104, y: 200), NSPoint(x: 120, y: 210)] else { return false }
        v.finishDrag(cancelled: false)
        v.finishDrag(cancelled: true)
        guard ends == [false] else { return false }

        v.startDrag(at: cursor, origin: origin)
        guard v.updateDrag(to: NSPoint(x: 290, y: 395)), starts == 2 else { return false }
        v.finishDrag(cancelled: true)
        return ends == [false, true] &&
            !v.updateDrag(to: NSPoint(x: 330, y: 410)) && points.last == NSPoint(x: 90, y: 195)
    }
}

private struct PointerRegions {
    let viewport: NSRect
    let cat: NSRect?
    let rows: [NSRect]
    let controls: [NSRect]
    // This is deliberate input capture only during equipped tool use.
    let playArea: NSRect?
    let toolActive: Bool

    func captures(_ point: NSPoint) -> Bool {
        guard viewport.contains(point) else { return false }
        if controls.contains(where: { $0.contains(point) }) { return true }
        if toolActive { return playArea?.contains(point) == true }
        return cat?.contains(point) == true && (rows.isEmpty || rows.contains { $0.contains(point) })
    }

    func dismissesToolAtOutsideDown(_ point: NSPoint) -> Bool {
        guard toolActive, let playArea, !playArea.contains(point) else { return false }
        return !controls.contains { $0.contains(point) }
    }

    func samples(_ point: NSPoint) -> Bool {
        guard viewport.contains(point) else { return false }
        if toolActive && playArea?.contains(point) == true { return true }
        if let cat {
            let near = NSRect(x: cat.minX - 26, y: cat.minY - 62,
                              width: cat.width + 52, height: cat.height + 82)
            if near.contains(point) { return true }
        }
        if let first = controls.first {
            let toolbar = controls.dropFirst().reduce(first) { $0.union($1) }
            if toolbar.insetBy(dx: -12, dy: -12).contains(point) { return true }
        }
        return false
    }

    static func validate(_ payload: Any?, clipping: NSRect, limit: Int) -> [NSRect] {
        guard let rows = payload as? [[NSNumber]], rows.count <= limit else { return [] }
        return rows.compactMap { row in
            guard row.count == 4, row.allSatisfy({ $0.doubleValue.isFinite }),
                  row[2].doubleValue > 0, row[3].doubleValue > 0 else { return nil }
            let rect = NSRect(x: row[0].doubleValue, y: row[1].doubleValue,
                              width: row[2].doubleValue, height: row[3].doubleValue)
            let area = rect.intersection(clipping)
            return area.isEmpty ? nil : area
        }
    }

    static func validatePlayArea(_ payload: Any?, viewport: NSRect) -> NSRect? {
        guard let v = payload as? [NSNumber], v.count == 4,
              v.allSatisfy({ $0.doubleValue.isFinite }) else { return nil }
        let x = v[0].doubleValue, y = v[1].doubleValue
        let width = v[2].doubleValue, height = v[3].doubleValue
        // Enforce both absolute and relative caps before clipping; an erroneous
        // full-window rectangle can never turn the clear panel into a click mask.
        guard width > 0, height > 0,
              width <= min(378, viewport.width * 0.95),
              height <= min(264, viewport.height * 0.90) else { return nil }
        let clipped = NSRect(x: x, y: y, width: width, height: height).intersection(viewport)
        return clipped.isEmpty ? nil : clipped
    }

    static func smokeCheck() -> Bool {
        let viewport = NSRect(x: 0, y: 0, width: 400, height: 300)
        let cat = NSRect(x: 180, y: 180, width: 40, height: 30)
        let center = NSRect(x: 195, y: 185, width: 10, height: 20)
        let toolbar = NSRect(x: 190, y: 140, width: 22, height: 20)
        let area = NSRect(x: 125, y: 85, width: 150, height: 153)
        let inactive = Self(viewport: viewport, cat: cat, rows: [center], controls: [toolbar],
                            playArea: area, toolActive: false)
        let active = Self(viewport: viewport, cat: cat, rows: [center], controls: [toolbar],
                          playArea: area, toolActive: true)
        let noArea = Self(viewport: viewport, cat: cat, rows: [center], controls: [toolbar],
                          playArea: nil, toolActive: true)
        let tap = NSPoint(x: 200, y: 150), near = NSPoint(x: 175, y: 173)
        let aim = NSPoint(x: 265, y: 228), distant = NSPoint(x: 350, y: 90)
        let inCat = NSPoint(x: 200, y: 195), edge = NSPoint(x: 185, y: 195), outside = NSPoint(x: -5, y: 5)
        let offscreen: [[NSNumber]] = [[-5, 7, 15, 10], [12, 4, 0, 8]]
        let oversize: [NSNumber] = [0, 0, 400, 300]
        let valid: [NSNumber] = [-10, 150, 232, 158]
        let large: [NSNumber] = [16, 20, 368, 252]
        let relativeTooBig: [NSNumber] = [0, 0, 200, 130]
        let nan: [NSNumber] = [10, 10, NSNumber(value: Double.nan), 10]
        let boundary = NSPoint(x: 276, y: 228)
        let detached = PointerRegions(viewport: viewport, cat: cat, rows: [center],
                                      controls: [NSRect(x: 280, y: 125, width: 28, height: 20)],
                                      playArea: area, toolActive: true)
        return inactive.captures(tap) && inactive.captures(inCat) &&
            !inactive.captures(near) && inactive.samples(near) && !inactive.captures(edge) &&
            !inactive.captures(aim) && !noArea.captures(aim) && !noArea.captures(inCat) &&
            noArea.captures(tap) && active.captures(aim) && active.samples(aim) &&
            !active.captures(distant) && !active.samples(distant) &&
            !active.samples(outside) && !active.captures(outside) &&
            active.dismissesToolAtOutsideDown(outside) && active.dismissesToolAtOutsideDown(distant) &&
            !inactive.dismissesToolAtOutsideDown(outside) && !noArea.dismissesToolAtOutsideDown(outside) &&
            active.dismissesToolAtOutsideDown(boundary) && !active.dismissesToolAtOutsideDown(aim) &&
            !detached.dismissesToolAtOutsideDown(NSPoint(x: 290, y: 137)) &&
            validatePlayArea(large, viewport: viewport) == NSRect(x: 16, y: 20, width: 368, height: 252) &&
            validatePlayArea(relativeTooBig, viewport: NSRect(x: 0, y: 0, width: 200, height: 150)) == nil &&
            validatePlayArea(oversize, viewport: viewport) == nil &&
            validatePlayArea(nan, viewport: viewport) == nil &&
            validatePlayArea([], viewport: viewport) == nil &&
            validatePlayArea(nil, viewport: viewport) == nil &&
            validatePlayArea(valid, viewport: viewport) == NSRect(x: 0, y: 150, width: 222, height: 150) &&
            validate(offscreen, clipping: viewport, limit: 4) == [NSRect(x: 0, y: 7, width: 10, height: 10)] &&
            validate(offscreen, clipping: viewport, limit: 1).isEmpty
    }
}

private struct PointerPacing {
    enum Cadence: Double {
        case far = 20
        case approach = 35
        case precise = 70

        var interval: TimeInterval { 1 / rawValue }
    }

    static let precisionHalo: CGFloat = 98
    static let approachHalo: CGFloat = 248
    private(set) var lastPoint: NSPoint?
    private var lastAt: TimeInterval = 0
    private var preciseUntil: TimeInterval = 0
    private var approachUntil: TimeInterval = 0

    mutating func update(point: NSPoint, now: TimeInterval, bounds: NSRect?, precise: Bool) -> Cadence {
        let prior = lastPoint, elapsed = now - lastAt
        lastPoint = point; lastAt = now
        let fast = bounds?.insetBy(dx: -Self.precisionHalo, dy: -Self.precisionHalo)
        let lookahead: NSPoint? = prior.flatMap { prior in
            guard elapsed >= 0.006, elapsed <= 0.20 else { return nil }
            let gain = 0.060 / elapsed
            return NSPoint(x: point.x + max(-230, min(230, (point.x - prior.x) * gain)),
                           y: point.y + max(-230, min(230, (point.y - prior.y) * gain)))
        }
        if precise || fast?.contains(point) == true || lookahead.map({ fast?.contains($0) == true }) == true {
            preciseUntil = now + 0.27
            approachUntil = now + 0.46
            return .precise
        }
        if now < preciseUntil { return .precise }
        if let bounds, bounds.insetBy(dx: -Self.approachHalo, dy: -Self.approachHalo).contains(point) {
            approachUntil = now + 0.26
            return .approach
        }
        return now < approachUntil ? .approach : .far
    }

    static func smokeCheck() -> Bool {
        let cat = NSRect(x: 320, y: 175, width: 55, height: 65)
        var fast = Self()
        let far = NSPoint(x: -15, y: 205), approach = NSPoint(x: 111, y: 205)
        let inside = NSPoint(x: 347, y: 205)
        var slow = Self()
        return fast.update(point: far, now: 1, bounds: cat, precise: false) == .far &&
            slow.update(point: approach, now: 1, bounds: cat, precise: false) == .approach &&
            fast.update(point: approach, now: 1.05, bounds: cat, precise: false) == .precise &&
            fast.update(point: inside, now: 1.065, bounds: cat, precise: false) == .precise &&
            fast.update(point: far, now: 1.12, bounds: cat, precise: false) == .precise &&
            fast.update(point: far, now: 1.35, bounds: cat, precise: false) == .approach &&
            fast.update(point: far, now: 1.58, bounds: cat, precise: false) == .far &&
            fast.update(point: far, now: 1.61, bounds: nil, precise: true) == .precise
    }
}

private struct FlickExitState {
    let token: Int
    let velocity: NSPoint
}

private struct ScreenPounceState {
    let token: Int
    let home: NSRect
    var painted = false
    var returning = false
    var interactive = false
}

private struct ScreenPouncePlacement {
    let frame: NSRect
    let source: NSPoint
    let center: NSPoint
    let floorY: CGFloat

    static func layout(in visible: NSRect, homeFoot: NSPoint) -> Self? {
        guard visible.width >= 440, visible.height >= 330,
              homeFoot.x.isFinite, homeFoot.y.isFinite else { return nil }
        let center = NSPoint(x: visible.midX, y: visible.midY)
        let home = NSPoint(x: min(visible.maxX, max(visible.minX, homeFoot.x)),
                           y: min(visible.maxY, max(visible.minY, homeFoot.y)))
        // Cover the visible trajectory, not every screen: center for the large
        // silhouette, a strip to the parked cat, and the real bottom edge.
        let left = max(visible.minX, floor(min(center.x - 284, home.x - 84)))
        let right = min(visible.maxX, ceil(max(center.x + 284, home.x + 84)))
        let top = min(visible.maxY, ceil(max(center.y + 248, home.y + 128, visible.minY + 330)))
        let frame = NSRect(x: left, y: visible.minY, width: right - left, height: top - visible.minY)
        guard frame.width >= 440, frame.height >= 330 else { return nil }
        func css(_ point: NSPoint) -> NSPoint {
            NSPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
        }
        return Self(frame: frame, source: css(home), center: css(center),
                    floorY: frame.maxY - visible.minY - 10)
    }

    static func smokeCheck() -> Bool {
        let leftScreen = NSRect(x: -1680, y: 45, width: 1680, height: 980)
        let compactScreen = NSRect(x: 7, y: -280, width: 630, height: 490)
        let homeRight = NSPoint(x: -119, y: 62), homeLeft = NSPoint(x: -1520, y: 360)
        guard let right = layout(in: leftScreen, homeFoot: homeRight),
              let left = layout(in: leftScreen, homeFoot: homeLeft),
              let compact = layout(in: compactScreen, homeFoot: NSPoint(x: 80, y: -265)) else { return false }
        return leftScreen.contains(right.frame) && leftScreen.contains(left.frame) &&
            right.frame.width < leftScreen.width && left.frame.width < leftScreen.width &&
            right.frame.minX + right.center.x == leftScreen.midX &&
            right.frame.maxY - right.center.y == leftScreen.midY &&
            right.frame.maxY - right.floorY == leftScreen.minY + 10 &&
            right.frame.minX + right.source.x == homeRight.x &&
            right.frame.maxY - right.source.y == homeRight.y &&
            left.frame.minX + left.source.x == homeLeft.x &&
            left.frame.maxY - left.source.y == homeLeft.y &&
            compactScreen.contains(compact.frame) && compact.frame.maxY - compact.floorY == compactScreen.minY + 10 &&
            layout(in: NSRect(x: 0, y: 0, width: 400, height: 300), homeFoot: .zero) == nil
    }
}

@MainActor
private final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private let prefs = UserDefaults.standard
    private let smoke = CommandLine.arguments.contains("--smoke-test") ||
        CommandLine.arguments.contains("--dev-reload-smoke-test")
    private let devSmoke = CommandLine.arguments.contains("--dev-reload-smoke-test")
    private var devFile: URL?
    private var devNetworkBlock: WKContentRuleList?
    private var devSignal: DispatchSourceSignal?
    private var generation = 1
    private var devSmokeSignalSent = false
    private var panel: PetPanel!
    private var web: PetWebView!
    private var overlay: MoveView!
    private var item: NSStatusItem!
    private var recallItem: NSMenuItem!
    private var hideItem: NSMenuItem!
    private var pounceItem: NSMenuItem!
    private var soundItem: NSMenuItem!
    private var resourceItem: NSMenuItem!
    private var resourceAlertEnabled = true
    private var resourceNeedsInitial = true
    private var resourceLevel = 0
    private var lastResourceReason = ""
    private var lastResourceTier: ResourceTier = .green
    private var resourcePanelOpen = false {
        didSet { if resourcePanelOpen != oldValue { syncRankReader() } }
    }
    private let rankReader = ResourceProcessReader()
    private var rankSession: UUID?
    private var resourceRanks: ResourceProcessRanks?
    private let resources = ResourceMonitor()
    private var home: URL?
    private var pointerTimer: Timer?
    private var pointerCadence: PointerPacing.Cadence?
    private var pointerPacing = PointerPacing()
    private var flickExit: FlickExitState?
    private var flickExitWatchdog: Timer?
    private var flickReturnToken: Int?
    private var flickReturnWatchdog: Timer?
    private var nextFlickToken = 0
    private var lastFlickVelocity: NSPoint?
    private var hasFlickVisualBridge = false
    private var showWhenReady: (call: Bool, velocity: NSPoint?)?
    private var flickPresentationActive: Bool { flickExit != nil || flickReturnToken != nil }
    private var lastVisibleCat: NSRect?
    private var hit: NSRect?
    private var hitRows: [NSRect] = []
    private var controls: [NSRect] = []
    private var playArea: NSRect?
    private var hoverToolActive = false
    private var playAreaReportedAt: TimeInterval?
    private var hasOutsideDismissBridge = false
    private var outsideDismissPending = false
    private var outsideMouseMonitor: Any?
    private let areaReportTimeout: TimeInterval = 3.2
    private var hoverWanted: NSPoint?
    private var hoverLastPoint: NSPoint?
    private var hoverLastSentAt: TimeInterval = 0
    private var hoverNextAt: TimeInterval = 0
    private var hoverInFlight = false
    private var flickHidden = false
    private var autoRecallTimer: Timer?
    private var autoRecallDeadline: Date?
    private var lastVisibleRows: [NSRect] = []
    private var bodyGrab: BodyGrab?

    private var viewport = NSSize(width: 400, height: 300)
    private var ready = false
    private var hidden = false
    private var manualHidden = false
    private var moving = false
    private var hitVisible = false
    private var pointerCaptured = false
    private var lastButton = false
    private var smokeStarted = false
    private var screenPounceEnabled = false
    private var screenPounce: ScreenPounceState?
    private var homeViewportToken: Int?
    private var screenPounceWatchdog: Timer?
    private var screenPounceChangingViewport: Bool { screenPounce != nil || homeViewportToken != nil }
    private var soundEnabled = false
    private var worldTimer: Timer?
    private var worldInterval: TimeInterval = 0
    private var roamEnabled = true
    private var roamItem: NSMenuItem!
    private var guideOffered = false
    private var bondItem: NSMenuItem!
    private var giftItem: NSMenuItem!
    private var bondTier = 0
    private var gifts: [(name: String, count: Int, at: Date)] = []
    private var catFoot = NSPoint(x: 288, y: 285)   // 창 안에서 발이 닿는 자리(CSS px, 왼쪽 위 원점)
    private var savedCatX: CGFloat?
    private var perchID: Int?                        // 올라앉은 창
    private var perchFrame: NSRect?
    private var perchCoveredSince: TimeInterval?
    private var perchMovedAt: TimeInterval = 0
    private var airborneUntil: TimeInterval = 0      // 뛰거나 떨어지는 중에는 발밑을 검사하지 않는다
    private var holdShift: CGFloat = 0
    private var hangFrom: NSPoint?                   // 커서에 매달린 동안: 창 안에서 입이 있는 자리(CSS px)
    private static let mouthHeight: CGFloat = 45
    private var carryPending = NSPoint.zero
    private var carryInFlight = false
    private var presence = PresenceTracker()
    private var presenceCheckedAt: TimeInterval = 0
    private var busyHidden = false // 이 모니터가 전체 화면이라 잠깐 비킨 상태

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        prefs.register(defaults: [Defaults.roam: true, Defaults.screenPounce: true, Defaults.sound: false, Defaults.manualHide: false,
                                  Defaults.resourceAlert: true])
        resources.onChange = { [weak self] snapshot, level, reason in
            self?.publishResource(snapshot, level: level, reason: reason)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityDisplayChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        // 전체 화면으로 들어가고 나오는 순간을 1초 주기로 기다리지 않고 바로 확인한다.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        if !smoke {
            resourceAlertEnabled = prefs.bool(forKey: Defaults.resourceAlert)
            screenPounceEnabled = prefs.bool(forKey: Defaults.screenPounce)
            soundEnabled = prefs.bool(forKey: Defaults.sound)
            roamEnabled = prefs.bool(forKey: Defaults.roam)
            if prefs.object(forKey: Defaults.catX) != nil { savedCatX = CGFloat(prefs.double(forKey: Defaults.catX)) }
            manualHidden = prefs.bool(forKey: Defaults.manualHide)
            hidden = manualHidden
        }
        if let raw = ProcessInfo.processInfo.environment["MANDU_DEV_WEB"] {
            guard let url = validateDevFile(raw) else {
                log("MANDU_DEV_ERROR MANDU_DEV_WEB must be an absolute, readable local pet.html file")
                Darwin.exit(2)
            }
            devFile = url
            home = url
        } else {
            guard !devSmoke else {
                log("MANDU_DEV_ERROR --dev-reload-smoke-test requires MANDU_DEV_WEB")
                Darwin.exit(2)
            }
            guard let url = Bundle.main.url(forResource: "pet", withExtension: "html") else {
                fail("pet.html is missing from the app bundle")
                return
            }
            home = url.standardizedFileURL
        }
        configureWindow()
        if !smoke { configureMenu() }
        let defaultScreen = NSScreen.main ?? NSScreen.screens.first
        if let defaultScreen {
            let f = defaultScreen.visibleFrame
            let proposed = (!smoke && prefs.object(forKey: Defaults.x) != nil && prefs.object(forKey: Defaults.y) != nil)
                ? NSPoint(x: prefs.double(forKey: Defaults.x), y: prefs.double(forKey: Defaults.y))
                : NSPoint(x: f.maxX - panel.frame.width - 14, y: f.minY + 10)
            position(proposed, save: false)
        }
        if devFile == nil {
            loadHome()
        } else {
            configureDevelopment()
        }
        if !smoke { startWorldTimer() }
        if smoke {
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.fail("timed out awaiting ready and visible geometry") }
        }
    }

    // A single explicitly chosen self-contained local file is the only dev source.
    // Resolve /tmp-style symlink parents, but do not accept a symlink alias to a different file.
    private func validateDevFile(_ raw: String) -> URL? {
        guard raw.hasPrefix("/") else { return nil }
        let entered = URL(fileURLWithPath: raw, isDirectory: false)
        let url = entered.standardizedFileURL.resolvingSymlinksInPath()
        guard entered.lastPathComponent == "pet.html", url.lastPathComponent == "pet.html",
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let count = values.fileSize, (1...8_000_000).contains(count),
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    private func configureDevelopment() {
        // The editable renderer is deliberately not a web server or a browser tab.
        // Even if HTML adds remote subresources, WK content rules block the network.
        let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}]"#
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "ManduDevelopmentLocalOnlyV1", encodedContentRuleList: rules
        ) { [weak self] result, error in
            guard let self else { return }
            guard let result, error == nil else {
                self.log("MANDU_DEV_ERROR could not initialize local-only WebKit rules")
                Darwin.exit(2)
            }
            self.devNetworkBlock = result
            self.web.configuration.userContentController.add(result)
            Darwin.signal(SIGUSR1, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.reloadDevelopment() }
            }
            self.devSignal = source
            source.resume()
            self.log("MANDU_DEV_HOOK_READY")
            self.loadHome()
        }
    }

    private func loadHome() {
        guard let home else { return }
        // Release can read its bundle resources; dev can read only the selected HTML.
        web.loadFileURL(home, allowingReadAccessTo: devFile == nil ? home.deletingLastPathComponent() : home)
    }

    private func reloadDevelopment() {
        guard let chosen = devFile, validateDevFile(chosen.path) == chosen,
              let content = panel.contentView else {
            log("MANDU_DEV_ERROR reload skipped: pet.html is not readable")
            return
        }
        overlay.finishDrag(cancelled: true)
        if let token = screenPounce?.token { finishScreenPounce(token: token, interrupted: true, revealImmediately: true) }
        if let token = homeViewportToken { revealScreenPounceHome(token: token) }
        if let exit = flickExit { finishFlickExit(token: exit.token) }
        cancelFlickReturnVisual()
        hasFlickVisualBridge = false
        generation += 1
        ready = false
        hangFrom = nil
        resetPointerBridge()
        panel.ignoresMouseEvents = !moving
        stopPointerTimer()
        syncMenu()
        // Keep the native AppKit window, menu and explicit hide/recall state.
        // Message identity rejects callbacks from previous edit generations.
        let previous = web!
        let replacement = makeWebView(frame: content.bounds)
        web = replacement
        previous.navigationDelegate = nil
        previous.configuration.userContentController.removeScriptMessageHandler(forName: "mandu")
        previous.stopLoading()
        previous.removeFromSuperview()
        content.addSubview(replacement, positioned: .below, relativeTo: overlay)
        log("MANDU_DEV_RELOAD generation=\(generation)")
        loadHome()
    }

    private func configureWindow() {
        panel = PetPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = true
        panel.onMenu = { [weak self] point in self?.item?.menu?.popUp(positioning: nil, at: point, in: nil) }
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle] // 전체 화면 위에는 뜨지 않는다

        let content = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        web = makeWebView(frame: content.bounds)
        content.addSubview(web)

        overlay = MoveView(frame: content.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.isHidden = true
        overlay.onShift = { [weak self] point in
            guard let self, self.moving else { return }
            self.dragPanel(to: point, save: true)
        }
        overlay.onDragBegin = { [weak self] in
            guard let self, self.moving else { return }
            self.holdShift = 0
            self.leavePerch()
            self.host("beginPlacementLift")
        }
        overlay.onDragEnd = { [weak self] cancelled in
            guard let self, self.moving else { return }
            self.host("endPlacementLift", cancelled ? "true" : "false")
            self.settleWorld()
        }
        overlay.onDone = { [weak self] in self?.setMove(false) }
        content.addSubview(overlay)
        panel.contentView = content
    }

    private func makeWebView(frame: NSRect) -> PetWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = smoke ? .nonPersistent() : .default()
        config.userContentController.add(self, name: "mandu")
        if let devNetworkBlock { config.userContentController.add(devNetworkBlock) }
        let view = PetWebView(frame: frame, configuration: config)
        view.navigationDelegate = self
        view.autoresizingMask = [.width, .height]
        view.underPageBackgroundColor = .clear
        // This local prototype uses a guarded WebKit SPI, not an Apple public API.
        if view.responds(to: NSSelectorFromString("_setDrawsBackground:")) {
            view.setValue(false, forKey: "drawsBackground")
        }
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        return view
    }

    private func configureMenu() {
        item = NSStatusBar.system.statusItem(withLength: devFile == nil ? NSStatusItem.squareLength : NSStatusItem.variableLength)
        if devFile != nil {
            item.button?.title = "🐾 개발"
        } else if let symbol = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "찐만두") {
            symbol.isTemplate = true
            item.button?.image = symbol
        } else {
            item.button?.title = "만두"
        }
        item.button?.toolTip = devFile == nil ? "찐만두" : "찐만두 개발 모드"
        item.menu = makeMenu()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = self
            menu.addItem(entry)
            return entry
        }
        bondItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        bondItem.isEnabled = false
        menu.addItem(bondItem)
        giftItem = NSMenuItem(title: "받은 선물", action: nil, keyEquivalent: "")
        menu.addItem(giftItem)
        menu.addItem(.separator())
        recallItem = add("다시 부르기", #selector(recallFromMenu))
        hideItem = add("숨기기", #selector(toggleManualHide))
        menu.addItem(.separator())
        let settings = NSMenu(title: "설정")
        settings.autoenablesItems = false
        func option(_ title: String, _ action: Selector, _ note: String?) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            // 이름만으로는 알기 어려워 바로 밑에 설명을 붙인다. 옛 macOS에서는 마우스를 올리면 나온다.
            if #available(macOS 14.4, *) { entry.subtitle = note } else { entry.toolTip = note }
            settings.addItem(entry)
            return entry
        }
        roamItem = option("돌아다니기", #selector(toggleRoam), "화면을 걸어 다니고 커서도 사냥해요")
        pounceItem = option("화면덮치기", #selector(togglePounce), "가끔 화면에 철퍽 달라붙어요")
        resourceItem = option("간장경보", #selector(toggleResourceAlert), "맥이 힘들면 간장병이 떨려요. 빨간불이면 놀이를 쉬어요")
        soundItem = option("효과음", #selector(toggleSound), nil)
        let setup = NSMenuItem(title: "설정", action: nil, keyEquivalent: "")
        setup.submenu = settings
        menu.addItem(setup)
        _ = add("사용법 다시 보기", #selector(replayGuide))
        _ = add("찐만두 종료", #selector(quit), "q")
        menu.delegate = self
        syncMenu()
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) { syncMenu() }

    private func syncMenu() {
        guard recallItem != nil else { return }
        // 언제든 부를 수 있다. 커서가 있는 화면까지 전체 화면이면 끝날 때까지 기다린다.
        recallItem.isEnabled = ready && !(busyHidden && cursorScreenIsFull)
        hideItem.isEnabled = true
        hideItem.state = manualHidden ? .on : .off
        pounceItem.state = screenPounceEnabled ? .on : .off
        resourceItem.state = resourceAlertEnabled ? .on : .off
        soundItem.state = soundEnabled ? .on : .off
        roamItem.state = roamEnabled ? .on : .off
        bondItem.title = "만두  ·  " + ["낯가리는 중", "익숙해졌어요", "단짝이에요"][bondTier]
        syncGiftMenu()
    }

    private func syncGiftMenu() {
        let menu = NSMenu(title: "받은 선물")
        menu.autoenablesItems = false
        let day = DateFormatter()
        day.locale = Locale(identifier: "ko_KR")
        day.dateFormat = "M월 d일"
        let lines = gifts.isEmpty
            ? [bondTier == 0 ? "아직 없어요. 친해지면 물어다 줘요" : "아직 없어요. 곧 하나 물어 올 거예요"]
            : gifts.sorted { $0.at > $1.at }.map { "\($0.name)\($0.count > 1 ? " ×\($0.count)" : "")  ·  \(day.string(from: $0.at))" }
        for line in lines {
            let row = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            row.isEnabled = false
            row.attributedTitle = NSAttributedString(string: line, attributes: [.foregroundColor: NSColor.labelColor])
            menu.addItem(row)
        }
        giftItem.submenu = menu
        giftItem.title = gifts.isEmpty ? "받은 선물" : "받은 선물 \(gifts.count)가지"
    }

    @objc private func recallFromMenu() {
        guard ready, flickExit == nil else { return }
        if manualHidden { setManualHidden(false); host("come"); return }
        if busyHidden {
            guard !cursorScreenIsFull else { return }
            stepToCursorScreen()
            busyHidden = false
        }
        if hidden { showPet(call: true); return }
        // 걸어올 수 있으면 걸어온다. 돌아다니기를 껐으면 커서가 있는 모니터로 바로 옮긴다.
        if !roamEnabled, worldIdle, catScreen() != cursorScreen { stepToCursorScreen() }
        web.evaluateJavaScript("window.ManduHost?.come?.()") { [weak self] value, _ in
            // 빨간 간장경보에는 걸어오지 못하니 창째로 옮긴다.
            guard let self, value as? String == "busy", self.worldIdle, self.catScreen() != self.cursorScreen else { return }
            self.stepToCursorScreen()
        }
    }
    private var cursorScreen: NSScreen? {
        let cursor = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(cursor, $0.frame, false) }
    }
    private var cursorScreenIsFull: Bool { cursorScreen.map { coversScreen($0, readWorld()) } ?? false }
    private func stepToCursorScreen() {
        guard let visible = cursorScreen?.visibleFrame else { return }
        leavePerch()
        airborneUntil = 0
        panel.setFrameOrigin(NSPoint(x: max(visible.minX, min(visible.maxX - panel.frame.width, NSEvent.mouseLocation.x - catFoot.x)),
                                     y: originY(standingOn: visible.minY)))
        publishWorld()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Reopening the already-running app is a recall, never an override of 숨기기.
        if !manualHidden { recallFromMenu() }
        return false
    }

    // MARK: 사용법

    /// 처음 켰을 때 만두 옆 카드로 하나씩 해 보게 한다. 무시하고 넘어가면 다음에 켤 때 한 번 더, 모두 세 번까지만.
    private func offerGuide() {
        guard !smoke, !guideOffered, !hidden, !prefs.bool(forKey: Defaults.guideDone), prefs.integer(forKey: Defaults.guideShown) < 3 else { return }
        guideOffered = true
        prefs.set(prefs.integer(forKey: Defaults.guideShown) + 1, forKey: Defaults.guideShown)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.host("startGuide") }
    }
    @objc private func replayGuide() {
        let away = hidden
        if away { recallFromMenu() } else if worldIdle, catScreen() != cursorScreen { stepToCursorScreen() } // 보고 있는 화면에서 알려 준다
        DispatchQueue.main.asyncAfter(deadline: .now() + (away ? 1.2 : 0)) { [weak self] in self?.host("startGuide") }
    }
    /// 안내가 메뉴 막대를 가리키는 동안 발바닥을 세 번 깜빡인다.
    private func blinkStatusItem(_ left: Int = 6) {
        item?.button?.highlight(left % 2 == 0 && left > 0)
        guard left > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.blinkStatusItem(left - 1) }
    }

    @objc private func toggleManualHide() { setManualHidden(!manualHidden) }
    @objc private func togglePounce() {
        screenPounceEnabled.toggle()
        if !smoke { prefs.set(screenPounceEnabled, forKey: Defaults.screenPounce) }
        if !screenPounceEnabled, let token = screenPounce?.token {
            finishScreenPounce(token: token, interrupted: true)
        }
        publishScreenPounceOption()
        syncMenu()
    }
    @objc private func toggleRoam() {
        roamEnabled.toggle()
        if !smoke { prefs.set(roamEnabled, forKey: Defaults.roam) }
        leavePerch()
        publishWorld()
        startWorldTimer()
        syncMenu()
    }
    @objc private func toggleSound() {
        soundEnabled.toggle()
        if !smoke { prefs.set(soundEnabled, forKey: Defaults.sound) }
        host("setSoundEnabled", soundEnabled ? "true" : "false")
        syncMenu()
    }
    @objc private func toggleResourceAlert() {
        resourceAlertEnabled.toggle()
        if !smoke { prefs.set(resourceAlertEnabled, forKey: Defaults.resourceAlert) }
        syncResourceMonitor()
        syncMenu()
    }

    private func syncResourceMonitor() {
        guard resourceAlertEnabled, ready, !hidden, !manualHidden, !smoke else {
            resources.stop(reset: !resourceAlertEnabled)
            if !resourceAlertEnabled { resourcePanelOpen = false; observeOutsideMouseDownIfNeeded() }
            if ready && !hidden { publishResource(ResourceSnapshot(), level: 0, reason: "", force: true) }
            return
        }
        // A newly loaded renderer needs its current snapshot even at normal level.
        resourceNeedsInitial = true
        resources.start()
    }

    private func syncRankReader() {
        resourceRanks = nil
        rankSession = nil
        guard !smoke, resourcePanelOpen, resourceAlertEnabled, resources.active,
              ready, !moving, !hidden, let web else {
            rankReader.stop()
            return
        }
        let key = UUID()
        let currentWeb = ObjectIdentifier(web)
        rankSession = key
        rankReader.start(session: key) { [weak self] key, ranks in
            Task { @MainActor [weak self] in
                guard let self, let current = self.web, ObjectIdentifier(current) == currentWeb,
                      self.rankSession == key, self.resourcePanelOpen, self.resourceAlertEnabled,
                      self.ready, !self.hidden, !self.moving else { return }
                self.resourceRanks = ranks
                self.resources.publish()
            }
        }
    }

    private func publishResource(_ state: ResourceSnapshot, level: Int, reason: String, force: Bool = false) {
        guard ready, !hidden else { return }
        let changed = resourceLevel != level
        let reasonChanged = lastResourceReason != reason
        let tierChanged = lastResourceTier != state.tier
        lastResourceReason = reason
        lastResourceTier = state.tier
        if changed && level == 2 {
            // A late geometry/tool message cannot re-arm a mat after critical pressure.
            // Do not break a cat drag, move overlay, flick, recall or status controls.
            if hoverToolActive {
                pointerCaptured = false
                controls = []
            }
            outsideDismissPending = false
            relinquishToolRegion()
            if !smoke { tickPointer() }
        }
        resourceLevel = level
        // Sample fast, but while the details are closed wake WebKit only for
        // meaningful transitions. Opening the panel requests the latest sample.
        guard force || resourceNeedsInitial || changed || reasonChanged || tierChanged || resourcePanelOpen else { return }
        resourceNeedsInitial = false
        let panelRanks = resourcePanelOpen && resourceAlertEnabled ? resourceRanks : nil
        if let payload = state.payload(enabled: resourceAlertEnabled, level: level, reason: reason, ranks: panelRanks) {
            host("setResourceState", payload)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func host(_ method: String, _ payload: String = "") {
        guard ready else { return }
        web.evaluateJavaScript("window.ManduHost?.\(method)?.(\(payload))") { _, error in
            if let error { NSLog("ManduHost \(method): \(error.localizedDescription)") }
        }
    }

    private func publishScreenPounceOption() {
        let effective = screenPounceEnabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        host("setScreenPounceEnabled", effective ? "true" : "false")
    }

    @objc private func activeSpaceChanged() {
        if !smoke { tickWorld() }
    }

    @objc private func accessibilityDisplayChanged() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let token = screenPounce?.token {
            finishScreenPounce(token: token, interrupted: true)
        }
        publishScreenPounceOption()
    }

    private func beginScreenPounce() {
        guard screenPounceEnabled, ready, !hidden, !manualHidden, !moving, !flickPresentationActive,
              !screenPounceChangingViewport, !hoverToolActive,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              NSEvent.pressedMouseButtons == 0, web != nil,
              let screen = panel.screen ?? display(near: currentCatAnchor()),
              let layout = ScreenPouncePlacement.layout(in: screen.visibleFrame, homeFoot: currentCatAnchor()) else { return }

        let token = createFlickToken()
        screenPounce = ScreenPounceState(token: token, home: panel.frame)
        pauseNativePointer()
        lastButton = NSEvent.pressedMouseButtons & 1 != 0
        panel.alphaValue = 0
        panel.setFrame(layout.frame, display: false)
        scheduleScreenPounceTimeout(token: token, after: 0.48)
        beginScreenPounceInResizedWebView(token: token, layout: layout, deadline:
            ProcessInfo.processInfo.systemUptime + 0.29)
    }

    private func beginScreenPounceInResizedWebView(token: Int, layout: ScreenPouncePlacement, deadline: TimeInterval) {
        guard screenPounce?.token == token, let target = web else { return }
        let frame = panel.frame
        // The WebContent process may apply a window resize one IPC turn later.
        // Wait for its actual size before asking it to begin the presentation.
        let js = """
            (Math.abs(window.innerWidth - \(Double(frame.width))) > 2 ||
             Math.abs(window.innerHeight - \(Double(frame.height))) > 2)
            ? 'viewport-pending'
            : window.ManduHost?.beginScreenPounce?.(\(token),\(Double(layout.source.x)),\(Double(layout.source.y)),
                \(Double(layout.center.x)),\(Double(layout.center.y)),\(Double(layout.floorY)))
            """
        target.evaluateJavaScript(js) { [weak self, weak target] value, error in
            guard let self, let target, self.web === target, self.screenPounce?.token == token else { return }
            if error == nil, value as? String == "viewport-pending",
               ProcessInfo.processInfo.systemUptime < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.018) { [weak self] in
                    self?.beginScreenPounceInResizedWebView(token: token, layout: layout, deadline: deadline)
                }
            } else if error != nil || value as? Bool != true {
                self.finishScreenPounce(token: token, interrupted: true)
            }
        }
    }

    private func requestScreenPounceHome(token: Int, vx: CGFloat?, vy: CGFloat?) {
        guard var active = screenPounce, active.token == token, active.painted, !active.returning,
              let vx, let vy, abs(vx) <= 2_500, abs(vy) <= 2_500, hypot(vx, vy) >= 680,
              let target = web else { return }
        active.returning = true
        screenPounce = active
        stopPointerTimer()
        pointerCaptured = false
        panel.ignoresMouseEvents = true
        clearHover()
        scheduleScreenPounceTimeout(token: token, after: 0.95)
        target.evaluateJavaScript("window.ManduHost?.returnScreenPounce?.(\(token))") { [weak self, weak target] value, error in
            guard let self, let target, self.web === target else { return }
            if error != nil || value as? Bool != true { self.finishScreenPounce(token: token, interrupted: true) }
        }
    }

    private func scheduleScreenPounceTimeout(token: Int, after seconds: TimeInterval) {
        screenPounceWatchdog?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishScreenPounce(token: token, interrupted: true) }
        }
        screenPounceWatchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishScreenPounce(token: Int, interrupted: Bool, revealImmediately: Bool = false) {
        guard let active = screenPounce, active.token == token else { return }
        screenPounceWatchdog?.invalidate()
        screenPounceWatchdog = nil
        screenPounce = nil
        homeViewportToken = token
        pauseNativePointer()
        lastButton = NSEvent.pressedMouseButtons & 1 != 0
        panel.alphaValue = 0
        panel.setFrame(active.home, display: false)
        position(active.home.origin, save: false)
        host("finishScreenPounce", "\(token),\(interrupted)")
        if revealImmediately || hidden || manualHidden {
            revealScreenPounceHome(token: token)
        } else {
            let timer = Timer(timeInterval: 0.24, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.revealScreenPounceHome(token: token) }
            }
            screenPounceWatchdog = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func revealScreenPounceHome(token: Int) {
        guard homeViewportToken == token else { return }
        screenPounceWatchdog?.invalidate()
        screenPounceWatchdog = nil
        homeViewportToken = nil
        panel.alphaValue = 1
        if !hidden && !manualHidden { startPointerTimer(); tickPointer() }
    }

    private func discardScreenPounce() {
        screenPounceWatchdog?.invalidate()
        screenPounceWatchdog = nil
        screenPounce = nil
        homeViewportToken = nil
    }

    private func acceptScreenPounceGeometry(token: CGFloat?, size: NSSize?) -> Bool {
        if let active = screenPounce {
            return token == CGFloat(active.token) && size.map(matchesPanelViewport) == true
        }
        if homeViewportToken != nil {
            return token == nil && size.map(matchesPanelViewport) == true
        }
        return token == nil
    }

    private func matchesPanelViewport(_ size: NSSize) -> Bool {
        abs(size.width - panel.frame.width) <= 2 && abs(size.height - panel.frame.height) <= 2
    }

    private func setMove(_ newValue: Bool) {
        if newValue && (hidden || manualHidden || !ready || flickPresentationActive) { return }
        finishBodyGrab(cancelled: true)
        if newValue, let token = screenPounce?.token {
            finishScreenPounce(token: token, interrupted: true, revealImmediately: true)
        }
        if newValue, let token = homeViewportToken { revealScreenPounceHome(token: token) }
        if !newValue { overlay.finishDrag(cancelled: true) }
        moving = newValue
        panel.moving = newValue
        overlay.isHidden = !newValue
        if newValue {
            panel.ignoresMouseEvents = false
            if ready {
                panel.makeKeyAndOrderFront(nil)
                panel.makeFirstResponder(overlay)
            }
        } else if panel.isKeyWindow {
            panel.resignKey()
        }
        if newValue {
            controls = []
            resourcePanelOpen = false
            relinquishToolRegion()
            clearHover()
        }
        host("setMode", newValue ? "'move'" : "'normal'")
        position(panel.frame.origin, save: !newValue)
        if newValue { stopPointerTimer() } else { startPointerTimer() }
        tickPointer()
        syncMenu()
    }

    private func display(near point: NSPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? panel.screen ??
            NSScreen.main ?? NSScreen.screens.first
    }

    private func beginBodyGrab(token: Int) {
        guard bodyGrab == nil, !smoke, ready, !hidden, !manualHidden, !moving, !hoverToolActive,
              playArea == nil, !flickPresentationActive, !screenPounceChangingViewport,
              let start = panel.leftPress, NSEvent.pressedMouseButtons & 1 != 0 else {
            host("finishBodyGrab", "\(token),true")
            return
        }
        bodyGrab = BodyGrab(token: token, press: start, origin: panel.frame.origin)
        holdShift = 0
        leavePerch()
        pointerCaptured = true
        lastButton = true
        setPointerCadence(.precise)
        tickPointer()
    }

    private func finishBodyGrab(cancelled: Bool, notify: Bool = true) {
        guard let g = bodyGrab else { return }
        if cancelled { bodyGrab = nil }
        position(cancelled ? g.origin : g.target(NSEvent.mouseLocation), save: !cancelled)
        bodyGrab = nil
        pointerCaptured = false
        panel.ignoresMouseEvents = true
        if notify { host("finishBodyGrab", "\(g.token)," + (cancelled ? "true" : "false")) }
        settleWorld()
    }

    private func pauseNativePointer() {
        finishBodyGrab(cancelled: true)
        resourcePanelOpen = false
        pointerCaptured = false
        hit = nil; hitRows = []; hitVisible = false
        controls = []
        relinquishToolRegion()
        clearHover()
        panel.ignoresMouseEvents = true
        stopPointerTimer()
    }

    private func enterHiddenState() {
        hangFrom = nil
        if moving { setMove(false) }
        hidden = true
        resources.stop(reset: false)
        if let token = screenPounce?.token { finishScreenPounce(token: token, interrupted: true, revealImmediately: true) }
        if let token = homeViewportToken { revealScreenPounceHome(token: token) }
        showWhenReady = nil
        pauseNativePointer()
        panel.orderOut(nil)
        host("setVisible", "false")
    }

    // MARK: 바탕화면

    private func readWorld() -> DesktopWorld {
        DesktopWorld.read(primaryHeight: NSScreen.screens.first?.frame.height ?? 0, excluding: getpid())
    }

    private func desktopScreen(_ screen: NSScreen) -> DesktopScreen {
        DesktopScreen(frame: screen.frame, visible: screen.visibleFrame, safeTop: screen.safeAreaInsets.top)
    }

    /// 고양이가 있는 모니터. 창은 늘 한 모니터 안에 두므로 발이 화면 밖에 있어도 창 가운데로 판단한다.
    private func catScreen() -> NSScreen? {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        return NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.screens.max {
            let a = $0.frame.intersection(panel.frame), b = $1.frame.intersection(panel.frame)
            return a.width * a.height < b.width * b.height
        }
    }

    private var footPoint: NSPoint { NSPoint(x: panel.frame.minX + catFoot.x, y: panel.frame.maxY - catFoot.y) }
    private func originY(standingOn y: CGFloat) -> CGFloat { y - (panel.frame.height - catFoot.y) }
    private var worldIdle: Bool {
        ready && !hidden && !manualHidden && !moving && bodyGrab == nil && hangFrom == nil && !flickPresentationActive && !screenPounceChangingViewport
    }

    private func startWorldTimer() {
        guard !smoke else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // 앉은 창이 움직이는 동안만 화면 주기로 따라가고, 앉아 있을 땐 초당 8번, 바닥에서는 초당 1번만 본다.
        let interval = hangFrom != nil ? 1.0 / 60 : perchID == nil ? 1 : now - perchMovedAt < 0.6 ? 1.0 / 60 : 0.12
        guard worldTimer == nil || interval != worldInterval else { return }
        worldTimer?.invalidate()
        worldInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickWorld() }
        }
        timer.tolerance = interval * 0.1
        worldTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func coversScreen(_ screen: NSScreen, _ world: DesktopWorld) -> Bool {
        world.isFullScreen(desktopScreen(screen), menuBarAutoHides: UserDefaults.standard.object(forKey: "_HIHideMenuBar") as? Bool == true,
                           frontIsFullScreen: NSApp.currentSystemPresentationOptions.contains(.fullScreen))
    }

    private func tickWorld() {
        defer { startWorldTimer() }
        guard ready, !manualHidden, let screen = catScreen() else { return }
        if hangFrom != nil { followCursor(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let world = readWorld()
        updateFullScreen(coversScreen(screen, world))
        if now - presenceCheckedAt >= 5 {
            presenceCheckedAt = now
            // 무엇을 입력했는지는 알 수 없고, 마지막 입력 뒤로 몇 초 지났는지만 읽는다.
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
            switch presence.feed(now: Date(), idle: idle, hour: Calendar.current.component(.hour, from: Date())) {
            case .back(let away): if worldIdle { host("presence", "'back',\(Int(away))") }
            case .late: if worldIdle { host("presence", "'late'") }
            case nil: break
            }
        }
        guard roamEnabled, worldIdle, now >= airborneUntil else { return }
        guard let id = perchID else {
            let gap = footPoint.y - world.surface(below: footPoint, on: desktopScreen(screen)).y
            if abs(gap) > 1 { settleWorld(world) }
            return
        }
        switch world.support(id: id, x: footPoint.x) {
        case .gone: dropFromPerch(world)
        case .covered:
            if let since = perchCoveredSince { if now - since > 0.7 { dropFromPerch(world) } } else { perchCoveredSince = now }
        case .standing(let frame):
            perchCoveredSince = nil
            guard let old = perchFrame, frame != old else { perchFrame = frame; return }
            let dx = abs(frame.width - old.width) < 1 ? frame.minX - old.minX : 0, dy = frame.maxY - old.maxY
            perchFrame = frame
            perchMovedAt = now
            let from = panel.frame.origin
            panel.setFrameOrigin(NSPoint(x: from.x + dx, y: from.y + dy))
            sendCarry(dx: dx, dy: -dy)
            let visible = screen.visibleFrame
            // 창이 화면 끝으로 나가거나 순간 이동하면 더는 타고 있을 수 없다.
            if hypot(dx, dy) > 700 || footPoint.y > visible.maxY - 60 || panel.frame.minX < visible.minX - 1 || panel.frame.maxX > visible.maxX + 1 {
                panel.setFrameOrigin(clampedDesktopOrigin(panel.frame.origin) ?? from)
                dropFromPerch(world)
            } else { publishWorld() }
        }
    }

    // MARK: 커서 습격

    private func publishCursor() {
        let cursor = NSEvent.mouseLocation, foot = footPoint
        // 누르고 있거나 다른 모니터로 갔으면 이번엔 덮치지 않는다.
        guard worldIdle, NSEvent.pressedMouseButtons == 0, catScreen()?.frame.contains(cursor) == true else { host("cursorAt", "null,null"); return }
        host("cursorAt", "\(Double(cursor.x - foot.x)),\(Double(cursor.y - foot.y))")
    }

    private func grabCursor() {
        let cursor = NSEvent.mouseLocation, mouth = NSPoint(x: footPoint.x, y: footPoint.y + Self.mouthHeight)
        guard roamEnabled, worldIdle, NSEvent.pressedMouseButtons == 0, hypot(cursor.x - mouth.x, cursor.y - mouth.y) < 120 else { host("hangState", "false,'miss'"); return }
        leavePerch()
        holdShift = 0
        hangFrom = NSPoint(x: catFoot.x, y: catFoot.y - Self.mouthHeight)
        // 매달린 동안에도 클릭과 스크롤은 모두 아래 앱으로 간다.
        panel.ignoresMouseEvents = true
        clearHover()
        host("hangState", "true")
        startWorldTimer()
    }

    private func followCursor() {
        guard let from = hangFrom else { return }
        guard ready, !hidden, !moving, bodyGrab == nil, !flickPresentationActive, !screenPounceChangingViewport else { hangFrom = nil; return }
        if NSEvent.pressedMouseButtons != 0 { host("hangState", "false,'press'") }
        let cursor = NSEvent.mouseLocation, now = panel.frame.origin
        let goal = NSPoint(x: cursor.x + 4 - from.x, y: cursor.y - 9 + from.y - panel.frame.height)
        // 처음 물 때 툭 끊기지 않게 남은 거리의 절반씩 다가붙는다.
        let step = NSPoint(x: now.x + holdShift, y: now.y), gap = hypot(goal.x - step.x, goal.y - step.y)
        dragPanel(to: gap < 2 ? goal : NSPoint(x: step.x + (goal.x - step.x) * 0.55, y: step.y + (goal.y - step.y) * 0.55), save: false)
    }

    private func letGoCursor() {
        guard hangFrom != nil else { settleWorld(); return }
        hangFrom = nil
        airborneUntil = 0
        settleWorld()
        tickPointer()
    }

    private func leavePerch() { perchID = nil; perchFrame = nil; perchCoveredSince = nil }

    private func dropFromPerch(_ world: DesktopWorld) {
        leavePerch()
        guard let screen = catScreen() else { return }
        let foot = NSPoint(x: footPoint.x, y: footPoint.y - 8)
        fall(footPoint.y - world.surface(below: foot, on: desktopScreen(screen)).y)
    }

    private func fall(_ distance: CGFloat) {
        guard distance > 1 else { return }
        leavePerch()
        airborneUntil = ProcessInfo.processInfo.systemUptime + 5
        host("fallWorld", "\(Double(distance))")
    }

    /// 뛰거나 떨어지거나 놓인 뒤: 발밑이 가까우면 딱 맞춰 세우고, 비어 있으면 떨어뜨린다.
    private func settleWorld(_ current: DesktopWorld? = nil) {
        guard roamEnabled, ready, !hidden, bodyGrab == nil, hangFrom == nil, !flickPresentationActive, !screenPounceChangingViewport, let screen = catScreen() else { return }
        let world = current ?? readWorld(), floor = world.surface(below: footPoint, on: desktopScreen(screen), reach: 14), gap = footPoint.y - floor.y
        guard gap <= 6 else { fall(gap); return }
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: originY(standingOn: floor.y)))
        perchID = floor.id
        perchFrame = floor.id.flatMap { id in world.windows.first { $0.id == id }?.frame }
        perchCoveredSince = nil
        savePlace()
        publishWorld(world: world)
        startWorldTimer()
    }

    private func savePlace() {
        guard !smoke else { return }
        prefs.set(Double(panel.frame.minX), forKey: Defaults.x)
        prefs.set(Double(panel.frame.minY), forKey: Defaults.y)
        prefs.set(Double(catFoot.x), forKey: Defaults.catX)
    }

    private func neighbor(of screen: NSScreen, side: Int) -> NSScreen? {
        NSScreen.screens.first {
            $0 != screen && abs(side < 0 ? $0.frame.maxX - screen.frame.minX : $0.frame.minX - screen.frame.maxX) < 2 &&
                min($0.frame.maxY, screen.frame.maxY) - max($0.frame.minY, screen.frame.minY) > 100
        }
    }

    private func worldPayload(token: Int? = nil, world: DesktopWorld? = nil) -> String {
        guard let screen = catScreen() else { return "{\"on\":false}" }
        let edge: CGFloat = 62 * 400 / 680, visible = screen.visibleFrame, foot = footPoint, frame = panel.frame
        let left = frame.minX - visible.minX, right = visible.maxX - frame.maxX
        var state: [String: Any] = [
            "on": roamEnabled, "L": max(0, left), "R": max(0, right), "top": max(0, frame.maxY - visible.maxY),
            "l": max(0, left + catFoot.x - edge), "r": max(0, right + frame.width - edge - catFoot.x), "drop": max(0, foot.y - visible.minY),
            "up": max(0, visible.maxY - foot.y - DesktopWorld.headroom)
        ]
        let seen = (world ?? readWorld()).perches(on: desktopScreen(screen))
        if let id = perchID, let me = seen.first(where: { $0.id == id && foot.x >= $0.minX - 10 && foot.x <= $0.maxX + 10 }) {
            state["perch"] = ["l": foot.x - me.minX, "r": me.maxX - foot.x]
        }
        if let token {
            state["token"] = token
            state["perches"] = seen.filter { $0.id != perchID }.prefix(12).map { ["l": $0.minX - foot.x, "r": $0.maxX - foot.x, "dy": $0.y - foot.y] }
            let sides = (left: neighbor(of: screen, side: -1), right: neighbor(of: screen, side: 1))
            state["sides"] = ["l": sides.left != nil, "r": sides.right != nil]
            let cursor = NSEvent.mouseLocation
            if screen.frame.contains(cursor) { state["cursor"] = [cursor.x - foot.x, cursor.y - foot.y] }
            else if sides.left?.frame.contains(cursor) == true { state["cursorSide"] = "l" }
            else if sides.right?.frame.contains(cursor) == true { state["cursorSide"] = "r" }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: state) else { return "{\"on\":false}" }
        return String(decoding: data, as: UTF8.self)
    }

    private func publishWorld(token: Int? = nil, world: DesktopWorld? = nil) {
        guard ready else { return }
        host("setWorld", worldPayload(token: token, world: world))
    }

    private func shiftWorld(dx: CGFloat, dy: CGFloat) {
        guard roamEnabled, worldIdle, abs(dx) <= 200, abs(dy) <= 200, let visible = catScreen()?.visibleFrame else { return }
        let o = panel.frame.origin
        panel.setFrameOrigin(NSPoint(x: max(visible.minX, min(visible.maxX - panel.frame.width, o.x + dx)),
                                     y: max(originY(standingOn: visible.minY), o.y - dy)))
    }

    private func hopWorld(side: Int) {
        guard roamEnabled, worldIdle, let screen = catScreen(), let next = neighbor(of: screen, side: side),
              !coversScreen(next, readWorld()) else { host("enterWorld", "null"); return }
        leavePerch()
        let visible = next.visibleFrame
        panel.setFrameOrigin(NSPoint(x: side > 0 ? visible.minX : visible.maxX - panel.frame.width, y: originY(standingOn: visible.minY)))
        host("enterWorld", worldPayload())
    }

    /// 창이 옮겨 준 거리를 페이지에 알려 다리와 간장병이 관성을 느끼게 한다.
    private func sendCarry(dx: CGFloat, dy: CGFloat) {
        carryPending.x += dx
        carryPending.y += dy
        guard !carryInFlight, abs(carryPending.x) + abs(carryPending.y) > 0.1, ready, let target = web else { return }
        let send = carryPending
        carryPending = .zero
        carryInFlight = true
        target.evaluateJavaScript("window.ManduHost?.carry?.(\(Double(send.x)),\(Double(send.y)))") { [weak self] _, _ in
            guard let self else { return }
            self.carryInFlight = false
            self.sendCarry(dx: 0, dy: 0)
        }
    }

    /// 손에 들린 고양이: 창을 옮기고, 화면 끝에 막힌 만큼은 창 안에서 따라가게 한다.
    private func dragPanel(to target: NSPoint, save: Bool) {
        let from = panel.frame.origin
        position(target, save: save)
        let now = panel.frame.origin
        sendCarry(dx: now.x - from.x, dy: from.y - now.y)
        let rest = target.x - now.x
        if abs(rest - holdShift) > 0.5 { holdShift = rest; host("setHoldShift", "\(Double(rest))") }
    }

    private func updateFullScreen(_ covered: Bool) {
        if covered && !hidden && !flickPresentationActive {
            busyHidden = true
            enterHiddenState()
            syncMenu()
        } else if !covered && busyHidden {
            busyHidden = false
            if !flickHidden && !manualHidden { showPet(call: false) }
        }
    }

    private func cancelFlickExitVisual() {
        flickExitWatchdog?.invalidate()
        flickExitWatchdog = nil
        flickExit = nil
    }

    private func cancelFlickReturnVisual() {
        flickReturnWatchdog?.invalidate()
        flickReturnWatchdog = nil
        flickReturnToken = nil
    }

    private func createFlickToken() -> Int {
        nextFlickToken = nextFlickToken >= 1_000_000_000 ? 1 : nextFlickToken + 1
        return nextFlickToken
    }

    private func setManualHidden(_ value: Bool) {
        guard manualHidden != value else { return }
        manualHidden = value
        cancelAutoRecall()
        if !smoke { prefs.set(value, forKey: Defaults.manualHide) }
        if value {
            cancelFlickExitVisual()
            cancelFlickReturnVisual()
            lastFlickVelocity = nil
            showWhenReady = nil
            flickHidden = false
            busyHidden = false
            if !hidden { enterHiddenState() }
            syncMenu()
        } else { showPet(call: false) }
    }

    private func currentCatAnchor() -> NSPoint {
        let frame = panel.frame
        if let shape = hitVisible ? hit : lastVisibleCat, !shape.isEmpty,
           viewport.width > 0, viewport.height > 0 {
            return NSPoint(x: frame.minX + shape.midX * frame.width / viewport.width,
                           y: frame.maxY - shape.maxY * frame.height / viewport.height)
        }
        return NSPoint(x: frame.minX + 0.58 * frame.width, y: frame.minY + 0.12 * frame.height)
    }

    private func beginFlick(vx: CGFloat?, vy: CGFloat?) {
        guard ready, !moving, !hidden, !manualHidden, !flickPresentationActive, !screenPounceChangingViewport else { return }
        guard hasFlickVisualBridge, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let vx, let vy, vx.isFinite, vy.isFinite, abs(vx) <= 20_000, abs(vy) <= 20_000 else {
            settleFlick(velocity: nil)
            return
        }
        let speed = hypot(vx, vy)
        guard speed > 1 else { settleFlick(velocity: nil); return }
        let scale = min(1.0, 2_400 / speed)
        let velocity = NSPoint(x: vx * scale, y: vy * scale)
        let token = createFlickToken()
        flickExit = FlickExitState(token: token, velocity: velocity)
        pauseNativePointer()
        syncMenu()
        // The renderer holds the hiss, then swishes; allow both phases before falling back.
        let watchdog = Timer(timeInterval: 0.79, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishFlickExit(token: token) }
        }
        flickExitWatchdog = watchdog
        RunLoop.main.add(watchdog, forMode: .common)
        guard let target = web else { finishFlickExit(token: token); return }
        target.evaluateJavaScript("window.ManduHost?.animateFlickOut?.(\(Double(velocity.x)),\(Double(velocity.y)),\(token))") { [weak self, weak target] value, error in
            guard let self, let target, self.web === target else { return }
            if error != nil || value as? Bool != true { self.finishFlickExit(token: token, allowReturnMotion: false) }
        }
    }

    private func finishFlickExit(token: Int, allowReturnMotion: Bool = true) {
        guard let exit = flickExit, exit.token == token else { return }
        cancelFlickExitVisual()
        guard !hidden, !manualHidden else { return }
        settleFlick(velocity: allowReturnMotion ? exit.velocity : nil)
    }

    private func settleFlick(velocity: NSPoint?) {
        guard !hidden, !manualHidden else { return }
        // A flick is temporary. No monitor, marker or repeating timer while away.
        lastFlickVelocity = velocity
        flickHidden = true
        enterHiddenState()
        cancelAutoRecall()
        let now = Date()
        autoRecallDeadline = now.addingTimeInterval(180)
        armAutoRecall(at: now.addingTimeInterval(Double.random(in: 60...180)))
        syncMenu()
    }

    private func cancelAutoRecall() {
        autoRecallTimer?.invalidate()
        autoRecallTimer = nil
        autoRecallDeadline = nil
    }

    private func armAutoRecall(at when: Date) {
        autoRecallTimer?.invalidate()
        let timer = Timer(fire: when, interval: 0, repeats: false) { [weak self] fired in
            MainActor.assumeIsolated {
                guard let self, self.autoRecallTimer === fired else { return }
                self.autoRecallTimer = nil
                self.tryAutoRecall(now: Date(), cursor: NSEvent.mouseLocation)
            }
        }
        autoRecallTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tryAutoRecall(now: Date, cursor: NSPoint) {
        guard flickHidden, hidden, !manualHidden, let deadline = autoRecallDeadline else {
            cancelAutoRecall()
            return
        }
        if now < deadline, let p = cssPoint(for: cursor), let cat = lastVisibleCat, cat.contains(p),
           lastVisibleRows.isEmpty || lastVisibleRows.contains(where: { $0.contains(p) }) {
            // Leave the cursor alone briefly, without turning a temporary
            // dismissal into an indefinite hide. Never resample the 1–3 min delay.
            armAutoRecall(at: min(now.addingTimeInterval(2), deadline))
            return
        }
        showPet(call: false)
    }

    private func showPet(call: Bool) {
        guard !manualHidden, flickExit == nil else { return }
        cancelAutoRecall()
        if busyHidden { flickHidden = false; syncMenu(); return } // 전체 화면이 끝나면 그때 나온다
        let velocity = hidden && flickHidden && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? lastFlickVelocity : nil
        lastFlickVelocity = nil
        hidden = false
        flickHidden = false
        if ready {
            syncResourceMonitor()
            presentVisible(call: call, velocity: velocity)
        }
        else { showWhenReady = (call: call, velocity: velocity) }
        syncMenu()
    }

    private func presentVisible(call: Bool, velocity: NSPoint?) {
        guard ready, !hidden, !manualHidden else { return }
        if let velocity, let target = web {
            pauseNativePointer()
            let token = createFlickToken()
            flickReturnToken = token
            let watchdog = Timer(timeInterval: 0.58, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.flickReturnToken == token else { return }
                    self.host("setVisible", "true")  // only the stalled-renderer fallback.
                    self.finishFlickReturn(token: token)
                }
            }
            flickReturnWatchdog = watchdog
            RunLoop.main.add(watchdog, forMode: .common)
            let normalCall = call ? "window.ManduHost?.call?.();" : ""
            let js = "(() => { if (window.ManduHost?.showFlickReturn?.(\(Double(velocity.x)),\(Double(velocity.y)),\(token)) === true) return true; window.ManduHost?.setVisible?.(true); \(normalCall) return false; })()"
            target.evaluateJavaScript(js) { [weak self, weak target] value, error in
                guard let self, let target, self.web === target, self.flickReturnToken == token,
                      !self.hidden, !self.manualHidden else { return }
                // Don't reveal the old renderer/idle pose before JS applied its entrance pose.
                if error != nil { self.host("setVisible", "true") }
                if !self.smoke { self.panel.orderFrontRegardless() }
                if error != nil || value as? Bool != true { self.finishFlickReturn(token: token) }
            }
        } else {
            host("setVisible", "true")
            if call { host("call") }
            if !smoke { panel.orderFrontRegardless() }
            startPointerTimer()
            tickPointer()
        }
        syncMenu()
    }

    private func finishFlickReturn(token: Int) {
        guard flickReturnToken == token else { return }
        cancelFlickReturnVisual()
        if !hidden && !manualHidden && ready {
            if !smoke { panel.orderFrontRegardless() }
            startPointerTimer()
            tickPointer()
        }
        syncMenu()
    }

    private var shouldPollPointer: Bool {
        !smoke && ready && !hidden && !moving && !flickPresentationActive && homeViewportToken == nil &&
            screenPounce?.interactive != false && screenPounce?.returning != true
    }

    private func startPointerTimer() {
        guard shouldPollPointer, pointerTimer == nil else { return }
        setPointerCadence(.precise)
    }

    private func setPointerCadence(_ cadence: PointerPacing.Cadence) {
        guard shouldPollPointer, pointerCadence != cadence || pointerTimer == nil else { return }
        pointerTimer?.invalidate()
        let timer = Timer(timeInterval: cadence.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickPointer() }
        }
        timer.tolerance = cadence == .far ? 0.004 : 0.002
        pointerCadence = cadence
        pointerTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopPointerTimer() {
        pointerTimer?.invalidate()
        pointerTimer = nil
        pointerCadence = nil
        pointerPacing = PointerPacing()
    }

    private func pointerRoutingBounds(_ regions: PointerRegions) -> NSRect? {
        var bounds = regions.toolActive ? regions.playArea : regions.cat
        for control in regions.controls { bounds = bounds.map { $0.union(control) } ?? control }
        return bounds
    }

    private func refreshPointerAfterGeometry(areaChanged: Bool) {
        guard !smoke else { return }
        if screenPounce != nil && !shouldPollPointer {
            if pointerTimer != nil { stopPointerTimer() }
            pointerCaptured = false
            if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
            clearHover()
            return
        }
        guard shouldPollPointer else { return }
        let newlyPolling = pointerTimer == nil
        startPointerTimer()
        if newlyPolling || areaChanged {
            tickPointer()
            return
        }
        guard let point = pointerPacing.lastPoint else { return }
        let regions = pointerRegions()
        // Cached coordinates decide whether to wake. Only a capture-boundary
        // change or a newly nearby silhouette requests a fresh cursor position.
        let captureChanged = !pointerCaptured && regions.captures(point) == panel.ignoresMouseEvents
        let newlyNear = pointerCadence == .far && pointerRoutingBounds(regions)?
            .insetBy(dx: -PointerPacing.approachHalo, dy: -PointerPacing.approachHalo).contains(point) == true
        if captureChanged || newlyNear { tickPointer() }
    }

    private func resetPointerBridge() {
        finishBodyGrab(cancelled: true)
        resourcePanelOpen = false
        hit = nil; hitRows = []; controls = []; hitVisible = false
        relinquishToolRegion()
        hasOutsideDismissBridge = false
        outsideDismissPending = false
        pointerCaptured = false; lastButton = false
        hoverWanted = nil; hoverLastPoint = nil; hoverLastSentAt = 0
        hoverNextAt = 0; hoverInFlight = false
        pointerPacing = PointerPacing()
    }

    private func cssPoint(for screenPoint: NSPoint) -> NSPoint? {
        let f = panel.frame
        guard f.width > 0, f.height > 0, viewport.width > 0, viewport.height > 0,
              screenPoint.x.isFinite, screenPoint.y.isFinite else { return nil }
        return NSPoint(x: (screenPoint.x - f.minX) * viewport.width / f.width,
                       y: (f.maxY - screenPoint.y) * viewport.height / f.height)
    }

    private func pointerRegions() -> PointerRegions {
        PointerRegions(viewport: NSRect(origin: .zero, size: viewport), cat: hitVisible ? hit : nil,
                       rows: hitRows, controls: controls, playArea: playArea, toolActive: hoverToolActive)
    }

    private func relinquishToolRegion() {
        playArea = nil
        playAreaReportedAt = nil
        hoverToolActive = false
        if !resourcePanelOpen { stopOutsideMouseMonitor() }
    }

    private func stopOutsideMouseMonitor() {
        if let monitor = outsideMouseMonitor {
            NSEvent.removeMonitor(monitor)
            outsideMouseMonitor = nil
        }
    }

    private func observeOutsideMouseDownIfNeeded() {
        let activeMat = hoverToolActive && !outsideDismissPending && hasOutsideDismissBridge &&
            playArea != nil && (playAreaReportedAt.map { ProcessInfo.processInfo.systemUptime - $0 <= areaReportTimeout } ?? false)
        guard !smoke, ready, !hidden, !moving, activeMat || resourcePanelOpen else {
            stopOutsideMouseMonitor()
            return
        }
        guard outsideMouseMonitor == nil else { return }
        // AppKit delivers an asynchronous observation of mouse-downs dispatched to
        // OTHER applications. The event remains with its original destination.
        // No keyboard, global event tap, synthetic event, event contents/logging, or interception.
        outsideMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                if self?.resourcePanelOpen == true {
                    self?.resourcePanelOpen = false
                    self?.host("closeResourcePanel")
                    self?.observeOutsideMouseDownIfNeeded()
                    if self?.hoverToolActive != true { return }
                }
                // A Global NSEvent has no local window: locationInWindow is on the screen.
                // Fallback only for a non-global representation; never inspect another app.
                let screenPoint = event.window == nil ? event.locationInWindow : NSEvent.mouseLocation
                self?.handleOutsideMouseDown(at: screenPoint)
            }
        }
    }

    private func handleOutsideMouseDown(at screenPoint: NSPoint) {
        guard ready, !hidden, !moving, hoverToolActive, hasOutsideDismissBridge,
              !outsideDismissPending, let observedAt = playAreaReportedAt,
              ProcessInfo.processInfo.systemUptime - observedAt <= areaReportTimeout,
              let css = cssPoint(for: screenPoint),
              pointerRegions().dismissesToolAtOutsideDown(css) else { return }
        // The external app already owns the physical press. Disable the equipped
        // region synchronously; do not synthesize, cancel, or acknowledge its click.
        outsideDismissPending = true
        relinquishToolRegion()
        controls = []
        pointerCaptured = false
        lastButton = true
        panel.ignoresMouseEvents = true
        clearHover()
        host("putAwayTool", "'outside'")
    }

    private func clearHover() {
        hoverWanted = nil
        flushHover()
    }

    private func flushHover() {
        guard !smoke, ready, !hoverInFlight, let target = web else { return }
        if hoverWanted == nil && hoverLastPoint == nil { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let point = hoverWanted {
            if now < hoverNextAt { return }
            if let last = hoverLastPoint, abs(point.x - last.x) <= 0.15,
               abs(point.y - last.y) <= 0.15, now - hoverLastSentAt < (hoverToolActive ? 0.125 : 0.22) { return }
            // Do not quantize the 28 Hz target to the faster native hit-poll ticks.
            hoverNextAt = hoverNextAt > 0 && now - hoverNextAt < 0.08
                ? hoverNextAt + 1.0 / 28.0 : now + 1.0 / 28.0
        } else {
            hoverNextAt = 0
        }
        let inside = hoverWanted != nil
        let point = hoverWanted ?? .zero
        hoverLastPoint = hoverWanted
        hoverLastSentAt = now
        hoverInFlight = true
        // Positional data stays in the current local WK view, never goes to a server.
        let js = "window.ManduHost?.setHoverPointer?.(\(Double(point.x)),\(Double(point.y)),\(inside))"
        target.evaluateJavaScript(js) { [weak self, weak target] _, _ in
            guard let self, let target, self.web === target else { return }
            self.hoverInFlight = false
            // Especially important after hide/move invalidates or pauses polling.
            if self.hoverWanted == nil && self.hoverLastPoint != nil { self.flushHover() }
        }
    }

    private func tickPointer() {
        guard !smoke else { return }
        if !shouldPollPointer {
            if pointerTimer != nil { stopPointerTimer() }
            if !moving { pointerCaptured = false }
            if panel.ignoresMouseEvents != !moving { panel.ignoresMouseEvents = !moving }
            clearHover()
            return
        }
        if hangFrom != nil {
            pointerCaptured = false
            if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
            clearHover()
            return
        }
        if let g = bodyGrab {
            if NSEvent.pressedMouseButtons & 1 != 0 {
                // A held cat may cross a screen edge. Never integrate local
                // WebKit deltas after its containing window has moved.
                dragPanel(to: g.target(NSEvent.mouseLocation), save: false)
                return
            }
            finishBodyGrab(cancelled: false)
        }
        let now = ProcessInfo.processInfo.systemUptime
        if hasOutsideDismissBridge, let at = playAreaReportedAt, now - at > areaReportTimeout {
            // No fresh rendered report: let the desktop through, not a stale mask.
            let askRendererToPutAway = hoverToolActive && !outsideDismissPending
            if askRendererToPutAway { outsideDismissPending = true }
            relinquishToolRegion()
            controls = []
            if askRendererToPutAway { host("putAwayTool", "'stale'") }
        }
        guard let css = cssPoint(for: NSEvent.mouseLocation) else {
            if panel.ignoresMouseEvents == pointerCaptured { panel.ignoresMouseEvents = !pointerCaptured }
            clearHover()
            return
        }
        let regions = pointerRegions()
        let cadence = pointerPacing.update(point: css, now: now, bounds: pointerRoutingBounds(regions),
                                           precise: pointerCaptured || screenPounce?.interactive == true)
        setPointerCadence(cadence)
        // Check button state before arming even on a big pointer jump. Far from
        // every target, with no held press and an inert panel, that query has
        // no effect: the next near sample rechecks the actual button state.
        let probeButton = cadence == .precise || !panel.ignoresMouseEvents || pointerCaptured || lastButton
        let down = probeButton && NSEvent.pressedMouseButtons & 1 != 0
        if !down { pointerCaptured = false }
        else if !lastButton && !panel.ignoresMouseEvents { pointerCaptured = true }
        lastButton = down
        let ignore = !(pointerCaptured || (!down && regions.captures(css)))
        if ignore != panel.ignoresMouseEvents { panel.ignoresMouseEvents = ignore }

        if screenPounce != nil { clearHover(); return } // Only visible cat presses while away; no toolbar hover.

        // Sampling is not hit testing. The expanded pacing envelope is never clickable.
        if down {
            if !pointerCaptured && !regions.samples(css) { clearHover() }
            else { flushHover() }
            return
        }
        hoverWanted = regions.samples(css) ? css : nil
        flushHover()
    }

    private func clampedDesktopOrigin(_ proposed: NSPoint) -> NSPoint? {
        guard proposed.x.isFinite, proposed.y.isFinite else { return nil }
        let size = panel.frame.size
        let desired = NSRect(origin: proposed, size: size)
        // Prefer the screen containing the pointer while dragging; otherwise preserve
        // the intended display by choosing the largest frame intersection.
        let pointerScreen = (moving || bodyGrab != nil || hangFrom != nil) ? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) : nil
        let best = NSScreen.screens.max { a, b in
            let x = a.visibleFrame.intersection(desired), y = b.visibleFrame.intersection(desired)
            return x.width * x.height < y.width * y.height
        }
        let intersects = best.map { !$0.visibleFrame.intersection(desired).isEmpty } ?? false
        guard let f = (pointerScreen ?? (intersects ? best : NSScreen.main) ?? NSScreen.screens.first)?.visibleFrame else { return nil }
        // 세로는 창이 아니라 고양이 몸이 화면 안에 있으면 된다. 발은 화면 바닥에, 병은 화면 꼭대기에 닿을 수 있다.
        let low = f.minY - (size.height - catFoot.y), high = f.maxY - size.height + max(0, catFoot.y - DesktopWorld.headroom)
        return NSPoint(x: max(f.minX, min(max(f.minX, f.maxX - size.width), proposed.x)),
                       y: max(low, min(max(low, high), proposed.y)))
    }

    private func position(_ proposed: NSPoint, save: Bool) {
        guard let p = clampedDesktopOrigin(proposed) else { return }
        panel.setFrameOrigin(p)
        if save && !smoke {
            prefs.set(Double(p.x), forKey: Defaults.x)
            prefs.set(Double(p.y), forKey: Defaults.y)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        overlay?.finishDrag(cancelled: true)
    }

    func windowWillClose(_ notification: Notification) {
        overlay?.finishDrag(cancelled: true)
        finishBodyGrab(cancelled: true)
        cancelAutoRecall()
        discardScreenPounce()
        cancelFlickExitVisual()
        cancelFlickReturnVisual()
        stopPointerTimer()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard panel != nil else { return }
        finishBodyGrab(cancelled: true)
        if let token = screenPounce?.token { finishScreenPounce(token: token, interrupted: true, revealImmediately: true) }
        if let token = homeViewportToken { revealScreenPounceHome(token: token) }
        position(panel.frame.origin, save: true)
        leavePerch()
        settleWorld()
        stopPointerTimer()
        startPointerTimer()
        tickPointer()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url?.standardizedFileURL
        let allowedURL = devFile == nil ? url : url?.resolvingSymlinksInPath()
        decisionHandler(webView === web && action.targetFrame?.isMainFrame == true &&
                        allowedURL == home ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === web else { return }
        if devFile != nil && !smoke { log("MANDU_DEV_ERROR local navigation failed: \(error.localizedDescription)") }
        else { fail("could not load local pet: \(error.localizedDescription)") }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === web else { return }
        if smoke { fail("WebKit renderer terminated") }
        if devFile != nil { reloadDevelopment(); return }
        overlay.finishDrag(cancelled: true)
        if let token = screenPounce?.token { finishScreenPounce(token: token, interrupted: true, revealImmediately: true) }
        if let token = homeViewportToken { revealScreenPounceHome(token: token) }
        if let exit = flickExit { finishFlickExit(token: exit.token) }
        cancelFlickReturnVisual()
        hasFlickVisualBridge = false
        ready = false
        hangFrom = nil
        resetPointerBridge()
        stopPointerTimer()
        panel.ignoresMouseEvents = true
        if let home { webView.loadFileURL(home, allowingReadAccessTo: home.deletingLastPathComponent()) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "mandu", message.webView === web, message.frameInfo.isMainFrame,
              let info = message.body as? [String: Any], let type = info["type"] as? String else { return }
        func number(_ key: String) -> CGFloat? {
            guard let d = info[key] as? NSNumber, d.doubleValue.isFinite else { return nil }
            return CGFloat(d.doubleValue)
        }
        switch type {
        case "ready":
            if devFile != nil && !ready { log("MANDU_DEV_PAGE_READY generation=\(generation)") }
            ready = true
            host("setMode", moving ? "'move'" : "'normal'")
            host("setPounceEnabled", "true") // Ordinary pounces are always retained.
            publishScreenPounceOption()
            host("setSoundEnabled", soundEnabled ? "true" : "false")
            if let x = savedCatX { savedCatX = nil; host("setCatX", "\(Double(x))") }
            carryInFlight = false
            publishWorld()
            syncResourceMonitor()
            if let queued = showWhenReady, !hidden && !manualHidden {
                showWhenReady = nil
                presentVisible(call: queued.call, velocity: queued.velocity)
            } else {
                host("setVisible", hidden ? "false" : "true")
            }
            if let target = web {
                target.evaluateJavaScript("typeof window.ManduHost?.animateFlickOut === 'function' && typeof window.ManduHost?.showFlickReturn === 'function'") { [weak self, weak target] value, _ in
                    guard let self, let target, self.web === target else { return }
                    self.hasFlickVisualBridge = value as? Bool == true
                }
            }
            if !smoke, let target = web {
                target.evaluateJavaScript("typeof window.ManduHost?.putAwayTool === 'function'") { [weak self, weak target] value, _ in
                    guard let self, let target, self.web === target else { return }
                    self.hasOutsideDismissBridge = value as? Bool == true
                    self.observeOutsideMouseDownIfNeeded()
                }
            }
            if !hidden && !smoke && !flickPresentationActive { panel.orderFrontRegardless(); startPointerTimer() }
            syncMenu()
            offerGuide()
            maybeSmoke()
        case "geometry":
            let reportedSize: NSSize?
            if let vw = number("viewportWidth") ?? number("vw"), let vh = number("viewportHeight") ?? number("vh"), vw > 0, vh > 0 {
                reportedSize = NSSize(width: vw, height: vh)
            } else { reportedSize = nil }
            guard acceptScreenPounceGeometry(token: number("screenPounceToken"), size: reportedSize) else { return }
            if let reportedSize { viewport = reportedSize }
            if screenPounce == nil, homeViewportToken == nil, let foot = info["foot"] as? [NSNumber], foot.count == 2,
               (-100...500).contains(foot[0].doubleValue), (200...300).contains(foot[1].doubleValue) {
                catFoot = NSPoint(x: foot[0].doubleValue, y: foot[1].doubleValue)
            }
            let geometry = info["rect"] as? [String: Any] ?? info
            func coordinate(_ key: String) -> CGFloat? {
                guard let n = geometry[key] as? NSNumber, n.doubleValue.isFinite else { return nil }
                return CGFloat(n.doubleValue)
            }
            if let x = coordinate("x"), let y = coordinate("y"),
               let w = coordinate("w") ?? coordinate("width"), let h = coordinate("h") ?? coordinate("height"), w > 0, h > 0 {
                let raw = NSRect(x: x, y: y, width: w, height: h)
                let clipped = raw.intersection(NSRect(origin: .zero, size: viewport))
                hit = clipped.isEmpty ? nil : clipped
            } else {
                hit = nil
            }
            hitRows = hit.map { PointerRegions.validate(info["hitRows"], clipping: $0, limit: 24) } ?? []
            hitVisible = (info["geometryVisible"] as? Bool ?? info["visible"] as? Bool ?? true) && hit != nil
            if var active = screenPounce {
                // The enlarged window is clickable only on the impact silhouette.
                // Falling or returning frames relinquish even a preceding capture.
                active.interactive = !active.returning && info["screenPounceInteractive"] as? Bool == true
                if !active.interactive || hitRows.isEmpty || (hit?.width ?? 0) > 0.94 * viewport.width ||
                   (hit?.height ?? 0) > 0.94 * viewport.height {
                    active.interactive = false
                    hitVisible = false
                }
                let firstPaint = !active.painted
                active.painted = true
                screenPounce = active
                if firstPaint {
                    panel.alphaValue = 1
                    // Auto path: 3.434s including the 410ms invisible cut. Leave
                    // breathing room for WebKit scheduling; flick uses its own guard.
                    scheduleScreenPounceTimeout(token: active.token, after: 4.6)
                }
            } else if !hidden, hitVisible, !flickPresentationActive { lastVisibleCat = hit; lastVisibleRows = hitRows }
            let windowRect = NSRect(origin: .zero, size: viewport)
            controls = !hidden && !moving && !outsideDismissPending && !flickPresentationActive && screenPounce == nil
                ? PointerRegions.validate(info["controls"], clipping: windowRect, limit: 10) : []
            // A null/omitted rectangle explicitly relinquishes the area, including during pounce.
            let previousArea = playArea
            playArea = resourceLevel < 2 && !hidden && !moving && hitVisible && !outsideDismissPending && !flickPresentationActive && screenPounce == nil
                ? PointerRegions.validatePlayArea(info["playArea"], viewport: windowRect) : nil
            playAreaReportedAt = playArea == nil ? nil : ProcessInfo.processInfo.systemUptime
            observeOutsideMouseDownIfNeeded()
            if let token = homeViewportToken { revealScreenPounceHome(token: token) }
            refreshPointerAfterGeometry(areaChanged: previousArea != playArea)
            maybeSmoke()
        case "screenPounceRequest":
            if !smoke { beginScreenPounce() }
        case "screenPounceHome":
            if let token = screenPounce?.token, number("token") == CGFloat(token) {
                requestScreenPounceHome(token: token, vx: number("vx"), vy: number("vy"))
            }
        case "screenPounceDone":
            if let token = screenPounce?.token, number("token") == CGFloat(token) {
                finishScreenPounce(token: token, interrupted: false)
            }
        case "flick":
            if let token = screenPounce?.token {
                requestScreenPounceHome(token: token, vx: number("vx"), vy: number("vy"))
            } else if !smoke { beginFlick(vx: number("vx"), vy: number("vy")) }
        case "flickVisualDone":
            if let expected = flickExit?.token, number("token") == CGFloat(expected) {
                finishFlickExit(token: expected)
            }
        case "flickReturnDone":
            if let expected = flickReturnToken, number("token") == CGFloat(expected) {
                finishFlickReturn(token: expected)
            }
        case "resourcePanel":
            resourcePanelOpen = resourceAlertEnabled && ready && !hidden && !moving &&
                !flickPresentationActive && !screenPounceChangingViewport && info["open"] as? Bool == true
            observeOutsideMouseDownIfNeeded()
            if resourcePanelOpen && resources.active { resources.publish() }
        case "toolState":
            let allowedTools = ["brush", "laser", "wand", "snack"]
            let equipped = info["active"] as? Bool == true && allowedTools.contains(info["tool"] as? String ?? "")
            if !equipped { outsideDismissPending = false }
            if resourceLevel < 2 && equipped && !hidden && !moving && !outsideDismissPending && !flickPresentationActive && !screenPounceChangingViewport {
                hoverToolActive = true
                observeOutsideMouseDownIfNeeded()
            } else { relinquishToolRegion() }
            if !smoke { tickPointer() }
        case "bodyGrabBegin":
            if let value = number("token"), value >= 1, value <= 1_000_000_000, value.rounded() == value {
                beginBodyGrab(token: Int(value))
            }
        case "bodyGrabEnd":
            if let g = bodyGrab, number("token") == CGFloat(g.token) {
                finishBodyGrab(cancelled: info["cancelled"] as? Bool != false, notify: false)
                tickPointer()
            }
        case "worldShift":
            if let dx = number("dx"), let dy = number("dy") { shiftWorld(dx: dx, dy: dy) }
        case "worldAir":
            leavePerch()
            airborneUntil = ProcessInfo.processInfo.systemUptime + 5
        case "worldRest":
            airborneUntil = 0
            settleWorld()
        case "worldAsk":
            if let token = number("token"), worldIdle { publishWorld(token: Int(token)) }
        case "worldCursor":
            publishCursor()
        case "worldGrab":
            grabCursor()
        case "worldLetGo":
            letGoCursor()
        case "worldHop":
            if let side = number("side") { hopWorld(side: side < 0 ? -1 : 1) }
        case "bond":
            if let tier = number("tier"), (0...2).contains(Int(tier)) { bondTier = Int(tier) }
            gifts = (info["gifts"] as? [[String: Any]] ?? []).prefix(32).compactMap { row in
                guard let name = row["name"] as? String, !name.isEmpty, name.count <= 20, let count = row["count"] as? NSNumber, let at = row["at"] as? NSNumber else { return nil }
                return (name, max(1, count.intValue), Date(timeIntervalSince1970: at.doubleValue / 1000))
            }
            syncMenu()
        case "guide":
            if info["state"] as? String == "menu" { blinkStatusItem() }
            if info["state"] as? String == "done", !smoke { prefs.set(true, forKey: Defaults.guideDone) }
        default: break
        }
    }

    private func maybeSmoke() {
        guard smoke, ready, hitVisible, !smokeStarted else { return }
        if devSmoke && generation == 1 {
            if !devSmokeSignalSent {
                devSmokeSignalSent = true
                guard Darwin.kill(getpid(), SIGUSR1) == 0 else { fail("SIGUSR1 delivery failed"); return }
            }
            return
        }
        if devSmoke && generation != 2 { fail("unexpected development generation"); return }
        smokeStarted = true
        guard ResourcePolicy.smokeCheck() else { fail("mac-assi telemetry and bottle severity parity failed"); return }
        guard ResourceProcessRanks.smokeCheck() else { fail("mac-assi process grouping/ranking fixtures failed"); return }
        log("PASS Mandu details: same responsible application grouping, memory MB, per-app CPU %, and 3-row order")
        log("PASS Mandu resource parity: 5s CPU+memory polling, CPU 40/65/85 unrounded, exact memory warning split, thermal four tiers, highest tier drives motion and red-only play lock")
        guard PointerRegions.smokeCheck() && PointerPacing.smokeCheck() else { fail("hover sampling/click routing/pacing checks failed"); return }
        log("PASS Mandu pointer pacing: stationary far, fast approach, precise capture, and cooldown hysteresis")
        guard DesktopWorld.smokeCheck() else { fail("desktop world geometry checks failed"); return }
        guard PresenceTracker.smokeCheck() else { fail("presence checks failed"); return }
        log("PASS Mandu presence: long absence, sleep, and late night without reading any input content")
        log("PASS Mandu desktop: full screen versus maximized, open window edges, footing and floor")
        guard MoveView.smokeCheck() else { fail("explicit move gesture lifecycle checks failed"); return }
        guard ScreenPouncePlacement.smokeCheck() else { fail("screen pounce placement bounds failed"); return }
        log("PASS Mandu screen pounce: visible display center and floor, exact left/right home anchors, bounded temporary frame")
        log("PASS Mandu explicit move: click/no move, threshold, screen delta, exactly-once landing and cancellation")
        log("PASS Mandu pointer routing: exact cat/controls, large bounded mat, outside down, inactivity, rejection and viewport clipping")
        let requiredJS = """
            ['setMode','setVisible','setPounceEnabled','setSoundEnabled','call']
              .every(k => typeof window.ManduHost?.[k] === 'function')
            """
        web.evaluateJavaScript(requiredJS) { [weak self] result, error in
            guard let self else { return }
            guard error == nil, result as? Bool == true else { self.fail("host interface missing"); return }
            let menu = self.makeMenu() // Real target/action, without installing a smoke status item.
            let titles = menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
            guard titles.dropFirst(2) == ["-", "다시 부르기", "숨기기", "-", "설정", "사용법 다시 보기", "찐만두 종료"],
                  menu.items.allSatisfy({ $0.isSeparatorItem || $0 === self.bondItem || $0.isEnabled }),
                  let settings = menu.item(withTitle: "설정")?.submenu, settings.items.map(\.title) == ["돌아다니기", "화면덮치기", "간장경보", "효과음"]
            else { self.fail("menu layout incorrect: \(titles)"); return }
            self.log("PASS Mandu menu: recall always ready, settings grouped with notes, guide can be replayed")
            let menuHook = self.panel.onMenu
            var asked: [NSPoint] = []
            self.panel.onMenu = { asked.append($0) }
            for (type, flags) in [(NSEvent.EventType.rightMouseDown, NSEvent.ModifierFlags()), (.leftMouseDown, .control)] {
                guard let click = NSEvent.mouseEvent(with: type, location: NSPoint(x: 40, y: 30), modifierFlags: flags, timestamp: 0,
                                                     windowNumber: self.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { self.fail("right click event missing"); return }
                self.panel.sendEvent(click)
            }
            self.panel.onMenu = menuHook
            guard asked == Array(repeating: NSPoint(x: self.panel.frame.minX + 40, y: self.panel.frame.minY + 30), count: 2), self.panel.leftPress == nil
            else { self.fail("right click did not open the menu: \(asked)"); return }
            self.log("PASS Mandu right click: same menu at the cursor, never a press on the cat")
            let drag = BodyGrab(token: 1, press: NSPoint(x: 312, y: 260), origin: NSPoint(x: 123, y: 152))
            guard drag.target(NSPoint(x: 32, y: 90)) == NSPoint(x: -157, y: -18)
            else { self.fail("body grab screen delta incorrect"); return }
            self.log("PASS Mandu body grab: global coordinate anchor")
            let resourceIndex = settings.index(of: self.resourceItem)
            guard resourceIndex >= 0, self.resourceItem.state == .on else { self.fail("resource menu missing"); return }
            settings.performActionForItem(at: resourceIndex)
            guard !self.resourceAlertEnabled, self.resourceItem.state == .off, !self.resources.active else {
                self.fail("resource opt-out failed"); return
            }
            settings.performActionForItem(at: resourceIndex)
            guard self.resourceAlertEnabled, self.resourceItem.state == .on else { self.fail("resource opt-in failed"); return }
            self.log("PASS Mandu resource toggle: native menu on/off, isolated smoke, no preference writes")
            let index = menu.index(of: self.recallItem)
            guard index >= 0, self.recallItem.isEnabled else { self.fail("recall menu missing or disabled while visible"); return }
            self.beginFlick(vx: nil, vy: nil)
            guard let timer = self.autoRecallTimer, let deadline = self.autoRecallDeadline,
                  timer.isValid, (0...120.001).contains(deadline.timeIntervalSince(timer.fireDate)),
                  (179...180.01).contains(deadline.timeIntervalSinceNow) else { self.fail("auto return outside 1–3 min"); return }
            guard self.hidden && self.flickHidden && self.recallItem.isEnabled && self.pointerTimer == nil &&
                  NSApp.windows.filter({ $0 is PetPanel }).count == 1 && !self.panel.isVisible
            else { self.fail("flick did not clear desktop or left something onscreen"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.18) { [weak self] in
                guard let self else { return }
                guard self.hidden && self.flickHidden && self.recallItem.isEnabled else {
                    self.fail("ordinary flick returned without a recall"); return
                }
                self.web.evaluateJavaScript("window.ManduHost.diagnostics().visible") { [weak self] hiddenResult, hiddenError in
                    guard let self else { return }
                    guard hiddenError == nil, hiddenResult as? Bool == false else {
                        self.fail("renderer did not enter hidden state"); return
                    }
                    menu.performActionForItem(at: index)
                    guard !self.hidden && !self.flickHidden && self.autoRecallTimer == nil else {
                        self.fail("status menu action did not recall"); return
                    }
                    self.web.evaluateJavaScript("window.ManduHost.diagnostics().visible") { [weak self] showResult, showError in
                        guard let self else { return }
                        guard showError == nil, showResult as? Bool == true else {
                            self.fail("renderer did not return to visible state"); return
                        }
                        self.smokeManualHide(menu: menu, recallIndex: index)
                    }
                }
            }
        }
    }

    private func smokeManualHide(menu: NSMenu, recallIndex: Int) {
        beginFlick(vx: nil, vy: nil)
        guard hidden && flickHidden && recallItem.isEnabled, let deadline = autoRecallDeadline else { fail("second flick did not hide"); return }
        let body = NSRect(x: 60, y: 50, width: 40, height: 30)
        lastVisibleCat = body
        lastVisibleRows = [body]
        let occupied = NSPoint(x: panel.frame.minX + body.midX * panel.frame.width / viewport.width,
                               y: panel.frame.maxY - body.midY * panel.frame.height / viewport.height)
        tryAutoRecall(now: deadline.addingTimeInterval(-1), cursor: occupied)
        guard hidden && autoRecallTimer?.fireDate == deadline else { fail("cursor grace failed"); return }
        tryAutoRecall(now: deadline, cursor: occupied)
        guard !hidden && !flickHidden && autoRecallTimer == nil else { fail("hard auto-return ceiling failed"); return }
        beginFlick(vx: nil, vy: nil)
        _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        guard !hidden && !flickHidden && autoRecallTimer == nil else { fail("app reopen failed"); return }
        beginFlick(vx: nil, vy: nil)
        setManualHidden(true)
        _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false) // must not override the checkbox.
        guard hidden && manualHidden && !flickHidden && pointerTimer == nil && autoRecallTimer == nil
        else { fail("reopening the app overrode manual hide"); return }
        web.evaluateJavaScript("window.ManduHost.diagnostics().visible") { [weak self] hiddenResult, hiddenError in
            guard let self else { return }
            guard hiddenError == nil, hiddenResult as? Bool == false else { self.fail("manual hide did not reach renderer"); return }
            menu.performActionForItem(at: recallIndex) // 숨겨 둔 만두도 메뉴에서 부르면 바로 나온다.
            guard !self.hidden && !self.manualHidden && !self.flickHidden && self.hideItem.state == .off
            else { self.fail("recall did not bring back a manually hidden pet"); return }
            self.web.evaluateJavaScript("window.ManduHost.diagnostics().visible") { [weak self] result, error in
                guard let self else { return }
                guard error == nil, result as? Bool == true else { self.fail("uncheck did not restore renderer"); return }
                self.updateFullScreen(true)
                guard self.hidden, self.busyHidden, !self.panel.isVisible else { self.fail("full screen did not hide the pet"); return }
                self.showPet(call: true)
                guard self.hidden else { self.fail("recall broke through a full screen app"); return }
                self.updateFullScreen(false)
                guard !self.hidden, !self.busyHidden else { self.fail("pet did not return after full screen"); return }
                self.updateFullScreen(true); self.setManualHidden(true); self.updateFullScreen(false)
                guard self.hidden, self.manualHidden else { self.fail("full screen end overrode manual hide"); return }
                self.setManualHidden(false)
                guard !self.hidden else { self.fail("manual hide stuck after full screen"); return }
                self.log("PASS Mandu full screen: hides, waits, returns, and never overrides manual hide")
                self.log("PASS Mandu flick: no desktop marker; 60–180s timer, cursor grace, hard cap, menu/reopen cancel, reopen never overrides manual hide, menu recall does")
                self.log("PASS Mandu native bridge: ready, hit geometry, hide and recall in both native and renderer")
                if self.devSmoke { self.log("PASS Mandu native development: real SIGUSR1 and independent local renderer generations 1 and 2") }
                Darwin.exit(0)
            }
        }
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    private func fail(_ message: String) {
        log("Mandu: \(message)")
        if smoke { Darwin.exit(1) }
        let alert = NSAlert()
        alert.messageText = "찐만두를 열 수 없어요"
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        overlay?.finishDrag(cancelled: true)
        finishBodyGrab(cancelled: true)
        cancelAutoRecall()
        discardScreenPounce()
        cancelFlickExitVisual()
        cancelFlickReturnVisual()
        stopPointerTimer()
        worldTimer?.invalidate()
        stopOutsideMouseMonitor()
        resourcePanelOpen = false
        rankReader.stop()
        resources.stop()
        devSignal?.cancel()
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "mandu")
    }
}

@main
enum ManduMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let controller = AppController()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}
