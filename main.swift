import Cocoa
import IOKit
import IOKit.hid
import CoreGraphics
import ApplicationServices
import Darwin

// MARK: - ELAN 04F3:2398 Constants
let kElanVendorID: Int = 0x04F3   // 1267
let kElanProductID: Int = 0x2398  // 9112
let kLogicalMaxX: Double = 3408.0
let kLogicalMaxY: Double = 1872.0

struct TouchContact {
    let id: Int
    let tipSwitch: Bool
    let width: Int
    let height: Int
    let rawX: Int
    let rawY: Int
    let screenPoint: CGPoint
}

enum OneFingerMode: String {
    case scroll = "scroll"
    case drag = "drag"
}

enum ScrollAxisLock {
    case none
    case vertical
    case horizontal
}

// MARK: - Logger
final class TouchLogger {
    static let shared = TouchLogger()
    let logPath = "/tmp/t480stouch.log"
    var verbosePackets = false
    private var packetSampleCount = 0

    func log(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logPath) {
                if let fh = FileHandle(forWritingAtPath: logPath) {
                    fh.seekToEndOfFile()
                    fh.write(data)
                    fh.closeFile()
                }
            } else {
                try? data.write(to: URL(fileURLWithPath: logPath))
            }
        }
    }

    func logRawPacketIfNeeded(_ bytes: [UInt8], contacts: [TouchContact], contactCount: Int) {
        if verbosePackets || packetSampleCount < 15 {
            packetSampleCount += 1
            let headHex = bytes.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
            let tailHex = bytes.suffix(6).map { String(format: "%02x", $0) }.joined(separator: " ")
            let summary = contacts.map { "id=\($0.id) raw=(\($0.rawX),\($0.rawY)) scr=(\(Int($0.screenPoint.x)),\(Int($0.screenPoint.y)))" }.joined(separator: " | ")
            log("PKT len=\(bytes.count) cnt=\(contactCount) head=[\(headHex)] tail=[\(tailHex)] => \(summary)")
        }
    }
}

// MARK: - Display Mapping
func builtInDisplayBounds() -> CGRect {
    var displayCount: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &displayCount)
    if displayCount > 0 {
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        if CGGetOnlineDisplayList(displayCount, &displays, &displayCount) == .success {
            for id in displays {
                if CGDisplayIsBuiltin(id) != 0 {
                    return CGDisplayBounds(id)
                }
            }
        }
    }
    return CGDisplayBounds(CGMainDisplayID())
}

// MARK: - Smart Accessibility Hit-Tester (Titlebar / Slider / Scrollbar -> Drag)
final class SmartHitTester {
    private let systemWide: AXUIElement
    private let draggableRoles: Set<String> = [
        "AXSlider",
        "AXValueIndicator",
        "AXScrollBar",
        "AXThumb",
        "AXSplitter",
        "AXGrowArea",
        "AXToolbar",
        "AXTabGroup",
        "AXMenuBar",
        "AXMenuBarItem",
        "AXColorWell"
    ]

    init() {
        systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.025)
    }

    func shouldPreferDrag(at point: CGPoint) -> Bool {
        // Always allow dragging across top macOS menu bar
        let bounds = builtInDisplayBounds()
        if point.y - bounds.origin.y <= 26.0 {
            return true
        }

        guard AXIsProcessTrusted() else { return false }

        var elementRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &elementRef)
        guard err == .success, let element = elementRef else { return false }

        // Check element role and its immediate parent role
        if let role = copyStringAttr(element, kAXRoleAttribute), draggableRoles.contains(role) {
            return true
        }

        var parentRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef) == .success,
           let parent = parentRef, CFGetTypeID(parent) == AXUIElementGetTypeID() {
            let parentEl = parent as! AXUIElement
            if let parentRole = copyStringAttr(parentEl, kAXRoleAttribute), draggableRoles.contains(parentRole) {
                return true
            }
        }

        // Check if touching window titlebar area (top 34pt of the owning AXWindow)
        if let windowEl = copyWindowElement(from: element), let winFrame = copyFrame(of: windowEl) {
            let distFromTop = point.y - winFrame.origin.y
            if distFromTop >= -4.0 && distFromTop <= 34.0 {
                return true
            }
        }

        return false
    }

    private func copyStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
        return val as? String
    }

    private func copyWindowElement(from el: AXUIElement) -> AXUIElement? {
        if copyStringAttr(el, kAXRoleAttribute) == "AXWindow" {
            return el
        }
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &winRef) == .success,
           let win = winRef, CFGetTypeID(win) == AXUIElementGetTypeID() {
            return (win as! AXUIElement)
        }
        return nil
    }

    private func copyFrame(of el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: pos, size: size)
    }
}

// MARK: - Global Cursor Visibility Controller (Hide on Touch, Show on Trackpad/Mouse)
final class CursorVisibilityController {
    private typealias CGSMainConnectionIDFunc = @convention(c) () -> Int32
    private typealias CGSSetConnectionPropertyFunc = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> CGError

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private(set) var isHidden: Bool = false
    private(set) var backgroundCursorEnabled: Bool = false
    var hideOnTouchEnabled: Bool = true {
        didSet {
            if !hideOnTouchEnabled {
                show()
            }
        }
    }

