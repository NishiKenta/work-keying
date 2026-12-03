import Foundation

// MARK: - 音声入力 / キー送出（Typeless・Aqua Voice・Superwhisper・macOS 標準・任意のアプリ）

/// 呼び出す音声入力アプリの種類（v0.4）。特定のアプリに固定せず、どれでも同じ仕組み（アプリ側のキーを代わりに送る）で呼び出す。
public enum VoiceApp: String, Codable, CaseIterable, Sendable {
    case typeless, aquaVoice, superwhisper, macOS, custom

    public var title: String {
        switch self {
        case .typeless: return "Typeless"
        case .aquaVoice: return "Aqua Voice"
        case .superwhisper: return "Superwhisper"
        case .macOS: return "macOS 標準"
        case .custom: return "任意のアプリ"
        }
    }

    /// アプリを探す名前（/Applications の .app の名前）。macOS 標準・任意のアプリは空。
    public var searchName: String {
        switch self {
        case .typeless: return "Typeless"
        case .aquaVoice: return VoiceInputConfig.aquaVoiceName
        case .superwhisper: return "superwhisper"
        case .macOS, .custom: return ""
        }
    }

    /// アプリ側の既定の呼び出し方（アプリの設定で変えている場合は、送るキーを合わせる）。
    public var defaultConfig: VoiceInputConfig {
        switch self {
        case .typeless: return VoiceInputConfig(appName: searchName, method: .hold, key: .fnKey, launchIfNeeded: true, app: .typeless)
        case .aquaVoice: return VoiceInputConfig(appName: searchName, method: .hold, key: .fnKey, launchIfNeeded: true, app: .aquaVoice)
        case .superwhisper:
            return VoiceInputConfig(appName: searchName, method: .tap, key: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option),
                                    launchIfNeeded: true, app: .superwhisper)
        case .macOS: return VoiceInputConfig(appName: "", method: .systemDictation, launchIfNeeded: false, app: .macOS)
        case .custom:
            return VoiceInputConfig(appName: "", method: .tap, key: KeyCombo(keyCode: KeyCode.rightOption), launchIfNeeded: false, app: .custom)
        }
    }

    public var guide: String {
        switch self {
        case .typeless: return "Typeless の既定は「Fn を押している間だけ音声入力」です。Typeless 側でキーを変えたら、下の「送るキー」も同じにしてください。"
        case .aquaVoice: return "Aqua Voice の既定は Fn です。Aqua Voice 側が押しっぱなし式なら「ホールド」、押すたびに切り替える式なら「トグル」を選びます。"
        case .superwhisper: return "Superwhisper の録音キー（アプリの設定で決めたもの。例: ⌥Space）を「送るキー」に記録してください。"
        case .macOS: return "システム設定 › キーボード › 音声入力 のショートカットを「Control キーを2回押す」にしてください。"
        case .custom: return "使っている音声入力アプリ（またはキーを送りたいアプリ）の名前と、そのアプリに設定したキーを指定します。"
        }
    }

    /// v0.3 までの設定（app の項目が無い）から種類を推定する（v0.3 → v0.4 の移行）。
    public static func infer(appName: String, bundleID: String, method: VoiceInputConfig.Method) -> VoiceApp {
        if method == .systemDictation { return .macOS }
        let n = (appName + " " + bundleID).lowercased()
        if n.contains("typeless") { return .typeless }
        if n.contains("aqua") { return .aquaVoice }
        if n.contains("superwhisper") { return .superwhisper }
        return .custom
    }
}

/// 音声入力アプリの呼び出し設定。
///
/// 音声入力アプリ（Typeless・Aqua Voice など）の多くは Fn などのキーで音声入力を始める（アプリ側で押しっぱなし・トグルや
/// 別のキーに変えられる）。Work Keying は「アプリ側に設定したキー」を代わりに送る。外付けテンキーの ⇧Num1 などで呼び出せる。
public struct VoiceInputConfig: Codable, Hashable, Sendable {
    public enum Method: String, Codable, CaseIterable, Sendable {
        /// トリガーを押すたびに key を1回押して離す（アプリ側がトグル式のとき）
        case tap
        /// トリガーを押している間だけ key を押し続ける（アプリ側が押しっぱなし＝プッシュ・トゥ・トーク式のとき）
        case hold
        /// キーは送らず、アプリを前面に（起動していなければ起動）
        case activateApp
        /// macOS 標準の音声入力（Control キーを2回押す）
        case systemDictation

        public var label: String {
            switch self {
            case .tap: return "キーを1回押す（トグル）"
            case .hold: return "押している間だけキーを押し続ける（ホールド）"
            case .activateApp: return "アプリを前面に / 起動"
            case .systemDictation: return "macOS の音声入力（Control 2回）"
            }
        }
    }

    /// 表示名・アプリの検索に使う名前（例: "Aqua Voice"）。
    public var appName: String
    /// 分かっていれば Bundle ID。空ならアプリ名で探す。
    public var bundleID: String
    public var method: Method
    /// 送るキー。既定は Fn（Aqua Voice の既定のキー）。修飾キー単体（右⌥ など）や任意の組み合わせも可。
    public var key: KeyCombo
    /// キーを送る前に、アプリが起動していなければ（前面にせず）起動する。
    public var launchIfNeeded: Bool
    /// 呼び出すアプリの種類（v0.4）。v0.3 までの設定には無く、アプリ名・呼び出し方から推定する
    public var app: VoiceApp
    /// key の後に順番に送るキー（v0.5。トグル（tap）のときだけ使う。key と合わせて最大 3 個）。空なら書かない
    public var extraKeys: [KeyCombo]

