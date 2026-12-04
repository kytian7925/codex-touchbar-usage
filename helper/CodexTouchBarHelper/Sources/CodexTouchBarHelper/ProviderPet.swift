import AppKit
import CodexTouchBarCore
import ImageIO

enum UsageProvider: String {
    case codex
    case antigravity
    case claude

    var name: String {
        switch self {
        case .codex: return "Codex"
        case .antigravity: return "Gemini Antigravity"
        case .claude: return "Claude Code"
        }
    }

    func next(includingClaude: Bool) -> Self {
        switch self {
        case .codex: return .antigravity
        case .antigravity: return includingClaude ? .claude : .codex
        case .claude: return .codex
        }
    }
}

enum ProviderPet {
    private static let codexCells: [Int: [NSImage]] = {
        guard let url = Bundle.main.url(forResource: "CodexPet", withExtension: "webp"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let atlas = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [:] }
        return Dictionary(uniqueKeysWithValues: [0, 6, 7, 8].map { row in
            let frames = (0..<6).compactMap { column -> NSImage? in
                let rect = CGRect(x: column * 192, y: row * 208, width: 192, height: 208)
                guard let cell = atlas.cropping(to: rect) else { return nil }
                return NSImage(cgImage: cell, size: NSSize(width: 192, height: 208))
            }
            return (row, frames)
        })
    }()

    static func image(for provider: UsageProvider, activity: AgentActivity, frame: Int) -> NSImage {
        NSImage(size: NSSize(width: 42, height: 30), flipped: false) { _ in
            switch provider {
            case .codex:
                let row = activity == .waiting ? 6 : activity == .reviewing ? 8 : activity.isWorking ? 7 : 0
                if let frames = codexCells[row], !frames.isEmpty {
                    frames[frame % frames.count].draw(in: NSRect(x: 0, y: -2.5, width: 32, height: 35))
                } else {
                    NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: nil)?
                        .draw(in: NSRect(x: 4, y: 4, width: 24, height: 22))
                }
            case .antigravity:
                drawGemini(working: activity.isWorking, frame: frame)
            case .claude:
                drawClaude(working: activity.isWorking, frame: frame)
            }
            let arrow = "⇄" as NSString
            arrow.draw(at: NSPoint(x: 31, y: 9), withAttributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
                .foregroundColor: NSColor(calibratedWhite: 0.78, alpha: 1)
            ])
            return true
        }
    }

    private static func drawGemini(working: Bool, frame: Int) {
        let angle = Double(frame) * .pi / 6
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if working {
            let transform = AffineTransform(translationByX: 0, byY: sin(angle) * 1.35)
            (transform as NSAffineTransform).concat()

            for index in 0..<3 {
                let offset = angle + Double(index) * .pi * 2 / 3
                NSColor.systemCyan.withAlphaComponent(0.55 + 0.25 * sin(offset)).setFill()
                let x = 15 + 13 * cos(offset)
                let y = 14 + 10 * sin(offset)
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: 2.3, height: 2.3)).fill()
            }
        }
        let center = NSPoint(x: 16, y: 15)
        let star = NSBezierPath()
        star.move(to: NSPoint(x: center.x, y: 28))
        star.curve(to: NSPoint(x: 30, y: center.y),
                   controlPoint1: NSPoint(x: 19, y: 20), controlPoint2: NSPoint(x: 22, y: 18))
        star.curve(to: NSPoint(x: center.x, y: 2),
                   controlPoint1: NSPoint(x: 22, y: 12), controlPoint2: NSPoint(x: 19, y: 10))
        star.curve(to: NSPoint(x: 2, y: center.y),
                   controlPoint1: NSPoint(x: 13, y: 10), controlPoint2: NSPoint(x: 10, y: 12))
        star.curve(to: NSPoint(x: center.x, y: 28),
                   controlPoint1: NSPoint(x: 10, y: 18), controlPoint2: NSPoint(x: 13, y: 20))
        star.close()
        let blue = NSColor(srgbRed: 0.36, green: 0.77, blue: 1, alpha: 1)
        let violet = NSColor(srgbRed: 0.73, green: 0.48, blue: 1, alpha: 1)
        NSGradient(starting: blue, ending: violet)?.draw(in: star, angle: -35)
        NSColor(srgbRed: 0.09, green: 0.11, blue: 0.26, alpha: 1).setFill()
        for x: CGFloat in [11, 18] {
            let height: CGFloat = working && frame % 12 != 10 ? 3.5 : 2.1
            NSBezierPath(ovalIn: NSRect(x: x, y: 14.5, width: 3, height: height)).fill()
        }
        NSBezierPath(roundedRect: NSRect(x: 14.7, y: 11.8, width: 3, height: 1.1), xRadius: 0.5, yRadius: 0.5).fill()
    }
    private static func drawClaude(working: Bool, frame: Int) {
        let lift = working ? sin(Double(frame) * .pi / 6) * 1.8 : 0
        NSColor(srgbRed: 0.96, green: 0.54, blue: 0.35, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 4, y: 6 + lift, width: 24, height: 18), xRadius: 7, yRadius: 7).fill()
        for x in [6.0, 23.0] {
            NSBezierPath(ovalIn: NSRect(x: x, y: 4 + lift, width: 5, height: 6)).fill()
        }
        NSColor(srgbRed: 0.22, green: 0.10, blue: 0.09, alpha: 1).setFill()
        for x in [10.0, 19.0] {
            let height = working && frame % 12 != 9 ? 4.5 : 2.5
            NSBezierPath(roundedRect: NSRect(x: x, y: 13 + lift, width: 2.8, height: height),
                         xRadius: 1.2, yRadius: 1.2).fill()
        }
    }

}
