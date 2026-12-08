// DocSpace — instant macOS desktop (Space) switching via global hotkeys.
//
// How the instant switch works: we post a synthetic Dock swipe gesture with a
// near-zero progress and a huge fling velocity. The Dock commits the switch
// without animating it. No SIP changes needed; requires Accessibility access.
// Technique credit: jurplel/InstantSpaceSwitcher and joshuarli/iss (MIT).

import AppKit
import Carbon.HIToolbox
import ServiceManagement

// MARK: - Private CoreGraphics (SkyLight) API

typealias CGSConnectionID = Int32
@_silgen_name("CGSMainConnectionID") func CGSMainConnectionID() -> CGSConnectionID
@_silgen_name("CGSCopyManagedDisplaySpaces") func CGSCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> Unmanaged<CFArray>?
@_silgen_name("CGSGetSymbolicHotKeyValue") func CGSGetSymbolicHotKeyValue(_ hk: UInt32, _ char: UnsafeMutablePointer<UInt16>?, _ key: UnsafeMutablePointer<UInt16>?, _ mods: UnsafeMutablePointer<UInt32>?) -> Int32
@_silgen_name("CGSIsSymbolicHotKeyEnabled") func CGSIsSymbolicHotKeyEnabled(_ hk: UInt32) -> Bool
@_silgen_name("CGSSetSymbolicHotKeyEnabled") func CGSSetSymbolicHotKeyEnabled(_ hk: UInt32, _ enabled: Bool) -> Int32
@_silgen_name("CGSCopyActiveMenuBarDisplayIdentifier") func CGSCopyActiveMenuBarDisplayIdentifier(_ cid: CGSConnectionID) -> Unmanaged<CFString>?

// MARK: - Space info

struct DisplaySpaces {
    let id: String
    let all: [UInt64]      // every space in swipe order (desktops + fullscreen apps)
    let desktops: [Int]    // indices into `all` that are regular desktops
    let current: Int       // index into `all`
}

enum Spaces {
    static func displays() -> [DisplaySpaces] {
        guard let arr = CGSCopyManagedDisplaySpaces(CGSMainConnectionID())?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return arr.compactMap { d in
            guard let spaces = d["Spaces"] as? [[String: Any]] else { return nil }
            let cur = ((d["Current Space"] as? [String: Any])?["id64"] as? NSNumber)?.uint64Value ?? 0
            var all: [UInt64] = [], desks: [Int] = []
            for s in spaces {
                let sid = (s["id64"] as? NSNumber ?? s["ManagedSpaceID"] as? NSNumber)?.uint64Value ?? 0
                if ((s["type"] as? NSNumber)?.intValue ?? 0) == 0 { desks.append(all.count) }
                all.append(sid)
            }
            return DisplaySpaces(id: d["Display Identifier"] as? String ?? "", all: all,
                                 desktops: desks, current: all.firstIndex(of: cur) ?? 0)
        }
    }

    static func uuid(of screen: NSScreen) -> String? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(num.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// The monitor a space list belongs to (nil when "Displays have separate Spaces" is off).
    static func screen(for d: DisplaySpaces) -> NSScreen? {
        NSScreen.screens.first { uuid(of: $0)?.caseInsensitiveCompare(d.id) == .orderedSame }
    }

    /// Every monitor's spaces, ordered left to right like the monitors themselves.
    static func displaysLeftToRight() -> [DisplaySpaces] {
        displays().sorted { (screen(for: $0)?.frame.minX ?? .infinity) < (screen(for: $1)?.frame.minX ?? .infinity) }
    }

    /// ● current desktop, ○ other desktops, ■ / □ full-screen apps.
    static func dots(_ d: DisplaySpaces, current: Int? = nil, spacing: String = "") -> String {
        let cur = current ?? d.current
        let desks = Set(d.desktops)
        return d.all.indices.map { i in
            desks.contains(i) ? (i == cur ? "●" : "○") : (i == cur ? "■" : "□")
        }.joined(separator: spacing)
    }

    /// "1 2 3" for desktops (◻︎ for full-screen apps): current bright, the rest dimmed.
    static func numbers(_ d: DisplaySpaces, current: Int? = nil, font: NSFont,
                        dim: NSColor = .tertiaryLabelColor) -> NSMutableAttributedString {
        let cur = current ?? d.current
        let out = NSMutableAttributedString()
        var desk = 0
        for i in d.all.indices {
            let isDesk = d.desktops.contains(i)
            if isDesk { desk += 1 }
            if i > 0 { out.append(NSAttributedString(string: " ", attributes: [.font: font])) }
            out.append(NSAttributedString(string: isDesk ? "\(desk)" : "◻︎",
                attributes: [.font: font, .foregroundColor: i == cur ? NSColor.labelColor : dim]))
        }
        return out
    }

    /// The display the swipe will act on: the one under the cursor.
    static func target() -> DisplaySpaces? {
        let ds = displays()
        if ds.count <= 1 { return ds.first }
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
           let str = uuid(of: screen),
           let d = ds.first(where: { $0.id.caseInsensitiveCompare(str) == .orderedSame }) { return d }
        if let mb = CGSCopyActiveMenuBarDisplayIdentifier(CGSMainConnectionID())?.takeRetainedValue() as String?,
           let d = ds.first(where: { $0.id == mb }) { return d }
        return ds.first
    }
}

// MARK: - Synthetic gesture

enum Gesture {
    static let modern = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27

