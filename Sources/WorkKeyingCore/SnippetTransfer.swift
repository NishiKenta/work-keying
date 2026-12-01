import Foundation

// MARK: - スニペットの書き出し・取り込み（v0.5: フォルダ＋スニペットの JSON・Clipy の snippets.xml）

/// フォルダとスニペットのまとまり（書き出すファイル・取り込むファイルの中身）。
public struct SnippetBundle: Codable, Equatable, Sendable {
    public static let formatID = "work-keying.snippets"
    public static let currentFormatVersion = 1

    public var format: String
    public var formatVersion: Int
    public var appVersion: String
    public var exportedAt: Date
    public var folders: [SnippetFolder]
    public var snippets: [Snippet]

    public init(appVersion: String, exportedAt: Date, folders: [SnippetFolder], snippets: [Snippet]) {
        format = Self.formatID
        formatVersion = Self.currentFormatVersion
        self.appVersion = appVersion
        self.exportedAt = exportedAt
        self.folders = folders
        self.snippets = snippets
    }
}

public enum SnippetTransfer {
    /// 取り込んだファイルの種類（確認画面の表示用）
    public enum Source: Equatable, Sendable {
        case workKeying
        case workKeyingSettings
        case clipy

        public var label: String {
            switch self {
            case .workKeying: return "Work Keying のスニペット（JSON）"
            case .workKeyingSettings: return "Work Keying の設定ファイル（スニペットだけを取り込みます）"
            case .clipy: return "Clipy のスニペット（snippets.xml）"
            }
        }
    }

    public struct Parsed: Equatable, Sendable {
        public var source: Source
        public var folders: [SnippetFolder]
        public var snippets: [Snippet]
        /// 読み取りの段階で外したスニペット（本文が大きすぎる・タイトルが長すぎるものは切る）
        public var skippedTooLarge: Int
    }

    public enum ParseError: Error, Equatable, Sendable {
        case tooLarge
        case unknownFormat
        case unsupportedVersion(Int)
        case invalidContent
        case unsafeXML
        case tooMany
        /// UTF-8 以外の文字コードを宣言した XML（v0.5 第1回レビュー 中6）
        case unsupportedEncoding(String)
        /// 書き出したファイルを読み戻すと内容が変わる（長すぎる・大きすぎる項目がある）。項目の説明の一覧（v0.5 第1回レビュー 中7）
        case notRestorable([String])

        public var message: String {
            switch self {
            case .tooLarge: return "ファイルが大きすぎます（\(SettingsTransfer.maxFileBytes / 1024 / 1024) MB まで）"
            case .unknownFormat: return "Work Keying のスニペット（JSON）・Clipy の snippets.xml のどちらでもありません"
            case .unsupportedVersion(let v): return "新しい版の Work Keying で書き出したスニペットです（形式 \(v)）。この版では読み込めません"
            case .invalidContent: return "ファイルの内容が壊れています"
            case .unsafeXML: return "安全のため、DOCTYPE・エンティティの宣言を含む XML は読み込みません"
            case .tooMany: return "スニペット（\(SettingsTransfer.maxSnippets) 件まで）かフォルダ（\(SnippetLibrary.maxFolders) 個まで）が多すぎます"
            case .unsupportedEncoding(let e): return "UTF-8 以外の文字コード（\(e)）の XML は読み込めません。UTF-8 で保存し直してください"
            case .notRestorable(let items):
                let shown = items.prefix(3).joined(separator: "、")
                return "そのまま読み戻せない項目があるため書き出しませんでした: \(shown)\(items.count > 3 ? " ほか \(items.count - 3) 件" : "")。項目を短くしてから書き出してください"
            }
        }
    }

    // MARK: 書き出し

    public static func suggestedFileName(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        return "work-keying-snippets-\(f.string(from: now)).json"
    }

