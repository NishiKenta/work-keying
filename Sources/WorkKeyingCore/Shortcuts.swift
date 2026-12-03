import Foundation

/// キーの組み合わせ。keyCode は macOS の仮想キーコード、modifiers は Carbon 形式。
public struct KeyCombo: Codable, Hashable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    // Carbon の修飾キー定数（Carbon を import しないよう値を複製）
    public static let cmd: UInt32 = 1 << 8
    public static let shift: UInt32 = 1 << 9
    public static let option: UInt32 = 1 << 11
    public static let control: UInt32 = 1 << 12
    public static let modifierMask: UInt32 = cmd | shift | option | control

    /// 送出（CGKeyCode は 16 ビット・Carbon の4修飾キー）と同じ規則で正規化する。
    public init(keyCode: UInt32, modifiers: UInt32 = 0) {
        self.keyCode = keyCode & 0xFFFF
        self.modifiers = modifiers & Self.modifierMask
    }

    private enum CodingKeys: String, CodingKey { case keyCode, modifiers }

    /// 設定ファイルから読んだ値も、UI で作った値と同じく正規化する（照合と送出で値がずれないように）。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(keyCode: try c.decode(UInt32.self, forKey: .keyCode), modifiers: try c.decode(UInt32.self, forKey: .modifiers))
    }

    /// 例: "⌃⌥⌘K", "⇟ PgDn"
    public var displayString: String {
        var s = ""
        if modifiers & Self.control != 0 { s += "⌃" }
        if modifiers & Self.option != 0 { s += "⌥" }
        if modifiers & Self.shift != 0 { s += "⇧" }
        if modifiers & Self.cmd != 0 { s += "⌘" }
        return s + KeyNames.name(for: keyCode)
    }

    /// キーキャップ表示用に分けたラベル（修飾キーを1つずつ ⌃ ⌥ ⇧ ⌘ の順、最後にキー）。
    /// 例: ⇧Num1 → ["⇧", "Num 1"]、⌃⌥Space → ["⌃", "⌥", "Space"]、修飾キー単体の Fn → ["fn"]。
    public var keyCaps: [String] {
        var caps: [String] = []
        if modifiers & Self.control != 0 { caps.append("⌃") }
        if modifiers & Self.option != 0 { caps.append("⌥") }
        if modifiers & Self.shift != 0 { caps.append("⇧") }
        if modifiers & Self.cmd != 0 { caps.append("⌘") }
        caps.append(KeyNames.capLabel(for: keyCode))
        return caps
    }

    /// 修飾キーなしでも割り当てて安全なキー（ファンクション・ナビゲーション系）か。
    /// テンキーの数字・記号は修飾キーなしでは数字入力を奪うので false（警告だけで、割り当て自体はできる）。
    public var isSafeWithoutModifiers: Bool {
        modifiers != 0 || KeyNames.standaloneKeys.contains(keyCode)
    }
}

public enum KeyCode {
    public static let home: UInt32 = 0x73
    public static let pageUp: UInt32 = 0x74
    public static let end: UInt32 = 0x77
    public static let pageDown: UInt32 = 0x79
    public static let space: UInt32 = 0x31
    public static let v: UInt32 = 0x09
    public static let c: UInt32 = 0x08
    public static let x: UInt32 = 0x07
    public static let escape: UInt32 = 0x35
    public static let jisEisu: UInt32 = 0x66
    public static let jisKana: UInt32 = 0x68
    public static let leftCommand: UInt32 = 0x37
    public static let rightCommand: UInt32 = 0x36
    public static let control: UInt32 = 0x3B
    public static let rightControl: UInt32 = 0x3E
    public static let leftShift: UInt32 = 0x38
    public static let rightShift: UInt32 = 0x3C
    public static let leftOption: UInt32 = 0x3A
    public static let rightOption: UInt32 = 0x3D
    /// Fn（地球儀）キー
    public static let fn: UInt32 = 0x3F

