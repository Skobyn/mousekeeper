import AppKit
import Carbon
import Combine
import Security
import SwiftUI

/// The billing key lives in the macOS login keychain and nowhere else.
enum KeyStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.mousekeeper",
        kSecAttrAccount as String: "anthropic",
    ]

    static func read() -> String? {
        var item: AnyObject?
        let wanted = query.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(wanted as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ value: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        return SecItemAdd(query.merging([kSecValueData as String: Data(value.utf8)]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    static func delete() { SecItemDelete(query as CFDictionary) }
}

/// Step timings only; never screen contents or typed text.
func appendLog(_ line: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Mousekeeper.log")
    let data = Data("\(Date().formatted(.iso8601)) \(line)\n".utf8)
    if let handle = try? FileHandle(forWritingTo: url) {
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        try? handle.close()
    } else {
        try? data.write(to: url)
    }
}

@MainActor
final class BarModel: ObservableObject {
    @Published var prompt = ""
    @Published var replyText = ""
    @Published var handsOff = false
    @Published var speakResponses = false
    @Published var run: RunView?
    @Published var error: String?
    @Published var missingPermissions: [String] = []
    @Published private(set) var engine: Engine
    @Published var showSpend = false
    let ledger: SpendLedger

    let voice = VoiceController()
    /// Set by the app delegate: hands focus back to the app underneath and returns the bar's display.
    var prepareForRun: () -> CGDirectDisplayID = { CGMainDisplayID() }
    var beforeInput: (CGPoint?) -> Void = { _ in }
    var afterInput: () -> Void = {}

    private var agent: Agent?
    private var mouseMonitor: Any?
    private var humanTravel: CGFloat = 0
    private var humanMovedAt = Date.distantPast
    private var recordedUSD = 0.0

    var isActive: Bool { run?.phase.isActive ?? false }

    init(ledger: SpendLedger? = nil) {
        self.ledger = ledger ?? SpendLedger()
        engine = UserDefaults.standard.string(forKey: "engine").flatMap(Engine.init) ?? .sonnet
    }

    // MARK: Model and key

    func choose(_ next: Engine) {
        guard !isActive else { return }
        if next == .sonnet, KeyStore.read() == nil, !askForKey() { return }
        engine = next
        UserDefaults.standard.set(next.rawValue, forKey: "engine")
        prepareEngine()
    }

    /// Starts Ollama early when a local model is chosen, so the first step does not wait for it.
    func prepareEngine() {
        if engine.isLocal { Task { try? await OllamaServer.shared.start() } }
    }

    /// Shows the key dialog. The key goes from the field straight to the keychain.
    @discardableResult func askForKey() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Anthropic API key"
        alert.informativeText = "Stored in your login keychain and sent only to Anthropic. Sonnet runs are billed to this key’s account. Create a key at platform.claude.com."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "Paste the key"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.window.level = .modalPanel
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        let entered = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entered.isEmpty else { error = "No key was entered."; return false }
        guard KeyStore.save(entered) else { error = "The keychain did not accept the key."; return false }
        error = nil
        return true
    }

    func forgetKey() { KeyStore.delete() }

    // MARK: Spend

    var chip: String { engine.isLocal ? "Free" : "\(dollars(ledger.total(.day))) today" }

    /// The model reports a running total for the run; only what is new goes into the ledger.
    private func record(_ view: RunView) {
        guard let cost = view.costUSD, cost > recordedUSD else { return }
        let new = cost - recordedUSD
        recordedUSD = cost
        do { try ledger.add(new) } catch { self.error = "Could not save the spend record: \(error.localizedDescription)" }
    }

    // MARK: Running

    func submit() {
        let task = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, !isActive else { return }
        if voice.isListening { voice.stopListening() }
        voice.stopSpeaking()
        error = nil
        missingPermissions = MacComputer.missingPermissions
        guard missingPermissions.isEmpty else { return }
        // The key is read only for the model that needs it. The first run asks for it.
        if engine == .sonnet, KeyStore.read() == nil, !askForKey() { return }
        let brain: Brain
        do { brain = try makeBrain(engine, apiKey: engine == .sonnet ? KeyStore.read() : nil, system: agentPrompt) } catch {
            self.error = error.localizedDescription
            return
        }
        prompt = ""

        let computer = MacComputer(display: prepareForRun())
        computer.beforeInput = beforeInput
        computer.afterInput = afterInput
        let agent = Agent(brain: brain, computer: computer, asksBeforeCommit: !handsOff)
        recordedUSD = 0
        agent.onChange = { [weak self] in
            self?.record($0)
            self?.run = $0
        }
        agent.log = appendLog
        self.agent = agent
        run = agent.view
        appendLog("start \(engine.name) \(handsOff ? "hands-off" : "safe")")
        watchForHuman()
        Task {
            try? await Task.sleep(nanoseconds: 150_000_000)  // Let focus return to the app underneath.
            await agent.run(task)
            stopWatching()
            if speakResponses, case .done(let text) = agent.view.phase { voice.speak(text) }
            self.agent = nil
        }
    }

    func stop() { agent?.stop() }
    func resume() { humanTravel = 0; agent?.resume() }
    func approve(_ yes: Bool) { agent?.reply(yes ? "yes" : nil) }

    func sendReply() {
        let text = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        replyText = ""
        agent?.reply(text)
    }

    func clear() {
        run = nil
        error = nil
        missingPermissions = []
        voice.stopSpeaking()
    }

    /// Pauses as soon as the owner clearly takes the mouse. Our own events carry a tag.
    private func watchForHuman() {
        humanTravel = 0
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != MacComputer.eventTag else { return }
            let distance = hypot(event.deltaX, event.deltaY)
            Task { @MainActor in
                guard let self else { return }
                if Date().timeIntervalSince(self.humanMovedAt) > 0.7 { self.humanTravel = 0 }
                self.humanMovedAt = Date()
                self.humanTravel += distance
                if self.humanTravel > 120 { self.agent?.pause() }
            }
        }
    }

    private func stopWatching() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }
}

