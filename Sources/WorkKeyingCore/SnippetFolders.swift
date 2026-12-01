import Foundation

// MARK: - スニペットフォルダ（v0.5。Clipy のフォルダ分けに近い使い方）

/// スニペットを入れるフォルダ。並び順は AppSettings.snippetFolders の順（パネルのタブの順）。
public struct SnippetFolder: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String

    public init(id: UUID = UUID(), title: String) {
        self.id = id
        self.title = SnippetLibrary.normalizedTitle(title)
    }

    private enum CodingKeys: String, CodingKey { case id, title }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), title: try c.decodeIfPresent(String.self, forKey: .title) ?? "")
    }

    /// 見本のフォルダ（新規インストールと v0.4 からの移行で作る。ID は固定）
    public static let phrasesID = UUID(uuidString: "6F1C2A40-5B0E-4E7B-9C61-0A5E57F0D001")!
    public static let promptsID = UUID(uuidString: "6F1C2A40-5B0E-4E7B-9C61-0A5E57F0D002")!
    public static let defaults: [SnippetFolder] = [
        SnippetFolder(id: phrasesID, title: "定型文"),
        SnippetFolder(id: promptsID, title: "プロンプト"),
    ]
}

/// フォルダの操作（作成・名前の変更・並び替え・削除）と、履歴からの保存。
public enum SnippetLibrary {
    public static let maxFolders = 50
    public static let maxFolderTitleLength = 60
    /// 履歴から保存したスニペットのタイトルの長さ
    public static let promotedTitleLength = 40
    /// 「未分類」の表示名
    public static let unfiledTitle = "未分類"

    /// フォルダ名を整える（前後の空白・改行を除き、改行は空白にして、長さを制限する）。
    public static func normalizedTitle(_ raw: String) -> String {
        let oneLine = raw.components(separatedBy: .newlines).joined(separator: " ")
        let t = oneLine.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > maxFolderTitleLength ? String(t.prefix(maxFolderTitleLength)) : t
    }

    /// 同じ名前（大文字・小文字・全角半角を区別しない）のフォルダがあれば「名前 2」「名前 3」… にする。空なら「新しいフォルダ」。
    /// 番号を付けても上限（60 文字）に収まるよう、番号の分だけ名前を短くしてから比べる（v0.5 第1回レビュー 軽微1:
    /// 番号を付けた後に 60 文字へ切ると、番号が消えて同じ名前になった）。
    public static func uniqueTitle(_ raw: String, existing: [SnippetFolder]) -> String {
        let base = normalizedTitle(raw).isEmpty ? "新しいフォルダ" : normalizedTitle(raw)
        let used = Set(existing.map { PanelSearch.normalize($0.title) })
        guard used.contains(PanelSearch.normalize(base)) else { return base }
        var n = 2
        while true {
            let suffix = " \(n)"
            let candidate = String(base.prefix(maxFolderTitleLength - suffix.count)) + suffix
            if !used.contains(PanelSearch.normalize(candidate)) { return candidate }
            n += 1
        }
    }

