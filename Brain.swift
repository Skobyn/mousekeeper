import Foundation

/// Which model does the work, and where it runs.
enum Engine: String, CaseIterable, Identifiable {
    case sonnet, qwen, muse
    var id: String { rawValue }
    var name: String {
        switch self {
        case .sonnet: return "Sonnet 5.6"
        case .qwen: return "Qwen3-VL 8B"
        case .muse: return "Muse Glimmer 1.5"
        }
    }
    var isLocal: Bool { self != .sonnet }
    var menuTitle: String { "\(name) (\(isLocal ? "free, on this Mac" : "API key"))" }
}

struct BrainError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One model conversation. Each send adds a message.
protocol Brain: AnyObject {
    /// Cost of this conversation so far at list prices, when the model is a paid one.
    var costUSD: Double? { get }
    func send(text: String, shot: Shot?) async throws -> String
}

func makeBrain(_ engine: Engine, apiKey: String?, system: String) throws -> Brain {
    switch engine {
    case .sonnet:
        guard let apiKey, !apiKey.isEmpty else { throw BrainError("No API key saved. Choose “Set API Key…” in the model menu.") }
        return AnthropicBrain(apiKey: apiKey, system: system)
    case .qwen: return OllamaBrain(model: "qwen3-vl:8b", opening: "{", system: system)
    case .muse: return OllamaBrain(model: "muse-glimmer-1.5", system: system)
    }
}

/// Claude Sonnet 5.6 through Anthropic's Messages API, billed to the owner's API key.
final class AnthropicBrain: Brain {
    static let model = "claude-sonnet-5-6"
    private(set) var costUSD: Double? = 0
    private let apiKey: String
    private let system: String
    private let endpoint: URL
    private let firstWait: Double
    /// Only ever added to. The API refuses a conversation whose earlier turns were changed, and
    /// unchanged turns are read from its cache at a twentieth of the price.
    private var history: [[String: Any]] = []
    /// Keeps no cookies, cache or credentials on disk.
    private let session = URLSession(configuration: .ephemeral)

    init(apiKey: String, system: String, server: String = "https://api.anthropic.com", firstWait: Double = 0.5) {
        self.apiKey = apiKey
        self.system = system
        self.firstWait = firstWait
        endpoint = URL(string: "\(server)/v1/messages")!
    }

    deinit { session.finishTasksAndInvalidate() }

    func send(text: String, shot: Shot?) async throws -> String {
        var content: [[String: Any]] = []
        if let shot {
            content.append(["type": "image", "source": [
                "type": "base64", "media_type": "image/jpeg", "data": shot.jpeg().base64EncodedString()]])
        }
        content.append(["type": "text", "text": shot.map { "\(text)\nScreenshot: \($0.width)x\($0.height) pixels." } ?? text])
        let question: [String: Any] = ["role": "user", "content": content]

        let answer = try await post([
            "model": Self.model, "max_tokens": 8000, "system": system, "messages": history + [question],
            "output_config": ["effort": "low"], "cache_control": ["type": "ephemeral"]])
        costUSD = (costUSD ?? 0) + Self.cost(answer["usage"] as? [String: Any] ?? [:])

        switch answer["stop_reason"] as? String {
        case "refusal": throw BrainError("Sonnet declined this request for safety reasons.")
        case "max_tokens": throw BrainError("Sonnet’s answer was too long and was cut off.")
        default: break
        }
        let blocks = answer["content"] as? [[String: Any]] ?? []
        let reply = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        guard !reply.isEmpty else { throw BrainError("Sonnet sent an empty answer.") }
        // The whole answer goes back next time, thinking blocks included, exactly as it came.
        history += [question, ["role": "assistant", "content": blocks]]
        return reply
    }

    /// List prices in dollars per million tokens, from Anthropic's pricing page in December 2026.
    static func cost(_ usage: [String: Any]) -> Double {
        let prices = ["input_tokens": 2, "cache_creation_input_tokens": 2.5, "cache_read_input_tokens": 0.1, "output_tokens": 10]
        return prices.reduce(0) { $0 + (usage[$1.key] as? Double ?? 0) * $1.value } / 1_000_000
    }

    private func post(_ body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: endpoint, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)

        var wait = firstWait
        for triesLeft in (0...2).reversed() {
            let data: Data, response: URLResponse
            do { (data, response) = try await session.data(for: request) } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                guard triesLeft > 0, error.code != .timedOut else {
                    throw BrainError(error.code == .timedOut ? "Sonnet did not answer within 60 seconds." : "Could not reach Anthropic: \(error.localizedDescription)")
                }
                try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                wait *= 2
                continue
            }
            let http = response as? HTTPURLResponse, status = http?.statusCode ?? 0
            let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if status == 200 { return answer }

            let error = answer["error"] as? [String: Any] ?? [:]
            // A spend cap also arrives as 429, but waiting a few seconds will not lift it.
            let capped = (error["details"] as? [String: Any])?["error_code"] as? String == "enforced_spend_limit_reached"
            let mayRetry = http?.value(forHTTPHeaderField: "x-should-retry").map { $0 == "true" }
                ?? ([408, 409, 429].contains(status) || status >= 500)
            let pause = http?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init) ?? wait
            guard triesLeft > 0, mayRetry, !capped, pause <= 20 else { throw Self.failure(status, error["message"] as? String) }
            try await Task.sleep(nanoseconds: UInt64(max(0, pause) * 1e9))
            wait *= 2
        }
        throw BrainError("Could not reach Anthropic.")
    }

    private static func failure(_ status: Int, _ message: String?) -> BrainError {
        let detail = message.map { ": \($0)" } ?? "."
        switch status {
        case 401: return BrainError("Anthropic rejected the API key. Choose “Set API Key…” to replace it.")
        case 402: return BrainError("There is a billing problem with this API account\(detail)")
        case 403: return BrainError("This API key may not use \(model)\(detail)")
        case 429: return BrainError("This API account has reached a limit\(detail)")
        case 529: return BrainError("Anthropic is overloaded right now. Try again in a minute.")
        default: return BrainError("Anthropic returned error \(status)\(detail)")
        }
    }
}
