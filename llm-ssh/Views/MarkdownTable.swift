import SwiftUI

/// A table in Markdown, as GitHub defines it.
nonisolated struct MarkdownTable: Equatable {
  /// How each column is aligned.
  ///
  /// There are as many as there are cells in the header and in every row.
  var alignments: [HorizontalAlignment]
  /// The column names, in inline Markdown.
  var header: [String]
  /// The cells of each row, in inline Markdown.
  var rows: [[String]]

  /// Reads a table from the start of some lines.
  ///
  /// It ends at the first line without a `|`. GitHub would go on up to an empty line, but models
  /// sometimes forget that one, and then their next paragraph isn't meant to be a row.
  ///
  /// - Parameter lines: The lines, which may go on after the table.
  /// - Returns: The table and how many lines it takes, or nil if the lines don't start with one.
  static func read(from lines: ArraySlice<Substring>) -> (table: MarkdownTable, lineCount: Int)? {
    guard lines.count >= 2,
      let header = cells(in: lines[lines.startIndex]),
      let delimiters = cells(in: lines[lines.startIndex + 1]),
      header.count == delimiters.count
    else { return nil }
    let alignments = delimiters.compactMap(alignment)
    guard alignments.count == header.count else { return nil }
    var rows: [[String]] = []
    for line in lines.dropFirst(2) {
      guard let row = cells(in: line) else { break }
      rows.append(header.indices.map { $0 < row.count ? row[$0] : "" })
    }
    return (MarkdownTable(alignments: alignments, header: header, rows: rows), rows.count + 2)
  }

  /// Splits a line at each `|`, except for escaped ones.
  ///
  /// - Parameter line: The line.
  /// - Returns: The cells, or nil if the line can't be a part of a table.
  private static func cells(in line: Substring) -> [String]? {
    guard line.contains("|") else { return nil }
    var cells = [""]
    var isEscaped = false
    for character in line.trimmingCharacters(in: .whitespaces) {
      if character == "|", !isEscaped {
        cells.append("")
      } else {
        // The backslash is only there for the table.
        if character == "|" { cells[cells.count - 1].removeLast() }
        cells[cells.count - 1].append(character)
      }
      isEscaped = character == "\\"
    }
    // The ones at both ends of the line are optional.
    if cells.first == "" { cells.removeFirst() }
    if cells.last == "" { cells.removeLast() }
    return cells.isEmpty ? nil : cells.map { $0.trimmingCharacters(in: .whitespaces) }
  }

  /// Reads a cell of the line below the header, such as `:--`.
  ///
  /// - Parameter delimiter: The cell.
  /// - Returns: The alignment of the column, or nil if the cell is something else.
  private static func alignment(of delimiter: String) -> HorizontalAlignment? {
    guard delimiter.wholeMatch(of: /:?-+:?/) != nil else { return nil }
    guard delimiter.hasSuffix(":") else { return .leading }
    return delimiter.hasPrefix(":") ? .center : .trailing
  }
}

/// Shows a table as wide as the text around it, the way the Claude app does.
///
/// If the columns would get too narrow, each row becomes a list of its cells instead.
struct MarkdownTableView: View {
  let table: MarkdownTable

