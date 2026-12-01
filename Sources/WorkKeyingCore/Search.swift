import Foundation

/// パネルに並ぶ1行。スニペットかクリップボード履歴。
public enum PanelEntry: Identifiable, Equatable, Sendable {
    case snippet(Snippet)
    case clip(ClipboardItem)

    public var id: String {
        switch self {
        case .snippet(let s): return "s:" + s.id.uuidString
        case .clip(let c): return "c:" + c.id.uuidString
        }
    }

    /// 検索対象の文字列。
    var haystacks: [(text: String, weight: Int)] {
        switch self {
        case .snippet(let s):
            return [(s.keyword, 40), (s.title, 30)] + s.tags.map { ($0, 35) } + [(s.body, 5)]
        case .clip(let c):
            switch c.kind {
            case .image: return [("画像 image screenshot スクショ", 1)]
            case .text, .url: return [(c.text ?? "", 10)]
            }
        }
    }
}

/// パネルのピル型の種別切り替え（v0.3: すべて / テキスト / 画像 / ピン / スニペット）。
public enum PanelScope: String, CaseIterable, Codable, Sendable {
    case all
    /// テキストと URL
    case text
    case image
    /// ピン留めした履歴
    case pinned
    case snippets

    public var label: String {
        switch self {
        case .all: return "すべて"
        case .text: return "テキスト"
        case .image: return "画像"
        case .pinned: return "ピン"
        case .snippets: return "スニペット"
        }
    }

    public var symbol: String {
        switch self {
        case .all: return "square.stack"
        case .text: return "text.alignleft"
        case .image: return "photo"
        case .pinned: return "pin"
        case .snippets: return "text.bubble"
        }
    }

    /// ⇥ で次へ（最後の次は最初）。
    public var next: PanelScope { shifted(by: 1) }
    /// ⇧⇥ で前へ。
    public var previous: PanelScope { shifted(by: -1) }

    private func shifted(by d: Int) -> PanelScope {
        let all = Self.allCases
        let n = all.count
        return all[((all.firstIndex(of: self)! + d) % n + n) % n]
    }

    /// 履歴の項目がこのスコープに入るか（スニペットのスコープには履歴は入らない）。
    public func includes(_ item: ClipboardItem) -> Bool {
        switch self {
        case .all: return true
        case .text: return item.kind == .text || item.kind == .url
        case .image: return item.kind == .image
        case .pinned: return item.pinned
        case .snippets: return false
        }
    }
}

/// インクリメンタル検索。
///
/// - クエリを空白で区切った全トークンを含む項目だけ残す（AND 検索）。
/// - 大文字小文字・全角半角・ひらがなカタカナの違いは無視。
/// - スコア: キーワード完全一致 > 前方一致 > 部分一致。同点なら元の並び（ピン→新しい順）。
public enum PanelSearch {
    public static func entries(
        query: String,
        scope: PanelScope,
        snippets: [Snippet],
        history: [ClipboardItem],
        limit: Int = 200
    ) -> [PanelEntry] {
        var base: [PanelEntry] = []
        let inScope = history.filter(scope.includes)
        let pinned = inScope.filter(\.pinned).map(PanelEntry.clip)
        let recent = inScope.filter { !$0.pinned }.map(PanelEntry.clip)
        switch scope {
        case .all:
            // 空クエリ時: ピン → スニペット → 最近の履歴
            base = pinned + snippets.map(PanelEntry.snippet) + recent
        case .text, .image, .pinned:
            base = pinned + recent
        case .snippets:
            base = snippets.map(PanelEntry.snippet)
        }

        return ranked(base, query: query, limit: limit)
    }

    /// 並び（base）を検索語で絞り、点数順に並べる。検索語が空なら base の先頭から limit 件。
    static func ranked(_ base: [PanelEntry], query: String, limit: Int) -> [PanelEntry] {
        let tokens = normalize(query).split(whereSeparator: { $0 == " " }).map(String.init)
        guard !tokens.isEmpty else { return Array(base.prefix(limit)) }

        var scored: [(entry: PanelEntry, score: Int, order: Int)] = []
        for (order, entry) in base.enumerated() {
            if let s = score(entry, tokens: tokens) {
                scored.append((entry, s, order))
            }
        }
        scored.sort { a, b in a.score != b.score ? a.score > b.score : a.order < b.order }
        return scored.prefix(limit).map(\.entry)
    }

    /// 一覧の位置（0 始まり）に付ける ⌘ 番号。上位9件だけ 1〜9、それ以外は nil。
    public static func quickNumber(at index: Int) -> Int? {
        (0..<9).contains(index) ? index + 1 : nil
    }

    /// ⌘ 番号（1〜9）が指す一覧の位置。範囲外・一覧に無い番号は nil。
    public static func index(forQuickNumber n: Int, count: Int) -> Int? {
        guard (1...9).contains(n), n - 1 < count else { return nil }
        return n - 1
    }

    static func score(_ entry: PanelEntry, tokens: [String]) -> Int? {
        let hays = entry.haystacks.map { (normalize($0.text), $0.weight) }
        var total = 0
        for token in tokens {
            var best = 0
            for (hay, weight) in hays where !hay.isEmpty {
                if hay == token {
                    best = max(best, weight * 10)
                } else if hay.hasPrefix(token) {
                    best = max(best, weight * 5)
                } else if hay.contains(token) {
                    best = max(best, weight)
                }
            }
            if best == 0 { return nil }
            total += best
        }
        return total
    }

    /// 比較用に正規化: 小文字化・全角英数→半角・カタカナ→ひらがな・連続空白（全角含む）を1つに。
    public static func normalize(_ s: String) -> String {
        var t = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        t = t.applyingTransform(.hiraganaToKatakana, reverse: true) ?? t
        t = t.lowercased()
        t = t.replacingOccurrences(of: "\u{3000}", with: " ")
        return t.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }
}