    // 外付けテンキー（kVK_ANSI_Keypad*）。通常の数字キー（0x12〜0x1D）とは別のキーコード
    public static let keypad0: UInt32 = 0x52
    public static let keypad1: UInt32 = 0x53
    public static let keypad2: UInt32 = 0x54
    public static let keypad3: UInt32 = 0x55
    public static let keypad4: UInt32 = 0x56
    public static let keypad5: UInt32 = 0x57
    public static let keypad6: UInt32 = 0x58
    public static let keypad7: UInt32 = 0x59
    public static let keypad8: UInt32 = 0x5B
    public static let keypad9: UInt32 = 0x5C
    public static let keypadDecimal: UInt32 = 0x41
    public static let keypadMultiply: UInt32 = 0x43
    public static let keypadPlus: UInt32 = 0x45
    public static let keypadClear: UInt32 = 0x47
    public static let keypadDivide: UInt32 = 0x4B
    public static let keypadEnter: UInt32 = 0x4C
    public static let keypadMinus: UInt32 = 0x4E
    public static let keypadEquals: UInt32 = 0x51
    /// JIS 配列テンキーの「,」（kVK_JIS_KeypadComma）
    public static let keypadComma: UInt32 = 0x5F

    /// テンキーの数字 0〜9 のキーコード（添字が数字）
    public static let keypadDigits: [UInt32] = [keypad0, keypad1, keypad2, keypad3, keypad4, keypad5, keypad6, keypad7, keypad8, keypad9]

    /// 単独で押される修飾キー（Fn を含む）。トリガーには使えず、送出だけに使う。
    public static let modifierKeys: Set<UInt32> = [leftCommand, rightCommand, control, rightControl, leftShift, rightShift, leftOption, rightOption, fn, 0x39]
}

public enum KeyNames {
    static let table: [UInt32: String] = [
        0x00: "A", 0x0B: "B", 0x08: "C", 0x02: "D", 0x0E: "E", 0x03: "F", 0x05: "G", 0x04: "H",
        0x22: "I", 0x26: "J", 0x28: "K", 0x25: "L", 0x2E: "M", 0x2D: "N", 0x1F: "O", 0x23: "P",
        0x0C: "Q", 0x0F: "R", 0x01: "S", 0x11: "T", 0x20: "U", 0x09: "V", 0x0D: "W", 0x07: "X",
        0x10: "Y", 0x06: "Z",
        0x1D: "0", 0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5", 0x16: "6", 0x1A: "7",
        0x1C: "8", 0x19: "9",
        0x1B: "-", 0x18: "=", 0x21: "[", 0x1E: "]", 0x2A: "\\", 0x29: ";", 0x27: "'", 0x2B: ",",
        0x2F: ".", 0x2C: "/", 0x32: "`", 0x5D: "¥", 0x5E: "_",
        0x24: "↩", 0x30: "⇥", 0x31: "Space", 0x33: "⌫", 0x35: "⎋", 0x75: "⌦",
        0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
        0x73: "↖ Home", 0x77: "↘ End", 0x74: "⇞ PgUp", 0x79: "⇟ PgDn",
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6", 0x62: "F7",
        0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12", 0x69: "F13", 0x6B: "F14",
        0x71: "F15", 0x6A: "F16", 0x40: "F17", 0x4F: "F18", 0x50: "F19", 0x5A: "F20",
        0x66: "英数", 0x68: "かな",
        // テンキーは「Num」を付けて通常の数字・記号キーと区別する（例: ⇧Num1 と ⇧1）
        0x52: "Num0", 0x53: "Num1", 0x54: "Num2", 0x55: "Num3", 0x56: "Num4", 0x57: "Num5",
        0x58: "Num6", 0x59: "Num7", 0x5B: "Num8", 0x5C: "Num9",
        0x41: "Num.", 0x43: "Num*", 0x45: "Num+", 0x47: "NumClear", 0x4B: "Num/", 0x4C: "Num↩ Enter",
        0x4E: "Num-", 0x51: "Num=", 0x5F: "Num,",
        // 修飾キー単体（送出用）
        0x3F: "fn", 0x37: "左⌘", 0x36: "右⌘", 0x3B: "左⌃", 0x3E: "右⌃", 0x38: "左⇧", 0x3C: "右⇧",
        0x3A: "左⌥", 0x3D: "右⌥", 0x39: "⇪",
    ]

    /// テンキーのキーコード。
    public static let keypadKeys: Set<UInt32> = [
        0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C,
        0x41, 0x43, 0x45, 0x47, 0x4B, 0x4C, 0x4E, 0x51, 0x5F,
    ]

