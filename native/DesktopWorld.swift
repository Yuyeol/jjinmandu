import AppKit
import CoreGraphics

/// 바탕화면의 창과 모니터에서 고양이가 설 수 있는 자리를 계산한다.
/// 창의 위치·크기·층만 읽고 제목이나 내용은 읽지 않는다. 좌표는 모두 AppKit 기준(왼쪽 아래 원점).
struct DesktopWindow: Equatable {
    let id: Int
    let layer: Int
    let frame: NSRect
}

struct DesktopScreen: Equatable {
    let frame: NSRect
    let visible: NSRect
    let safeTop: CGFloat
}

struct DesktopWorld {
    struct Perch: Equatable {
        let id: Int
        let minX: CGFloat
        let maxX: CGFloat
        let y: CGFloat
    }
    enum Support: Equatable { case standing(NSRect), covered, gone }

    static let menuBarLayer = 24
    static let headroom: CGFloat = 112 // 병까지 포함한 고양이 키
    let windows: [DesktopWindow]       // 앞에 있는 창부터

    static func read(primaryHeight: CGFloat, excluding pid: Int32) -> DesktopWorld {
        let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return DesktopWorld(windows: raw.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != pid,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer >= 0,
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.1,
                  let box = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: box), r.width > 0, r.height > 0 else { return nil }
            return DesktopWindow(id: id, layer: layer, frame: NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height))
        })
    }

    /// 보통 층의 창이 (노치를 뺀) 맨 위까지 화면을 덮으면 전체 화면이다. 최대화한 창은 메뉴 막대 밑에서 끝난다.
    /// 메뉴 막대가 있는지로 판단하면 안 된다. 노치 화면은 전체 화면에서도 메뉴 막대 창이 남아 있다.
    func isFullScreen(_ s: DesktopScreen, menuBarAutoHides: Bool = false, frontIsFullScreen: Bool = false) -> Bool {
        if menuBarAutoHides && !frontIsFullScreen { return false }
        let menuBar = windows.contains {
            $0.layer == Self.menuBarLayer && abs($0.frame.minX - s.frame.minX) < 2 && abs($0.frame.width - s.frame.width) < 2 && abs($0.frame.maxY - s.frame.maxY) < 2
        }
        let tall = windows.filter {
            $0.frame.minY <= s.frame.minY + 1 && $0.frame.maxY >= s.frame.maxY - s.safeTop - 1 && $0.frame.maxX > s.frame.minX && $0.frame.minX < s.frame.maxX
        }
        if !menuBar && tall.contains(where: { $0.layer > 0 && $0.frame.minX <= s.frame.minX + 1 && $0.frame.maxX >= s.frame.maxX - 1 }) { return true }
        // 화면 나눠 쓰기까지: 왼쪽부터 이어 붙여 오른쪽 끝에 닿는지 (가운데 틈은 20포인트까지)
        var reach = s.frame.minX + 1
        for w in tall.filter({ $0.layer == 0 }).sorted(by: { $0.frame.minX < $1.frame.minX }) where w.frame.minX <= reach + (reach > s.frame.minX + 1 ? 20 : 0) { reach = max(reach, w.frame.maxX) }
        return reach >= s.frame.maxX - 1
    }

    /// 창 윗변 가운데 다른 창에 가리지 않고, 위로 고양이가 앉을 만큼 비어 있는 구간.
    func perches(on s: DesktopScreen, minWidth: CGFloat = 90) -> [Perch] {
        var found: [Perch] = []
        for (i, w) in windows.enumerated() where w.layer == 0 && w.frame.width >= 180 && w.frame.height >= 60 {
            let y = w.frame.maxY
            guard s.visible.maxY - y >= Self.headroom, y - s.visible.minY >= 40 else { continue }
            for (l, r) in openSpans(of: w, before: i, on: s) where r - l >= minWidth { found.append(Perch(id: w.id, minX: l, maxX: r, y: y)) }
        }
        return found
    }

    private func openSpans(of w: DesktopWindow, before index: Int, on s: DesktopScreen) -> [(CGFloat, CGFloat)] {
        var open = [(max(w.frame.minX + 8, s.visible.minX + 34), min(w.frame.maxX - 8, s.visible.maxX - 34))]
        for front in windows[..<index] where front.layer < Self.menuBarLayer && front.frame.minY <= w.frame.maxY - 3 && front.frame.maxY >= w.frame.maxY - 3 {
            open = open.flatMap { l, r -> [(CGFloat, CGFloat)] in
                if front.frame.maxX <= l || front.frame.minX >= r { return [(l, r)] }
                return [(l, min(r, front.frame.minX)), (max(l, front.frame.maxX), r)]
            }.filter { $0.1 > $0.0 }
        }
        return open
    }

    /// 발밑에서 가장 가까운 설 자리. 창 윗변이 없으면 바닥(Dock 위 또는 화면 아래 끝).
    /// reach: 뛰는 사이 창이 조금 움직였어도 이만큼까지는 발을 올려 딛는다.
    func surface(below foot: NSPoint, on s: DesktopScreen, reach: CGFloat = 6) -> (y: CGFloat, id: Int?) {
        let best = perches(on: s, minWidth: 24).filter { foot.x >= $0.minX - 6 && foot.x <= $0.maxX + 6 && $0.y <= foot.y + reach }.max { $0.y < $1.y }
        guard let best, best.y > s.visible.minY else { return (s.visible.minY, nil) }
        return (best.y, best.id)
    }

    /// 앉아 있는 창이 아직 발을 받쳐 주는지.
    func support(id: Int, x: CGFloat) -> Support {
        guard let i = windows.firstIndex(where: { $0.id == id }) else { return .gone }
        let w = windows[i].frame
        guard x >= w.minX - 10, x <= w.maxX + 10 else { return .gone }
        let covered = windows[..<i].contains { $0.layer < Self.menuBarLayer && $0.frame.insetBy(dx: -1, dy: 0).contains(NSPoint(x: x, y: w.maxY - 3)) }
        return covered ? .covered : .standing(w)
    }

    static func smokeCheck() -> Bool {
        let s = DesktopScreen(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), visible: NSRect(x: 0, y: 50, width: 1000, height: 716), safeTop: 32)
        func w(_ id: Int, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ layer: Int = 0) -> DesktopWindow {
            DesktopWindow(id: id, layer: layer, frame: NSRect(x: x, y: y, width: width, height: height))
        }
        let bar = w(1, 0, 767, 1000, 33, menuBarLayer)
        let full = DesktopWorld(windows: [w(2, 0, 0, 1000, 800)]), notch = DesktopWorld(windows: [w(2, 0, 0, 1000, 768)])
        let maximized = DesktopWorld(windows: [bar, w(2, 0, 0, 1000, 766)])
        guard full.isFullScreen(s), notch.isFullScreen(s), !maximized.isFullScreen(s), !full.isFullScreen(s, menuBarAutoHides: true),
              !DesktopWorld(windows: [w(2, 0, 50, 1000, 700)]).isFullScreen(s), maximized.perches(on: s).isEmpty else { return false }
        // 실제로 잰 값(2026-12-23): 노치 화면은 전체 화면이 돼도 메뉴 막대 창이 목록에 남고, 창 높이는 최대화한 창보다 1포인트 높을 뿐이다.
        let laptop = DesktopScreen(frame: NSRect(x: 0, y: 0, width: 1470, height: 956), visible: NSRect(x: 0, y: 0, width: 1470, height: 922), safeTop: 32)
        let laptopBar = w(1, 0, 923, 1470, 33, menuBarLayer)
        func on(_ screen: DesktopScreen, _ list: DesktopWindow...) -> Bool { DesktopWorld(windows: list).isFullScreen(screen) }
        guard on(laptop, laptopBar, w(2, 0, 0, 1470, 923)), !on(laptop, laptopBar, w(2, 0, 0, 1470, 922)) else { return false }
        // 화면 나눠 쓰기는 두 창이 함께 덮는다. 한쪽만 있으면 전체 화면이 아니다.
        guard on(laptop, laptopBar, w(2, 0, 0, 731, 923), w(3, 739, 0, 731, 923)), !on(laptop, laptopBar, w(2, 0, 0, 731, 923)) else { return false }
        // 발표 화면은 아주 높은 층에 뜨고 메뉴 막대가 사라진다. 메뉴 막대가 있는데 높은 층이 덮은 것은 화면 효과 같은 투명한 덮개다.
        guard on(s, w(2, 0, 0, 1000, 800, 1000)), !on(s, bar, w(2, 0, 0, 1000, 800, 1000)) else { return false }
        // 메뉴 막대를 늘 숨겨 두는 맥에서는 최대화한 창과 구별이 안 되므로, 앞에 있는 앱이 전체 화면이라고 할 때만 믿는다.
        guard full.isFullScreen(s, menuBarAutoHides: true, frontIsFullScreen: true) else { return false }
        // 앞 창이 뒤 창 윗변의 가운데를 가리면 양쪽만 남는다.
        let stacked = DesktopWorld(windows: [bar, w(3, 400, 100, 200, 500), w(4, 100, 100, 800, 300)])
        let edges = stacked.perches(on: s).filter { $0.id == 4 }
        guard edges.map(\.minX) == [108, 600], edges.map(\.maxX) == [400, 892], edges.allSatisfy({ $0.y == 400 }) else { return false }
        guard stacked.surface(below: NSPoint(x: 200, y: 700), on: s) == (400, 4), stacked.surface(below: NSPoint(x: 200, y: 390), on: s) == (50, nil),
              stacked.surface(below: NSPoint(x: 500, y: 700), on: s) == (600, 3), stacked.surface(below: NSPoint(x: 950, y: 700), on: s) == (50, nil) else { return false }
        return stacked.support(id: 4, x: 200) == .standing(NSRect(x: 100, y: 100, width: 800, height: 300)) &&
            stacked.support(id: 4, x: 500) == .covered && stacked.support(id: 9, x: 200) == .gone && stacked.support(id: 3, x: 200) == .gone
    }
}

