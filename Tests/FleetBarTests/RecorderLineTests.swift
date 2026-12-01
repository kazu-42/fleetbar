@testable import FleetBar
import FleetBarAgentKit
import FleetBarCore
import Foundation
import Testing

/// The settings' line for a server's recorder: the times of what FleetBar
/// last heard, which stay true until it asks again, not an age that keeps
/// growing in between.
@Suite struct RecorderLineTests {
    static let tokyo: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }()

    /// 2026-12-01 15:41 in Tokyo: FleetBar heard from the recorder.
    static let checked = Date(timeIntervalSince1970: 1_796_107_260)
    /// Its newest bucket: 15:20-15:30.
    static let status = RecorderStatus(version: "1.2.0", interval: 600, newest: 1_796_106_000, pending: 0, started: 1_796_103_033)

    @Test func theLineGivesWhenTheRecorderRecordedToAndWhenFleetBarChecked() {
        let state = RecorderState(service: .running, status: Self.status, checked: Self.checked)
        let line = RecorderLine.text(state, agentInUse: true, now: Self.checked, calendar: Self.tokyo)
        #expect(line == "記録中（1.2.0・15:30 まで記録、15:41 に確認）")
    }

    @Test func justBeforeTheHourlyCheckTheLineHasNotAged() {
        let state = RecorderState(service: .running, status: Self.status, checked: Self.checked)
        // 59 minutes 50 seconds later the next check has not come yet: the
        // line says the same, not 「最後の記録 1時間9分前」.
        let line = RecorderLine.text(state, agentInUse: true, now: Self.checked.addingTimeInterval(3_590), calendar: Self.tokyo)
        #expect(line == "記録中（1.2.0・15:30 まで記録、15:41 に確認）")
        #expect(!line.contains("前"))
    }

    @Test func anotherDaysTimesCarryTheirDate() {
        let state = RecorderState(service: .running, status: Self.status, checked: Self.checked)
        // Seen the next morning, before FleetBar has asked again.
        let line = RecorderLine.text(state, agentInUse: true, now: Self.checked.addingTimeInterval(16 * 3_600), calendar: Self.tokyo)
        #expect(line == "記録中（1.2.0・12/1 15:30 まで記録、12/1 15:41 に確認）")
    }

    @Test func aBucketStillFillingCountsUpToTheCheckAndNoBucketSaysSo() {
        // A test's short interval: the newest bucket (15:40-15:50) is still
        // filling when FleetBar asks at 15:41.
        var filling = Self.status
        filling.newest = 1_796_107_200
        let state = RecorderState(service: .running, status: filling, checked: Self.checked)
        #expect(RecorderLine.text(state, agentInUse: true, now: Self.checked, calendar: Self.tokyo) == "記録中（1.2.0・15:41 まで記録、15:41 に確認）")
        var empty = Self.status
        empty.newest = nil
        let fresh = RecorderState(service: .running, status: empty, checked: Self.checked)
        #expect(RecorderLine.text(fresh, agentInUse: true, now: Self.checked, calendar: Self.tokyo) == "記録中（1.2.0・まだ記録なし、15:41 に確認）")
    }

    @Test func theOtherStatesReadAsBefore() {
        #expect(RecorderLine.text(nil, agentInUse: true, now: Self.checked) == "確認中")
        #expect(RecorderLine.text(nil, agentInUse: false, now: Self.checked) == "—")
        #expect(RecorderLine.text(RecorderState(service: .running), agentInUse: true, now: Self.checked) == "記録中")
        #expect(RecorderLine.text(RecorderState(service: .stopped), agentInUse: true, now: Self.checked) == "止まっています")
        #expect(RecorderLine.text(RecorderState(service: .off), agentInUse: true, now: Self.checked) == "オフ（記録を削除済み）")
        #expect(RecorderLine.text(RecorderState(service: .failed("x")), agentInUse: true, now: Self.checked) == "失敗: x")
    }
}