    /// 修飾キーなしで割り当ててよいキー（文字入力を奪わないもの）。
    public static let standaloneKeys: Set<UInt32> = [
        0x73, 0x77, 0x74, 0x79, 0x75,
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F,
        0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A,
    ]

    public static func name(for keyCode: UInt32) -> String {
        table[keyCode] ?? "Key\(keyCode)"
    }

    public static func isKeypad(_ keyCode: UInt32) -> Bool { keypadKeys.contains(keyCode) }

    /// キーキャップに書く名前。テンキーは「Num 1」のように Num と記号の間を空ける（Enter は「Num Enter」）。
    public static func capLabel(for keyCode: UInt32) -> String {
        if keyCode == KeyCode.keypadEnter { return "Num Enter" }
        let n = name(for: keyCode)
        if isKeypad(keyCode), n.hasPrefix("Num") { return "Num " + n.dropFirst(3) }
        return n
    }

    /// テンキー配列のキーキャップの中に書く短い名前（「1」「Enter」「Clear」）。
    public static func keypadFaceLabel(for keyCode: UInt32) -> String {
        if keyCode == KeyCode.keypadEnter { return "Enter" }
        let n = name(for: keyCode)
        return n.hasPrefix("Num") ? String(n.dropFirst(3)) : n
    }
}

public extension KeyCombo {
    /// 外付けテンキーのキーか（通常の数字キーとは区別する）。
    var isKeypad: Bool { KeyNames.isKeypad(keyCode) }
    /// 修飾キー単体（Fn・右⌥ など）か。グローバルショートカットのトリガーには使えない（送出専用）。
    var isModifierKeyOnly: Bool { KeyCode.modifierKeys.contains(keyCode) }
    static let fnKey = KeyCombo(keyCode: KeyCode.fn)
}

/// ショートカットで実行できる操作。
///
/// v0.1 の5種（showPanel / activateApp / screenshotToClipboard / toggleDictation / expandSnippet）は
/// そのまま読み書きでき、v0.2 で voiceInput / openURL / sendKeys を追加した（既存の設定ファイルを壊さない）。
public enum ShortcutAction: Codable, Hashable, Sendable {
    case showPanel
    /// アプリを前面に（起動していなければ起動）。
    /// path は設定画面で選んだ `.app` の場所（v0.2 で追加。v0.1 の設定には無く空）。解決の規則は AppResolver。
    case activateApp(bundleID: String, name: String, path: String = "")
    case screenshotToClipboard
    /// v0.1 の音声入力トグル（設定 › 一般 の送り方を使う）。新規の割り当ては voiceInput を使う。
    case toggleDictation
    case expandSnippet(id: UUID)
    /// Aqua Voice などの音声入力アプリを呼び出す。
    case voiceInput(VoiceInputConfig)
    /// URL を開く（https・アプリの URL スキーム。危険なスキームは開かない）。
    case openURL(String)
    /// 任意のキーの組み合わせを送る（⌘V など予約キーは送らない）。
    case sendKeys(KeyCombo)
    /// 登録したアプリを押すたびに順番に前面へ（v0.4。画面上側中央にアイコンの HUD を出す）
    case cycleApps(CycleAppsConfig)
    /// 2〜3 個のキーを順番に送る（v0.5。1 個のときは sendKeys を使う。`ShortcutAction.sendKeys(_:)` で作る）
    case sendKeySequence([KeyCombo])
    /// パネルを指定したスニペットフォルダのタブで開く（v0.5）
    case openSnippetFolder(id: UUID)
    /// コピー（前面のアプリへ ⌘C を送る。v0.5.1）
    case copy
    /// ペースト（前面のアプリへ ⌘V を送る。v0.5.1）。⌘V は予約キーなので「キーを送る」からは送れないが、この専用の操作は
    /// 利用者が明示的に選んだ貼り付けとして、パネルの「選んだら即ペースト」と同じ専用の経路で送る
    case paste
    /// カット（前面のアプリへ ⌘X を送る。v0.5.1）
    case cut
    /// ミッションコントロールを開く（Mission Control.app を起動する。v0.5.1）
    case missionControl
    /// ToDo パネルを開閉する（v0.6.0。もう一度押すと閉じる）
    case toggleTodo
    /// 直前に使っていたアプリへ切り替える（v0.6.1。もう一度押すと元のアプリへ戻る。⌘Tab を1回押して離すのと同じ行き来）
    case previousApp

