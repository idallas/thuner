import Foundation
import Testing
@testable import ThunerCore

@Suite struct LevelReadoutTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func noiseAtTheFloorStaysSilent() {
        var r = LevelReadout()
        // Hovering either side of −60, 20 times a second, for 2 s.
        for i in 0..<40 {
            let text = r.update(i % 2 == 0 ? -59.4 : -61, at: t0.addingTimeInterval(Double(i) * 0.05))
            #expect(text == LevelReadout.silent)
        }
    }

    @Test func aNumberOnceAboveTheMarginAndBackOnlyWellBelow() {
        var r = LevelReadout()
        #expect(r.update(-50, at: t0) == "−50 dB")
        // Dipping just under the floor keeps a number (clamped to the floor).
        #expect(r.update(-61, at: t0.addingTimeInterval(1)) == "−60 dB")
        #expect(r.update(-63, at: t0.addingTimeInterval(2)) == LevelReadout.silent)
    }

    @Test func textChangesAtMostFiveTimesASecond() {
        var r = LevelReadout()
        var changes = 0
        var last = r.text
        for i in 0..<20 {
            let text = r.update(i % 2 == 0 ? -20 : -30, at: t0.addingTimeInterval(Double(i) * 0.05))
            if text != last { changes += 1; last = text }
        }
        #expect(changes <= 5)
    }

    @Test func formatsWithAMinusSign() {
        #expect(LevelReadout.format(-12.4) == "−12 dB")
        #expect(LevelReadout.format(0) == "0 dB")
    }
}