struct BarView: View {
    static let width: CGFloat = 860
    @ObservedObject var model: BarModel
    @ObservedObject var voice: VoiceController
    var onHide: () -> Void
    var onResize: (CGFloat) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                closeButton(onHide).help("Close. Reopen with ⌥Space, the menu-bar icon, or Spotlight")

                Button(action: { voice.toggleListening { model.prompt = $0 } }) {
                    Image(systemName: voice.isListening ? "mic.fill" : "mic")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(voice.isListening ? .white : .primary)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(voice.isListening ? Color.red : Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help(voice.isListening ? "Stop voice input" : "Start voice input")

                TextField("What should I do?", text: $model.prompt)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .onSubmit { model.submit() }

                spendChip
                engineMenu

                HStack(spacing: 2) {
                    modeButton("Safe", icon: "checkmark.shield.fill", selected: !model.handsOff, tint: .green) { model.handsOff = false }
                    modeButton("Hands-Off", icon: "bolt.fill", selected: model.handsOff, tint: .orange) { model.handsOff = true }
                }
                .padding(3)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .disabled(model.isActive)
                .help(model.handsOff
                    ? "Hands-Off: never asks, not even before sending or deleting"
                    : "Safe: asks only before sending, saving, deleting and similar steps")

                Button(action: { model.speakResponses.toggle() }) {
                    Image(systemName: model.speakResponses ? "speaker.wave.2.fill" : "speaker.slash")
                        .font(.system(size: 13))
                        .foregroundStyle(model.speakResponses ? Color.accentColor : .secondary)
                        .frame(width: 24, height: 28)
                }
                .buttonStyle(.plain)
                .help(model.speakResponses ? "Spoken replies on" : "Spoken replies off")

                if model.isActive {
                    circleButton("stop.fill", .red) { model.stop() }.help("Stop (⌥Esc)")
                } else {
                    let empty = model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    circleButton("arrow.up", empty ? .secondary.opacity(0.4) : .accentColor) { model.submit() }
                        .disabled(empty)
                        .help("Run (Return)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            if let message = voice.voiceError ?? model.error {
                HStack(alignment: .top, spacing: 6) {
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    closeButton { voice.voiceError = nil; model.error = nil }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            if model.showSpend { spendCard }
            if !model.missingPermissions.isEmpty { permissionCard }
            if let run = model.run { drawer(run) }
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { onResize(geo.size.height) }
                .onChange(of: geo.size.height) { _, height in onResize(height) }
        })
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(model.handsOff ? Color.orange.opacity(0.45) : Color.primary.opacity(0.14), lineWidth: 1))
        .onExitCommand { onHide() }
    }

    private var engineMenu: some View {
        Menu {
            ForEach(Engine.allCases) { engine in
                Button { model.choose(engine) } label: {
                    Text("\(model.engine == engine ? "✓ " : "")\(engine.menuTitle)")
                }
            }
            Divider()
            Button("Set API Key…") { model.askForKey() }
            Button("Forget API Key") { model.forgetKey() }
        } label: {
            Text(model.engine.name).font(.system(size: 11, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.isActive)
        .help(model.engine.isLocal ? "Free, runs on this Mac" : "Billed per use to your API key")
    }

    private var spendChip: some View {
        Button { model.showSpend.toggle() } label: {
            Text(model.chip).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(model.showSpend ? 0.16 : 0.08)))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Spend details")
    }

    private var spendCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().opacity(0.35)
            HStack(alignment: .top, spacing: 28) {
                if let cost = model.run?.costUSD { amount(model.isActive ? "This run" : "Last run", cost) }
                amount("Today", model.ledger.total(.day))
                amount("This month", model.ledger.total(.month))
                Spacer()
                closeButton { model.showSpend = false }
            }
            Text(model.engine.isLocal
                ? "\(model.engine.name) is free, and screenshots stay on this Mac."
                : "\(model.engine.name) is billed per use to your API key.").font(.caption)
            Text("Amounts are Mousekeeper only, estimated at list prices\(countedSince).")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private var countedSince: String {
        guard let first = model.ledger.entries.first else { return "" }
        return ", counted since \(first.at.formatted(date: .abbreviated, time: .omitted))"
    }

    private func amount(_ title: String, _ usd: Double) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(dollars(usd)).font(.system(size: 15, weight: .semibold)).monospacedDigit()
        }
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Mousekeeper needs \(model.missingPermissions.joined(separator: " and ")) permission").font(.callout.weight(.medium))
            Text("Turn on Mousekeeper in each list, then quit and reopen it.").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(model.missingPermissions, id: \.self) { name in
                    Button("Open \(name)") { openPermission(name) }
                }
                Spacer()
                closeButton { model.missingPermissions = [] }
            }
            .controlSize(.small)
        }
        .card()
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private func openPermission(_ name: String) {
        // Asking also adds the app to the list, so there is something to switch on.
        if name == "Accessibility" {
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        } else {
            CGRequestScreenCaptureAccess()
        }
        let pane = name == "Accessibility" ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    private func drawer(_ run: RunView) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().opacity(0.35)
            HStack(spacing: 8) {
                badge(run.phase)
                if run.phase.isActive { Text(run.note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                Text(summary(run)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                if !run.phase.isActive { closeButton { model.clear() } }
            }
            switch run.phase {
            case .approval(let what):
                VStack(alignment: .leading, spacing: 6) {
                    Text(what).font(.callout.weight(.medium)).textSelection(.enabled)
                    HStack(spacing: 8) {
                        Button("Allow") { model.approve(true) }.buttonStyle(.borderedProminent).tint(.green)
                        Button("Don’t Allow") { model.approve(false) }.buttonStyle(.bordered)
                    }
                    .controlSize(.small)
                }
                .card()
            case .question(let question):
                VStack(alignment: .leading, spacing: 6) {
                    Text(question).font(.callout.weight(.medium))
                    HStack(spacing: 6) {
                        TextField("Type your answer…", text: $model.replyText).textFieldStyle(.roundedBorder).onSubmit { model.sendReply() }
                        Button("Reply") { model.sendReply() }.buttonStyle(.borderedProminent)
                    }
                    .controlSize(.small)
                }
                .card()
            case .paused:
                HStack {
                    Text("Paused because you moved the mouse.").font(.callout)
                    Spacer()
                    Button("Continue") { model.resume() }.buttonStyle(.borderedProminent).controlSize(.small)
                }
                .card()
            case .done(let text):
                ScrollView {
                    Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)
                .fixedSize(horizontal: false, vertical: text.count < 400)
            case .failed(let why):
                Text(why).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            case .working, .stopped: EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private func summary(_ run: RunView) -> String {
        var parts = ["\(run.steps) step\(run.steps == 1 ? "" : "s")"]
        if run.totalSeconds > 0 { parts.append(String(format: "%.0f s", run.totalSeconds)) }
        if let cost = run.costUSD { parts.append(dollars(cost)) }
        return parts.joined(separator: " • ")
    }

    private func modeButton(_ title: String, icon: String, selected: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .foregroundStyle(selected ? .white : .secondary)
            .background(Capsule().fill(selected ? tint : Color.clear))
        }
        .buttonStyle(.plain)
    }

    private func circleButton(_ icon: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                .frame(width: 30, height: 30).background(Circle().fill(color))
        }
        .buttonStyle(.plain)
    }

    private func closeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
    }

    private func badge(_ phase: RunView.Phase) -> some View {
        let (label, color): (String, Color) = switch phase {
        case .working: ("Working", .blue)
        case .paused: ("Paused", .orange)
        case .approval: ("Needs your OK", .orange)
        case .question: ("Question", .orange)
        case .done: ("Done", .green)
        case .failed: ("Failed", .red)
        case .stopped: ("Stopped", .secondary)
        }
        return HStack(spacing: 5) {
            if phase == .working { ProgressView().controlSize(.mini) } else { Circle().fill(color).frame(width: 7, height: 7) }
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.14)))
    }
}

