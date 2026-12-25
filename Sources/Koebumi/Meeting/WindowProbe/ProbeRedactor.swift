import Foundation

/// 記録の中の文を、報告に出せる形に置き換える。報告はクラウドの AI に渡るので、名前・題名・URL・チャットなどの元の文を 1 つも出さない。
/// 出してよいのは、ここの一覧に書いてあるものと、番号・長さ・文字の種類だけ。一覧にないものは、すべて置き換える
final class ProbeRedactor {
    /// 印に使われる決まった語。元の文ではなく、この一覧の字を出す
    static let words = [
        "unmuted", "muted", "unmute", "mute", "ミュートを解除", "ミュート解除", "ミュート中", "ミュート",
        "is speaking", "speaking", "is talking", "talking", "active speaker", "話しています", "話し中", "発言中", "発言しています", "アクティブな話者",
        "computer audio", "phone audio", "no audio connected", "コンピューター オーディオ", "コンピュータオーディオ",
        "video on", "video off", "camera on", "camera off", "microphone on", "microphone off",
        // 「マイク」だけだと、人の名前のことがある
        "ビデオオン", "ビデオオフ", "ビデオがオン", "ビデオがオフ", "カメラオン", "カメラオフ", "カメラがオン", "カメラがオフ", "マイクオン", "マイクオフ", "マイクがオン", "マイクがオフ",
        "hand raised", "raised hand", "挙手", "手を挙げています", "pinned", "ピン留め", "spotlight", "スポットライト", "(you)", "(me)", "(自分)", "(host)", "(ホスト)",
    ] + sharingWords + ["share screen", "present now", "画面を共有", "画面の共有"]

    /// 共有している間だけ出る語。「画面を共有」というボタンは、共有していなくても出ている
    static let sharingWords = [
        "is sharing", "are sharing", "sharing your screen", "screen sharing", "is presenting", "are presenting", "you are viewing", "stop sharing", "stop share",
        "stop presenting", "shared content", "画面を共有しています", "を共有しています", "共有しています", "画面共有中", "共有中", "共有を停止", "共有の停止", "共有を中止",
        "画面を表示しています", "プレゼンテーション中", "プレゼンしています", "プレゼンテーションを停止", "共有コンテンツ",
    ]

