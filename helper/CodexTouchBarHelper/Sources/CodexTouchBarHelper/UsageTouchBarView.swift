import AppKit
import CodexTouchBarCore

final class UsageTouchBarView: NSView {
    private(set) var provider: UsageProvider = .codex
    private var work = AgentWork(.loading)
    private var selections: [UsageProvider: AgentTaskSelection] = [:]
    private var includingClaude = false
    private var status: AgentStatus { work.status }
    private var showsActivity: Bool { panelSelector.selectedSegment == 1 }
    private var detailText: NSAttributedString?
    private var detailWidth: CGFloat = 0
    private var scrollStarted: TimeInterval = 0
    private var scrollTimer: Timer?
    private var animationTimer: Timer?
    private var animationFrame = 0
    private var panelVisible = false
    private let panelSelector = NSSegmentedControl(labels: ["Usage", "Activity"], trackingMode: .selectOne, target: nil, action: nil)
    var onSwitchProvider: (() -> Void)?
    private let petButton = NSButton(frame: NSRect(x: 2, y: 0, width: 48, height: 30))
    private let taskButton = NSButton(frame: NSRect(x: 260, y: 2, width: 80, height: 26))
    private var activityDividerX: CGFloat { taskButton.isHidden ? 253 : taskButton.frame.maxX + 6 }
    private var detailRect: NSRect {
        let left = activityDividerX + 10
        return NSRect(x: left, y: 7, width: 612 - left, height: 16)
    }