private extension View {
    func card() -> some View {
        padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
    }
}

final class FloatingPanel: NSPanel {
    /// Off while focus is handed back, so the agent's typing cannot land in the bar.
    var acceptsKeys = true
    override var canBecomeKey: Bool { acceptsKeys }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: FloatingPanel!
    private let model = BarModel()
    private var hotKeys: [EventHotKeyRef?] = []
    private var previousApp: NSRunningApplication?
    private let menu = NSMenu()
    private var updates: AnyCancellable?
    private var neededOwner = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        NSApp.setActivationPolicy(.accessory)
        setupEditMenu()
        setupMenuBar()
        setupPanel()
        registerHotKeys()
        previousApp = NSWorkspace.shared.frontmostApplication
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { if app?.processIdentifier != getpid() { self?.previousApp = app } }
        }
        model.prepareForRun = { [weak self] in
            self?.releaseFocus()
            let screen = self?.panel.screen ?? NSScreen.main
            return screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID()
        }
        model.beforeInput = { [weak self] point in self?.stepAside(for: point) }
        model.afterInput = { [weak self] in self?.panel.ignoresMouseEvents = false }
        updates = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatusItem() }
        }
        showPanel()
    }

    /// Opening the app again (Spotlight, Finder, Dock) brings the bar back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showPanel()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.stop()
        OllamaServer.shared.stop()
    }

    // MARK: Staying out of the agent's way

    /// Gives keyboard focus back to the app the owner was in.
    private func releaseFocus() {
        panel.acceptsKeys = false
        if panel.isKeyWindow {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        if NSApp.isActive { previousApp?.activate() }
        panel.acceptsKeys = true
    }

    private func stepAside(for point: CGPoint?) {
        if panel.isKeyWindow || NSApp.isActive {
            releaseFocus()
            usleep(80_000)
        }
        guard let point, let main = NSScreen.screens.first else { return }
        // Event coordinates run down from the top of the first screen; window frames run up.
        if panel.frame.contains(CGPoint(x: point.x, y: main.frame.maxY - point.y)) { panel.ignoresMouseEvents = true }
    }

    // MARK: Setup

    /// An accessory app has no menu bar, but Cmd+V and friends in text fields still need these items.
    private func setupEditMenu() {
        let edit = NSMenu(title: "Edit")
        for (title, action, letter) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                                        ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: letter)
        }
        let main = NSMenu(), item = NSMenuItem()
        item.submenu = edit
        main.addItem(item)
        NSApp.mainMenu = main
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "computermouse.fill", accessibilityDescription: "Mousekeeper")
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem.button?.toolTip = "Click to show or hide Mousekeeper. Right-click for Stop and Quit."
        menu.addItem(NSMenuItem(title: "Show or Hide Mousekeeper (⌥Space)", action: #selector(togglePanel), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Stop Task (⌥Esc)", action: #selector(stopTask), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Mousekeeper", action: #selector(quitApp), keyEquivalent: "q"))
    }

    /// Spend and run state stay visible in the menu bar while the bar is closed.
    private func updateStatusItem() {
        let needsOwner: Bool, symbol: String
        switch model.run?.phase {
        case .approval, .question: (needsOwner, symbol) = (true, "exclamationmark.circle.fill")
        case .paused: (needsOwner, symbol) = (true, "pause.circle.fill")
        case .working: (needsOwner, symbol) = (false, "play.circle.fill")
        default: (needsOwner, symbol) = (false, "computermouse.fill")
        }
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Mousekeeper")
        let today = model.ledger.total(.day)
        statusItem.button?.title = today > 0 ? " \(dollars(today))" : ""
        // A closed bar comes back when the run is waiting, or it would wait forever unseen.
        if needsOwner, !neededOwner, !panel.isVisible { panel.orderFrontRegardless() }
        neededOwner = needsOwner
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePanel()
        }
    }

    private func setupPanel() {
        let hosting = NSHostingView(rootView: BarView(
            model: model, voice: model.voice,
            onHide: { [weak self] in self?.hidePanel() },
            onResize: { [weak self] height in self?.resizePanel(height: height) }))
        panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: BarView.width, height: 64),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.contentView = hosting
    }

    private func resizePanel(height: CGFloat) {
        guard let panel, height > 20 else { return }
        var frame = panel.frame
        let target = ceil(height)
        guard abs(frame.height - target) > 0.5 else { return }
        frame.origin.y = frame.maxY - target
        frame.size.height = target
        panel.setFrame(frame, display: true, animate: false)
    }

    private func positionPanel() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = panel.contentView?.fittingSize ?? NSSize(width: BarView.width, height: 64)
        let area = screen.visibleFrame
        panel.setFrame(NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height - 90, width: size.width, height: size.height), display: true)
    }

    // MARK: Commands

    @objc func togglePanel() { panel.isVisible ? hidePanel() : showPanel() }

    func showPanel() {
        positionPanel()
        // The panel takes keys without activating, so the app underneath stays frontmost.
        panel.makeKeyAndOrderFront(nil)
        model.prepareEngine()
        model.objectWillChange.send()  // "Today" may have rolled over.
    }

    func hidePanel() { panel.orderOut(nil) }

    @objc func stopTask() { model.stop() }
    @objc private func quitApp() { NSApp.terminate(nil) }

    private func registerHotKeys() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
            guard let userData else { return noErr }
            var pressed = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            let id = pressed.id
            Task { @MainActor in id == 2 ? delegate.stopTask() : delegate.togglePanel() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), nil)
        for (id, code) in [(UInt32(1), kVK_Space), (UInt32(2), kVK_Escape)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(code), UInt32(optionKey), EventHotKeyID(signature: OSType(0x4D4F5553), id: id),
                                GetApplicationEventTarget(), 0, &ref)
            hotKeys.append(ref)
        }
    }
}

@main
struct Mousekeeper {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