    public static let aquaVoiceName = "Aqua Voice"

    /// 既定値は v0.3 までと同じ（Aqua Voice・Fn・押しっぱなし）。項目が欠けた設定ファイルを同じ意味で読むため。
    /// 新しく作るルールは `VoiceApp.defaultConfig`（Typeless など、選んだアプリの既定）を使う。
    public init(appName: String = VoiceInputConfig.aquaVoiceName, bundleID: String = "", method: Method = .hold,
                key: KeyCombo = .fnKey, launchIfNeeded: Bool = true, app: VoiceApp? = nil, extraKeys: [KeyCombo] = []) {
        self.extraKeys = extraKeys
        self.appName = appName
        self.bundleID = bundleID
        self.method = method
        self.key = key
        self.launchIfNeeded = launchIfNeeded
        self.app = app ?? VoiceApp.infer(appName: appName, bundleID: bundleID, method: method)
    }

    private enum CodingKeys: String, CodingKey { case appName, bundleID, method, key, launchIfNeeded, app, extraKeys }

    /// 項目が欠けていても既定値で補う（将来の項目追加でも壊れないように）。app が無い（v0.3 まで）ときは推定する。
    public init(from decoder: Decoder) throws {
        let d = VoiceInputConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appName = try c.decodeIfPresent(String.self, forKey: .appName) ?? d.appName
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID) ?? d.bundleID
        method = try c.decodeIfPresent(Method.self, forKey: .method) ?? d.method
        key = try c.decodeIfPresent(KeyCombo.self, forKey: .key) ?? d.key
        launchIfNeeded = try c.decodeIfPresent(Bool.self, forKey: .launchIfNeeded) ?? d.launchIfNeeded
        app = try c.decodeIfPresent(VoiceApp.self, forKey: .app) ?? VoiceApp.infer(appName: appName, bundleID: bundleID, method: method)
        extraKeys = try c.decodeIfPresent([KeyCombo].self, forKey: .extraKeys) ?? []
    }

    /// v0.4 までと同じ形で書く（extraKeys は使うときだけ書く）。
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(appName, forKey: .appName)
        try c.encode(bundleID, forKey: .bundleID)
        try c.encode(method, forKey: .method)
        try c.encode(key, forKey: .key)
        try c.encode(launchIfNeeded, forKey: .launchIfNeeded)
        try c.encode(app, forKey: .app)
        if !extraKeys.isEmpty { try c.encode(extraKeys, forKey: .extraKeys) }
    }

    /// 実際に送るキーの並び。トグルは key と extraKeys（最大 3 個）、ホールドは key だけ（押し続けるのは 1 個）。
    public var keysToSend: [KeyCombo] {
        method == .tap ? Array(([key] + extraKeys).prefix(KeySequence.maxKeys)) : [key]
    }

    /// キーを送る方式か。
    public var sendsKey: Bool { method == .tap || method == .hold }
    /// アプリを特定する情報があるか（前面化・起動に必要）。
    public var hasApp: Bool { !appName.trimmingCharacters(in: .whitespaces).isEmpty || !bundleID.isEmpty }

    public var label: String {
        let app = appName.isEmpty ? "音声入力" : appName
        switch method {
        case .tap: return "\(app)（\(extraKeys.isEmpty ? key.displayString + " を1回押す" : KeySequence.display(keysToSend) + " を順に送る")）"
        case .hold: return "\(app)（押している間 \(key.displayString)）"
        case .activateApp: return "\(app) を前面に / 起動"
        case .systemDictation: return "macOS の音声入力"
        }
    }

    // MARK: プリセット（設定画面の「音声入力を呼び出す」メニュー）

    public struct Preset: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let detail: String
        public let config: VoiceInputConfig
    }

    public static let presets: [Preset] = [
        Preset(id: "typeless-fn-hold", title: "Typeless（Fn 押しっぱなし）",
               detail: "トリガーを押している間だけ Fn を押し続けます。Typeless の既定（Fn）のまま使えます。",
               config: VoiceApp.typeless.defaultConfig),
        Preset(id: "typeless-fn-tap", title: "Typeless（Fn トグル）",
               detail: "トリガーを押すたびに Fn を1回押します。Typeless 側を押すたびに切り替える設定にしているとき。",
               config: VoiceInputConfig(appName: "Typeless", method: .tap, app: .typeless)),
        Preset(id: "superwhisper-toggle", title: "Superwhisper（⌥Space トグル）",
               detail: "トリガーを押すたびに ⌥Space を送ります。Superwhisper 側の録音キーを変えている場合は、送るキーを合わせてください。",
               config: VoiceApp.superwhisper.defaultConfig),
        Preset(id: "aqua-fn-hold", title: "Aqua Voice（Fn 押しっぱなし）",
               detail: "トリガーを押している間だけ Fn を押し続けます。Aqua Voice の既定（Fn）のまま使えます。",
               config: VoiceInputConfig(method: .hold)),
        Preset(id: "aqua-fn-tap", title: "Aqua Voice（Fn トグル）",
               detail: "トリガーを押すたびに Fn を1回押します。Aqua Voice 側をトグル式にしているとき。",
               config: VoiceInputConfig(method: .tap)),
        Preset(id: "aqua-combo", title: "Aqua Voice（任意のショートカット）",
               detail: "Aqua Voice の設定で起動キーを ⌃⌥Space などに変えている場合、同じキーを送ります。",
               config: VoiceInputConfig(method: .tap, key: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.control | KeyCombo.option))),
        Preset(id: "aqua-activate", title: "Aqua Voice を前面に / 起動",
               detail: "キーは送らず、Aqua Voice のウィンドウを前面に出します（起動していなければ起動）。",
               config: VoiceInputConfig(method: .activateApp)),
        Preset(id: "mac-dictation", title: "macOS の音声入力（Control 2回）",
               detail: "システム設定 › キーボード › 音声入力 のショートカットを「Control キーを2回押す」にしてください。",
               config: VoiceInputConfig(appName: "", method: .systemDictation, launchIfNeeded: false)),
        Preset(id: "other-app", title: "任意のアプリ（任意のキー）",
               detail: "音声入力アプリなどの名前と、そのアプリに設定したキーを指定します（キーを送るだけの用途にも使えます）。",
               config: VoiceInputConfig(appName: "", method: .tap, key: KeyCombo(keyCode: KeyCode.rightOption), launchIfNeeded: false)),
    ]
}

