import Foundation

// MARK: - アプリの巡回（v0.4: ループ前面切替）

/// 巡回するアプリ1つ（「アプリを起動 / 前面に」と同じく、Bundle ID・アプリ名・選んだ場所で特定する）。
public struct CycleApp: Codable, Hashable, Sendable {
    public var bundleID: String
    public var name: String
    /// 選んだ `.app` の場所（設定の書き出しには含めない）
    public var path: String

    public init(bundleID: String, name: String, path: String = "") {
        self.bundleID = bundleID
        self.name = name
        self.path = path
    }

    private enum CodingKeys: String, CodingKey { case bundleID, name, path }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bundleID, forKey: .bundleID)
        try c.encode(name, forKey: .name)
        if !path.isEmpty { try c.encode(path, forKey: .path) }
    }

    /// アプリを特定する情報があるか
    public var isIdentified: Bool {
        !bundleID.trimmingCharacters(in: .whitespaces).isEmpty || !name.trimmingCharacters(in: .whitespaces).isEmpty || !path.isEmpty
    }

    public var displayName: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { return n }
        if !bundleID.isEmpty { return bundleID }
        return path.isEmpty ? "アプリ" : URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }
}

/// 「アプリをループ切替」の設定。
public struct CycleAppsConfig: Codable, Hashable, Sendable {
    public static let minApps = 2
    public static let maxApps = 8

    public var apps: [CycleApp]
    /// 起動していないアプリも起動して巡回する（false なら起動中のアプリだけを巡回する）
    public var launchIfNeeded: Bool
    /// 画面上側中央にアイコンの HUD を出す
    public var showHUD: Bool

    public init(apps: [CycleApp] = [], launchIfNeeded: Bool = true, showHUD: Bool = true) {
        self.apps = apps
        self.launchIfNeeded = launchIfNeeded
        self.showHUD = showHUD
    }

    private enum CodingKeys: String, CodingKey { case apps, launchIfNeeded, showHUD }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        apps = try c.decodeIfPresent([CycleApp].self, forKey: .apps) ?? []
        launchIfNeeded = try c.decodeIfPresent(Bool.self, forKey: .launchIfNeeded) ?? true
        showHUD = try c.decodeIfPresent(Bool.self, forKey: .showHUD) ?? true
    }

    public var label: String {
        guard !apps.isEmpty else { return "アプリを巡回（未設定）" }
        let names = apps.prefix(3).map(\.displayName).joined(separator: " → ")
        return "巡回: \(names)\(apps.count > 3 ? " → …" : "")"
    }

    /// 並び替え（UI の上下移動）。範囲外は何もしない。
    public mutating func move(from: Int, to: Int) {
        guard apps.indices.contains(from), apps.indices.contains(to), from != to else { return }
        let a = apps.remove(at: from)
        apps.insert(a, at: to)
    }

    /// 追加。上限・同じアプリ（Bundle ID か場所が同じ）は足さない。足したら true。
    @discardableResult
    public mutating func add(_ app: CycleApp) -> Bool {
        guard apps.count < Self.maxApps, app.isIdentified else { return false }
        let dup = apps.contains { a in
            (!a.bundleID.isEmpty && a.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame)
                || (!a.path.isEmpty && a.path == app.path)
        }
        guard !dup else { return false }
        apps.append(app)
        return true
    }
}

/// 前面のアプリ（判定に使う情報）。
public struct FrontmostApp: Equatable, Sendable {
    public var bundleID: String?
    public var path: String?
    public var name: String?
    public init(bundleID: String?, path: String? = nil, name: String? = nil) {
        self.bundleID = bundleID
        self.path = path
        self.name = name
    }
}

/// 巡回の順番を決める（純粋なロジック）。
///
/// - 前面のアプリが一覧にあれば、その次（末尾の次は先頭）。一覧になければ先頭から
/// - 使えないアプリ（起動中のみ巡回で、起動していない・見つからない）は飛ばす
/// - 使えるアプリが1つも無ければ nil
public enum AppCycler {
    /// 前面のアプリが一覧の何番目か。選んだ場所があれば場所で（同じ Bundle ID の別のコピーは別のアプリ。v0.4 レビュー 中6）、
    /// 無ければ Bundle ID、それも無ければ名前で比べる。
    /// resolved を渡すと（実行時に解決したアプリの場所。v0.4 第2回レビュー 中6）、選んだ場所の代わりにそれで比べる
    /// （選んだ場所から移動していて Bundle ID で別の場所に解決したときも、実際に前面にするアプリと同じ基準で照合する）。
    public static func index(of front: FrontmostApp?, in apps: [CycleApp], resolved: [URL?]? = nil) -> Int? {
        guard let front else { return nil }
        return apps.indices.first { i in
            let a = apps[i]
            if let resolved, resolved.indices.contains(i), let r = resolved[i], let p = front.path {
                return r.resolvingSymlinksInPath().standardizedFileURL.path == URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path
            }
            if !a.path.isEmpty, let p = front.path {
                return URL(fileURLWithPath: a.path).resolvingSymlinksInPath().standardizedFileURL.path
                    == URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path
            }
            let id = a.bundleID.trimmingCharacters(in: .whitespaces)
            if !id.isEmpty { return front.bundleID.map { $0.caseInsensitiveCompare(id) == .orderedSame } ?? false }
            let n = a.name.trimmingCharacters(in: .whitespaces)
            return !n.isEmpty && front.name == n
        }
    }

    /// 次に前面にするアプリの番号。current は今の位置（一覧に無ければ nil）。
    public static func next(count: Int, current: Int?, available: (Int) -> Bool) -> Int? {
        guard count > 0 else { return nil }
        let start = current.map { ($0 + 1) % count } ?? 0
        for step in 0..<count {
            let i = (start + step) % count
            if i == current { continue } // 今のアプリへ「切り替え」はしない
            if available(i) { return i }
        }
        return nil
    }
}

/// 巡回先を前面にする方法（v0.4 レビュー 中7）。起動中なら前面に、起動していなければ「自動で起動」のときだけ起動する
/// （判定の後にアプリが終了しても、「起動中のみ巡回」なら起動しない）。
public enum CycleActivation: Equatable, Sendable {
    case activateRunning
    case launch
    case skipNotRunning

    public static func decide(isRunning: Bool, launchIfNeeded: Bool) -> CycleActivation {
        if isRunning { return .activateRunning }
        return launchIfNeeded ? .launch : .skipNotRunning
    }
}

/// 連続して押している間の巡回の位置（前面化は非同期で、すぐ押し直すと前面のアプリがまだ変わっていないため、
/// 直前に切り替えた位置を基準にする）。
public struct CycleSession: Sendable {
    /// 直前の切り替えからこの時間内なら、前面のアプリではなく直前の位置を基準にする（HUD を出している間）
    public static let window: TimeInterval = 1.2

    public private(set) var bindingID: UUID?
    public private(set) var index: Int?
    public private(set) var at: TimeInterval = 0

    public init() {}

    /// 基準にする今の位置。同じルールを window 内に押したなら直前の位置、そうでなければ前面のアプリの位置。
    public func current(bindingID id: UUID, frontIndex: Int?, now: TimeInterval) -> Int? {
        if id == bindingID, let index, now >= at, now - at <= Self.window { return index }
        return frontIndex
    }

    public mutating func record(bindingID id: UUID, index i: Int, now: TimeInterval) {
        bindingID = id
        index = i
        at = now
    }

    public mutating func reset() { self = CycleSession() }
}