    init() {
        enableSetsCursorInBackground()
        ensureEventTapStarted()
    }

    deinit {
        show()
        stopEventTap()
    }

    private func enableSetsCursorInBackground() {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY) else {
            TouchLogger.shared.log("CursorController: failed to dlopen CoreGraphics")
            return
        }
        defer { dlclose(handle) }

        guard let mainSym = dlsym(handle, "CGSMainConnectionID"),
              let setPropSym = dlsym(handle, "CGSSetConnectionProperty") else {
            TouchLogger.shared.log("CursorController: CGS symbols unavailable")
            return
        }

        let mainConn = unsafeBitCast(mainSym, to: CGSMainConnectionIDFunc.self)
        let setProp = unsafeBitCast(setPropSym, to: CGSSetConnectionPropertyFunc.self)
        let cid = mainConn()
        let status = setProp(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        backgroundCursorEnabled = (status == .success)
        TouchLogger.shared.log("CursorController: SetsCursorInBackground status=\(status.rawValue) enabled=\(backgroundCursorEnabled)")
    }

    @discardableResult
    func ensureEventTapStarted() -> Bool {
        if let tap = eventTap {
            if !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return true
        }

        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
                let this = Unmanaged<CursorVisibilityController>.fromOpaque(userInfo).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let t = this.eventTap {
                        CGEvent.tapEnable(tap: t, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                let tag = event.getIntegerValueField(.eventSourceUserData)
                if tag != EventSynthesizer.syntheticEventTag {
                    this.show()
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        eventTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        TouchLogger.shared.log("CursorController: Mouse unhide event tap active")
        return true
    }

    func stopEventTap() {
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
    }

    func hideIfEnabled() {
        guard hideOnTouchEnabled else { return }
        guard backgroundCursorEnabled else { return }
        // Safety guard: never hide cursor unless the physical-mouse unhide tap is active
        guard ensureEventTapStarted() else { return }
        guard !isHidden else { return }

        if CGDisplayHideCursor(CGMainDisplayID()) == .success {
            isHidden = true
        }
    }

    func show() {
        guard isHidden else { return }
        isHidden = false
        _ = CGDisplayShowCursor(CGMainDisplayID())
    }
}

// MARK: - CGEvent Helpers (with Official Continuous Scroll & Momentum Phases)
final class EventSynthesizer {
    static let syntheticEventTag: Int64 = 0x54343830 // 'T480'
    private let source = CGEventSource(stateID: .hidSystemState)

    private func tagAndPost(_ ev: CGEvent) {
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        ev.post(tap: .cghidEventTap)
    }

    func moveMouse(to point: CGPoint) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return }
        tagAndPost(ev)
    }

    func leftMouseDown(at point: CGPoint, clickCount: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
        tagAndPost(ev)
    }

    func leftMouseDragged(to point: CGPoint) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left) else { return }
        tagAndPost(ev)
    }

    func leftMouseUp(at point: CGPoint, clickCount: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
        tagAndPost(ev)
    }

    func rightClick(at point: CGPoint) {
        moveMouse(to: point)
        if let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right) {
            tagAndPost(down)
        }
        if let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right) {
            tagAndPost(up)
        }
    }

    func postScroll(
        dx: Int32,
        dy: Int32,
        scrollPhase: CGScrollPhase? = nil,
        momentumPhase: CGMomentumScrollPhase = .none
    ) {
        // Phase-end events may carry zero deltas; skip zero-delta events only when no phase transition is signaled
        if dx == 0 && dy == 0 && scrollPhase == nil && momentumPhase == .none {
            return
        }
        guard let ev = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else { return }

        ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx))

        if let phase = scrollPhase {
            ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        } else {
            ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
        }
        ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase.rawValue))
        tagAndPost(ev)
    }
}

// MARK: - 60Hz Momentum / Inertia Scroll Controller
final class MomentumScrollController {
    private struct Sample {
        let time: TimeInterval
        let dx: Double
        let dy: Double
    }

    private let synth: EventSynthesizer
    private var samples: [Sample] = []
    private var timer: Timer?
    private var vx: Double = 0
    private var vy: Double = 0
    private var remX: Double = 0
    private var remY: Double = 0
    private var sentBegin: Bool = false

    private(set) var isGliding: Bool = false

    init(synth: EventSynthesizer) {
        self.synth = synth
    }

    func resetSamples() {
        samples.removeAll(keepingCapacity: true)
    }

    func recordDelta(dx: Double, dy: Double, time: TimeInterval) {
        samples.append(Sample(time: time, dx: dx, dy: dy))
        let cutoff = time - 0.085
        while let first = samples.first, first.time < cutoff {
            samples.removeFirst()
        }
    }

    @discardableResult
    func stop() -> Bool {
        let wasGliding = isGliding
        timer?.invalidate()
        timer = nil
        if isGliding {
            isGliding = false
            synth.postScroll(dx: 0, dy: 0, scrollPhase: nil, momentumPhase: .end)
        }
        vx = 0
        vy = 0
        remX = 0
        remY = 0
        sentBegin = false
        return wasGliding
    }