    static func f(_ v: UInt32) -> CGEventField { unsafeBitCast(v, to: CGEventField.self) }
    static let typeField = f(55), hidType = f(110), motion = f(123), progress = f(124),
                        posX = f(125), velX = f(129), velY = f(130), phaseF = f(132), phaseAlias = f(134),
                        zoomY = f(138), procAlias = f(169)
    static let dockControl: Int64 = 30, gestureType: Int64 = 29, dockSwipe: Int64 = 23

    // Our own synthetic events also flow through the swipe interceptor's tap;
    // count them so it lets them pass instead of treating them as real swipes.
    static var tapActive = false
    static var passthrough = 0
    static var lastPost: CFAbsoluteTime = 0
    private static func post(_ ev: CGEvent) {
        if tapActive { passthrough += 1; lastPost = CFAbsoluteTimeGetCurrent() }
        ev.post(tap: .cgSessionEventTap)
    }

    /// Maps a physical swipe's progress/velocity sign to "next space?".
    static func isNext(physicalSign v: Double) -> Bool {
        modern ? (naturalScrolling() ? v < 0 : v > 0) : v > 0
    }

    /// One full Began/Changed/Ended swipe = one space. `right` = next space.
    static func swipe(right: Bool, steps: Int) {
        for phase: Int64 in [1, 2, 4] {
            if modern { postModern(phase, right) } else { postLegacy(phase, right, Double(steps)) }
        }
    }

    private static func base(_ phase: Int64) -> CGEvent? {
        guard let ev = CGEvent(source: nil) else { return nil }
        ev.setIntegerValueField(typeField, value: dockControl)
        ev.setIntegerValueField(hidType, value: dockSwipe)
        ev.setIntegerValueField(phaseF, value: phase)
        ev.setIntegerValueField(motion, value: 1) // horizontal
        return ev
    }

    private static func postLegacy(_ phase: Int64, _ right: Bool, _ steps: Double) {
        guard let ev = base(phase) else { return }
        let s: Double = right ? 1 : -1
        ev.setDoubleValueField(progress, value: s * 0.000016)
        ev.setDoubleValueField(velX, value: s * 2000 * steps)
        ev.setDoubleValueField(velY, value: s * 2000 * steps)
        post(ev)
    }

    static func naturalScrolling() -> Bool {
        var valid: DarwinBoolean = false
        let v = CFPreferencesGetAppBooleanValue("com.apple.swipescrolldirection" as CFString, kCFPreferencesAnyApplication, &valid)
        return !valid.boolValue || v
    }

    private static func postModern(_ phase: Int64, _ right: Bool) {
        guard let ev = base(phase) else { return }
        var s: Double = right ? -1 : 1
        if !naturalScrolling() { s = -s }
        let prog = s * 0.000016, vel = phase == 4 ? s * 9999 : 0
        ev.setDoubleValueField(progress, value: prog)
        ev.setIntegerValueField(phaseAlias, value: phase)
        ev.setDoubleValueField(zoomY, value: 3)
        ev.setDoubleValueField(procAlias, value: Double(mach_absolute_time()))
        ev.setDoubleValueField(posX, value: 0.1)
        if vel != 0 { ev.setDoubleValueField(velX, value: vel) }
        guard let aug = augment(ev, phase: phase, progress: prog, velocity: vel),
              let companion = CGEvent(source: nil) else { return }
        companion.setIntegerValueField(typeField, value: gestureType)
        post(aug)
        post(companion)
    }

    private static func fixed(_ v: Double) -> Int32 {
        let x = Int32(v * 65536)
        return x == 0 && v != 0 ? (v > 0 ? 1 : -1) : x
    }

