import Foundation

// MARK: - 処理の世代

/// 1回ずつのコピー処理を識別する。新しい処理が始まると古い遅延処理（画像の読み込み待ちなど）は無効になる。
public struct OperationToken: Sendable {
    public private(set) var current: UInt64 = 0
    public init() {}
    public mutating func begin() -> UInt64 { current &+= 1; return current }
    public mutating func cancel() { current &+= 1 }
    public func isCurrent(_ id: UInt64) -> Bool { id == current }
}

// MARK: - ホットキーの再入・連打防止

public struct ActionDebouncer: Sendable {
    public var interval: TimeInterval
    private var last: [String: TimeInterval] = [:]
    public init(interval: TimeInterval = 0.25) { self.interval = interval }

    /// 同じキーが interval 内に続けて来たら false。
    public mutating func shouldRun(_ key: String, now: TimeInterval) -> Bool {
        if let t = last[key], now - t < interval, now >= t { return false }
        last[key] = now
        return true
    }
}

// MARK: - 合成キーとホットキーの衝突

public extension ShortcutAction {
    /// 合成で送るキーのうち、同じキーのホットキーの再発火を防ぐ対象（v0.5.1）。キーを送る操作の sentCombos に、コピー・カットの
    /// ⌘C・⌘X を足したもの。ペーストの ⌘V は予約キーとして、送る操作の有無にかかわらず常に塞いでいる（reservedCombos）。
    var refireCombos: [KeyCombo] {
        sentCombos + [editCombo].compactMap { $0 }.filter { !ShortcutValidator.isReserved($0) }
    }
}

public extension ShortcutValidator {
    /// 手動の貼り付けに使う ⌘V。コピー後に「⌘V で貼り付け」と案内するので、グローバル登録にも音声入力の送出にも使わない。
    static let manualPasteCombo = KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd)
    /// Work Keying が予約するキー。
    static let reservedCombos: Set<KeyCombo> = [manualPasteCombo]

    static func isReserved(_ combo: KeyCombo) -> Bool { reservedCombos.contains(combo) }

    /// キーを送る割り当てのうち、トリガー・送出キーとも有効で、同じキーの重複でも負けていない（登録されうる）もの。
    /// 合成キーとの衝突そのものは含めない（送出ルール同士で循環しないように）。
    static func isEligibleSender(_ b: ShortcutBinding, in bindings: [ShortcutBinding]) -> Bool {
        let sent = b.action.refireCombos
        guard b.enabled, !sent.isEmpty, sent.count <= KeySequence.maxKeys, !isReserved(b.combo), !b.combo.isModifierKeyOnly,
              !sent.contains(where: isReserved), !sent.contains(b.combo) else { return false }
        if case .voiceInput(let v) = b.action, v.method == .activateApp { return false }
        return bindings.first { $0.enabled && $0.combo == b.combo }?.id == b.id
    }

    /// Work Keying が自分で送るキー（音声入力用コンボ・ショートカット送出・英数/かな）や予約キー（⌘V）と同じキーに割り当てたバインディング。
    /// 合成キーでホットキーが再発火する・手動の貼り付けを奪うので、登録しない・警告する。
    static func syntheticConflicts(bindings: [ShortcutBinding], dictation: DictationTrigger, commandKanaSwitch: Bool) -> [UUID] {
        var blocked = reservedCombos
        if case .combo(let c) = dictation { blocked.insert(c) }
        // ショートカット送出・音声入力アプリ用に送るキー（送ったキーで別の割り当てが発火しないように）。
        // 実際に登録される送出ルールの送出キーだけを数える（登録されないルールが、正常な別ルールを無効にしないように）
        for b in bindings where isEligibleSender(b, in: bindings) { blocked.formUnion(b.action.refireCombos) }
        if commandKanaSwitch {
            blocked.insert(KeyCombo(keyCode: KeyCode.jisEisu))
            blocked.insert(KeyCombo(keyCode: KeyCode.jisKana))
        }
        return bindings.filter { $0.enabled && blocked.contains($0.combo) }.map(\.id)
    }
}