/// 자리를 비웠다 돌아온 때와 밤늦게까지 쓰는 때를 알아챈다. 마지막 입력 뒤로 지난 시간만 쓴다.
struct PresenceTracker {
    enum Event: Equatable { case back(TimeInterval), late }
    static let away: TimeInterval = 10 * 60, lateAfter: TimeInterval = 20 * 60, lateAgain: TimeInterval = 45 * 60
    private var lastInput: Date?
    private var activeSince: Date?
    private var lastLate: Date?

    mutating func feed(now: Date, idle: TimeInterval, hour: Int) -> Event? {
        let input = now.addingTimeInterval(-max(0, idle)), previous = lastInput
        lastInput = max(input, previous ?? input)
        if let previous, input.timeIntervalSince(previous) >= Self.away, idle < 30 {
            activeSince = input
            return .back(input.timeIntervalSince(previous))
        }
        guard idle < 300 else { activeSince = nil; return nil }
        let since = activeSince ?? now
        activeSince = since
        guard (0..<5).contains(hour), now.timeIntervalSince(since) >= Self.lateAfter,
              lastLate.map({ now.timeIntervalSince($0) >= Self.lateAgain }) ?? true else { return nil }
        lastLate = now
        return .late
    }

    static func smokeCheck() -> Bool {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
        var day = PresenceTracker()
        for s in stride(from: 0.0, through: 600, by: 5) { guard day.feed(now: at(s), idle: 1, hour: 14) == nil else { return false } }
        for s in stride(from: 605.0, through: 1100, by: 5) { guard day.feed(now: at(s), idle: s - 599, hour: 14) == nil else { return false } } // 8분 비움
        guard day.feed(now: at(1105), idle: 1, hour: 14) == nil else { return false }
        for s in stride(from: 1110.0, through: 2000, by: 5) { guard day.feed(now: at(s), idle: s - 1104, hour: 14) == nil else { return false } } // 15분 비움
        guard day.feed(now: at(2005), idle: 1, hour: 14) == .back(900), day.feed(now: at(2010), idle: 1, hour: 14) == nil else { return false }
        guard case .back(let slept)? = day.feed(now: at(30_000), idle: 2, hour: 22), slept > 27_000 else { return false } // 잠자기에서 깨어남
        var night = PresenceTracker(), late: [TimeInterval] = []
        for s in stride(from: 0.0, through: 5400, by: 5) where night.feed(now: at(s), idle: 1, hour: 1) == .late { late.append(s) }
        guard late == [1200, 3900] else { return false }
        var calm = PresenceTracker()
        for s in stride(from: 0.0, through: 5400, by: 5) { guard calm.feed(now: at(s), idle: 1, hour: 15) == nil else { return false } }
        return true
    }
}