// MARK: - URL を開く操作の検証

/// URL を開くアプリ。Bundle ID（無ければ場所）と、インストール先（.app の場所）の両方で見分ける。
public struct URLHandlerRef: Hashable, Sendable {
    /// Bundle ID（無ければ場所）
    public var handler: String
    /// .app の場所（絶対パス）
    public var path: String
    public init(handler: String, path: String) {
        self.handler = handler
        self.path = path
    }
}

/// 独自スキームの許可。確認したときに開くアプリ（Bundle ID とインストール先の両方）と結び付ける。
public struct URLSchemeApproval: Codable, Hashable, Sendable {
    /// 小文字のスキーム（例: obsidian）
    public var scheme: String
    /// 確認したときに開くアプリ（Bundle ID、無ければ場所）
    public var handler: String
    /// 確認したときに開くアプリのインストール先（.app の場所）。
    /// 場所を記録する前の形式の許可には無く、空になる（空の許可は使わない。確認して許可し直す）。
    public var path: String

    public init(scheme: String, handler: String, path: String) {
        self.scheme = scheme.lowercased()
        self.handler = handler
        self.path = path
    }

    public init(scheme: String, app: URLHandlerRef) {
        self.init(scheme: scheme, handler: app.handler, path: app.path)
    }

    private enum CodingKeys: String, CodingKey { case scheme, handler, path }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(scheme: try c.decode(String.self, forKey: .scheme), handler: try c.decode(String.self, forKey: .handler),
                  path: try c.decodeIfPresent(String.self, forKey: .path) ?? "")
    }

    /// 確認したアプリ（Bundle ID もインストール先も記録済み）か。場所の無い古い許可は使えない。
    public var isUsable: Bool { !handler.isEmpty && !path.isEmpty }

    /// 確認したときのアプリと同じか（Bundle ID もインストール先も同じ）。
    public func matches(_ app: URLHandlerRef) -> Bool {
        isUsable && handler == app.handler && path == app.path
    }
}

/// 「URL を開く」で開いてよい URL か。
///
/// ファイル（file:）・スクリプト（javascript: など）・共有フォルダのマウント（smb: など）・リモート接続は開かない。
/// ショートカット1つで、ローカルのプログラムやスクリプトが実行されないようにするため。
public enum URLActionPolicy {
    public static let maxLength = 2048
    /// 開かないスキーム
    public static let blockedSchemes: Set<String> = [
        "file", "javascript", "vbscript", "data", "about", "blob", "applescript",
        "smb", "afp", "nfs", "cifs", "ftp", "ftps", "sftp", "vnc", "ssh", "telnet", "rdp",
        "x-man-page", "help", "ms-msdt", "search-ms", "itms-services",
    ]

    public enum Rejection: Error, Equatable, Sendable {
        case empty, tooLong, invalidCharacters, noScheme, blockedScheme(String), missingHost, notApproved(String), handlerChanged(String)

        public var message: String {
            switch self {
            case .empty: return "URL を入力してください"
            case .tooLong: return "URL が長すぎます（\(URLActionPolicy.maxLength) 文字まで）"
            case .invalidCharacters: return "空白や制御文字を含む URL は開けません"
            case .noScheme: return "https:// などのスキームから始まる URL を入力してください"
            case .blockedScheme(let s): return "安全のため \(s): の URL は開けません（ファイル・スクリプト・共有フォルダ・リモート接続）"
            case .missingHost: return "ホスト名がありません（例: https://example.com）"
            case .notApproved(let s): return "\(s): は未許可のスキームです。編集画面で開くアプリを確認して「このスキームを許可」を押してください"
            case .handlerChanged(let s): return "\(s): を開くアプリ（または、そのインストール先）が、許可したときと変わりました。編集画面で確認して許可し直してください"
            }
        }
    }