    /// macOS 27 validates synthetic dock swipes against a serialized IOHID queue
    /// payload attached as CGEvent field 4205.
    private static func augment(_ ev: CGEvent, phase: Int64, progress: Double, velocity: Double) -> CGEvent? {
        guard let cf = ev.data else { return nil }
        var bytes = [UInt8](cf as Data)
        guard bytes.count >= 4, bytes[0] == 0, bytes[1] == 0, bytes[2] == 0, bytes[3] == 2 else { return nil }

        var p: [UInt8] = []
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { p.append(contentsOf: $0) } }
        let withVel = velocity != 0 || phase == 4
        // queue element header (28)
        put(ev.timestamp != 0 ? ev.timestamp : mach_absolute_time()); put(UInt64(0))
        put(UInt32(0)); put(UInt32(0)); put(UInt32(withVel ? 2 : 1))
        // fluid touch gesture event (40)
        put(UInt32(40)); put(UInt32(23)); put(UInt32((UInt32(phase) & 0xFF) << 24)); put(UInt32(0))
        put(fixed(0.1)); put(Int32(0)); put(Int32(0)); put(UInt32(0))
        put(UInt16(1)); put(UInt16(3)); put(fixed(progress))
        if withVel { // velocity event (28)
            put(UInt32(28)); put(UInt32(9)); put(UInt32(0)); put(UInt32(1))
            put(fixed(velocity)); put(Int32(0)); put(Int32(0))
        }
        let n = UInt16(p.count), field: UInt16 = 4205
        let tag: [UInt8] = [UInt8(n >> 8), UInt8(n & 0xFF), UInt8(field >> 8), UInt8(field & 0xFF)]
        bytes.append(contentsOf: tag)
        bytes.append(contentsOf: p)
        return CGEvent(withDataAllocator: nil, data: Data(bytes) as CFData)
    }
}

// MARK: - Switcher

final class Switcher {
    // CGS reports intermediate spaces while a burst of gestures settles; trust our
    // own prediction for a moment so rapid presses don't overshoot.
    private var predicted: (display: String, index: Int, time: CFAbsoluteTime)?
    var onMove: (DisplaySpaces, Int) -> Void = { _, _ in } // display, target index

    private func current(_ d: DisplaySpaces) -> Int {
        if let p = predicted, p.display == d.id, CFAbsoluteTimeGetCurrent() - p.time < 1 { return p.index }
        return d.current
    }

    func goTo(desktop n: Int) {
        guard let d = Spaces.target(), n >= 1, n <= d.desktops.count else { NSSound.beep(); return }
        move(d, to: d.desktops[n - 1])
    }

    func step(_ delta: Int) {
        guard let d = Spaces.target() else { return }
        let t = current(d) + delta
        guard t >= 0, t < d.all.count else { return }
        move(d, to: t)
    }

    private func move(_ d: DisplaySpaces, to target: Int) {
        let cur = current(d)
        guard cur != target else { return }
        let steps = abs(target - cur)
        for _ in 0..<steps { Gesture.swipe(right: target > cur, steps: steps) }
        predicted = (d.id, target, CFAbsoluteTimeGetCurrent())
        onMove(d, target)
    }
}

// MARK: - Trackpad swipe interceptor

/// Catches the system's horizontal 3/4-finger desktop swipe before the Dock sees
/// it, swallows it, and performs an instant switch instead. Only gesture events
/// reach this tap (not keys, mouse or scrolling). Vertical swipes pass through.
final class SwipeInterceptor {
    private var tap: CFMachPort?
    var isActive: Bool { tap != nil }
    private var tracking = false, fired = false
    var onSwipe: (Bool) -> Void = { _ in } // true = next desktop

    private let phaseF = Gesture.f(132), hidType = Gesture.f(110), motion = Gesture.f(123),
                progress = Gesture.f(124), velX = Gesture.f(129), velY = Gesture.f(130)

    func setEnabled(_ on: Bool) {
        if on && tap == nil && AXIsProcessTrusted() { create() }
        if let tap { CGEvent.tapEnable(tap: tap, enable: on) }
        Gesture.tapActive = on && tap != nil
        tracking = false; fired = false
    }

    private func create() {
        let mask = CGEventMask(1 << 29 | 1 << 30)
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: { _, type, ev, ctx in
            let me = Unmanaged<SwipeInterceptor>.fromOpaque(ctx!).takeUnretainedValue()
            return me.handle(type, ev).map { Unmanaged.passUnretained($0) }
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    private func handle(_ type: CGEventType, _ ev: CGEvent) -> CGEvent? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            tracking = false; fired = false
            return ev
        }
        let et = ev.getIntegerValueField(Gesture.typeField)
        guard et == Gesture.dockControl || et == Gesture.gestureType else { return ev }

        // Our own synthetic events: let them through.
        if Gesture.passthrough > 0 {
            if CFAbsoluteTimeGetCurrent() - Gesture.lastPost < 0.5 { Gesture.passthrough -= 1; return ev }
            Gesture.passthrough = 0
        }

        guard et == Gesture.dockControl,
              ev.getIntegerValueField(hidType) == Gesture.dockSwipe,
              ev.getIntegerValueField(motion) == 1 else {
            return et == Gesture.gestureType && tracking ? nil : ev // companion of a swallowed swipe
        }

        switch ev.getIntegerValueField(phaseF) {
        case 1: // began
            tracking = true; fired = false
            return nil
        case 2: // changed: fire as soon as a direction is known
            guard tracking else { return ev }
            let p = ev.getDoubleValueField(progress)
            if !fired && p != 0 { fired = true; onSwipe(Gesture.isNext(physicalSign: p)) }
            return nil
        case 4: // ended
            guard tracking else { return ev }
            if !fired {
                let v = ev.getDoubleValueField(velX)
                if v != 0 { onSwipe(Gesture.isNext(physicalSign: v)) }
            }
            tracking = false; fired = false
            if Gesture.modern {
                // macOS 27: hand the Dock a neutral end event so it closes its own gesture state.
                ev.setDoubleValueField(velX, value: 0); ev.setDoubleValueField(velY, value: 0)
                ev.setDoubleValueField(progress, value: 0)
                return ev
            }
            return nil
        case 8: // cancelled
            tracking = false; fired = false
            return nil
        default:
            return tracking ? nil : ev
        }
    }
}