    func launchIfFastEnough(now: TimeInterval) {
        let cutoff = now - 0.085
        let recent = samples.filter { $0.time >= cutoff }
        samples.removeAll(keepingCapacity: true)

        guard let first = recent.first, let last = recent.last else { return }
        // If finger paused > 65ms before lift, don't launch momentum
        if (now - last.time) > 0.065 { return }

        let dt = max(now - first.time, 0.016)
        var sumX = 0.0
        var sumY = 0.0
        for s in recent {
            sumX += s.dx
            sumY += s.dy
        }

        let rawVx = sumX / dt
        let rawVy = sumY / dt
        let speed = hypot(rawVx, rawVy)
        guard speed > 130.0 else { return }

        // Clamp peak velocity so ultra-fast flicks stay smooth & controllable
        let maxSpeed = 4800.0
        let scale = speed > maxSpeed ? (maxSpeed / speed) : 1.0
        vx = rawVx * scale
        vy = rawVy * scale
        remX = 0
        remY = 0
        sentBegin = false
        isGliding = true

        timer?.invalidate()
        let frameInterval: TimeInterval = 1.0 / 60.0
        timer = Timer.scheduledTimer(withTimeInterval: frameInterval, repeats: true) { [weak self] _ in
            self?.step(dt: frameInterval)
        }
        if let t = timer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    private func step(dt: TimeInterval) {
        guard isGliding else { return }

        let friction = 0.925
        vx *= friction
        vy *= friction

        if hypot(vx, vy) < 18.0 {
            _ = stop()
            return
        }

        let stepX = vx * dt + remX
        let stepY = vy * dt + remY
        let ix = Int32(stepX.rounded(.towardZero))
        let iy = Int32(stepY.rounded(.towardZero))
        remX = stepX - Double(ix)
        remY = stepY - Double(iy)

        let phase: CGMomentumScrollPhase = sentBegin ? .continuous : .begin
        sentBegin = true
        synth.postScroll(dx: ix, dy: iy, scrollPhase: nil, momentumPhase: phase)
    }
}

// MARK: - Gesture Engine (Windows-Grade 1-Finger Scroll + Smart Drag)
final class GestureEngine {
    enum State {
        case idle
        case oneFingerPending(startPt: CGPoint, currentPt: CGPoint, startTime: TimeInterval, suppressedTap: Bool, tapAndDragArmed: Bool)
        case oneFingerDragging(lastPt: CGPoint)
        case oneFingerScrolling(lastPt: CGPoint, axisLock: ScrollAxisLock)
        case twoFinger(startCenter: CGPoint, lastCenter: CGPoint, startTime: TimeInterval, moved: Bool, scrollStarted: Bool)
        case consumed
    }

    private let synth = EventSynthesizer()
    private let hitTester = SmartHitTester()
    private lazy var momentum = MomentumScrollController(synth: synth)
    let cursorController = CursorVisibilityController()

    private var state: State = .idle
    private var longPressTimer: Timer?
    private var watchdogTimer: Timer?

    private var lastTapTime: TimeInterval = 0
    private var lastTapPoint: CGPoint = .zero
    private var tapStreak: Int64 = 0

    // Sub-pixel scroll remainders
    private var scrollRemX: Double = 0
    private var scrollRemY: Double = 0

    var enabled: Bool = true
    var oneFingerMode: OneFingerMode = .scroll
    var naturalScrolling: Bool = true
    var momentumEnabled: Bool = true
    var smartDragEnabled: Bool = true
    var oneFingerScrollSensitivity: Double = 1.15
    var twoFingerScrollSensitivity: Double = 1.5

    private func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        hypot(Double(a.x - b.x), Double(a.y - b.y))
    }

    private func midpoint(_ points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        var sx: CGFloat = 0
        var sy: CGFloat = 0
        for p in points { sx += p.x; sy += p.y }
        let c = CGFloat(points.count)
        return CGPoint(x: sx / c, y: sy / c)
    }

    private func cancelLongPress() {
        longPressTimer?.invalidate()
        longPressTimer = nil
    }

