import AppKit
import CodexTouchBarCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let usageStore: UsageStore
    private let codexActivity: CodexActivityStore
    private let antigravity: AntigravityUsageStore
    private var provider: UsageProvider
    private var status = AgentStatus(.loading)
    private var antigravitySnapshot: UsageSnapshot?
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
        antigravity = AntigravityUsageStore(cacheDirectory: configuration.cacheFile.deletingLastPathComponent())
        provider = UserDefaults.standard.string(forKey: "selectedUsageProvider")
            .flatMap(UsageProvider.init(rawValue:)) ?? .codex
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.set(false, forKey: "DFRSystemModalShowsCloseBox")

        touchBarController.onSwitchProvider = { [weak self] in self?.switchProvider() }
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

    private func handleVisibilityChange(_ visible: Bool) {
        if visible && isPanelVisible {
            restorePanel()
            return
        }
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
        provider = provider.other
        UserDefaults.standard.set(provider.rawValue, forKey: "selectedUsageProvider")
        status = AgentStatus(.loading)
        render()
        if isPanelVisible { startRefresh() }
    }

    private func render() {
        let snapshot = provider == .codex ? currentSnapshot : antigravitySnapshot
        touchBarController.display(provider: provider, snapshot: snapshot ?? .placeholder, status: status)
    }

    private func refreshActivity() {
        guard activityTask == nil else { return }
        let observedProvider = provider
        activityTask = Task { [weak self] in
            guard let self else { return }
            let status: AgentStatus
            switch observedProvider {
            case .codex: status = await codexActivity.status()
            case .antigravity: status = await antigravity.status()
            }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.activityTask = nil
                let wasOffline = self.status.phase == .offline
                self.status = status
                self.render()
                if observedProvider == .antigravity, wasOffline != (status.phase == .offline) {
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
        if provider == .antigravity {
            remoteRefreshTask = Task { [weak self] in
                guard let self else { return }
                let snapshot = await antigravity.usage()
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.remoteRefreshTask = nil
                    self.antigravitySnapshot = snapshot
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
        let raw = ProcessInfo.processInfo.environment["CODEX_TOUCHBAR_TARGET_APPS"] ?? "Codex,ChatGPT,com.openai.codex"
        return Set(
            raw
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }
}