    public enum Kind: String, CaseIterable, Sendable {
        case showPanel, openSnippetFolder, voiceInput, activateApp, cycleApps, openURL, sendKeys, screenshotToClipboard, toggleDictation, expandSnippet
        case copy, paste, cut, missionControl
        case toggleTodo
        case previousApp

        public var label: String {
            switch self {
            case .showPanel: return "クリップボード履歴パネルを開く"
            case .openSnippetFolder: return "スニペットフォルダを開く"
            case .voiceInput: return "音声入力 / キー送出（Typeless・Aqua Voice など）"
            case .activateApp: return "アプリを起動 / 前面に"
            case .cycleApps: return "アプリをループ切替（巡回）"
            case .openURL: return "URL を開く"
            case .sendKeys: return "ショートカットを送る"
            case .screenshotToClipboard: return "範囲スクショ → クリップボード"
            case .toggleDictation: return "音声入力 ON/OFF（macOS）"
            case .expandSnippet: return "スニペットをコピー"
            case .copy: return "コピー（⌘C）"
            case .paste: return "ペースト（⌘V）"
            case .cut: return "カット（⌘X）"
            case .missionControl: return "ミッションコントロールを開く"
            case .toggleTodo: return "ToDo を開閉"
            case .previousApp: return "前のアプリに戻る"
            }
        }

        public var symbol: String {
            switch self {
            case .showPanel: return "magnifyingglass"
            case .openSnippetFolder: return "folder"
            case .voiceInput: return "waveform"
            case .activateApp: return "macwindow"
            case .cycleApps: return "rectangle.2.swap"
            case .openURL: return "link"
            case .sendKeys: return "keyboard"
            case .screenshotToClipboard: return "camera.viewfinder"
            case .toggleDictation: return "mic"
            case .expandSnippet: return "text.badge.plus"
            case .copy: return "doc.on.doc"
            case .paste: return "doc.on.clipboard"
            case .cut: return "scissors"
            case .missionControl: return "rectangle.3.group"
            case .toggleTodo: return "checklist"
            case .previousApp: return "arrow.uturn.backward.square"
            }
        }
    }

    public var kind: Kind {
        switch self {
        case .showPanel: return .showPanel
        case .activateApp: return .activateApp
        case .screenshotToClipboard: return .screenshotToClipboard
        case .toggleDictation: return .toggleDictation
        case .expandSnippet: return .expandSnippet
        case .voiceInput: return .voiceInput
        case .openURL: return .openURL
        case .sendKeys, .sendKeySequence: return .sendKeys
        case .cycleApps: return .cycleApps
        case .openSnippetFolder: return .openSnippetFolder
        case .copy: return .copy
        case .paste: return .paste
        case .cut: return .cut
        case .missionControl: return .missionControl
        case .toggleTodo: return .toggleTodo
        case .previousApp: return .previousApp
        }
    }