    /// 有効なフォルダの ID か nil（削除済みのフォルダを指す ID は nil = 未分類）に揃える（重複の判定・表示で同じ扱いにする）。
    public static func effectiveFolderID(_ id: UUID?, folders: [SnippetFolder]) -> UUID? {
        guard let id, folders.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// 設定ファイルから読んだフォルダを整える（上限の数まで・ID の重複を除く・空の名前は「フォルダ」）。
    public static func sanitized(_ folders: [SnippetFolder]) -> [SnippetFolder] {
        var seen = Set<UUID>()
        var out: [SnippetFolder] = []
        for var f in folders where seen.insert(f.id).inserted {
            f.title = normalizedTitle(f.title)
            if f.title.isEmpty { f.title = "フォルダ" }
            out.append(f)
            if out.count >= maxFolders { break }
        }
        return out
    }

    /// フォルダを作る（上限に達していれば nil）。名前は重ならないように付け直す。
    @discardableResult
    public static func addFolder(_ title: String, to folders: inout [SnippetFolder]) -> SnippetFolder? {
        guard folders.count < maxFolders else { return nil }
        let f = SnippetFolder(title: uniqueTitle(title, existing: folders))
        folders.append(f)
        return f
    }

    /// 名前を変える。空の名前・無いフォルダなら false。ほかのフォルダと同じ名前なら番号を付ける。
    @discardableResult
    public static func renameFolder(_ id: UUID, to title: String, in folders: inout [SnippetFolder]) -> Bool {
        guard let i = folders.firstIndex(where: { $0.id == id }), !normalizedTitle(title).isEmpty else { return false }
        if PanelSearch.normalize(folders[i].title) == PanelSearch.normalize(normalizedTitle(title)) {
            folders[i].title = normalizedTitle(title)
            return true
        }
        folders[i].title = uniqueTitle(title, existing: folders.filter { $0.id != id })
        return true
    }

    /// フォルダを d だけ動かす（範囲外なら何もしない）。
    public static func moveFolder(_ id: UUID, by d: Int, in folders: inout [SnippetFolder]) {
        guard let i = folders.firstIndex(where: { $0.id == id }), folders.indices.contains(i + d) else { return }
        folders.swapAt(i, i + d)
    }

    /// フォルダを消す。中のスニペットは deletingSnippets なら一緒に消し、そうでなければ「未分類」に移す。消したスニペットの ID を返す。
    @discardableResult
    public static func deleteFolder(_ id: UUID, folders: inout [SnippetFolder], snippets: inout [Snippet], deletingSnippets: Bool) -> [UUID] {
        guard folders.contains(where: { $0.id == id }) else { return [] }
        folders.removeAll { $0.id == id }
        if deletingSnippets {
            let removed = snippets.filter { $0.folderID == id }.map(\.id)
            snippets.removeAll { $0.folderID == id }
            return removed
        }
        for i in snippets.indices where snippets[i].folderID == id { snippets[i].folderID = nil }
        return []
    }

    /// フォルダに入っていない（フォルダの指定が無い・削除済みのフォルダを指す）スニペットか。
    public static func isUnfiled(_ s: Snippet, folders: [SnippetFolder]) -> Bool {
        guard let id = s.folderID else { return true }
        return !folders.contains { $0.id == id }
    }

    /// フォルダの中のスニペット（folder が nil なら未分類）。並びは snippets の順。
    public static func snippets(in folder: UUID?, from snippets: [Snippet], folders: [SnippetFolder]) -> [Snippet] {
        guard let folder else { return snippets.filter { isUnfiled($0, folders: folders) } }
        return snippets.filter { $0.folderID == folder }
    }

    // MARK: 履歴からスニペットへ保存（⌘S）

    public enum PromoteResult: Equatable, Sendable {
        /// 新しく保存した
        case added(Snippet)
        /// 同じフォルダに同じ本文のスニペットが既にある（保存し直さない）
        case existing(Snippet)
        /// 画像・空のテキストは保存できない
        case unsupported
        /// 本文が大きすぎる（スニペットの上限を超える）
        case tooLarge
    }

    /// 履歴のテキストから付けるタイトル（最初の空でない行。長ければ切って「…」）。
    public static func promotedTitle(for text: String) -> String {
        let line = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return line.count > promotedTitleLength ? String(line.prefix(promotedTitleLength)) + "…" : line
    }

    /// 履歴の項目を、指定したフォルダ（nil は未分類）のスニペットとして末尾に足す。
    public static func promote(_ item: ClipboardItem, to folder: UUID?, snippets: inout [Snippet]) -> PromoteResult {
        guard item.kind != .image, let text = item.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unsupported }
        guard ClipboardItem.jsonEscapedLength(text) <= ClipboardItem.maxTextJSONBytes else { return .tooLarge }
        if let same = snippets.first(where: { $0.folderID == folder && $0.body == text }) { return .existing(same) }
        let s = Snippet(title: promotedTitle(for: text), body: text, folderID: folder)
        snippets.append(s)
        return .added(s)
    }
}

