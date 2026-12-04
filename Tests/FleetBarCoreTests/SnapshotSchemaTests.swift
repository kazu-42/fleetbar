@testable import FleetBarAgentKit
@testable import FleetBarCore
import Foundation
import Testing

/// The JSON agents read, pinned: a change to it is a change to schema
/// version 1 and must be made on purpose (and in docs/agents.md).
@Suite struct SnapshotSchemaTests {
    @Test func theSnapshotEncodesAsPinned() throws {
        let data = try FleetSnapshot.encoder(pretty: true).encode(SnapshotFixtures.snapshot(processes: true))
        #expect(String(decoding: data, as: UTF8.self) == Self.snapshotGolden)
        // And reads back as it was written.
        let decoded = try FleetSnapshot.decoder.decode(FleetSnapshot.self, from: data)
        #expect(decoded == SnapshotFixtures.snapshot(processes: true))
    }

    @Test func aPickEncodesAsPinned() throws {
        let pick = Placement.pick(SnapshotFixtures.snapshot(), PlacementRequirements(cores: 4, memoryBytes: 8 << 30))
        let data = try FleetSnapshot.encoder(pretty: true).encode(pick)
        #expect(String(decoding: data, as: UTF8.self) == Self.pickGolden)
    }

    /// The guide's example is the pinned snapshot, reformatted and cut to
    /// two hosts, so the two cannot drift apart.
    @Test func theAgentGuidesExampleIsThePinnedSnapshot() throws {
        let guide = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "docs/agents.md")
        let text = try String(contentsOf: guide, encoding: .utf8)
        let marker = try #require(text.range(of: "An example (made-up hosts"))
        let start = try #require(text.range(of: "```json\n", range: marker.upperBound ..< text.endIndex))
        let end = try #require(text.range(of: "\n```", range: start.upperBound ..< text.endIndex))
        let example = try FleetSnapshot.decoder.decode(FleetSnapshot.self, from: Data(text[start.upperBound ..< end.lowerBound].utf8))
        var pinned = SnapshotFixtures.snapshot(processes: true)
        pinned.hosts = Array(pinned.hosts.prefix(2))
        #expect(example == pinned)
    }

    @Test func noValueIsALocalizedString() throws {
        let data = try FleetSnapshot.encoder(pretty: false).encode(SnapshotFixtures.snapshot(processes: true))
        let text = String(decoding: data, as: UTF8.self)
        // Every string is ASCII: names, enums, ISO 8601 dates.
        #expect(text.unicodeScalars.allSatisfy { $0.isASCII })
        #expect(!text.contains("GiB") && !text.contains("%"))
    }

    static let snapshotGolden = #"""
{
  "appRunning" : true,
  "generatedAt" : "2026-11-30T12:00:00Z",
  "hosts" : [
    {
      "ageSeconds" : 5,
      "connectivity" : {
        "changedAt" : "2026-11-30T08:12:30Z",
        "interface" : "wifi",
        "lastRound" : "up",
        "path" : "satisfied"
      },
      "consecutiveFailures" : 0,
      "cores" : {
        "kinds" : [
          {
            "count" : 8,
            "kind" : "performance"
          },
          {
            "count" : 4,
            "kind" : "efficiency"
          }
        ],
        "logical" : 12
      },
      "cpu" : {
        "idle" : 68.8,
        "percent" : 31.3,
        "system" : 10.8,
        "user" : 20.5
      },
      "disks" : [
        {
          "freeBytes" : 352000000000,
          "mount" : "/System/Volumes/Data",
          "totalBytes" : 994000000000
        }
      ],
      "gpu" : {
        "percent" : 18
      },
      "headroom" : {
        "availableMemoryBytes" : 17179869184,
        "busy" : false,
        "freeCores" : 7.5
      },
      "kind" : "local",
      "load" : {
        "fifteen" : 3,
        "five" : 3.75,
        "one" : 4.5,
        "perCore" : 0.375
      },
      "memory" : {
        "availableBytes" : 17179869184,
        "pressure" : "normal",
        "swapTotalBytes" : 2147483648,
        "swapUsedBytes" : 536870912,
        "totalBytes" : 38654705664,
        "usedBytes" : 21474836480
      },
      "name" : "This Mac",
      "network" : {
        "rxBytesPerSecond" : 2500000,
        "txBytesPerSecond" : 600000
      },
      "processScope" : "user",
      "processes" : [
        {
          "cpuPercent" : 96,
          "name" : "swift-frontend",
          "pid" : 501,
          "rssBytes" : 1610612736,
          "user" : "you"
        },
        {
          "cpuPercent" : 12.5,
          "name" : "Safari",
          "pid" : 502,
          "rssBytes" : 2147483648,
          "user" : "you"
        }
      ],
      "reachable" : true,
      "release" : "macOS 27.0",
      "sampledAt" : "2026-11-30T11:59:55Z",
      "source" : "native",
      "stale" : false
    },
    {
      "ageSeconds" : 10,
      "consecutiveFailures" : 0,
      "cores" : {
        "logical" : 16
      },
      "cpu" : {
        "idle" : 97.5,
        "iowait" : 0.3,
        "percent" : 2.5,
        "system" : 0.8,
        "user" : 1.5
      },
      "disks" : [
        {
          "freeBytes" : 140000000000,
          "mount" : "/",
          "totalBytes" : 200000000000
        },
        {
          "freeBytes" : 900000000000,
          "mount" : "/data",
          "totalBytes" : 2000000000000
        }
      ],
      "headroom" : {
        "availableMemoryBytes" : 57982058496,
        "busy" : false,
        "freeCores" : 15.5
      },
      "kind" : "linux",
      "load" : {
        "fifteen" : 0.13,
        "five" : 0.25,
        "one" : 0.5,
        "perCore" : 0.031
      },
      "memory" : {
        "availableBytes" : 57982058496,
        "swapTotalBytes" : 0,
        "swapUsedBytes" : 0,
        "totalBytes" : 68719476736,
        "usedBytes" : 8589934592
      },
      "name" : "Build VM",
      "network" : {
        "rxBytesPerSecond" : 12000,
        "txBytesPerSecond" : 3000
      },
      "reachable" : true,
      "release" : "Ubuntu 24.04 LTS",
      "sampledAt" : "2026-11-30T11:59:50Z",
      "source" : "agent",
      "ssh" : "build-vm",
      "stale" : false
    },
    {
      "ageSeconds" : 2,
      "consecutiveFailures" : 0,
      "cores" : {
        "logical" : 10
      },
      "cpu" : {
        "idle" : 3,
        "percent" : 97
      },
      "disks" : [
        {
          "freeBytes" : 20000000000,
          "mount" : "/System/Volumes/Data",
          "totalBytes" : 494000000000
        }
      ],
      "headroom" : {
        "availableMemoryBytes" : 2147483648,
        "busy" : true,
        "freeCores" : 0
      },
      "kind" : "macos",
      "load" : {
        "fifteen" : 8,
        "five" : 9.5,
        "one" : 11,
        "perCore" : 1.1
      },
      "memory" : {
        "availableBytes" : 2147483648,
        "pressure" : "warning",
        "swapTotalBytes" : 4294967296,
        "swapUsedBytes" : 3221225472,
        "totalBytes" : 34359738368,
        "usedBytes" : 32212254720
      },
      "name" : "Studio Mac",
      "network" : {
        "rxBytesPerSecond" : 0,
        "txBytesPerSecond" : 0
      },
      "reachable" : true,
      "release" : "macOS 26.1",
      "sampledAt" : "2026-11-30T11:59:58Z",
      "source" : "machinestatus",
      "ssh" : "studio-mac",
      "stale" : false
    },
    {
      "ageSeconds" : 10800,
      "consecutiveFailures" : 4,
      "cores" : {
        "logical" : 16
      },
      "cpu" : {
        "idle" : 97.5,
        "iowait" : 0.3,
        "percent" : 2.5,
        "system" : 0.8,
        "user" : 1.5
      },
      "disks" : [
        {
          "freeBytes" : 140000000000,
          "mount" : "/",
          "totalBytes" : 200000000000
        },
        {
          "freeBytes" : 900000000000,
          "mount" : "/data",
          "totalBytes" : 2000000000000
        }
      ],
      "headroom" : {
        "availableMemoryBytes" : 57982058496,
        "busy" : false,
        "freeCores" : 15.5
      },
      "kind" : "linux",
      "load" : {
        "fifteen" : 0.13,
        "five" : 0.25,
        "one" : 0.5,
        "perCore" : 0.031
      },
      "memory" : {
        "availableBytes" : 57982058496,
        "swapTotalBytes" : 0,
        "swapUsedBytes" : 0,
        "totalBytes" : 68719476736,
        "usedBytes" : 8589934592
      },
      "name" : "Old VM",
      "network" : {
        "rxBytesPerSecond" : 12000,
        "txBytesPerSecond" : 3000
      },
      "reachable" : false,
      "release" : "Ubuntu 24.04 LTS",
      "sampledAt" : "2026-11-30T09:00:00Z",
      "source" : "machinestatus",
      "ssh" : "old-vm",
      "stale" : true
    }
  ],
  "maxAgeSeconds" : 120,
  "schemaVersion" : 1
}
"""#

    static let pickGolden = #"""
{
  "appRunning" : true,
  "best" : {
    "ageSeconds" : 10,
    "considered" : true,
    "fits" : true,
    "headroom" : {
      "availableMemoryBytes" : 57982058496,
      "busy" : false,
      "freeCores" : 15.5
    },
    "kind" : "linux",
    "loadFive" : 0.25,
    "logicalCores" : 16,
    "maxDiskFreeBytes" : 900000000000,
    "maxDiskMount" : "/data",
    "name" : "Build VM",
    "rank" : 1,
    "reasons" : [

    ],
    "source" : "agent",
    "ssh" : "build-vm"
  },
  "candidates" : [
    {
      "ageSeconds" : 10,
      "considered" : true,
      "fits" : true,
      "headroom" : {
        "availableMemoryBytes" : 57982058496,
        "busy" : false,
        "freeCores" : 15.5
      },
      "kind" : "linux",
      "loadFive" : 0.25,
      "logicalCores" : 16,
      "maxDiskFreeBytes" : 900000000000,
      "maxDiskMount" : "/data",
      "name" : "Build VM",
      "rank" : 1,
      "reasons" : [

      ],
      "source" : "agent",
      "ssh" : "build-vm"
    },
    {
      "ageSeconds" : 5,
      "considered" : true,
      "fits" : true,
      "headroom" : {
        "availableMemoryBytes" : 17179869184,
        "busy" : false,
        "freeCores" : 7.5
      },
      "kind" : "local",
      "loadFive" : 3.75,
      "logicalCores" : 12,
      "maxDiskFreeBytes" : 352000000000,
      "maxDiskMount" : "/System/Volumes/Data",
      "name" : "This Mac",
      "rank" : 2,
      "reasons" : [

      ],
      "source" : "native"
    },
    {
      "ageSeconds" : 2,
      "considered" : true,
      "fits" : false,
      "headroom" : {
        "availableMemoryBytes" : 2147483648,
        "busy" : true,
        "freeCores" : 0
      },
      "kind" : "macos",
      "loadFive" : 9.5,
      "logicalCores" : 10,
      "maxDiskFreeBytes" : 20000000000,
      "maxDiskMount" : "/System/Volumes/Data",
      "name" : "Studio Mac",
      "reasons" : [
        "cores",
        "memory"
      ],
      "source" : "machinestatus",
      "ssh" : "studio-mac"
    },
    {
      "ageSeconds" : 10800,
      "considered" : false,
      "fits" : false,
      "headroom" : {
        "availableMemoryBytes" : 57982058496,
        "busy" : false,
        "freeCores" : 15.5
      },
      "kind" : "linux",
      "loadFive" : 0.25,
      "logicalCores" : 16,
      "maxDiskFreeBytes" : 900000000000,
      "maxDiskMount" : "/data",
      "name" : "Old VM",
      "reasons" : [
        "unreachable",
        "stale"
      ],
      "source" : "machinestatus",
      "ssh" : "old-vm"
    }
  ],
  "generatedAt" : "2026-11-30T12:00:00Z",
  "maxAgeSeconds" : 120,
  "requirements" : {
    "cores" : 4,
    "exclude" : [

    ],
    "memoryBytes" : 8589934592,
    "only" : [

    ]
  }
}
"""#
}
