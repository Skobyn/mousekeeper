import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit
import Vision

/// A screenshot at exactly the size the model sees, so its coordinates need no guessing.
struct Shot {
    let image: CGImage
    var width: Int { image.width }
    var height: Int { image.height }

    func jpeg() -> Data {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) ?? Data()
    }

    private var gray: [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    /// True when more changed than a blinking text cursor or a clock digit.
    func differs(from other: Shot) -> Bool {
        guard width == other.width, height == other.height else { return true }
        let a = gray, b = other.gray
        var changed = 0
        for i in stride(from: 0, to: a.count, by: 3) where abs(Int(a[i]) - Int(b[i])) > 24 {
            changed += 1
            if changed > 60 { return true }
        }
        return false
    }
}

/// Largest size with the same shape that the model takes without resizing it again. An image costs
/// one token per 28x28 tile; 2800 tiles keeps steps quick and stays under the model's own limit.
func modelSize(width: Int, height: Int, maxEdge: Int = 1988, maxTiles: Int = 2800) -> (Int, Int) {
    func tiles(_ v: Int) -> Int { (v + 27) / 28 }
    func fits(_ w: Int, _ h: Int) -> Bool { max(w, h) <= maxEdge && tiles(w) * tiles(h) <= maxTiles }
    var w = width, h = height
    while !fits(w, h) {
        w -= 1
        h = max(1, Int((Double(w) * Double(height) / Double(width)).rounded()))
    }
    return (w, h)
}

enum Action {
    case click(CGPoint, right: Bool, count: Int)
    case drag(CGPoint, CGPoint)
    case scroll(CGPoint, dx: Int, dy: Int)
    case type(String)
    case key(String)
    case openApp(String)
    case wait(Int)

    init(json: [String: Any]) throws {
        func number(_ key: String) throws -> Double {
            guard let v = (json[key] as? NSNumber)?.doubleValue, v.isFinite else { throw BrainError("missing number “\(key)”") }
            return v
        }
        func string(_ key: String) throws -> String {
            guard let v = json[key] as? String, !v.isEmpty else { throw BrainError("missing text “\(key)”") }
            return v
        }
        func point(_ x: String = "x", _ y: String = "y") throws -> CGPoint { CGPoint(x: try number(x), y: try number(y)) }
        func int(_ key: String) -> Int { max(-100, min(100, Int((json[key] as? NSNumber)?.doubleValue ?? 0))) }
        switch json["do"] as? String {
        case "click": self = .click(try point(), right: false, count: 1)
        case "double_click": self = .click(try point(), right: false, count: 2)
        case "triple_click": self = .click(try point(), right: false, count: 3)
        case "right_click": self = .click(try point(), right: true, count: 1)
        case "drag": self = .drag(try point(), try point("x2", "y2"))
        case "scroll": self = .scroll(try point(), dx: int("dx"), dy: int("dy"))
        case "type":
            // Return and Tab are pressed as keys. Other control characters could act as keys unseen.
            let text = try string("text").replacingOccurrences(of: "\r\n", with: "\n")
            guard !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t" }) else {
                throw BrainError("“text” has a control character. Use a key action instead")
            }
            self = .type(text)
        case "key": self = .key(try string("keys"))
        case "open_app": self = .openApp(try string("name"))
        case "wait": self = .wait(max(100, min(5000, Int(try number("ms")))))
        case let other: throw BrainError("unknown action “\(other ?? "none")”")
        }
    }

    /// Points that must lie on the screenshot.
    var points: [CGPoint] {
        switch self {
        case .click(let p, _, _), .scroll(let p, _, _): return [p]
        case .drag(let a, let b): return [a, b]
        default: return []
        }
    }
}

/// What the agent loop needs from a screen. Points are in screenshot pixels.
@MainActor protocol Computer: AnyObject {
    func capture() async throws -> Shot
    func perform(_ action: Action) async throws
    /// Name of the control at a point, or the text drawn there.
    func label(at point: CGPoint, in shot: Shot) async -> String?
    /// Whether typing now goes into a text field.
    func typingIntoText() -> Bool
    /// Whether Return would send a message in the current app.
    func returnSends() -> Bool
    /// Whether the current app runs commands or scripts, such as Terminal, or cannot be told.
    func runsCommands() -> Bool
}