    public static func validate(_ raw: String) -> Result<URL, Rejection> {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return .failure(.empty) }
        guard s.count <= maxLength else { return .failure(.tooLong) }
        guard !s.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            return .failure(.invalidCharacters)
        }
        guard let colon = s.firstIndex(of: ":") else { return .failure(.noScheme) }
        let scheme = s[..<colon].lowercased()
        guard let first = scheme.unicodeScalars.first, CharacterSet.lowercaseLetters.contains(first), first.isASCII,
              scheme.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "+-.".unicodeScalars.contains($0)) })
        else { return .failure(.noScheme) }
        guard !blockedSchemes.contains(scheme) else { return .failure(.blockedScheme(scheme)) }
        guard let url = URL(string: s), url.scheme?.lowercased() == scheme else { return .failure(.noScheme) }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return .failure(.missingHost) }
        }
        return .success(url)
    }

    /// 暗号化されない http: か（開けるが、設定画面で注意を出す）。
    public static func isInsecure(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http:")
    }

    /// 通常の Web URL（http / https）。これ以外（アプリの URL スキーム・mailto: など）は、
    /// 開くアプリを確認したうえでユーザーがスキームを許可したときだけ開く（アプリ固有の動作は文字列検査では保証できないため）。
    public static let webSchemes: Set<String> = ["http", "https"]

    /// URL のスキーム（小文字）。形式が正しくなければ nil。
    public static func scheme(of raw: String) -> String? {
        guard case .success(let url) = validate(raw) else { return nil }
        return url.scheme?.lowercased()
    }

    /// 開いてよいか: 形式が正しく、Web URL か、許可済みのスキーム。
    /// currentHandler（今そのスキームを開くアプリ）を渡すと、許可したときのアプリと同じ（Bundle ID もインストール先も同じ）
    /// かも確かめる。nil なら許可の有無だけを見る（登録時。実行時は必ず渡し、確かめたそのアプリを指定して開く）。
    /// インストール先を記録していない古い許可は、許可が無いものとして扱う。
    public static func check(_ raw: String, approvals: [URLSchemeApproval], currentHandler: URLHandlerRef? = nil) -> Result<URL, Rejection> {
        switch validate(raw) {
        case .failure(let r): return .failure(r)
        case .success(let url):
            let scheme = url.scheme?.lowercased() ?? ""
            if webSchemes.contains(scheme) { return .success(url) }
            guard let approval = approvals.first(where: { $0.scheme == scheme && $0.isUsable }) else { return .failure(.notApproved(scheme)) }
            if let currentHandler, !approval.matches(currentHandler) { return .failure(.handlerChanged(scheme)) }
            return .success(url)
        }
    }
}

// MARK: - ショートカットの問題点

/// 設定画面に出す、割り当てごとの問題。error は登録しない（実行しない）、warning は登録するが注意を出す。
public struct ShortcutIssue: Hashable, Sendable {
    /// error は登録しない、warning は注意、info は優しいヒント（v0.4: 他アプリとの被りなど）
    public enum Level: Sendable { case error, warning, info }
    public let level: Level
    public let message: String
    public init(_ level: Level, _ message: String) {
        self.level = level
        self.message = message
    }
}

public extension ShortcutValidator {
    /// トリガーとして録音したキーを受け付けるか。受け付けないなら理由を返す。
    static func triggerRejection(_ combo: KeyCombo) -> String? {
        if isReserved(combo) { return "⌘V は手動の貼り付け用に予約されています。別のキーを押してください" }
        if combo.isModifierKeyOnly { return "修飾キーだけ（Fn・⌘ など）はトリガーにできません。⇧＋テンキーなど、ほかのキーと組み合わせてください" }
        return nil
    }

    /// 送出するキーとして録音したキーを受け付けるか。
    static func sendRejection(_ combo: KeyCombo) -> String? {
        if isReserved(combo) { return "⌘V は送れません（手動の貼り付けとパネルの「選んだら即ペースト」用に予約）" }
        return nil
    }

