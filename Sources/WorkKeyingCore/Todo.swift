import Foundation

// MARK: - ToDo（v0.6.0）
//
// メニューバー・ショートカットから開くコンパクトな ToDo リスト。保存先は 2 通り:
// - ローカル（既定）: `Application Support/WorkKeying/todos.json`（DataStore 経由・0600・原子保存）
// - Markdown 同期（任意）: 指定した `.md` の標準チェックリスト（`- [ ] …` / `- [x] …`）。ほかの行は変えない（TodoMarkdown.swift）
//
// どちらも同じ操作（TodoOperation）で更新する。Markdown の項目の ID は、本文と同じ本文の中での出現順から決める
// （TodoID.markdown）。外部のアプリがファイルを書き換えても、本文が同じ項目は同じ ID のまま追える。

/// ToDo の 1 件。
public struct TodoItem: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var done: Bool
    public var createdAt: Date
    /// 完了にした日時（未完了なら nil。Markdown の項目には無い）
    public var completedAt: Date?

    public init(id: UUID = UUID(), title: String, done: Bool = false, createdAt: Date = Date(), completedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.done = done
        self.createdAt = createdAt
        self.completedAt = completedAt
    }
}

/// 上限。ローカル・Markdown の両方に使う。
public enum TodoLimits {
    /// 1 件の本文の長さ（文字数。超えた分は切る）
    public static let maxTitleLength = 500
    /// 件数の上限（追加はここで止める。Markdown のファイルが既に超えていても読み込みは 1 MiB の上限だけで判断する）
    public static let maxItems = 1000
    /// Markdown のファイルの大きさの上限（読み込み・書き込みの両方）
    public static let maxMarkdownBytes = 1024 * 1024
    /// Markdown のファイルの場所の長さの上限（設定に保存する文字列）
    public static let maxPathLength = 4096
}

public enum TodoText {
    /// 入力・編集した本文を 1 行に整える。改行・タブは空白に、制御文字は除き、前後の空白を落として上限の長さで切る。
    /// 空になれば nil（追加・編集しない）。
    public static func normalize(_ raw: String) -> String? {
        var out = String.UnicodeScalarView()
        for s in raw.unicodeScalars {
            switch s.value {
            case 0x0A, 0x0D, 0x09, 0x0B, 0x0C, 0x85, 0x2028, 0x2029: out.append(" ")
            case 0x00...0x1F, 0x7F, 0x80...0x9F: continue
            default: out.append(s)
            }
        }
        let trimmed = String(out).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > TodoLimits.maxTitleLength ? String(trimmed.prefix(TodoLimits.maxTitleLength)) : trimmed
    }
}

/// ToDo を変える操作。ローカルと Markdown で同じものを使う。
public enum TodoOperation: Equatable, Sendable {
    /// 末尾（未完了の最後）に足す
    case add(String)
    /// 完了 / 未完了にする（反転ではなく値を指定する。外部で同時に切り替えられても、意図と逆にしない）
    case setDone(UUID, Bool)
    case rename(UUID, String)
    case remove(UUID)
    /// 未完了の項目の並び順を変える（今の未完了の ID をすべて含む並び。ほかの項目の位置は変えない）
    case reorderOpen([UUID])
    /// 完了済みをまとめて消す
    case clearCompleted
}

public enum TodoApplyResult: Equatable, Sendable {
    /// 変えた（changed が false なら、すでにその状態だった）
    case applied(changed: Bool)
    /// 対象の項目が無い（外部で消された・本文が変わった）
    case notFound
    /// 本文が空など、操作の内容が正しくない
    case invalid
    /// 件数の上限
    case full

    public var changed: Bool { if case .applied(let c) = self { return c } else { return false } }
}

/// 操作の結果（保存まで含む）。保存に失敗したときは failed（v0.6.0 第1回レビュー 中3: 失敗を成功として扱わない）。
public enum TodoOutcome: Equatable, Sendable {
    case applied(TodoApplyResult)
    /// 保存できなかった（理由の文）。手元の内容も変えていない
    case failed(String)

    /// 変えて保存できた
    public var succeeded: Bool { if case .applied(let r) = self { return r.changed } else { return false } }

    /// 変えられなかった理由（表示用。成功・すでにその状態なら nil）
    public var failureMessage: String? {
        switch self {
        case .failed(let m): return m
        case .applied(.full): return "ToDo は \(TodoLimits.maxItems) 件までです"
        case .applied(.invalid): return "本文が空か、ファイルの中で ToDo として読めない位置です"
        case .applied(.notFound): return "項目が見つかりませんでした（ファイルが外部で変更された可能性があります）"
        case .applied: return nil
        }
    }