/// Text drawn at a point, read on this Mac.
func drawnText(at point: CGPoint, in shot: Shot) -> String? {
    let crop = CGRect(x: point.x - 130, y: point.y - 30, width: 260, height: 60)
        .intersection(CGRect(x: 0, y: 0, width: shot.width, height: shot.height)).integral
    guard !crop.isEmpty, let image = shot.image.cropping(to: crop) else { return nil }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: image).perform([request])
    let x = (point.x - crop.minX) / crop.width, y = 1 - (point.y - crop.minY) / crop.height
    return request.results?.first { $0.boundingBox.insetBy(dx: -0.06, dy: -0.12).contains(CGPoint(x: x, y: y)) }?
        .topCandidates(1).first?.string
}

/// The real Mac: ScreenCaptureKit for pictures, synthetic events for input, Accessibility for names.
@MainActor final class MacComputer: Computer {
    /// Marks our own events so a person moving the mouse can be told apart.
    static let eventTag: Int64 = 0x4D4F5553
    /// Lets the bar get out of the way of a click at this screen point, and give up keyboard focus.
    var beforeInput: (CGPoint?) -> Void = { _ in }
    var afterInput: () -> Void = {}

    private var display: CGDirectDisplayID
    private var filters: [CGDirectDisplayID: SCContentFilter] = [:]
    private var shotSize = CGSize(width: 1, height: 1)
    private let source: CGEventSource? = {
        let s = CGEventSource(stateID: .hidSystemState)
        s?.userData = MacComputer.eventTag
        s?.localEventsSuppressionInterval = 0
        return s
    }()

    init(display: CGDirectDisplayID) { self.display = display }

    static var missingPermissions: [String] {
        var missing: [String] = []
        if !AXIsProcessTrusted() { missing.append("Accessibility") }
        if !CGPreflightScreenCaptureAccess() { missing.append("Screen Recording") }
        return missing
    }

    // MARK: Seeing

    func capture() async throws -> Shot {
        followFrontWindow()
        let bounds = CGDisplayBounds(display)
        let (w, h) = modelSize(width: Int(bounds.width), height: Int(bounds.height))
        if filters[display] == nil {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let me = content.applications.filter { $0.processID == getpid() }
            for d in content.displays { filters[d.displayID] = SCContentFilter(display: d, excludingApplications: me, exceptingWindows: []) }
        }
        guard let filter = filters[display] else { throw BrainError("Cannot see the screen. It may be locked or asleep.") }
        let config = SCStreamConfiguration()
        config.width = w
        config.height = h
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        shotSize = CGSize(width: image.width, height: image.height)
        return Shot(image: image)
    }

