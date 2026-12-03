import Foundation
import XCTest
@testable import CodexTouchBarCore

final class ProviderStatusTests: XCTestCase {
    func testTaskAndLongDescriptionStayPinnedAcrossPollsAndCompletion() {
        let beginning = String(repeating: "Comparing the generated reference. ", count: 12)
        let detail = beginning + "Inspect the last line."
        let first = AgentTask(id: "a", phase: .reading, detail: detail)
        let second = AgentTask(id: "b", phase: .coding, detail: "Updating the renderer.")
        var selection = AgentTaskSelection()
        selection.update(from: AgentWork(tasks: [first, second]))
        let newer = AgentTask(id: "a", phase: .thinking, detail: "New operation.")
        let changed = AgentWork(tasks: [second, newer])
        selection.update(from: changed)
        XCTAssertEqual(selection.display(in: changed).detail, detail)
        XCTAssertEqual(selection.display(in: changed).phase, .reading)

        let finished = AgentWork(tasks: [second])
        selection.update(from: finished)
        XCTAssertEqual(selection.display(in: finished).phase, .done)
        XCTAssertEqual(selection.display(in: finished).detail, detail)
        selection.advance(in: finished)
        XCTAssertEqual(selection.display(in: finished).detail, second.detail)
    }

    func testAntigravityUsesCurrentOperationEvenWhenNoSummaryWasProvided() throws {
        let data = Data(#"""
            {"steps":[{"type":"CORTEX_STEP_TYPE_CODE_ACTION","status":"CORTEX_STEP_STATUS_RUNNING",
            "metadata":{"toolCall":{"name":"edit_file","argumentsJson":"{\"Path\":\"/fake/work/Avatar.swift\"}"}}}]}
            """#.utf8)
        let steps = try XCTUnwrap(JSONDecoder().decode(AntigravityUsageStore.Steps.self, from: data).steps)
        let task = AntigravityUsageStore.task(id: "gemini", waiting: false, steps: steps)
        XCTAssertEqual(task.phase, .coding)
        XCTAssertEqual(task.detail, "Editing Avatar.swift")
    }

    func testClaudeDetectsUsageAndRetainsConcurrentSessions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("settings")
        let store = ClaudeCodeStore(cacheDirectory: dir, configDirectory: config)
        XCTAssertFalse(store.isAvailable)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let settings = config.appendingPathComponent("settings.json")
        let existing = #"{"statusLine":{"type":"command","command":"echo existing"},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo existing hook"}]}]}}"#
        try Data(existing.utf8).write(to: settings)
        XCTAssertFalse(try store.connect(executable: URL(fileURLWithPath: "/path to/CodexTouchBarHelper")))
        XCTAssertFalse(try store.connect(executable: URL(fileURLWithPath: "/path to/CodexTouchBarHelper")))
        XCTAssertTrue(store.isAvailable)
        let connected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        XCTAssertEqual((connected["statusLine"] as? [String: String])?["command"], "echo existing")
        let hooks = try XCTUnwrap(connected["hooks"] as? [String: [[String: Any]]])
        XCTAssertEqual(hooks["Stop"]?.count, 2)
        XCTAssertEqual(hooks["PreToolUse"]?.count, 1)

        try store.receiveHook(Data(#"{"session_id":"one","hook_event_name":"UserPromptSubmit"}"#.utf8))
        try store.receiveHook(Data(#"{"session_id":"two","hook_event_name":"PreToolUse","tool_name":"Edit","tool_input":{"file_path":"/private/example.swift"}}"#.utf8))
        XCTAssertEqual(Set(store.work().tasks.map(\.id)), ["one", "two"])
        XCTAssertEqual(store.work().tasks.first { $0.id == "two" }?.detail, "Editing example.swift")
        try store.receiveHook(Data(#"{"session_id":"one","hook_event_name":"Stop"}"#.utf8))
        XCTAssertEqual(store.work().tasks.map(\.id), ["two"])
        let future = Int(Date().timeIntervalSince1970) + 3600
        try store.receiveStatusLine(Data("""
            {"rate_limits":{"five_hour":{"used_percentage":20,"resets_at":\(future)}}}
            """.utf8))
        XCTAssertEqual(store.usage().primary?.usedPercent, 20)
    }

    func testCodexStatusFollowsTurnAndToolEvents() {
        let events = [
            #"{"type":"event_msg","payload":{"type":"task_started"}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch"}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call_output"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"swift test"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_complete"}}"#
        ].map { Data($0.utf8) }
        let phases: [AgentActivity] = [.thinking, .coding, .thinking, .testing, .idle]
        for (index, expected) in phases.enumerated() {
            XCTAssertEqual(CodexActivityStore.status(in: events.prefix(index + 1)).phase, expected)
        }
    }

    func testResumedRolloutDoesNotLeaveAProvisionalTaskAfterCompletion() async throws {
        // The reader starts mid-turn, after the original task_started event.
        let events = [
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"call-1"}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","turn_id":"active","item":{"type":"AgentMessage","phase":"commentary","content":"Checking the fix"}}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"call-1"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"active"}}"#
        ].map { Data($0.utf8) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = sessions.appendingPathComponent("rollout-resumed.jsonl")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let store = CodexActivityStore(codexHome: root)
        let expected: [AgentStatus] = [
            AgentStatus(.running, taskCount: 1),
            AgentStatus(.running, taskCount: 1, detail: "Checking the fix"),
            AgentStatus(.thinking, taskCount: 1, detail: "Checking the fix"),
            AgentStatus(.idle)
        ]
        var provisionalID: String?
        for (event, status) in zip(events, expected) {
            try handle.write(contentsOf: event + Data([10]))
            let work = await store.work()
            XCTAssertEqual(work.status, status)
            if let task = work.tasks.first {
                if provisionalID == nil { provisionalID = task.id }
                XCTAssertEqual(task.id, provisionalID)
            }
        }
    }

    func testFinishingAnOlderCodexTurnLeavesTheOtherTurnThinking() {
        let events = [
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"first"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"second"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"commentary","content":[{"text":"Tuning pet frame animation"}]}}"#,
            #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"first"}}"#
        ].map { Data($0.utf8) }
        XCTAssertEqual(CodexActivityStore.status(in: events.prefix(2)), AgentStatus(.thinking, taskCount: 2))
        XCTAssertEqual(CodexActivityStore.status(in: events[...]),
                       AgentStatus(.thinking, taskCount: 1, detail: "Tuning pet frame animation"))
    }

    func testAntigravityRetainsBusyConversationWhenAnotherFinishes() throws {
        let data = Data(#"""
            {
              "trajectorySummaries": {
                "finished": {"status": "CASCADE_RUN_STATUS_IDLE"},
                "working": {"status": "CASCADE_RUN_STATUS_BUSY"}
              }
            }
            """#.utf8)
        let summaries = try JSONDecoder().decode(AntigravityUsageStore.Trajectories.self, from: data)
        XCTAssertEqual(Set(summaries.active.keys), ["working"])
        XCTAssertTrue(summaries.active["working"]?.isRunning == true)
        XCTAssertEqual(AntigravityUsageStore.Steps.Step(
            type: "CORTEX_STEP_TYPE_PLANNER_RESPONSE", status: "CORTEX_STEP_STATUS_GENERATING", metadata: nil
        ).activity, .thinking)
        XCTAssertEqual(AntigravityUsageStore.Steps.Step(
            type: "CORTEX_STEP_TYPE_FILE_CHANGE", status: "CORTEX_STEP_STATUS_RUNNING", metadata: nil
        ).activity, .coding)
    }

    func testCodexKeepsSeparateSessionsActiveWhileProcessingAppendedEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let calendar = Calendar.current
        let originalDate = try XCTUnwrap(calendar.date(byAdding: .day, value: -5, to: Date()))
        let date = calendar.dateComponents([.year, .month, .day], from: originalDate)
        let folder = root.appendingPathComponent(String(
            format: "sessions/%04d/%02d/%02d", date.year!, date.month!, date.day!
        ))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = folder.appendingPathComponent("rollout-first.jsonl")
        let currentDate = calendar.dateComponents([.year, .month, .day], from: Date())
        let currentFolder = root.appendingPathComponent(String(
            format: "sessions/%04d/%02d/%02d", currentDate.year!, currentDate.month!, currentDate.day!
        ))
        try FileManager.default.createDirectory(at: currentFolder, withIntermediateDirectories: true)
        let second = currentFolder.appendingPathComponent("rollout-second.jsonl")
        let started = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"# + "\n"
        try Data(started.utf8).write(to: first)
        try Data(started.utf8).write(to: second)

        let store = CodexActivityStore(codexHome: root)
        let both = await store.status()
        XCTAssertEqual(both, AgentStatus(.thinking, taskCount: 2))
        let handle = try FileHandle(forWritingTo: second)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let complete = #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1"}}"#
        try handle.write(contentsOf: Data(complete.utf8))
        let incompleteLine = await store.status()
        XCTAssertEqual(incompleteLine, AgentStatus(.thinking, taskCount: 2))
        try handle.write(contentsOf: Data([10]))
        let afterCompletion = await store.status()
        XCTAssertEqual(afterCompletion, AgentStatus(.thinking, taskCount: 1))
    }

    func testAntigravityOfflineRetainsOnlyUnexpiredQuotaAndCountsUniqueLocalSteps() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let appData = directory.appendingPathComponent("app")
        let cache = directory.appendingPathComponent("cache")
        let logs = appData.appendingPathComponent("brain/test/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)

        let now = Date()
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: now))
        let date = ISO8601DateFormatter().string(from: yesterday)
        let transcript = """
        {"step_index":1,"created_at":"\(date)","input_tokens":50,"output_tokens":3}
        {"step_index":1,"created_at":"\(date)","input_tokens":50,"output_tokens":7}
        {"step_index":2,"created_at":"\(date)","content":"no usage fields"}
        """
        try Data(transcript.utf8).write(to: logs.appendingPathComponent("transcript.jsonl"))

        var cached = UsageSnapshot.placeholder
        cached.source = "antigravity"
        cached.fetchedAt = Int(now.timeIntervalSince1970) - 1_800
        cached.primary = LimitWindow(
            name: "gemini-5h", usedPercent: 10, windowMinutes: 300, resetsAt: cached.fetchedAt + 60
        )
        cached.secondary = LimitWindow(
            name: "gemini-weekly", usedPercent: 20, windowMinutes: 10_080, resetsAt: cached.fetchedAt + 7_200
        )
        try JSONEncoder().encode(cached).write(to: cache.appendingPathComponent("antigravity-usage.json"))

        let store = AntigravityUsageStore(cacheDirectory: cache, appData: appData)
        let snapshot = await store.usage(now: now)
        let status = await store.status()
        XCTAssertEqual(status, AgentStatus(.offline))
        XCTAssertEqual(snapshot.source, "antigravity-offline")
        XCTAssertNil(snapshot.primary)
        XCTAssertEqual(snapshot.secondary?.usedPercent, 20)
        XCTAssertEqual(snapshot.yesterdayTokens, 57)
        XCTAssertEqual(snapshot.cumulativeTokens, 57)
    }
}
