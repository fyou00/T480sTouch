import Cocoa
import IOKit
import IOKit.hid
import CoreGraphics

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
    case drag = "drag"
    case scroll = "scroll"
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

// MARK: - CGEvent Helpers
final class EventSynthesizer {
    private let source = CGEventSource(stateID: .hidSystemState)

    func moveMouse(to point: CGPoint) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return }
        ev.post(tap: .cghidEventTap)
    }

    func leftMouseDown(at point: CGPoint, clickCount: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
        ev.post(tap: .cghidEventTap)
    }

    func leftMouseDragged(to point: CGPoint) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left) else { return }
        ev.post(tap: .cghidEventTap)
    }

    func leftMouseUp(at point: CGPoint, clickCount: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
        ev.post(tap: .cghidEventTap)
    }

    func rightClick(at point: CGPoint) {
        moveMouse(to: point)
        if let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right) {
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right) {
            up.post(tap: .cghidEventTap)
        }
    }

    func scroll(dx: Double, dy: Double, natural: Bool) {
        let sign: Double = natural ? 1.0 : -1.0
        let sy = Int32((dy * sign).rounded())
        let sx = Int32((dx * sign).rounded())
        if sy == 0 && sx == 0 { return }
        guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: sy, wheel2: sx, wheel3: 0) else { return }
        ev.post(tap: .cghidEventTap)
    }

    func sendShortcut(keyCode: CGKeyCode, flags: CGEventFlags) {
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) {
            down.flags = flags
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            up.flags = flags
            up.post(tap: .cghidEventTap)
        }
    }
}

// MARK: - Gesture Engine
final class GestureEngine {
    enum State {
        case idle
        case oneFingerPending(startPt: CGPoint, currentPt: CGPoint, startTime: TimeInterval)
        case oneFingerDragging(lastPt: CGPoint)
        case oneFingerScrolling(lastPt: CGPoint)
        case twoFinger(startCenter: CGPoint, lastCenter: CGPoint, lastPinchDist: Double, startTime: TimeInterval, moved: Bool, pinchTriggered: Bool)
        case threeFinger(startCenter: CGPoint, triggered: Bool)
        case consumed
    }

    private let synth = EventSynthesizer()
    private var state: State = .idle
    private var longPressTimer: Timer?
    private var watchdogTimer: Timer?

    private var lastTapTime: TimeInterval = 0
    private var lastTapPoint: CGPoint = .zero
    private var tapStreak: Int64 = 0

