import Foundation

// MARK: - キー入力を止めるほかのアプリの検知・イベントタップの復旧（v0.6.1）
//
// Work Keying がキーに反応しなくなる、OS の仕組みによる原因は 3 つある（Chrome リモート デスクトップなどを開いているとき）。
//
// 1. 安全な入力（Secure Event Input）: パスワード欄などでアプリが有効にすると、ほかのアプリのイベントタップへキーが届かない
//    （ダブルタップ・長押し・カーソル速度・⌘ 空打ちが効かない）。OS の保護なので回避はできない。Chrome は PIN・パスワード欄を
//    使った後、別のアプリへ切り替えても解除しないことがある（前面にいないアプリが有効にしたまま＝残留）
// 2. グローバルホットキーの無効化（CGSSetGlobalHotKeyOperatingMode）: 仮想マシン・リモートデスクトップ・ゲーム配信のアプリが
//    キーボードを取り込むと、すべてのアプリの Carbon のホットキー（単押しのショートカット）が届かない。取り込みを優先する
//    （上書きしない）。OS は無効にしたアプリを教えないので、無効化が始まったときの前面のアプリを「可能性のあるアプリ」として示すだけにする
// 3. イベントタップの無効化: 応答が遅い・利用者の入力（安全な入力の切り替えなど）で OS がタップを止める。止めた通知のときに
//    すぐ再開しているが、安全な入力の間は再開が効かず、その後に通知が来ないまま止まり続けることがある
//
// 1・2 は検知してメニューバー・通知で知らせ、3 は定期的に確かめて動かし直す。

/// グローバルホットキーの動作モード（CGSGetGlobalHotKeyOperatingMode の値。非公開の API なので、意味が確かな値だけを使う）。
public enum GlobalHotKeyMode {
    /// 1 = すべて無効（CGSGlobalHotKeyDisable）、2 = アクセシビリティの操作以外を無効。
    /// ほかの値（0 = 有効・読めない・知らない値）は無効化とみなさない（誤って「止められている」と知らせない）。
    public static func isDisabled(_ mode: Int32?) -> Bool { mode == 1 || mode == 2 }
}

/// ある時点のキー入力の状態（OS から読んだ値）。
public struct InputHealthSample: Equatable, Sendable {
    /// 安全な入力が有効か（IsSecureEventInputEnabled）
    public var secureInput: Bool
    /// 安全な入力を有効にしているプロセス（IORegistry の kCGSSessionSecureInputPID。分からなければ nil）
    public var secureInputPID: Int32?
    /// グローバルホットキーの動作モード（読めなければ nil）
    public var hotKeyMode: Int32?
    /// 前面のアプリ
    public var frontPID: Int32?
    /// 今この利用者が画面の前で使っているか（このユーザーのセッションがコンソールにあり、画面がロックされていない）。
    /// false の間は判定しない（画面のロック中は loginwindow が安全な入力を持ち、ホットキーのモードも普段と違う値になる。
    /// v0.6.1 第1回レビュー 中4）
    public var observable: Bool

    public init(secureInput: Bool, secureInputPID: Int32? = nil, hotKeyMode: Int32? = nil, frontPID: Int32? = nil,
                observable: Bool = true) {
        self.secureInput = secureInput
        self.secureInputPID = secureInputPID
        self.hotKeyMode = hotKeyMode
        self.frontPID = frontPID
        self.observable = observable
    }
}

/// キー入力の状態（メニューバー・設定画面に出す）。
public enum InputHealthStatus: Equatable, Sendable {
    case ok
    /// 前面のアプリが安全な入力を使っている（パスワード欄など。普段どおりで、離れれば戻る）
    case secureInputInFront(pid: Int32?)
    /// 前面にいないアプリが安全な入力を有効にしたまま（そのアプリを終了・再起動するまで戻らない）
    case secureInputStuck(pid: Int32?)
    /// グローバルホットキーが無効（どのアプリが無効にしたかは OS から分からない。frontPID は無効化が始まったときの前面のアプリ
    /// ＝可能性のあるアプリ）
    case hotKeysDisabled(frontPID: Int32?)