// MARK: - On-screen indicator

/// A small HUD in the middle of the monitor you switched on, fading out after a moment.
/// Created once on first use, then reused; it never takes focus or clicks.
final class Indicator {
    private var panel: NSPanel?
    private let title = NSTextField(labelWithString: "")
    private let dots = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?
    private var shownAt = Date.distantPast

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 110),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.level = .statusBar; p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let bg = NSVisualEffectView()
        bg.material = .hudWindow; bg.state = .active; bg.blendingMode = .behindWindow
        // Round the material itself with a mask image (not a layer corner radius), so the
        // window's shape and shadow follow the rounded corners with no square edge around it.
        let r: CGFloat = 18
        let mask = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        mask.resizingMode = .stretch
        bg.maskImage = mask
        title.font = .systemFont(ofSize: 26, weight: .semibold); title.alignment = .center
        dots.font = .systemFont(ofSize: 15); dots.textColor = .secondaryLabelColor; dots.alignment = .center
        let stack = NSStackView(views: [title, dots])
        stack.orientation = .vertical; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 28, bottom: 20, right: 28)
        bg.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bg.leadingAnchor), stack.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bg.topAnchor), stack.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
        ])
        p.contentView = bg
        return p
    }

    func show(_ d: DisplaySpaces, target: Int) {
        let p = panel ?? makePanel()
        panel = p
        if let n = d.desktops.firstIndex(of: target) { title.stringValue = "Desktop \(n + 1)" }
        else { title.stringValue = "Full Screen" }
        if Prefs.menuBarStyle == 1 {
            let n = Spaces.numbers(d, current: target, font: .monospacedDigitSystemFont(ofSize: 15, weight: .semibold))
            let para = NSMutableParagraphStyle(); para.alignment = .center
            n.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: n.length))
            dots.attributedStringValue = n
        } else {
            dots.attributedStringValue = NSAttributedString(string: "")
            dots.stringValue = Spaces.dots(d, current: target, spacing: " ")
        }

        let size = p.contentView!.fittingSize
        let screen = Spaces.screen(for: d) ?? NSScreen.main ?? NSScreen.screens[0]
        let f = screen.frame
        p.setFrame(NSRect(x: f.midX - max(size.width, 180) / 2, y: f.midY - size.height / 2,
                          width: max(size.width, 180), height: size.height), display: true)
        p.alphaValue = 1
        p.orderFrontRegardless()
        p.invalidateShadow()

        shownAt = Date()
        scheduleHide()
    }

    /// When the switch lands on a desktop with no windows, macOS can drop our panel during
    /// the space change. Bring it back once the change is done and give it its full time.
    func spaceChanged() {
        guard let p = panel, Date().timeIntervalSince(shownAt) < 1 else { return }
        p.alphaValue = 1
        p.orderFrontRegardless()
        scheduleHide()
    }

    private func scheduleHide() {
        guard let p = panel else { return }
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak p] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; p?.animator().alphaValue = 0 },
                                                 completionHandler: { if p?.alphaValue == 0 { p?.orderOut(nil) } })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
}

// MARK: - Shortcuts

struct Shortcut: Equatable {
    var key: Int, mods: Int // Carbon key code + Carbon modifier mask

    init(key: Int, mods: Int) { self.key = key; self.mods = mods }
    init(_ e: NSEvent) {
        var m = 0
        if e.modifierFlags.contains(.control) { m |= controlKey }
        if e.modifierFlags.contains(.option) { m |= optionKey }
        if e.modifierFlags.contains(.shift) { m |= shiftKey }
        if e.modifierFlags.contains(.command) { m |= cmdKey }
        self.init(key: Int(e.keyCode), mods: m)
    }

    var modString: String {
        (mods & controlKey != 0 ? "⌃" : "") + (mods & optionKey != 0 ? "⌥" : "") +
        (mods & shiftKey != 0 ? "⇧" : "") + (mods & cmdKey != 0 ? "⌘" : "")
    }
    var display: String { modString + Shortcut.keyName(key) }

    static let special: [Int: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "↖", 119: "↘", 116: "⇞", 121: "⇟", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5",
        97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19",
    ]
    static func isFKey(_ k: Int) -> Bool { special[k]?.hasPrefix("F") == true }

    static func keyName(_ code: Int) -> String {
        if let s = special[code] { return s }
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "#\(code)" }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0, len = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let st = data.withUnsafeBytes { raw in
            UCKeyTranslate(raw.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self), UInt16(code),
                           UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                           OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
        }
        return st == noErr && len > 0 ? String(utf16CodeUnits: chars, count: len).uppercased() : "#\(code)"
    }
}

