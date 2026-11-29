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
}
