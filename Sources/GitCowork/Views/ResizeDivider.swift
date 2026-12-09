import AppKit
import SwiftUI

/// A one-point line between two panels that resizes one of them when
/// dragged, like an NSSplitView divider. Made with `width:`, the panels sit
/// side by side and it sizes the one on the left, unless `panelOnLeft` is
/// false. Made with `height:`, they sit above each other and it sizes the
/// one below, unless `panelBelow` is false.
struct ResizeDivider: View {
    @Binding private var size: Double
    private let range: ClosedRange<Double>
    /// Which way the panel grows: `.horizontal` for a width.
    private let axis: Axis
    /// Dragging right or down makes the panel bigger: it is left of or
    /// above the line.
    private let growsForward: Bool
    @State private var startSize: Double?

    /// The area that takes the drag, wider than the line.
    private static let grip: CGFloat = 7

    init(width: Binding<Double>, range: ClosedRange<Double>, panelOnLeft: Bool = true) {
        _size = width
        self.range = range
        axis = .horizontal
        growsForward = panelOnLeft
    }

    init(height: Binding<Double>, range: ClosedRange<Double>, panelBelow: Bool = true) {
        _size = height
        self.range = range
        axis = .vertical
        growsForward = !panelBelow
    }

    var body: some View {
        line
            .overlay {
                Color.clear
                    .frame(width: axis == .horizontal ? Self.grip : nil,
                           height: axis == .vertical ? Self.grip : nil)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside {
                            (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = startSize ?? size
                                startSize = start
                                let moved = axis == .horizontal ? drag.translation.width : drag.translation.height
                                size = min(max(start + (growsForward ? moved : -moved), range.lowerBound), range.upperBound)
                            }
                            .onEnded { _ in startSize = nil }
                    )
            }
    }

    @ViewBuilder private var line: some View {
        let rule = Rectangle().fill(Color(nsColor: .separatorColor))
        if axis == .horizontal {
            rule.frame(width: 1).frame(maxHeight: .infinity)
        } else {
            rule.frame(height: 1).frame(maxWidth: .infinity)
        }
    }
}