    /// 編集の操作（コピー・ペースト・カット）が送るキー（v0.5.1）。ほかの操作は nil。
    /// sentCombos には入れない（ペーストの ⌘V は予約キーで、「キーを送る」の検証・取り込みの規則とは別に扱う）。
    public var editCombo: KeyCombo? {
        switch self {
        case .copy: return KeyCombo(keyCode: KeyCode.c, modifiers: KeyCombo.cmd)
        case .paste: return KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd)
        case .cut: return KeyCombo(keyCode: KeyCode.x, modifiers: KeyCombo.cmd)
        default: return nil
        }
    }

    /// 送るキーの並びから作る（1 個なら sendKeys、2〜3 個なら sendKeySequence。4 個目以降は捨てる）。
    public static func sendKeys(_ keys: [KeyCombo]) -> ShortcutAction {
        let k = Array(keys.prefix(KeySequence.maxKeys))
        return k.count <= 1 ? .sendKeys(k.first ?? KeyCombo(keyCode: KeyCode.space)) : .sendKeySequence(k)
    }

    /// キー送出の操作なら、送るキーの並び（sendKeys は 1 個）
    public var sendKeyList: [KeyCombo]? {
        switch self {
        case .sendKeys(let c): return [c]
        case .sendKeySequence(let k): return k
        default: return nil
        }
    }

    /// folders を渡すと、スニペットフォルダを開く操作の表示にフォルダ名を入れる（渡さなければ種類の名前だけ）。
    public func label(snippets: [Snippet] = [], folders: [SnippetFolder]? = nil) -> String {
        switch self {
        case .activateApp(_, let name, _): return "\(name.isEmpty ? "アプリ" : name) を起動 / 前面に"
        case .expandSnippet(let id):
            let title = snippets.first { $0.id == id }?.title ?? "（削除済み）"
            return "スニペット「\(title)」"
        case .voiceInput(let v): return v.label
        case .openURL(let u): return "URL を開く: \(u.isEmpty ? "（未設定）" : u)"
        case .sendKeys(let c): return "\(c.displayString) を送る"
        case .sendKeySequence(let k): return "\(KeySequence.display(k)) を順に送る"
        case .cycleApps(let c): return c.label
        case .openSnippetFolder(let id):
            guard let folders else { return kind.label }
            return "スニペットフォルダ「\(folders.first { $0.id == id }?.title ?? "（削除済み）")」を開く"
        default: return kind.label
        }
    }

    // MARK: 保存形式（v0.1 の自動生成の形式と同じ。activateApp の path だけ省略可）

    private enum CaseKey: String, CodingKey {
        case showPanel, activateApp, screenshotToClipboard, toggleDictation, expandSnippet, voiceInput, openURL, sendKeys, cycleApps
        case sendKeySequence, openSnippetFolder
        case copy, paste, cut, missionControl
        case toggleTodo
        case previousApp
    }
    private enum AppKeys: String, CodingKey { case bundleID, name, path }
    private enum SnippetKeys: String, CodingKey { case id }
    private enum ValueKeys: String, CodingKey { case value = "_0" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CaseKey.self)
        // ちょうど1つの操作だけを持つ（知らない操作だけのときは読めないものとして扱う）
        guard c.allKeys.count == 1, let key = c.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "unknown or ambiguous action"))
        }
        switch key {
        case .showPanel: self = .showPanel
        case .screenshotToClipboard: self = .screenshotToClipboard
        case .toggleDictation: self = .toggleDictation
        case .copy: self = .copy
        case .paste: self = .paste
        case .cut: self = .cut
        case .missionControl: self = .missionControl
        case .toggleTodo: self = .toggleTodo
        case .previousApp: self = .previousApp
        case .activateApp:
            let a = try c.nestedContainer(keyedBy: AppKeys.self, forKey: .activateApp)
            self = .activateApp(bundleID: try a.decode(String.self, forKey: .bundleID), name: try a.decode(String.self, forKey: .name),
                                path: try a.decodeIfPresent(String.self, forKey: .path) ?? "")
        case .expandSnippet:
            let a = try c.nestedContainer(keyedBy: SnippetKeys.self, forKey: .expandSnippet)
            self = .expandSnippet(id: try a.decode(UUID.self, forKey: .id))
        case .voiceInput:
            self = .voiceInput(try c.nestedContainer(keyedBy: ValueKeys.self, forKey: .voiceInput).decode(VoiceInputConfig.self, forKey: .value))
        case .openURL:
            self = .openURL(try c.nestedContainer(keyedBy: ValueKeys.self, forKey: .openURL).decode(String.self, forKey: .value))
        case .sendKeys:
            self = .sendKeys(try c.nestedContainer(keyedBy: ValueKeys.self, forKey: .sendKeys).decode(KeyCombo.self, forKey: .value))
        case .cycleApps:
            self = .cycleApps(try c.nestedContainer(keyedBy: ValueKeys.self, forKey: .cycleApps).decode(CycleAppsConfig.self, forKey: .value))
        case .sendKeySequence:
            self = .sendKeySequence(try c.nestedContainer(keyedBy: ValueKeys.self, forKey: .sendKeySequence).decode([KeyCombo].self, forKey: .value))
        case .openSnippetFolder:
            let a = try c.nestedContainer(keyedBy: SnippetKeys.self, forKey: .openSnippetFolder)
            self = .openSnippetFolder(id: try a.decode(UUID.self, forKey: .id))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CaseKey.self)
        switch self {
        case .showPanel: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .showPanel)
        case .screenshotToClipboard: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .screenshotToClipboard)
        case .toggleDictation: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .toggleDictation)
        case .copy: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .copy)
        case .paste: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .paste)
        case .cut: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .cut)
        case .missionControl: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .missionControl)
        case .toggleTodo: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .toggleTodo)
        case .previousApp: _ = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .previousApp)
        case .activateApp(let id, let name, let path):
            var a = c.nestedContainer(keyedBy: AppKeys.self, forKey: .activateApp)
            try a.encode(id, forKey: .bundleID)
            try a.encode(name, forKey: .name)
            if !path.isEmpty { try a.encode(path, forKey: .path) }
        case .expandSnippet(let id):
            var a = c.nestedContainer(keyedBy: SnippetKeys.self, forKey: .expandSnippet)
            try a.encode(id, forKey: .id)
        case .voiceInput(let v):
            var a = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .voiceInput)
            try a.encode(v, forKey: .value)
        case .openURL(let u):
            var a = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .openURL)
            try a.encode(u, forKey: .value)
        case .sendKeys(let k):
            var a = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .sendKeys)
            try a.encode(k, forKey: .value)
        case .cycleApps(let cfg):
            var a = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .cycleApps)
            try a.encode(cfg, forKey: .value)
        case .sendKeySequence(let k):
            var a = c.nestedContainer(keyedBy: ValueKeys.self, forKey: .sendKeySequence)
            try a.encode(k, forKey: .value)
        case .openSnippetFolder(let id):
            var a = c.nestedContainer(keyedBy: SnippetKeys.self, forKey: .openSnippetFolder)
            try a.encode(id, forKey: .id)
        }
    }

    /// この操作が送出する最初のキー（v0.4 までの判定との互換。新しい判定は sentCombos を使う）。
    public var sentCombo: KeyCombo? { sentCombos.first }

    /// この操作が送出するキーすべて（ホットキーの再発火・予約キーの判定に使う。v0.5 で最大 3 個）。
    public var sentCombos: [KeyCombo] {
        switch self {
        case .sendKeys(let c): return [c]
        case .sendKeySequence(let k): return k
        case .voiceInput(let v): return v.sendsKey ? v.keysToSend : []
        default: return []
        }
    }
}

