import AppKit
import CodexTouchBarCore

final class UsageTouchBarView: NSView {
    private(set) var provider: UsageProvider = .codex
    private(set) var status = AgentStatus(.loading)
    private var animationTimer: Timer?
    private var animationFrame = 0
    private var panelVisible = false
    private let panelSelector = NSSegmentedControl(labels: ["Usage", "Activity"], trackingMode: .selectOne, target: nil, action: nil)
    var onSwitchProvider: (() -> Void)?
    private let petButton = NSButton(frame: NSRect(x: 2, y: 0, width: 48, height: 30))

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
        updatePetButton()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func display(provider: UsageProvider, snapshot: UsageSnapshot, status: AgentStatus) {
        let changed = self.provider != provider || self.status != status
        self.provider = provider
        self.status = status
        if self.snapshot != snapshot { self.snapshot = snapshot }
        if changed {
            updateAnimation()
            updatePetButton()
            updatePanelSelector()
            needsDisplay = true
        }
    }

    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        updateAnimation()
    }

    private func updateAnimation() {
        let animate = panelVisible && status.phase.isWorking && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate, animationTimer == nil {
            let timer = Timer(timeInterval: 0.14, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                self.animationFrame = (self.animationFrame + 1) % 48
                self.updatePetButton()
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
        needsDisplay = true
    }

    private func updatePanelSelector() {
        let activity = status.phase
        let showsPhase = panelSelector.selectedSegment == 0 && (activity.isWorking || activity == .waiting)
        panelSelector.setLabel(showsPhase ? activity.rawValue : "Activity", forSegment: 1)
        panelSelector.setToolTip(showsPhase ? "Activity: \(activity.rawValue)" : "Current activity", forSegment: 1)
    }

    private func updatePetButton() {
        let label = "\(provider.name) · Switch to \(provider.other.name)"
        petButton.image = ProviderPet.image(for: provider, activity: status.phase, frame: animationFrame)
        petButton.setAccessibilityLabel(label)
        petButton.toolTip = label
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.clear.setFill()
        dirtyRect.fill()

        if panelSelector.selectedSegment == 1 {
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
        let cumulative = provider == .antigravity
            ? "Local total \(UsageFormatting.tokenCount(snapshot.cumulativeTokens))" : rows.1
        for (index, text) in [rows.0, cumulative].enumerated() {
            drawText(text, in: NSRect(x: 526, y: CGFloat(index) * 15, width: 106, height: 15),
                     font: tokenFont, color: white, alignment: .left)
        }
    }

    private func drawActivityPage() {
        let activity = status.phase
        let accent = provider == .codex ? green : blue
        let color = activity.isWorking ? accent : activity == .waiting ? warning : muted
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 179, y: 12.5, width: 4.5, height: 4.5)).fill()

        let heading = status.taskCount > 1 ? "\(activity.rawValue)  ·  \(status.taskCount) tasks" : activity.rawValue
        let headingWidth = ceil((heading as NSString).size(withAttributes: [.font: activityFont]).width)
        drawText(heading, in: NSRect(x: 189, y: 7, width: headingWidth + 2, height: 17),
                 font: activityFont, color: color, alignment: .left)
        let dividerX = 197 + headingWidth
        muted.withAlphaComponent(0.35).setFill()
        NSRect(x: dividerX, y: 8, width: 1, height: 14).fill()

        let fallback: String
        switch activity {
        case .idle: fallback = "No active tasks"
        case .offline: fallback = "Open Gemini to see live activity"
        case .loading: fallback = "Checking activity"
        case .waiting: fallback = "Waiting for input"
        case .thinking: fallback = "Preparing next step"
        default: fallback = "Task in progress"
        }
        let detailX = dividerX + 11
        drawText(status.detail ?? fallback, in: NSRect(x: detailX, y: 7, width: 625 - detailX, height: 17),
                 font: labelFont, color: white, alignment: .left, truncates: true)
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
        return provider == .codex ? green : blue
    }
}