    /// Work Keying のショートカットが効かない状態として、メニューバーのアイコンで知らせるか
    /// （前面のアプリのパスワード欄を使っている間は普段どおりなので知らせない）。
    public var isBlocking: Bool {
        switch self {
        case .secureInputStuck, .hotKeysDisabled: return true
        case .ok, .secureInputInFront: return false
        }
    }

    /// 原因のアプリのプロセス（ホットキーの無効化では、原因と断定できない、無効化が始まったときの前面のアプリ）
    public var culpritPID: Int32? {
        switch self {
        case .ok: return nil
        case .secureInputInFront(let p), .secureInputStuck(let p): return p
        case .hotKeysDisabled(let p): return p
        }
    }

    /// メニューの項目（ok のときは nil = 出さない）。appName は原因のアプリの名前（分からなければ nil）。
    public func menuTitle(appName: String?) -> String? {
        let app = appName ?? "ほかのアプリ"
        switch self {
        case .ok: return nil
        case .secureInputInFront: return "安全な入力中（\(app)）— 一部のショートカットが休止中"
        case .secureInputStuck: return "⚠︎ \(app) が安全な入力を有効にしたまま — 一部のショートカットが効きません"
        case .hotKeysDisabled:
            return "⚠︎ ショートカットが無効化されています（\(appName.map { "\($0) などが" } ?? "ほかのアプリが")キーボードを取り込み中の可能性）"
        }
    }

    /// 詳しい説明と直し方（メニューの項目を選んだとき・設定画面に出す）。bundleID は原因のアプリのもの。
    public func detail(appName: String?, bundleID: String?) -> String {
        let app = appName ?? "ほかのアプリ"
        let affected = "キーの入力を見て動く機能（ダブルタップ・長押しのショートカット、カーソル速度、⌘ 空打ちの英数 / かな）"
        switch self {
        case .ok:
            return "キー入力を止めているアプリはありません。"
        case .secureInputInFront:
            return "\(app) がパスワード欄などで「安全な入力」を使っている間は、macOS の保護により\(affected)が休止します。\(app) のパスワード欄から離れる・別のアプリへ切り替えると戻ります。"
        case .secureInputStuck:
            var text = "\(app) が前面にいないのに「安全な入力」を有効にしたままのため、macOS の保護により\(affected)が効きません（OS の保護なので Work Keying 側では回避できません）。\(app) を終了して開き直すと戻ります。"
            if Self.isChrome(appName: appName, bundleID: bundleID) {
                text += "Chrome（Chrome リモート デスクトップ・Chrome のアプリを含む）は、PIN やパスワードの欄を使った後に別のアプリへ切り替えても「安全な入力」を解除しないことがあります。Chrome を終了（⌘Q）して開き直してください。"
            }
            return text
        case .hotKeysDisabled:
            let front = appName.map { "無効化が始まったときに前面だった \($0)" } ?? "前面のアプリ"
            return "macOS のグローバルショートカット（ほかのアプリのショートカット）が無効になっているため、Work Keying の単押しのショートカットが届きません。仮想マシン・リモートデスクトップ・ゲーム配信のアプリがキーボードを取り込んでいるときに起きることが多いです（どのアプリが無効にしたかは macOS から分からないため、\(front)とは限りません）。キーボードを取り込んでいるアプリの取り込みを解除するか、終了すると戻ります。ダブルタップ・長押しのルールは影響を受けません。"
        }
    }

    /// Chrome 系（Chrome 本体・Chrome のアプリ〔PWA〕）か。
    public static func isChrome(appName: String?, bundleID: String?) -> Bool {
        if let b = bundleID?.lowercased(), b.hasPrefix("com.google.chrome") { return true }
        if let n = appName?.lowercased(), n.contains("chrome") { return true }
        return false
    }
}

/// 通知（HUD）で知らせること。同じ状態が続く間は1回だけ。
public enum InputHealthNotice: Equatable, Sendable {
    case secureInputStuck(pid: Int32?)
    case hotKeysDisabled(frontPID: Int32?)

    public var status: InputHealthStatus {
        switch self {
        case .secureInputStuck(let p): return .secureInputStuck(pid: p)
        case .hotKeysDisabled(let p): return .hotKeysDisabled(frontPID: p)
        }
    }

