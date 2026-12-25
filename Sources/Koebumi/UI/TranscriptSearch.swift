import SwiftUI

/// 検索で比べるための文。大文字と小文字、全角と半角、ひらがなとカタカナをそろえ、元の文のどこに当たるかを持つ
struct FoldedText: Equatable {
    private(set) var scalars: [UInt32] = []
    /// 元の文での範囲（unicodeScalars の番号）。「ｶﾞ」のように、2 つが 1 つになることがある
    private(set) var starts: [Int] = []
    private(set) var ends: [Int] = []

    init(_ text: String) {
        var position = 0
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if let mark = Self.sound(value), let last = scalars.last, let voiced = Self.voiced(last, mark) {
                scalars[scalars.count - 1] = voiced
                ends[ends.count - 1] = position + 1
            } else {
                add(value, scalar, position)
            }
            position += 1
        }
    }

    private mutating func add(_ value: UInt32, _ scalar: Unicode.Scalar, _ position: Int) {
        func put(_ value: UInt32) {
            scalars.append(value)
            starts.append(position)
            ends.append(position + 1)
        }
        func lower(_ value: UInt32) -> UInt32 { (0x41...0x5A).contains(value) ? value + 0x20 : value }
        switch value {
        case ..<0x80: put(lower(value))
        case 0x3000: put(0x20)
        case 0x3041...0x3096, 0x309D, 0x309E: put(value + 0x60)
        case 0xFF01...0xFF5E: put(lower(value - 0xFEE0))
        case 0xFF61...0xFF9D: put(Self.halfwidth[Int(value - 0xFF61)])
        // 漢字などに、大文字と小文字はない
        case 0x2000...: put(value)
        default: for lowered in scalar.properties.lowercaseMapping.unicodeScalars { put(lowered.value) }
        }
    }

    /// 半角のカタカナと記号（U+FF61 から順に）
    private static let halfwidth = "。「」、・ヲァィゥェォャュョッーアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワン".unicodeScalars.map(\.value)
    private static let voiceable = Set("カキクケコサシスセソタチツテトハヒフヘホ".unicodeScalars.map(\.value))
    private static let popping = Set("ハヒフヘホ".unicodeScalars.map(\.value))

    /// 濁点なら 1、半濁点なら 2
    private static func sound(_ value: UInt32) -> UInt32? {
        switch value {
        case 0x3099, 0xFF9E: 1
        case 0x309A, 0xFF9F: 2
        default: nil
        }
    }

    private static func voiced(_ base: UInt32, _ mark: UInt32) -> UInt32? {
        if mark == 1, base == 0x30A6 { return 0x30F4 }
        return (mark == 1 ? voiceable : popping).contains(base) ? base + mark : nil
    }

    /// 合う所を前から順に。重なりは数えない
    func ranges(of query: FoldedText) -> [Range<Int>] {
        let needle = query.scalars, count = needle.count
        guard let first = needle.first, scalars.count >= count else { return [] }
        var found: [Range<Int>] = [], i = 0
        scalars.withUnsafeBufferPointer { text in
            while i <= text.count - count {
                if text[i] == first, (1..<count).allSatisfy({ text[i + $0] == needle[$0] }) {
                    found.append(starts[i]..<ends[i + count - 1])
                    i += count
                } else {
                    i += 1
                }
            }
        }
        return found
    }
}

/// 1 つの発言の中の、色を付ける所
struct TranscriptMark: Equatable {
    /// unicodeScalars の番号
    var ranges: [Range<Int>]
    /// ranges の中の、今いる 1 つ
    var current: Int?

    func highlighted(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let scalars = text.unicodeScalars
        for (i, range) in ranges.enumerated() {
            guard let start = scalars.index(text.startIndex, offsetBy: range.lowerBound, limitedBy: text.endIndex),
                  let end = scalars.index(text.startIndex, offsetBy: range.upperBound, limitedBy: text.endIndex), start < end,
                  let part = Range(text.rangeOfComposedCharacterSequences(for: start..<end), in: result) else { continue }
            result[part].swiftUI.backgroundColor = i == current ? Color.dynamic(0xffc53d, 0xfbbf24) : Color.dynamic(0xffe9b0, 0x5c4710)
            if i == current { result[part].swiftUI.foregroundColor = Color(red: 0.09, green: 0.09, blue: 0.09) }
        }
        return result
    }
}

/// 終わった会議の書き起こしの検索。行は隠さず、合う所に色を付け、順に回る
@MainActor
final class TranscriptSearch: ObservableObject {
    struct Hit: Equatable {
        /// 発言の番号
        var id: Int
        /// その発言の中で何番目か
        var index: Int
    }

    /// 見せる発言。同じ発言でも、進むたびに step が変わる
    struct Reveal: Equatable {
        var id: Int
        var step: Int
    }