enum Prefs {
    static let desktopSlots = 16
    static let prevID: UInt32 = 101, nextID: UInt32 = 102
    static var actions: [UInt32] { Array(1...UInt32(desktopSlots)) + [prevID, nextID] }
    static let digitKeys = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29] // 1…9, 0

    static func name(_ id: UInt32) -> String {
        id == prevID ? "Previous Desktop" : id == nextID ? "Next Desktop" : "Desktop \(id)"
    }
    static func defaultShortcut(_ id: UInt32) -> Shortcut? {
        if (1...10).contains(id) { return Shortcut(key: digitKeys[Int(id) - 1], mods: controlKey) }
        if id == prevID { return Shortcut(key: kVK_LeftArrow, mods: controlKey) }
        if id == nextID { return Shortcut(key: kVK_RightArrow, mods: controlKey) }
        return nil
    }
    static func shortcut(_ id: UInt32) -> Shortcut? {
        if let a = UserDefaults.standard.array(forKey: "sc.\(id)") as? [Int] {
            return a.count == 2 ? Shortcut(key: a[0], mods: a[1]) : nil
        }
        return defaultShortcut(id)
    }
    static func set(_ id: UInt32, _ s: Shortcut?) {
        UserDefaults.standard.set(s.map { [$0.key, $0.mods] } ?? [], forKey: "sc.\(id)")
    }
    static var instantSwipe: Bool {
        get { UserDefaults.standard.object(forKey: "instantSwipe") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "instantSwipe") }
    }
    static var showIndicator: Bool {
        get { UserDefaults.standard.object(forKey: "showIndicator") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showIndicator") }
    }
    /// Menu bar style: 0 = dots for every monitor, 1 = numbers for every monitor,
    /// 2 = current desktop's number only.
    static var menuBarStyle: Int {
        get {
            if let v = UserDefaults.standard.object(forKey: "menuBarStyle") as? Int { return v }
            return (UserDefaults.standard.object(forKey: "menuBarDots") as? Bool ?? true) ? 0 : 2
        }
        set { UserDefaults.standard.set(newValue, forKey: "menuBarStyle") }
    }
    static var reverseSwipe: Bool {
        get { UserDefaults.standard.bool(forKey: "reverseSwipe") }
        set { UserDefaults.standard.set(newValue, forKey: "reverseSwipe") }
    }
    static func resetAll() { actions.forEach { UserDefaults.standard.removeObject(forKey: "sc.\($0)") } }

}

// MARK: - macOS's own desktop shortcuts

/// macOS's "Move left/right a space" (79, 81) and "Switch to Desktop N" (118…133)
/// shortcuts win over ours and animate. Logi Options+ and similar tools also trigger
/// desktop switches by sending those keys. While DocSpace runs, any of them that
/// uses the same keys as one of our shortcuts is switched off (in memory only, the
/// saved system setting is untouched) so the key reaches us. Restored on quit.
enum SystemShortcuts {
    static let ids: [UInt32] = [79, 81] + Array(118...133)
    private static var disabledByUs: Set<UInt32> = []

    private static func shortcut(_ id: UInt32) -> Shortcut? {
        var ch: UInt16 = 0, key: UInt16 = 0, flags: UInt32 = 0
        guard CGSGetSymbolicHotKeyValue(id, &ch, &key, &flags) == 0, key != 0xFFFF else { return nil }
        var m = 0
        if flags & 0x40000 != 0 { m |= controlKey }
        if flags & 0x80000 != 0 { m |= optionKey }
        if flags & 0x20000 != 0 { m |= shiftKey }
        if flags & 0x100000 != 0 { m |= cmdKey }
        return Shortcut(key: Int(key), mods: m)
    }

    static func sync(with ours: [Shortcut]) {
        for id in ids {
            let clash = shortcut(id).map(ours.contains) ?? false
            if clash && CGSIsSymbolicHotKeyEnabled(id) {
                _ = CGSSetSymbolicHotKeyEnabled(id, false); disabledByUs.insert(id)
            } else if !clash && disabledByUs.contains(id) {
                _ = CGSSetSymbolicHotKeyEnabled(id, true); disabledByUs.remove(id)
            }
        }
    }

    static func restore() {
        disabledByUs.forEach { _ = CGSSetSymbolicHotKeyEnabled($0, true) }
        disabledByUs.removeAll()
    }
}

// MARK: - Global hotkeys (Carbon: no event tap, zero idle cost)