  var body: some View {
    ViewThatFits(in: .horizontal) {
      columns
      list
    }
    .font(.system(size: 15))
    .foregroundStyle(Theme.text)
    .lineSpacing(2)
    .textSelection(.enabled)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 4)
  }

  /// The table with all of its columns.
  private var columns: some View {
    TableLayout(alignments: table.alignments) {
      ForEach(Array(table.header.enumerated()), id: \.offset) { column, name in
        headerCell(name).multilineTextAlignment(textAlignment(of: column))
      }
      ForEach(Array(table.rows.enumerated()), id: \.offset) { _, cells in
        ForEach(Array(cells.enumerated()), id: \.offset) { column, cell in
          Text(AttributedString.tern(markdown: cell))
            .multilineTextAlignment(textAlignment(of: column))
            .padding(.vertical, 9)
            .accessibilityLabel(spoken(cell, in: column))
        }
      }
      // Below the header, and between the rows.
      ForEach(0..<max(1, table.rows.count), id: \.self) { index in
        line(isBelowHeader: index == 0).layoutValue(key: IsLine.self, value: true)
      }
    }
  }

  /// The rows below each other, each with its first cell on top and the names of the others.
  private var list: some View {
    VStack(alignment: .leading, spacing: 0) {
      // Without rows, such as while the model still writes, the other names would be nowhere.
      ForEach(table.rows.isEmpty ? Array(table.header.indices) : [0], id: \.self) { column in
        headerCell(table.header[column])
      }
      line(isBelowHeader: true)
      ForEach(Array(table.rows.enumerated()), id: \.offset) { index, cells in
        if index > 0 { line(isBelowHeader: false) }
        VStack(alignment: .leading, spacing: 0) {
          if !cells[0].isEmpty {
            Text(AttributedString.tern(markdown: cells[0]))
              .padding(.vertical, 4)
              .accessibilityLabel(spoken(cells[0], in: 0))
          }
          TableLayout(alignments: [.leading, .leading], hasNames: true) {
            ForEach(cells.indices.dropFirst().filter { !cells[$0].isEmpty }, id: \.self) { column in
              Text(AttributedString.tern(markdown: table.header[column]))
                .foregroundStyle(Theme.textMuted)
                .padding(.vertical, 4)
                .accessibilityHidden(true)
              Text(AttributedString.tern(markdown: cells[column]))
                .padding(.vertical, 4)
                .accessibilityLabel(spoken(cells[column], in: column))
            }
          }
        }
        .padding(.vertical, 6)
      }
    }
  }

  /// What VoiceOver says for a cell, which starts with the name of its column.
  private func spoken(_ cell: String, in column: Int) -> Text {
    let value = AttributedString.tern(markdown: cell)
    guard !cell.isEmpty, !table.header[column].isEmpty else { return Text(value) }
    return Text(
      AttributedString.tern(markdown: table.header[column]) + AttributedString(": ") + value
    )
  }

  private func headerCell(_ name: String) -> some View {
    Text(AttributedString.tern(markdown: name))
      .fontWeight(.semibold)
      .padding(.top, 4)
      .padding(.bottom, 9)
      .accessibilityAddTraits(.isHeader)
  }

  private func line(isBelowHeader: Bool) -> some View {
    Rectangle().fill(isBelowHeader ? Theme.border : Theme.divider).frame(height: 1)
  }

  private func textAlignment(of column: Int) -> TextAlignment {
    switch table.alignments[column] {
    case .center: .center
    case .trailing: .trailing
    default: .leading
    }
  }
}

/// Marks a line below a row of a `TableLayout`.
private nonisolated struct IsLine: LayoutValueKey {
  static let defaultValue = false
}

/// Puts cells in rows and columns that take the whole width.
///
/// The cells come first, row by row, and then the lines: one for each row from the top, as far as
/// there are any.
struct TableLayout: Layout {
  struct Cache {
    /// How wide each column would be without a line break.
    var ideals: [CGFloat]
  }

  /// The space between two columns.
  private static let gap: CGFloat = 24
  /// How narrow a column with longer texts may get.
  private static let minimum: CGFloat = 100

  /// How each column is aligned.
  let alignments: [HorizontalAlignment]
  /// Whether the first of two columns has the names of what's in the other one.
  ///
  /// It takes a third of the width then, so that several tables below each other line up.
  var hasNames = false

