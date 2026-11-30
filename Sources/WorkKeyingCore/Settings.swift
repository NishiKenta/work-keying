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
    /// 設定ファイルの形式。v0.1 のファイルには無く、1 として扱う。v0.2 で 2（自由ショートカット）。
    public static let currentVersion = 2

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