    private func resetWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            self?.forceReleaseIfNeeded()
        }
    }

    func forceReleaseIfNeeded() {
        cancelLongPress()
        _ = momentum.stop()
        switch state {
        case .oneFingerDragging(let lastPt):
            synth.leftMouseUp(at: lastPt)
        case .oneFingerScrolling:
            synth.postScroll(dx: 0, dy: 0, scrollPhase: .ended)
        case .twoFinger(_, _, _, _, let scrollStarted) where scrollStarted:
            synth.postScroll(dx: 0, dy: 0, scrollPhase: .ended)
        default:
            break
        }
        scrollRemX = 0
        scrollRemY = 0
        state = .idle
    }

    private func emitContinuousScroll(
        rawDx: Double,
        rawDy: Double,
        sensitivity: Double,
        phase: CGScrollPhase,
        axisLock: ScrollAxisLock,
        now: TimeInterval,
        recordMomentum: Bool
    ) {
        let sign: Double = naturalScrolling ? 1.0 : -1.0
        var dx = rawDx * sensitivity * sign
        var dy = rawDy * sensitivity * sign

        switch axisLock {
        case .vertical:
            dx = 0
        case .horizontal:
            dy = 0
        case .none:
            break
        }

        if recordMomentum {
            momentum.recordDelta(dx: dx, dy: dy, time: now)
        }

        let totalX = dx + scrollRemX
        let totalY = dy + scrollRemY
        let ix = Int32(totalX.rounded(.towardZero))
        let iy = Int32(totalY.rounded(.towardZero))
        scrollRemX = totalX - Double(ix)
        scrollRemY = totalY - Double(iy)

        synth.postScroll(dx: ix, dy: iy, scrollPhase: phase)
    }

    private func decideAxisLock(dx: Double, dy: Double) -> ScrollAxisLock {
        let adx = abs(dx)
        let ady = abs(dy)
        if ady > adx * 2.1 {
            return .vertical
        } else if adx > ady * 2.1 {
            return .horizontal
        }
        return .none
    }

    func handleContacts(_ contacts: [TouchContact]) {
        guard enabled else {
            forceReleaseIfNeeded()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let active = contacts.filter { $0.tipSwitch }
        let count = active.count

        if count > 0 {
            cursorController.hideIfEnabled()
            resetWatchdog()
        } else {
            watchdogTimer?.invalidate()
            watchdogTimer = nil
        }

        switch state {
        case .idle:
            if count == 1 {
                let pt = active[0].screenPoint
                let stoppedGlide = momentum.stop()
                let tapAndDragArmed = !stoppedGlide
                    && (now - lastTapTime) < 0.28
                    && distance(pt, lastTapPoint) < 35.0
                state = .oneFingerPending(
                    startPt: pt,
                    currentPt: pt,
                    startTime: now,
                    suppressedTap: stoppedGlide,
                    tapAndDragArmed: tapAndDragArmed
                )
                if !stoppedGlide {
                    synth.moveMouse(to: pt)
                    scheduleLongPress(at: pt)
                }
            } else if count == 2 {
                _ = momentum.stop()
                let c = midpoint(active.map { $0.screenPoint })
                scrollRemX = 0
                scrollRemY = 0
                momentum.resetSamples()
                state = .twoFinger(startCenter: c, lastCenter: c, startTime: now, moved: false, scrollStarted: false)
            } else if count >= 3 {
                _ = momentum.stop()
                state = .consumed
            }

        case .oneFingerPending(let startPt, let prevPt, let startTime, let suppressedTap, let tapAndDragArmed):
            if count == 0 {
                cancelLongPress()
                if !suppressedTap {
                    let isMultiTap = (now - lastTapTime) < 0.35 && distance(startPt, lastTapPoint) < 30.0
                    tapStreak = isMultiTap ? min(tapStreak + 1, 3) : 1
                    lastTapTime = now
                    lastTapPoint = startPt
                    synth.moveMouse(to: startPt)
                    synth.leftMouseDown(at: startPt, clickCount: tapStreak)
                    synth.leftMouseUp(at: startPt, clickCount: tapStreak)
                }
                state = .idle
            } else if count == 1 {
                let curPt = active[0].screenPoint
                let movedDist = distance(startPt, curPt)
                if movedDist > 8.5 {
                    cancelLongPress()
                    let preferDrag: Bool
                    switch oneFingerMode {
                    case .drag:
                        preferDrag = true
                    case .scroll:
                        if tapAndDragArmed {
                            preferDrag = true
                        } else if smartDragEnabled && hitTester.shouldPreferDrag(at: startPt) {
                            preferDrag = true
                        } else {
                            preferDrag = false
                        }
                    }

                    if preferDrag {
                        synth.moveMouse(to: startPt)
                        synth.leftMouseDown(at: startPt, clickCount: 1)
                        synth.leftMouseDragged(to: curPt)
                        state = .oneFingerDragging(lastPt: curPt)
                    } else {
                        synth.moveMouse(to: startPt)
                        scrollRemX = 0
                        scrollRemY = 0
                        momentum.resetSamples()
                        let initDx = Double(curPt.x - startPt.x)
                        let initDy = Double(curPt.y - startPt.y)
                        let lock = decideAxisLock(dx: initDx, dy: initDy)
                        emitContinuousScroll(
                            rawDx: Double(curPt.x - prevPt.x),
                            rawDy: Double(curPt.y - prevPt.y),
                            sensitivity: oneFingerScrollSensitivity,
                            phase: .began,
                            axisLock: lock,
                            now: now,
                            recordMomentum: momentumEnabled
                        )
                        state = .oneFingerScrolling(lastPt: curPt, axisLock: lock)
                    }
                } else {
                    state = .oneFingerPending(
                        startPt: startPt,
                        currentPt: curPt,
                        startTime: startTime,
                        suppressedTap: suppressedTap,
                        tapAndDragArmed: tapAndDragArmed
                    )
                }
            } else if count == 2 {
                cancelLongPress()
                let c = midpoint(active.map { $0.screenPoint })
                scrollRemX = 0
                scrollRemY = 0
                momentum.resetSamples()
                state = .twoFinger(startCenter: c, lastCenter: c, startTime: now, moved: false, scrollStarted: false)
            } else {
                cancelLongPress()
                state = .consumed
            }

        case .oneFingerDragging(let lastPt):
            if count == 0 {
                synth.leftMouseUp(at: lastPt, clickCount: 1)
                state = .idle
            } else if count == 1 {
                let curPt = active[0].screenPoint
                if distance(lastPt, curPt) >= 0.5 {
                    synth.leftMouseDragged(to: curPt)
                }
                state = .oneFingerDragging(lastPt: curPt)
            } else {
                synth.leftMouseUp(at: lastPt, clickCount: 1)
                if count == 2 {
                    let c = midpoint(active.map { $0.screenPoint })
                    scrollRemX = 0
                    scrollRemY = 0
                    momentum.resetSamples()
                    state = .twoFinger(startCenter: c, lastCenter: c, startTime: now, moved: true, scrollStarted: false)
                } else {
                    state = .consumed
                }
            }

        case .oneFingerScrolling(let lastPt, let axisLock):
            if count == 0 {
                synth.postScroll(dx: 0, dy: 0, scrollPhase: .ended)
                if momentumEnabled {
                    momentum.launchIfFastEnough(now: now)
                }
                scrollRemX = 0
                scrollRemY = 0
                state = .idle
            } else if count == 1 {
                let curPt = active[0].screenPoint
                let rawDx = Double(curPt.x - lastPt.x)
                let rawDy = Double(curPt.y - lastPt.y)

                // Unlock axis if user strongly pulls in the perpendicular direction
                var nextLock = axisLock
                if axisLock == .vertical && abs(rawDx) > 16.0 && abs(rawDx) > abs(rawDy) * 1.8 {
                    nextLock = .none
                } else if axisLock == .horizontal && abs(rawDy) > 16.0 && abs(rawDy) > abs(rawDx) * 1.8 {
                    nextLock = .none
                }

                emitContinuousScroll(
                    rawDx: rawDx,
                    rawDy: rawDy,
                    sensitivity: oneFingerScrollSensitivity,
                    phase: .changed,
                    axisLock: nextLock,
                    now: now,
                    recordMomentum: momentumEnabled
                )
                state = .oneFingerScrolling(lastPt: curPt, axisLock: nextLock)
            } else {
                synth.postScroll(dx: 0, dy: 0, scrollPhase: .ended)
                scrollRemX = 0
                scrollRemY = 0
                state = .consumed
            }

        case .twoFinger(let startCenter, let lastCenter, let startTime, let moved, let scrollStarted):
            if count == 0 {
                if scrollStarted {
                    synth.postScroll(dx: 0, dy: 0, scrollPhase: .ended)
                    if momentumEnabled {
                        momentum.launchIfFastEnough(now: now)
                    }
                } else if !moved && (now - startTime) < 0.35 {
                    synth.rightClick(at: startCenter)
                }
                scrollRemX = 0
                scrollRemY = 0
                state = .idle
            } else if count == 1 {
                if scrollStarted {
                    synth.postScroll(dx: 0, dy: 0, scrollPhase: .ended)
                    if momentumEnabled {
                        momentum.launchIfFastEnough(now: now)
                    }
                } else if !moved && (now - startTime) < 0.35 {
                    synth.rightClick(at: startCenter)
                }
                scrollRemX = 0
                scrollRemY = 0
                state = .consumed
            } else if count == 2 {
                let c = midpoint(active.map { $0.screenPoint })
                let centerDelta = distance(lastCenter, c)

                var newMoved = moved
                var newScrollStarted = scrollStarted
                if centerDelta > 1.2 {
                    if !newScrollStarted {
                        synth.moveMouse(to: startCenter)
                    }
                    let phase: CGScrollPhase = newScrollStarted ? .changed : .began
                    emitContinuousScroll(
                        rawDx: Double(c.x - lastCenter.x),
                        rawDy: Double(c.y - lastCenter.y),
                        sensitivity: twoFingerScrollSensitivity,
                        phase: phase,
                        axisLock: .none,
                        now: now,
                        recordMomentum: momentumEnabled
                    )
                    newScrollStarted = true
                    if distance(startCenter, c) > 12.0 {
                        newMoved = true
                    }
                }
                state = .twoFinger(startCenter: startCenter, lastCenter: c, startTime: startTime, moved: newMoved, scrollStarted: newScrollStarted)
            } else {
                if scrollStarted {
                    synth.postScroll(dx: 0, dy: 0, scrollPhase: .ended)
                }
                state = .consumed
            }

        case .consumed:
            if count == 0 {
                state = .idle
            }
        }
    }

    private func scheduleLongPress(at point: CGPoint) {
        cancelLongPress()
        longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if case .oneFingerPending(let startPt, let curPt, _, let suppressedTap, _) = self.state {
                if !suppressedTap && self.distance(startPt, curPt) < 12.0 {
                    self.synth.rightClick(at: startPt)
                    self.state = .consumed
                }
            }
        }
    }
}

