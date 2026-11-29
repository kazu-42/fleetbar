import FleetBarCore
import Testing

@Suite struct FormatTests {
    private let gib = 1_073_741_824.0

    static let byteCases: [(Double, String)] = [
        (0, "0 B"), (512, "512 B"), (1_023, "1023 B"), (1_024, "1.0 KiB"), (1_536, "1.5 KiB"),
        (5_242_880, "5.0 MiB"), (10.2 * 1_073_741_824, "10.2 GiB"), (2.5 * 1_099_511_627_776, "2.5 TiB"), (-5, "0 B"),
    ]

    @Test(arguments: byteCases)
    func bytesUsePowersOf1024(bytes: Double, text: String) {
        #expect(Format.bytes(bytes) == text)
    }

    @Test func shortBytesKeepTwoOrThreeDigits() {
        #expect(Format.shortBytes(0) == "0 B")
        #expect(Format.shortBytes(512 * 1_024) == "512 KiB")
        #expect(Format.shortBytes(245 * 1_048_576) == "245 MiB")
        #expect(Format.shortBytes(1.2 * gib) == "1.2 GiB")
        #expect(Format.shortBytes(12.4 * gib) == "12 GiB")
        #expect(Format.signedBytes(12 * 1_048_576) == "+12 MiB")
        #expect(Format.signedBytes(-3.4 * 1_048_576) == "−3.4 MiB")
        #expect(Format.signedBytes(0) == "±0 B")
    }

    @Test func memoryIsShownInGiB() {
        #expect(Format.gibibytes(used: 10.2 * gib, total: 16 * gib) == "10.2 / 16.0 GiB")
        #expect(Format.gibibytes(used: 0, total: 64 * gib) == "0.0 / 64.0 GiB")
    }

    @Test(arguments: [
        (0, "0 B/s"), (999, "999 B/s"), (1_000, "1.0 KB/s"), (1_234, "1.2 KB/s"), (9_960, "10 KB/s"),
        (12_345, "12 KB/s"), (999_600, "1.0 MB/s"), (3_400_000, "3.4 MB/s"), (125_000_000, "125 MB/s"),
        (2_500_000_000, "2.5 GB/s"), (-1, "0 B/s"),
    ])
    func ratesUsePowersOf1000(bytesPerSecond: Int, text: String) {
        #expect(Format.rate(bytesPerSecond) == text)
    }

    @Test func percentsAndLoads() {
        #expect(Format.percent(23.4) == "23%")
        #expect(Format.percent(99.6) == "100%")
        #expect(Format.percent(-3) == "0%")
        #expect(Format.load(0.819_999_9) == "0.82")
        #expect(Format.load(12) == "12.00")
    }

    static let uptimeCases: [(Double, String)] = [
        (0, "0分"), (59, "0分"), (720, "12分"), (5 * 3600 + 3 * 60, "5時間 3分"), (3 * 86400 + 4 * 3600 + 59 * 60, "3日 4時間"),
    ]

    @Test(arguments: uptimeCases)
    func uptimeInJapanese(seconds: Double, text: String) {
        #expect(Format.uptime(seconds) == text)
    }

    @Test func intervalLabels() {
        #expect([2, 3, 5, 10].map(Format.interval) == ["2秒", "3秒", "5秒", "10秒"])
        #expect([15, 30, 60, 120, 300].map(Format.interval) == ["15秒", "30秒", "1分", "2分", "5分"])
    }

    @Test func dfFiguresParseBackToBytes() {
        #expect(Format.parseDfSize("12K") == 12.0 * 1_024)
        #expect(Format.parseDfSize("935M") == 935.0 * 1_048_576)
        #expect(Format.parseDfSize("98G") == 98 * gib)
        #expect(Format.parseDfSize("1.8T") == 1.8 * 1_099_511_627_776)
        #expect(Format.parseDfSize("") == nil)
        #expect(Format.parseDfSize("98") == nil)
        #expect(Format.parseDfSize("xG") == nil)
    }
}
