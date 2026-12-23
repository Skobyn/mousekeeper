import Foundation

func dollars(_ usd: Double) -> String {
    // A single run costs cents, so small amounts keep a third decimal.
    let digits = usd > 0 && usd < 0.1 ? 3 : 2
    return "$" + usd.formatted(.number.precision(.fractionLength(digits)).locale(Locale(identifier: "en_US")))
}

/// What Mousekeeper itself has spent. One line is added per model step, so a crash or quit loses nothing.
/// Amounts only; never what the task was.
@MainActor final class SpendLedger {
    struct Entry: Codable { let at: Date, usd: Double }

    private(set) var entries: [Entry] = []
    private let file: URL
    private let encoder = JSONEncoder()

    init(file: URL = URL.applicationSupportDirectory.appending(path: "Mousekeeper/spend.jsonl")) {
        self.file = file
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let lines = (try? Data(contentsOf: file))?.split(separator: 10) ?? []
        entries = lines.compactMap { try? decoder.decode(Entry.self, from: $0) }
    }

    func add(_ usd: Double, at date: Date = Date()) throws {
        guard usd > 0 else { return }
        let entry = Entry(at: date, usd: usd)
        entries.append(entry)
        let line = try encoder.encode(entry) + [10]
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try line.write(to: file)
        }
    }

    func total(_ period: Calendar.Component, now: Date = Date()) -> Double {
        entries.filter { Calendar.current.isDate($0.at, equalTo: now, toGranularity: period) }.reduce(0) { $0 + $1.usd }
    }
}