// MARK: - HID Touchscreen Manager
final class TouchHIDManager {
    private var manager: IOHIDManager?
    private var reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    private var attachedDevice: IOHIDDevice?
    let gestureEngine = GestureEngine()

    var onStatusChange: ((String) -> Void)?
    private(set) var statusText: String = "Initializing..." {
        didSet { onStatusChange?(statusText) }
    }
    private(set) var isSeized: Bool = false

    deinit {
        stop()
        reportBuffer.deallocate()
    }

    func start() {
        stop()
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = mgr

        let matchDict: [String: Any] = [
            kIOHIDVendorIDKey as String: kElanVendorID,
            kIOHIDProductIDKey as String: kElanProductID,
            kIOHIDPrimaryUsagePageKey as String: 0x0D,
            kIOHIDPrimaryUsageKey as String: 0x04
        ]
        IOHIDManagerSetDeviceMatching(mgr, matchDict as CFDictionary)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let this = Unmanaged<TouchHIDManager>.fromOpaque(context).takeUnretainedValue()
            this.handleDeviceMatched(device)
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let this = Unmanaged<TouchHIDManager>.fromOpaque(context).takeUnretainedValue()
            this.handleDeviceRemoved(device)
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        // Try Seize first so macOS WindowServer doesn't double-handle touch events
        var openRes = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if openRes == kIOReturnSuccess {
            isSeized = true
            TouchLogger.shared.log("IOHIDManager opened in SEIZE mode (AXTrusted=\(AXIsProcessTrusted()))")
            statusText = "Waiting for ELAN Touchscreen (Seized)..."
        } else {
            TouchLogger.shared.log("Seize open failed (\(String(format: "0x%x", openRes))), falling back to shared open")
            openRes = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            isSeized = false
            if openRes == kIOReturnSuccess {
                TouchLogger.shared.log("IOHIDManager opened in SHARED mode (AXTrusted=\(AXIsProcessTrusted()))")
                statusText = "Waiting for ELAN Touchscreen (Shared)..."
            } else {
                TouchLogger.shared.log("IOHIDManager open failed: \(String(format: "0x%x", openRes))")
                statusText = "Needs Input Monitoring Permission"
            }
        }
    }

