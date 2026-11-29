import SwiftUI

/// A table of the detail window, laid out by SwiftUI alone: a header of
/// column titles, which sort the rows where the column has an order, then
/// one line per row with a hairline between lines.
///
/// It replaces SwiftUI's `Table`, which on macOS is AppKit's NSTableView
/// with automatic row heights. That table re-entered its own row-height
/// cache, and AppKit logged "Application performed a reentrant operation
/// in its NSTableView delegate", which it says will become an assert. It
/// did so in two ways: when a new order moved rows (the processes are
/// sorted again every round), and when an accessibility client (a window
/// manager, an automation tool) read cells out of sight, which made AppKit
/// create their rows and measure them, while their SwiftUI cells reported
/// their height and the table noted the change in the middle of the
/// measurement. Plain SwiftUI lines keep no such cache.
struct DetailTable<Row>: View {
    struct Column {
        var title: String
        /// A fixed width; nil for the one column that takes the rest.
        var width: CGFloat?
        var alignment: Alignment = .leading
        /// What the column sorts by, in ascending order; nil when its title
        /// does not sort.
        var comparator: KeyPathComparator<Row>?
        /// The order of a first click: numbers start with the largest.
        var firstOrder: SortOrder = .forward
        var cell: (Row) -> AnyView
    }

    /// The rows, in the order to show them (the caller sorts them by
    /// `sortOrder`).
    let rows: [Row]
    let columns: [Column]
    /// The order a click on a title sets; empty for `defaultOrder`.
    @Binding var sortOrder: [KeyPathComparator<Row>]
    var defaultOrder: [KeyPathComparator<Row>] = []

    static var lineHeight: CGFloat { 24 }
    private static var spacing: CGFloat { 12 }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // Lines are identified by place: a new order shows other values
            // in the same lines.
            ForEach(Array(rows.enumerated()), id: \.offset) { place, row in
                if place > 0 {
                    Divider()
                        .opacity(0.6)
                }
                line(row)
            }
        }
        .padding(.horizontal, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
    }

    private var header: some View {
        HStack(spacing: Self.spacing) {
            ForEach(columns.indices, id: \.self) { index in
                place(title(columns[index]), in: columns[index])
            }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(height: Self.lineHeight)
    }

    private func line(_ row: Row) -> some View {
        HStack(spacing: Self.spacing) {
            ForEach(columns.indices, id: \.self) { index in
                place(columns[index].cell(row).lineLimit(1), in: columns[index])
            }
        }
        .font(.system(size: 13))
        .frame(height: Self.lineHeight)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func place(_ content: some View, in column: Column) -> some View {
        if let width = column.width {
            content.frame(width: width, alignment: column.alignment)
        } else {
            content.frame(maxWidth: .infinity, alignment: column.alignment)
        }
    }

    @ViewBuilder
    private func title(_ column: Column) -> some View {
        if let comparator = column.comparator {
            let active = (sortOrder.first ?? defaultOrder.first).flatMap { $0.keyPath == comparator.keyPath ? $0.order : nil }
            Button {
                sort(by: comparator, firstOrder: column.firstOrder, current: active)
            } label: {
                HStack(spacing: 3) {
                    Text(column.title)
                    if let active {
                        Image(systemName: active == .forward ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("「\(column.title)」で並べ替えます（もう一度で逆順）")
        } else {
            Text(column.title)
        }
    }

    /// A click on a title: that column, in the other order if it already
    /// sorts the rows.
    private func sort(by comparator: KeyPathComparator<Row>, firstOrder: SortOrder, current: SortOrder?) {
        var next = comparator
        if let current {
            next.order = current == .forward ? .reverse : .forward
        } else {
            next.order = firstOrder
        }
        sortOrder = [next]
    }
}