    /// 追加の後に入力欄を空にしてよいか: 追加して保存でき、送った後に入力欄を書き換えていないときだけ
    /// （失敗したら入力を残して、そのまま送り直せるようにする）。
    public static func shouldClearInput(after outcome: TodoOutcome, submitted: String, current: String) -> Bool {
        outcome.succeeded && submitted == current
    }
}

/// 並べ替えの計算（ローカル・Markdown の共通）。
public enum TodoReorder {
    /// 未完了の並び（ids）の中で、id を delta だけ動かした並び。動かせなければ nil。
    public static func moved(_ ids: [UUID], id: UUID, by delta: Int) -> [UUID]? {
        guard let i = ids.firstIndex(of: id) else { return nil }
        let j = i + delta
        guard delta != 0, ids.indices.contains(j) else { return nil }
        var out = ids
        out.remove(at: i)
        out.insert(id, at: j)
        return out
    }

    /// SwiftUI の onMove（offsets → toOffset。toOffset は移動前の並びでの挿入位置）と同じ規則で動かした並び。
    public static func moved(_ ids: [UUID], fromOffsets offsets: IndexSet, toOffset: Int) -> [UUID] {
        let valid = offsets.filter { ids.indices.contains($0) }
        guard !valid.isEmpty else { return ids }
        let moving = valid.map { ids[$0] }
        var rest: [UUID] = []
        var insertAt = 0
        for (i, id) in ids.enumerated() where !valid.contains(i) {
            if i < toOffset { insertAt += 1 }
            rest.append(id)
        }
        rest.insert(contentsOf: moving, at: min(insertAt, rest.count))
        return rest
    }

    /// 「未完了の項目が占める位置」を保ったまま、未完了の項目だけを newOrder の順に入れ替える。
    /// newOrder が今の未完了の ID と同じ集まり（重複なし）でなければ nil。
    public static func permuteOpen<T>(_ elements: [T], id: (T) -> UUID, isOpen: (T) -> Bool, newOrder: [UUID]) -> [T]? {
        let slots = elements.indices.filter { isOpen(elements[$0]) }
        let current = slots.map { id(elements[$0]) }
        guard newOrder.count == current.count, Set(newOrder).count == newOrder.count, Set(newOrder) == Set(current) else { return nil }
        var byID: [UUID: T] = [:]
        for i in slots { byID[id(elements[i])] = elements[i] }
        var out = elements
        for (slot, newID) in zip(slots, newOrder) { out[slot] = byID[newID]! }
        return out
    }
}

/// ローカルの ToDo の一覧（todos.json の中身）。
public struct TodoList: Codable, Equatable, Sendable {
    /// ファイルの形式。新しい版の形式（この版が知らない項目を含みうる）は読み込むが上書きしない
    public static let currentVersion = 1
    public var version: Int
    public private(set) var items: [TodoItem]

    public init(items: [TodoItem] = []) {
        version = Self.currentVersion
        self.items = items
    }