    func stop() {
        gestureEngine.forceReleaseIfNeeded()
        if let dev = attachedDevice {
            IOHIDDeviceRegisterInputReportCallback(dev, reportBuffer, 256, nil, nil)
            attachedDevice = nil
        }
        if let mgr = manager {
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            manager = nil
        }
    }

    private func handleDeviceMatched(_ device: IOHIDDevice) {
        attachedDevice = device
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, reportBuffer, 256, { context, _, _, _, reportID, report, reportLength in
            guard let context = context else { return }
            let this = Unmanaged<TouchHIDManager>.fromOpaque(context).takeUnretainedValue()
            this.handleInputReport(reportID: reportID, report: report, length: reportLength)
        }, ctx)
        let modeStr = isSeized ? "Exclusive" : "Shared"
        statusText = "Connected: ELAN 04F3:2398 (\(modeStr))"
        TouchLogger.shared.log("Matched ELAN Touchscreen device (\(modeStr))")
    }

    private func handleDeviceRemoved(_ device: IOHIDDevice) {
        if attachedDevice == device {
            attachedDevice = nil
            gestureEngine.forceReleaseIfNeeded()
            gestureEngine.cursorController.show()
            statusText = "ELAN Touchscreen Disconnected"
            TouchLogger.shared.log("ELAN Touchscreen removed")
        }
    }

    private func handleInputReport(reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        guard reportID == 1 else { return }
        guard length >= 115 else { return }

        let bytes = Array(UnsafeBufferPointer(start: report, count: length))
        let offset = (length >= 116 && bytes[0] == 0x01) ? 1 : 0
        guard bytes.count >= offset + 115 else { return }

        let contactCount = Int(bytes[offset + 114])
        let bounds = builtInDisplayBounds()
        let slotsToParse = contactCount > 0 ? min(contactCount, 10) : 10

        var contacts: [TouchContact] = []
        contacts.reserveCapacity(slotsToParse)

        for i in 0..<slotsToParse {
            let base = offset + i * 11
            let b0 = bytes[base]
            let tipSwitch = (b0 & 0x01) != 0
            let contactID = Int((b0 >> 2) & 0x3F)
            let width = Int(bytes[base + 1])
            let height = Int(bytes[base + 2])

            let x0 = Int(bytes[base + 3]) | (Int(bytes[base + 4]) << 8)
            let x1 = Int(bytes[base + 5]) | (Int(bytes[base + 6]) << 8)
            let y0 = Int(bytes[base + 7]) | (Int(bytes[base + 8]) << 8)
            let y1 = Int(bytes[base + 9]) | (Int(bytes[base + 10]) << 8)

            // ELAN 04F3:2398 declares ReportCount(2) for X and Y; pick primary valid coordinate
            let rawX = (x0 == 0 && x1 > 0 && x1 <= Int(kLogicalMaxX)) ? x1 : x0
            let rawY = (y0 == 0 && y1 > 0 && y1 <= Int(kLogicalMaxY)) ? y1 : y0

            if tipSwitch {
                let normX = min(max(Double(rawX) / kLogicalMaxX, 0.0), 1.0)
                let normY = min(max(Double(rawY) / kLogicalMaxY, 0.0), 1.0)
                let screenPt = CGPoint(
                    x: bounds.origin.x + normX * bounds.size.width,
                    y: bounds.origin.y + normY * bounds.size.height
                )
                contacts.append(TouchContact(id: contactID, tipSwitch: true, width: width, height: height, rawX: rawX, rawY: rawY, screenPoint: screenPt))
            }
        }

        TouchLogger.shared.logRawPacketIfNeeded(bytes, contacts: contacts, contactCount: contactCount)
        gestureEngine.handleContacts(contacts)
    }
}