public extension ShortcutAction.Kind {
    /// 「ルールを追加」・操作の選び直しで入れる初期値。スニペットフォルダを開く操作は、フォルダが無ければ未選択
    /// （どのフォルダも指さない ID。保存前にエラーとして表示し、ほかの操作に置き換えない。v0.5 第1回レビュー 軽微3）。
    func defaultAction(snippets: [Snippet], folders: [SnippetFolder]) -> ShortcutAction {
        switch self {
        case .showPanel: return .showPanel
        case .openSnippetFolder: return .openSnippetFolder(id: folders.first?.id ?? ShortcutAction.unselectedFolderID)
        case .voiceInput: return .voiceInput(VoiceApp.typeless.defaultConfig)
        case .activateApp: return .activateApp(bundleID: "", name: "")
        case .cycleApps: return .cycleApps(CycleAppsConfig())
        case .openURL: return .openURL("https://")
        case .sendKeys: return .sendKeys(KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd | KeyCombo.shift))
        case .screenshotToClipboard: return .screenshotToClipboard
        case .toggleDictation: return .toggleDictation
        case .expandSnippet: return snippets.first.map { .expandSnippet(id: $0.id) } ?? .showPanel
        case .copy: return .copy
        case .paste: return .paste
        case .cut: return .cut
        case .missionControl: return .missionControl
        case .toggleTodo: return .toggleTodo
        case .previousApp: return .previousApp
        }
    }
}

public extension ShortcutAction {
    /// フォルダが 1 つも無いときの「未選択」（どのフォルダも指さない固定の ID）
    static let unselectedFolderID = UUID(uuidString: "00000000-0000-0000-0000-00000000F01D")!
}

