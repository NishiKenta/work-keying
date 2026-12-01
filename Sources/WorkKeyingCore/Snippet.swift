import Foundation

/// AI プロンプトなどの定型文。
public struct Snippet: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var body: String
    /// 検索用の短いキーワード（例: "yaku"）。
    public var keyword: String
    /// 検索・絞り込み用のタグ（v0.3 で追加。v0.2 の snippets.json には無く、空として読む）。
    public var tags: [String]
    /// 入っているスニペットフォルダ（v0.5 で追加。nil・削除済みのフォルダは「未分類」。v0.4 までの snippets.json には無い）。
    public var folderID: UUID?

    public init(id: UUID = UUID(), title: String, body: String, keyword: String = "", tags: [String] = [], folderID: UUID? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.keyword = keyword
        self.tags = Snippet.normalizedTags(tags)
        self.folderID = folderID
    }

    private enum CodingKeys: String, CodingKey { case id, title, body, keyword, tags, folderID }

    /// v0.2 以前の snippets.json（tags が無い・keyword が無い）もそのまま読む。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        keyword = try c.decodeIfPresent(String.self, forKey: .keyword) ?? ""
        tags = Snippet.normalizedTags(try c.decodeIfPresent([String].self, forKey: .tags) ?? [])
        folderID = try c.decodeIfPresent(UUID.self, forKey: .folderID)
    }

    /// タグを整える: 前後の空白と先頭の `#` を除き、空・重複（大文字小文字を区別しない）を捨てる。並びは保つ。
    public static func normalizedTags(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for t in raw {
            var v = t.trimmingCharacters(in: .whitespacesAndNewlines)
            while v.hasPrefix("#") || v.hasPrefix("＃") { v.removeFirst() }
            v = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty, seen.insert(v.lowercased()).inserted else { continue }
            out.append(v)
        }
        return out
    }

    /// カンマ・読点・空白区切りの入力をタグにする（設定画面の入力欄用）。
    public static func parseTags(_ text: String) -> [String] {
        normalizedTags(text.components(separatedBy: CharacterSet(charactersIn: ",、，").union(.whitespacesAndNewlines)))
    }

    /// `{{clipboard}}` を含むか。
    public var usesClipboard: Bool {
        let ns = body as NSString
        return SnippetExpander.placeholderRegex
            .matches(in: body, range: NSRange(location: 0, length: ns.length))
            .contains { ns.substring(with: $0.range(at: 1)).lowercased() == "clipboard" }
    }

    /// 新規インストールの見本（v0.5 から「プロンプト」フォルダに入れる）
    public static let defaults: [Snippet] = [
        Snippet(
            title: "日本語に翻訳",
            body: "次の文章を自然な日本語に翻訳してください。\n\n---\n{{clipboard}}\n---",
            keyword: "yaku", folderID: SnippetFolder.promptsID
        ),
        Snippet(
            title: "要約（3行）",
            body: "次の内容を3行で要約してください。結論を先に書いてください。\n\n{{clipboard}}",
            keyword: "yoyaku", folderID: SnippetFolder.promptsID
        ),
        Snippet(
            title: "コードレビュー依頼",
            body: "次のコードをレビューしてください。バグ・境界条件・読みやすさの順で指摘してください。\n\n```\n{{clipboard}}\n```",
            keyword: "review", folderID: SnippetFolder.promptsID
        ),
        Snippet(
            title: "丁寧な返信に整える",
            body: "次の下書きを、社外向けの丁寧で簡潔な日本語に整えてください。\n\n{{clipboard}}",
            keyword: "teinei", folderID: SnippetFolder.promptsID
        ),
        Snippet(
            title: "お礼",
            body: "ご連絡ありがとうございます。内容を確認のうえ、改めてご返信いたします。",
            keyword: "orei", folderID: SnippetFolder.phrasesID
        ),
    ]
}