// MARK: - LaunchAgent Helper
final class LoginItemHelper {
    static let label = "com.kindtomato.T480sTouch"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enable: Bool) {
        if enable {
            let exePath = Bundle.main.executablePath ?? "/Users/\(NSUserName())/Applications/T480sTouch.app/Contents/MacOS/T480sTouch"
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [exePath],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            try? FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL)
            }
        } else {
            try? FileManager.default.removeItem(at: plistURL)
        }
    }
}

// MARK: - AppDelegate (Menu Bar UI)
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let hidManager = TouchHIDManager()
    private var statusMenuItem: NSMenuItem!
    private var permMenuItem: NSMenuItem!
    private var enableMenuItem: NSMenuItem!
    private var modeScrollItem: NSMenuItem!
    private var modeDragItem: NSMenuItem!
    private var momentumItem: NSMenuItem!
    private var smartDragItem: NSMenuItem!
    private var hideCursorItem: NSMenuItem!
    private var naturalScrollItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var debugLogItem: NSMenuItem!
    private var permTimer: Timer?

    private let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadPreferences()
        setupMenuBar()
        requestPermissionsIfNeeded()

        hidManager.onStatusChange = { [weak self] text in
            DispatchQueue.main.async {
                self?.statusMenuItem.title = text
            }
        }
        hidManager.start()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        permTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshPermissionStatus()
        }
        refreshPermissionStatus()
    }

    private func loadPreferences() {
        // Default to Windows Smart Scroll (1-finger scroll + momentum + smart drag)
        if let rawMode = defaults.string(forKey: "oneFingerModeV2"), let m = OneFingerMode(rawValue: rawMode) {
            hidManager.gestureEngine.oneFingerMode = m
        } else {
            hidManager.gestureEngine.oneFingerMode = .scroll
        }
        if defaults.object(forKey: "naturalScrolling") != nil {
            hidManager.gestureEngine.naturalScrolling = defaults.bool(forKey: "naturalScrolling")
        }
        if defaults.object(forKey: "momentumEnabled") != nil {
            hidManager.gestureEngine.momentumEnabled = defaults.bool(forKey: "momentumEnabled")
        }
        if defaults.object(forKey: "smartDragEnabled") != nil {
            hidManager.gestureEngine.smartDragEnabled = defaults.bool(forKey: "smartDragEnabled")
        }
        if defaults.object(forKey: "hideCursorOnTouch") != nil {
            hidManager.gestureEngine.cursorController.hideOnTouchEnabled = defaults.bool(forKey: "hideCursorOnTouch")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hidManager.gestureEngine.cursorController.show()
        hidManager.stop()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "hand.tap", accessibilityDescription: "T480sTouch")
            button.toolTip = "T480sTouch — ELAN Touchscreen Driver"
        }

        let menu = NSMenu()

        statusMenuItem = NSMenuItem(title: "Initializing...", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        permMenuItem = NSMenuItem(title: "Checking permissions...", action: nil, keyEquivalent: "")
        permMenuItem.isEnabled = false
        menu.addItem(permMenuItem)

        menu.addItem(NSMenuItem.separator())

        enableMenuItem = NSMenuItem(title: "Enable Touchscreen", action: #selector(toggleEnabled), keyEquivalent: "e")
        enableMenuItem.target = self
        enableMenuItem.state = .on
        menu.addItem(enableMenuItem)

        menu.addItem(NSMenuItem.separator())

        let modeHeader = NSMenuItem(title: "1-Finger Touch Mode:", action: nil, keyEquivalent: "")
        modeHeader.isEnabled = false
        menu.addItem(modeHeader)

        modeScrollItem = NSMenuItem(title: "  Windows Smart Scroll (Recommended)", action: #selector(selectScrollMode), keyEquivalent: "")
        modeScrollItem.target = self
        menu.addItem(modeScrollItem)

        modeDragItem = NSMenuItem(title: "  Classic Mouse Drag / Select", action: #selector(selectDragMode), keyEquivalent: "")
        modeDragItem.target = self
        menu.addItem(modeDragItem)

        menu.addItem(NSMenuItem.separator())

        momentumItem = NSMenuItem(title: "Scroll Momentum (Inertia)", action: #selector(toggleMomentum), keyEquivalent: "")
        momentumItem.target = self
        menu.addItem(momentumItem)

        smartDragItem = NSMenuItem(title: "Smart Titlebar / Slider Drag", action: #selector(toggleSmartDrag), keyEquivalent: "")
        smartDragItem.target = self
        menu.addItem(smartDragItem)

        hideCursorItem = NSMenuItem(title: "Hide Cursor on Touch", action: #selector(toggleHideCursor), keyEquivalent: "")
        hideCursorItem.target = self
        menu.addItem(hideCursorItem)

        naturalScrollItem = NSMenuItem(title: "Natural Scrolling", action: #selector(toggleNaturalScroll), keyEquivalent: "")
        naturalScrollItem.target = self
        menu.addItem(naturalScrollItem)

        menu.addItem(NSMenuItem.separator())

        let openAccess = NSMenuItem(title: "Open Accessibility Settings...", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        openAccess.target = self
        menu.addItem(openAccess)

        let openInput = NSMenuItem(title: "Open Input Monitoring Settings...", action: #selector(openInputMonitoringSettings), keyEquivalent: "")
        openInput.target = self
        menu.addItem(openInput)

        let reconnectItem = NSMenuItem(title: "Reconnect Touchscreen", action: #selector(reconnectTouch), keyEquivalent: "r")
        reconnectItem.target = self
        menu.addItem(reconnectItem)

        menu.addItem(NSMenuItem.separator())

        loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        debugLogItem = NSMenuItem(title: "Verbose Packet Log (/tmp/t480stouch.log)", action: #selector(toggleDebugLog), keyEquivalent: "")
        debugLogItem.target = self
        menu.addItem(debugLogItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit T480sTouch", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        syncMenuStates()
    }

    private func syncMenuStates() {
        enableMenuItem.state = hidManager.gestureEngine.enabled ? .on : .off
        modeScrollItem.state = hidManager.gestureEngine.oneFingerMode == .scroll ? .on : .off
        modeDragItem.state = hidManager.gestureEngine.oneFingerMode == .drag ? .on : .off
        momentumItem.state = hidManager.gestureEngine.momentumEnabled ? .on : .off
        smartDragItem.state = hidManager.gestureEngine.smartDragEnabled ? .on : .off
        hideCursorItem.state = hidManager.gestureEngine.cursorController.hideOnTouchEnabled ? .on : .off
        naturalScrollItem.state = hidManager.gestureEngine.naturalScrolling ? .on : .off
        loginItem.state = LoginItemHelper.isEnabled ? .on : .off
        debugLogItem.state = TouchLogger.shared.verbosePackets ? .on : .off

        if let button = statusItem.button {
            let symbol = hidManager.gestureEngine.enabled ? "hand.tap" : "hand.raised.slash"
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "T480sTouch")
        }
    }

    private func requestPermissionsIfNeeded() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        let hidAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        if hidAccess != kIOHIDAccessTypeGranted {
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
    }

    private func refreshPermissionStatus() {
        let axOK = AXIsProcessTrusted()
        let hidOK = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        if axOK && hidOK {
            permMenuItem.title = "Permissions: OK (Accessibility + Input Monitoring)"
            _ = hidManager.gestureEngine.cursorController.ensureEventTapStarted()
            if !hidManager.isSeized {
                hidManager.start()
            }
        } else {
            var missing: [String] = []
            if !axOK { missing.append("Accessibility") }
            if !hidOK { missing.append("Input Monitoring") }
            permMenuItem.title = "Missing Permission: \(missing.joined(separator: ", "))"
        }
    }

    @objc private func handleWake() {
        TouchLogger.shared.log("System woke from sleep; reconnecting HID manager")
        hidManager.gestureEngine.cursorController.show()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.hidManager.start()
        }
    }

    @objc private func toggleEnabled() {
        hidManager.gestureEngine.enabled.toggle()
        if !hidManager.gestureEngine.enabled {
            hidManager.gestureEngine.cursorController.show()
            hidManager.stop()
            statusMenuItem.title = "Paused"
        } else {
            hidManager.start()
        }
        syncMenuStates()
    }

    @objc private func selectDragMode() {
        hidManager.gestureEngine.oneFingerMode = .drag
        defaults.set(OneFingerMode.drag.rawValue, forKey: "oneFingerModeV2")
        syncMenuStates()
    }

    @objc private func selectScrollMode() {
        hidManager.gestureEngine.oneFingerMode = .scroll
        defaults.set(OneFingerMode.scroll.rawValue, forKey: "oneFingerModeV2")
        syncMenuStates()
    }

    @objc private func toggleMomentum() {
        hidManager.gestureEngine.momentumEnabled.toggle()
        defaults.set(hidManager.gestureEngine.momentumEnabled, forKey: "momentumEnabled")
        syncMenuStates()
    }

    @objc private func toggleSmartDrag() {
        hidManager.gestureEngine.smartDragEnabled.toggle()
        defaults.set(hidManager.gestureEngine.smartDragEnabled, forKey: "smartDragEnabled")
        syncMenuStates()
    }

    @objc private func toggleHideCursor() {
        hidManager.gestureEngine.cursorController.hideOnTouchEnabled.toggle()
        defaults.set(hidManager.gestureEngine.cursorController.hideOnTouchEnabled, forKey: "hideCursorOnTouch")
        syncMenuStates()
    }

    @objc private func toggleNaturalScroll() {
        hidManager.gestureEngine.naturalScrolling.toggle()
        defaults.set(hidManager.gestureEngine.naturalScrolling, forKey: "naturalScrolling")
        syncMenuStates()
    }

    @objc private func toggleLoginItem() {
        LoginItemHelper.setEnabled(!LoginItemHelper.isEnabled)
        syncMenuStates()
    }

    @objc private func toggleDebugLog() {
        TouchLogger.shared.verbosePackets.toggle()
        syncMenuStates()
    }

    @objc private func reconnectTouch() {
        hidManager.start()
        refreshPermissionStatus()
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        hidManager.gestureEngine.cursorController.show()
        hidManager.stop()
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - Main Entry
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
