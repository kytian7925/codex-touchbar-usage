import Foundation

public enum AgentActivity: String, Codable, Sendable {
    case loading = "Loading"
    case idle = "Idle"
    case done = "Done"
    case offline = "Offline"
    case thinking = "Thinking"
    case coding = "Coding"
    case testing = "Testing"
    case running = "Running"
    case reading = "Reading"
    case browsing = "Browsing"
    case reviewing = "Reviewing"
    case waiting = "Waiting"
    case working = "Working"

    public var isWorking: Bool {
        self != .idle && self != .done && self != .offline && self != .waiting && self != .loading
    }

    static func tool(named name: String, arguments: String = "") -> Self {
        let kind = name.lowercased()
        let input = arguments.prefix(8_192).lowercased()
        if kind.contains("review") { return .reviewing }
        if kind.contains("approval") || kind.contains("request_user_input") { return .waiting }
        if kind.contains("browser") || kind.contains("search") || kind.contains("read_url")
            || input.contains("tools.web__run(") {
            return .browsing
        }
        if ["read", "glob", "grep", "ls"].contains(kind) || kind.contains("read_file")
            || kind.contains("view_file") || kind.contains("list_directory") {
            return .reading
        }
        if ["edit", "write", "multiedit", "notebookedit"].contains(kind) || ["apply_patch", "filechange", "file_change", "edit_file", "replace_file", "write_file", "write_text(",
            "writefile(", "code_edit", "replace_file_content", "multi_replace_file_content"
        ].contains(where: { kind.contains($0) || input.contains($0) }) {
            return .coding
        }
        if kind.contains("test") || ["swift test", "pytest", "npm test", "cargo test", "go test ", "xcodebuild test"]
            .contains(where: { input.contains($0) }) {
            return .testing
        }
        if kind.contains("command") || kind == "exec" || kind == "bash" || kind.contains("terminal") {
            return .running
        }
        return .working
    }
}

public struct AgentStatus: Equatable, Sendable {
    public let phase: AgentActivity
    public let taskCount: Int
    public let detail: String?

    public init(_ phase: AgentActivity, taskCount: Int = 0, detail: String? = nil) {
        self.phase = phase
        self.taskCount = taskCount
        self.detail = Self.compact(detail)
    }

    static func toolDetail(_ arguments: String) -> String? {
        guard arguments.utf8.count < 64 * 1_024,
              let fields = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else {
            return nil
        }
        for key in ["toolSummary", "tool_summary", "description", "taskName", "TaskName", "title"] {
            if let detail = compact(fields[key] as? String) { return detail }
        }
        return nil
    }

    private static func compact(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw.components(separatedBy: .controlCharacters).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }
}

public struct AgentTask: Equatable, Sendable, Identifiable {
    public let id: String
    public let phase: AgentActivity
    public let detail: String?

    public init(id: String, phase: AgentActivity, detail: String?) {
        self.id = id
        self.phase = phase
        self.detail = AgentStatus(phase, detail: detail).detail
    }
}

public struct AgentWork: Equatable, Sendable {
    public let idlePhase: AgentActivity
    public let tasks: [AgentTask]

    public init(_ idlePhase: AgentActivity = .idle, tasks: [AgentTask] = []) {
        self.idlePhase = idlePhase
        self.tasks = tasks
    }

    public var status: AgentStatus {
        let primary = tasks.first { $0.phase.isWorking } ?? tasks.first
        return AgentStatus(primary?.phase ?? idlePhase, taskCount: tasks.count, detail: primary?.detail)
    }
}

public struct AgentTaskSelection {
    public private(set) var selected: AgentTask?

    public init() {}

    /// A selected description stays put while the agent continues to emit progress.
    public mutating func update(from work: AgentWork) {
        guard let selected else {
            self.selected = work.tasks.first
            return
        }
        if selected.detail == nil, let updated = work.tasks.first(where: { $0.id == selected.id }),
           updated.detail != nil {
            self.selected = updated
        }
    }

    public mutating func advance(in work: AgentWork) {
        let tasks = work.tasks.sorted { $0.id < $1.id }
        guard !tasks.isEmpty else {
            selected = nil
            return
        }
        if let index = tasks.firstIndex(where: { $0.id == selected?.id }) {
            selected = tasks[(index + 1) % tasks.count]
        } else {
            selected = tasks.first
        }
    }