    private enum CodingKeys: String, CodingKey { case version, items }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        items = try c.decodeIfPresent([TodoItem].self, forKey: .items) ?? []
    }

    public var openItems: [TodoItem] { items.filter { !$0.done } }
    public var completedItems: [TodoItem] { items.filter(\.done) }
    public var openCount: Int { items.reduce(0) { $0 + ($1.done ? 0 : 1) } }

    /// 読み込んだ内容を整える（ID の重複・空の本文・長すぎる本文・上限を超える件数）。
    public func sanitized() -> TodoList {
        var seen = Set<UUID>()
        var out: [TodoItem] = []
        for var it in items {
            guard out.count < TodoLimits.maxItems, let t = TodoText.normalize(it.title) else { continue }
            if !seen.insert(it.id).inserted { it.id = UUID() }
            it.title = t
            if !it.done { it.completedAt = nil }
            out.append(it)
        }
        var l = self
        l.items = out
        return l
    }

    @discardableResult
    public mutating func apply(_ op: TodoOperation, now: Date = Date()) -> TodoApplyResult {
        switch op {
        case .add(let raw):
            guard let t = TodoText.normalize(raw) else { return .invalid }
            guard items.count < TodoLimits.maxItems else { return .full }
            // 未完了の最後（完了済みより前）に入れる
            let at = (items.lastIndex { !$0.done }).map { $0 + 1 } ?? 0
            items.insert(TodoItem(title: t, createdAt: now), at: at)
            return .applied(changed: true)
        case .setDone(let id, let done):
            guard let i = items.firstIndex(where: { $0.id == id }) else { return .notFound }
            guard items[i].done != done else { return .applied(changed: false) }
            var it = items.remove(at: i)
            it.done = done
            it.completedAt = done ? now : nil
            if done {
                // 完了済みの先頭へ（最近完了したものが上）
                let at = (items.lastIndex { !$0.done }).map { $0 + 1 } ?? 0
                items.insert(it, at: at)
            } else {
                // 未完了の最後へ戻す
                let at = (items.lastIndex { !$0.done }).map { $0 + 1 } ?? 0
                items.insert(it, at: at)
            }
            return .applied(changed: true)
        case .rename(let id, let raw):
            guard let t = TodoText.normalize(raw) else { return .invalid }
            guard let i = items.firstIndex(where: { $0.id == id }) else { return .notFound }
            guard items[i].title != t else { return .applied(changed: false) }
            items[i].title = t
            return .applied(changed: true)
        case .remove(let id):
            guard let i = items.firstIndex(where: { $0.id == id }) else { return .notFound }
            items.remove(at: i)
            return .applied(changed: true)
        case .reorderOpen(let order):
            guard let out = TodoReorder.permuteOpen(items, id: \.id, isOpen: { !$0.done }, newOrder: order) else { return .notFound }
            let changed = out != items
            items = out
            return .applied(changed: changed)
        case .clearCompleted:
            let before = items.count
            items.removeAll(where: \.done)
            return .applied(changed: items.count != before)
        }
    }
}

// MARK: - ToDo の設定（AppSettings.todo）

public struct TodoSettings: Codable, Equatable, Sendable {
    /// メニューバーに ToDo のボタン（クリックで開閉）を出す（既定 ON）
    public var showsMenuBarButton: Bool
    /// ボタンの横に未完了の件数を出す（既定 ON。0 件のときは数字を出さない）
    public var showsBadge: Bool
    /// Markdown のチェックリストと同期する（既定 OFF＝ローカル保存）
    public var markdownSyncEnabled: Bool
    /// 同期する `.md` の場所（絶対パス）
    public var markdownPath: String

    public init(showsMenuBarButton: Bool = true, showsBadge: Bool = true, markdownSyncEnabled: Bool = false, markdownPath: String = "") {
        self.showsMenuBarButton = showsMenuBarButton
        self.showsBadge = showsBadge
        self.markdownSyncEnabled = markdownSyncEnabled
        self.markdownPath = markdownPath
    }

    private enum CodingKeys: String, CodingKey { case showsMenuBarButton, showsBadge, markdownSyncEnabled, markdownPath }

    public init(from decoder: Decoder) throws {
        let d = TodoSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        showsMenuBarButton = try c.decodeIfPresent(Bool.self, forKey: .showsMenuBarButton) ?? d.showsMenuBarButton
        showsBadge = try c.decodeIfPresent(Bool.self, forKey: .showsBadge) ?? d.showsBadge
        markdownSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .markdownSyncEnabled) ?? d.markdownSyncEnabled
        markdownPath = try c.decodeIfPresent(String.self, forKey: .markdownPath) ?? d.markdownPath
    }

    /// 保存値を安全な範囲に収める（長すぎる・相対の場所は使わない）。
    public func validated() -> TodoSettings {
        var s = self
        if s.markdownPath.count > TodoLimits.maxPathLength || (!s.markdownPath.isEmpty && !s.markdownPath.hasPrefix("/"))
            || s.markdownPath.contains("\0") {
            s.markdownPath = ""
        }
        return s
    }

    /// 同期に使う `.md` の場所（同期が OFF・未設定なら nil）
    public var activeMarkdownPath: String? {
        let v = validated()
        return v.markdownSyncEnabled && !v.markdownPath.isEmpty ? v.markdownPath : nil
    }
}

/// メニューバーの件数の表示（0 件・OFF なら出さない。大きい数は 99+）。
public enum TodoBadge {
    public static func text(openCount: Int, enabled: Bool) -> String? {
        guard enabled, openCount > 0 else { return nil }
        return openCount > 99 ? "99+" : "\(openCount)"
    }
}

// MARK: - ToDo パネルのキー操作