    /// フォルダとスニペットを JSON にする。読み込みと同じ検証に通らないもの（長すぎる項目）は書き出さない。
    public static func export(folders: [SnippetFolder], snippets: [Snippet], appVersion: String, now: Date = Date()) throws -> Data {
        let b = SnippetBundle(appVersion: appVersion, exportedAt: now, folders: folders, snippets: snippets)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let problems = exportProblems(folders: folders, snippets: snippets)
        guard problems.isEmpty else { throw ParseError.notRestorable(problems) }
        let data = try enc.encode(b)
        // 読み戻して同じ内容になるときだけ書き出す（除外・短縮があれば失敗。v0.5 第1回レビュー 中7）。
        // 解析だけでなく、空のライブラリへ取り込む計画まで通し、復元で落ちる項目が無いことも確かめる（第2回レビュー 中6）
        switch parse(data) {
        case .failure(let e): throw e
        case .success(let p):
            guard p.skippedTooLarge == 0, p.folders == folders, p.snippets == snippets else {
                throw ParseError.notRestorable(["読み戻した内容が一致しません"])
            }
            let restored = plan(p, currentFolders: [], currentSnippets: [])
            guard restored.report.addedSnippets == snippets.count, restored.report.skippedDuplicates == 0,
                  restored.report.skippedOverLimit == 0, restored.folders == SnippetLibrary.sanitized(folders),
                  restored.snippets.map({ restorable($0, folders: restored.folders) }) == snippets.map({ restorable($0, folders: folders) })
            else {
                throw ParseError.notRestorable(["取り込み直すと一致しない項目があります"])
            }
        }
        return data
    }

    /// 復元の比較に使う形（削除済みのフォルダを指す項目は未分類、タグは取り込みと同じ正規化）。
    private static func restorable(_ s: Snippet, folders: [SnippetFolder]) -> Snippet {
        var r = s
        r.folderID = SnippetLibrary.effectiveFolderID(s.folderID, folders: folders)
        r.tags = Snippet.normalizedTags(s.tags)
        return r
    }

    /// 同じスニペットか（取り込みの重複判定）。フォルダ・タイトル・本文に加えて、キーワードとタグも比べる
    /// （同じタイトル・本文でキーワードやタグが違う項目は別のもの。v0.5 第2回レビュー 中6）。
    static func sameContent(_ a: Snippet, folder fa: UUID?, _ b: Snippet, folder fb: UUID?) -> Bool {
        fa == fb && a.title == b.title && a.body == b.body && a.keyword == b.keyword
            && Snippet.normalizedTags(a.tags) == Snippet.normalizedTags(b.tags)
    }

    /// そのまま読み戻せない項目（読み込みの上限を超える数・長さ・大きさ）。書き出し・編集画面の注意に使う。
    public static func exportProblems(folders: [SnippetFolder], snippets: [Snippet]) -> [String] {
        var out: [String] = []
        if snippets.count > SettingsTransfer.maxSnippets { out.append("スニペットが \(SettingsTransfer.maxSnippets) 件を超えています（\(snippets.count) 件）") }
        if folders.count > SnippetLibrary.maxFolders { out.append("フォルダが \(SnippetLibrary.maxFolders) 個を超えています") }
        for f in folders where f.title.isEmpty || f.title != SnippetLibrary.normalizedTitle(f.title) {
            out.append("フォルダ「\(f.title)」の名前")
        }
        if Set(folders.map(\.id)).count != folders.count { out.append("同じ ID のフォルダ") }
        for s in snippets {
            out += problems(of: s).map { "スニペット「\(display(s.title))」の\($0)" }
        }
        return out
    }

    /// 1 件のスニペットが読み込みの上限を超えている項目（編集画面の注意にも使う）。
    public static func problems(of s: Snippet) -> [String] {
        var out: [String] = []
        if s.title.count > SettingsTransfer.maxTitleLength { out.append("タイトル（\(SettingsTransfer.maxTitleLength) 文字まで。今は \(s.title.count) 文字）") }
        if s.keyword.count > SettingsTransfer.maxKeywordLength { out.append("キーワード（\(SettingsTransfer.maxKeywordLength) 文字まで）") }
        if s.tags.count > SettingsTransfer.maxTags || s.tags.contains(where: { $0.count > SettingsTransfer.maxTagLength }) {
            out.append("タグ（\(SettingsTransfer.maxTags) 個・各 \(SettingsTransfer.maxTagLength) 文字まで）")
        }
        let bytes = ClipboardItem.jsonEscapedLength(s.body)
        if bytes > SettingsTransfer.maxSnippetBodyBytes {
            out.append("本文（\(SettingsTransfer.maxSnippetBodyBytes / 1024) KB まで。今は \(bytes / 1024) KB）")
        }
        return out
    }

