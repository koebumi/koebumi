import SwiftUI

/// AI の回答の Markdown を、見出し・箇条書き・コード・表に整えて出す
struct MarkdownView: View {
    var text: String
    var isStreaming = false

    var body: some View {
        let blocks = MarkdownParser.parse(text, isStreaming: isStreaming)
        MarkdownBlocks(blocks: blocks, isStreaming: isStreaming)
            .font(.ui(13.5))
            .foregroundStyle(Palette.text)
            .tint(Color.dynamic(0x2563eb, 0x7cb0ff))
            .textSelection(.enabled)
            // リンクは MarkdownInline で Web のページだけに絞ってあるが、開くときにも確かめる
            .environment(\.openURL, OpenURLAction { MarkdownInline.isAllowed($0) ? .systemAction : .discarded })
    }
}

private struct MarkdownBlocks: View {
    var blocks: [MarkdownBlock]
    var isStreaming: Bool
    var spacing: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 回答が伸びても前のまとまりは同じ番号のままなので、最後のまとまりだけが作り直される
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, isStreaming: isStreaming && index == blocks.count - 1)
                    .equatable()
                    .padding(.top, index == 0 ? 0 : gap(before: block))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gap(before block: MarkdownBlock) -> CGFloat {
        if case .heading = block { return spacing + 6 }
        return spacing
    }
}

private struct MarkdownBlockView: View, Equatable {
    var block: MarkdownBlock
    var isStreaming: Bool

    nonisolated static func == (a: Self, b: Self) -> Bool { a.block == b.block && a.isStreaming == b.isStreaming }

    var body: some View {
        switch block {
        case .heading(let level, let text):
            inline(text)
                .font(.ui(level == 1 ? 17 : level == 2 ? 15.5 : 14, .semibold))
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            inline(text)
        case .list(let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(item.number.map { "\($0)." } ?? "•")
                            .monospacedDigit()
                            .foregroundStyle(Palette.textSecondary)
                            .frame(minWidth: 14, alignment: item.number == nil ? .center : .trailing)
                        MarkdownBlocks(blocks: item.blocks, isStreaming: isStreaming && index == items.count - 1, spacing: 5)
                    }
                }
            }
        case .quote(let blocks):
            MarkdownBlocks(blocks: blocks, isStreaming: isStreaming, spacing: 6)
                .foregroundStyle(Palette.textSecondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Capsule().fill(Palette.controlBorder).frame(width: 3) }
        case .code(let language, let code):
            CodeBlock(language: language, code: code)
        case .table(let table):
            MarkdownTableView(table: table)
        case .rule:
            Rectangle().fill(Palette.divider).frame(height: 1).padding(.vertical, 3)
        }
    }

    private func inline(_ text: String) -> some View {
        Text(MarkdownInline.styled(text, isStreaming: isStreaming))
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension MarkdownInline {
    /// 画面に出す文。`コード` には薄い地を付ける
    static func styled(_ text: String, isStreaming: Bool = false) -> AttributedString {
        var result = attributed(text, isStreaming: isStreaming)
        for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
            result[run.range].backgroundColor = Palette.hover
            result[run.range].font = .system(size: 12.5, design: .monospaced)
        }
        return result
    }
}

/// コード。長い行は折り返さずに横へスクロールし、コードだけをコピーできる
private struct CodeBlock: View {
    var language: String
    var code: String
    @State private var copied = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? t("コード", "Code") : language)
                    .font(.ui(11, .medium))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                Spacer()
                IconButton(symbol: copied ? "checkmark" : "doc.on.doc", help: t("コードをコピー", "Copy code"), size: 22) {
                    TextInserter.copyToClipboard(code)
                    copied = true
                }
                .accessibilityLabel(copied ? t("コピーしました", "Copied") : t("コードをコピー", "Copy code"))
            }
            .padding(.leading, 12)
            .padding(.trailing, 5)
            .frame(height: 28)
            ScrollView(.horizontal) {
                Text(code.isEmpty ? " " : code)
                    .font(.system(size: 12, design: .monospaced))
                    .lineSpacing(2.5)
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            .scrollIndicators(.automatic)
        }
        .background(shape.fill(Palette.card))
        .overlay(shape.strokeBorder(Palette.cardBorder))
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
        .onChange(of: code) { copied = false }
    }
}

/// 表。4 列までは幅に収めて折り返し、それより多ければ横へスクロールする
private struct MarkdownTableView: View {
    var table: MarkdownTable

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Group {
            if table.header.count <= 4 {
                cells
            } else {
                ScrollView(.horizontal) { cells }
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.cardBorder))
    }

    private var cells: some View {
        TableLayout(columns: table.header.count) {
            ForEach(Array(([table.header] + table.rows).enumerated()), id: \.offset) { row, texts in
                ForEach(Array(texts.enumerated()), id: \.offset) { column, text in
                    cell(text, alignment: table.alignments[column], isHeader: row == 0)
                }
            }
        }
    }

    private func cell(_ text: String, alignment: MarkdownTable.Alignment, isHeader: Bool) -> some View {
        Text(MarkdownInline.styled(text))
            .font(.ui(12.5, isHeader ? .semibold : .regular))
            .lineSpacing(2)
            .multilineTextAlignment(alignment == .center ? .center : alignment == .trailing ? .trailing : .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: alignment == .center ? .top : alignment == .trailing ? .topTrailing : .topLeading)
            .background(isHeader ? Palette.card : .clear)
            .overlay(alignment: .top) {
                if !isHeader { Rectangle().fill(Palette.divider).frame(height: 1) }
            }
    }
}

/// 列の幅を中身に合わせて分ける表の並べ方。中身は行ごとに左から渡す
private struct TableLayout: Layout {
    var columns: Int
    /// 横へスクロールするときの、1 列の幅の上限
    private static let scrollingLimit: CGFloat = 180

    private func measure(_ width: CGFloat?, _ subviews: Subviews) -> (widths: [CGFloat], heights: [CGFloat]) {
        var natural = Array(repeating: CGFloat(0), count: columns)
        for (i, cell) in subviews.enumerated() {
            natural[i % columns] = max(natural[i % columns], cell.sizeThatFits(.unspecified).width)
        }
        let widths = width.map { MarkdownTable.columnWidths(natural: natural, total: $0) } ?? natural.map { min($0, Self.scrollingLimit) }
        var heights = Array(repeating: CGFloat(0), count: (subviews.count + columns - 1) / columns)
        for (i, cell) in subviews.enumerated() {
            heights[i / columns] = max(heights[i / columns], cell.sizeThatFits(ProposedViewSize(width: widths[i % columns], height: nil)).height)
        }
        return (widths, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (widths, heights) = measure(proposal.width.flatMap { $0.isFinite ? $0 : nil }, subviews)
        return CGSize(width: widths.reduce(0, +), height: heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (widths, heights) = measure(bounds.width, subviews)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            var x = bounds.minX
            for (column, width) in widths.enumerated() where row * columns + column < subviews.count {
                subviews[row * columns + column].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: width, height: height))
                x += width
            }
            y += height
        }
    }
}
