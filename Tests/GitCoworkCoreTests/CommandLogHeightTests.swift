import Testing
@testable import GitCoworkCore

@Suite struct CommandLogHeightTests {
    @Test func keepsTheSavedHeight() {
        #expect(CommandLogHeight.fitted(saved: 200, available: 800) == 200)
        #expect(CommandLogHeight.fitted(saved: 350, available: 800) == 350)
    }

    @Test func staysAboveItsMinimum() {
        #expect(CommandLogHeight.fitted(saved: 20, available: 800) == 100)
        #expect(CommandLogHeight.fitted(saved: -5, available: 800) == 100)
    }

    @Test func leavesThePanelsTheirMinimum() {
        // 800 - 240 for the panels - 1 for the line.
        #expect(CommandLogHeight.fitted(saved: 700, available: 800) == 559)
        #expect(CommandLogHeight.range(available: 800) == 100...559)
    }

    @Test func aShortWindowStillShowsTheMinimum() {
        #expect(CommandLogHeight.fitted(saved: 300, available: 200) == 100)
        #expect(CommandLogHeight.range(available: 200) == 100...100)
        #expect(CommandLogHeight.range(available: 0) == 100...100)
    }
}
