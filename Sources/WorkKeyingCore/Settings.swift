import Foundation

/// 音声入力トグルの送り方。macOS の音声入力ショートカット設定に合わせて選ぶ。
public enum DictationTrigger: Codable, Hashable, Sendable {
    /// 「Control キーを2回押す」を送る（システム設定 > キーボード > 音声入力 のショートカットをこれに合わせる）。
    case doubleControl
    /// 任意のキーの組み合わせを送る（Superwhisper など他アプリのトグルにも使える）。
    case combo(KeyCombo)

    public var label: String {
        switch self {
        case .doubleControl: return "Control キーを2回押す"
        case .combo(let c): return c.displayString
        }
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    /// 保存する件数の範囲（設定画面のステッパーと同じ）
    public static let historyLimitRange = 50...2000
    /// 設定ファイルの形式。v0.1 のファイルには無く、1 として扱う。v0.2 で 2（自由ショートカット）、
    /// v0.3 で 3（オンボーディングの完了・HUD の表示）、v0.4 で 4（押し方・アプリの範囲・アプリの巡回・
    /// カーソル速度・音声入力アプリの種類）、v0.5 で 5（スニペットフォルダ・複数キーの送出・フォルダを開く操作）、
    /// v0.6.0 で 6（ToDo の設定・ToDo を開閉する操作。v0.5.1 は 6 の設定を「新しい版の設定」として上書きしない）、
    /// v0.6.1 で 7（前のアプリに戻る操作）。v0.6.2 はパネルを開く位置の項目を足しただけで、7 のまま。
    ///
    /// 新しい操作を足した版は、形式の番号も上げる（v0.6.1 第1回レビュー 中5）。古い版の設定を読んだ最初の起動で、移行前の
    /// settings.json を `settings.json.backup-v6-*` に複製してから新しい形式で保存する（AppModel）。古い版に戻すと、
    /// 古い版は新しい形式の設定を「新しい版の設定」として上書きしない（知らない操作を含むなら読めないものとして既定値で
    /// 動き、やはり上書きしない）。古い版で元の設定を使うには、この複製を settings.json に戻す。
    public static let currentVersion = 7

    public var version: Int

    public var bindings: [ShortcutBinding]
    /// 左右 Command の空打ちで 英数 / かな を切り替える。
    public var commandKanaSwitch: Bool
    public var historyLimit: Int
    public var excludedBundleIDs: [String]
    public var dictationTrigger: DictationTrigger
    public var saveImages: Bool
    /// 「URL を開く」で許可した独自スキームと、確認したときに開くアプリ（http / https 以外）。v0.2 で追加
    public var urlSchemeApprovals: [URLSchemeApproval]
    /// 初回の3ステップのオンボーディングを終えた（スキップを含む）。v0.3 で追加。
    /// 新規インストールは false。v0.2 以前の設定ファイル（既に使っている人）には無く、true として読む。
    public var onboardingCompleted: Bool
    /// コピー・ショートカットの発動時に、画面下部へ小さな HUD を出す（v0.3 で追加。既定 ON）。
    /// エラーの通知はこの設定に関係なく出す。
    public var showsHUD: Bool
    /// 押している間だけカーソルの速さを変えるルール（v0.4 で追加。既定はどれも OFF）
    public var cursorSpeedRules: [CursorSpeedRule]
    /// スニペットフォルダ（v0.5 で追加。並び順どおりにパネルのタブになる）。v0.4 までの設定には無く、見本の 2 つ（定型文・プロンプト）を作る
    public var snippetFolders: [SnippetFolder]
    /// パネルで項目を選んだら、コピーに続けて元のアプリへ貼り付ける（v0.5 Instant Paste。既定 ON）。
    /// OFF のときは従来どおりコピーだけ（⌥↩・⌥クリック・右クリックの「コピーのみ」は ON でもコピーだけ）
    public var autoPaste: Bool
    /// ToDo（v0.6.0。メニューバーのボタン・件数・Markdown 同期）。v0.5.1 までの設定には無く、既定値（ローカル保存）
    public var todo: TodoSettings
    /// クリップボード・スニペットのパネルを開く位置（v0.6.2。既定は画面の中央＝v0.6.1 までと同じ）。
    /// 項目を足しただけで操作は増えないので、形式の番号は上げない。v0.6.1 以前の設定には無く、既定値で読む。
    /// 古い版はこの項目を知らずに読み飛ばし、保存すると消える（古い版では画面の中央に戻るだけで、ほかの設定は失わない）。
    public var panelPlacement: PanelPlacement

    public init(
        bindings: [ShortcutBinding] = ShortcutBinding.defaultPreset(),
        commandKanaSwitch: Bool = false,
        historyLimit: Int = 300,
        excludedBundleIDs: [String] = ClipboardFilter.defaultExcludedBundleIDs,
        dictationTrigger: DictationTrigger = .doubleControl,
        saveImages: Bool = true
    ) {
        self.version = AppSettings.currentVersion
        self.bindings = bindings
        self.commandKanaSwitch = commandKanaSwitch
        self.historyLimit = historyLimit
        self.excludedBundleIDs = excludedBundleIDs
        self.dictationTrigger = dictationTrigger
        self.saveImages = saveImages
        self.urlSchemeApprovals = []
        self.onboardingCompleted = false
        self.showsHUD = true
        self.cursorSpeedRules = CursorSpeedRule.defaults()
        self.snippetFolders = SnippetFolder.defaults
        self.autoPaste = true
        self.todo = TodoSettings()
        self.panelPlacement = .default
    }

    /// 古いバージョンの設定ファイルに無い項目は既定値で補う。
    /// 旧版の `restoreClipboardAfterSnippet`（スニペット後の自動復元）は v0.1 で廃止したので読み飛ばす。
    /// v0.1 の割り当て（5種の操作）はそのまま読める。知らない操作（新しい版の設定）があれば全体を読めないものとして扱い、
    /// 上書きしない（StoredLoad.unreadable）。
    public init(from decoder: Decoder) throws {
        let d = AppSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        bindings = try c.decodeIfPresent([ShortcutBinding].self, forKey: .bindings) ?? d.bindings
        commandKanaSwitch = try c.decodeIfPresent(Bool.self, forKey: .commandKanaSwitch) ?? d.commandKanaSwitch
        historyLimit = try c.decodeIfPresent(Int.self, forKey: .historyLimit) ?? d.historyLimit
        excludedBundleIDs = try c.decodeIfPresent([String].self, forKey: .excludedBundleIDs) ?? d.excludedBundleIDs
        dictationTrigger = try c.decodeIfPresent(DictationTrigger.self, forKey: .dictationTrigger) ?? d.dictationTrigger
        saveImages = try c.decodeIfPresent(Bool.self, forKey: .saveImages) ?? d.saveImages
        urlSchemeApprovals = try c.decodeIfPresent([URLSchemeApproval].self, forKey: .urlSchemeApprovals) ?? []
        onboardingCompleted = try c.decodeIfPresent(Bool.self, forKey: .onboardingCompleted) ?? true
        showsHUD = try c.decodeIfPresent(Bool.self, forKey: .showsHUD) ?? d.showsHUD
        cursorSpeedRules = try c.decodeIfPresent([CursorSpeedRule].self, forKey: .cursorSpeedRules) ?? d.cursorSpeedRules
        snippetFolders = try c.decodeIfPresent([SnippetFolder].self, forKey: .snippetFolders) ?? d.snippetFolders
        autoPaste = try c.decodeIfPresent(Bool.self, forKey: .autoPaste) ?? d.autoPaste
        todo = try c.decodeIfPresent(TodoSettings.self, forKey: .todo) ?? d.todo
        // 壊れた値（文字列でないなど）でも設定全体は捨てず、既定値にする
        panelPlacement = (try? c.decodeIfPresent(PanelPlacement.self, forKey: .panelPlacement)) ?? d.panelPlacement
    }
}

// MARK: - オンボーディングのテンプレート

/// 初回のオンボーディング（ステップ2）の始め方。v0.4 から「自分で組む」を主にし、サンプルは補助にする。
public enum OnboardingTemplate: String, CaseIterable, Identifiable, Sendable {
    /// ⌥Space でパネルを開くだけ（初期設定のまま）。ほかは設定画面の「＋ ルールを追加」で自分で組む
    case standard
    /// サンプル: 外付けテンキー（⇧ + テンキー）と音声入力
    case numpadAquaVoice

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .standard: return "ゼロから自分で組む（おすすめ）"
        case .numpadAquaVoice: return "サンプルから始める: 外付けテンキー＋音声入力"
        }
    }

    public var detail: String {
        switch self {
        case .standard: return "⌥Space のパネルだけで始めます。キーと操作（アプリ巡回・音声入力・キー送出など）は、設定 › ショートカット の「＋ ルールを追加」で自由に組めます。"
        case .numpadAquaVoice: return "見本として ⇧Num0 = パネル、⇧Num1 = 音声入力（Fn 押しっぱなし）、⇧Num2 = Chrome、⇧Num3 = 範囲スクショ、⇧Num+ = ⌘⇧4 を入れます。あとで自由に変更・削除できます。"
        }
    }

    /// テンプレートを割り当てに足す（同じキーが既にあるものは足さない）。足した件数を返す。
    @discardableResult
    public func apply(to bindings: inout [ShortcutBinding]) -> Int {
        switch self {
        case .standard: return ShortcutTemplate.append(ShortcutBinding.defaultPreset(), to: &bindings)
        case .numpadAquaVoice: return ShortcutTemplate.append(ShortcutBinding.numpadPreset(), to: &bindings)
        }
    }
}

/// JSON ファイルへの読み書き（0600 の一時ファイル → rename で原子的に置換）。
public struct JSONStore<Value: Codable>: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(Value.self, from: data)
    }

    public func save(_ value: Value) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try SecureFile.write(enc.encode(value), to: url)
    }
}
