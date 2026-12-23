import AppKit

/// The Ollama service on this Mac. Uses one that is already running, or starts its own and ends it with the app.
final class OllamaServer: @unchecked Sendable {
    static let shared = OllamaServer()
    static let address = "127.0.0.1:11434"  // This Mac only; nothing on the network can reach it.
    private var process: Process?
    private let lock = NSLock()

    static func url(_ path: String) -> URL { URL(string: "http://\(address)\(path)")! }

    private func answers() async -> Bool {
        let request = URLRequest(url: Self.url("/api/version"), timeoutInterval: 2)
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    func start() async throws {
        if await answers() { return }
        try launch()
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 200_000_000)
            if await answers() { return }
        }
        throw BrainError("Ollama did not start.")
    }

    private func launch() throws {
        try lock.withLock {
            if process?.isRunning == true { return }
            let places = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama", "/Applications/Ollama.app/Contents/Resources/ollama"]
            guard let path = places.first(where: FileManager.default.isExecutableFile) else {
                throw BrainError("Ollama is not installed on this Mac. Get it at ollama.com.")
            }
            let next = Process()
            next.executableURL = URL(fileURLWithPath: path)
            next.arguments = ["serve"]
            next.environment = ProcessInfo.processInfo.environment.merging(["OLLAMA_HOST": Self.address, "OLLAMA_NUM_PARALLEL": "1"]) { $1 }
            next.standardOutput = FileHandle.nullDevice
            next.standardError = FileHandle.nullDevice
            try next.run()
            process = next
        }
    }

    func stop() { lock.withLock { if process?.isRunning == true { process?.terminate() }; process = nil } }
}

/// A vision model running on this Mac through Ollama. Free, and screenshots never leave the Mac.
final class OllamaBrain: Brain {
    static let gridRule = "Coordinates are on a 0-1000 grid across the screenshot in both directions, origin top left."
    let costUSD: Double? = nil
    private let model: String
    private let opening: String
    private var history: [[String: Any]]

    /// `opening` starts the reply for the model. Qwen's build otherwise thinks for a long time first.
    init(model: String, opening: String = "", system: String) {
        self.model = model
        self.opening = opening
        // Both models were measured to place clicks correctly on this grid.
        history = [["role": "system", "content": system.replacingOccurrences(of: pixelRule, with: Self.gridRule)]]
    }

    func send(text: String, shot: Shot?) async throws -> String {
        try await OllamaServer.shared.start()
        var question: [String: Any] = ["role": "user", "content": text]
        if let shot {
            // Reading the picture is the slow part here, so these models get a smaller one.
            let (width, height) = modelSize(width: shot.width, height: shot.height, maxTiles: 1300)
            question["images"] = [shot.resized(width, height).jpeg().base64EncodedString()]
        }
        var messages = history + [question]
        if !opening.isEmpty { messages.append(["role": "assistant", "content": opening]) }
        let body: [String: Any] = ["model": model, "stream": false, "think": false, "keep_alive": "5m", "messages": messages,
                                   "options": ["temperature": 0, "num_ctx": 16384, "num_predict": 1500]]
        var request = URLRequest(url: OllamaServer.url("/api/chat"), timeoutInterval: 180)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        do { (data, _) = try await URLSession.shared.data(for: request) } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw BrainError(error.code == .timedOut ? "\(model) did not answer within 3 minutes." : "Ollama stopped answering.")
        }
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let error = answer["error"] as? String {
            throw BrainError(error.contains("not found") ? "\(model) is not in Ollama. Run “ollama pull \(model)” in Terminal." : "Ollama: \(error)")
        }
        let said = (answer["message"] as? [String: Any])?["content"] as? String ?? ""
        let reply = opening + said
        // Older turns stay as text only; just the newest screenshot is sent.
        history.append(["role": "user", "content": text])
        history.append(["role": "assistant", "content": reply])
        guard let shot else { return reply }
        return Self.toPixels(reply, width: shot.width, height: shot.height)
    }

    /// Turns grid positions into pixels. Also accepts a bare action, which small models tend to send.
    static func toPixels(_ reply: String, width: Int, height: Int) -> String {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start < end,
              var object = try? JSONSerialization.jsonObject(with: Data(reply[start...end].utf8)) as? [String: Any] else { return reply }
        if object["do"] is String { object = ["actions": [object]] }
        guard let actions = object["actions"] as? [[String: Any]] else { return reply }
        object["actions"] = actions.map { action in
            var action = action
            for (key, size) in [("x", width), ("x2", width), ("y", height), ("y2", height)] {
                if let n = action[key] as? NSNumber { action[key] = (n.doubleValue * Double(size) / 1000).rounded() }
            }
            return action
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return reply }
        return String(decoding: data, as: UTF8.self)
    }
}

extension Shot {
    func resized(_ width: Int, _ height: Int) -> Shot {
        guard width != self.width || height != self.height,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return self }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage().map { Shot(image: $0) } ?? self
    }
}
