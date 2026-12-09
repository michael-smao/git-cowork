/// How tall the command log drawer is. It keeps the height it was dragged to,
/// unless the panels above it would get shorter than their minimum: then the
/// log gives up room, down to its own minimum. Like the sidebar's width, the
/// saved height itself stays, so it comes back in a taller window.
public enum CommandLogHeight {
    /// The log's header and about two commands.
    public static let minimum: Double = 100
    public static let ideal: Double = 200
    /// What the panels above keep at least: their header and a few rows.
    public static let panelsMinimum: Double = 240

    /// The height to show where panels, the line between them and the log
    /// together have `available` points.
    public static func fitted(saved: Double, available: Double) -> Double {
        min(max(saved, minimum), range(available: available).upperBound)
    }

    /// How far the line may be dragged now.
    public static func range(available: Double) -> ClosedRange<Double> {
        minimum...max(minimum, available - panelsMinimum - 1)
    }
}
