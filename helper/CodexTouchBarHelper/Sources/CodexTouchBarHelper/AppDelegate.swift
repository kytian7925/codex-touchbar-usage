import AppKit
import CodexTouchBarCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private static let claudeCyclePreference = "includeClaudeInProviderCycle"

    private let usageStore: UsageStore
    private let codexActivity: CodexActivityStore
    private let antigravity: AntigravityUsageStore
    private let claude: ClaudeCodeStore
    private let placeholder = UsageSnapshot.placeholder
    private var provider: UsageProvider
    private var claudeAvailable: Bool
    private var wantsClaudeInCycle: Bool
    private var includesClaude: Bool { claudeAvailable && wantsClaudeInCycle }
    private var work = AgentWork(.loading)
    private var antigravitySnapshot: UsageSnapshot?
    private var claudeSnapshot: UsageSnapshot?
    private var menuBarItem: NSStatusItem?
    private var manuallyHidden = false
    private var activityTimer: Timer?
    private var activityTask: Task<Void, Never>?
    private let touchBarController = TouchBarController()
    private var frontmostMonitor: FrontmostAppMonitor?
    private var localRefreshTimer: Timer?
    private var remoteRefreshTimer: Timer?
    private var resetCardRefreshTimer: Timer?
    private var localRefreshTask: Task<Void, Never>?
    private var remoteRefreshTask: Task<Void, Never>?
    private var cachePreloadTask: Task<Void, Never>?
    private var currentSnapshot: UsageSnapshot?
    private var lastOfficialSnapshot: UsageSnapshot?
    private var lastRemoteFailureDescription: String?
    private var resetCardRefreshDeadline: Date?
    private var isPanelVisible = false
    private let localRefreshInterval: TimeInterval = 3
    private let remoteRefreshInterval: TimeInterval = 30
    private let resetCardRefreshInterval: TimeInterval = 8
    private let resetCardRefreshDuration: TimeInterval = 3 * 60

    init(configuration: UsageStoreConfiguration) {
        usageStore = UsageStore(configuration: configuration)
        codexActivity = CodexActivityStore(codexHome: configuration.codexHome)
        let cacheDirectory = configuration.cacheFile.deletingLastPathComponent()
        antigravity = AntigravityUsageStore(cacheDirectory: cacheDirectory)
        claude = ClaudeCodeStore(cacheDirectory: cacheDirectory)
        claudeAvailable = claude.isAvailable
        wantsClaudeInCycle = UserDefaults.standard.object(forKey: Self.claudeCyclePreference) as? Bool ?? true
        let saved = UserDefaults.standard.string(forKey: "selectedUsageProvider")
            .flatMap(UsageProvider.init(rawValue:)) ?? .codex
        provider = saved == .claude && !(claudeAvailable && wantsClaudeInCycle) ? .codex : saved
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.set(false, forKey: "DFRSystemModalShowsCloseBox")

        touchBarController.onSwitchProvider = { [weak self] in self?.switchProvider() }
        createMenuBarItem()
        render()

        let notifications = NSWorkspace.shared.notificationCenter
        notifications.addObserver(self, selector: #selector(restorePanel), name: NSWorkspace.didWakeNotification, object: nil)
        notifications.addObserver(self, selector: #selector(restorePanel), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

        let targetNames = targetApplicationNames()
        let monitor = FrontmostAppMonitor(targetNames: targetNames) { [weak self] visible in
            self?.handleVisibilityChange(visible)
        }
        frontmostMonitor = monitor
        monitor.start()
        preloadCachedUsage()
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        stopRefresh()
        cachePreloadTask?.cancel()
        touchBarController.hideImmediately()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    private func createMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Touch Bar Usage")
        item.button?.toolTip = "Touch Bar Usage"
        let menu = NSMenu()
        for (title, selector) in [("Show Touch Bar", #selector(showPanel)),
                                  ("Hide Touch Bar", #selector(hidePanel)),
                                  ("Connect Claude Code…", #selector(connectClaude))] {
            let entry = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        let cycleItem = NSMenuItem(title: "Switch Between", action: nil, keyEquivalent: "")
        let cycleMenu = NSMenu(title: "Switch Between")
        for (title, shouldIncludeClaude) in [("Codex + Gemini", false),
                                            ("Codex + Gemini + Claude Code", true)] {
            let choice = NSMenuItem(title: title, action: #selector(selectProviderCycle(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = shouldIncludeClaude
            cycleMenu.addItem(choice)
        }
        cycleItem.submenu = cycleMenu
        menu.addItem(cycleItem)
        item.menu = menu
        menuBarItem = item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(selectProviderCycle(_:)),
              let shouldIncludeClaude = menuItem.representedObject as? Bool else { return true }
        let available = claude.isAvailable
        if available != claudeAvailable {
            claudeAvailable = available
            render()
        }
        menuItem.state = shouldIncludeClaude == includesClaude ? .on : .off
        return !shouldIncludeClaude || claudeAvailable
    }

    @objc private func selectProviderCycle(_ sender: NSMenuItem) {
        guard let shouldIncludeClaude = sender.representedObject as? Bool else { return }
        claudeAvailable = claude.isAvailable
        guard !shouldIncludeClaude || claudeAvailable else { return }
        wantsClaudeInCycle = shouldIncludeClaude
        UserDefaults.standard.set(shouldIncludeClaude, forKey: Self.claudeCyclePreference)

        if provider == .claude && !includesClaude {
            selectProvider(.codex)
        } else {
            render()
        }
    }

    @objc private func showPanel() {
        manuallyHidden = false
        if isPanelVisible {
            restorePanel()
        } else {
            handleVisibilityChange(true)
        }
    }

    @objc private func hidePanel() {
        manuallyHidden = true
        handleVisibilityChange(false)
    }

    @objc private func connectClaude() {
        guard let executable = Bundle.main.executableURL else { return }
        let alert = NSAlert()
        do {
            let hasQuotaBridge = try claude.connect(executable: executable)
            claudeAvailable = true
            render()
            alert.messageText = "Claude Code connected"
            alert.informativeText = hasQuotaBridge
                ? "Open a local Claude Code session to start reporting activity and available quotas."
                : "Activity is enabled. Your existing Claude Code status line can forward its JSON to this app to enable quotas. See the project's README."
        } catch {
            alert.messageText = "Claude Code settings could not be updated"
            alert.informativeText = error.localizedDescription
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func handleVisibilityChange(_ matches: Bool) {
        let visible = matches && !manuallyHidden
        guard visible != isPanelVisible else { return }
        isPanelVisible = visible

        if visible {
            touchBarController.show()
            startRefresh()
        } else {
            stopRefresh()
            touchBarController.hideAnimated()
        }
    }

    @objc private func restorePanel() {
        guard isPanelVisible else { return }
        touchBarController.restore()
        refreshActivity()
    }

    private func switchProvider() {
        claudeAvailable = claude.isAvailable
        selectProvider(provider.next(includingClaude: includesClaude))
    }

    private func selectProvider(_ next: UsageProvider) {
        provider = next
        UserDefaults.standard.set(provider.rawValue, forKey: "selectedUsageProvider")
        work = AgentWork(.loading)
        render()
        if isPanelVisible { startRefresh() }
    }

    private func render() {
        let snapshot: UsageSnapshot?
        switch provider {
        case .codex: snapshot = currentSnapshot
        case .antigravity: snapshot = antigravitySnapshot
        case .claude: snapshot = claudeSnapshot
        }
        touchBarController.display(provider: provider, snapshot: snapshot ?? placeholder,
                                   work: work, includingClaude: includesClaude)
    }

    private func refreshActivity() {
        guard activityTask == nil else { return }
        let observedProvider = provider
        activityTask = Task { [weak self] in
            guard let self else { return }
            let work: AgentWork
            switch observedProvider {
            case .codex: work = await codexActivity.work()
            case .antigravity: work = await antigravity.work()
            case .claude:
                let claude = self.claude
                work = await Task.detached(priority: .utility) { claude.work() }.value
            }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.activityTask = nil
                let wasOffline = self.work.status.phase == .offline
                self.work = work
                self.render()
                if observedProvider == .antigravity, wasOffline != (work.status.phase == .offline) {
                    self.refreshRemoteUsage()
                }
            }
        }
    }

    private func startRefresh() {
        stopRefresh()
        refreshActivity()
        activityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshActivity()
        }
        activityTimer?.tolerance = 0.35
        refreshRemoteUsage()

        if provider == .codex {
            refreshLocalUsage()
            localRefreshTimer = Timer.scheduledTimer(withTimeInterval: localRefreshInterval, repeats: true) { [weak self] _ in
                self?.refreshLocalUsage()
            }
            localRefreshTimer?.tolerance = 0.5
            resumeResetCardRefreshIfNeeded()
        }

        let refreshInterval = provider == .codex ? remoteRefreshInterval : 60
        remoteRefreshTimer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            self?.refreshRemoteUsage()
        }
        remoteRefreshTimer?.tolerance = 3
    }

    private func stopRefresh() {
        activityTimer?.invalidate()
        activityTimer = nil
        activityTask?.cancel()
        activityTask = nil
        localRefreshTimer?.invalidate()
        localRefreshTimer = nil
        remoteRefreshTimer?.invalidate()
        remoteRefreshTimer = nil
        resetCardRefreshTimer?.invalidate()
        resetCardRefreshTimer = nil
        localRefreshTask?.cancel()
        localRefreshTask = nil
        remoteRefreshTask?.cancel()
        remoteRefreshTask = nil
    }

    private func refreshLocalUsage() {
        localRefreshTask?.cancel()
        localRefreshTask = Task { [weak self] in
            guard let self else { return }
            let snapshot = usageStore.resolveLocalTokenUsage()
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled, let currentSnapshot = self.currentSnapshot else { return }
                self.currentSnapshot = currentSnapshot.mergingLocalTokenUsage(from: snapshot)
                self.render()
            }
        }
    }

    private func preloadCachedUsage() {
        cachePreloadTask = Task { [weak self] in
            guard let self, let snapshot = try? usageStore.resolveCachedUsage() else { return }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.currentSnapshot == nil else { return }
                self.currentSnapshot = snapshot
                if snapshot.source == "app-server" || snapshot.source == "remote" {
                    self.lastOfficialSnapshot = snapshot
                }
                if self.isPanelVisible, self.provider == .codex {
                    self.render()
                }
            }
        }
    }

    private func refreshRemoteUsage() {
        guard remoteRefreshTask == nil else { return }
        let observedProvider = provider
        if observedProvider != .codex {
            remoteRefreshTask = Task { [weak self] in
                guard let self else { return }
                let snapshot: UsageSnapshot
                if observedProvider == .antigravity {
                    snapshot = await antigravity.usage()
                } else {
                    let claude = self.claude
                    snapshot = await Task.detached(priority: .utility) { claude.usage() }.value
                }
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.remoteRefreshTask = nil
                    if observedProvider == .antigravity { self.antigravitySnapshot = snapshot }
                    else { self.claudeSnapshot = snapshot }
                    self.render()
                }
            }
            return
        }
        remoteRefreshTask = Task { [weak self] in
            guard let self else { return }

            do {
                let snapshot = try await usageStore.resolveUsage(allowRemote: true, cacheMaxAge: 0)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.remoteRefreshTask = nil
                    guard snapshot.source == "app-server" || snapshot.source == "remote" || self.currentSnapshot == nil else {
                        self.logRemoteFallback(snapshot)
                        return
                    }
                    self.lastRemoteFailureDescription = nil
                    let previous = self.lastOfficialSnapshot
                    let stabilized = previous?.stabilizingQuota(from: snapshot) ?? snapshot
                    if let previous {
                        let consumedResetCredit = snapshot.consumedResetCredit(since: previous)
                        let quotaCycleAdvanced = stabilized.advancedPrimaryQuotaCycle(since: previous)
                        if consumedResetCredit && !quotaCycleAdvanced {
                            self.beginResetCardRefresh()
                        } else if quotaCycleAdvanced {
                            self.endResetCardRefresh()
                        }
                    }
                    self.lastOfficialSnapshot = stabilized
                    self.currentSnapshot = stabilized
                    self.render()
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.remoteRefreshTask = nil
                }
                NSLog("CodexTouchBarHelper: remote refresh failed: \(error.localizedDescription)")
            }
        }
    }

    private func beginResetCardRefresh() {
        resetCardRefreshDeadline = Date().addingTimeInterval(resetCardRefreshDuration)
        scheduleResetCardRefreshTimer()
    }

    private func resumeResetCardRefreshIfNeeded() {
        guard let deadline = resetCardRefreshDeadline, deadline > Date() else {
            endResetCardRefresh()
            return
        }
        scheduleResetCardRefreshTimer()
    }

    private func scheduleResetCardRefreshTimer() {
        guard isPanelVisible, provider == .codex else { return }
        resetCardRefreshTimer?.invalidate()
        resetCardRefreshTimer = Timer.scheduledTimer(withTimeInterval: resetCardRefreshInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard let deadline = self.resetCardRefreshDeadline, deadline > Date() else {
                self.endResetCardRefresh()
                return
            }
            self.refreshRemoteUsage()
        }
        resetCardRefreshTimer?.tolerance = 1
    }

    private func endResetCardRefresh() {
        resetCardRefreshTimer?.invalidate()
        resetCardRefreshTimer = nil
        resetCardRefreshDeadline = nil
    }

    private func logRemoteFallback(_ snapshot: UsageSnapshot) {
        let description = snapshot.error ?? "official usage unavailable; using local session fallback"
        guard description != lastRemoteFailureDescription else { return }
        lastRemoteFailureDescription = description
        NSLog("CodexTouchBarHelper: official refresh unavailable: \(description)")
    }

    private func targetApplicationNames() -> Set<String> {
        let raw = ProcessInfo.processInfo.environment["CODEX_TOUCHBAR_TARGET_APPS"] ?? "*"
        return Set(
            raw
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }
}
