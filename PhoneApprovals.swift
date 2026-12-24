import Foundation

/// The few calls needed from Telegram's bot API. Every call goes out from this Mac; nothing connects in.
struct TelegramBot {
    enum Failure: Error { case unreachable, refused(Int, String) }

    let token: String
    var base = "https://api.telegram.org"
    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 40
        return URLSession(configuration: settings)
    }()

    /// Whether this looks like a bot token. It becomes part of a web address, so nothing else may pass.
    static func isToken(_ text: String) -> Bool { text.range(of: "^[0-9]{5,20}:[A-Za-z0-9_-]{30,80}$", options: .regularExpression) != nil }

    /// Errors never carry the address, because the token is in it.
    @discardableResult func call(_ method: String, _ fields: [String: Any] = [:]) async throws -> Any {
        guard let url = URL(string: "\(base)/bot\(token)/\(method)") else { throw Failure.unreachable }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        guard let (data, _) = try? await Self.session.data(for: request),
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            try Task.checkCancellation()
            throw Failure.unreachable
        }
        guard reply["ok"] as? Bool == true, let result = reply["result"] else {
            throw Failure.refused(reply["error_code"] as? Int ?? 0, reply["description"] as? String ?? "")
        }
        return result
    }

    func updates(after offset: Int, wait: Int = 25) async throws -> [[String: Any]] {
        try await call("getUpdates", ["offset": offset, "timeout": wait, "allowed_updates": ["message", "callback_query"]]) as? [[String: Any]] ?? []
    }

    /// Waits for "/start <code>" in a private chat and gives the sender's id. The code is shown only on
    /// this Mac's screen, so whoever sends it is the person sitting here.
    func pair(code: String) async throws -> Int64 {
        var offset = 0
        while true {
            try Task.checkCancellation()
            for update in try await updates(after: offset) {
                offset = (update["update_id"] as? Int ?? offset) + 1
                guard let message = update["message"] as? [String: Any], message["text"] as? String == "/start \(code)",
                      let chat = message["chat"] as? [String: Any], chat["type"] as? String == "private",
                      let sender = ((message["from"] as? [String: Any])?["id"] as? NSNumber)?.int64Value else { continue }
                _ = try? await updates(after: offset, wait: 0)  // Marks the message as read.
                return sender
            }
        }
    }
}

/// Asks the owner on their phone, straight from this app, so no agent can change what they see.
/// Only taps from the paired Telegram account count, each question works once, and it expires.
@MainActor final class PhoneApprovals {
    struct Choice {
        let title: String
        let allows: Bool
        let act: () -> Void
    }
    private struct Question {
        let id: String, last: String, choices: [Choice], expires: Date
        /// Set when the owner answers by writing back rather than with a button.
        let onText: ((String) -> Void)?
        var message: Int?
    }

    nonisolated static let lifetime = 30.0 * 60
    private static let mostPieces = 5

    private let bot: TelegramBot
    private let owner: Int64
    private var offset = 0
    private var polling: Task<Void, Never>?
    private var awake: NSObjectProtocol?
    private var troubled = false
    private var open: [Question] = [] {
        didSet {
            // A Mac that dozes off cannot hear the answer, and one whose screen locks cannot act on it.
            if open.isEmpty, let activity = awake { ProcessInfo.processInfo.endActivity(activity); awake = nil }
            if !open.isEmpty, awake == nil {
                awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Waiting for the owner's answer")
            }
        }
    }
    /// Why nothing could run right now, such as a locked screen. Checked when the owner taps Allow.
    var blocker: () -> String? = { nil }
    var onProblem: (String) -> Void = { _ in }

    init(bot: TelegramBot, owner: Int64) { (self.bot, self.owner) = (bot, owner) }

    /// The keychain keeps the bot's token and the owner's Telegram id together.
    convenience init?(record: String) {
        let parts = record.split(separator: " ")
        guard parts.count == 2, TelegramBot.isToken(String(parts[0])), let owner = Int64(parts[1]) else { return nil }
        self.init(bot: TelegramBot(token: String(parts[0])), owner: owner)
    }
    var record: String { "\(bot.token) \(owner)" }

    static func randomCode() -> String { (0..<4).map { _ in String(format: "%08x", UInt32.random(in: .min ... .max)) }.joined() }

    // MARK: Asking