final class HotKeys {
    private var refs: [EventHotKeyRef] = []
    var handler: ((UInt32) -> Void)?

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, ev, ctx in
            var hk = EventHotKeyID()
            GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            Unmanaged<HotKeys>.fromOpaque(ctx!).takeUnretainedValue().handler?(hk.id)
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    func registerFromPrefs() {
        unregisterAll()
        SystemShortcuts.sync(with: Prefs.actions.compactMap(Prefs.shortcut))
        for id in Prefs.actions {
            guard let s = Prefs.shortcut(id) else { continue }
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(s.key), UInt32(s.mods), EventHotKeyID(signature: 0x4453_5043, id: id),
                                   GetApplicationEventTarget(), 0, &ref) == noErr, let ref { refs.append(ref) }
        }
    }

    func unregisterAll() { refs.forEach { UnregisterEventHotKey($0) }; refs.removeAll() }
}

// MARK: - Settings window

final class ShortcutButton: NSButton {
    static weak var recording: ShortcutButton?
    let actionID: UInt32
    var onChange: ((Bool) -> Void)? // arg: recording state changed (true = started)
    private var monitor: Any?

    init(_ id: UInt32) {
        actionID = id
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self; action = #selector(toggle)
        widthAnchor.constraint(equalToConstant: 150).isActive = true
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    weak var clearButton: NSButton?

    func refresh() {
        let s = Prefs.shortcut(actionID)
        title = s?.display ?? "Click to record"
        clearButton?.isHidden = s == nil
    }

    @objc private func toggle() { monitor == nil ? start() : stop() }

    private func start() {
        ShortcutButton.recording?.stop()
        ShortcutButton.recording = self
        title = "Type shortcut…"
        onChange?(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            self?.handle(e); return nil
        }
    }

    func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        if ShortcutButton.recording === self { ShortcutButton.recording = nil }
        refresh()
        onChange?(false)
    }

    private func handle(_ e: NSEvent) {
        let s = Shortcut(e)
        let hasMod = s.mods & (controlKey | optionKey | cmdKey) != 0
        if !hasMod && s.mods & shiftKey == 0 {
            if e.keyCode == 53 { stop(); return }                          // Esc: cancel
            if e.keyCode == 51 || e.keyCode == 117 { Prefs.set(actionID, nil); stop(); return } // Delete: clear
        }
        guard hasMod || Shortcut.isFKey(s.key) else { NSSound.beep(); return }
        for other in Prefs.actions where other != actionID && Prefs.shortcut(other) == s { Prefs.set(other, nil) }
        Prefs.set(actionID, s)
        stop()
    }
}

final class SettingsController: NSWindowController, NSWindowDelegate {
    var onShortcutsChanged: () -> Void = {}
    var onRecording: (Bool) -> Void = { _ in }
    var onClose: () -> Void = {}
    private var buttons: [ShortcutButton] = []