    public func message(appName: String?) -> String {
        let app = appName ?? "ほかのアプリ"
        switch self {
        case .secureInputStuck:
            return "\(app) が「安全な入力」を有効にしたままのため、ダブルタップ・長押し・カーソル速度・⌘ 空打ちが効きません。\(app) を終了して開き直すと戻ります（詳しくはメニューバーの Work Keying）"
        case .hotKeysDisabled:
            let front = appName.map { "\($0) など、" } ?? ""
            return "ショートカットが無効化されているため、Work Keying の単押しのショートカットが効きません（\(front)キーボードを取り込むアプリの取り込みを解除すると戻ります）"
        }
    }
}

/// OS から読んだ値の並びから、状態と知らせることを決める（純粋なロジック。2 秒ごとなどに呼ぶ）。
///
/// - 安全な入力: 前面のアプリが有効にしているなら普段どおり（知らせない）。前面にいないアプリが stuckDelay 以上有効にしたままなら
///   残留として知らせる（切り替えの直後は、前面のアプリの通知と安全な入力の解除の順番が前後することがあるので待つ）
/// - グローバルホットキーの無効化: stuckDelay 以上続いたら知らせる。無効化が続いている間は1回だけ（その間に前面のアプリが
///   変わっても知らせ直さない。v0.6.1 第2回レビュー 軽微3）。可能性のあるアプリは、無効化が始まったときの前面のアプリ（OS は
///   無効にしたアプリを教えない）。同じアプリについては、Work Keying を起動している間に1回だけ（仮想マシンなどを開くたびに出さない）
/// - 両方のときは、単押しも止まるグローバルホットキーの無効化を優先して表示する
public struct InputHealthTracker: Sendable {
    public static let stuckDelay: TimeInterval = 3
    /// 知らせ済みのアプリを覚える上限（超えたら忘れる）
    static let maxRemembered = 32

    public private(set) var status: InputHealthStatus = .ok
    private var secureSince: TimeInterval?
    private var secureOwner: Int32??
    private var secureNotified = false
    private var hotKeysSince: TimeInterval?
    /// 無効化が始まったときの前面のアプリ（可能性のあるアプリ。無効化が続いている間は変えない）
    private var hotKeysCandidate: Int32?
    /// 今の無効化について、知らせるかどうかを決めた
    private var hotKeysEpisodeDecided = false
    private var hotKeysNotifiedPIDs: Set<Int32> = []

    public init() {}

    /// 新しい値で状態を更新する。知らせることがあれば返す。
    public mutating func update(_ s: InputHealthSample, now: TimeInterval) -> InputHealthNotice? {
        // 画面のロック中・ほかの利用者に切り替えている間は判定しない（戻ったら数え直す）
        guard s.observable else {
            secureOwner = nil
            secureSince = nil
            secureNotified = false
            endHotKeysEpisode()
            status = .ok
            return nil
        }
        var notice: InputHealthNotice?

        // 安全な入力（有効にしているプロセスが前面にいない時間を測る）
        var secure: InputHealthStatus = .ok
        if s.secureInput {
            let owner = s.secureInputPID
            if secureOwner != .some(owner) {
                // 新しく有効になった・有効にしているプロセスが変わった（別の出来事として数え直す）
                secureOwner = .some(owner)
                secureSince = nil
                secureNotified = false
            }
            // 有効にしているプロセスが分からないときは、残留かどうか判断できないので知らせない（誤って知らせない）
            let inFront = owner == nil || owner == s.frontPID
            if inFront {
                secureSince = nil
                secure = .secureInputInFront(pid: owner)
            } else {
                let since = secureSince ?? now
                secureSince = since
                if now - since >= Self.stuckDelay {
                    secure = .secureInputStuck(pid: owner)
                    if !secureNotified {
                        secureNotified = true
                        notice = .secureInputStuck(pid: owner)
                    }
                } else {
                    // 待っている間は、前面のアプリのものと同じく普段どおりとして扱う
                    secure = .secureInputInFront(pid: owner)
                }
            }
        } else {
            secureOwner = nil
            secureSince = nil
            secureNotified = false
        }

        // グローバルホットキーの無効化
        var hotKeys: InputHealthStatus = .ok
        if GlobalHotKeyMode.isDisabled(s.hotKeyMode) {
            if hotKeysSince == nil {
                // 無効化が始まった（このときの前面のアプリを、可能性のあるアプリとして覚える）
                hotKeysSince = now
                hotKeysCandidate = s.frontPID
                hotKeysEpisodeDecided = false
            }
            if now - (hotKeysSince ?? now) >= Self.stuckDelay {
                hotKeys = .hotKeysDisabled(frontPID: hotKeysCandidate)
                // 知らせるかどうかは、無効化が続いている間に1回だけ決める（前面のアプリが変わっても知らせ直さない）
                if !hotKeysEpisodeDecided {
                    hotKeysEpisodeDecided = true
                    let key = hotKeysCandidate ?? 0
                    if !hotKeysNotifiedPIDs.contains(key) {
                        if hotKeysNotifiedPIDs.count >= Self.maxRemembered { hotKeysNotifiedPIDs.removeAll() }
                        hotKeysNotifiedPIDs.insert(key)
                        notice = .hotKeysDisabled(frontPID: hotKeysCandidate)
                    }
                }
            }
        } else {
            endHotKeysEpisode()
        }

        status = hotKeys != .ok ? hotKeys : secure
        // 表示と知らせることをそろえる（両方のときはグローバルホットキーの無効化を知らせる）
        if let n = notice, n.status != status, case .hotKeysDisabled = status { notice = nil }
        return notice
    }

