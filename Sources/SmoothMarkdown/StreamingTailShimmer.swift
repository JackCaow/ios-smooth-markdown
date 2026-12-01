import SwiftUI
#if os(iOS)
import UIKit
#endif

private let shimmerDuration = 1.5
private let shimmerOpacity = 0.23

private struct StreamingTailShimmerKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var markdownStreamingTailShimmer: Bool {
        get { self[StreamingTailShimmerKey.self] }
        set { self[StreamingTailShimmerKey.self] = newValue }
    }
}

extension View {
    @ViewBuilder
    func markdownShimmerText(_ enabled: Bool) -> some View {
        #if os(iOS) && compiler(>=6.0)
        if enabled, #available(iOS 18.0, *) {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                self.textRenderer(StreamingTailTextRenderer(time: timeline.date.timeIntervalSinceReferenceDate))
            }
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
private struct StreamingTailTextRenderer: TextRenderer {
    let time: TimeInterval

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout.dropLast() { context.draw(line) }
        guard let line = layout.last else { return }
        let bounds = line.typographicBounds.rect
        guard bounds.width > 0 else {
            context.draw(line)
            return
        }

        // Keep each run's own color. The gradient changes only the alpha of the
        // already laid-out final line, in an isolated layer over the document.
        let phase = time.truncatingRemainder(dividingBy: shimmerDuration) / shimmerDuration
        let peak = bounds.minX + bounds.width * (phase * 1.6 - 0.3)
        let halfWidth = bounds.width * 0.30
        context.drawLayer { layer in
            layer.draw(line)
            layer.blendMode = .destinationOut
            let gradient = Gradient(colors: [.black.opacity(shimmerOpacity), .clear, .black.opacity(shimmerOpacity)])
            layer.fill(Path(bounds.insetBy(dx: -2, dy: -2)), with: .linearGradient(
                gradient, startPoint: CGPoint(x: peak - halfWidth, y: bounds.midY),
                endPoint: CGPoint(x: peak + halfWidth, y: bounds.midY)))
        }
    }
}
#endif

#if os(iOS)
/// Masks a Core Animation gradient with the last line that TextKit already laid out.
@MainActor
final class StreamingTailGlyphOverlay {
    let layer = CALayer()
    var color: UIColor = .white
    private let gradient = CAGradientLayer()
    private let glyphMask = CALayer()
    private var layoutSize: CGSize?

    init() {
        layer.mask = glyphMask
        layer.addSublayer(gradient)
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
        let laidOutGlyphs = manager.glyphRange(for: container)
        guard laidOutGlyphs.length > 0, manager.extraLineFragmentTextContainer == nil else {
            hide()
            return
        }
        var glyphs = NSRange()
        let usedRect = manager.lineFragmentUsedRect(forGlyphAt: NSMaxRange(laidOutGlyphs) - 1, effectiveRange: &glyphs)
        guard usedRect.width > 0, glyphs.length > 0 else {
            hide()
            return
        }
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container).integral
        guard !rect.isEmpty else {
            hide()
            return
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = view.traitCollection.displayScale
        let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
            manager.drawGlyphs(forGlyphRange: glyphs, at: CGPoint(x: -rect.minX, y: -rect.minY))
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = false
        layer.frame = rect.offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
        glyphMask.frame = layer.bounds
        glyphMask.contents = image.cgImage
        glyphMask.contentsScale = image.scale
        gradient.frame = CGRect(x: -2 * rect.width, y: 0, width: 4 * rect.width, height: rect.height)
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        let edge = color.withAlphaComponent(shimmerOpacity).cgColor
        gradient.colors = [edge, edge, color.withAlphaComponent(0).cgColor, edge, edge]
        gradient.locations = [0, 0.425, 0.5, 0.575, 1]
        CATransaction.commit()

        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -0.3 * rect.width
        sweep.toValue = 1.3 * rect.width
        let now = CACurrentMediaTime()
        // A new chunk can update the line mask without restarting the sweep.
        sweep.beginTime = gradient.convertTime(now, from: nil) - now.truncatingRemainder(dividingBy: shimmerDuration)
        sweep.duration = shimmerDuration
        sweep.timingFunction = CAMediaTimingFunction(name: .linear)
        sweep.repeatCount = .infinity
        gradient.add(sweep, forKey: "streamingTailShimmer")
    }

    private func hide() {
        layer.isHidden = true
        gradient.removeAnimation(forKey: "streamingTailShimmer")
    }
}
#endif
