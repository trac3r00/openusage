import SwiftUI

extension EnvironmentValues {
    /// `ImageRenderer` can't draw AppKit controls, so a share image draws its bars as shapes.
    @Entry var drawsLevelsAsShapes = false
}

/// A limit's level as Apple's progress bar, with a tick where it would be at an even pace.
struct LevelIndicator: View {
    let fill: Double
    let severity: WidgetData.MeterSeverity
    var paceMark: Double?
    /// Where a hovered reset would leave the bar. The bar moves there and the span it crosses is marked.
    var previewFill: Double?

    @Environment(\.drawsLevelsAsShapes) private var drawsAsShapes

    private static let shape = RoundedRectangle(cornerRadius: 2, style: .continuous)
    private static let shortestFill: CGFloat = 4

    var body: some View {
        level
            .overlay {
                if let previewFill { clearedSpan(to: previewFill) }
            }
            .overlay {
                if let paceMark, previewFill == nil {
                    Capsule()
                        .fill(Theme.paceMark)
                        .frame(width: 2, height: 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .visualEffect { content, proxy in content.offset(x: proxy.size.width * paceMark - 1) }
                        .accessibilityHidden(true)
                }
            }
    }

    @ViewBuilder
    private var level: some View {
        if drawsAsShapes {
            shapes
        } else {
            ProgressView(value: min(max(previewFill ?? fill, 0), 1))
                .progressViewStyle(.linear)
                .tint(Theme.severityColor(severity))
                .accessibilityHidden(true)
        }
    }

    /// The span between today's level and the reset's, outlined over the bar.
    private func clearedSpan(to target: Double) -> some View {
        let (low, high) = (min(max(min(fill, target), 0), 1), min(max(max(fill, target), 0), 1))
        return GeometryReader { proxy in
            Self.shape
                .fill(Theme.severityColor(severity).opacity(0.22))
                .overlay { Self.shape.strokeBorder(Theme.severityColor(severity).opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [2, 2])) }
                .frame(width: max(Self.shortestFill, proxy.size.width * (high - low)))
                .offset(x: proxy.size.width * low)
        }
        .opacity(high > low ? 1 : 0)
        .accessibilityHidden(true)
    }

    private var shapes: some View {
        Self.shape
            .fill(Theme.meterTrack)
            .overlay(alignment: .leading) {
                if (previewFill ?? fill) > 0 {
                    GeometryReader { proxy in
                        Self.shape
                            .fill(Theme.severityColor(severity))
                            .frame(width: max(Self.shortestFill, (proxy.size.width * min(previewFill ?? fill, 1)).rounded()))
                    }
                }
            }
            .accessibilityHidden(true)
    }
}
