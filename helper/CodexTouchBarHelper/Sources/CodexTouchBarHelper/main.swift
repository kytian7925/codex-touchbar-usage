import AppKit
import CodexTouchBarCore
import Foundation

let arguments = Set(CommandLine.arguments.dropFirst())
let configuration = UsageStoreConfiguration()

if arguments.contains("--claude-hook") || arguments.contains("--claude-statusline")
    || arguments.contains("--connect-claude") {
    let claude = ClaudeCodeStore(cacheDirectory: configuration.cacheFile.deletingLastPathComponent())
    do {
        if arguments.contains("--connect-claude"), let executable = Bundle.main.executableURL {
            let enabled = try claude.connect(executable: executable)
            print(enabled ? "Claude Code activity and quota connected" : "Claude Code activity connected. Existing status line kept.")
        } else {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            if arguments.contains("--claude-hook") { try claude.receiveHook(data) }
            else { try claude.receiveStatusLine(data) }
        }
    } catch {
        if arguments.contains("--connect-claude") {
            fputs("Unable to connect Claude Code: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
    }
    exit(0)
}

if arguments.contains("--rebuild-token-stats") {
    let stats = TokenStatsStore(
        codexHome: configuration.codexHome,
        cacheFile: configuration.tokenStatsCacheFile
    ).load(fullScan: true)
    let data = try JSONEncoder().encode(stats)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit(0)
}

if arguments.contains("--once-providers-json") {
    struct Providers: Codable {
        let codexActivity: AgentActivity
        let codexActiveTasks: Int
        let antigravityActivity: AgentActivity
        let antigravityActiveTasks: Int
        let antigravityUsage: UsageSnapshot
        let claudeDetected: Bool
        let claudeActivity: AgentActivity?
        let claudeActiveTasks: Int?
    }

    let antigravity = AntigravityUsageStore(cacheDirectory: configuration.cacheFile.deletingLastPathComponent())
    async let codexStatus = CodexActivityStore(codexHome: configuration.codexHome).status()
    async let antigravityStatus = antigravity.status()
    async let antigravityUsage = antigravity.usage()
    let (codex, gemini, usage) = await (codexStatus, antigravityStatus, antigravityUsage)
    let claude = ClaudeCodeStore(cacheDirectory: configuration.cacheFile.deletingLastPathComponent())
    let detected = claude.isAvailable
    let claudeStatus = detected ? claude.work().status : nil
    let result = Providers(
        codexActivity: codex.phase, codexActiveTasks: codex.taskCount,
        antigravityActivity: gemini.phase, antigravityActiveTasks: gemini.taskCount, antigravityUsage: usage,
        claudeDetected: detected, claudeActivity: claudeStatus?.phase, claudeActiveTasks: claudeStatus?.taskCount
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    FileHandle.standardOutput.write(try encoder.encode(result))
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit(0)
}

if arguments.contains("--once-json") {
    do {
        let snapshot = try await UsageStore(configuration: configuration).resolveUsage(
            allowRemote: !arguments.contains("--no-remote"),
            cacheMaxAge: arguments.contains("--no-remote") ? 60 : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(0)
    } catch {
        fputs("CodexTouchBarHelper: \(error.localizedDescription)\n", stderr)
        exit(2)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate(configuration: configuration)
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
