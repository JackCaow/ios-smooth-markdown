import SwiftUI
#if os(iOS)
import UIKit
#endif

let streamingTailFadeMillis = 910
private let revealDuration: TimeInterval = 0.58
private let revealStagger: TimeInterval = 0.045
private let maxRevealStagger: TimeInterval = 0.25
private let initialGlyphOpacity = 0.32

struct StreamingGlyphReveal<Index: Hashable & Comparable> {
    struct Point {
        let index: Index
        let center: CGFloat
    }

    struct Step {
        let index: Index
        let startsAt: TimeInterval

        func opacity(at time: TimeInterval) -> Double {
            let progress = min(1, max(0, (time - startsAt) / revealDuration))
            let eased = progress * progress * (3 - 2 * progress)
            return initialGlyphOpacity + (1 - initialGlyphOpacity) * eased
        }
    }

    private var end: Index?
    private var steps: [Step] = []

    mutating func update(through latest: Index, points: [Point], at time: TimeInterval) {
        steps.removeAll { time - $0.startsAt >= revealDuration }
        guard end != latest else { return }
        if let end, latest < end {
            steps.removeAll()
            self.end = latest
            return
        }

        // Allocate a start once. Later chunks and wrapping cannot restart an existing glyph.
        let previousEnd = end
        let added = points.filter { point in previousEnd.map { point.index > $0 } ?? true }
            .sorted { lhs, rhs in
                lhs.center == rhs.center ? lhs.index < rhs.index : lhs.center < rhs.center
            }
        let firstStart = max(time, steps.last?.startsAt ?? time)
        let count = Double(max(1, added.count - 1))
        let spacing = min(revealStagger, max(0, time + maxRevealStagger - firstStart) / count)
        for (rank, point) in added.enumerated() {
            steps.append(Step(index: point.index, startsAt: firstStart + Double(rank) * spacing))
        }
        end = latest
    }

    func active(at time: TimeInterval) -> [Step] {
        steps.filter { time - $0.startsAt < revealDuration }
    }
}

private struct StreamingTailShimmerKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var markdownStreamingTailShimmer: Bool {
        get { self[StreamingTailShimmerKey.self] }
        set { self[StreamingTailShimmerKey.self] = newValue }
    }
}

extension SwiftUI.Text {
    @ViewBuilder
    func markdownShimmerText(_ enabled: Bool) -> some View {
        #if os(iOS) && compiler(>=6.0)
        if enabled, #available(iOS 18.0, *) {
            StreamingTailText(text: self)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if os(iOS) && compiler(>=6.0)
@available(iOS 18.0, *)
private struct StreamingTailText: View {
    let text: SwiftUI.Text
    @State private var settledText: SwiftUI.Text?
    @State private var history = StreamingTailHistory()

    var body: some View {
        let settled = settledText == text
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: settled)) { timeline in
            text.textRenderer(StreamingTailTextRenderer(text: settled ? nil : text,
                time: timeline.date.timeIntervalSinceReferenceDate, history: history))
        }
        .task(id: text) {
            do { try await Task.sleep(for: .milliseconds(streamingTailFadeMillis)) }
            catch { return }
            settledText = text
        }
    }
}

// TextRenderer may run off the main thread. Only immutable glyph indices and times are retained.
@available(iOS 18.0, *)
private final class StreamingTailHistory: @unchecked Sendable {
    typealias GlyphIndex = Text.Layout.CharacterIndex
    typealias Reveal = StreamingGlyphReveal<GlyphIndex>
    private let lock = NSLock()
    private var previousText: SwiftUI.Text?
    private var previousTime = -TimeInterval.infinity
    private var reveal = Reveal()

    func opacities(for text: SwiftUI.Text, at time: TimeInterval, points: () -> [Reveal.Point]) -> [GlyphIndex: Double] {
        lock.withLock {
            if time >= previousTime {
                if previousText != text {
                    let laidOut = points()
                    if let latest = laidOut.map(\.index).max() {
                        reveal.update(through: latest, points: laidOut, at: time)
                    }
                    previousText = text
                }
                previousTime = time
            }
            return Dictionary(uniqueKeysWithValues: reveal.active(at: time).map { ($0.index, $0.opacity(at: time)) })
        }
    }
}

@available(iOS 18.0, *)
private struct StreamingTailTextRenderer: TextRenderer {
    let text: SwiftUI.Text?
    let time: TimeInterval
    let history: StreamingTailHistory

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard let text, let tail = layout.last else {
            for line in layout { context.draw(line) }
            return
        }
        let fading = history.opacities(for: text, at: time) { glyphPoints(in: tail) }
        for line in layout {
            // A glyph retains its fade in its new row after a wrap. Other rows use native drawing.
            guard !fading.isEmpty, line.contains(where: { run in
                run.contains { glyph in glyph.characterIndices.max().flatMap { fading[$0] } != nil }
            }) else {
                context.draw(line)
                continue
            }
            for run in line {
                for glyph in run {
                    var glyphContext = context
                    if let index = glyph.characterIndices.max(), let opacity = fading[index] {
                        glyphContext.opacity *= opacity
                    }
                    glyphContext.draw(glyph)
                }
            }
        }
    }

    private func glyphPoints(in line: Text.Layout.Line) -> [StreamingTailHistory.Reveal.Point] {
        var centers: [Text.Layout.CharacterIndex: CGFloat] = [:]
        for run in line {
            for glyph in run {
                let bounds = glyph.typographicBounds.rect
                guard bounds.width > 0, let index = glyph.characterIndices.max() else { continue }
                centers[index] = bounds.midX
            }
        }
        return centers.map { .init(index: $0.key, center: $0.value) }
    }
}
#endif