public extension AppSettings {
    /// 読み込んだ設定にも同じ検証を掛ける。音声入力の送出に予約キー（⌘V）は使わない（既定の Control 2回に戻す）。
    func validated() -> AppSettings {
        var s = self
        if case .combo(let c) = s.dictationTrigger, ShortcutValidator.isReserved(c) { s.dictationTrigger = .doubleControl }
        // 件数は設定画面と同じ範囲に収める（履歴 JSON の大きさの上限を保つため）
        s.historyLimit = min(max(s.historyLimit, AppSettings.historyLimitRange.lowerBound), AppSettings.historyLimitRange.upperBound)
        // カーソル速度は範囲内の倍率・件数の上限まで（v0.4）
        s.cursorSpeedRules = Array(s.cursorSpeedRules.prefix(CursorSpeedRule.maxRules)).map { r in
            var r = r
            r.multiplier = CursorSpeedRule.clamp(r.multiplier)
            return r
        }
        // スニペットフォルダは上限の数まで・ID の重複なし・名前を整える（v0.5）
        s.snippetFolders = SnippetLibrary.sanitized(s.snippetFolders)
        // ToDo の Markdown の場所は絶対パス・上限の長さまで（v0.6.0）
        s.todo = s.todo.validated()
        return s
    }
}

// MARK: - 履歴の保存（直列・最新が最後に確定）

/// 保存要求をまとめて直列に書く。古いスナップショットが新しい保存の後に書かれることはない。
public final class CoalescingWriter<Value: Sendable>: @unchecked Sendable {
    private let queue: DispatchQueue
    private let delay: TimeInterval
    private let write: @Sendable (Value) -> Void
    private let lock = NSLock()
    private var pending: Value?
    private var generation: UInt64 = 0

    public init(label: String, delay: TimeInterval = 0.4, write: @escaping @Sendable (Value) -> Void) {
        queue = DispatchQueue(label: label, qos: .utility)
        self.delay = delay
        self.write = write
    }

    public func schedule(_ value: Value) {
        lock.lock()
        pending = value
        generation &+= 1
        let gen = generation
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.drain(ifGeneration: gen) }
    }

    /// 保存と同じ直列キューで処理を実行する（保存と同時には走らない）。待たずに戻る。
    public func perform(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// 未保存の最新値を今すぐ書き、書き終わるまで待つ（先に perform で予約した処理が終わるのも待つ）。
    public func flush() {
        queue.sync { drain(ifGeneration: nil) }
    }

    private func drain(ifGeneration gen: UInt64?) {
        lock.lock()
        if let gen, gen != generation { lock.unlock(); return } // より新しい要求が後で書く
        let value = pending
        pending = nil
        lock.unlock()
        if let value { write(value) }
    }
}

// MARK: - ユーザー専用の保存

public enum SecureFile {
    public static let directoryMode: mode_t = 0o700
    public static let fileMode: mode_t = 0o600

    /// 一時ファイルを最初から 0600 で作って書き、rename で原子的に置き換える。
    /// 親ディレクトリが無ければ 0700 で作る（既存の親の権限は変えない）。
    /// アプリのデータは DataStore 経由で、所有を確認したディレクトリにだけ書く。
    public static func write(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: Int(directoryMode)])
        }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, fileMode)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var ok = true
        data.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                if n <= 0 { ok = false; break }
                off += n
            }
        }
        if fsync(fd) != 0 { ok = false }
        close(fd)
        guard ok else { unlink(tmp.path); throw POSIXError(.EIO) }
        guard rename(tmp.path, url.path) == 0 else {
            let e = errno
            unlink(tmp.path)
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
    }

}

// MARK: - 画像ファイルの掃除

public enum ImageJanitor {
    /// Work Keying が作る画像ファイル名（UUID.png）か。
    public static func isManagedFileName(_ name: String) -> Bool {
        guard name.hasSuffix(".png") else { return false }
        return UUID(uuidString: String(name.dropLast(4))) != nil
    }

    /// 画像ファイル名（UUID.png）の照合キー。UUID の値で比べるので、大文字・小文字の表記が違っても
    /// 同じファイルを指しうる名前（大文字・小文字を区別しないファイルシステムでは同じファイルが開く）は同じキーになる。
    /// アプリが作る名前（isManagedFileName）には必ずキーがある。UUID.png の形でなければ nil。
    public static func imageKey(_ name: String) -> UUID? {
        guard name.lowercased().hasSuffix(".png") else { return nil }
        return UUID(uuidString: String(name.dropLast(4)))
    }

    /// 削除対象のうち、更新後の履歴でもう参照されないもの。
    public static func filesToDelete(removed: [ClipboardItem], remaining: [ClipboardItem]) -> [String] {
        let used = Set(remaining.compactMap(\.imageFileName))
        return Array(Set(removed.compactMap(\.imageFileName)).subtracting(used)).sorted()
    }
}

// MARK: - 直前の前面アプリ

/// 前面から外れたアプリを短時間だけ覚えておく（コピー直後に切り替えた場合の出所判定用）。
public struct RecentAppTracker: Sendable {
    public var window: TimeInterval
    private var entries: [(bundleID: String, at: TimeInterval)] = []
    public init(window: TimeInterval = 1.5) { self.window = window }

