import Darwin
import Foundation

/// Claude Code sends read-only hooks and usage through its documented local integrations.
public struct ClaudeCodeStore: Sendable {
    private struct Receipt: Codable {
        let session: String
        let phase: AgentActivity
        let detail: String?
        let toolID: String?
        let updated: Date
    }

    private struct Limits: Codable {
        struct Window: Codable {
            let used_percentage: Double?
            let resets_at: Int?

            func window(_ name: String, minutes: Int, at now: Date) -> LimitWindow? {
                guard let used = used_percentage, used.isFinite else { return nil }
                if let resets_at, TimeInterval(resets_at) <= now.timeIntervalSince1970 { return nil }
                return LimitWindow(name: name, usedPercent: UsageFormatting.clamp(used),
                                   windowMinutes: minutes, resetsAt: resets_at)
            }
        }
        let five_hour: Window?
        let seven_day: Window?
    }

    private struct StatusLineInput: Decodable {
        let rate_limits: Limits?
    }

    private let directory: URL
    private let configDirectory: URL

    public init(cacheDirectory: URL, configDirectory: URL = ClaudeCodeStore.defaultConfigDirectory()) {
        directory = cacheDirectory.appendingPathComponent("claude-code", isDirectory: true)
        self.configDirectory = configDirectory
    }