    struct Found: Equatable {
        var hits: [Hit] = []
        var current: Int?
        var marks: [Int: TranscriptMark] = [:]
    }

    @Published var query = "" { didSet { if query != oldValue { refresh(keepsPlace: false) } } }
    @Published private(set) var found = Found()
    @Published private(set) var reveal: Reveal?
    private var rows: [TranscriptRow] = []
    /// 比べるための文は、発言ごとに 1 回だけ作る
    private var folded: [Int: (text: String, folded: FoldedText)] = [:]
    private var step = 0

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 「1 / 5」。合う所がなければ「なし」、打っていなければ空
    var status: String {
        if let current = found.current { return "\(current + 1) / \(found.hits.count)" }
        return trimmed.isEmpty ? "" : t("なし", "None")
    }

    func update(_ rows: [TranscriptRow]) {
        guard rows != self.rows else { return }
        self.rows = rows
        if !trimmed.isEmpty { refresh(keepsPlace: true) }
    }

    /// 次（1）か前（-1）へ。端まで行ったら、反対の端へ回る
    func move(by step: Int) {
        guard let current = found.current else { return }
        let count = found.hits.count
        go(to: (current + step + count) % count)
    }

    func clear() { query = "" }
    /// 別の中身に切り替えた。戻ったときや、根拠から飛んできたときに、検索の所へ動かさない
    func leave() { reveal = nil }

    private func refresh(keepsPlace: Bool) {
        let old = keepsPlace ? found.current.map { found.hits[$0] } : nil
        let needle = FoldedText(trimmed)
        guard !needle.scalars.isEmpty else {
            found = Found()
            reveal = nil
            return
        }
        var new = Found()
        for row in rows {
            let text = row.utterance.text
            let target: FoldedText
            if let known = folded[row.id], known.text == text { target = known.folded } else {
                target = FoldedText(text)
                folded[row.id] = (text, target)
            }
            let ranges = target.ranges(of: needle)
            guard !ranges.isEmpty else { continue }
            new.marks[row.id] = TranscriptMark(ranges: ranges)
            for i in ranges.indices { new.hits.append(Hit(id: row.id, index: i)) }
        }
        found = new
        guard !new.hits.isEmpty else { return reveal = nil }
        if let old, let same = new.hits.firstIndex(of: old) { go(to: same, moves: false) } else { go(to: 0) }
    }

    private func go(to index: Int, moves: Bool = true) {
        var new = found
        if let current = new.current { new.marks[new.hits[current].id]?.current = nil }
        let hit = new.hits[index]
        new.current = index
        new.marks[hit.id]?.current = hit.index
        found = new
        guard moves else { return }
        step += 1
        reveal = Reveal(id: hit.id, step: step)
    }
}

/// 書き起こしを検索する欄。⌘F で移り、Enter で次、Shift + Enter で前、Esc で消す
struct TranscriptSearchField: View {
    @ObservedObject var search: TranscriptSearch
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous), placeholder = t("書き起こしを検索", "Search transcript")
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
            // 変換の途中の Enter は変換を決めるだけで、onSubmit は呼ばれない
            TextField("", text: $search.query, prompt: Text(placeholder).foregroundStyle(Palette.textSecondary))
                .textFieldStyle(.plain)
                .focusEffectDisabled()
                .font(.ui(13))
                .foregroundStyle(Palette.text)
                .focused($focused)
                .onSubmit { move(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1) }
                .onExitCommand { if search.query.isEmpty { focused = false } else { search.clear() } }
                .accessibilityLabel(placeholder)
            if !search.status.isEmpty {
                Text(search.status).font(.ui(12).monospacedDigit()).foregroundStyle(Palette.textSecondary).fixedSize()
            }
            if !search.found.hits.isEmpty {
                HStack(spacing: 0) {
                    IconButton(symbol: "chevron.up", help: t("前へ", "Previous"), size: 24) { move(-1) }
                    IconButton(symbol: "chevron.down", help: t("次へ", "Next"), size: 24) { move(1) }
                }
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, search.found.hits.isEmpty ? 9 : 3)
        .frame(minWidth: 120, idealWidth: 250, maxWidth: 250)
        .frame(height: 30)
        .layoutPriority(1)
        .background(shape.fill(Palette.control))
        .overlay(shape.strokeBorder(focused ? Palette.textSecondary : Palette.controlBorder, lineWidth: focused ? 1.5 : 1))
        .contentShape(shape)
        .onTapGesture { focused = true }
        .background {
            Button("") { focused = true }.keyboardShortcut("f", modifiers: .command).opacity(0).accessibilityHidden(true)
        }
        .motion(.hover, value: focused)
    }

    private func move(_ step: Int) {
        search.move(by: step)
        focused = true
        if !search.status.isEmpty { AccessibilityNotification.Announcement(search.status).post() }
    }
}