public struct ShortcutBinding: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var combo: KeyCombo
    public var action: ShortcutAction
    public var enabled: Bool
    /// 押し方（v0.4。v0.3 までの設定には無く、単押し）
    public var trigger: TriggerStyle
    /// 有効にするアプリの範囲（v0.4。v0.3 までの設定には無く、すべてのアプリ）
    public var scope: AppScope

    public init(id: UUID = UUID(), combo: KeyCombo, action: ShortcutAction, enabled: Bool = true,
                trigger: TriggerStyle = .single, scope: AppScope = .all) {
        self.id = id
        self.combo = combo
        self.action = action
        self.enabled = enabled
        self.trigger = trigger
        self.scope = scope
    }

    private enum CodingKeys: String, CodingKey { case id, combo, action, enabled, trigger, scope }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        combo = try c.decode(KeyCombo.self, forKey: .combo)
        action = try c.decode(ShortcutAction.self, forKey: .action)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        trigger = try c.decodeIfPresent(TriggerStyle.self, forKey: .trigger) ?? .single
        scope = try c.decodeIfPresent(AppScope.self, forKey: .scope) ?? .all
    }

    /// v0.4 の項目は既定値（単押し・すべてのアプリ）なら書かない（v0.3 までと同じ形のまま）。
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(combo, forKey: .combo)
        try c.encode(action, forKey: .action)
        try c.encode(enabled, forKey: .enabled)
        if trigger != .single { try c.encode(trigger, forKey: .trigger) }
        if !scope.isAll { try c.encode(scope, forKey: .scope) }
    }

    /// v0.3 までの版では読めない・意味が変わる項目（押し方・アプリの範囲・アプリの巡回）を使っているか。
    public var usesV04Features: Bool {
        if trigger != .single || !scope.isAll { return true }
        if case .cycleApps = action { return true }
        return false
    }

    /// v0.5.0 までの版では読めない項目（コピー・ペースト・カット・ミッションコントロールの操作）を使っているか（v0.5.1）。
    public var usesV051Features: Bool {
        switch action {
        case .copy, .paste, .cut, .missionControl: return true
        default: return false
        }
    }

    /// v0.5.1 までの版では読めない項目（ToDo を開閉する操作）を使っているか（v0.6.0）。
    public var usesV06Features: Bool {
        if case .toggleTodo = action { return true }
        return false
    }

    /// v0.6.0 までの版では読めない項目（前のアプリに戻る操作）を使っているか（v0.6.1）。
    public var usesV061Features: Bool {
        if case .previousApp = action { return true }
        return false
    }

    /// v0.4 までの版では読めない項目（複数キーの送出・スニペットフォルダを開く）を使っているか（v0.5）。
    public var usesV05Features: Bool {
        switch action {
        case .sendKeySequence, .openSnippetFolder: return true
        case .voiceInput(let v): return !v.extraKeys.isEmpty
        default: return false
        }
    }

    /// 今の前面のアプリで、このルールのホットキーを登録するか。
    public func isActive(frontmostBundleID: String?) -> Bool { scope.allows(frontmostBundleID: frontmostBundleID) }

    /// 初期設定（新規インストール・「初期設定に戻す」）。パネルを開く ⌥Space だけ。
    /// 特定のアプリやキーボードに依存する割り当ては入れない（設定画面の「テンプレートから追加」で足せる）。
    public static func defaultPreset() -> [ShortcutBinding] {
        [ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option), action: .showPanel)]
    }

    /// Lofree Flow Lite 84（US配列）右端4キー + パネル起動 ⌥Space のテンプレート（初期設定には含めない）。
    public static func flowLite84Preset() -> [ShortcutBinding] {
        [
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option), action: .showPanel),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.home), action: .activateApp(bundleID: "com.apple.Terminal", name: "Terminal")),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.pageUp), action: .activateApp(bundleID: "com.google.Chrome", name: "Google Chrome")),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.pageDown), action: .screenshotToClipboard),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.end), action: .toggleDictation),
        ]
    }
}

/// 有効なバインディングの中で同じキーの重複を見つける。
public enum ShortcutValidator {
    public static func conflicts(in bindings: [ShortcutBinding]) -> [KeyCombo: [UUID]] {
        var map: [KeyCombo: [UUID]] = [:]
        for b in bindings where b.enabled { map[b.combo, default: []].append(b.id) }
        return map.filter { $0.value.count > 1 }
    }
}