#if os(iOS)
func streamingTailShade(dark: Bool) -> UIColor {
    dark ? .black : .white
}

/// Uses TextKit's actual glyph mask so the fade cannot shade the line's background or decorations.
@MainActor
final class StreamingTailGlyphOverlay: NSObject {
    private typealias Reveal = StreamingGlyphReveal<Int>

    let layer = CALayer()
    var shade: UIColor = .white
    private let glyphMask = CALayer()
    private var layoutSize: CGSize?
    private var reveal = Reveal()
    private var revealLayers: [(layer: CAShapeLayer, step: Reveal.Step)] = []
    private var displayLink: CADisplayLink?

    override init() {
        super.init()
        layer.zPosition = 1
        layer.mask = glyphMask
    }

    func invalidate() {
        layoutSize = nil
    }

    func update(in view: UITextView) {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0, layoutSize != size else { return }
        layoutSize = size

        let manager = view.layoutManager
        let container = view.textContainer
        manager.ensureLayout(for: container)
        let laidOut = manager.glyphRange(for: container)
        let source = view.textStorage.string as NSString
        let lastCharacter = source.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: .backwards)
        guard laidOut.length > 0, lastCharacter.location != NSNotFound else {
            hide()
            return
        }

        let cluster = source.rangeOfComposedCharacterSequence(at: lastCharacter.location)
        let tailGlyph = manager.glyphRange(forCharacterRange: cluster, actualCharacterRange: nil)
        let latest = NSMaxRange(cluster) - 1
        let tailVisible = NSIntersectionRange(laidOut, tailGlyph)
        let now = CACurrentMediaTime()
        if tailVisible.length > 0 {
            var line = NSRange()
            manager.lineFragmentUsedRect(forGlyphAt: tailVisible.location, effectiveRange: &line)
            var centers: [Int: CGFloat] = [:]
            for offset in line.location..<NSMaxRange(line) {
                let index = manager.characterIndexForGlyph(at: offset)
                guard index < source.length else { continue }
                let chars = source.rangeOfComposedCharacterSequence(at: index)
                let end = NSMaxRange(chars) - 1
                guard end <= latest, centers[end] == nil else { continue }
                let glyphs = manager.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
                let visible = NSIntersectionRange(line, glyphs)
                guard visible.length > 0 else { continue }
                centers[end] = manager.boundingRect(forGlyphRange: visible, in: container).midX
            }
            reveal.update(through: latest, points: centers.map { .init(index: $0.key, center: $0.value) }, at: now)
        }

        var maskRect = CGRect.null
        var seen: Set<NSRange> = []
        var active: [(glyphs: NSRange, step: Reveal.Step)] = []
        for step in reveal.active(at: now) where step.index < source.length {
            let chars = source.rangeOfComposedCharacterSequence(at: step.index)
            let glyphs = NSIntersectionRange(laidOut, manager.glyphRange(forCharacterRange: chars, actualCharacterRange: nil))
            guard glyphs.length > 0, seen.insert(glyphs).inserted else { continue }
            active.append((glyphs, step))
            maskRect = maskRect.union(manager.boundingRect(forGlyphRange: glyphs, in: container))
        }
        guard !active.isEmpty, !maskRect.isEmpty else {
            clearOverlay()
            return
        }

        let rect = maskRect.integral
        let format = UIGraphicsImageRendererFormat()
        format.scale = view.traitCollection.displayScale
        let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
            let origin = CGPoint(x: -rect.minX, y: -rect.minY)
            for entry in active { manager.drawGlyphs(forGlyphRange: entry.glyphs, at: origin) }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = false
        layer.frame = rect.offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
        glyphMask.frame = layer.bounds
        glyphMask.contents = image.cgImage
        glyphMask.contentsScale = image.scale
        for entry in revealLayers { entry.layer.removeFromSuperlayer() }
        revealLayers.removeAll(keepingCapacity: true)
        for entry in active {
            let path = CGMutablePath()
            manager.enumerateEnclosingRects(forGlyphRange: entry.glyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { bounds, _ in
                    path.addRect(bounds.offsetBy(dx: -rect.minX, dy: -rect.minY))
                }
            let fill = CAShapeLayer()
            fill.frame = layer.bounds
            fill.path = path
            fill.fillColor = shade.cgColor
            fill.opacity = Float(1 - entry.step.opacity(at: now))
            layer.addSublayer(fill)
            revealLayers.append((fill, entry.step))
        }
        CATransaction.commit()

        if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(drawFrame(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    @objc private func drawFrame(_ link: CADisplayLink) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var fading = false
        for entry in revealLayers {
            let shade = Float(1 - entry.step.opacity(at: link.targetTimestamp))
            entry.layer.opacity = shade
            fading = fading || shade > 0
        }
        CATransaction.commit()
        if !fading { clearOverlay() }
    }

    private func clearOverlay() {
        layer.isHidden = true
        displayLink?.invalidate()
        displayLink = nil
    }

    func hide() {
        reveal = Reveal()
        clearOverlay()
    }
}
#endif
