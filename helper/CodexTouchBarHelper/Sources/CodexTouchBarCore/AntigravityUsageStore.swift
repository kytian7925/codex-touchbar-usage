import Darwin
import Foundation

/// Reads the installed Gemini app's running Antigravity hub and local token counters.
public actor AntigravityUsageStore {
    private struct Hub: Decodable {
        let pid: Int32
        let httpPort: Int
        let csrfToken: String

        var isRunningGemini: Bool {
            var path = [CChar](repeating: 0, count: 4096)
            guard pid > 1, (1...65535).contains(httpPort), !csrfToken.isEmpty,
                  proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            let executable = URL(fileURLWithPath: String(cString: path))
            return executable.lastPathComponent == "agy" &&
                (executable.pathComponents.contains("Gemini.app") || executable.pathComponents.contains("Antigravity.app"))
        }
    }

    private final class LocalOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private struct QuotaEnvelope: Decodable {
        struct Summary: Decodable {
            struct Group: Decodable {
                struct Bucket: Decodable {
                    let bucketId: String
                    let remainingFraction: Double?
                    let resetTime: String?
                }
                let buckets: [Bucket]?
            }
            let groups: [Group]?
        }
        let response: Summary?
    }

    struct Trajectories: Decodable {
        struct Summary: Decodable {
            let status: String?
            let lastModifiedTime: String?
            let latestExecutorTerminationReason: String?
            let stepCount: Int?

            var isRunning: Bool {
                guard let status else { return false }
                return ["RUNNING", "BUSY", "CANCELING"].contains { status == $0 || status == "CASCADE_RUN_STATUS_" + $0 }
            }

            var isWaiting: Bool {
                let waitStatus = status?.contains("WAITING") == true || status?.contains("PAUSED") == true
                let reason = latestExecutorTerminationReason ?? ""
                return waitStatus || reason.contains("PENDING_USER") || reason.contains("WAITING_FOR_USER")
            }
        }
        let trajectorySummaries: [String: Summary]?

        var active: [String: Summary] {
            (trajectorySummaries ?? [:]).filter { $0.value.isRunning || $0.value.isWaiting }
        }
    }

    struct Steps: Decodable {
        struct Step: Decodable {
            struct Metadata: Decodable {
                struct ToolCall: Decodable {
                    let name: String?
                    let argumentsJson: String?
                }
                let toolCall: ToolCall?
            }
            let type: String?
            let status: String?
            let metadata: Metadata?

            private var tool: Metadata.ToolCall? { metadata?.toolCall }

            var operation: String? {
                let name = tool?.name?.lowercased() ?? type?.lowercased() ?? ""
                let input = tool?.argumentsJson.flatMap {
                    try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
                } ?? [:]
                func field(_ names: String...) -> String? {
                    for name in names {
                        if let value = input.first(where: { $0.key.lowercased() == name })?.value as? String,
                           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
                    }
                    return nil
                }
                if let summary = field("toolsummary", "tool_summary", "taskstatus", "tasksummary", "description") {
                    return summary
                }
                if let path = field("path", "file_path", "filepath", "targetfile") {
                    let file = URL(fileURLWithPath: path).lastPathComponent
                    switch AgentActivity.tool(named: name) {
                    case .coding: return "Editing " + file
                    case .reading: return "Reading " + file
                    default: break
                    }
                }
                if name.contains("search"), let query = field("query", "searchquery", "pattern") {
                    return "Searching for " + query
                }
                if name.contains("run_command") || name.contains("terminal") {
                    return AgentActivity.tool(named: name, arguments: field("commandline", "command") ?? "") == .testing
                        ? "Running tests" : "Running a terminal command"
                }
                return nil
            }

            var progress: String? {
                guard let name = tool?.name?.lowercased(),
                      name == "task_boundary" || name == "manage_task" else { return nil }
                return operation
            }

            var activity: AgentActivity? {
                guard let status else { return nil }
                if status.hasSuffix("WAITING") || status.hasSuffix("QUEUED") { return .waiting }
                if status.hasSuffix("GENERATING") { return .thinking }
                guard status.hasSuffix("RUNNING") || status.hasSuffix("PENDING"),
                      let type else { return nil }
                if type.contains("PLANNER_RESPONSE") || type.contains("THINKING") { return .thinking }
                return .tool(named: tool?.name ?? type, arguments: tool?.argumentsJson ?? "")
            }
        }
        let steps: [Step]?
    }

    private struct TranscriptEntry: Decodable {
        let step_index: Int
        let created_at: String?
        let input_tokens: Int?
        let output_tokens: Int?
    }

    private struct TranscriptTotals {
        let modificationDate: Date
        let bytes: Int
        let countsByDay: [Date: Int]
        let total: Int
    }

    private let appData: URL
    private let cacheFile: URL
    private let fileManager = FileManager.default
    private let decoder = JSONDecoder()
    private let session: URLSession
    private var transcripts: [URL: TranscriptTotals] = [:]
    private var transcriptTimeZone: TimeZone?

    public init(cacheDirectory: URL, appData: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".gemini/antigravity", isDirectory: true)) {
        self.appData = appData
        self.cacheFile = cacheDirectory.appendingPathComponent("antigravity-usage.json")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        config.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false]
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }

    public func usage(now: Date = Date()) async -> UsageSnapshot {
        let quota = await liveQuota(now: now)
        let totals = tokenTotals(now: now)
        var snapshot = quota ?? cachedQuota(now: now) ?? .placeholder
        if quota == nil {
            if snapshot.source == "placeholder" {
                snapshot.primary = nil
                snapshot.secondary = nil
            }
            snapshot.source = "antigravity-offline"
        }
        snapshot.yesterdayTokens = totals?.yesterday
        snapshot.cumulativeTokens = totals?.cumulative
        snapshot.tokenUsageSource = totals == nil ? nil : "antigravity-local"
        return snapshot
    }

    public func status() async -> AgentStatus {
        await work().status
    }

    public func work() async -> AgentWork {
        guard let hub = currentHub(),
              let result = await request(Trajectories.self, "GetAllCascadeTrajectories", hub: hub) else {
            return AgentWork(.offline)
        }
        let active = result.active.sorted {
            (parseDate($0.value.lastModifiedTime) ?? .distantPast)
                > (parseDate($1.value.lastModifiedTime) ?? .distantPast)
        }
        let tasks = await withTaskGroup(of: AgentTask.self) { group in
            for (id, summary) in active {
                group.addTask { await self.task(id: id, summary: summary, hub: hub) }
            }
            var collected: [String: AgentTask] = [:]
            for await task in group { collected[task.id] = task }
            return active.compactMap { collected[$0.key] }
        }
        return AgentWork(tasks: tasks)
    }

    private func task(id: String, summary: Trajectories.Summary, hub: Hub) async -> AgentTask {
        let count = max(0, summary.stepCount ?? 0)
        let steps: [Steps.Step]
        if count > 0, let result = await request(Steps.self, "GetCascadeTrajectorySteps", hub: hub, body: [
            "cascadeId": id, "stepOffset": max(0, count - 8), "maxSteps": 9
        ]) {
            steps = result.steps ?? []
        } else {
            steps = []
        }
        return Self.task(id: id, waiting: summary.isWaiting, steps: steps)
    }

    static func task(id: String, waiting: Bool, steps: [Steps.Step]) -> AgentTask {
        let latest = steps.last { $0.activity != nil }
        let phase = waiting ? AgentActivity.waiting : latest?.activity ?? .thinking
        let progress = steps.reversed().compactMap(\.progress).first
        let detail = latest?.operation ?? progress
        if let detail { return AgentTask(id: id, phase: phase, detail: detail) }

        // If a finished tool is the best evidence available, label it as finished.
        let previous = steps.reversed().compactMap(\.operation).first
        let context = previous.map { "Preparing next action. Previous step: " + $0 }
        return AgentTask(id: id, phase: phase, detail: phase == .thinking ? context : nil)
    }

    private func liveQuota(now: Date) async -> UsageSnapshot? {
        guard let hub = currentHub(),
              let envelope = await request(QuotaEnvelope.self, "RetrieveUserQuotaSummary", hub: hub) else {
            return nil
        }
        let buckets = envelope.response?.groups?.flatMap { $0.buckets ?? [] } ?? []
        func window(_ bucketID: String, minutes: Int) -> LimitWindow? {
            guard let bucket = buckets.first(where: { $0.bucketId == bucketID }),
                  let remaining = bucket.remainingFraction, remaining.isFinite else { return nil }
            let reset = parseDate(bucket.resetTime).map { Int($0.timeIntervalSince1970) }
            return LimitWindow(
                name: bucketID, usedPercent: UsageFormatting.clamp(100 * (1 - remaining)),
                windowMinutes: minutes, resetsAt: reset
            )
        }
        let primary = window("gemini-5h", minutes: 300)
        let secondary = window("gemini-weekly", minutes: 10_080)
        guard primary != nil || secondary != nil else { return nil }

        var snapshot = UsageSnapshot.placeholder
        snapshot.primary = primary
        snapshot.secondary = secondary
        snapshot.source = "antigravity"
        snapshot.fetchedAt = Int(now.timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? fileManager.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheFile, options: .atomic)
        }
        return snapshot
    }

    private func cachedQuota(now: Date) -> UsageSnapshot? {
        guard let data = try? Data(contentsOf: cacheFile),
              var cached = try? decoder.decode(UsageSnapshot.self, from: data),
              now.timeIntervalSince1970 - TimeInterval(cached.fetchedAt) < 24 * 60 * 60 else { return nil }
        func unexpired(_ window: LimitWindow?) -> LimitWindow? {
            guard let window, let reset = window.resetsAt,
                  TimeInterval(reset) > now.timeIntervalSince1970 else { return nil }
            return window
        }
        cached.primary = unexpired(cached.primary)
        cached.secondary = unexpired(cached.secondary)
        return cached
    }

    private func currentHub() -> Hub? {
        let directory = appData.appendingPathComponent("daemon", isDirectory: true)
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("hub_") && file.pathExtension == "json" {
            guard let bytes = try? Data(contentsOf: file),
                  let hub = try? decoder.decode(Hub.self, from: bytes),
                  file.lastPathComponent == "hub_\(hub.httpPort).json",
                  hub.isRunningGemini else { continue }
            return hub
        }
        return nil
    }

    private func request<Response: Decodable>(
        _ type: Response.Type, _ method: String, hub: Hub, body: [String: Any] = [:]
    ) async -> Response? {
        guard let url = URL(string: "http://127.0.0.1:\(hub.httpPort)/exa.language_server_pb.LanguageServerService/\(method)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(hub.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func tokenTotals(now: Date) -> (yesterday: Int, cumulative: Int)? {
        let brain = appData.appendingPathComponent("brain", isDirectory: true)
        let folders = (try? fileManager.contentsOfDirectory(at: brain, includingPropertiesForKeys: nil)) ?? []
        let calendar = Calendar.current
        if transcriptTimeZone != calendar.timeZone {
            transcripts.removeAll()
            transcriptTimeZone = calendar.timeZone
        }
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let files = folders.map { $0.appendingPathComponent(".system_generated/logs/transcript.jsonl") }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        var updated: [URL: TranscriptTotals] = [:]
        for file in files {
            guard let metadata = try? file.resourceValues(forKeys: keys),
                  let modified = metadata.contentModificationDate, let bytes = metadata.fileSize else { continue }
            if let previous = transcripts[file], previous.modificationDate == modified, previous.bytes == bytes {
                updated[file] = previous
                continue
            }
            guard let transcript = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? transcript.close() }
            guard let data = try? transcript.readToEnd() else { continue }
            var entries: [Int: (date: Date?, tokens: Int)] = [:]
            for line in data.split(separator: 10) {
                guard let entry = try? decoder.decode(TranscriptEntry.self, from: line),
                      entry.input_tokens != nil || entry.output_tokens != nil else { continue }
                entries[entry.step_index] = (parseDate(entry.created_at), max(0, entry.input_tokens ?? 0) + max(0, entry.output_tokens ?? 0))
            }
            var daily: [Date: Int] = [:]
            var total = 0
            for entry in entries.values {
                total += entry.tokens
                if let date = entry.date { daily[calendar.startOfDay(for: date), default: 0] += entry.tokens }
            }
            updated[file] = TranscriptTotals(modificationDate: modified, bytes: bytes, countsByDay: daily, total: total)
        }
        transcripts = updated
        guard !updated.isEmpty else { return nil }
        return (
            updated.values.reduce(0) { $0 + ($1.countsByDay[yesterday] ?? 0) },
            updated.values.reduce(0) { $0 + $1.total }
        )
    }

    private func parseDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return fractional.date(from: raw) ?? wholeSeconds.date(from: raw)
    }

    private let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter
    }()

    private let wholeSeconds = ISO8601DateFormatter()
}