    private static func display(_ t: String) -> String { t.isEmpty ? "無題" : (t.count > 20 ? String(t.prefix(20)) + "…" : t) }

    // MARK: 読み込み

    /// ファイルの中身から種類を見分けて読む（Work Keying のスニペット JSON・設定ファイル・Clipy の XML）。
    public static func parse(_ data: Data) -> Result<Parsed, ParseError> {
        guard data.count <= SettingsTransfer.maxFileBytes else { return .failure(.tooLarge) }
        let head = data.prefix(64).drop { [0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF].contains($0) }
        if head.first == UInt8(ascii: "<") { return ClipyXML.parse(data) }
        guard let obj = try? JSONSerialization.jsonObject(with: data), let dict = obj as? [String: Any] else { return .failure(.unknownFormat) }
        switch dict["format"] as? String {
        case SnippetBundle.formatID:
            guard let v = dict["formatVersion"] as? Int else { return .failure(.invalidContent) }
            guard v >= 1, v <= SnippetBundle.currentFormatVersion else { return .failure(.unsupportedVersion(v)) }
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            guard let b = try? dec.decode(SnippetBundle.self, from: data) else { return .failure(.invalidContent) }
            return checked(Parsed(source: .workKeying, folders: b.folders, snippets: b.snippets, skippedTooLarge: 0))
        case SettingsExport.formatID:
            switch SettingsTransfer.parse(data) {
            case .success(let e):
                return checked(Parsed(source: .workKeyingSettings, folders: e.snippetFolders ?? [], snippets: e.snippets, skippedTooLarge: 0))
            case .failure(.unsupportedVersion(let v)): return .failure(.unsupportedVersion(v))
            case .failure: return .failure(.invalidContent)
            }
        default:
            return .failure(.unknownFormat)
        }
    }

    /// 件数・長さの上限を確かめ、長すぎるタイトル・タグは切り、大きすぎる本文のスニペットは外す。
    static func checked(_ p: Parsed) -> Result<Parsed, ParseError> {
        guard p.snippets.count <= SettingsTransfer.maxSnippets, p.folders.count <= SnippetLibrary.maxFolders else { return .failure(.tooMany) }
        var out = p
        out.folders = SnippetLibrary.sanitized(p.folders)
        out.snippets = []
        for var s in p.snippets {
            guard ClipboardItem.jsonEscapedLength(s.body) <= SettingsTransfer.maxSnippetBodyBytes else {
                out.skippedTooLarge += 1
                continue
            }
            if s.title.count > SettingsTransfer.maxTitleLength { s.title = String(s.title.prefix(SettingsTransfer.maxTitleLength)) }
            if s.keyword.count > SettingsTransfer.maxKeywordLength { s.keyword = String(s.keyword.prefix(SettingsTransfer.maxKeywordLength)) }
            s.tags = Array(s.tags.filter { $0.count <= SettingsTransfer.maxTagLength }.prefix(SettingsTransfer.maxTags))
            out.snippets.append(s)
        }
        return .success(out)
    }

    // MARK: 取り込み方（今のスニペットに追加する）

    public struct Report: Equatable, Sendable {
        public var addedFolders = 0
        public var addedSnippets = 0
        /// 同じフォルダに同じタイトル・本文のスニペットが既にあるので足さなかった
        public var skippedDuplicates = 0
        public var skippedTooLarge = 0
        /// 上限（スニペット・フォルダの数）を超えるので足さなかった
        public var skippedOverLimit = 0
        public init() {}

