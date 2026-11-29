import FleetBarCore
import Testing

@Suite struct PopoverLayoutTests {
    @Test func theColumnsTakeTheirNaturalHeightUpToTheScreen() {
        // Room for every column: they open at their own height.
        #expect(PopoverLayout.scrollHeight(natural: 790, limit: 1_060) == 790)
        // A screen too short for them: they take what it has and scroll.
        #expect(PopoverLayout.scrollHeight(natural: 1_200, limit: 693) == 693)
        // Not measured yet: as much as the screen allows, never collapsed.
        #expect(PopoverLayout.scrollHeight(natural: 0, limit: 1_060) == 1_060)
        #expect(PopoverLayout.scrollHeight(natural: .nan, limit: 1_060) == 1_060)
    }

    @Test func theLimitLeavesRoomForTheHeaderAndTheSettings() {
        #expect(PopoverLayout.limit(visibleHeight: 1_130, settingsShown: false) == 1_060)
        #expect(PopoverLayout.limit(visibleHeight: 1_130, settingsShown: true) == 940)
        // However short the screen, the columns keep a usable height.
        #expect(PopoverLayout.limit(visibleHeight: 200, settingsShown: true) == PopoverLayout.minimum)
    }

    @Test func aWindowIsCollapsedWhenItHidesWhatTheScreenHasRoomFor() {
        // A popover of a few rows, on a screen with room for all of it.
        #expect(PopoverLayout.isCollapsed(height: 128, natural: 840, available: 1_130))
        #expect(!PopoverLayout.isCollapsed(height: 840, natural: 840, available: 1_130))
        // A few points off is layout rounding, not a collapse.
        #expect(!PopoverLayout.isCollapsed(height: 830, natural: 840, available: 1_130))
        // Taller than the screen: as tall as the screen is right.
        #expect(!PopoverLayout.isCollapsed(height: 1_120, natural: 1_400, available: 1_130))
        #expect(PopoverLayout.isCollapsed(height: 600, natural: 1_400, available: 1_130))
    }
}