    convenience init() {
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        w.title = "DocSpace Settings"
        w.isReleasedWhenClosed = false
        self.init(window: w)
        w.delegate = self

        let half = Prefs.desktopSlots / 2
        var rows: [[NSView]] = (1...half).map { i in
            let a = UInt32(i), b = UInt32(i + half)
            return [label(Prefs.name(a)), button(a), label(Prefs.name(b)), button(b)]
        }
        rows.append([label(Prefs.name(Prefs.prevID)), button(Prefs.prevID),
                     label(Prefs.name(Prefs.nextID)), button(Prefs.nextID)])
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 6; grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing; grid.column(at: 2).xPlacement = .trailing
        grid.column(at: 2).leadingPadding = 16

        let hint = NSTextField(wrappingLabelWithString:
            "Click a shortcut, then press keys. Esc cancels, Delete clears. Needs ⌃, ⌥ or ⌘ (or an F-key).")
        hint.textColor = .secondaryLabelColor; hint.font = .systemFont(ofSize: 11)

        let login = NSButton(checkboxWithTitle: "Launch at login", target: self, action: #selector(toggleLogin(_:)))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let reset = NSButton(title: "Reset to Defaults", target: self, action: #selector(resetDefaults))
        let swipe = NSButton(checkboxWithTitle: "Instant trackpad swipes", target: self, action: #selector(toggleSwipe(_:)))
        swipe.state = Prefs.instantSwipe ? .on : .off
        let reverse = NSButton(checkboxWithTitle: "Reverse swipe direction", target: self, action: #selector(toggleReverse(_:)))
        reverse.state = Prefs.reverseSwipe ? .on : .off
        let swipeRow = NSStackView(views: [swipe, reverse])
        swipeRow.spacing = 16
        let osd = NSButton(checkboxWithTitle: "Show indicator when switching", target: self, action: #selector(toggleIndicator(_:)))
        osd.state = Prefs.showIndicator ? .on : .off
        let barLabel = NSTextField(labelWithString: "Menu bar shows:")
        let bar = NSPopUpButton(frame: .zero, pullsDown: false)
        bar.addItems(withTitles: ["Dots for every monitor", "Desktop numbers", "Current desktop number"])
        bar.selectItem(at: Prefs.menuBarStyle)
        bar.target = self; bar.action = #selector(changeMenuBar(_:))
        let lookRow = NSStackView(views: [osd, NSView(), barLabel, bar])
        let bottom = NSStackView(views: [login, NSView(), reset])

        var views: [NSView] = [grid, hint]
        views += [swipeRow, lookRow, bottom]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        [hint, bottom, lookRow].forEach { $0.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true }
        for v in views where v is NSTextField { v.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true }
        w.contentView = stack
        w.center()
    }

    private func label(_ s: String) -> NSTextField { NSTextField(labelWithString: s) }

    /// Shortcut recorder plus a ✕ button that empties it.
    private func button(_ id: UInt32) -> NSView {
        let b = ShortcutButton(id)
        b.onChange = { [weak self] started in
            guard let self else { return }
            self.onRecording(started)
            if !started { self.buttons.forEach { $0.refresh() }; self.onShortcutsChanged() }
        }
        let clear = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove shortcut")!,
                             target: self, action: #selector(clearShortcut(_:)))
        clear.isBordered = false
        clear.contentTintColor = .tertiaryLabelColor
        clear.toolTip = "Remove shortcut"
        clear.tag = Int(id)
        b.clearButton = clear
        b.refresh()
        buttons.append(b)
        let row = NSStackView(views: [b, clear])
        row.spacing = 4
        row.detachesHiddenViews = false // keep columns aligned when ✕ is hidden
        return row
    }

    @objc private func clearShortcut(_ sender: NSButton) {
        let id = UInt32(sender.tag)
        if ShortcutButton.recording?.actionID == id { ShortcutButton.recording?.stop() }
        Prefs.set(id, nil)
        buttons.forEach { $0.refresh() }
        onShortcutsChanged()
    }

    @objc private func resetDefaults() {
        ShortcutButton.recording?.stop()
        Prefs.resetAll()
        buttons.forEach { $0.refresh() }
        onShortcutsChanged()
    }

    @objc private func toggleLogin(_ sender: NSButton) {
        App.setLaunchAtLogin(sender.state == .on)
        sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleSwipe(_ sender: NSButton) {
        (NSApp.delegate as? App)?.setInstantSwipe(sender.state == .on)
    }

    @objc private func toggleReverse(_ sender: NSButton) { Prefs.reverseSwipe = sender.state == .on }

    @objc private func toggleIndicator(_ sender: NSButton) { Prefs.showIndicator = sender.state == .on }

    @objc private func changeMenuBar(_ sender: NSPopUpButton) {
        Prefs.menuBarStyle = sender.indexOfSelectedItem
        (NSApp.delegate as? App)?.updateTitle()
    }

    @objc private func openSystemShortcuts() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
    }

    func windowWillClose(_ notification: Notification) {
        ShortcutButton.recording?.stop()
        onClose()
    }
}

// MARK: - App / menu bar

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let hotKeys = HotKeys()
    private let switcher = Switcher()
    private let swipes = SwipeInterceptor()
    private let indicator = Indicator()
    private var settings: SettingsController?
    private var signalSources: [DispatchSourceSignal] = []
    private var clickMonitor: Any?
    private var axTimer: Timer?

    func applicationWillTerminate(_ n: Notification) { SystemShortcuts.restore() }

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        hotKeys.handler = { [weak self] id in self?.perform(id) }
        // Give macOS its desktop shortcuts back even when killed (pkill / logout).
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }
        hotKeys.registerFromPrefs()
        switcher.onMove = { [weak self] d, target in
            if Prefs.showIndicator { self?.indicator.show(d, target: target) }
        }
        updateTitle()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateTitle), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        // With several monitors the number follows the one you're working on: refresh when
        // focus moves (app switch, or a click on another monitor). Only clicks wake us, not mouse moves.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateTitle), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateTitle), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard NSScreen.screens.count > 1, Prefs.menuBarStyle != 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self?.updateTitle() }
        }

        swipes.onSwipe = { [weak self] next in
            self?.switcher.step(next != Prefs.reverseSwipe ? 1 : -1)
        }
        swipes.setEnabled(Prefs.instantSwipe)

