import AppKit
import FleetBarCore
import SwiftUI

/// Stats' list of top processes: an icon, the name and one or two values
/// on the right. Two value columns are headed by coloured dots.
struct StatsProcessList: View {
    struct Column {
        var title: String
        /// A dot instead of the title, for paired columns (read and write).
        var color: Color?
        var help: String?
        var width: CGFloat = 62
        var value: (ProcessUsage) -> String
    }

    let processes: [ProcessUsage]
    let columns: [Column]
    let isLocal: Bool
    var limit = 8
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("プロセス")
                    .help(note ?? "")
                Spacer(minLength: 4)
                ForEach(columns.indices, id: \.self) { index in
                    header(columns[index])
                        .frame(width: columns[index].width, alignment: .trailing)
                        .help(columns[index].help ?? "")
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            .frame(height: StatsMetrics.rowHeight)
            if processes.isEmpty {
                Text("まだありません")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(height: StatsMetrics.rowHeight)
            }
            ForEach(processes.prefix(limit)) { process in
                HStack(spacing: 5) {
                    ProcessIcon(process: process, isLocal: isLocal)
                        .frame(width: 12, height: 12)
                    Text(process.command)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(process.commandLine ?? process.command)
                    Spacer(minLength: 4)
                    ForEach(columns.indices, id: \.self) { index in
                        Text(columns[index].value(process))
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .lineLimit(1)
                            .frame(width: columns[index].width, alignment: .trailing)
                    }
                }
                .frame(height: StatsMetrics.rowHeight)
            }
            if let note {
                Text(note)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private func header(_ column: Column) -> some View {
        if let color = column.color {
            Circle().fill(color).frame(width: 8, height: 8)
        } else {
            Text(column.title)
        }
    }
}

extension StatsProcessList.Column {
    static var cpu: Self {
        Self(
            title: "%CPU",
            help: "1コアを使い切ると100%。複数のコアを使うプロセスは100%を超えます。",
            value: { String(format: "%.1f%%", $0.cpuPercent) }
        )
    }

    static var memory: Self {
        Self(
            title: "メモリ",
            help: "常駐メモリ（RSS）",
            value: { $0.residentBytes.map(Format.shortBytes) ?? "—" }
        )
    }
}

/// A process's icon: on This Mac the icon of the app it belongs to, or
/// the generic one of a command-line tool, as Stats does; on another host
/// a symbol.
struct ProcessIcon: View {
    let process: ProcessUsage
    let isLocal: Bool

    var body: some View {
        if isLocal {
            Image(nsImage: ProcessIcons.icon(pid: process.pid, path: process.commandLine))
                .resizable()
                .interpolation(.high)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
    }
}

/// App icons by bundle, read once each. Only drawn rows ask, so nothing is
/// looked up while the popover and the windows are closed.
@MainActor
enum ProcessIcons {
    private static var cache: [String: NSImage] = [:]
    private static let generic = NSWorkspace.shared.icon(forFile: "/bin/bash")

    /// `path` is the executable or a command line starting with it; without
    /// one the process's own path is asked for.
    static func icon(pid: Int, path: String?) -> NSImage {
        guard let bundle = bundlePath(path) ?? bundlePath(executablePath(pid: pid)) else { return generic }
        if let image = cache[bundle] { return image }
        guard FileManager.default.fileExists(atPath: bundle) else { return generic }
        // A bound for a long-running app; app bundles are few.
        if cache.count > 256 { cache.removeAll() }
        let image = NSWorkspace.shared.icon(forFile: bundle)
        cache[bundle] = image
        return image
    }

    /// The outermost `.app` in a path: a helper inside an app shows the
    /// app's icon.
    nonisolated static func bundlePath(_ path: String?) -> String? {
        guard let path, path.hasPrefix("/") else { return nil }
        if let range = path.range(of: ".app/") {
            return String(path[..<range.lowerBound]) + ".app"
        }
        return path.hasSuffix(".app") ? path : nil
    }

    private static func executablePath(pid: Int) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard pid > 0, proc_pidpath(Int32(pid), &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