    private mutating func endHotKeysEpisode() {
        hotKeysSince = nil
        hotKeysCandidate = nil
        hotKeysEpisodeDecided = false
    }
}

/// イベントタップの定期的な確認で、どうするか（純粋なロジック）。
public enum TapRecovery: Equatable, Sendable {
    /// 動かしていない・正常
    case none
    /// OS に止められている（動かし直す。止まっていた間の入力は取りこぼしている）
    case reenable
    /// タップが無効になっている・前回の作り直しに失敗して無い（作り直す）
    case recreate

    /// wanted は持ち主が動かしている（止めていない）か。hasTap はタップがあるか（作り直しに失敗すると無い。
    /// 次の確認でもう一度作り直す。v0.6.1 第1回レビュー 中2）。
    public static func decide(wanted: Bool, hasTap: Bool, isValid: Bool, isEnabled: Bool) -> TapRecovery {
        guard wanted else { return .none }
        if !hasTap || !isValid { return .recreate }
        return isEnabled ? .none : .reenable
    }
}

/// 動かし直した結果（失敗を成功として数えない。v0.6.1 第1回レビュー 中2）。
public enum TapRecoveryResult: Equatable, Sendable {
    case none
    case reenabled
    case recreated
    /// 再開・作り直しに失敗した（次の確認でもう一度試す）
    case failed

    public var recovered: Bool { self == .reenabled || self == .recreated }

    /// 再開・作り直しを試した後の結果。
    public static func after(_ action: TapRecovery, succeeded: Bool) -> TapRecoveryResult {
        switch action {
        case .none: return .none
        case .reenable: return succeeded ? .reenabled : .failed
        case .recreate: return succeeded ? .recreated : .failed
        }
    }
}

/// イベントタップの復旧を1つずつ行う（v0.6.1 第3回レビュー 中1）。
///
/// 定期の確認（メインスレッド）と、タップの専用スレッドに届く停止の通知（.tapDisabledByTimeout など）が同時に動くと、
/// 両方が入力の状態を捨てて動かし直す（二重の復旧）。後から動いた側が、先に動かし直した後に届いた新しい入力を捨ててしまう。
/// そのため、判定 → 入力の状態を捨てる → 再開（または作り直し）を同じロックの中で行い、ロックを取ってから状態を読み直す:
///
/// - 定期の確認: ロックの中で今のタップの状態を読み直して決める。停止の通知の側が先に動かし直していれば何もしない
/// - 停止の通知: ロックの中で、その通知が今のタップのものか・まだ止まっているかを確かめる。定期の確認が先に動かし直して
///   いれば（再開済み・作り直し済み）何もしない
///
/// 呼び出し側の closure はロックの中で呼ばれる。closure の中からこのゲートを呼ばないこと（同じスレッドで2回取ると止まる）。
/// closure から、ロックの中で待っているほかのスレッドを同期的に待たないこと。
public final class TapRecoveryGate: @unchecked Sendable {
    private let lock = NSLock()

    public init() {}