        if !AXIsProcessTrusted() {
            promptAccessibility()
            waitForAccessibility()
        }
    }

    /// Swipe catching can only start once Accessibility is granted. Watch for the grant
    /// (system notification, plus a slow check that stops as soon as it's granted).
    private func waitForAccessibility() {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.accessibilityMaybeGranted() }
        }
        axTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.accessibilityMaybeGranted()
        }
    }

    private func accessibilityMaybeGranted() {
        guard AXIsProcessTrusted() else { return }
        axTimer?.invalidate(); axTimer = nil
        if Prefs.instantSwipe && !swipes.isActive { swipes.setEnabled(true) }
    }

    func setInstantSwipe(_ on: Bool) {
        Prefs.instantSwipe = on
        swipes.setEnabled(on)
    }

    private func perform(_ id: UInt32) {
        guard AXIsProcessTrusted() else { promptAccessibility(); return }
        accessibilityMaybeGranted()
        switch id {
        case Prefs.prevID: switcher.step(-1)
        case Prefs.nextID: switcher.step(1)
        default: switcher.goTo(desktop: Int(id))
        }
    }

    @objc private func spaceChanged() {
        indicator.spaceChanged()
        // Leaving a full-screen app: macOS removes its space only after the switch back
        // finishes, so the first refresh can still show it. Check again once it's gone.
        for delay in [0.6, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.updateTitle() }
        }
    }

    @objc func updateTitle() {
        if Prefs.menuBarStyle == 1 {
            // Numbers of the monitor you're working on; the current desktop bright, the rest dimmed.
            let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            let out = Spaces.target().map { Spaces.numbers($0, font: font) } ?? NSMutableAttributedString()
            item.button?.attributedTitle = out.length == 0 ? NSAttributedString(string: "–") : out
            return
        }
        if Prefs.menuBarStyle == 0 {
            // One group of dots per monitor, left to right, e.g. "●○○  ○●"
            let groups = Spaces.displaysLeftToRight().map { Spaces.dots($0) }
            item.button?.attributedTitle = NSAttributedString(
                string: groups.isEmpty ? "–" : groups.joined(separator: "   "),
                attributes: [.font: NSFont.systemFont(ofSize: 11), .kern: 1.5, .baselineOffset: 0.5])
            return
        }
        item.button?.attributedTitle = NSAttributedString(string: "")
        guard let d = Spaces.target() else { item.button?.title = "–"; return }
        if let i = d.desktops.firstIndex(of: d.current) { item.button?.title = "\(i + 1)" }
        else { item.button?.title = "◻︎" } // fullscreen app
    }

    // Menu is rebuilt only when opened.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let d = Spaces.target()
        for (i, idx) in (d?.desktops ?? []).enumerated() {
            let id = UInt32(i + 1)
            var title = "Desktop \(i + 1)"
            if id <= UInt32(Prefs.desktopSlots), let s = Prefs.shortcut(id) { title += "\t" + s.display }
            let mi = NSMenuItem(title: title, action: #selector(menuSwitch(_:)), keyEquivalent: "")
            mi.target = self; mi.tag = i + 1
            mi.state = idx == d?.current ? .on : .off
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        if !AXIsProcessTrusted() {
            let ax = NSMenuItem(title: "⚠︎ Grant Accessibility Access…", action: #selector(promptAccessibility), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
        }
        let s = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        s.target = self
        menu.addItem(s)
        if Prefs.instantSwipe { swipes.setEnabled(true) } // picks up a fresh Accessibility grant
        let sw = NSMenuItem(title: "Instant Trackpad Swipes", action: #selector(toggleSwipe), keyEquivalent: "")
        sw.target = self
        sw.state = Prefs.instantSwipe ? .on : .off
        menu.addItem(sw)
        let rev = NSMenuItem(title: "Reverse Swipe Direction", action: #selector(toggleReverse), keyEquivalent: "")
        rev.target = self
        rev.state = Prefs.reverseSwipe ? .on : .off
        rev.isEnabled = Prefs.instantSwipe
        menu.addItem(rev)
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit DocSpace", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func menuSwitch(_ sender: NSMenuItem) {
        // Let the menu close first so the switch isn't swallowed by menu tracking.
        DispatchQueue.main.async { self.perform(UInt32(sender.tag)) }
    }

    @objc private func openSettings() {
        if settings == nil {
            let c = SettingsController()
            c.onShortcutsChanged = { [weak self] in self?.hotKeys.registerFromPrefs() }
            c.onRecording = { [weak self] rec in if rec { self?.hotKeys.unregisterAll() } }
            c.onClose = { [weak self] in
                self?.hotKeys.registerFromPrefs()
                DispatchQueue.main.async { self?.settings = nil } // free the window
            }
            settings = c
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.showWindow(nil)
        settings?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func toggleSwipe() { setInstantSwipe(!Prefs.instantSwipe) }
    @objc private func toggleReverse() { Prefs.reverseSwipe.toggle() }

    @objc private func toggleLogin() { App.setLaunchAtLogin(SMAppService.mainApp.status != .enabled) }

    static func setLaunchAtLogin(_ on: Bool) {
        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
        catch {
            let a = NSAlert()
            a.messageText = "Couldn't change Launch at Login"
            a.informativeText = error.localizedDescription + "\n\nMove DocSpace to /Applications and try again."
            a.runModal()
        }
    }

    @objc private func promptAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
    }
}

// MARK: - Entry point

let args = CommandLine.arguments
if args.contains("--info") {
    for d in Spaces.displays() {
        let cur = d.desktops.firstIndex(of: d.current).map { "\($0 + 1)" } ?? "fullscreen"
        print("display \(d.id): \(d.desktops.count) desktops, \(d.all.count) spaces, current: \(cur)")
    }
    print("accessibility trusted: \(AXIsProcessTrusted()), macOS 27 path: \(Gesture.modern)")
    exit(0)
}
if let i = args.firstIndex(of: "--goto"), i + 1 < args.count, let n = Int(args[i + 1]) {
    Switcher().goTo(desktop: n)
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