    /// 割り当て1件ずつの問題（重複・予約・再発火・未設定・危険な URL・削除済みのスニペットなど）。
    /// snippetIDs を渡すと、スニペットをコピーするルールの参照先があるかも確かめる（無ければ実行しない。v0.3 レビュー 軽微9）。
    static func issues(for b: ShortcutBinding, in settings: AppSettings, snippetIDs: Set<UUID>? = nil) -> [ShortcutIssue] {
        var out: [ShortcutIssue] = []
        if isReserved(b.combo) {
            out.append(.init(.error, "⌘V は手動の貼り付け用に予約されているため使えません"))
        } else if b.combo.isModifierKeyOnly {
            out.append(.init(.error, "修飾キーだけはトリガーにできません"))
        } else if b.enabled, syntheticConflicts(bindings: settings.bindings, dictation: settings.dictationTrigger,
                                                commandKanaSwitch: settings.commandKanaSwitch).contains(b.id) {
            out.append(.init(.error, syntheticConflictMessage(for: b, in: settings)))
        }
        if b.enabled, let ids = conflicts(in: settings.bindings)[b.combo], ids.count > 1 {
            out.append(ids.first == b.id
                       ? .init(.warning, "同じキーの割り当てがほかにもあります（これが有効）")
                       : .init(.error, "同じキーの割り当てが上にあるため無効です"))
        }
        if !b.combo.isSafeWithoutModifiers {
            out.append(.init(.warning, b.combo.isKeypad
                             ? "修飾キーなしのテンキーは数字入力ができなくなります（専用テンキーなら問題ありません）"
                             : "修飾キーなしの文字キーは入力を妨げます"))
        }
        switch b.action {
        case .sendKeys(let c):
            if let r = sendRejection(c) { out.append(.init(.error, r)) }
            if c == b.combo { out.append(.init(.error, "トリガーと同じキーは送れません（繰り返し発火するため）")) }
        case .sendKeySequence(let keys):
            out += KeySequence.issues(keys, trigger: b.combo)
        case .voiceInput(let v):
            if v.sendsKey, let r = sendRejection(v.key) { out.append(.init(.error, r)) }
            if v.sendsKey, v.key == b.combo { out.append(.init(.error, "トリガーと同じキーは送れません（繰り返し発火するため）")) }
            if v.method == .tap, !v.extraKeys.isEmpty {
                out += KeySequence.issues([v.key] + v.extraKeys, trigger: b.combo).filter { !($0.level == .error && $0.message.contains("トリガーと同じ") && v.key == b.combo) }
            }
            if v.method == .hold, !v.extraKeys.isEmpty {
                out.append(.init(.info, "ホールドでは 1 つ目のキーだけを押し続けます（2 つ目以降はトグルのときに順番に送ります）"))
            }
            if v.method == .activateApp, !v.hasApp { out.append(.init(.error, "アプリ名か Bundle ID を指定してください")) }
        case .openSnippetFolder(let id):
            if !settings.snippetFolders.contains(where: { $0.id == id }) {
                out.append(.init(.error, "対象のスニペットフォルダが削除されているため実行しません（別のフォルダを選んでください）"))
            }
        case .openURL(let u):
            switch URLActionPolicy.check(u, approvals: settings.urlSchemeApprovals) {
            case .failure(let r): out.append(.init(.error, r.message))
            case .success: if URLActionPolicy.isInsecure(u) { out.append(.init(.warning, "http: は暗号化されません。https: を推奨します")) }
            }
        case .activateApp(let id, let name, let path):
            if id.isEmpty && name.trimmingCharacters(in: .whitespaces).isEmpty && path.isEmpty {
                out.append(.init(.error, "アプリを選ぶか、Bundle ID / アプリ名を入力してください"))
            }
        case .expandSnippet(let id):
            if let snippetIDs, !snippetIDs.contains(id) {
                out.append(.init(.error, "対象のスニペットが削除されているため実行しません（別のスニペットを選んでください）"))
            }
        case .cycleApps(let cfg):
            out += cycleIssues(cfg)
        case .copy, .paste, .cut:
            // ペーストのトリガーが ⌘V なら上の予約キーのエラーになる。コピー・カットも、送るキーと同じトリガーは繰り返し発火する
            if let c = b.action.editCombo, c == b.combo, !isReserved(c) {
                out.append(.init(.error, "トリガーと同じキー（\(c.displayString)）は送れません（繰り返し発火するため）"))
            }
        default: break
        }
        // アプリの範囲（v0.4）
        switch b.scope.mode {
        case .all: break
        case .exclude:
            if b.scope.apps.isEmpty { out.append(.init(.info, "除外するアプリが未指定です（すべてのアプリで有効のまま）")) }
        case .only:
            if b.scope.apps.isEmpty { out.append(.init(.error, "有効にするアプリを1つ以上選んでください（今はどのアプリでも動きません）")) }
        }
        // 他アプリ・macOS 標準との被り（単押しのときだけ。ダブルタップ・長押しなら単押しはそのアプリへ届く）
        if b.trigger == .single, b.scope.mode != .only, !isReserved(b.combo), let hint = ConflictHints.message(for: b.combo) {
            out.append(.init(.info, hint))
        }
        return out
    }

    /// アプリの巡回の設定の問題（2〜8 個・アプリを特定できること）。
    static func cycleIssues(_ cfg: CycleAppsConfig) -> [ShortcutIssue] {
        var out: [ShortcutIssue] = []
        if cfg.apps.count < CycleAppsConfig.minApps {
            out.append(.init(.error, "巡回するアプリを \(CycleAppsConfig.minApps) 個以上登録してください（今は \(cfg.apps.count) 個）"))
        }
        if cfg.apps.count > CycleAppsConfig.maxApps {
            out.append(.init(.error, "巡回できるアプリは \(CycleAppsConfig.maxApps) 個までです（今は \(cfg.apps.count) 個）"))
        }
        if cfg.apps.contains(where: { !$0.isIdentified }) {
            out.append(.init(.error, "名前も Bundle ID も無いアプリがあります。選び直してください"))
        }
        return out
    }

