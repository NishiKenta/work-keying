import Foundation

/// 設定画面の「テンキー配列のビジュアルマップ」のモデル。
///
/// Apple のテンキー配列（4列×5段。Enter は2段、0 は2列）にキーを並べ、修飾キーのフィルタ
/// （単体 / ⇧ / ⌃ / ⌥ / ⌘）ごとに、そのキーへの割り当てと状態を返す。表示と編集は UI 側。
public enum NumpadKeymap {
    /// 配列の1キー。column・row は 0 始まり、span は占める列数・段数。
    public struct Key: Identifiable, Hashable, Sendable {
        public let keyCode: UInt32
        public let column: Int
        public let row: Int
        public let columnSpan: Int
        public let rowSpan: Int
        public var id: UInt32 { keyCode }
        /// キーキャップの中に書く名前（「7」「Enter」「Clear」）
        public var face: String { KeyNames.keypadFaceLabel(for: keyCode) }

        public init(_ keyCode: UInt32, column: Int, row: Int, columnSpan: Int = 1, rowSpan: Int = 1) {
            self.keyCode = keyCode
            self.column = column
            self.row = row
            self.columnSpan = columnSpan
            self.rowSpan = rowSpan
        }
    }

    public static let columns = 4
    public static let rows = 5

    /// Apple のテンキー配列（Clear = / * ／ 7 8 9 - ／ 4 5 6 + ／ 1 2 3 Enter ／ 0 . ）。
    public static let layout: [Key] = [
        Key(KeyCode.keypadClear, column: 0, row: 0), Key(KeyCode.keypadEquals, column: 1, row: 0),
        Key(KeyCode.keypadDivide, column: 2, row: 0), Key(KeyCode.keypadMultiply, column: 3, row: 0),
        Key(KeyCode.keypad7, column: 0, row: 1), Key(KeyCode.keypad8, column: 1, row: 1),
        Key(KeyCode.keypad9, column: 2, row: 1), Key(KeyCode.keypadMinus, column: 3, row: 1),
        Key(KeyCode.keypad4, column: 0, row: 2), Key(KeyCode.keypad5, column: 1, row: 2),
        Key(KeyCode.keypad6, column: 2, row: 2), Key(KeyCode.keypadPlus, column: 3, row: 2),
        Key(KeyCode.keypad1, column: 0, row: 3), Key(KeyCode.keypad2, column: 1, row: 3),
        Key(KeyCode.keypad3, column: 2, row: 3), Key(KeyCode.keypadEnter, column: 3, row: 3, rowSpan: 2),
        Key(KeyCode.keypad0, column: 0, row: 4, columnSpan: 2), Key(KeyCode.keypadDecimal, column: 2, row: 4),
    ]

    /// 修飾キーのフィルタ（マップに出す割り当ての修飾キー）。
    public enum ModifierFilter: String, CaseIterable, Identifiable, Sendable {
        case none, shift, control, option, command
        public var id: String { rawValue }

        public var modifiers: UInt32 {
            switch self {
            case .none: return 0
            case .shift: return KeyCombo.shift
            case .control: return KeyCombo.control
            case .option: return KeyCombo.option
            case .command: return KeyCombo.cmd
            }
        }

        public var label: String {
            switch self {
            case .none: return "単体"
            case .shift: return "⇧"
            case .control: return "⌃"
            case .option: return "⌥"
            case .command: return "⌘"
            }
        }
    }

    /// キー1つの割り当ての状態。
    public enum SlotState: Equatable, Sendable {
        /// 割り当てなし
        case unassigned
        /// 有効で、実行できる
        case active
        /// 割り当てはあるが、すべて無効（スイッチが OFF）
        case disabled
        /// 有効だが問題があり実行しない（重複・予約・危険な URL など）
        case error
    }

    public struct Slot: Identifiable, Sendable {
        public let key: Key
        public let combo: KeyCombo
        /// このキー（この修飾キー）への割り当て。設定の並び順
        public let bindings: [ShortcutBinding]
        /// 押したときに動く割り当て（有効なもののうち一番上）。無ければ一番上の割り当て
        public let primary: ShortcutBinding?
        public let state: SlotState
        public var id: UInt32 { key.keyCode }
    }

    /// フィルタの修飾キーで、配列の全キーの割り当てと状態を返す（layout と同じ順）。
    public static func slots(filter: ModifierFilter, settings: AppSettings, snippetIDs: Set<UUID>? = nil) -> [Slot] {
        layout.map { key in
            let combo = KeyCombo(keyCode: key.keyCode, modifiers: filter.modifiers)
            let matched = settings.bindings.filter { $0.combo == combo }
            let enabled = matched.first { $0.enabled }
            let state: SlotState
            if matched.isEmpty {
                state = .unassigned
            } else if let enabled {
                state = ShortcutValidator.isRunnable(enabled, in: settings, snippetIDs: snippetIDs) ? .active : .error
            } else {
                state = .disabled
            }
            return Slot(key: key, combo: combo, bindings: matched, primary: enabled ?? matched.first, state: state)
        }
    }

    /// フィルタごとの割り当て件数（フィルタの切り替えボタンに出す）。
    public static func assignedCount(filter: ModifierFilter, settings: AppSettings) -> Int {
        let codes = Set(layout.map(\.keyCode))
        return Set(settings.bindings.filter { codes.contains($0.combo.keyCode) && $0.combo.modifiers == filter.modifiers }
            .map(\.combo)).count
    }

    /// マップのどのフィルタにも出ないテンキーの割り当て（⌃⇧Num1 のような修飾キー2つ以上・JIS の Num, など）。
    public static func unlistedKeypadBindings(settings: AppSettings) -> [ShortcutBinding] {
        let codes = Set(layout.map(\.keyCode))
        let single = Set(ModifierFilter.allCases.map(\.modifiers))
        return settings.bindings.filter {
            $0.combo.isKeypad && (!codes.contains($0.combo.keyCode) || !single.contains($0.combo.modifiers))
        }
    }
}

public extension ShortcutAction {
    /// キーキャップの中に書く短い名前（テンキーのビジュアルマップ用）。
    func shortLabel(snippets: [Snippet] = []) -> String {
        switch self {
        case .showPanel: return "パネル"
        case .activateApp(let id, let name, _):
            let n = name.trimmingCharacters(in: .whitespaces)
            return n.isEmpty ? (id.split(separator: ".").last.map(String.init) ?? "アプリ") : n
        case .screenshotToClipboard: return "範囲スクショ"
        case .toggleDictation: return "音声入力"
        case .expandSnippet(let id): return snippets.first { $0.id == id }.map { $0.title.isEmpty ? "無題" : $0.title } ?? "（削除済み）"
        case .voiceInput(let v):
            if v.method == .systemDictation { return "音声入力" }
            return v.appName.isEmpty ? "音声入力" : v.appName
        case .openURL(let u):
            if case .success(let url) = URLActionPolicy.validate(u) {
                return url.host ?? ((url.scheme ?? "URL") + ":")
            }
            return "URL"
        case .sendKeys(let c): return c.displayString
        case .sendKeySequence(let k): return k.map(\.displayString).joined(separator: "→")
        case .cycleApps(let c): return c.apps.isEmpty ? "巡回" : "巡回 \(c.apps.count)"
        case .openSnippetFolder: return "フォルダ"
        case .copy: return "コピー"
        case .paste: return "ペースト"
        case .cut: return "カット"
        case .missionControl: return "Mission Control"
        case .toggleTodo: return "ToDo"
        case .previousApp: return "前のアプリ"
        }
    }
}
