import Foundation

public struct ConfigStore: Sendable {
    public let fileURL: URL
    private let fileManager: FileManager

    public init(directory: URL, fileManager: FileManager = .default) {
        self.fileURL = directory.appendingPathComponent("config.json")
        self.fileManager = fileManager
    }

    public var fileExists: Bool {
        fileManager.fileExists(atPath: fileURL.path)
    }

    public func load() throws -> AppConfig {
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(AppConfig.self, from: data).sanitized()
    }

    public func save(_ config: AppConfig) throws {
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config.sanitized())
        try data.write(to: fileURL, options: .atomic)
    }
}

public enum SampleFiles {
    public static func hourKey(ms: Int64) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? TimeZone(identifier: "GMT") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: date(fromMilliseconds: ms))
        return String(
            format: "%04d%02d%02d%02d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0,
            parts.hour ?? 0
        )
    }

    public static func hourRange(key: String) -> (startMs: Int64, endMs: Int64)? {
        guard key.count == 10 else { return nil }
        func piece(_ start: Int, _ length: Int) -> Int? {
            let begin = key.index(key.startIndex, offsetBy: start)
            let end = key.index(begin, offsetBy: length)
            return Int(key[begin..<end])
        }
        guard let year = piece(0, 4),
              let month = piece(4, 2),
              let day = piece(6, 2),
              let hour = piece(8, 2) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? TimeZone(identifier: "GMT") ?? .current
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = 0
        components.second = 0
        guard let start = calendar.date(from: components) else { return nil }
        let startMs = tickMilliseconds(start)
        return (startMs, startMs + 3_600_000)
    }
}

public actor SampleStore {
    public let directory: URL
    public let retention: TimeInterval
    private let fileManager: FileManager

    public init(directory: URL, retention: TimeInterval = 24 * 60 * 60, fileManager: FileManager = .default) {
        self.directory = directory
        self.retention = retention
        self.fileManager = fileManager
    }

    public func append(_ samples: [Sample]) throws {
        guard !samples.isEmpty else { return }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let grouped = Dictionary(grouping: samples) { SampleFiles.hourKey(ms: $0.tickMs) }
        for (key, chunk) in grouped {
            let url = directory.appendingPathComponent("\(key).jsonl")
            var text = ""
            for sample in chunk.sorted(by: { $0.tickMs < $1.tickMs }) {
                let data = try encoder.encode(sample)
                guard let line = String(data: data, encoding: .utf8) else { continue }
                text += line
                text += "\n"
            }
            guard let bytes = text.data(using: .utf8) else { continue }
            if fileManager.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { handle.closeFile() }
                _ = handle.seekToEndOfFile()
                handle.write(bytes)
            } else {
                try bytes.write(to: url, options: .atomic)
            }
        }
    }

    public func load(from start: Date, to end: Date) throws -> [Sample] {
        let fromMs = tickMilliseconds(start)
        let toMs = tickMilliseconds(end)
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let decoder = JSONDecoder()
        var result: [Sample] = []
        for file in files {
            let key = file.deletingPathExtension().lastPathComponent
            if let range = SampleFiles.hourRange(key: key), range.endMs < fromMs || range.startMs > toMs {
                continue
            }
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(whereSeparator: \.isNewline) {
                guard let data = String(line).data(using: .utf8),
                      let sample = try? decoder.decode(Sample.self, from: data) else { continue }
                if sample.tickMs >= fromMs && sample.tickMs <= toMs {
                    result.append(sample)
                }
            }
        }
        return result.sorted { lhs, rhs in
            if lhs.tickMs != rhs.tickMs { return lhs.tickMs < rhs.tickMs }
            return lhs.hostID.uuidString < rhs.hostID.uuidString
        }
    }

    /// Удаляет часовые файлы, которые целиком старше срока хранения.
    public func prune(now: Date) throws {
        guard fileManager.fileExists(atPath: directory.path) else { return }
        let cutoff = tickMilliseconds(now.addingTimeInterval(-retention))
        let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "jsonl" {
            let key = file.deletingPathExtension().lastPathComponent
            if let range = SampleFiles.hourRange(key: key), range.endMs <= cutoff {
                try fileManager.removeItem(at: file)
            }
        }
    }
}

public enum AppPaths {
    public static func supportDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("PingScope", isDirectory: true)
    }
}