    /// 合成キーとの衝突の理由。どのルールが送るキーかを具体的に示す。
    /// 送る側のルールが別の理由で実行できなくても、再発火を防ぐため（送る側を直したときに輪にならないよう）無効のままにする。
    static func syntheticConflictMessage(for b: ShortcutBinding, in settings: AppSettings) -> String {
        if let sender = settings.bindings.first(where: { $0.id != b.id && isEligibleSender($0, in: settings.bindings) && $0.action.refireCombos.contains(b.combo) }) {
            // 送る側も合成キーとの衝突で無効か（isRunnable は使わない。送り合う輪で再帰しないように）
            let runnable = !syntheticConflicts(bindings: settings.bindings, dictation: settings.dictationTrigger,
                                               commandKanaSwitch: settings.commandKanaSwitch).contains(sender.id)
            return "ルール「\(sender.combo.displayString)：\(sender.action.label())」が送る \(b.combo.displayString) と同じため無効です"
                + (runnable ? "（送ったキーで繰り返し発火するのを防ぐため）"
                            : "。そのルールは今は実行できませんが、直したときに繰り返し発火しないよう無効にしています。どちらかのキーを変えてください")
        }
        if case .combo(let c) = settings.dictationTrigger, c == b.combo {
            return "音声入力（v0.1 の割り当て）で送る \(b.combo.displayString) と同じため無効です"
        }
        if settings.commandKanaSwitch, b.combo == KeyCombo(keyCode: KeyCode.jisEisu) || b.combo == KeyCombo(keyCode: KeyCode.jisKana) {
            return "⌘ 空打ちで送る英数/かなと同じため無効です"
        }
        return "Work Keying が送るキー（音声入力・ショートカット送出・英数/かな）と同じため無効です"
    }

    /// 実行してよい（error の無い）割り当てか。
    static func isRunnable(_ b: ShortcutBinding, in settings: AppSettings, snippetIDs: Set<UUID>? = nil) -> Bool {
        b.enabled && !issues(for: b, in: settings, snippetIDs: snippetIDs).contains { $0.level == .error }
    }
}

// MARK: - テンプレート

/// 設定画面の「テンプレートから追加」。既存の割り当てと同じキーのものは追加しない。
public struct ShortcutTemplate: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let make: @Sendable () -> [ShortcutBinding]

    public static let all: [ShortcutTemplate] = [
        ShortcutTemplate(id: "flow-lite-84", title: "Lofree Flow Lite 84 右端4キー",
                         detail: "⌥Space = パネル、Home = ターミナル、PgUp = Chrome、PgDn = 範囲スクショ、End = 音声入力",
                         make: { ShortcutBinding.flowLite84Preset() }),
        ShortcutTemplate(id: "numpad-shift", title: "外付けテンキー（⇧ + テンキー）",
                         detail: "⇧Num0 = パネル、⇧Num1 = 音声入力（Fn 押しっぱなし）、⇧Num2 = Chrome、⇧Num3 = 範囲スクショ、⇧Num+ = ⌘⇧4 を送る",
                         make: { ShortcutBinding.numpadPreset() }),
        ShortcutTemplate(id: "voice-f13", title: "音声入力（F13 押しっぱなし・Typeless）",
                         detail: "F13 を押している間 Fn を押し続けて、Typeless で音声入力します（アプリは編集画面で変えられます）",
                         make: { [ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .voiceInput(VoiceApp.typeless.defaultConfig))] }),
        ShortcutTemplate(id: "cycle-browsers", title: "アプリ巡回（F14 で Safari・メモ・ターミナル）",
                         detail: "F14 を押すたびに Safari → メモ → ターミナル を順番に前面へ（上部中央にアイコンの HUD）",
                         make: { [ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .cycleApps(CycleAppsConfig(apps: [
                             CycleApp(bundleID: "com.apple.Safari", name: "Safari"),
                             CycleApp(bundleID: "com.apple.Notes", name: "Notes"),
                             CycleApp(bundleID: "com.apple.Terminal", name: "Terminal"),
                         ])))] }),
        ShortcutTemplate(id: "previous-app-f15", title: "前のアプリに戻る（F15）",
                         detail: "F15 を押すたびに、直前に使っていたアプリと今のアプリを行き来します（⌘Tab を1回押して離すのと同じ）",
                         make: { [ShortcutBinding(combo: KeyCombo(keyCode: 0x71), action: .previousApp)] }),
    ]

    /// テンプレートを既存の割り当ての後ろに足す。同じキーの割り当てが既にあるものは足さない。足した件数を返す。
    public static func append(_ template: [ShortcutBinding], to bindings: inout [ShortcutBinding]) -> Int {
        var used = Set(bindings.map(\.combo))
        var added = 0
        for b in template where !used.contains(b.combo) {
            bindings.append(ShortcutBinding(combo: b.combo, action: b.action, enabled: b.enabled))
            used.insert(b.combo)
            added += 1
        }
        return added
    }
}

public extension ShortcutBinding {
    /// 外付けテンキー向けの見本（⇧ + テンキー）。
    static func numpadPreset() -> [ShortcutBinding] {
        let sh = KeyCombo.shift
        return [
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad0, modifiers: sh), action: .showPanel),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad1, modifiers: sh), action: .voiceInput(VoiceInputConfig(method: .hold))),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad2, modifiers: sh), action: .activateApp(bundleID: "com.google.Chrome", name: "Google Chrome")),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad3, modifiers: sh), action: .screenshotToClipboard),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypadPlus, modifiers: sh),
                            action: .sendKeys(KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd | KeyCombo.shift))),
        ]
    }
}

// MARK: - 押し続けているキーの管理（ホールド式の音声入力）

