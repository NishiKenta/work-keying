import Foundation

// MARK: - クイックコピー（書式なし・前後の空白を除く）

/// コピーするテキストの変換（v0.3 の ⇧↩・右クリックメニュー。空白を除くのは v0.5 で ⌥↩ → ⌃↩ に移した）。
public enum TextTransform: String, CaseIterable, Sendable {
    /// そのまま（URL の項目は URL 型も付ける）
    case none
    /// 書式なし: プレーンテキスト（public.utf8-plain-text）だけを書く。URL 型などは付けない
    case plain
    /// 書式なし＋前後の空白・改行を除く
    case trimmed

    public var label: String {
        switch self {
        case .none: return "コピー"
        case .plain: return "書式なしでコピー"
        case .trimmed: return "前後の空白を除いてコピー"
        }
    }

    /// HUD に出す完了メッセージ。
    public var doneMessage: String {
        switch self {
        case .none: return "コピーしました"
        case .plain: return "書式なしでコピーしました"
        case .trimmed: return "空白を除いてコピーしました"
        }
    }

    /// 自動ペーストしたときに HUD に出す完了メッセージ（v0.5 Instant Paste）。
    public var pastedMessage: String {
        switch self {
        case .none: return "貼り付けました"
        case .plain: return "書式なしで貼り付けました"
        case .trimmed: return "空白を除いて貼り付けました"
        }
    }