    /// Look at whichever display holds the active window.
    private func followFrontWindow() {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return }
        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier
            && window[kCGWindowLayer as String] as? Int == 0 {
            guard let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict), rect.width > 80, rect.height > 80 else { continue }
            var id: CGDirectDisplayID = 0, count: UInt32 = 0
            CGGetDisplaysWithPoint(CGPoint(x: rect.midX, y: rect.midY), 1, &id, &count)
            if count > 0 { display = id }
            return
        }
    }

    private func screenPoint(_ p: CGPoint) -> CGPoint {
        let b = CGDisplayBounds(display)
        return CGPoint(x: b.minX + (p.x + 0.5) * b.width / shotSize.width, y: b.minY + (p.y + 0.5) * b.height / shotSize.height)
    }

    // MARK: Names

    private static let ax: AXUIElement = {
        let e = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(e, 0.2)  // Some apps never answer; do not wait for them.
        return e
    }()

    private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    func label(at point: CGPoint, in shot: Shot) async -> String? {
        let p = screenPoint(point)
        var element: AXUIElement?
        if AXUIElementCopyElementAtPosition(Self.ax, Float(p.x), Float(p.y), &element) == .success, let element {
            AXUIElementSetMessagingTimeout(element, 0.2)
            for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute] {
                if let text = attribute(element, name) as? String, !text.isEmpty { return String(text.prefix(80)) }
            }
        }
        return await Task.detached { drawnText(at: point, in: shot) }.value
    }

    func typingIntoText() -> Bool {
        guard let focused = attribute(Self.ax, kAXFocusedUIElementAttribute) else { return false }
        let role = attribute(focused as! AXUIElement, kAXRoleAttribute) as? String
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"].contains(role ?? "")
    }

    func returnSends() -> Bool {
        let chat = ["teams", "slack", "messages", "mobilesms", "whatsapp", "discord", "telegram", "zoom", "signal"]
        let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() ?? ""
        return chat.contains { id.contains($0) }
    }

    func runsCommands() -> Bool {
        let apps = ["terminal", "iterm", "warp", "ghostty", "kitty", "alacritty", "wezterm", "hyper", "scripteditor", "automator",
                    // Code editors have a terminal built in.
                    "vscode", "vscodium", "todesktop", "windsurf", "dev.zed", "jetbrains", "android.studio", "dt.xcode"]
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() else { return true }
        return apps.contains { id.contains($0) }
    }

    // MARK: Acting

    func perform(_ action: Action) async throws {
        defer { afterInput() }
        switch action {
        case .click(let p, let right, let count):
            let at = screenPoint(p)
            beforeInput(at)
            try await pause(25)
            mouse(.mouseMoved, at, .left)
            try await pause(15)
            let button: CGMouseButton = right ? .right : .left
            for n in 1...count {
                mouse(right ? .rightMouseDown : .leftMouseDown, at, button, clicks: n)
                usleep(12_000)  // Not cancellable, so a button can never be left held down.
                mouse(right ? .rightMouseUp : .leftMouseUp, at, button, clicks: n)
                usleep(12_000)
            }
            try await pause(60)
        case .drag(let from, let to):
            let a = screenPoint(from), b = screenPoint(to)
            beforeInput(a)
            mouse(.mouseMoved, a, .left)
            usleep(20_000)
            mouse(.leftMouseDown, a, .left)
            for i in 1...12 {
                let t = CGFloat(i) / 12
                mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), .left)
                usleep(12_000)
            }
            mouse(.leftMouseUp, b, .left)
        case .scroll(let p, let dx, let dy):
            let at = screenPoint(p)
            beforeInput(at)
            mouse(.mouseMoved, at, .left)
            try await pause(20)
            let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
            event?.post(tap: .cghidEventTap)
        case .type(let text):
            beforeInput(nil)
            try await type(text)
        case .key(let keys):
            let (code, flags) = try parseKeys(keys)
            beforeInput(nil)
            press(code, flags)
            try await pause(40)
        case .openApp(let name):
            beforeInput(nil)
            try await open(name)
        case .wait(let ms):
            try await pause(ms)
        }
    }

    private func pause(_ ms: Int) async throws { try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }

    private func mouse(_ type: CGEventType, _ at: CGPoint, _ button: CGMouseButton, clicks: Int = 1) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: button)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        event?.post(tap: .cghidEventTap)
    }

    private func press(_ code: CGKeyCode, _ flags: CGEventFlags) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
            usleep(8_000)
        }
    }

    private func type(_ text: String) async throws {
        for (i, line) in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { press(CGKeyCode(kVK_Return), []) }
            for (j, part) in line.split(separator: "\t", omittingEmptySubsequences: false).enumerated() {
                if j > 0 { press(CGKeyCode(kVK_Tab), []) }
                var rest = Substring(part)
                while !rest.isEmpty {
                    try Task.checkCancellation()
                    let units = Array(String(rest.prefix(8)).utf16)
                    rest = rest.dropFirst(8)
                    for down in [true, false] {
                        let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                        event?.flags = []
                        event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                        event?.post(tap: .cghidEventTap)
                    }
                    try await pause(6)
                }
            }
        }
    }

    private func open(_ name: String) async throws {
        guard let url = Self.findApp(name) else { throw BrainError("No app called “\(name)” is installed.") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        for _ in 0..<40 where !app.isActive { try await pause(50) }
        filters = [:]
    }

    static func findApp(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular && $0.localizedName?.lowercased() == wanted }) { return running.bundleURL }
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                       NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        let apps = folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".app") }
                .map { URL(fileURLWithPath: folder).appendingPathComponent($0) }
        }
        func title(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        return apps.first { title($0) == wanted } ?? apps.first { title($0).contains(wanted) }
    }
}

// MARK: Keys

private let keyCodes: [String: Int] = [
    "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "escape": kVK_Escape, "esc": kVK_Escape,
    "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
    "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
    "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
    "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
    "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
    "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
    "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
    "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
    "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
    "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
    "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
    "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, ";": kVK_ANSI_Semicolon,
    "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
]
private let modifiers: [String: CGEventFlags] = [
    "cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "ctrl": .maskControl, "control": .maskControl,
    "alt": .maskAlternate, "opt": .maskAlternate, "option": .maskAlternate,
]

func parseKeys(_ keys: String) throws -> (CGKeyCode, CGEventFlags) {
    var flags: CGEventFlags = []
    var code: Int?
    for part in keys.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
        if let m = modifiers[part] { flags.insert(m) } else if let k = keyCodes[part], code == nil { code = k } else {
            throw BrainError("unknown key “\(part)” in “\(keys)”")
        }
    }
    guard let code else { throw BrainError("no key in “\(keys)”") }
    return (CGKeyCode(code), flags)
}