    /// 定期の確認。probe はロックの中で読む今の状態（wanted: 持ち主が動かしている。hasTap・isValid・isEnabled はタップ）。
    /// 動かし直すときは、先に reset（入力の状態を捨てる）を呼んでから reenable / recreate（成功したか）を呼ぶ。
    /// 作り直すときは reset の**前に** retire（今のタップを外し、その世代を古くする）を呼ぶ。外す前に古いタップが記録した入力は
    /// reset が捨て、外した後の古いタップの呼び出しは世代の確認で記録されない（v0.6.1 第4回レビュー 中1）。
    public func recover(probe: () -> (wanted: Bool, hasTap: Bool, isValid: Bool, isEnabled: Bool),
                        reset: () -> Void, reenable: () -> Bool, retire: () -> Void = {}, recreate: () -> Bool) -> TapRecoveryResult {
        lock.lock()
        defer { lock.unlock() }
        let p = probe()
        let action = TapRecovery.decide(wanted: p.wanted, hasTap: p.hasTap, isValid: p.isValid, isEnabled: p.isEnabled)
        switch action {
        case .none:
            return .none
        case .reenable:
            reset()
            return .after(action, succeeded: reenable())
        case .recreate:
            retire()
            reset()
            return .after(action, succeeded: recreate())
        }
    }

    /// 動かし始める・止めるなど、復旧と同時に動かしてはいけない処理をゲートの中で行う。
    public func exclusive<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// タップに停止の通知が届いた。今のタップの通知で（isCurrent）、まだ止まっている（!isEnabled）ときだけ、reset → reenable。
    /// 処理したら true。定期の確認が先に動かし直していた・外したタップの通知なら何もしない（false）。
    @discardableResult
    public func disabledNotice(isCurrent: () -> Bool, isEnabled: () -> Bool, reset: () -> Void, reenable: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard isCurrent(), !isEnabled() else { return false }
        reset()
        reenable()
        return true
    }
}

/// イベントタップの世代と、その世代のタップの呼び出しの中で行う処理を、同じロックで直列化する（v0.6.1 第6回レビュー 中1）。
///
/// タップを外す（retire）と、古いタップの呼び出しの「世代の確認 → 状態の変更・カーソルの移動・イベントの書き換え」
/// （whileCurrent）が交差しない。確認した直後に外されて、外したタップの呼び出しがカーソルを動かす、ということが起きない。
/// retire は実行中の whileCurrent が終わるまで待つ。whileCurrent の body からこのフェンスを呼ばないこと（同じスレッドで
/// 2回取ると止まる）。
public final class TapSessionFence: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0

    public init() {}

    /// 新しい世代を始めて、その番号を返す（タップを作ったとき）
    public func begin() -> Int {
        lock.lock()
        defer { lock.unlock() }
        current += 1
        return current
    }

    /// 今の世代を古くする（タップを外すとき）。実行中の whileCurrent が終わってから古くする
    public func retire() {
        lock.lock()
        current += 1
        lock.unlock()
    }

    public func isCurrent(_ id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return id == current
    }

    /// id が今の世代なら、その間に body を実行する（実行中は retire・begin が待つ）。古ければ実行せず nil。
    public func whileCurrent<T>(_ id: Int, _ body: () throws -> T) rethrows -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard id == current else { return nil }
        return try body()
    }
}

/// handler に渡す、呼び出し元のタップの世代（v0.6.1 第6回レビュー 中1）
public struct TapSessionToken: Sendable {
    private let fence: TapSessionFence?
    private let id: Int

    public init(fence: TapSessionFence, id: Int) {
        self.fence = fence
        self.id = id
    }

    private init() {
        fence = nil
        id = 0
    }

    /// タップの呼び出しでないもの（復旧の後始末など）。いつも現行として扱う
    public static let always = TapSessionToken()

    /// 呼び出し元のタップがまだ現行か（状態を守るロックの中で確かめる。外されないことまでは保証しない）
    public func isCurrent() -> Bool { fence?.isCurrent(id) ?? true }

    /// 呼び出し元のタップが現行の間に body を実行する（その間はタップを外せない）。外されていれば実行せず nil
    public func whileCurrent<T>(_ body: () throws -> T) rethrows -> T? {
        guard let fence else { return try body() }
        return try fence.whileCurrent(id, body)
    }
}