// MARK: - パネルのタブ（v0.5: すべて / 履歴 / ピン留め / 各スニペットフォルダ）

public enum PanelTab: Hashable, Sendable {
    case all
    /// クリップボード履歴（テキスト・URL・画像。ピン留めを先頭に）
    case history
    /// ピン留めした履歴
    case pinned
    /// スニペットフォルダ
    case folder(UUID)
    /// どのフォルダにも入っていないスニペット（あるときだけタブを出す）
    case unfiled

    /// 今のフォルダ・スニペットで並ぶタブ。
    public static func tabs(folders: [SnippetFolder], snippets: [Snippet]) -> [PanelTab] {
        var t: [PanelTab] = [.all, .history, .pinned] + folders.map { .folder($0.id) }
        if snippets.contains(where: { SnippetLibrary.isUnfiled($0, folders: folders) }) { t.append(.unfiled) }
        return t
    }

    /// tabs の中で d だけ進めたタブ（端は反対側へ回る）。tabs に無いタブ（消えたフォルダ）からは「すべて」へ。
    public func shifted(by d: Int, in tabs: [PanelTab]) -> PanelTab {
        guard !tabs.isEmpty else { return .all }
        guard let i = tabs.firstIndex(of: self) else { return tabs[0] }
        let n = tabs.count
        return tabs[((i + d) % n + n) % n]
    }

    public func label(folders: [SnippetFolder]) -> String {
        switch self {
        case .all: return "すべて"
        case .history: return "履歴"
        case .pinned: return "ピン留め"
        case .folder(let id): return folders.first { $0.id == id }?.title ?? "フォルダ"
        case .unfiled: return SnippetLibrary.unfiledTitle
        }
    }

    public var symbol: String {
        switch self {
        case .all: return "square.stack"
        case .history: return "clock.arrow.circlepath"
        case .pinned: return "pin"
        case .folder: return "folder"
        case .unfiled: return "tray"
        }
    }

    /// スニペットのフォルダのタブか（⌘S の保存先の初期値に使う）
    public var folderID: UUID? {
        if case .folder(let id) = self { return id }
        return nil
    }

    /// 履歴の項目がこのタブに入るか。
    public func includes(_ item: ClipboardItem) -> Bool {
        switch self {
        case .all, .history: return true
        case .pinned: return item.pinned
        case .folder, .unfiled: return false
        }
    }

    /// 起動オプション（スクリーンショット用）の名前から: all / history / pinned / unfiled / folder:<番号 1〜>
    public static func parse(_ raw: String, folders: [SnippetFolder]) -> PanelTab? {
        switch raw {
        case "all": return .all
        case "history": return .history
        case "pinned": return .pinned
        case "unfiled": return .unfiled
        default:
            guard raw.hasPrefix("folder:"), let n = Int(raw.dropFirst(7)), folders.indices.contains(n - 1) else { return nil }
            return .folder(folders[n - 1].id)
        }
    }
}

public extension PanelSearch {
    /// タブで絞った一覧（v0.5）。検索の規則は PanelScope 版と同じ。
    static func entries(query: String, tab: PanelTab, snippets: [Snippet], folders: [SnippetFolder], history: [ClipboardItem],
                        limit: Int = 200) -> [PanelEntry] {
        let inTab = history.filter(tab.includes)
        let pinned = inTab.filter(\.pinned).map(PanelEntry.clip)
        let recent = inTab.filter { !$0.pinned }.map(PanelEntry.clip)
        let base: [PanelEntry]
        switch tab {
        case .all: base = pinned + snippets.map(PanelEntry.snippet) + recent
        case .history, .pinned: base = pinned + recent
        case .folder(let id): base = SnippetLibrary.snippets(in: id, from: snippets, folders: folders).map(PanelEntry.snippet)
        case .unfiled: base = SnippetLibrary.snippets(in: nil, from: snippets, folders: folders).map(PanelEntry.snippet)
        }
        return ranked(base, query: query, limit: limit)
    }