/// どの割り当てがどのキーを押し続けているかを記録する。キーは仮想キーコードで見分ける（修飾キーの違いは別のキーにしない）。
///
/// - 同じ組み合わせ（Fn など）を複数の割り当てが押していても、最後の1つが離されるまで key-up を送らない
/// - 同じキーコードを別の修飾キーで押し続けること（⌃Space と ⌥Space など）は受け付けない
///   （一方を離したときの Space の key-up が、もう一方のホールドを途中で終わらせるため）
/// - 押し続けているキーコードへの1回押し（key-down + key-up）は止める（`blocksSingleSend`）
/// - key-up を送れなかったキーは覚えておき、再試行する
public struct HoldLedger: Sendable {
    /// 押し始めの結果
    public enum Press: Equatable, Sendable {
        /// このキーの最初の押し手。key-down を送る
        case sendDown
        /// 同じ組み合わせをほかの割り当てが既に押している。key-down は送らない（一緒に押している扱い）
        case shared
        /// 同じキーコードを別の修飾キーで押し続けている。押さない（押している組み合わせを返す）
        case conflict(KeyCombo)
    }

    /// キーコードごとの、押している組み合わせと押し手
    private var holders: [UInt32: (combo: KeyCombo, owners: Set<UUID>)] = [:]
    /// key-up を送れなかった（再試行が要る）キー
    public private(set) var pendingUps: Set<KeyCombo> = []

    public init() {}

    /// owner が key を押し始める（同じ割り当てが別のキーを押していたら、呼び出し側が先に release を呼ぶ）。
    public mutating func press(owner: UUID, key: KeyCombo) -> Press {
        if let held = holders[key.keyCode] {
            guard held.combo == key else { return .conflict(held.combo) }
            holders[key.keyCode]?.owners.insert(owner)
            return .shared
        }
        holders[key.keyCode] = (key, [owner])
        // 押し直したので、同じキーコードの送れなかった key-up は不要（後から送ると、このホールドを終わらせてしまう）
        pendingUps = pendingUps.filter { $0.keyCode != key.keyCode }
        return .sendDown
    }

    /// owner が押しているキーを離す。key-up を送るべきキー（最後の1つだったとき）を返す。
    public mutating func release(owner: UUID) -> KeyCombo? {
        guard let (code, held) = holders.first(where: { $0.value.owners.contains(owner) }) else { return nil }
        if held.owners.count > 1 {
            holders[code]?.owners.remove(owner)
            return nil
        }
        holders[code] = nil
        return held.combo
    }

    /// すべて離す。key-up を送るべきキーを返す。
    public mutating func releaseAll() -> [KeyCombo] {
        let keys = holders.values.map(\.combo)
        holders.removeAll()
        return keys
    }

    /// owner がキーを押しているか。
    public func isHolding(_ owner: UUID) -> Bool { holders.values.contains { $0.owners.contains(owner) } }
    /// 押されているキー
    public var heldKeys: Set<KeyCombo> { Set(holders.values.map(\.combo)) }

    /// 1回押しの送出を止めるべきか: 同じキーを押し続けている間に送ると、その key-up でホールドが途中で終わる。
    /// 修飾キーを足した組み合わせでも、押し続けているキーと同じキーコードなら止める。
    /// 単発の送出・音声入力のトグル・Control 2回・英数/かな のどれも、送る直前にこれで確かめる。
    public func blocksSingleSend(of key: KeyCombo) -> Bool { holders[key.keyCode] != nil }

    public static func blocksSingleSend(of key: KeyCombo, held: Set<KeyCombo>) -> Bool {
        held.contains { $0.keyCode == key.keyCode }
    }

    /// key-up を送れなかった。後で再試行する（同じキーコードを押し直していたら不要）。
    public mutating func upFailed(_ key: KeyCombo) { if holders[key.keyCode] == nil { pendingUps.insert(key) } }
    /// 再試行で key-up を送れた。
    public mutating func upSucceeded(_ key: KeyCombo) { pendingUps.remove(key) }
}

public extension KeyCombo {
    /// 「Control キーを2回押す」（macOS の音声入力）で送るキー。左 Control の単独押し。
    static let doubleControlKey = KeyCombo(keyCode: KeyCode.control)
}

// MARK: - アプリのバンドルの実体の確認（v0.4 第3回レビュー 中4）

/// `.app` という名前のフォルダが、アプリのバンドルの実体かを確かめる。`Contents/Info.plist` があるだけでは認めない
/// （Info.plist がフォルダ・空のファイル・壊れた property list・実行ファイルの指定が無いものは、アプリとして扱わない）。
///
/// 1. リンクをたどった先がフォルダ
/// 2. `Contents/Info.plist` が通常のファイル（リンク・フォルダは不可）で、大きさが上限以内
/// 3. その内容が property list の辞書で、`CFBundleExecutable` がファイル名（空でなく、`/` を含まない）
/// 4. `Contents/MacOS/<CFBundleExecutable>` がファイルとしてある
public enum AppBundleCheck {
    /// Info.plist として読む大きさの上限（これより大きいものは読まずにアプリとして扱わない）
    public static let maxInfoPlistBytes = 4 * 1024 * 1024

    /// Info.plist の内容から、実行ファイルの名前を取り出す（アプリの Info.plist として読めないときは nil）。
    public static func executableName(infoPlist data: Data) -> String? {
        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let info = obj as? [String: Any],
              let name = info["CFBundleExecutable"] as? String
        else { return nil }
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        return name
    }