  /// Divides the width among the columns.
  ///
  /// - Parameters:
  ///   - available: The width without the gaps.
  ///   - ideals: How wide each column would be without a line break.
  /// - Returns: The widths. If there's enough room, all get the same on top. Otherwise, the narrow
  ///   ones keep their width, and the others share the rest.
  static func widths(in available: CGFloat, ideals: [CGFloat]) -> [CGFloat] {
    let spare = available - ideals.reduce(0, +)
    if spare >= 0 { return ideals.map { $0 + spare / CGFloat(ideals.count) } }
    var widths = ideals
    var rest = max(0, available)
    for (index, column) in ideals.indices.sorted(by: { ideals[$0] < ideals[$1] }).enumerated() {
      widths[column] = min(ideals[column], rest / CGFloat(ideals.count - index))
      rest -= widths[column]
    }
    return widths
  }

  func makeCache(subviews: Subviews) -> Cache {
    var ideals = alignments.map { _ in CGFloat(0) }
    for (index, cell) in subviews.filter({ !$0[IsLine.self] }).enumerated() {
      let column = index % ideals.count
      ideals[column] = max(ideals[column], cell.sizeThatFits(.unspecified).width.rounded(.up))
    }
    return Cache(ideals: ideals)
  }

  func sizeThatFits(
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout Cache
  ) -> CGSize {
    let gaps = Self.gap * CGFloat(alignments.count - 1)
    // `ViewThatFits` asks for the ideal width, and it only needs to know whether that's too much.
    let narrowest = cache.ideals.reduce(gaps) { $0 + min($1, Self.minimum) }
    let width =
      switch proposal.width {
      case nil: narrowest
      case .some(.infinity): cache.ideals.reduce(gaps, +)
      case .some(let width): max(width, narrowest)
      }
    let rows = rows(of: subviews, widths: columnWidths(in: width, cache: cache))
    return CGSize(width: width, height: rows.reduce(0) { $0 + $1.height })
  }

  func placeSubviews(
    in bounds: CGRect,
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout Cache
  ) {
    let widths = columnWidths(in: bounds.width, cache: cache)
    let lines = subviews.filter { $0[IsLine.self] }
    var y = bounds.minY
    for (index, row) in rows(of: subviews, widths: widths).enumerated() {
      var x = bounds.minX
      for (column, cell) in row.cells.enumerated() {
        let width = widths[column]
        let spare = width - cell.size.width
        let indent: CGFloat =
          switch alignments[column] {
          case .center: spare / 2
          case .trailing: spare
          default: 0
          }
        cell.subview.place(
          at: CGPoint(x: x + indent, y: y + row.baseline - cell.baseline),
          proposal: ProposedViewSize(width: width, height: nil)
        )
        x += width + Self.gap
      }
      y += row.height
      if index < lines.count {
        lines[index].place(
          at: CGPoint(x: bounds.minX, y: y - 1),
          proposal: ProposedViewSize(width: bounds.width, height: 1)
        )
      }
    }
  }

  private struct Cell {
    let subview: LayoutSubview
    let size: CGSize
    let baseline: CGFloat
  }

  /// Cells whose first lines of text are at the same height.
  private struct Row {
    let cells: [Cell]

    var baseline: CGFloat { cells.map(\.baseline).max() ?? 0 }

    var height: CGFloat {
      cells.map { baseline - $0.baseline + $0.size.height }.max() ?? 0
    }
  }

  private func columnWidths(in width: CGFloat, cache: Cache) -> [CGFloat] {
    let available = width - Self.gap * CGFloat(alignments.count - 1)
    if hasNames { return [available / 3, available * 2 / 3] }
    return Self.widths(in: available, ideals: cache.ideals)
  }

  private func rows(of subviews: Subviews, widths: [CGFloat]) -> [Row] {
    let cells = subviews.filter { !$0[IsLine.self] }
    return stride(from: 0, to: cells.count, by: widths.count).map { start in
      Row(
        cells: zip(cells[start...], widths).map { cell, width in
          let dimensions = cell.dimensions(in: ProposedViewSize(width: width, height: nil))
          return Cell(
            subview: cell,
            size: CGSize(width: dimensions.width, height: dimensions.height),
            baseline: dimensions[.firstTextBaseline]
          )
        }
      )
    }
  }
}
