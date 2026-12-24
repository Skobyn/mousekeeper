import AppKit
import Carbon
import Combine
import Security
import SwiftUI

/// A secret in the macOS login keychain, and nowhere else.
struct KeyStore {
    static let billing = KeyStore(name: "anthropic")
    /// What AI agents must present to connect.
    static let agentToken = KeyStore(name: "mcp-token")
    /// What the owner's phone makes its codes from.
    static let phoneSeed = KeyStore(name: "phone-seed")
    /// The owner's Telegram bot and account, for approvals on their phone.
    static let phoneBot = KeyStore(name: "phone-bot")

    let name: String
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.mousekeeper",
         kSecAttrAccount as String: name]
    }

    /// Whether there is an item, readable or not. Never asks for the password.
    var isStored: Bool { SecItemCopyMatching(query as CFDictionary, nil) != errSecItemNotFound }

    func read() -> String? {
        var item: AnyObject?
        let wanted = query.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(wanted as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ value: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        return SecItemAdd(query.merging([kSecValueData as String: Data(value.utf8)]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    func delete() { SecItemDelete(query as CFDictionary) }

    /// Saves unless the keychain is locked. Then macOS would ask for the password, with nobody there
    /// to type it and the question covering the screen a task needs.
    func saveQuietly(_ value: String) {
        var status: SecKeychainStatus = 0
        guard SecKeychainGetStatus(nil, &status) == errSecSuccess, status & kSecUnlockStateStatus != 0 else { return }
        _ = save(value)
    }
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
final class BarModel: ObservableObject, TaskHost {
    @Published var prompt = ""
    @Published var replyText = ""
    @Published var handsOff = false
    @Published var speakResponses = false
    @Published var run: RunView?
    @Published var error: String?
    @Published var missingPermissions: [String] = []
    @Published private(set) var engine: Engine
    @Published var showSpend = false
    /// The tasks shown in the bar, when an AI agent asked for them rather than the owner.
    @Published private(set) var agentTasks: [String] = []
    let ledger: SpendLedger

    enum PhoneSetup: Equatable { case token, checking, scan(bot: String, link: String) }
    /// Not nil while the owner is connecting their phone.
    @Published var phoneSetup: PhoneSetup?
    @Published private(set) var phone: PhoneApprovals?
    /// A connection that is waiting for the owner to let it give tasks.
    @Published private(set) var visitor: (visit: Visit, task: String)?
    private var pairing: Task<Void, Never>?
    private var phoneAsk: (phase: RunView.Phase, id: String)?
    private var visitAsk: String?

    let voice = VoiceController()
    /// Set by the app delegate: hands focus back to the app underneath and returns the bar's display.
    var prepareForRun: () -> CGDirectDisplayID = { CGMainDisplayID() }
    var beforeInput: (CGPoint?) -> Void = { _ in }
    var afterInput: () -> Void = {}
    /// Set by the app delegate: shows the bar, so a task from an agent never runs unseen.
    var showBar: () -> Void = {}

    private var list: TaskList?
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
        if next == .sonnet, KeyStore.billing.read() == nil, !askForKey() { return }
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
        guard KeyStore.billing.save(entered) else { error = "The keychain did not accept the key."; return false }
        error = nil
        return true
    }

    func forgetKey() { KeyStore.billing.delete() }

    /// The key is read only for the model that needs it.
    private func startBrain() throws -> Brain {
        try makeBrain(engine, apiKey: engine == .sonnet ? KeyStore.billing.read() : nil, system: agentPrompt)
    }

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
        error = nil
        missingPermissions = MacComputer.missingPermissions
        guard missingPermissions.isEmpty else { return }
        // The first run asks for the key.
        if engine == .sonnet, KeyStore.billing.read() == nil, !askForKey() { return }
        do {
            try begin([task], safe: !handsOff)
            prompt = ""
            agentTasks = []
        } catch { self.error = error.localizedDescription }
    }

    // MARK: Tasks from AI agents

    /// Always starts Safe, whatever the bar is set to: Hands-Off is the owner's choice for their own
    /// tasks. A plan can be allowed as a whole, but only by the owner, in the bar.
    func startTasks(_ tasks: [String], showsPlan: Bool, onChange: @escaping (RunView) -> Void) throws {
        guard !isActive else { throw BrainError("Mousekeeper is busy with another task. Try again when it has finished.") }
        let missing = MacComputer.missingPermissions
        guard missing.isEmpty else {
            missingPermissions = missing
            showBar()
            throw BrainError("Mousekeeper needs \(missing.joined(separator: " and ")) permission. The owner must turn it on in System Settings, then reopen Mousekeeper.")
        }
        error = nil
        missingPermissions = []
        showBar()
        try begin(tasks, safe: true, showsPlan: showsPlan, onChange: onChange)
        agentTasks = tasks
    }

    func answerTask(_ text: String) { list?.replyFromAgent(text) }
    func stopTask() { stop() }

    /// Set by the app delegate.
    var phoneCodes: PhoneCodes?
    var planBlocker: String? { screenBlocker.map { $0 + " The code was not used." } }
    private var screenBlocker: String? {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        guard locked || CGDisplayIsAsleep(CGMainDisplayID()) != 0 else { return nil }
        return "The Mac's screen is locked or asleep, so nothing can run. It must be unlocked first."
    }
    func allowPlan() {
        appendLog("plan allowed with a phone code")
        decide(.allowAll)
    }

    // MARK: The owner's phone

    var asksOnPhone: Bool { phone != nil }

    /// Whether results and questions from agents' tasks also go to the phone. Off until the owner turns it on.
    static let phoneUpdates = "phoneUpdates"
    var sendsUpdates: Bool { asksOnPhone && UserDefaults.standard.bool(forKey: Self.phoneUpdates) }

    /// Reads the saved setup. False when there is one that cannot be used, so that agents are not let
    /// in without the questions the owner asked for.
    func loadPhone() -> Bool {
        guard KeyStore.phoneBot.isStored else { return true }
        guard let found = KeyStore.phoneBot.read().flatMap({ PhoneApprovals(record: $0) }) else {
            error = "The keychain did not give the setup for phone approvals, so AI agents are off. Reopen Mousekeeper and allow it, or set up phone approvals again."
            return false
        }
        use(found)
        return true
    }

    private func use(_ next: PhoneApprovals) {
        next.blocker = { [weak self] in self?.screenBlocker }
        next.onProblem = { [weak self] in self?.error = $0 }
        phone = next
    }

    func forgetPhone() {
        phone?.closeAll("Phone approvals were turned off.")
        UserDefaults.standard.set(false, forKey: Self.phoneUpdates)
        phone = nil
        phoneAsk = nil
        visitAsk = nil  // A waiting connection can still be answered in the bar.
        KeyStore.phoneBot.delete()
    }

    func cancelPhoneSetup() {
        pairing?.cancel()
        pairing = nil
        phoneSetup = nil
    }

    /// Checks the bot's token, then waits for the owner to press Start on their phone.
    func connectPhone(_ entered: String) {
        let token = entered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TelegramBot.isToken(token) else { error = "That is not a bot token. Copy the whole line BotFather gave you, like 1234567890:ABC…"; return }
        error = nil
        phoneSetup = .checking
        pairing = Task {
            let bot = TelegramBot(token: token), code = PhoneApprovals.randomCode()
            let limit = Task { [weak self] in
                try await Task.sleep(nanoseconds: 600_000_000_000)
                self?.cancelPhoneSetup()
                self?.error = "Nobody pressed Start within 10 minutes. Try again."
            }
            defer { limit.cancel() }
            do {
                guard let name = (try await bot.call("getMe") as? [String: Any])?["username"] as? String else { throw TelegramBot.Failure.unreachable }
                phoneSetup = .scan(bot: name, link: "https://t.me/\(name)?start=\(code)")
                let next = PhoneApprovals(bot: bot, owner: try await bot.pair(code: code))
                guard !Task.isCancelled else { return }
                guard KeyStore.phoneBot.save(next.record) else { throw BrainError("The keychain did not accept the setup.") }
                use(next)
                phoneSetup = nil
                await next.tell("Connected. Mousekeeper will ask you here when it needs your OK.")
            } catch {
                guard !Task.isCancelled else { return }
                phoneSetup = .token
                switch error {
                case TelegramBot.Failure.refused(409, _): self.error = "Another program is using this bot. Make a new one for Mousekeeper."
                case TelegramBot.Failure.refused: self.error = "Telegram did not accept that token."
                case is BrainError: self.error = error.localizedDescription
                default: self.error = "Could not reach Telegram. Check the internet connection and try again."
                }
            }
        }
    }

    /// Asks on the phone when the run starts waiting, and takes the question back when it stops.
    private func tellPhone(_ view: RunView, _ tasks: [String]) {
        guard phoneAsk?.phase != view.phase else { return }
        if let asked = phoneAsk { phone?.close(asked.id, "Answered at the Mac, or no longer needed.") }
        phoneAsk = nil
        guard let phone else { return }
        typealias Choice = PhoneApprovals.Choice
        func answer(_ title: String, _ allows: Bool, _ act: @escaping (BarModel) -> Void) -> Choice {
            Choice(title: title, allows: allows) { [weak self] in
                appendLog("answered on the phone: \(title)")
                if let self { act(self) }
            }
        }
        let task = tasks.indices.contains(view.task - 1) ? tasks[view.task - 1] : ""
        switch view.phase {
        case .question(let question) where sendsUpdates && !agentTasks.isEmpty:
            phoneAsk = (view.phase, phone.ask(PhoneApprovals.questionText(question, task: task), []) { [weak self] text in
                appendLog("question answered on the phone")
                self?.list?.reply(text)
            })
        case .done, .failed:
            guard sendsUpdates, !agentTasks.isEmpty, let text = PhoneApprovals.endText(view.phase, tasks) else { return }
            phoneAsk = (view.phase, "")  // Nothing to answer; this only keeps it from being sent twice.
            Task { await phone.report(text) }
        case .plan(let list):
            phoneAsk = (view.phase, phone.ask(PhoneApprovals.planText(list), [
                answer("Allow All", true) { $0.decide(.allowAll) },
                answer("Start, but Ask Me", true) { $0.decide(.askAsNeeded) },
                answer("Don’t Run", false) { $0.decide(.refuse) }]))
        case .approval(let what):
            phoneAsk = (view.phase, phone.ask(PhoneApprovals.stepText(what, task: task), [
                answer("Allow", true) { $0.approve(true) },
                answer("Don’t Allow", false) { $0.approve(false) }]))
        default: break
        }
    }

    func greet(_ visit: Visit, task: String) {
        guard visitor == nil else { return }
        visit.state = .waiting
        visitor = (visit, task)
        showBar()
        visitAsk = phone?.ask(PhoneApprovals.visitText(task), [
            .init(title: "Allow", allows: true) { [weak self] in self?.answerVisitor(true) },
            .init(title: "Don’t Allow", allows: false) { [weak self] in self?.answerVisitor(false) }])
    }

    func answerVisitor(_ yes: Bool) {
        visitor?.visit.state = yes ? .allowed : .refused
        endVisit("Answered at the Mac.")
    }

    func leave(_ visit: Visit) { if visitor?.visit === visit { endVisit("Grok Bot disconnected.") } }

    private func endVisit(_ why: String) {
        visitor = nil
        if let visitAsk { phone?.close(visitAsk, why) }
        visitAsk = nil
    }

    private func begin(_ tasks: [String], safe: Bool, showsPlan: Bool = false, onChange: @escaping (RunView) -> Void = { _ in }) throws {
        if voice.isListening { voice.stopListening() }
        voice.stopSpeaking()
        // Started now, so that a model that cannot start is reported before the run begins.
        var first: Brain? = try startBrain()

        let list = TaskList(tasks, asks: safe, showsPlan: showsPlan) { [unowned self] asks in
            let brain = try first ?? startBrain()
            first = nil
            let computer = MacComputer(display: prepareForRun())
            computer.beforeInput = beforeInput
            computer.afterInput = afterInput
            let agent = Agent(brain: brain, computer: computer, asksBeforeCommit: asks)
            agent.log = appendLog
            try? await Task.sleep(nanoseconds: 150_000_000)  // Let focus return to the app underneath.
            return agent
        }
        recordedUSD = 0
        list.onChange = { [weak self] in
            self?.record($0)
            self?.run = $0
            self?.tellPhone($0, tasks)
            onChange($0)
        }
        self.list = list
        run = list.view
        tellPhone(list.view, tasks)
        appendLog("start \(engine.name) \(safe ? "safe" : "hands-off")")
        watchForHuman()
        Task {
            await list.run()
            guard self.list === list else { return }  // An agent may already have started the next task.
            stopWatching()
            if speakResponses, case .done(let text) = list.view.phase { voice.speak(text) }
            self.list = nil
        }
    }

    func stop() { list?.stop() }
    func resume() { humanTravel = 0; list?.resume() }
    func approve(_ yes: Bool) { humanTravel = 0; list?.reply(yes ? "yes" : nil) }
    func allowAll() { humanTravel = 0; list?.allowAll() }
    func decide(_ choice: TaskList.Answer) { humanTravel = 0; list?.decide(choice) }

    func sendReply() {
        let text = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        replyText = ""
        list?.reply(text)
    }

    func clear() {
        run = nil
        agentTasks = []
        error = nil
        missingPermissions = []
        voice.stopSpeaking()
    }

    /// Pauses as soon as the owner clearly takes the mouse. Our own events carry a tag.
    private func watchForHuman() {
        stopWatching()
        humanTravel = 0
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != MacComputer.eventTag else { return }
            let distance = hypot(event.deltaX, event.deltaY)
            Task { @MainActor in
                guard let self else { return }
                if Date().timeIntervalSince(self.humanMovedAt) > 0.7 { self.humanTravel = 0 }
                self.humanMovedAt = Date()
                self.humanTravel += distance
                if self.humanTravel > 120 { self.list?.pause() }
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
            if let step = model.phoneSetup { PhoneSetupCard(model: model, step: step) }
            if let visitor = model.visitor { visitorCard(visitor.task) }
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

    private func visitorCard(_ task: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Grok Bot has connected and wants to give tasks. The first one:").font(.callout.weight(.medium))
            ScrollView {
                Text(task).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: planHeight([task]))
            HStack(spacing: 8) {
                Button("Allow") { model.answerVisitor(true) }.buttonStyle(.borderedProminent).tint(.green)
                Button("Don’t Allow") { model.answerVisitor(false) }.buttonStyle(.bordered)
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
                if run.phase.isActive, !run.asks { Text("Not asking").font(.caption2.weight(.semibold)).foregroundStyle(.orange) }
                Text(summary(run)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                if !run.phase.isActive { closeButton { model.clear() } }
            }
            if model.agentTasks.indices.contains(run.task - 1) {
                Label("From an AI agent\(run.tasks > 1 ? ", task \(run.task) of \(run.tasks)" : ""): \(model.agentTasks[run.task - 1])", systemImage: "person.line.dotted.person")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            }
            switch run.phase {
            case .plan(let tasks):
                VStack(alignment: .leading, spacing: 6) {
                    Text("An AI agent wants to do \(tasks.count == 1 ? "this" : "these \(tasks.count) tasks"):").font(.callout.weight(.medium))
                    ScrollView {
                        Text(tasks.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n"))
                            .font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: planHeight(tasks))
                    Text("Allow All sends, saves and deletes without asking again until the list is finished. ⌥Esc stops it.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button("Allow All") { model.decide(.allowAll) }.buttonStyle(.borderedProminent).tint(.orange)
                        Button("Start, but Ask Me") { model.decide(.askAsNeeded) }.buttonStyle(.bordered)
                        Button("Don’t Run") { model.decide(.refuse) }.buttonStyle(.bordered)
                    }
                    .controlSize(.small)
                }
                .card()
            case .approval(let what):
                VStack(alignment: .leading, spacing: 6) {
                    Text(what).font(.callout.weight(.medium)).textSelection(.enabled)
                    HStack(spacing: 8) {
                        Button("Allow") { model.approve(true) }.buttonStyle(.borderedProminent).tint(.green)
                        Button("Don’t Allow") { model.approve(false) }.buttonStyle(.bordered)
                        Spacer()
                        Button(run.tasks > 1 ? "Allow All in This Plan" : "Allow All in This Task") { model.allowAll() }
                            .buttonStyle(.bordered).tint(.orange)
                            .help("Stops asking until this run ends")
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

    /// Room for the whole list, up to a limit; beyond that it scrolls.
    private func planHeight(_ tasks: [String]) -> CGFloat {
        let lines = tasks.reduce(0) { $0 + $1.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + 1 + $1.count / 110 } }
        return min(260, CGFloat(lines) * 17 + 4)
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
        case .plan, .approval: ("Needs your OK", .orange)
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

/// Connecting the owner's phone: first the bot's token, then a code to scan.
private struct PhoneSetupCard: View {
    @ObservedObject var model: BarModel
    let step: BarModel.PhoneSetup
    @State private var token = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Approve from your phone").font(.callout.weight(.medium))
            switch step {
            case .token, .checking:
                Text("1. On your phone, open Telegram and message @BotFather.\n2. Send /newbot and pick any name.\n3. Copy the token it gives you to this Mac and paste it here.")
                    .font(.caption)
                HStack(spacing: 6) {
                    SecureField("Bot token", text: $token).textFieldStyle(.roundedBorder).onSubmit(connect)
                    Button(step == .checking ? "Checking…" : "Connect", action: connect).buttonStyle(.borderedProminent)
                    Button("Cancel") { model.cancelPhoneSetup() }
                }
                .controlSize(.small)
                .disabled(step == .checking)
            case .scan(let bot, let link):
                HStack(alignment: .top, spacing: 14) {
                    if let picture = PhoneCodes.qr(link) { Image(decorative: picture, scale: 1).resizable().interpolation(.none).frame(width: 150, height: 150) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Scan this with your phone’s camera, open it in Telegram, and press Start.").font(.callout)
                        Text("Bot: @\(bot). Whoever scans this first can approve tasks, so do not share it.").font(.caption).foregroundStyle(.secondary)
                        Button("Cancel") { model.cancelPhoneSetup() }.controlSize(.small)
                    }
                }
            }
            Text("The text of each approval passes through Telegram. Do not sign in to Telegram on this Mac, or an agent could tap Allow itself.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .card()
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private func connect() {
        model.connectPhone(token)
        token = ""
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
    private let agentMenu = NSMenu()
    private var phoneItem: NSMenuItem!
    private var phoneApprovalItem: NSMenuItem!
    private var phoneUpdatesItem: NSMenuItem!
    private var server: MCPServer?
    private var grokBot: GrokBotLink?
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
        model.showBar = { [weak self] in self?.panel.orderFrontRegardless() }
        model.beforeInput = { [weak self] point in self?.stepAside(for: point) }
        model.afterInput = { [weak self] in self?.panel.ignoresMouseEvents = false }
        updates = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatusItem() }
        }
        showPanel()
        if model.loadPhone(), UserDefaults.standard.bool(forKey: Self.agentAccess) { startServer() }
    }

    /// Opening the app again (Spotlight, Finder, Dock) brings the bar back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showPanel()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        grokBot?.stop()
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
        agentMenu.autoenablesItems = false
        menu.addItem(NSMenuItem(title: "Show or Hide Mousekeeper (⌥Space)", action: #selector(togglePanel), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Stop Task (⌥Esc)", action: #selector(stopTask), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        let agents = NSMenuItem(title: "AI Agents (MCP)", action: nil, keyEquivalent: "")
        for (title, action) in [("Let Agents Give Tasks", #selector(toggleAgentAccess)), ("Copy Grok Bot Command", #selector(copyCommand)),
                                ("Copy Server URL", #selector(copyServerURL)),
                                ("Copy Authorization Header", #selector(copyAuthorization)), ("Copy Setup as JSON", #selector(copyAgentSetup)),
                                ("Replace Token", #selector(replaceToken))] {
            agentMenu.addItem(NSMenuItem(title: title, action: action, keyEquivalent: ""))
        }
        agentMenu.addItem(NSMenuItem.separator())
        phoneItem = NSMenuItem(title: "Allow Plans by Phone Code…", action: #selector(togglePhoneCodes), keyEquivalent: "")
        agentMenu.addItem(phoneItem)
        agents.submenu = agentMenu
        menu.addItem(agents)
        phoneApprovalItem = NSMenuItem(title: "Approve From My Phone…", action: #selector(togglePhoneApprovals), keyEquivalent: "")
        menu.addItem(phoneApprovalItem)
        phoneUpdatesItem = NSMenuItem(title: "Send Results and Questions to My Phone", action: #selector(togglePhoneUpdates), keyEquivalent: "")
        menu.addItem(phoneUpdatesItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Mousekeeper", action: #selector(quitApp), keyEquivalent: "q"))
    }

    /// Spend and run state stay visible in the menu bar while the bar is closed.
    private func updateStatusItem() {
        var needsOwner: Bool, symbol: String
        switch model.run?.phase {
        case .plan, .approval, .question: (needsOwner, symbol) = (true, "exclamationmark.circle.fill")
        case .paused: (needsOwner, symbol) = (true, "pause.circle.fill")
        case .working: (needsOwner, symbol) = (false, "play.circle.fill")
        default: (needsOwner, symbol) = (false, "computermouse.fill")
        }
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Mousekeeper")
        if model.visitor != nil { needsOwner = true }
        let today = model.ledger.total(.day)
        statusItem.button?.title = today > 0 ? " \(dollars(today))" : ""
        // A closed bar comes back when the run is waiting, or it would wait forever unseen.
        if needsOwner, !neededOwner, !panel.isVisible { panel.orderFrontRegardless() }
        neededOwner = needsOwner
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            for (i, item) in agentMenu.items.enumerated() { item.isEnabled = i == 0 || server != nil }
            agentMenu.items[0].state = server == nil ? .off : .on
            phoneItem.state = model.phoneCodes == nil ? .off : .on
            phoneItem.title = model.phoneCodes?.isLocked == true ? "Unlock Phone Codes" : model.phoneCodes == nil ? "Allow Plans by Phone Code…" : "Allow Plans by Phone Code"
            phoneApprovalItem.state = model.asksOnPhone ? .on : .off
            phoneUpdatesItem.isHidden = !model.asksOnPhone
            phoneUpdatesItem.state = model.sendsUpdates ? .on : .off
            phoneApprovalItem.title = model.asksOnPhone ? "Approve From My Phone" : "Approve From My Phone…"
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

    // MARK: AI agents

    private static let agentAccess = "agentAccess"
    private static let phoneApproval = "phoneApproval"

    /// Turns phone codes on, off, or back on after too many wrong ones.
    @objc private func togglePhoneCodes() {
        if let codes = model.phoneCodes {
            if codes.isLocked { return codes.unlock() }
            model.phoneCodes = nil
            KeyStore.phoneSeed.delete()
            UserDefaults.standard.set(false, forKey: Self.phoneApproval)
            return
        }
        guard let seed = PhoneCodes.setUp() else { return }
        let codes = PhoneCodes(seed: seed, save: KeyStore.phoneSeed.saveQuietly)
        guard KeyStore.phoneSeed.save(codes.record) else {
            model.error = "The keychain did not accept the key for phone codes."
            return
        }
        UserDefaults.standard.set(true, forKey: Self.phoneApproval)
        model.phoneCodes = codes
    }

    @objc private func togglePhoneApprovals() {
        if model.asksOnPhone { return model.forgetPhone() }
        guard !model.isActive else { model.error = "Wait until the task has finished, then set up your phone."; return showPanel() }
        model.phoneSetup = .token
        showPanel()
    }

    @objc private func togglePhoneUpdates() { UserDefaults.standard.set(!model.sendsUpdates, forKey: BarModel.phoneUpdates) }

    private func startServer() {
        guard let token = KeyStore.agentToken.read() ?? newToken() else {
            model.error = "The keychain did not accept the token for AI agents."
            return
        }
        if UserDefaults.standard.bool(forKey: Self.phoneApproval) {
            model.phoneCodes = KeyStore.phoneSeed.read().flatMap { PhoneCodes(record: $0, save: KeyStore.phoneSeed.saveQuietly) }
            if model.phoneCodes == nil { model.error = "The keychain did not give the key for phone codes. Set them up again." }
        }
        let server = MCPServer(host: model, token: token)
        server.onFailure = { [weak self] why in
            self?.stopServer()
            self?.model.error = why
        }
        do {
            try server.start()
            self.server = server
        } catch {
            model.error = "AI agents cannot connect: \(error.localizedDescription)"
            return
        }
        let link = GrokBotLink(tools: server.tools)
        do {
            try link.start()
            grokBot = link
        } catch { model.error = "Grok Bot cannot connect: \(error.localizedDescription)" }
    }

    private func newToken() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        return KeyStore.agentToken.save(token) ? token : nil
    }

    private func stopServer() {
        server?.stop()
        server = nil
        grokBot?.stop()
        grokBot = nil
        if !model.agentTasks.isEmpty { model.stop() }
    }

    @objc private func toggleAgentAccess() {
        let on = server == nil
        on ? startServer() : stopServer()
        UserDefaults.standard.set(on && server != nil, forKey: Self.agentAccess)
    }

    /// Locks out every agent that was set up with the old token.
    @objc private func replaceToken() {
        stopServer()
        KeyStore.agentToken.delete()
        startServer()
    }

    private var serverURL: String { "http://127.0.0.1:\(MCPServer.defaultPort)/mcp" }
    private var authorization: String { "Bearer \(KeyStore.agentToken.read() ?? "")" }

    /// The program only. The form takes its argument, GrokBotLink.flag, in a separate field.
    @objc private func copyCommand() { copy(Bundle.main.executablePath ?? "") }
    @objc private func copyServerURL() { copy(serverURL) }
    @objc private func copyAuthorization() { copy(authorization) }
    @objc private func copyAgentSetup() {
        let entry: [String: Any] = ["type": "http", "url": serverURL, "headers": ["Authorization": authorization]]
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: ["mcpServers": ["mousekeeper": entry]], options: options) else { return }
        copy(String(decoding: data, as: UTF8.self))
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        // Asks clipboard managers not to keep it.
        NSPasteboard.general.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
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
        if CommandLine.arguments.dropFirst().first == GrokBotLink.flag { GrokBotLink.runCommand() }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