    /// タブごとの件数（ピルに出す）。
    static func count(tab: PanelTab, snippets: [Snippet], folders: [SnippetFolder], history: [ClipboardItem]) -> Int {
        switch tab {
        case .all: return history.count + snippets.count
        case .history: return history.count
        case .pinned: return history.filter(\.pinned).count
        case .folder(let id): return SnippetLibrary.snippets(in: id, from: snippets, folders: folders).count
        case .unfiled: return SnippetLibrary.snippets(in: nil, from: snippets, folders: folders).count
        }
    }
}

// MARK: - パネルの外側のクリックで閉じる（v0.5）

/// パネルを閉じるかどうかの判定（AppKit のイベントから「どこをクリックしたか」を決め、判定はここで行う）。
public enum PanelDismissPolicy {
    public enum Target: Equatable, Sendable {
        /// パネルの中
        case panel
        /// パネルから開いたもの（右クリックメニュー・プルダウン・ポップオーバー・パネルの子ウィンドウ）
        case attachment
        /// Work Keying のほかのウィンドウ（設定画面など）
        case ownWindow
        /// ほかのアプリ・デスクトップ・メニューバー
        case elsewhere
    }

    /// 表示した直後に、キーでなくなった通知（ほかのアプリへの切り替えの余韻）を見送る時間。見送った通知は、この時間が
    /// 過ぎたときに状態を確かめ直す（取りこぼさない）。
    public static let showGrace: TimeInterval = 0.12

    /// クリックで閉じるか。eventTime はクリックの発生時刻、shownAt は表示した時刻（同じ時計）。
    /// 表示より前に起きたクリック（パネルを開いた操作そのもの）だけを除き、表示した後のクリックは直後でも閉じる
    /// （v0.5 第1回レビュー 中2: 0.12 秒以内の本物の外側のクリックを捨てていた）。
    public static func shouldDismiss(click target: Target, eventTime: TimeInterval, shownAt: TimeInterval) -> Bool {
        guard eventTime >= shownAt else { return false }
        switch target {
        case .panel, .attachment: return false
        case .ownWindow, .elsewhere: return true
        }
    }

    public enum ResignDecision: Equatable, Sendable {
        case keep
        case dismiss
        /// 表示した直後なので、残りの時間が過ぎてから確かめ直す
        case recheck(after: TimeInterval)
    }

    /// パネルがキーでなくなったとき。newKey は新しくキーになったウィンドウ（ほかのアプリなら elsewhere）。
    public static func onResign(to newKey: Target, sinceShown: TimeInterval) -> ResignDecision {
        guard newKey == .ownWindow || newKey == .elsewhere else { return .keep }
        return sinceShown >= showGrace ? .dismiss : .recheck(after: showGrace - sinceShown)
    }

    /// パネルの表示の世代。表示するたびに進め、閉じる処理・遅れて届く判定は、始めたときの世代のときだけ作用させる
    /// （閉じかけの再表示・フォルダを直接開く操作を、古い完了処理が隠さない）。
    public struct Generation: Equatable, Sendable {
        public private(set) var value: UInt64 = 0
        /// 表示している（閉じる操作の前）か
        public private(set) var isShown = false
        public init() {}
        public mutating func show() -> UInt64 {
            value &+= 1
            isShown = true
            return value
        }
        /// 閉じ始める。閉じる対象の世代を返す（表示していなければ nil）
        public mutating func hide() -> UInt64? {
            guard isShown else { return nil }
            isShown = false
            return value
        }
        /// 閉じる処理の完了・遅れて届いた判定を、まだ適用してよいか
        public func isCurrent(_ g: UInt64) -> Bool { g == value }
    }
}
