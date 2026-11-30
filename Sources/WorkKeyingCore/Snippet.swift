import Foundation

/// AI プロンプトなどの定型文。
public struct Snippet: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var body: String
    /// 検索用の短いキーワード（例: "yaku"）。
    public var keyword: String

    public init(id: UUID = UUID(), title: String, body: String, keyword: String = "") {
        self.id = id
        self.title = title
        self.body = body
        self.keyword = keyword
    }

    /// `{{clipboard}}` を含むか。
    public var usesClipboard: Bool {
        let ns = body as NSString
        return SnippetExpander.placeholderRegex
            .matches(in: body, range: NSRange(location: 0, length: ns.length))
            .contains { ns.substring(with: $0.range(at: 1)).lowercased() == "clipboard" }
    }

    public static let defaults: [Snippet] = [
        Snippet(
            title: "日本語に翻訳",
            body: "次の文章を自然な日本語に翻訳してください。\n\n---\n{{clipboard}}\n---",
            keyword: "yaku"
        ),
        Snippet(
            title: "要約（3行）",
            body: "次の内容を3行で要約してください。結論を先に書いてください。\n\n{{clipboard}}",
            keyword: "yoyaku"
        ),
        Snippet(
            title: "コードレビュー依頼",
            body: "次のコードをレビューしてください。バグ・境界条件・読みやすさの順で指摘してください。\n\n```\n{{clipboard}}\n```",
            keyword: "review"
        ),
        Snippet(
            title: "丁寧な返信に整える",
            body: "次の下書きを、社外向けの丁寧で簡潔な日本語に整えてください。\n\n{{clipboard}}",
            keyword: "teinei"
        ),
    ]
}

/// スニペット本文のプレースホルダを展開する。
///
/// 対応: `{{clipboard}}`（現在のクリップボード）、`{{date}}`（yyyy-MM-dd）、`{{time}}`（HH:mm）。
/// 大文字小文字・前後の空白は無視（`{{ Clipboard }}` も可）。未知のプレースホルダはそのまま残す。
public enum SnippetExpander {
    static let placeholderRegex = try! NSRegularExpression(pattern: "\\{\\{\\s*([A-Za-z_]+)\\s*\\}\\}")

    public static func expand(
        _ body: String,
        clipboard: String?,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        let ns = body as NSString
        let matches = placeholderRegex.matches(in: body, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return body }

        let dateFmt = DateFormatter()
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.timeZone = timeZone
        var result = ""
        var cursor = 0
        for m in matches {
            result += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            let name = ns.substring(with: m.range(at: 1)).lowercased()
            switch name {
            case "clipboard":
                result += clipboard ?? ""
            case "date":
                dateFmt.dateFormat = "yyyy-MM-dd"
                result += dateFmt.string(from: now)
            case "time":
                dateFmt.dateFormat = "HH:mm"
                result += dateFmt.string(from: now)
            default:
                result += ns.substring(with: m.range)
            }
            cursor = m.range.location + m.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }
}