    private(set) var snapshot: UsageSnapshot = .placeholder {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 636, height: 30) }

    private let activityFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private let labelFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12.7, weight: .semibold)
    private let smallMonoFont = NSFont.monospacedDigitSystemFont(ofSize: 11.2, weight: .medium)
    private let tokenFont = NSFont.systemFont(ofSize: 10.8, weight: .semibold)

    private let white = NSColor(calibratedWhite: 0.94, alpha: 1)
    private let muted = NSColor(calibratedWhite: 0.78, alpha: 0.96)
    private let emptyFill = NSColor(calibratedRed: 0.15, green: 0.18, blue: 0.15, alpha: 1)
    private let emptyStroke = NSColor(calibratedRed: 0.25, green: 0.30, blue: 0.23, alpha: 0.9)
    private let green = NSColor(calibratedRed: 0.72, green: 1.0, blue: 0.38, alpha: 1)
    private let blue = NSColor(srgbRed: 0.45, green: 0.77, blue: 1, alpha: 1)
    private let coral = NSColor(srgbRed: 1, green: 0.61, blue: 0.44, alpha: 1)

    private var providerAccent: NSColor {
        switch provider {
        case .codex: return green
        case .antigravity: return blue
        case .claude: return coral
        }
    }
    private let greenTop = NSColor(calibratedRed: 0.91, green: 1.0, blue: 0.68, alpha: 0.92)
    private let warning = NSColor(calibratedRed: 1.0, green: 0.76, blue: 0.28, alpha: 1)
    private let danger = NSColor(calibratedRed: 1.0, green: 0.36, blue: 0.32, alpha: 1)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        alphaValue = 0

        petButton.isBordered = false
        petButton.imagePosition = .imageOnly
        petButton.imageScaling = .scaleNone
        petButton.target = self
        petButton.action = #selector(switchProvider)
        addSubview(petButton)

        panelSelector.frame = NSRect(x: 55, y: 3, width: 115, height: 24)
        panelSelector.segmentStyle = .rounded
        panelSelector.appearance = NSAppearance(named: .darkAqua)
        panelSelector.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        panelSelector.setWidth(44, forSegment: 0)
        panelSelector.setWidth(65, forSegment: 1)
        panelSelector.selectedSegment = 0
        panelSelector.target = self
        panelSelector.action = #selector(switchPanel)
        panelSelector.setAccessibilityLabel("Select usage or activity")
        panelSelector.setToolTip("Quota and tokens", forSegment: 0)
        panelSelector.setToolTip("Current activity", forSegment: 1)
        addSubview(panelSelector)

        taskButton.title = "Next ›"
        taskButton.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        taskButton.bezelStyle = .rounded
        taskButton.appearance = panelSelector.appearance
        taskButton.target = self
        taskButton.action = #selector(nextTask)
        taskButton.isHidden = true
        addSubview(taskButton)
        updatePetButton()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func display(provider: UsageProvider, snapshot: UsageSnapshot, work: AgentWork, includingClaude: Bool) {
        let changedProvider = self.provider != provider
        let changedCycle = self.includingClaude != includingClaude
        let changedWork = self.work != work
        self.provider = provider
        self.includingClaude = includingClaude
        self.work = work
        if self.snapshot != snapshot { self.snapshot = snapshot }
        if changedProvider || changedCycle || changedWork {
            updateAnimation()
            updatePetButton()
            if showsActivity {
                updateTaskDisplay(resetScroll: changedProvider)
            } else {
                updatePanelSelector()
            }
            needsDisplay = true
        }
    }

    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        updateAnimation()
        updateScrollTimer()
    }

    private func updateAnimation() {
        let animate = panelVisible && status.phase.isWorking && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate, animationTimer == nil {
            let timer = Timer(timeInterval: 0.14, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                self.animationFrame = (self.animationFrame + 1) % 48
                self.updatePetImage()
            }
            animationTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !animate, animationTimer != nil {
            animationTimer?.invalidate()
            animationTimer = nil
            animationFrame = 0
            updatePetButton()
        }
    }

    @objc private func switchProvider() {
        onSwitchProvider?()
    }

    @objc private func switchPanel() {
        updatePanelSelector()
        updateTaskDisplay(resetScroll: true)
        needsDisplay = true
    }

    @objc private func nextTask() {
        selections[provider, default: AgentTaskSelection()].advance(in: work)
        updateTaskDisplay(resetScroll: true)
        needsDisplay = true
    }

    private func updatePanelSelector() {
        let activity = status.phase
        let showsPhase = !showsActivity && (activity.isWorking || activity == .waiting)
        let label = showsPhase ? activity.rawValue : "Activity"
        if panelSelector.label(forSegment: 1) != label {
            panelSelector.setLabel(label, forSegment: 1)
        }
        panelSelector.setToolTip(showsPhase ? "Activity: \(activity.rawValue)" : "Current activity", forSegment: 1)
    }

    private func updateTaskDisplay(resetScroll: Bool) {
        taskButton.isHidden = !showsActivity || work.tasks.isEmpty
        if showsActivity, work.idlePhase != .loading {
            selections[provider, default: AgentTaskSelection()].update(from: work)
        }

        let selection = selections[provider] ?? AgentTaskSelection()
        let position = selection.position(in: work)
        let title: String
        if let position, work.tasks.count > 1 { title = "\(position)/\(work.tasks.count) ›" }
        else if position != nil { title = "Refresh" }
        else { title = "Next ›" }
        if taskButton.title != title { taskButton.title = title }
        taskButton.setAccessibilityLabel(title == "Refresh" ? "Refresh selected task details" : "Show next task")
        taskButton.toolTip = title == "Refresh" ? "Read the latest action for this task" : "Show the next running task"

        let displayed = selection.display(in: work)
        let detail = displayed.detail ?? fallbackDetail(for: displayed.phase)
        if detailText?.string != detail {
            detailText = NSAttributedString(string: detail, attributes: [.font: labelFont, .foregroundColor: white])
            detailWidth = ceil(detailText?.size().width ?? 0)
            scrollStarted = ProcessInfo.processInfo.systemUptime
            setAccessibilityValue(detail)
        }
        if resetScroll { scrollStarted = ProcessInfo.processInfo.systemUptime }
        updateScrollTimer()
    }

    private func updateScrollTimer() {
        let shouldScroll = panelVisible && showsActivity && scrollOffset < scrollDistance
        if shouldScroll, scrollTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                self.setNeedsDisplay(self.detailRect.insetBy(dx: 0, dy: -2))
                self.updateScrollTimer()
            }
            scrollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !shouldScroll {
            scrollTimer?.invalidate()
            scrollTimer = nil
        }
    }

    private var scrollDistance: CGFloat { max(0, detailWidth - detailRect.width) }

    private var scrollOffset: CGFloat {
        let elapsed = ProcessInfo.processInfo.systemUptime - scrollStarted
        return min(scrollDistance, max(0, elapsed - 1.5) * 24)
    }

    private func fallbackDetail(for activity: AgentActivity) -> String {
        switch activity {
        case .idle: return "No active tasks"
        case .done: return "Task finished"
        case .offline:
            return provider == .claude ? "Connect Claude Code from the menu bar" : "Open Gemini to see live activity"
        case .loading: return "Checking activity"
        case .waiting: return "Waiting for input"
        case .thinking: return "Preparing next step"
        default: return "Task in progress"
        }
    }

    private func updatePetButton() {
        let next = provider.next(includingClaude: includingClaude)
        let label = "\(provider.name) · Switch to \(next.name)"
        petButton.setAccessibilityLabel(label)
        petButton.toolTip = label
        updatePetImage()
    }

    private func updatePetImage() {
        petButton.image = ProviderPet.image(for: provider, activity: status.phase, frame: animationFrame)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.clear.setFill()
        dirtyRect.fill()

        if showsActivity {
            drawActivityPage()
            return
        }

        if provider == .codex {
            drawQuotaRow(UsageFormatting.windowLabel(snapshot.primary), window: snapshot.primary, y: 0)
            drawResetCreditTickets(
                x: 250, y: 19.5, availableCount: snapshot.resetCreditsAvailable,
                expiresAt: snapshot.resetCreditsExpiresAt
            )
            drawValueRow(
                "Reset cards", value: UsageFormatting.resetCreditCountLabel(snapshot.resetCreditsAvailable),
                reset: snapshot.resetCreditsExpiresAt, y: 15
            )
        } else {
            drawQuotaRow("5-hour", window: snapshot.primary, y: 0)
            drawQuotaRow("Weekly", window: snapshot.secondary, y: 15)
        }

        let rows = UsageFormatting.tokenRows(snapshot)
        let cumulative = provider != .codex
            ? "Local total \(UsageFormatting.tokenCount(snapshot.cumulativeTokens))" : rows.1
        for (index, text) in [rows.0, cumulative].enumerated() {
            drawText(text, in: NSRect(x: 526, y: CGFloat(index) * 15, width: 106, height: 15),
                     font: tokenFont, color: white, alignment: .left)
        }
    }

    private func drawActivityPage() {
        let activity = (selections[provider] ?? AgentTaskSelection()).display(in: work).phase
        let color = activity.isWorking ? providerAccent : activity == .waiting ? warning : muted
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 179, y: 12.5, width: 4.5, height: 4.5)).fill()
        drawText(activity.rawValue, in: NSRect(x: 189, y: 7, width: 64, height: 17),
                 font: activityFont, color: color, alignment: .left)
        muted.withAlphaComponent(0.35).setFill()
        NSRect(x: activityDividerX, y: 8, width: 1, height: 14).fill()

        guard let detailText else { return }
        NSGraphicsContext.saveGraphicsState()
        detailRect.clip()
        detailText.draw(at: NSPoint(x: detailRect.minX - scrollOffset, y: detailRect.minY))
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawQuotaRow(_ label: String, window: LimitWindow?, y: CGFloat) {
        drawSegmentedBar(x: 250, y: y + 4.5, usedPercent: window?.usedPercent,
                         segments: 8, segmentWidth: 12.5, segmentHeight: 7.8, gap: 3.25)
        drawValueRow(label, value: UsageFormatting.balanceLabel(usedPercent: window?.usedPercent),
                     reset: window?.resetsAt, y: y)
    }

    private func drawValueRow(_ label: String, value: String, reset: Int?, y: CGFloat) {
        drawText(label, in: NSRect(x: 178, y: y, width: 68, height: 15),
                 font: labelFont, color: white, alignment: .left)
        drawText(value, in: NSRect(x: 371, y: y, width: 48, height: 15),
                 font: valueFont, color: white, alignment: .right)
        drawText(UsageFormatting.resetLabel(reset), in: NSRect(x: 430, y: y, width: 90, height: 15),
                 font: smallMonoFont, color: muted, alignment: .left)
    }

    private func drawResetCreditTickets(
        x: CGFloat,
        y: CGFloat,
        availableCount: Int?,
        expiresAt: Int?
    ) {
        let count = max(0, availableCount ?? 0)
        let visibleCount = min(count, 5)
        let ticketWidth: CGFloat = 19
        let ticketHeight: CGFloat = 7.8
        let gap: CGFloat = 3
        let color = resetCreditColor(availableCount: availableCount, expiresAt: expiresAt)

        if availableCount == nil || count == 0 {
            let rect = NSRect(x: x, y: y, width: ticketWidth, height: ticketHeight)
            let path = NSBezierPath(roundedRect: rect, xRadius: 2.6, yRadius: 2.6)
            emptyFill.setFill()
            path.fill()
            emptyStroke.withAlphaComponent(availableCount == nil ? 0.55 : 0.35).setStroke()
            path.lineWidth = 0.8
            path.stroke()
            return
        }

        for index in 0..<visibleCount {
            let left = x + CGFloat(index) * (ticketWidth + gap)
            let rect = NSRect(x: left, y: y, width: ticketWidth, height: ticketHeight)
            let path = NSBezierPath(roundedRect: rect, xRadius: 2.6, yRadius: 2.6)

            color.withAlphaComponent(0.17).setFill()
            path.fill()
            color.withAlphaComponent(0.78).setStroke()
            path.lineWidth = 0.85
            path.stroke()

            color.withAlphaComponent(0.52).setStroke()
            let divider = NSBezierPath()
            divider.move(to: NSPoint(x: left + 6.5, y: y + 1.8))
            divider.line(to: NSPoint(x: left + 6.5, y: y + ticketHeight - 1.8))
            divider.lineWidth = 0.75
            divider.stroke()

            greenTop.withAlphaComponent(0.42).setFill()
            NSBezierPath(
                roundedRect: NSRect(x: left + 9.5, y: y + 1.25, width: ticketWidth - 12, height: 1.35),
                xRadius: 0.7,
                yRadius: 0.7
            ).fill()
        }

        if count > visibleCount {
            let plusX = x + CGFloat(visibleCount) * (ticketWidth + gap) - gap + 4
            drawText(
                "+",
                in: NSRect(x: plusX, y: y - 4, width: 12, height: 15),
                font: valueFont,
                color: color,
                alignment: .left
            )
        }
    }

    private func resetCreditColor(availableCount: Int?, expiresAt: Int?) -> NSColor {
        guard let availableCount, availableCount > 0 else { return emptyStroke }
        if let expiresAt,
           TimeInterval(expiresAt) - Date().timeIntervalSince1970 <= 24 * 60 * 60 {
            return warning
        }
        return green
    }

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment,
        truncates: Bool = false
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = truncates ? .byTruncatingTail : .byClipping
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
        )
    }

    private func drawSegmentedBar(
        x: CGFloat,
        y: CGFloat,
        usedPercent: Double?,
        segments: Int,
        segmentWidth: CGFloat,
        segmentHeight: CGFloat,
        gap: CGFloat
    ) {
        let remaining = UsageFormatting.remainingPercent(usedPercent: usedPercent) ?? 0
        let segmentValue = 100.0 / Double(segments)

        for index in 0..<segments {
            let left = x + CGFloat(index) * (segmentWidth + gap)
            let rect = NSRect(x: left, y: y, width: segmentWidth, height: segmentHeight)
            let path = NSBezierPath(roundedRect: rect, xRadius: segmentHeight / 2, yRadius: segmentHeight / 2)

            emptyFill.setFill()
            path.fill()
            emptyStroke.setStroke()
            path.lineWidth = 0.8
            path.stroke()

            let start = Double(index) * segmentValue
            let end = Double(index + 1) * segmentValue
            let fillRatio: Double
            if remaining <= start {
                fillRatio = 0
            } else if remaining >= end {
                fillRatio = 1
            } else {
                fillRatio = (remaining - start) / segmentValue
            }
            guard fillRatio > 0 else { continue }

            let fillWidth = max(1.2, segmentWidth * CGFloat(fillRatio))
            let fillRect = NSRect(x: left, y: y, width: min(segmentWidth, fillWidth), height: segmentHeight)
            let isHealthy = remaining > 30
            let fillColor = fillColor(for: remaining)

            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            fillColor.setFill()
            fillRect.fill()
            let highlightRect = NSRect(
                x: left + 1.4,
                y: y + 1.1,
                width: max(0, min(segmentWidth, fillWidth) - 2.8),
                height: segmentHeight * 0.34
            )
            let highlight = provider == .codex ? greenTop : NSColor.white
            highlight.withAlphaComponent(isHealthy ? 0.65 : 0.32).setFill()
            NSBezierPath(
                roundedRect: highlightRect,
                xRadius: highlightRect.height / 2,
                yRadius: highlightRect.height / 2
            ).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func fillColor(for remaining: Double) -> NSColor {
        if remaining <= 10 { return danger }
        if remaining <= 30 { return warning }
        return providerAccent
    }
}