    var enabled: Bool = true
    var oneFingerMode: OneFingerMode = .drag
    var naturalScrolling: Bool = true
    var scrollSensitivity: Double = 1.6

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
        if case .oneFingerDragging(let lastPt) = state {
            synth.leftMouseUp(at: lastPt)
        }
        state = .idle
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
            resetWatchdog()
        } else {
            watchdogTimer?.invalidate()
            watchdogTimer = nil
        }

        switch state {
        case .idle:
            if count == 1 {
                let pt = active[0].screenPoint
                state = .oneFingerPending(startPt: pt, currentPt: pt, startTime: now)
                synth.moveMouse(to: pt)
                scheduleLongPress(at: pt)
            } else if count == 2 {
                let c = midpoint(active.map { $0.screenPoint })
                let d = distance(active[0].screenPoint, active[1].screenPoint)
                state = .twoFinger(startCenter: c, lastCenter: c, lastPinchDist: d, startTime: now, moved: false, pinchTriggered: false)
            } else if count >= 3 {
                let c = midpoint(active.prefix(3).map { $0.screenPoint })
                state = .threeFinger(startCenter: c, triggered: false)
            }

        case .oneFingerPending(let startPt, let prevPt, let startTime):
            if count == 0 {
                cancelLongPress()
                let isMultiTap = (now - lastTapTime) < 0.35 && distance(startPt, lastTapPoint) < 30.0
                tapStreak = isMultiTap ? min(tapStreak + 1, 3) : 1
                lastTapTime = now
                lastTapPoint = startPt
                synth.moveMouse(to: startPt)
                synth.leftMouseDown(at: startPt, clickCount: tapStreak)
                synth.leftMouseUp(at: startPt, clickCount: tapStreak)
                state = .idle
            } else if count == 1 {
                let curPt = active[0].screenPoint
                let movedDist = distance(startPt, curPt)
                if movedDist > 10.0 {
                    cancelLongPress()
                    switch oneFingerMode {
                    case .drag:
                        synth.moveMouse(to: startPt)
                        synth.leftMouseDown(at: startPt, clickCount: 1)
                        synth.leftMouseDragged(to: curPt)
                        state = .oneFingerDragging(lastPt: curPt)
                    case .scroll:
                        synth.moveMouse(to: curPt)
                        let dx = Double(curPt.x - prevPt.x) * scrollSensitivity
                        let dy = Double(curPt.y - prevPt.y) * scrollSensitivity
                        synth.scroll(dx: dx, dy: dy, natural: naturalScrolling)
                        state = .oneFingerScrolling(lastPt: curPt)
                    }
                } else {
                    state = .oneFingerPending(startPt: startPt, currentPt: curPt, startTime: startTime)
                }
            } else if count == 2 {
                cancelLongPress()
                let c = midpoint(active.map { $0.screenPoint })
                let d = distance(active[0].screenPoint, active[1].screenPoint)
                state = .twoFinger(startCenter: c, lastCenter: c, lastPinchDist: d, startTime: now, moved: false, pinchTriggered: false)
            } else {
                cancelLongPress()
                let c = midpoint(active.prefix(3).map { $0.screenPoint })
                state = .threeFinger(startCenter: c, triggered: false)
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
                // Release drag cleanly before switching to multi-finger
                synth.leftMouseUp(at: lastPt, clickCount: 1)
                if count == 2 {
                    let c = midpoint(active.map { $0.screenPoint })
                    let d = distance(active[0].screenPoint, active[1].screenPoint)
                    state = .twoFinger(startCenter: c, lastCenter: c, lastPinchDist: d, startTime: now, moved: true, pinchTriggered: false)
                } else {
                    let c = midpoint(active.prefix(3).map { $0.screenPoint })
                    state = .threeFinger(startCenter: c, triggered: false)
                }
            }

        case .oneFingerScrolling(let lastPt):
            if count == 0 {
                state = .idle
            } else if count == 1 {
                let curPt = active[0].screenPoint
                let dx = Double(curPt.x - lastPt.x) * scrollSensitivity
                let dy = Double(curPt.y - lastPt.y) * scrollSensitivity
                synth.scroll(dx: dx, dy: dy, natural: naturalScrolling)
                state = .oneFingerScrolling(lastPt: curPt)
            } else {
                state = .consumed
            }

        case .twoFinger(let startCenter, let lastCenter, let lastPinchDist, let startTime, let moved, let pinchTriggered):
            if count == 0 {
                if !moved && !pinchTriggered && (now - startTime) < 0.35 {
                    synth.rightClick(at: startCenter)
                }
                state = .idle
            } else if count == 1 {
                // One of two fingers lifted; wait until all fingers lift (or fire two-finger tap if never moved)
                if !moved && !pinchTriggered && (now - startTime) < 0.35 {
                    synth.rightClick(at: startCenter)
                }
                state = .consumed
            } else if count == 2 {
                let c = midpoint(active.map { $0.screenPoint })
                let d = distance(active[0].screenPoint, active[1].screenPoint)
                let distDelta = d - lastPinchDist
                let centerDelta = distance(lastCenter, c)

                var newMoved = moved
                var newPinchDist = lastPinchDist
                var newPinchTriggered = pinchTriggered

                if abs(distDelta) > 45.0 && abs(distDelta) > centerDelta * 1.5 {
                    // Pinch zoom: Cmd + '=' (24) / Cmd + '-' (27)
                    if distDelta > 0 {
                        synth.sendShortcut(keyCode: 24, flags: .maskCommand)
                    } else {
                        synth.sendShortcut(keyCode: 27, flags: .maskCommand)
                    }
                    newPinchDist = d
                    newPinchTriggered = true
                    newMoved = true
                } else if !pinchTriggered && centerDelta > 1.2 {
                    let dx = Double(c.x - lastCenter.x) * scrollSensitivity
                    let dy = Double(c.y - lastCenter.y) * scrollSensitivity
                    synth.scroll(dx: dx, dy: dy, natural: naturalScrolling)
                    if distance(startCenter, c) > 12.0 {
                        newMoved = true
                    }
                }
                state = .twoFinger(startCenter: startCenter, lastCenter: c, lastPinchDist: newPinchDist, startTime: startTime, moved: newMoved, pinchTriggered: newPinchTriggered)
            } else {
                let c = midpoint(active.prefix(3).map { $0.screenPoint })
                state = .threeFinger(startCenter: c, triggered: false)
            }

        case .threeFinger(let startCenter, let triggered):
            if count == 0 {
                state = .idle
            } else if count >= 3 && !triggered {
                let c = midpoint(active.prefix(3).map { $0.screenPoint })
                let dx = c.x - startCenter.x
                let dy = c.y - startCenter.y
                if abs(dx) > 75 || abs(dy) > 75 {
                    if abs(dx) > abs(dy) {
                        // Switch Desktop Spaces: Ctrl + Left (123) / Ctrl + Right (124)
                        synth.sendShortcut(keyCode: dx < 0 ? 124 : 123, flags: .maskControl)
                    } else {
                        // Mission Control: Ctrl + Up (126) / App Expose: Ctrl + Down (125)
                        synth.sendShortcut(keyCode: dy < 0 ? 126 : 125, flags: .maskControl)
                    }
                    state = .threeFinger(startCenter: startCenter, triggered: true)
                }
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
            if case .oneFingerPending(let startPt, let curPt, _) = self.state {
                if self.distance(startPt, curPt) < 12.0 {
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
            TouchLogger.shared.log("IOHIDManager opened in SEIZE mode")
            statusText = "Waiting for ELAN Touchscreen (Seized)..."
        } else {
            TouchLogger.shared.log("Seize open failed (\(String(format: "0x%x", openRes))), falling back to shared open")
            openRes = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            isSeized = false
            if openRes == kIOReturnSuccess {
                TouchLogger.shared.log("IOHIDManager opened in SHARED mode")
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
            statusText = "ELAN Touchscreen Disconnected"
            TouchLogger.shared.log("ELAN Touchscreen removed")
        }
    }

    private func handleInputReport(reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        guard reportID == 1 else { return }
        guard length >= 115 else { return }

        let bytes = Array(UnsafeBufferPointer(start: report, count: length))
        // Determine if Report ID byte (0x01) is included at index 0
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
    private var modeDragItem: NSMenuItem!
    private var modeScrollItem: NSMenuItem!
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

        // Reconnect after sleep/wake
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        // Periodically refresh permission status & auto-upgrade to Seize when permission granted
        permTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshPermissionStatus()
        }
        refreshPermissionStatus()
    }

    private func loadPreferences() {
        if let rawMode = defaults.string(forKey: "oneFingerMode"), let m = OneFingerMode(rawValue: rawMode) {
            hidManager.gestureEngine.oneFingerMode = m
        }
        if defaults.object(forKey: "naturalScrolling") != nil {
            hidManager.gestureEngine.naturalScrolling = defaults.bool(forKey: "naturalScrolling")
        }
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

        let modeHeader = NSMenuItem(title: "1-Finger Drag Behavior:", action: nil, keyEquivalent: "")
        modeHeader.isEnabled = false
        menu.addItem(modeHeader)

        modeDragItem = NSMenuItem(title: "  Mouse Drag / Select (Recommended)", action: #selector(selectDragMode), keyEquivalent: "")
        modeDragItem.target = self
        menu.addItem(modeDragItem)

        modeScrollItem = NSMenuItem(title: "  Touch Scroll (iPad-style)", action: #selector(selectScrollMode), keyEquivalent: "")
        modeScrollItem.target = self
        menu.addItem(modeScrollItem)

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
        modeDragItem.state = hidManager.gestureEngine.oneFingerMode == .drag ? .on : .off
        modeScrollItem.state = hidManager.gestureEngine.oneFingerMode == .scroll ? .on : .off
        naturalScrollItem.state = hidManager.gestureEngine.naturalScrolling ? .on : .off
        loginItem.state = LoginItemHelper.isEnabled ? .on : .off
        debugLogItem.state = TouchLogger.shared.verbosePackets ? .on : .off

        if let button = statusItem.button {
            let symbol = hidManager.gestureEngine.enabled ? "hand.tap" : "hand.raised.slash"
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "T480sTouch")
        }
    }

    private func requestPermissionsIfNeeded() {
        // Trigger macOS Accessibility prompt if not trusted yet
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        // Trigger macOS Input Monitoring prompt if not granted yet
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.hidManager.start()
        }
    }

    @objc private func toggleEnabled() {
        hidManager.gestureEngine.enabled.toggle()
        if !hidManager.gestureEngine.enabled {
            hidManager.stop()
            statusMenuItem.title = "Paused"
        } else {
            hidManager.start()
        }
        syncMenuStates()
    }

    @objc private func selectDragMode() {
        hidManager.gestureEngine.oneFingerMode = .drag
        defaults.set(OneFingerMode.drag.rawValue, forKey: "oneFingerMode")
        syncMenuStates()
    }

    @objc private func selectScrollMode() {
        hidManager.gestureEngine.oneFingerMode = .scroll
        defaults.set(OneFingerMode.scroll.rawValue, forKey: "oneFingerMode")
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