    public mutating func didResignFront(_ bundleID: String?, at time: TimeInterval) {
        guard let bundleID else { return }
        entries.removeAll { $0.bundleID == bundleID || time - $0.at > window }
        entries.append((bundleID, time))
    }

    public func recent(now: TimeInterval) -> [String] {
        entries.filter { now - $0.at <= window }.map(\.bundleID)
    }
}

// MARK: - 画像の取り込み待ち

/// 変換・保存待ちの画像の合計量に上限を設け、削除・設定変更で古い処理結果を無効にする。
public struct ImageIngestQueue: Sendable {
    public struct Ticket: Equatable, Sendable {
        public let epoch: UInt64
        public let bytes: Int
    }

    public let maxPendingBytes: Int
    public private(set) var pendingBytes = 0
    public private(set) var epoch: UInt64 = 0

    public init(maxPendingBytes: Int = ImagePolicy.maxPendingImageBytes) { self.maxPendingBytes = maxPendingBytes }

    /// 受け付けられなければ nil（合計上限を超える）。
    public mutating func admit(bytes: Int) -> Ticket? {
        guard bytes >= 0, pendingBytes + bytes <= maxPendingBytes else { return nil }
        pendingBytes += bytes
        return Ticket(epoch: epoch, bytes: bytes)
    }

    /// 処理が終わった。結果を履歴に入れてよいか（途中で無効化されていたら false）。
    public mutating func complete(_ t: Ticket) -> Bool {
        pendingBytes = max(0, pendingBytes - t.bytes)
        return t.epoch == epoch
    }

    /// 履歴の消去・画像保存 OFF・除外設定の変更などで、処理中の結果を捨てる。
    public mutating func invalidate() { epoch &+= 1 }
}

// MARK: - 読み込み中の処理の取り消し

/// 進行中の読み込みだけを覚え、取り消し（画像の削除など）を伝える。
/// 終わった読み込みや取り消した読み込みは忘れるので、件数は同時に進行中の数を超えない。
public struct InflightLoads: Sendable {
    private var active: [String: Set<UInt64>] = [:]
    private var nextID: UInt64 = 0

    public init() {}

    /// 読み込みを始める。完了時に finish に渡す ID を返す。
    public mutating func begin(_ key: String) -> UInt64 {
        nextID &+= 1
        active[key, default: []].insert(nextID)
        return nextID
    }

    /// 読み込みが終わった。結果を使ってよいか（途中で取り消されていたら false）。
    public mutating func finish(_ key: String, id: UInt64) -> Bool {
        guard var ids = active[key], ids.remove(id) != nil else { return false }
        active[key] = ids.isEmpty ? nil : ids
        return true
    }

    /// key に一致する進行中の読み込みを取り消す。
    public mutating func cancel(where match: (String) -> Bool) {
        for k in active.keys where match(k) { active[k] = nil }
    }

    /// 進行中の読み込みの数。
    public var count: Int { active.values.reduce(0) { $0 + $1.count } }
}

// MARK: - 別の版の同時起動

/// 同時に動いている、別の版の Work Keying を見分ける。
///
/// 保存先（Application Support/WorkKeying）は Bundle ID が違っても共通。この版以降は保存先を `flock` で
/// 排他にするが、それより前の版はロックを知らない。実行ファイル名が同じで Bundle ID が違うプロセスは、
/// ロックに対応していない旧版かもしれないので、同時には動かさない（起動時に見つけたらこちらが起動をやめ、
/// 起動中に現れたら相手に終了を求める）。Bundle ID が同じコピーは `flock` が排他にする。
public enum InstanceGuard {
    /// Work Keying の実行ファイル名（版・Bundle ID が違っても同じ）
    public static let executableName = "WorkKeying"

    public static func isForeignCopy(executableName: String?, bundleID: String?, pid: Int32,
                                     ownBundleID: String?, ownPID: Int32) -> Bool {
        pid != ownPID && executableName == Self.executableName && bundleID != ownBundleID
    }
}

// MARK: - 画像の取り込みの可否

public enum ImageCapturePolicy {
    /// 新しい画像をディスクへ取り込んでよいか。
    /// 履歴を保存できない間（読めない履歴を退避する前・直近の履歴の保存に失敗している間）は取り込まない。
    /// 保存されない履歴の画像がディスクに溜まるため（それでも書いてしまった画像は HistoryPersister の未確定として回収する）。
    public static func allowed(historyWritable: Bool, imagesAvailable: Bool, saveImages: Bool, historySaveFailing: Bool = false) -> Bool {
        historyWritable && !historySaveFailing && imagesAvailable && saveImages
    }
}