    public func apply(_ text: String) -> String {
        switch self {
        case .none, .plain: return text
        case .trimmed: return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

public enum CopyRepresentations {
    /// 履歴のテキスト・URL の項目からクリップボードに書く内容を作る。画像の項目・本文が無い項目は nil。
    /// 前後の空白を除いた結果が空になる場合も nil（空のコピーで、今のクリップボードを消さない）。
    public static func text(for item: ClipboardItem, transform: TextTransform = .none) -> [String: Data]? {
        guard item.kind != .image, let raw = item.text else { return nil }
        let text = transform.apply(raw)
        guard !text.isEmpty else { return nil }
        var reps = [PasteboardType.utf8Text: Data(text.utf8)]
        if transform == .none, item.kind == .url {
            reps[PasteboardType.url] = Data(raw.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        }
        return reps
    }
}

// MARK: - パネルのキー操作

/// パネルで押したキーの意味（AppKit のイベントから作り、判定はここで行う）。
public enum PanelKeyCommand: Equatable, Sendable {
    case move(Int)
    /// 選択中の項目を確定する（変換つき）。自動ペーストが ON なら、コピーして元のアプリへ貼り付ける（v0.5 Instant Paste）
    case commit(TextTransform)
    /// 選択中の項目をコピーするだけ（貼り付けない。v0.5: ⌥↩）
    case copyOnly(TextTransform)
    /// 上位 n 件目（1〜9）を即確定して閉じる（自動ペーストが ON なら貼り付けまで）
    case quickCopy(Int)
    /// 上位 n 件目（1〜9）をコピーするだけ（貼り付けない。v0.5: ⌥⌘1〜9）
    case quickCopyOnly(Int)
    case nextScope
    case previousScope
    case close
    case togglePin
    case delete
    case openSettings
    /// 選択中の履歴をスニペットフォルダへ保存（v0.5: ⌘S）
    case saveToSnippets
    /// n 番目（1〜9）のタブへ（v0.5: ⌃1〜⌃9）
    case selectTab(Int)

    /// 修飾キー（ここでは ⇧ ⌃ ⌥ ⌘ だけを見る）
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let shift = Modifiers(rawValue: 1)
        public static let control = Modifiers(rawValue: 2)
        public static let option = Modifiers(rawValue: 4)
        public static let command = Modifiers(rawValue: 8)
    }

    /// keyCode は仮想キーコード（物理キー）。パネルで扱わないキー（文字入力など）は nil（検索欄に渡す）。
    ///
    /// 入力ソースによる文字の変換（charactersIgnoringModifiers）は使わず、物理キーだけで判定する
    /// （AppKit から届いたキーと、グローバルショートカットとして Carbon から届いたキーで、同じ判定にするため。
    /// v0.3 第2回レビュー 中3）。⌘1〜⌘9 は数字の列とテンキーの数字、⌘P・⌘, は US 配列の位置のキー。
    ///
    /// queryEmpty が true（検索欄が空）のときは ← → でタブを切り替える（v0.5。入力中は文字のカーソル移動に使う）。
    public static func from(keyCode: UInt16, modifiers: Modifiers, queryEmpty: Bool = false) -> PanelKeyCommand? {
        switch keyCode {
        case 0x7B: return modifiers.isEmpty && queryEmpty ? .previousScope : nil  // ←
        case 0x7C: return modifiers.isEmpty && queryEmpty ? .nextScope : nil      // →
        case 0x7E: return modifiers.isEmpty ? .move(-1) : nil          // ↑
        case 0x7D: return modifiers.isEmpty ? .move(1) : nil           // ↓
        case 0x24, 0x4C:                                                 // ↩ / テンキーの Enter
            switch modifiers {
            case []: return .commit(.none)
            case .shift: return .commit(.plain)
            // v0.5: ⌥ は「コピーのみ」（貼り付けない）。前後の空白を除くのは ⌃↩ に移した
            case .option: return .copyOnly(.none)
            case [.shift, .option]: return .copyOnly(.plain)
            case .control: return .commit(.trimmed)
            default: return nil
            }
        case 0x35: return .close                                         // Esc
        case 0x30:                                                       // ⇥ / ⇧⇥
            switch modifiers {
            case []: return .nextScope
            case .shift: return .previousScope
            default: return nil
            }
        case 0x33: return modifiers == .command ? .delete : nil          // ⌘⌫
        default: break
        }
        if modifiers == .control, let d = digit(keyCode: UInt32(keyCode)), (1...9).contains(d) { return .selectTab(d) }
        if modifiers == [.command, .option], let d = digit(keyCode: UInt32(keyCode)), (1...9).contains(d) { return .quickCopyOnly(d) }
        guard modifiers == .command else { return nil }
        if let d = digit(keyCode: UInt32(keyCode)), (1...9).contains(d) { return .quickCopy(d) }
        switch keyCode {
        case 0x23: return .togglePin      // P
        case 0x2B: return .openSettings   // ,
        case 0x01: return .saveToSnippets // S
        default: return nil
        }
    }

    /// 数字の列・テンキーの数字の物理キーが表す数字。
    public static func digit(keyCode: UInt32) -> Int? {
        let row: [UInt32: Int] = [0x1D: 0, 0x12: 1, 0x13: 2, 0x14: 3, 0x15: 4, 0x17: 5, 0x16: 6, 0x1A: 7, 0x1C: 8, 0x19: 9]
        if let d = row[keyCode] { return d }
        return KeyCode.keypadDigits.firstIndex(of: keyCode)
    }
}

// MARK: - 一覧の行に出す情報

public extension ClipboardItem {
    /// 種別と大きさ（例: 「テキスト · 128文字」「URL」「画像 · 1440×900」）。
    var metaDescription: String {
        switch kind {
        case .text: return "テキスト · \((text ?? "").count)文字"
        case .url: return "URL"
        case .image:
            if let w = imageWidth, let h = imageHeight { return "画像 · \(w)×\(h)" }
            return "画像"
        }
    }
}

public extension Snippet {
    /// 一覧の副題（キーワード・タグ・変数の有無）。
    var metaDescription: String {
        var parts: [String] = []
        if !keyword.isEmpty { parts.append(keyword) }
        if !tags.isEmpty { parts.append(tags.map { "#\($0)" }.joined(separator: " ")) }
        parts.append(usesClipboard ? "クリップボードを包んでコピー" : "スニペット")
        return parts.joined(separator: " · ")
    }
}

// MARK: - 相対時刻

public enum RelativeTimeText {
    /// 「たった今」「2分前」「3時間前」「昨日」「5日前」、それより前は「M/d」。未来の時刻（時計のずれ）は「たった今」。
    public static func string(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let s = now.timeIntervalSince(date)
        if s < 60 { return "たった今" }
        if s < 3600 { return "\(Int(s / 60))分前" }
        if s < 86_400 { return "\(Int(s / 3600))時間前" }
        let days = Int(s / 86_400)
        if days == 1 { return "昨日" }
        if days < 7 { return "\(days)日前" }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year) ? "M/d" : "yyyy/M/d"
        return f.string(from: date)
    }
}

// MARK: - メニューバーの状態

/// メニューバーアイコンの状態（SF Symbols のモノクロのテンプレート画像で表す）。
public enum MenuBarState: Equatable, Sendable {
    case normal
    /// 一時停止中（ショートカットとクリップボードの取り込みを止めている）
    case paused
    /// 音声入力のキーを押し続けている（ホールド式の録音中）
    case recording
    /// ショートカットを一時的に素通し中（キーは前面のアプリへそのまま届く。v0.4）
    case passThrough
    /// ほかのアプリがキー入力を止めている（安全な入力の残留・キーボードの取り込み。v0.6.1）
    case inputBlocked

    /// 一時停止が最優先、次に素通し、録音、ほかのアプリによるキー入力の停止（一時停止中・素通し中はキーを押し続けない。
    /// 利用者が自分で止めている状態を、ほかのアプリによる停止より先に出す）。
    public static func resolve(paused: Bool, holdingVoiceKey: Bool, passThrough: Bool = false, inputBlocked: Bool = false) -> MenuBarState {
        if paused { return .paused }
        if passThrough { return .passThrough }
        if holdingVoiceKey { return .recording }
        return inputBlocked ? .inputBlocked : .normal
    }

    public var symbolName: String {
        switch self {
        case .normal: return "command.square"
        case .paused: return "pause.rectangle"
        case .recording: return "waveform.circle.fill"
        case .passThrough: return "arrow.uturn.right.square"
        case .inputBlocked: return "exclamationmark.triangle"
        }
    }

    public var accessibilityLabel: String {
        switch self {
        case .normal: return "Work Keying"
        case .paused: return "Work Keying（一時停止中）"
        case .recording: return "Work Keying（音声入力中）"
        case .passThrough: return "Work Keying（ショートカット素通し中）"
        case .inputBlocked: return "Work Keying（ほかのアプリがキー入力を止めています）"
        }
    }
}

public extension PanelKeyCommand {
    /// グローバルショートカットの組み合わせが、パネルの操作キー（⌘1〜9・⌥⌘1〜9・↩・⇧↩・⌥↩・⌃↩・⇥・Esc・⌘P・⌘⌫・⌘, など）に当たるか。
    /// パネルの表示中は、こちらを優先する（v0.3 レビュー 中6）。テンキーの数字は、パネルでも同じ数字として扱う。
    static func from(combo: KeyCombo) -> PanelKeyCommand? {
        var mods: Modifiers = []
        if combo.modifiers & KeyCombo.shift != 0 { mods.insert(.shift) }
        if combo.modifiers & KeyCombo.control != 0 { mods.insert(.control) }
        if combo.modifiers & KeyCombo.option != 0 { mods.insert(.option) }
        if combo.modifiers & KeyCombo.cmd != 0 { mods.insert(.command) }
        guard combo.keyCode <= UInt32(UInt16.max) else { return nil }
        // AppKit から届いたときと同じ関数・同じ物理キーで判定する
        return from(keyCode: UInt16(combo.keyCode), modifiers: mods)
    }
}

// MARK: - グローバルショートカットの登録 ID

/// Carbon のホットキーに渡す ID の割り当て（v0.3 レビュー 中6）。
/// ID は登録のたびに増やし、使い回さない。登録し直した後に届いた古い登録のイベントは、どのルールにも対応しない
/// （以前は並び順の番号を使っていたため、登録の切り替えをまたいだイベントが別のルールに対応しえた）。
public struct HotKeyRegistry<Value: Sendable>: Sendable {
    private var values: [UInt32: Value] = [:]
    private var next: UInt32 = 0

    public init() {}

    /// 新しい ID で登録する。
    public mutating func add(_ value: Value) -> UInt32 {
        next &+= 1
        if next == 0 { next = 1 } // 0 は使わない
        values[next] = value
        return next
    }

    public func value(for id: UInt32) -> Value? { values[id] }
    public mutating func remove(_ id: UInt32) { values[id] = nil }
    public mutating func removeAll() { values.removeAll() }
    public var count: Int { values.count }
}