        public var notes: [String] {
            var n: [String] = []
            if skippedDuplicates > 0 { n.append("同じ内容のスニペット \(skippedDuplicates) 件は既にあるため足しません") }
            if skippedTooLarge > 0 { n.append("本文が大きすぎるスニペット \(skippedTooLarge) 件は取り込みません（\(SettingsTransfer.maxSnippetBodyBytes / 1024) KB まで）") }
            if skippedOverLimit > 0 { n.append("上限（スニペット \(SettingsTransfer.maxSnippets) 件・フォルダ \(SnippetLibrary.maxFolders) 個）を超える \(skippedOverLimit) 件は取り込みません") }
            return n
        }
    }

    public struct Plan: Equatable, Sendable {
        public var folders: [SnippetFolder]
        public var snippets: [Snippet]
        public var report: Report
    }

    /// 取り込んだフォルダを今のフォルダに合わせる。同じ名前（大文字・小文字・全角半角を区別しない）があればそこへ、
    /// 無ければ新しく作る（ID が重なれば振り直す）。取り込んだフォルダの ID → 今のフォルダの ID を返す。上限を超える分は対応なし。
    /// reserved は、今のフォルダには無いが既存のスニペットが参照している ID（削除済みのフォルダの残り）。新しいフォルダに
    /// その ID を使うと、未分類だった既存のスニペットがそのフォルダへ移ってしまうので、振り直す（v0.5 第2回レビュー 軽微1）。
    public static func mergeFolders(_ incoming: [SnippetFolder], into folders: inout [SnippetFolder],
                                    reserved: Set<UUID> = []) -> [UUID: UUID] {
        var map: [UUID: UUID] = [:]
        for f in SnippetLibrary.sanitized(incoming) {
            if let same = folders.first(where: { PanelSearch.normalize($0.title) == PanelSearch.normalize(f.title) }) {
                map[f.id] = same.id
                continue
            }
            guard folders.count < SnippetLibrary.maxFolders else { continue }
            let id = folders.contains(where: { $0.id == f.id }) || reserved.contains(f.id) ? UUID() : f.id
            folders.append(SnippetFolder(id: id, title: f.title))
            map[f.id] = id
        }
        return map
    }

    /// 今のフォルダ・スニペットに追加する計画（今のものは変えない・消さない）。
    public static func plan(_ p: Parsed, currentFolders: [SnippetFolder], currentSnippets: [Snippet]) -> Plan {
        var report = Report()
        report.skippedTooLarge = p.skippedTooLarge
        var folders = currentFolders
        let before = folders.count
        // 既存のスニペットが参照している、今は無いフォルダの ID（削除済みの残り）は、新しいフォルダに使わない（軽微1）
        let orphanIDs = Set(currentSnippets.compactMap(\.folderID)).subtracting(currentFolders.map(\.id))
        let remap = mergeFolders(p.folders, into: &folders, reserved: orphanIDs)
        report.addedFolders = folders.count - before
        var snippets = currentSnippets
        var used = Set(snippets.map(\.id))
        // 既存の項目の所属は、取り込む前のフォルダで決める（削除済みのフォルダを指す項目は未分類。第1回レビュー 軽微2）
        let existing = currentSnippets.map { ($0, SnippetLibrary.effectiveFolderID($0.folderID, folders: currentFolders)) }
        for var s in p.snippets {
            s.folderID = s.folderID.flatMap { remap[$0] }
            let target = SnippetLibrary.effectiveFolderID(s.folderID, folders: folders)
            // 重複は、取り込む前からある項目とだけ比べる（同じファイルの中の別々の項目は、同じ内容でも両方残す。中6）
            if existing.contains(where: { sameContent($0.0, folder: $0.1, s, folder: target) }) {
                report.skippedDuplicates += 1
                continue
            }
            guard snippets.count < SettingsTransfer.maxSnippets else {
                report.skippedOverLimit += 1
                continue
            }
            if used.contains(s.id) { s.id = UUID() }
            used.insert(s.id)
            s.tags = Snippet.normalizedTags(s.tags)
            snippets.append(s)
            report.addedSnippets += 1
        }
        return Plan(folders: folders, snippets: snippets, report: report)
    }