    /// Sends a question and gives its id, for `close`.
    func ask(_ text: String, _ choices: [Choice], lifetime: Double = PhoneApprovals.lifetime, onText: ((String) -> Void)? = nil) -> String {
        let id = Self.randomCode(), pieces = Self.pieces(text)
        guard pieces.count <= Self.mostPieces else {
            // Nobody should approve what they were not shown.
            Task { await tell("Mousekeeper is waiting for your answer, but the request is too long to show here. Answer at the Mac.") }
            return id
        }
        open.append(Question(id: id, last: pieces.last ?? "", choices: choices, expires: Date().addingTimeInterval(lifetime), onText: onText))
        Task { await send(id, pieces) }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(lifetime * 1e9))
            close(id, "Expired. Answer at the Mac.")
        }
        if polling == nil {
            polling = Task { [weak self] in
                await self?.poll()
                self?.polling = nil
            }
        }
        return id
    }

    /// Ends a question that no longer needs an answer. Does nothing once it was answered here.
    func close(_ id: String, _ why: String) {
        guard let i = open.firstIndex(where: { $0.id == id }) else { return }
        settle(open.remove(at: i), why)
    }

    func closeAll(_ why: String) {
        open.forEach { close($0.id, why) }
        polling?.cancel()
    }

    func tell(_ text: String) async { _ = try? await bot.call("sendMessage", message(text)) }

    /// Tells the owner something that needs no answer.
    func report(_ text: String) async {
        let pieces = Self.pieces(text)
        for piece in pieces.prefix(Self.mostPieces) {
            do { try await bot.call("sendMessage", message(piece)) } catch { return onProblem("Could not send the result to your phone.") }
        }
        if pieces.count > Self.mostPieces { await tell("The rest is too long to show here. See it at the Mac.") }
    }

    private func message(_ text: String) -> [String: Any] {
        ["chat_id": owner, "text": text, "link_preview_options": ["is_disabled": true]]
    }

    private func isOpen(_ id: String) -> Bool { open.contains { $0.id == id } }

    private func send(_ id: String, _ pieces: [String]) async {
        for (n, piece) in pieces.enumerated() {
            var fields = message(piece), pause = 1.0, written = false
            // The buttons come only with the last piece, after all the others have arrived.
            if n == pieces.count - 1, let question = open.first(where: { $0.id == id }) {
                written = question.onText != nil
                fields["reply_markup"] = written ? ["force_reply": true] : ["inline_keyboard": question.choices.enumerated().map { [["text": $1.title, "callback_data": "\(id):\($0)"]] }]
            }
            while true {
                guard isOpen(id) else { return }
                do {
                    let sent = try await bot.call("sendMessage", fields) as? [String: Any]
                    troubled = false
                    if n == pieces.count - 1, let number = sent?["message_id"] as? Int {
                        if let i = open.firstIndex(where: { $0.id == id }) { open[i].message = number }
                        else if written { await tell("That question is no longer waiting.") }
                        else { await edit(number, piece + "\n\nNo longer waiting.") }  // Answered at the Mac meanwhile.
                    }
                    break
                } catch { await rest(after: error, &pause) }
            }
        }
    }

    private func settle(_ question: Question, _ outcome: String) {
        guard let number = question.message else { return }
        // Telegram does not let a bot change a message that asked for a written reply.
        if question.onText != nil { Task { await tell(outcome) }; return }
        Task { await edit(number, question.last + "\n\n" + outcome) }
    }

    /// Replacing the text also takes the buttons away.
    private func edit(_ number: Int, _ text: String) async {
        var fields = message(text)
        fields["message_id"] = number
        _ = try? await bot.call("editMessageText", fields)
    }

    // MARK: Answers

    /// Listens only while something is waiting.
    private func poll() async {
        var pause = 1.0
        while !open.isEmpty, !Task.isCancelled {
            do {
                for update in try await bot.updates(after: offset) {
                    offset = max(offset, (update["update_id"] as? Int ?? 0) + 1)
                    if let tap = update["callback_query"] as? [String: Any] { answered(tap) }
                    if let reply = update["message"] as? [String: Any] { wrote(reply) }
                }
                pause = 1
                troubled = false
            } catch { await rest(after: error, &pause) }
        }
    }

    private func answered(_ tap: [String: Any]) {
        guard ((tap["from"] as? [String: Any])?["id"] as? NSNumber)?.int64Value == owner,
              let tapID = tap["id"] as? String, let data = tap["data"] as? String else { return }
        func acknowledge(_ text: String, alert: Bool = false) {
            Task { _ = try? await bot.call("answerCallbackQuery", ["callback_query_id": tapID, "text": String(text.prefix(190)), "show_alert": alert]) }
        }
        let parts = data.split(separator: ":")
        guard parts.count == 2, let i = open.firstIndex(where: { $0.id == String(parts[0]) }), open[i].expires > Date(),
              let n = Int(parts[1]), open[i].choices.indices.contains(n) else { return acknowledge("This is no longer waiting for an answer.") }
        let choice = open[i].choices[n]
        if choice.allows, let why = blocker() { return acknowledge(why, alert: true) }
        let question = open.remove(at: i)  // Before acting, so a second tap finds nothing.
        choice.act()
        acknowledge(choice.title)
        settle(question, "\(choice.allows ? "✅" : "🚫") \(choice.title)")
    }

    /// Only a reply to the question itself counts, so an old or stray message is never taken as the answer.
    private func wrote(_ reply: [String: Any]) {
        guard ((reply["from"] as? [String: Any])?["id"] as? NSNumber)?.int64Value == owner,
              (reply["chat"] as? [String: Any])?["type"] as? String == "private",
              let number = (reply["reply_to_message"] as? [String: Any])?["message_id"] as? Int,
              let i = open.firstIndex(where: { $0.message == number }), let act = open[i].onText, open[i].expires > Date() else { return }
        let text = (reply["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { Task { await tell("Please reply to the question with text.") }; return }
        if let why = blocker() { Task { await tell("\(why) Then reply to the question again.") }; return }
        let question = open.remove(at: i)
        act(text)
        settle(question, "✅ Passed on.")
    }

    private func rest(after error: Error, _ pause: inout Double) async {
        if !troubled, !(error is CancellationError) {
            troubled = true
            switch error {
            case TelegramBot.Failure.refused(401, _), TelegramBot.Failure.refused(404, _):
                onProblem("Telegram no longer accepts the bot token. Set up phone approvals again.")
            case TelegramBot.Failure.refused(403, _):
                onProblem("Telegram will not deliver to your phone. Open the bot there and press Start or Unblock.")
            case TelegramBot.Failure.refused(409, _):
                troubled = false  // Usually an earlier wait that Telegram has not closed yet.
            default:
                onProblem("Could not reach your phone through Telegram. Still trying; you can answer here.")
            }
        }
        try? await Task.sleep(nanoseconds: UInt64(pause * 1e9))
        pause = min(30, pause * 2)
    }

    // MARK: Text

    /// Characters that cannot be seen, or that change how the rest reads. They could hide part of a
    /// request from the owner while the model still reads it.
    nonisolated static func isHidden(_ c: UnicodeScalar) -> Bool {
        if c == "\n" || c == "\t" || c.value == 0xFE0F { return false }  // The last is part of many emoji.
        if c.properties.isDefaultIgnorableCodePoint || c.properties.isVariationSelector || c.value == 0x2800 { return true }
        switch c.properties.generalCategory {
        case .control, .format, .privateUse, .unassigned, .surrogate, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// Hidden characters are written out, so what the owner reads is all that is there.
    nonisolated static func visible(_ text: String) -> String {
        text.unicodeScalars.map { isHidden($0) ? "⟨U+" + String(format: "%04X", $0.value) + "⟩" : String($0) }.joined()
    }

    /// Telegram allows 4096 per message.
    static func pieces(_ text: String, limit: Int = 3500) -> [String] {
        var pieces: [String] = [], piece = "", size = 0
        for character in visible(text) {
            let length = character.utf16.count
            if size + length > limit { pieces.append(piece); (piece, size) = ("", 0) }
            piece.append(character)
            size += length
        }
        return pieces + [piece]
    }

    static func planText(_ tasks: [String]) -> String {
        "An AI agent wants to do \(tasks.count == 1 ? "this" : "these \(tasks.count) tasks") on your Mac:\n\n"
            + tasks.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
            + "\n\nAllow All also covers every send, save and delete in the list."
    }
    static func stepText(_ step: String, task: String) -> String { "Mousekeeper needs your OK for this step:\n\n\(step)\n\nIt is part of: \(task)" }
    static func questionText(_ question: String, task: String) -> String {
        "Mousekeeper has a question:\n\n\(question)\n\nIt is part of: \(task)\n\nReply to this message to answer. Do not send passwords or codes."
    }
    static func endText(_ phase: RunView.Phase, _ tasks: [String]) -> String? {
        let what = tasks.count == 1 ? tasks[0] : "a plan with \(tasks.count) tasks"
        switch phase {
        case .done(let result): return "✅ Done: \(what)\n\n\(result)"
        case .failed(let why): return "⚠️ Not finished: \(what)\n\n\(why)"
        default: return nil
        }
    }
    static func visitText(_ task: String) -> String {
        "Grok Bot has connected and wants to give Mousekeeper tasks. The first one:\n\n\(task)\n\nIf you did not ask for this, choose Don’t Allow. Your answer covers this connection. Tasks still ask before sending, saving or deleting."
    }
}