    public static func isApplicationBundle(at url: URL) -> Bool {
        let fm = FileManager.default
        let root = url.resolvingSymlinksInPath()
        func type(_ u: URL) -> FileAttributeType? { (try? fm.attributesOfItem(atPath: u.path))?[.type] as? FileAttributeType }
        guard type(root) == .typeDirectory else { return false }
        // attributesOfItem は最後のリンクをたどらない（Info.plist がリンク・フォルダなら通常のファイルではない）
        let plist = root.appendingPathComponent("Contents/Info.plist")
        guard let attrs = try? fm.attributesOfItem(atPath: plist.path), attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue, size > 0, size <= maxInfoPlistBytes,
              let data = try? Data(contentsOf: plist), let exe = executableName(infoPlist: data)
        else { return false }
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: root.appendingPathComponent("Contents/MacOS").appendingPathComponent(exe).path, isDirectory: &isDir)
            && !isDir.boolValue
    }
}

// MARK: - 起動するアプリの解決

/// 「アプリを起動 / 前面に」の対象を、指定どおりのアプリに解決する。
///
/// - Bundle ID があれば、その ID のアプリだけを使う（選んだ場所 → Launch Services → 名前で探した場所。
///   どの候補も、ID を読めて一致するものだけ。ID を読めない候補は使わない）
/// - Bundle ID が無ければ、選んだ場所 → 名前で探した場所
/// - 起動した後は `launchMatches` で、起動したアプリが解決した場所・ID のものかを確かめる
public struct AppResolver {
    public var lookupBundleID: (String) -> URL?
    public var bundleIDAt: (URL) -> String?
    public var exists: (URL) -> Bool
    public var searchDirectories: [URL]
    /// アプリのバンドルの実体か（AppBundleCheck.isApplicationBundle。中身のない .app・Info.plist がアプリのものでない .app を使わない）
    public var isBundle: (URL) -> Bool

    public init(lookupBundleID: @escaping (String) -> URL?, bundleIDAt: @escaping (URL) -> String?,
                exists: @escaping (URL) -> Bool, searchDirectories: [URL], isBundle: @escaping (URL) -> Bool = { _ in true }) {
        self.lookupBundleID = lookupBundleID
        self.bundleIDAt = bundleIDAt
        self.exists = exists
        self.searchDirectories = searchDirectories
        self.isBundle = isBundle
    }

    /// 使ってよい候補か: 拡張子が .app（リンク先も）で、バンドルの実体であること（v0.4 第2回レビュー 中6。名前で探した候補にも掛ける）。
    /// 実体かどうかは Info.plist の中身まで確かめる（v0.4 第3回レビュー 中4。AppBundleCheck）
    func usable(_ u: URL) -> Bool { Self.isAppBundle(u) && exists(u) && isBundle(u) }

    /// アプリのバンドル（拡張子 .app）か。設定ファイルから読んだ場所が、アプリ以外（.bundle など）を指していても使わない
    /// （v0.4 レビュー 中6）。リンクをたどった先も .app であること。
    public static func isAppBundle(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "app" && url.resolvingSymlinksInPath().pathExtension.lowercased() == "app"
    }

    public func resolve(bundleID: String, name: String, path: String) -> URL? {
        let id = bundleID.trimmingCharacters(in: .whitespaces)
        var candidates: [URL] = []
        if !path.isEmpty { candidates.append(URL(fileURLWithPath: path)) }
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty, !n.contains("/") {
            let file = n.hasSuffix(".app") ? n : n + ".app"
            candidates += searchDirectories.map { $0.appendingPathComponent(file) }
        }
        if !id.isEmpty {
            // 選んだ場所が今もあり ID も一致するなら、それを最優先（同じ ID の別コピーより優先）
            if !path.isEmpty, let picked = candidates.first, usable(picked), bundleIDAt(picked) == id { return picked }
            // Launch Services の候補も、ID を読めて一致するときだけ使う
            if let u = lookupBundleID(id), usable(u), bundleIDAt(u) == id { return u }
            return candidates.first { usable($0) && bundleIDAt($0) == id }
        }
        return candidates.first { usable($0) }
    }

    /// 選んだ場所を使うか（起動中のアプリを探すときも、この場所のものを優先する）。
    public func prefersPickedPath(bundleID: String, path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let u = URL(fileURLWithPath: path)
        guard usable(u) else { return false }
        let id = bundleID.trimmingCharacters(in: .whitespaces)
        return exists(u) && (id.isEmpty || bundleIDAt(u) == id)
    }

    /// 同じ場所か。リンクをたどり、`.`・`..`・末尾の `/` の違いを除いた場所が同じか、
    /// 両方が実在して同じ実体（同じボリュームの同じディレクトリ）を指すとき（Safari のように、
    /// リンク経由の場所と実体の場所の2通りで表されるアプリを別物として扱わない）。
    public static func samePlace(_ a: URL, _ b: URL) -> Bool {
        if a.resolvingSymlinksInPath().standardizedFileURL.path == b.resolvingSymlinksInPath().standardizedFileURL.path { return true }
        var sa = stat(), sb = stat()
        return stat(a.path, &sa) == 0 && stat(b.path, &sb) == 0 && sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino
    }

    /// 起動（または URL を渡）した結果のアプリが、指定したものか。
    /// 場所が同じで、Bundle ID を指定したときは ID も同じこと。起動したアプリの場所・ID が分からなければ false。
    public static func launchMatches(requested: URL, bundleID: String, launchedURL: URL?, launchedBundleID: String?) -> Bool {
        guard let launchedURL, samePlace(requested, launchedURL) else { return false }
        let id = bundleID.trimmingCharacters(in: .whitespaces)
        return id.isEmpty || launchedBundleID == id
    }
}