/// スニペット本文のプレースホルダを展開する。
///
/// 対応: `{{clipboard}}`（現在のクリップボードのテキスト）、`{{date}}`（yyyy-MM-dd）、`{{time}}`（HH:mm）、
/// `{{datetime}}`（yyyy-MM-dd HH:mm）。
/// 大文字小文字・前後の空白は無視（`{{ Clipboard }}` も可）。未知のプレースホルダはそのまま残す。
/// `{{clipboard}}` は、クリップボードがテキストでない（画像・空）・機密扱いで本文を読んでいないときは
/// 呼び出し側が nil を渡し、空文字として展開する（機密の本文をここに渡すことはない）。
public enum SnippetExpander {
    static let placeholderRegex = try! NSRegularExpression(pattern: "\\{\\{\\s*([A-Za-z_]+)\\s*\\}\\}")

    /// 展開できる変数（設定画面の案内用）。
    public static let variables: [(name: String, detail: String)] = [
        ("{{date}}", "今日の日付（YYYY-MM-DD）"),
        ("{{time}}", "現在時刻（HH:mm）"),
        ("{{datetime}}", "日付と時刻（YYYY-MM-DD HH:mm）"),
        ("{{clipboard}}", "今のクリップボードのテキスト（テキスト以外は空）"),
    ]

    /// コピーするときの展開後の上限（UTF-8 のバイト数）。超えるならコピーしない（v0.3 レビュー 中5）
    public static let maxOutputBytes = 1024 * 1024
    /// プレビューに使うクリップボードの文字数と、プレビューの展開後の上限
    public static let previewClipboardCharacters = 2000
    public static let previewMaxBytes = 64 * 1024

    public static func expand(
        _ body: String,
        clipboard: String?,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        expand(body, clipboard: clipboard, now: now, timeZone: timeZone, limit: nil).text
    }

    /// 上限つきの展開。展開後が limit バイトを超えるときは nil（超えた時点で組み立てをやめる）。
    public static func expand(_ body: String, clipboard: String?, now: Date = Date(), timeZone: TimeZone = .current,
                              maxBytes: Int) -> String? {
        let r = expand(body, clipboard: clipboard, now: now, timeZone: timeZone, limit: maxBytes)
        return r.exceeded ? nil : r.text
    }

    /// プレビュー用: クリップボードは先頭だけを使い、展開後も上限で切る（切ったときは末尾に「…」）。
    public static func preview(_ body: String, clipboard: String?, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let clip = clipboard.map { $0.count > previewClipboardCharacters ? String($0.prefix(previewClipboardCharacters)) + "…" : $0 }
        let r = expand(body, clipboard: clip, now: now, timeZone: timeZone, limit: previewMaxBytes)
        return r.exceeded ? r.text + "…" : r.text
    }

    /// limit を超えたら、そこまでの結果（limit 以内に収まる分）と exceeded を返す。
    private static func expand(_ body: String, clipboard: String?, now: Date, timeZone: TimeZone, limit: Int?) -> (text: String, exceeded: Bool) {
        let ns = body as NSString
        let matches = placeholderRegex.matches(in: body, range: NSRange(location: 0, length: ns.length))
        let dateFmt = DateFormatter()
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.timeZone = timeZone
        var result = ""
        var bytes = 0
        /// 足せたら true。上限を超えるなら、収まる分だけ足して false
        func append(_ piece: String) -> Bool {
            let n = piece.utf8.count
            guard let limit, bytes + n > limit else {
                result += piece
                bytes += n
                return true
            }
            var room = limit - bytes
            for ch in piece {
                let c = String(ch).utf8.count
                guard c <= room else { break }
                result.append(ch)
                room -= c
            }
            return false
        }
        var cursor = 0
        for m in matches {
            guard append(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))) else { return (result, true) }
            let name = ns.substring(with: m.range(at: 1)).lowercased()
            let value: String
            switch name {
            case "clipboard":
                value = clipboard ?? ""
            case "date":
                dateFmt.dateFormat = "yyyy-MM-dd"
                value = dateFmt.string(from: now)
            case "time":
                dateFmt.dateFormat = "HH:mm"
                value = dateFmt.string(from: now)
            case "datetime":
                dateFmt.dateFormat = "yyyy-MM-dd HH:mm"
                value = dateFmt.string(from: now)
            default:
                value = ns.substring(with: m.range)
            }
            guard append(value) else { return (result, true) }
            cursor = m.range.location + m.range.length
        }
        guard append(ns.substring(from: cursor)) else { return (result, true) }
        return (result, false)
    }
}
