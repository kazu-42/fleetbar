import Foundation

/// How tall the popover's columns are. A `MenuBarExtra(.window)` sizes its
/// window to what its content asks for, and a scroll view asks for no
/// particular height, so the columns are measured and the scroll area is
/// given their natural height, up to what the screen leaves for them: only
/// a screen too short for the columns scrolls them.
public enum PopoverLayout {
    /// What the popover keeps besides its columns: the header, its margins
    /// and a gap above the bottom of the screen.
    public static let chrome = 70.0
    /// The settings under the columns, when they are shown.
    public static let settings = 120.0
    /// The least the columns get, however short the screen.
    public static let minimum = 300.0

    /// The most the columns may take on a screen whose visible frame (the
    /// screen less the menu bar and the Dock) is `visibleHeight` tall.
    public static func limit(visibleHeight: Double, settingsShown: Bool) -> Double {
        max(minimum, visibleHeight - chrome - (settingsShown ? settings : 0))
    }

    /// The scroll area's height: the columns' natural height, at most
    /// `limit`. Until the columns have been measured it is the limit, so a
    /// first frame never hides them.
    public static func scrollHeight(natural: Double, limit: Double) -> Double {
        guard natural.isFinite, natural > 0 else { return limit }
        return min(natural, limit)
    }

    /// Whether a window `height` tall is collapsed: clearly shorter than
    /// its natural height while `available` (the screen's visible height)
    /// has room for more. `--check-windows` fails on it.
    public static func isCollapsed(height: Double, natural: Double, available: Double, tolerance: Double = 24) -> Bool {
        height < min(natural, available) - tolerance
    }
}