    /// 画面の部品に使われる、ありふれた語。これだけの文は、名前の候補（P）に数えない。この一覧の語を出すことはない
    private static let common = Set("""
    action actions active activity add all alt app area arrow attendee audio auto avatar back background badge bar base body border bottom box btn button buttons \
    call calling camera cancel canvas caption captions card cell center chat close closed collapse column compact component container content context control controls \
    current custom dark data default desktop detail details device dialog disabled display divider dock down drawer dropdown edit element empty enabled end enter error \
    expand fallback false field fill filter flex float floating flyout focus focused focusable footer form frame full fullscreen gallery grid group hand handle hang hangup \
    header heading height hidden hide highlight hint home horizontal host hover icon icons id image img indicator info inner input inset item items join joined key label \
    large layer layout leave left light line link list live loading lobby local lower main mask max me media meeting member menu message messages mic microphone middle min \
    minimize mode modal more mute muted name nav navigation new next none normal notification occlusion off on open option options outer outline overlay page pane panel \
    participant participants people person phone picture pin pinned placeholder player popover popup position present presentation presenter presenting preview primary \
    profile prev progress raise raised reaction reactions region remote remove right ring root roster row screen scroll search secondary section select selected self send \
    settings share shared sharing show side sidebar size slide slot small speaker speaking spotlight stack stage start state static status sticky stop strip style subtitle \
    surface switch tab table tabs talking test text thumbnail tile tiles time timer title toast toggle tool toolbar tooltip top track transparent tree true type ui unmute \
    unmuted unpin up upper user value vertical video videos view viewport visible voice volume warning web wide width window wrapper zoom teams meet google microsoft \
    fui vdi ns ms ax dom div span btn svg css js is has no not to of in with for and or the by at my you your
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let lowercasedWords = words.sorted { $0.count > $1.count }.map { (word: $0, isLatin: $0.first?.isASCII == true) }

    struct Label: Equatable {
        /// 決まった語
        var words: [String]
        /// 残りの文の番号。P は名前かもしれない短い文、T はほかの文。残りがなければ nil
        var token: String?
        var shape = ""

        var isName: Bool { token?.hasPrefix("P") == true }
        var text: String { ((token.map { ["\($0)（\(shape)）"] } ?? []) + words.map { "「\($0)」" }).joined(separator: " + ") }
    }

    private var labels: [String: Label] = [:]
    private var tokens: [String: String] = [:]
    private var people = 0, others = 0
    private var names: [String: Int] = [:]

    // MARK: - 文

    func label(_ text: String) -> Label {
        if let known = labels[text] { return known }
        var rest = text.precomposedStringWithCompatibilityMapping.lowercased(), words: [String] = []
        for (word, isLatin) in Self.lowercasedWords {
            // commuter の中の mute は数えない
            let pattern = NSRegularExpression.escapedPattern(for: word)
            let bounded = isLatin ? "(?<![a-z0-9])\(pattern)(?![a-z0-9])" : pattern
            guard rest.range(of: bounded, options: .regularExpression) != nil else { continue }
            words.append(word)
            // 残りの語がつながって、別の語に見えないようにする
            rest = rest.replacingOccurrences(of: bounded, with: "\u{1}", options: .regularExpression)
        }
        let edges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(CharacterSet(charactersIn: "\u{1}"))
        rest = rest.trimmingCharacters(in: edges)
        if !words.isEmpty {
            for particle in ["さんが", "さんは", "さんの", "さん", "が", "は", "の"] where rest.hasSuffix(particle) && rest.count > particle.count {
                rest.removeLast(particle.count)
                break
            }
        }
        var label = Label(words: words)
        if !rest.isEmpty {
            label.shape = Self.shape(rest)
            if let token = tokens[rest] {
                label.token = token
            } else {
                if Self.isName(rest) {
                    people += 1
                    label.token = "P\(people)"
                } else {
                    others += 1
                    label.token = "T\(others)"
                }
                tokens[rest] = label.token
            }
        }
        labels[text] = label
        return label
    }

    /// 名前かもしれない短い文か。外れても、番号しか出ない
    private static func isName(_ text: String) -> Bool {
        guard (2...40).contains(text.count), !text.contains("\u{1}"), text.contains(where: \.isLetter) else { return false }
        guard text.allSatisfy({ $0.isLetter || $0.isNumber || " ・.'’-()_".contains($0) }), text.filter(\.isNumber).count <= 2 else { return false }
        let words = text.split(separator: " ")
        return words.count <= 4 && !words.allSatisfy { common.contains($0.trimmingCharacters(in: .punctuationCharacters)) }
    }

    /// 長さと文字の種類
    static func shape(_ text: String) -> String {
        var kinds: [String] = []
        func add(_ kind: String) { if !kinds.contains(kind) { kinds.append(kind) } }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF: add("かな")
            case 0x3400...0x9FFF, 0xF900...0xFAFF: add("漢字")
            case 0x30...0x39: add("数字")
            case 0x41...0x5A, 0x61...0x7A: add("英字")
            default:
                if scalar.properties.isAlphabetic { add("ほかの文字") } else if !scalar.properties.isWhitespace { add("記号") }
            }
        }
        return (["\(text.count)字"] + kinds.sorted()).joined(separator: "・")
    }

    // MARK: - 役割・識別子・クラス名

    /// そのまま出してよい名前。画面のどの会議でも同じだと分かっているものだけを、丸ごと並べる。
    /// 部品の語や文字の並びから推し量ると、人の名前（Max Page、aMShoji など）を通してしまう
    private static let known = Set("""
    AXApplication AXBrowser AXBusyIndicator AXButton AXCell AXCheckBox AXColorWell AXColumn AXComboBox AXDateField AXDateTimeArea AXDisclosureTriangle AXDockItem AXDrawer \
    AXGrid AXGroup AXGrowArea AXHandle AXHeading AXHelpTag AXImage AXImageMap AXIncrementor AXLayoutArea AXLayoutItem AXLevelIndicator AXLink AXList AXListMarker AXMatte \
    AXMenu AXMenuBar AXMenuBarItem AXMenuButton AXMenuItem AXOutline AXPopover AXPopUpButton AXProgressIndicator AXRadioButton AXRadioGroup AXRelevanceIndicator AXRow \
    AXRuler AXRulerMarker AXScrollArea AXScrollBar AXSheet AXSlider AXSplitGroup AXSplitter AXStaticText AXSystemWide AXTabGroup AXTable AXTextArea AXTextField AXTimeField \
    AXToolbar AXUnknown AXValueIndicator AXWebArea AXWindow \
    AXApplicationAlert AXApplicationAlertDialog AXApplicationDialog AXApplicationGroup AXApplicationLog AXApplicationMarquee AXApplicationStatus AXApplicationTimer \
    AXCloseButton AXContentList AXDecrementArrow AXDecrementPage AXDefinition AXDefinitionList AXDescriptionList AXDialog AXDocument AXDocumentArticle AXDocumentMath \
    AXDocumentNote AXEmptyGroup AXFloatingWindow AXFullScreenButton AXIncrementArrow AXIncrementPage AXLandmarkBanner AXLandmarkComplementary AXLandmarkContentInfo \
    AXLandmarkMain AXLandmarkNavigation AXLandmarkRegion AXLandmarkSearch AXMinimizeButton AXOutlineRow AXRatingIndicator AXSearchField AXSectionList AXSecureTextField \
    AXSeparator AXSortButton AXStandardWindow AXSwitch AXSystemDialog AXSystemFloatingWindow AXTabButton AXTableRow AXTabPanel AXTerm AXTextAttachment AXTextLink AXTimeline \
    AXToggle AXToolbarButton AXUserInterfaceTooltip AXZoomButton \
    kssMZb oZRSLe vdi-frame-occlusion vdi-occlusion hangup-button microphone-button
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// 一覧にある名前か、番号。同じ名前には、どこに出てきても同じ番号が付く。元の名前は、Mac の中の表（table）を見れば分かる
    func name(_ name: String) -> String {
        if Self.known.contains(name) { return name }
        let number = names[name] ?? names.count + 1
        names[name] = number
        return "C\(number)"
    }

    /// 番号と元の名前の表。Mac の中のファイルに書くためのもので、報告には出さない
    var table: String { names.sorted { $0.value < $1.value }.map { "C\($0.value)\t\($0.key)\n" }.joined() }
}