    /// 設定の取り込みと同じ確定の仕組み（取り込み前の複製・取り込み中の記録）で反映するための計画。ルールは変えない。
    public static func importPlan(_ plan: Plan, currentBindings: [ShortcutBinding]) -> SettingsTransfer.ImportPlan {
        var r = SettingsTransfer.ImportReport()
        r.importedSnippets = plan.report.addedSnippets
        return SettingsTransfer.ImportPlan(bindings: currentBindings, snippets: plan.snippets, report: r, snippetFolders: plan.folders)
    }
}

// MARK: - Clipy の snippets.xml

/// Clipy が書き出す snippets.xml を読む。
///
/// 形式: `<folders><folder><title>…</title><snippets><snippet><title>…</title><content>…</content></snippet>…</snippets></folder>…</folders>`
///
/// 安全のため:
/// - DOCTYPE・ENTITY の宣言を含む XML は読まない（外部エンティティ（XXE）・エンティティの展開による膨張を防ぐ）。
///   解析の前にバイト列を調べ、解析中に宣言を見つけても止める。外部エンティティの解決も無効にする
/// - UTF-8 以外（NUL を含む UTF-16 など）は読まない（宣言の検査をすり抜けないように）
/// - 入れ子の深さ・要素の数・文字数に上限を設ける
public enum ClipyXML {
    static let maxDepth = 8
    static let maxElements = 50_000