    public func display(in work: AgentWork) -> AgentStatus {
        guard let selected else { return work.status }
        let present = work.tasks.contains { $0.id == selected.id }
        let phase: AgentActivity
        if present || work.idlePhase == .loading {
            phase = selected.phase
        } else {
            phase = work.idlePhase == .offline ? .offline : .done
        }
        return AgentStatus(phase, taskCount: work.tasks.count, detail: selected.detail)
    }

    public func position(in work: AgentWork) -> Int? {
        work.tasks.sorted { $0.id < $1.id }.firstIndex { $0.id == selected?.id }.map { $0 + 1 }
    }
}

public actor CodexActivityStore {
    private struct Sample {
        var cursor: Int
        var tracker: TurnTracker
    }

    private struct TurnTracker {
        struct Turn {
            let displayID: String
            let phase: AgentActivity
            let sequence: Int
            let detail: String?
        }

        private var turns: [String: Turn] = [:]
        private var finished: Set<String> = []
        private var callTurns: [String: String] = [:]
        private var focusedTurn: String?
        private var sequence = 0
        private var sawLifecycleEvent = false
        private static let unknownTurn = ""
        private static let scopedEvents: Set<String> = [
            "item_started", "item_completed", "user_message", "agent_reasoning",
            "task_complete", "task_failed", "turn_aborted"
        ]

        func tasks(in session: String) -> [AgentTask] {
            turns.values.sorted { $0.sequence > $1.sequence }.map { turn in
                AgentTask(id: session + ":" + turn.displayID, phase: turn.phase, detail: turn.detail)
            }
        }

        mutating func consume(_ line: Data) {
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = event["payload"] as? [String: Any],
                  let type = payload["type"] as? String else { return }
            let explicitTurn = payload["turn_id"] as? String ?? event["turn_id"] as? String
            let callID = payload["call_id"] as? String
            let turnID = explicitTurn ?? callID.flatMap { callTurns[$0] } ?? focusedTurn ?? Self.unknownTurn
            let kind = event["type"] as? String
            if let explicitTurn, kind == "event_msg", Self.scopedEvents.contains(type) {
                adoptProvisionalTurn(as: explicitTurn)
            }

            switch (kind, type) {
            case ("event_msg", "task_started"):
                sawLifecycleEvent = true
                finished.remove(turnID)
                if explicitTurn != nil { turns.removeValue(forKey: Self.unknownTurn) }
                set(.thinking, for: turnID)
            case ("event_msg", "task_complete"), ("event_msg", "task_failed"),
                 ("event_msg", "turn_aborted"):
                sawLifecycleEvent = true
                turns.removeValue(forKey: turnID)
                finished.insert(turnID)
                if focusedTurn == turnID || focusedTurn == Self.unknownTurn {
                    focusedTurn = turns.max { $0.value.sequence < $1.value.sequence }?.key
                }
            case ("event_msg", "user_message"), ("event_msg", "agent_reasoning"),
                 ("response_item", "reasoning"):
                update(.thinking, for: turnID)
            case ("response_item", "function_call"), ("response_item", "custom_tool_call"):
                let name = payload["name"] as? String ?? ""
                let arguments = payload["arguments"] as? String ?? payload["input"] as? String ?? ""
                if let callID { callTurns[callID] = turnID }
                update(.tool(named: name, arguments: arguments), for: turnID,
                       detail: AgentStatus.toolDetail(arguments))
            case ("response_item", "message"):
                if payload["role"] as? String == "assistant", payload["phase"] as? String == "commentary" {
                    setPublicProgress(payload, for: turnID)
                }
            case ("response_item", "function_call_output"), ("response_item", "custom_tool_call_output"):
                if let callID { callTurns.removeValue(forKey: callID) }
                if turns[turnID] != nil { update(.thinking, for: turnID) }
            case ("event_msg", "item_started"):
                if let item = payload["item"] as? [String: Any], let itemType = item["type"] as? String {
                    update(itemType.lowercased() == "reasoning" ? .thinking : .tool(named: itemType), for: turnID)
                }
            case ("event_msg", "item_completed"):
                if let item = payload["item"] as? [String: Any], let type = item["type"] as? String {
                    if type == "UserMessage" { update(.thinking, for: turnID) }
                    if type == "AgentMessage", item["phase"] as? String == "commentary" {
                        setPublicProgress(item, for: turnID)
                    }
                }
            default:
                break
            }
        }

        // The initial tail may begin after task_started. Attach its provisional state to
        // the first identified turn, keeping the visible task ID and pending tool ownership.
        private mutating func adoptProvisionalTurn(as turn: String) {
            guard !turn.isEmpty, !finished.contains(turn), turns[turn] == nil,
                  let provisional = turns.removeValue(forKey: Self.unknownTurn) else { return }
            turns[turn] = provisional
            callTurns = callTurns.mapValues { $0 == Self.unknownTurn ? turn : $0 }
            if focusedTurn == Self.unknownTurn { focusedTurn = turn }
        }

        private mutating func setPublicProgress(_ item: [String: Any], for turn: String) {
            let detail = item["content"] as? String
                ?? (item["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.first
            if let detail { update(turns[turn]?.phase ?? .thinking, for: turn, detail: detail) }
        }

        private mutating func update(_ phase: AgentActivity, for turn: String, detail: String? = nil) {
            guard !finished.contains(turn),
                  turns[turn] != nil || !sawLifecycleEvent || !turn.isEmpty else { return }
            set(phase, for: turn, detail: detail ?? turns[turn]?.detail)
        }

        private mutating func set(_ phase: AgentActivity, for turn: String, detail: String? = nil) {
            sequence += 1
            let displayID = turns[turn]?.displayID ?? (turn.isEmpty ? "provisional-\(sequence)" : turn)
            turns[turn] = Turn(displayID: displayID, phase: phase, sequence: sequence, detail: detail)
            focusedTurn = turn
        }
    }

    private let sessions: URL
    private let fileManager = FileManager.default
    private var samples: [URL: Sample] = [:]

    public init(codexHome: URL) {
        sessions = codexHome.appendingPathComponent("sessions", isDirectory: true)
    }

    public func status(now: Date = Date()) -> AgentStatus {
        work(now: now).status
    }

    public func work(now: Date = Date()) -> AgentWork {
        // The folder date is when a thread was created. Resumed threads keep writing to that folder.
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = fileManager.enumerator(
            at: sessions, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        ) else { return AgentWork() }
        let recent = files.compactMap { entry -> (URL, Date, Int)? in
            guard let file = entry as? URL,
                  file.pathExtension == "jsonl", file.lastPathComponent.hasPrefix("rollout-"),
                  let metadata = try? file.resourceValues(forKeys: keys),
                  let modified = metadata.contentModificationDate, let size = metadata.fileSize,
                  now.timeIntervalSince(modified) < 30 * 60 else { return nil }
            return (file, modified, size)
        }.sorted { $0.1 > $1.1 }

        let paths = Set(recent.map { $0.0 })
        samples = samples.filter { paths.contains($0.key) }
        let tasks = recent.flatMap { file, _, size -> [AgentTask] in
            if samples[file]?.cursor != size {
                samples[file] = Self.readChanges(in: file, size: size, previous: samples[file])
            }
            return samples[file]?.tracker.tasks(in: file.lastPathComponent) ?? []
        }
        return AgentWork(tasks: tasks)
    }

    private static func readChanges(in file: URL, size: Int, previous: Sample?) -> Sample? {
        let initialOffset = max(0, size - 4 * 1_024 * 1_024)
        let existing = previous.flatMap { $0.cursor <= size ? $0 : nil }
        var sample = existing ?? Sample(cursor: initialOffset, tracker: TurnTracker())
        guard let handle = try? FileHandle(forReadingFrom: file) else { return existing }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(sample.cursor))) != nil else { return existing }
        var discardFirstLine = existing == nil && initialOffset > 0
        var pending = Data()
        var bytesLeft = size - sample.cursor
        while bytesLeft > 0, let chunk = try? handle.read(upToCount: min(bytesLeft, 256 * 1_024)), !chunk.isEmpty {
            bytesLeft -= chunk.count
            pending.append(chunk)
            guard let newline = pending.lastIndex(of: 10) else { continue }
            let lines = pending[..<newline].split(separator: 10, omittingEmptySubsequences: false)
            let completeLines = discardFirstLine ? lines.dropFirst() : lines[...]
            for line in completeLines { sample.tracker.consume(line) }
            discardFirstLine = false
            let nextByte = pending.index(after: newline)
            sample.cursor += pending.distance(from: pending.startIndex, to: nextByte)
            pending.removeSubrange(pending.startIndex..<nextByte)
        }
        return discardFirstLine ? existing : sample
    }

    static func status(in lines: ArraySlice<Data>) -> AgentStatus {
        var tracker = TurnTracker()
        for line in lines { tracker.consume(line) }
        return AgentWork(tasks: tracker.tasks(in: "session")).status
    }
}