    public static func defaultConfigDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: NSString(string: override).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
    }

    public var isAvailable: Bool {
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("connected").path) { return true }
        return transcriptFiles().first(where: { _ in true }) != nil || !receipts().isEmpty
    }

    public func work(now: Date = Date()) -> AgentWork {
        let tasks = receipts().filter { now.timeIntervalSince($0.1.updated) < 2 * 60 * 60 }
            .sorted { $0.1.updated > $1.1.updated }
            .map { id, receipt in AgentTask(id: id, phase: receipt.phase, detail: receipt.detail) }
        let connected = FileManager.default.fileExists(atPath: directory.appendingPathComponent("connected").path)
        return AgentWork(connected || !tasks.isEmpty ? .idle : .offline, tasks: tasks)
    }

    public func usage(now: Date = Date()) -> UsageSnapshot {
        let limits = load(Limits.self, from: directory.appendingPathComponent("limits.json"))
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        var usageByMessage: [String: (date: Date?, tokens: Int)] = [:]
        let decoder = JSONDecoder()
        let detailedDate = ISO8601DateFormatter()
        detailedDate.formatOptions.insert(.withFractionalSeconds)
        let date = ISO8601DateFormatter()
        for file in transcriptFiles() {
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            var pending = Data()
            while let bytes = try? handle.read(upToCount: 256 * 1_024), !bytes.isEmpty {
                pending.append(bytes)
                guard let newline = pending.lastIndex(of: 10) else { continue }
                for record in pending[..<newline].split(separator: 10) {
                    guard let line = try? decoder.decode(TranscriptRecord.self, from: record),
                          let id = line.message?.id, let usage = line.message?.usage else { continue }
                    let at = line.timestamp.flatMap { detailedDate.date(from: $0) ?? date.date(from: $0) }
                    if usage.total >= (usageByMessage[id]?.tokens ?? 0) { usageByMessage[id] = (at, usage.total) }
                }
                pending.removeSubrange(pending.startIndex...newline)
            }
        }
        var result = UsageSnapshot.placeholder
        result.source = "claude-code"
        result.primary = limits?.five_hour?.window("5-hour", minutes: 300, at: now)
        result.secondary = limits?.seven_day?.window("weekly", minutes: 10_080, at: now)
        if !usageByMessage.isEmpty {
            result.yesterdayTokens = usageByMessage.values.reduce(0) { total, record in
                total + (record.date.map { calendar.isDate($0, inSameDayAs: yesterday) } == true ? record.tokens : 0)
            }
            result.cumulativeTokens = usageByMessage.values.reduce(0) { $0 + $1.tokens }
            result.tokenUsageSource = "claude-local"
        }
        return result
    }

    public func receiveHook(_ data: Data, now: Date = Date()) throws {
        guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let session = safeID(fields["session_id"]), let event = fields["hook_event_name"] as? String else { return }
        let agent = safeID(fields["agent_id"])
        let id = session + (agent.map { "." + $0 } ?? "")
        let file = directory.appendingPathComponent(id + ".task.json")
        try withLock {
            switch event {
            case "SessionEnd":
                for (id, receipt) in receipts() where receipt.session == session {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(id + ".task.json"))
                }
            case "Stop", "StopFailure", "SubagentStop":
                try? FileManager.default.removeItem(at: file)
            case "UserPromptSubmit", "SubagentStart":
                let detail = agent == nil ? nil : (fields["agent_type"] as? String).map { "Starting " + $0 }
                try write(Receipt(session: session, phase: .thinking, detail: detail, toolID: nil, updated: now), to: file)
            case "PreToolUse":
                let name = fields["tool_name"] as? String ?? "Tool"
                let input = fields["tool_input"] as? [String: Any] ?? [:]
                let command = input["command"] as? String ?? ""
                let phase = AgentActivity.tool(named: name, arguments: command)
                let description = input["description"] as? String
                let path = (input["file_path"] ?? input["notebook_path"]) as? String
                let filename = path.map { URL(fileURLWithPath: $0).lastPathComponent }
                let action = phase == .reading ? "Reading " : "Editing "
                let detail = description ?? filename.map { action + $0 } ?? (phase.rawValue + ": " + name)
                try write(Receipt(session: session, phase: phase, detail: detail,
                                  toolID: fields["tool_use_id"] as? String, updated: now), to: file)
            case "PostToolUse", "PostToolUseFailure":
                guard let previous = load(Receipt.self, from: file),
                      previous.toolID == fields["tool_use_id"] as? String else { return }
                try write(Receipt(session: session, phase: .thinking, detail: nil, toolID: nil, updated: now), to: file)
            default:
                break
            }
        }
    }

    public func receiveStatusLine(_ data: Data) throws {
        guard let limits = try JSONDecoder().decode(StatusLineInput.self, from: data).rate_limits else { return }
        try withLock {
            try write(limits, to: directory.appendingPathComponent("limits.json"))
        }
    }

    /// Returns false when an existing status line is kept. Hooks are installed in either case.
    @discardableResult
    public func connect(executable: URL) throws -> Bool {
        let settingsURL = configDirectory.appendingPathComponent("settings.json")
        let fm = FileManager.default
        try fm.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        var settings: [String: Any] = [:]
        if fm.fileExists(atPath: settingsURL.path) {
            let data = try Data(contentsOf: settingsURL)
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            settings = parsed
        }
        let escaped = executable.path.replacingOccurrences(of: "'", with: "'\\''")
        let launch = "test ! -x '\(escaped)' || '\(escaped)'"
        let hookCommand = launch + " --claude-hook"
        let statusCommand = launch + " --claude-statusline"
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        if settings["hooks"] != nil, settings["hooks"] as? [String: Any] == nil {
            throw CocoaError(.fileReadCorruptFile)
        }
        for event in ["UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                      "Stop", "StopFailure", "SessionEnd", "SubagentStart", "SubagentStop"] {
            var registrations = hooks[event] as? [[String: Any]] ?? []
            if hooks[event] != nil, hooks[event] as? [[String: Any]] == nil { throw CocoaError(.fileReadCorruptFile) }
            let alreadyPresent = registrations.contains { group in
                (group["hooks"] as? [[String: Any]])?.contains { $0["command"] as? String == hookCommand } == true
            }
            if !alreadyPresent {
                registrations.append(["hooks": [["type": "command", "command": hookCommand, "timeout": 3]]])
            }
            hooks[event] = registrations
        }
        settings["hooks"] = hooks
        let useStatusLine = settings["statusLine"] == nil || (settings["statusLine"] as? [String: Any])?["command"] as? String == statusCommand
        if useStatusLine {
            settings["statusLine"] = ["type": "command", "command": statusCommand]
        }
        try withLock {
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: settingsURL, options: .atomic)
            try Data().write(to: directory.appendingPathComponent("connected"), options: .atomic)
        }
        return useStatusLine
    }

    private struct TranscriptRecord: Decodable {
        struct Message: Decodable {
            struct Usage: Decodable {
                let input_tokens: Int?
                let output_tokens: Int?
                let cache_creation_input_tokens: Int?
                let cache_read_input_tokens: Int?
                var total: Int {
                    (input_tokens ?? 0) + (output_tokens ?? 0) + (cache_creation_input_tokens ?? 0) + (cache_read_input_tokens ?? 0)
                }
            }
            let id: String?
            let usage: Usage?
        }
        let timestamp: String?
        let message: Message?
    }

    private func transcriptFiles() -> AnySequence<URL> {
        let projects = configDirectory.appendingPathComponent("projects", isDirectory: true)
        guard let entries = FileManager.default.enumerator(
            at: projects, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsPackageDescendants, .skipsHiddenFiles]
        ) else { return AnySequence([]) }
        return AnySequence(entries.lazy.compactMap { entry -> URL? in
            guard let url = entry as? URL, url.pathExtension == "jsonl",
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            return url
        })
    }

    private func safeID(_ raw: Any?) -> String? {
        guard let id = raw as? String, !id.isEmpty, id.count < 100,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return id
    }

    private func receipts() -> [(String, Receipt)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url in
            let suffix = ".task.json"
            guard url.lastPathComponent.hasSuffix(suffix), let receipt = load(Receipt.self, from: url) else { return nil }
            return (String(url.lastPathComponent.dropLast(suffix.count)), receipt)
        }
    }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private func withLock(_ body: () throws -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw POSIXError(.EIO) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        try body()
    }
}