    public static func parse(_ data: Data) -> Result<SnippetTransfer.Parsed, SnippetTransfer.ParseError> {
        guard data.count <= SettingsTransfer.maxFileBytes else { return .failure(.tooLarge) }
        guard isSafe(data) else { return .failure(.unsafeXML) }
        switch declaration(data) {
        case .malformed: return .failure(.invalidContent)
        case .declared(let enc?) where !["utf-8", "utf8"].contains(enc.lowercased()): return .failure(.unsupportedEncoding(enc))
        case .none, .declared: break
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.delegate = delegate
        let ok = parser.parse()
        if delegate.unsafe { return .failure(.unsafeXML) }
        if delegate.tooMany { return .failure(.tooMany) }
        if delegate.malformed { return .failure(.invalidContent) }
        guard ok, delegate.sawRoot else { return .failure(.invalidContent) }
        return SnippetTransfer.checked(SnippetTransfer.Parsed(source: .clipy, folders: delegate.folders, snippets: delegate.snippets,
                                                              skippedTooLarge: 0))
    }

    /// 先頭の XML 宣言の読み取り結果（v0.5 第2回レビュー 中5）。
    enum Declaration: Equatable {
        /// XML 宣言が無い（UTF-8 として読む）
        case none
        /// XML 宣言がある。encoding は宣言された文字コード（無ければ nil = UTF-8）
        case declared(encoding: String?)
        /// 宣言の終端（?>）が無い・encoding の書き方が壊れている
        case malformed
    }

    /// 先頭の XML 宣言を、入力の上限（呼び出し前に確かめた大きさ）の中で終端まで調べる（固定長の先頭だけを見て、
    /// 長い宣言を「宣言なし」と取り違えない）。`<?xml-stylesheet …?>` のような処理命令は宣言として扱わない。
    static func declaration(_ data: Data) -> Declaration {
        guard let text = String(data: data, encoding: .utf8) else { return .malformed }
        let trimmed = text.drop { $0 == "\u{FEFF}" || $0.isWhitespace }
        guard trimmed.hasPrefix("<?xml") else { return .none }
        let afterName = trimmed.dropFirst(5)
        // 宣言は「<?xml」の直後が空白か「?>」。それ以外（<?xml-stylesheet など）は処理命令
        guard let next = afterName.first, next.isWhitespace || afterName.hasPrefix("?>") else { return .none }
        guard let end = afterName.range(of: "?>") else { return .malformed }
        let decl = String(afterName[..<end.lowerBound])
        guard decl.contains("encoding") else { return .declared(encoding: nil) }
        guard let r = decl.range(of: #"encoding\s*=\s*("[^"]*"|'[^']*')"#, options: .regularExpression) else { return .malformed }
        let m = String(decl[r])
        guard let q = m.firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return .malformed }
        let value = String(m[m.index(after: q)...].dropLast()).trimmingCharacters(in: .whitespaces)
        return .declared(encoding: value)
    }

    /// XML 宣言の encoding（無ければ nil）。
    static func declaredEncoding(_ data: Data) -> String? {
        if case .declared(let e) = declaration(data) { return e }
        return nil
    }

    /// DOCTYPE・ENTITY の宣言を含まない UTF-8 のデータか（大文字・小文字を区別しない）。
    static func isSafe(_ data: Data) -> Bool {
        let hasNUL = data.contains(0)
        guard !hasNUL, let text = String(data: data, encoding: .utf8) else { return false }
        let upper = text.uppercased()
        return !upper.contains("<!DOCTYPE") && !upper.contains("<!ENTITY")
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var folders: [SnippetFolder] = []
        var snippets: [Snippet] = []
        var sawRoot = false
        var unsafe = false
        var tooMany = false
        /// 規格外の入れ子（タイトル・本文の中の要素）・同じ項目の繰り返し（v0.5 第1回レビュー 中6）
        var malformed = false
        private var path: [String] = []
        private var text = ""
        private var folderTitle: String?
        private var folderID: UUID?
        private var snippetTitle: String?
        private var snippetContent: String?
        private var elements = 0
        static let textFields: Set<[String]> = [["folders", "folder", "title"], ["folders", "folder", "snippets", "snippet", "title"],
                                                ["folders", "folder", "snippets", "snippet", "content"]]

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            elements += 1
            path.append(name)
            if path.count > ClipyXML.maxDepth || elements > ClipyXML.maxElements {
                tooMany = true
                parser.abortParsing()
                return
            }
            // タイトル・本文（テキストだけの要素）の中に要素がある（例: <content>Alpha <b>Beta</b></content>）
            let parent = Array(path.dropLast())
            if Self.textFields.contains(parent) {
                malformed = true
                parser.abortParsing()
                return
            }
            // 同じ項目の繰り返し（<title> が 2 つなど）
            if path == ["folders", "folder", "title"], folderTitle != nil { malformed = true; parser.abortParsing(); return }
            if path == ["folders", "folder", "snippets", "snippet", "title"], snippetTitle != nil { malformed = true; parser.abortParsing(); return }
            if path == ["folders", "folder", "snippets", "snippet", "content"], snippetContent != nil { malformed = true; parser.abortParsing(); return }
            text = ""
            switch path {
            case ["folders"]: sawRoot = true
            case ["folders", "folder"]:
                folderTitle = nil
                folderID = UUID()
            case ["folders", "folder", "snippets", "snippet"]:
                snippetTitle = nil
                snippetContent = nil
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard text.utf8.count <= SettingsTransfer.maxFileBytes else { return }
            text += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if let s = String(data: CDATABlock, encoding: .utf8) { text += s }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch path {
            case ["folders", "folder", "title"]:
                folderTitle = text
            case ["folders", "folder", "snippets", "snippet", "title"]:
                snippetTitle = text
            case ["folders", "folder", "snippets", "snippet", "content"]:
                snippetContent = text
            case ["folders", "folder", "snippets", "snippet"]:
                if let body = snippetContent {
                    let title = (snippetTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    snippets.append(Snippet(title: title.isEmpty ? SnippetLibrary.promotedTitle(for: body) : title, body: body, folderID: folderID))
                    if snippets.count > SettingsTransfer.maxSnippets { tooMany = true; parser.abortParsing() }
                }
            case ["folders", "folder"]:
                if let folderID {
                    let t = SnippetLibrary.normalizedTitle(folderTitle ?? "")
                    folders.append(SnippetFolder(id: folderID, title: t.isEmpty ? "Clipy" : t))
                    if folders.count > SnippetLibrary.maxFolders { tooMany = true; parser.abortParsing() }
                }
                folderID = nil
            default: break
            }
            if !path.isEmpty { path.removeLast() }
            text = ""
        }

        // 宣言を見つけたら止める（解析前の検査に加えた二重の防御）
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { stop(parser) }
        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { stop(parser) }
        func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?,
                    notationName: String?) { stop(parser) }
        func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
            stop(parser)
            return nil
        }

        private func stop(_ parser: XMLParser) {
            unsafe = true
            parser.abortParsing()
        }
    }
}