/// ToDo パネルのキー操作。入力欄にフォーカスがあるまま、↑↓ で項目を選び、Space / ↩ で完了を切り替える。
public enum TodoKeyCommand: Equatable, Sendable {
    /// Esc: 閉じる
    case close
    /// Esc（編集中）: 編集をやめる
    case cancelEdit
    /// ↑↓: 選択を動かす（入力欄の上下）
    case moveSelection(Int)
    /// Space / ↩（入力欄が空で項目を選んでいるとき）: 完了を切り替える
    case toggleSelected
    /// ⌘↑ / ⌘↓ / ⌥↑ / ⌥↓: 選んだ項目を上下に動かす
    case moveItem(Int)
    /// ⌘E: 選んだ項目の本文を編集する
    case editSelected
    /// ⌘⌫: 選んだ項目を消す
    case deleteSelected
    /// ⌘⇧⌫: 完了済みを整理（まとめて消す）
    case clearCompleted
    /// ⌘D: 完了済みの折りたたみを開閉する
    case toggleCompletedSection

    public struct Context: Equatable, Sendable {
        public var inputEmpty: Bool
        public var hasSelection: Bool
        public var editing: Bool
        /// 入力中の文字の確定前（日本語入力の変換中）。キーは入力に任せる
        public var composing: Bool
        public init(inputEmpty: Bool, hasSelection: Bool, editing: Bool, composing: Bool = false) {
            self.inputEmpty = inputEmpty
            self.hasSelection = hasSelection
            self.editing = editing
            self.composing = composing
        }
    }

    // macOS の仮想キーコード
    static let kEscape: UInt16 = 0x35, kReturn: UInt16 = 0x24, kKeypadEnter: UInt16 = 0x4C, kSpace: UInt16 = 0x31
    static let kUp: UInt16 = 0x7E, kDown: UInt16 = 0x7D, kDelete: UInt16 = 0x33, kForwardDelete: UInt16 = 0x75, kE: UInt16 = 0x0E, kD: UInt16 = 0x02

    /// キーの意味。nil ならパネルでは扱わない（入力欄などへそのまま渡す）。
    public static func from(keyCode: UInt16, modifiers m: PanelKeyCommand.Modifiers, context c: Context) -> TodoKeyCommand? {
        // 変換中のキー（↩ の確定・↑↓ の候補選び・Esc の取り消し）は入力に任せる
        if c.composing { return nil }
        if c.editing {
            // 編集中は Esc だけ扱う（↩ は入力欄の確定。↑↓ はカーソル移動）
            return keyCode == kEscape && m.isEmpty ? .cancelEdit : nil
        }
        let cmd = m.contains(.command), opt = m.contains(.option), shift = m.contains(.shift), ctrl = m.contains(.control)
        switch keyCode {
        case kEscape where m.isEmpty: return .close
        case kUp, kDown:
            let d = keyCode == kUp ? -1 : 1
            if (cmd || opt) && !ctrl && !shift { return c.hasSelection ? .moveItem(d) : nil }
            if m.isEmpty { return .moveSelection(d) }
            return nil
        case kSpace where m.isEmpty:
            return c.inputEmpty && c.hasSelection ? .toggleSelected : nil
        case kReturn, kKeypadEnter:
            // 入力欄に文字があれば、入力欄の確定（追加）に任せる
            return m.isEmpty && c.inputEmpty && c.hasSelection ? .toggleSelected : nil
        case kE where cmd && !opt && !ctrl && !shift:
            return c.hasSelection ? .editSelected : nil
        case kD where cmd && !opt && !ctrl && !shift:
            return .toggleCompletedSection
        case kDelete, kForwardDelete:
            if cmd && shift && !opt && !ctrl { return .clearCompleted }
            if cmd && !shift && !opt && !ctrl { return c.inputEmpty && c.hasSelection ? .deleteSelected : nil }
            return nil
        default: return nil
        }
    }
}

/// ↑↓ の選択の計算。並び（表示順の ID）の中で、選択（nil = 入力欄）を delta だけ動かす。
public enum TodoSelection {
    public static func moved(_ visible: [UUID], from selection: UUID?, by delta: Int) -> UUID? {
        guard !visible.isEmpty else { return nil }
        guard let sel = selection, let i = visible.firstIndex(of: sel) else {
            // 入力欄から ↓ で先頭へ。↑ は入力欄のまま
            return delta > 0 ? visible.first : nil
        }
        let j = i + delta
        if j < 0 { return nil } // 先頭から ↑ で入力欄へ
        return visible[min(j, visible.count - 1)]
    }

    /// 項目が並びから消えた・移ったときの次の選択（同じ位置、無ければ 1 つ前。並びが空なら入力欄）。
    public static func after(removalAt index: Int, in visible: [UUID]) -> UUID? {
        guard !visible.isEmpty else { return nil }
        return visible[min(max(index, 0), visible.count - 1)]
    }
}
