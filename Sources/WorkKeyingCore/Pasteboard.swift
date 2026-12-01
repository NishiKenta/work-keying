import Foundation

// MARK: - クリップボードの抽象化

/// クリップボードの1項目。取得した時点の世代に結び付いたハンドル。
public protocol PasteboardItemAccess: AnyObject {
    var types: [String] { get }
    func data(forType type: String) -> Data?
    func string(forType type: String) -> String?
}

public extension PasteboardItemAccess {
    func string(forType type: String) -> String? {
        data(forType: type).flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// クリップボードへのアクセス（本番は NSPasteboard、テストは偽物を注入）。
public protocol PasteboardAccess: AnyObject {
    var changeCount: Int { get }
    /// 呼んだ時点の世代の項目を一度に取得する。判定から本文取得まで同じハンドルを使う。
    func currentItems() -> [PasteboardItemAccess]
    /// 項目を用意してから、世代が `expected` のままのときだけ全消去して items を書く。
    /// 返す世代は全消去で自分が得た世代（その後に別のコピーが来ても、そちらの世代は返さない）。
    /// Work Keying がクリップボードに書くのは、ユーザーが選んだ項目のコピー（1回）だけ。復元のための書き戻しはしない。
    func replace(with items: [[String: Data]], ifChangeCount expected: Int) -> ReplaceResult
}

public enum ReplaceResult: Equatable, Sendable {
    /// 書いた。changeCount は全消去で得た自分の世代。
    case written(changeCount: Int)
    /// 書く前に世代が変わっていた（新しいコピーを消さないよう、何もしていない）
    case changed
    /// 書き込みに失敗した
    case failed
}

public enum PasteboardType {
    public static let utf8Text = "public.utf8-plain-text"
    public static let png = "public.png"
    public static let tiff = "public.tiff"
    public static let fileURL = "public.file-url"
    public static let url = "public.url"
}

public enum ImagePolicy {
    /// これより大きい画像データは履歴に保存しない。
    public static let maxImageBytes = 40 * 1024 * 1024
    /// デコード前に確かめるピクセル数の上限（約 5000 万画素）。
    public static let maxImagePixels = 50_000_000
    /// 変換・保存待ちの画像データの合計上限。
    public static let maxPendingImageBytes = 120 * 1024 * 1024
    /// 1辺の上限（ピクセル）。
    public static let maxImageSide = 65_535

    /// デコードしてよい大きさか。掛け算のオーバーフローは拒否する（桁あふれで上限をすり抜けない）。
    public static func pixelsAllowed(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, width <= maxImageSide, height <= maxImageSide else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= maxImagePixels
    }

    /// 一覧サムネイル・プレビューの最大辺（ピクセル）。
    public static let thumbnailMaxPixel = 96
    public static let previewMaxPixel = 1400
}

/// 出所の手掛かり。履歴の監視・スニペット・プレビューで同じ作り方（その時点の前面アプリ＋直前の前面アプリ）をする。
public struct SourceHints: Equatable, Sendable {
    /// 読み取り時点の前面アプリ
    public var frontmost: String?
    /// 直前まで前面だったアプリ（コピー直後の切替対策）
    public var recent: [String]
    public init(frontmost: String?, recent: [String] = []) {
        self.frontmost = frontmost
        self.recent = recent
    }
}

// MARK: - 世代ごとの機密判定（監視・プレビュー・スニペットで共有）

/// クリップボードの世代（changeCount）ごとに「機密」と判定した結果を覚える。
///
/// 出所の手掛かり（直前の前面アプリ）は時間で期限が切れるため、同じ世代でも読む経路や時刻で判定が変わりうる。
/// 一度どこかで機密と判定した世代は、以後どの経路でも機密として扱い、時間の経過だけで許可へ戻さない。
/// 世代は増える一方なので、直近の一定数だけ覚えれば足りる（件数の上限あり）。
public final class ProtectionLedger {
    public let capacity: Int
    private var entries: [(changeCount: Int, reason: String)] = []

    public init(capacity: Int = 64) { self.capacity = max(1, capacity) }

    public func reason(for changeCount: Int) -> String? {
        entries.last { $0.changeCount == changeCount }?.reason
    }

    public func markProtected(_ changeCount: Int, reason: String) {
        guard self.reason(for: changeCount) == nil else { return }
        entries.append((changeCount, reason))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    public var count: Int { entries.count }
}

// MARK: - 同一世代の読み取り

/// 1回の読み取り結果。判定と本文は同じ世代のもの。
public struct PasteboardRead: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        /// 機密・除外対象。本文は読んでいない。
        case protected(reason: String)
        case empty
        case readable
        /// Work Keying 自身の書き込み（内部識別子付きの1項目）。履歴には入れないが、機密ではない。
        case ownWrite
    }

    public var changeCount: Int
    public var status: Status
    /// 出所（`org.nspasteboard.source` があればそれ、なければ前面アプリ）
    public var source: String?
    public var text: String?
    public var image: CapturedImage?
    /// 画像が大きすぎて読まなかった
    public var imageTooLarge = false
}

public struct CapturedImage: Equatable, Sendable {
    public var data: Data
    public var isPNG: Bool
}

public struct ReadRequest: Sendable {
    public var text: Bool
    /// 履歴用の画像を読む（テキストが無いときだけ）
    public var image: Bool
    public var maxImageBytes: Int

    public init(text: Bool = true, image: Bool = false, maxImageBytes: Int = ImagePolicy.maxImageBytes) {
        self.text = text
        self.image = image
        self.maxImageBytes = maxImageBytes
    }
}

public enum PasteboardReader {
    /// ファイルのコピー（Finder など）か。ファイル名のテキストやアイコン画像を履歴・スニペットに使わない。
    public static func isFileCopy(_ types: [String]) -> Bool {
        types.contains(PasteboardType.fileURL)
    }

    /// 世代を固定して読む。
    ///
    /// 1. 世代 g を記録し、項目ハンドルを一度だけ取得（取得前後で世代確認）
    /// 2. 共有の判定（ledger）で g が機密済みなら、何も読まずに機密を返す
    /// 3. 全項目の型と出所マーカー＋出所の手掛かりで除外判定。除外なら ledger に記録し、本文を読まずに返す
    /// 4. 同じハンドルから本文・画像を読む（ファイルのコピーは本文とアイコン画像を読まない。
    ///    例外: テキストを持たず PNG 本体を持つ項目は画像として読む。下の分岐のコメント参照）
    /// 5. 最後に世代が g のままか確認。変わっていたら nil（何も使わない）
    ///
    /// expecting を渡したときは、世代がその値のときだけ読む（違えば何も読まずに nil）。
    public static func read(_ pb: PasteboardAccess, hints: SourceHints, excluded: Set<String>, request: ReadRequest,
                            ledger: ProtectionLedger? = nil, expecting: Int? = nil) -> PasteboardRead? {
        let gen = pb.changeCount
        if let expecting, gen != expecting { return nil }
        let items = pb.currentItems()
        guard pb.changeCount == gen else { return nil }
        if let reason = ledger?.reason(for: gen) {
            return PasteboardRead(changeCount: gen, status: .protected(reason: reason), source: hints.frontmost)
        }

        var allTypes: [String] = []
        for it in items { allTypes += it.types }
        var markerSources: [String] = []
        for it in items where it.types.contains(ClipboardFilter.sourceType) {
            if let s = it.string(forType: ClipboardFilter.sourceType)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                markerSources.append(s)
            }
        }
        guard pb.changeCount == gen else { return nil }

        let sources = markerSources + [hints.frontmost].compactMap { $0 } + hints.recent
        let decision = ClipboardFilter.decide(types: allTypes, sourceBundleIDs: sources, excludedBundleIDs: excluded)
        let source = markerSources.first ?? hints.frontmost
        // 自分の書き込みだけの1項目なら機密扱いにしない（連続スニペットで前回のコピー結果を読めるように）。
        // 除くのは自分の印だけ。ほかの機密型（Transient など）が付いていれば機密のまま。
        let isOwnWrite = items.count == 1 && items[0].types.contains(ClipboardFilter.ownMarkerType)
            && ClipboardFilter.decide(types: allTypes.filter { $0 != ClipboardFilter.ownMarkerType },
                                      sourceBundleIDs: sources, excludedBundleIDs: excluded) == .store
        if !isOwnWrite, case .ignore(let reason) = decision {
            ledger?.markProtected(gen, reason: reason)
            return PasteboardRead(changeCount: gen, status: .protected(reason: reason), source: source)
        }
        guard !items.isEmpty else {
            return PasteboardRead(changeCount: gen, status: .empty, source: source)
        }

        var result = PasteboardRead(changeCount: gen, status: isOwnWrite ? .ownWrite : .readable, source: source)
        let first = items[0]
        let firstTypes = first.types
        // ファイルのコピーはファイル名のテキストも、アイコン画像（TIFF など）も使わない。
        // 例外: テキストを持たず PNG 本体を持つ項目は画像として扱う。スクリーンショットアプリが保存先のファイル URL を
        // PNG 画像に添えてコピーすることがあり、その PNG はファイル名ではなく画像そのものなので、履歴に残す（仕様）。
        let fileCopy = isFileCopy(firstTypes)
        if request.text, !fileCopy, firstTypes.contains(PasteboardType.utf8Text) {
            result.text = first.string(forType: PasteboardType.utf8Text)
        }
        if request.image, !firstTypes.contains(PasteboardType.utf8Text), !fileCopy || firstTypes.contains(PasteboardType.png) {
            let isPNG = firstTypes.contains(PasteboardType.png)
            let type = isPNG ? PasteboardType.png : (firstTypes.contains(PasteboardType.tiff) ? PasteboardType.tiff : nil)
            if let type, let data = first.data(forType: type) {
                if data.count <= request.maxImageBytes {
                    result.image = CapturedImage(data: data, isPNG: isPNG)
                } else {
                    result.imageTooLarge = true
                }
            }
        }
        guard pb.changeCount == gen else { return nil }
        return result
    }

    /// 変化中なら数回だけ読み直す。
    public static func readStable(_ pb: PasteboardAccess, hints: SourceHints, excluded: Set<String>, request: ReadRequest,
                                  ledger: ProtectionLedger? = nil, attempts: Int = 3) -> PasteboardRead? {
        for _ in 0..<max(1, attempts) {
            if let r = read(pb, hints: hints, excluded: excluded, request: request, ledger: ledger) { return r }
        }
        return nil
    }
}

// MARK: - 起動時の世代の判定

public enum ClipboardJudgement {
    /// 本文を読まずに、今の世代の機密判定だけを共有の判定に記録する（監視開始時に既にあるコピー用）。
    /// 読むのは型と出所マーカーだけ。
    @discardableResult
    public static func prime(_ pb: PasteboardAccess, hints: SourceHints, excluded: Set<String>, ledger: ProtectionLedger) -> PasteboardRead.Status? {
        PasteboardReader.readStable(pb, hints: hints, excluded: excluded, request: ReadRequest(text: false, image: false), ledger: ledger)?.status
    }

    /// 一時停止中の監視。履歴には入れず本文も読まないが、新しい世代の機密判定だけは、普段の監視と同じ時点の
    /// 出所の手掛かり（その時点の前面アプリ＋直前の前面アプリ）で記録する（v0.3 レビュー 重大1）。
    /// 停止中に除外アプリからコピーした内容も、再開後・停止中のパネルのプレビューやスニペットで機密のまま扱われる。
    /// 判定できた世代を返す（変化が無い・読み取り中に変わったときは lastChangeCount のまま。次の監視で取り直す）。
    public static func observeWhilePaused(_ pb: PasteboardAccess, lastChangeCount: Int, hints: SourceHints, excluded: Set<String>,
                                          ledger: ProtectionLedger) -> Int {
        guard pb.changeCount != lastChangeCount else { return lastChangeCount }
        guard let r = PasteboardReader.read(pb, hints: hints, excluded: excluded, request: ReadRequest(text: false, image: false),
                                            ledger: ledger) else { return lastChangeCount }
        return r.changeCount
    }

    /// 監視を止めていた間（`{{clipboard}}` の本文をメインスレッド以外で読んでいた間）に世代が変わっていたら、
    /// 今の世代を機密として記録する（v0.3 第3回レビュー 中3）。その間のコピーは、コピーした時点の出所の手掛かり
    /// （前面アプリ）で判定できなかったので、時間が経った後の手掛かりで許可にせず、履歴にも入れない。
    /// 記録したら true。世代が since のままなら何もしない。
    @discardableResult
    public static func protectUnobserved(_ pb: PasteboardAccess, since changeCount: Int, ledger: ProtectionLedger) -> Bool {
        let now = pb.changeCount
        guard now != changeCount else { return false }
        ledger.markProtected(now, reason: "unobserved")
        return true
    }
}

// MARK: - 履歴の監視

/// 監視で取り出した、除外判定済み・同一世代の内容。
public enum CapturedPayload: Equatable, Sendable {
    case text(String)
    case image(Data, isPNG: Bool)
}

public enum CaptureOutcome: Equatable, Sendable {
    case unchanged
    case ignored(changeCount: Int, reason: String)
    case nothing(changeCount: Int)
    /// 読んでいる途中で別のコピーが起きた。次の監視で取り直す
    case raced
    case captured(changeCount: Int, payload: CapturedPayload, sourceBundleID: String?)

    public var settledChangeCount: Int? {
        switch self {
        case .ignored(let c, _), .nothing(let c), .captured(let c, _, _): return c
        case .unchanged, .raced: return nil
        }
    }
}

public struct CaptureOptions: Sendable {
    public var excludedBundleIDs: Set<String>
    public var saveImages: Bool
    public var maxImageBytes: Int

    public init(excludedBundleIDs: Set<String>, saveImages: Bool = true, maxImageBytes: Int = ImagePolicy.maxImageBytes) {
        self.excludedBundleIDs = excludedBundleIDs
        self.saveImages = saveImages
        self.maxImageBytes = maxImageBytes
    }
}

public enum ClipboardCapture {
    public static func capture(
        from pb: PasteboardAccess,
        lastChangeCount: Int,
        hints: SourceHints,
        options: CaptureOptions,
        ledger: ProtectionLedger? = nil
    ) -> CaptureOutcome {
        guard pb.changeCount != lastChangeCount else { return .unchanged }
        guard let r = PasteboardReader.read(
            pb, hints: hints, excluded: options.excludedBundleIDs,
            request: ReadRequest(text: true, image: options.saveImages, maxImageBytes: options.maxImageBytes),
            ledger: ledger
        ) else { return .raced }
        switch r.status {
        case .protected(let reason): return .ignored(changeCount: r.changeCount, reason: reason)
        case .ownWrite: return .ignored(changeCount: r.changeCount, reason: "own")
        case .empty: return .nothing(changeCount: r.changeCount)
        case .readable:
            if let t = r.text, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .captured(changeCount: r.changeCount, payload: .text(t), sourceBundleID: r.source)
            }
            if r.imageTooLarge { return .ignored(changeCount: r.changeCount, reason: "tooLarge") }
            if let img = r.image {
                return .captured(changeCount: r.changeCount, payload: .image(img.data, isPNG: img.isPNG), sourceBundleID: r.source)
            }
            return .nothing(changeCount: r.changeCount)
        }
    }
}

// MARK: - スニペットのプレビュー

/// スニペットの `{{clipboard}}` に使う現在のクリップボード。
public enum ClipboardTextState: Equatable, Sendable {
    case text(String)
    case empty
    /// 機密扱い。本文は読んでいない。
    case protected
    /// 読み取り中に変わり続けて確定できなかった
    case unstable
}

public enum ClipboardPreview {
    /// 監視・コピーと同じ読み取り（同一世代・同じ出所の手掛かり・共有の機密判定）でテキストを得る。
    public static func textState(_ pb: PasteboardAccess, hints: SourceHints, excluded: Set<String>,
                                 ledger: ProtectionLedger? = nil) -> ClipboardTextState {
        guard let r = PasteboardReader.readStable(pb, hints: hints, excluded: excluded, request: ReadRequest(text: true), ledger: ledger) else {
            return .unstable
        }
        switch r.status {
        case .protected: return .protected
        case .empty: return .empty
        case .readable, .ownWrite: return r.text.map(ClipboardTextState.text) ?? .empty
        }
    }

    /// パネルのプレビュー用の状態。本文は読まず、機密かどうか（型・出所の印・手掛かり・共有の判定）だけを見る
    /// （大きなクリップボードや遅い提供元でパネルを待たせないため。v0.3 第2回レビュー 中2）。
    /// 機密なら .protected、そうでなければ .empty（プレビューでは {{clipboard}} を「（クリップボード）」と表示する）。
    public static func metadataState(_ pb: PasteboardAccess, hints: SourceHints, excluded: Set<String>,
                                     ledger: ProtectionLedger? = nil) -> ClipboardTextState {
        guard let r = PasteboardReader.readStable(pb, hints: hints, excluded: excluded, request: ReadRequest(text: false), ledger: ledger) else {
            return .unstable
        }
        if case .protected = r.status { return .protected }
        return .empty
    }

    /// パネルのプレビュー用。機密なら本文を出さない。
    public static func snippet(_ snippet: Snippet, state: ClipboardTextState, now: Date = Date()) -> String {
        switch state {
        case .text(let s): return SnippetExpander.preview(snippet.body, clipboard: s, now: now)
        case .empty, .unstable: return SnippetExpander.preview(snippet.body, clipboard: "（クリップボード）", now: now)
        case .protected: return "クリップボードの内容が機密扱いのため、プレビューしません（コピーも中止されます）。"
        }
    }
}

// MARK: - クリップボードへのコピー（準備 → 1回だけ書く）

/// コピーする内容。
public enum CopyContent: Equatable, Sendable {
    case snippet(Snippet)
    /// 履歴の項目（型 → データ）
    case item([String: Data])
}

public struct PreparedCopy: Equatable, Sendable {
    /// 書き込む内容（内部識別子は書き込み時に付ける）
    public let representations: [String: Data]
    /// 準備の基準にしたクリップボードの世代。書き込み直前に同じか確認する。
    public let sourceChangeCount: Int
}

public enum CopyPrepareOutcome: Equatable, Sendable {
    case ready(PreparedCopy)
    case blocked(reason: String)
}

/// `{{clipboard}}` の本文を読む前の判定（ClipboardCopier.clipboardGate）。
public enum ClipboardBodyGate: Equatable, Sendable {
    case blocked(reason: String)
    /// 機密でない。この世代の本文を読んでよい
    case open(changeCount: Int)
}

/// `{{clipboard}}` 用に読んだ本文（ClipboardCopier.fetchClipboardText）。
public enum ClipboardTextFetch: Equatable, Sendable {
    /// 読んだ本文と、その世代。テキストでない（画像・空・ファイルのコピー）ときは nil
    case text(String?, changeCount: Int)
    /// 判定した世代から変わっていた・読んでいる間に変わった（何も読まない・使わない）
    case changed
    /// 読む時点の型・出所の印で機密と分かった（本文は読んでいない）
    case protected
    /// 上限より大きい（本文は渡さない）
    case tooLarge

    /// 本文を使えないときの、利用者向けの理由。
    var blockedReason: String? {
        switch self {
        case .text: return nil
        case .changed: return ClipboardCopier.changedReason
        case .protected: return ClipboardCopier.protectedReason
        case .tooLarge:
            return "クリップボードの内容が大きすぎる（\(SnippetExpander.maxOutputBytes / 1024 / 1024) MB 超）ため、コピーしませんでした"
        }
    }
}

public enum CopyOutcome: Equatable, Sendable {
    case copied(changeCount: Int)
    /// 準備（画像の読み込みなど）の間に新しいコピーがあった。上書きしない。
    case clipboardChanged
    /// 書き込んだ直後に別のコピーが来た。そちらを残し、何も書き戻さない。
    case superseded
    /// 書き込みに失敗した。書き戻し（復元）はしない。
    case failed
}

/// 履歴・スニペットの「クリップボードへコピー」。
///
/// ここではユーザーが選んだ内容をクリップボードに1回書くだけで、元の内容の保存・復元はしない（復元が新しいコピーを消す問題は
/// 起きない）。v0.5 の「選んだら即ペースト」は、書き込みが済んだ後にアプリ側（CopyService → KeyOutput.pasteFromPanel）が
/// Core の InstantPaste で貼り付け先と書き込んだ世代を確かめてから ⌘V を送る。
///
/// - スニペットは、除外判定と `{{clipboard}}` の本文を同じ世代・同じ出所の手掛かり・共有の機密判定で読む。
///   機密クリップボードではスニペット全般（定型文を含む）を中止し、原本を読まず上書きもしない。
/// - `{{clipboard}}` の本文は3段階で扱う（v0.3 第3回レビュー 中3。本文の取得を呼び出し元＝UI のスレッドから切り離す）:
///   1. `clipboardGate`（メインスレッド）: 本文を読まず、今の世代 g が機密でないことだけを確かめる
///   2. `fetchClipboardText`（メインスレッド以外）: 世代が g のままのときだけ、g の本文を読む。上限を超える本文は渡さない
///   3. `prepare(…, fetched:)`（メインスレッド）: 今の世代をもう一度判定し、取得した世代と同じときだけ展開する
///   `prepare` に fetched を渡さなければ、同じ3段階をその場で続けて行う（テスト・単純な呼び出し用。アプリは使わない）。
/// - 書き込み直前に基準の世代のままか確かめ、待っている間の新しいコピーは上書きしない。
/// - 書き込み後に世代が変わっていたら（直後の別のコピー）、そちらを残す。
public final class ClipboardCopier {
    private let pb: PasteboardAccess

    public init(pasteboard: PasteboardAccess) { pb = pasteboard }

    static let changedReason = "クリップボードが変化中のため中止しました"
    static let protectedReason = "クリップボードの内容が機密扱いのため、スニペットを中止しました"

    /// スニペットの準備 1/3（メインスレッド）。本文は読まず、型・出所の印・手掛かり・共有の判定で、今の世代が機密で
    /// ないことだけを確かめる。機密でなければ、その世代を返す。
    public func clipboardGate(hints: SourceHints, excluded: Set<String>, ledger: ProtectionLedger? = nil) -> ClipboardBodyGate {
        guard let r = PasteboardReader.readStable(pb, hints: hints, excluded: excluded, request: ReadRequest(text: false), ledger: ledger) else {
            return .blocked(reason: Self.changedReason)
        }
        if case .protected = r.status { return .blocked(reason: Self.protectedReason) }
        return .open(changeCount: r.changeCount)
    }

    /// スニペットの準備 2/3。`clipboardGate` が返した世代の本文だけを読む。メインスレッド以外から呼べる
    /// （共有の判定 ledger には触れない。pb は、呼んでいる間ほかのスレッドから使わないこと）。
    ///
    /// 世代が gen のときだけ読み、型・出所の印による機密判定を本文より先にもう一度行う（PasteboardReader.read と同じ手順）。
    /// maxBytes を超える本文は返さない（展開の入力の上限）。
    public static func fetchClipboardText(_ pb: PasteboardAccess, changeCount gen: Int, excluded: Set<String>,
                                          maxBytes: Int = SnippetExpander.maxOutputBytes) -> ClipboardTextFetch {
        guard let r = PasteboardReader.read(pb, hints: SourceHints(frontmost: nil), excluded: excluded,
                                            request: ReadRequest(text: true), expecting: gen) else { return .changed }
        if case .protected = r.status { return .protected }
        // テキストでない（画像・空）クリップボードの {{clipboard}} は空文字（r.text は nil）
        if let t = r.text, t.utf8.count > maxBytes { return .tooLarge }
        return .text(r.text, changeCount: gen)
    }

    /// - Parameter baselineChangeCount: 履歴の項目を選んだ時点の世代（画像の読み込みを待つ間の新しいコピーを守る）。
    /// - Parameter transform: スニペットを展開した後の変換（前後の空白を除くなど）。履歴の項目は呼び出し側で変換済み。
    /// - Parameter fetched: `{{clipboard}}` を使うスニペットで、`clipboardGate` の後に `fetchClipboardText` で読んだ本文
    ///   （スニペットの準備 3/3）。渡されたときは、ここでは本文を読まない。
    public func prepare(
        _ content: CopyContent,
        baselineChangeCount: Int? = nil,
        hints: SourceHints,
        excluded: Set<String>,
        ledger: ProtectionLedger? = nil,
        now: Date = Date(),
        transform: TextTransform = .none,
        fetched: ClipboardTextFetch? = nil
    ) -> CopyPrepareOutcome {
        switch content {
        case .item(let reps):
            // 履歴のコピーは今のクリップボードを読まない（置き換えるだけ）
            return .ready(PreparedCopy(representations: reps, sourceChangeCount: baselineChangeCount ?? pb.changeCount))
        case .snippet(let snippet):
            // 取得の時点で使えないと分かっている（変わった・機密・大きすぎる）
            if snippet.usesClipboard, let reason = fetched?.blockedReason { return .blocked(reason: reason) }
            // 機密の判定は、本文を読む前・使う前に行う。{{clipboard}} を使わないスニペットは、この判定だけで本文を読まない
            // （v0.3 第2回レビュー 中2）
            let gen: Int
            switch clipboardGate(hints: hints, excluded: excluded, ledger: ledger) {
            case .blocked(let reason): return .blocked(reason: reason)
            case .open(let g): gen = g
            }
            var clipboard: String?
            if snippet.usesClipboard {
                let body = fetched ?? Self.fetchClipboardText(pb, changeCount: gen, excluded: excluded)
                // いま判定した世代の本文だけを使う（取得した後に別のコピーがあれば使わない）
                guard case .text(let text, gen) = body else { return .blocked(reason: body.blockedReason ?? Self.changedReason) }
                clipboard = text
            }
            // 展開後の大きさに上限を設ける（{{clipboard}} を何度も使うと桁違いに大きくなるため）。超えるならコピーしない
            guard let expanded = SnippetExpander.expand(snippet.body, clipboard: clipboard, now: now, maxBytes: SnippetExpander.maxOutputBytes) else {
                return .blocked(reason: "展開すると大きすぎる（\(SnippetExpander.maxOutputBytes / 1024 / 1024) MB 超）ため、コピーしませんでした")
            }
            let text = transform.apply(expanded)
            guard !text.isEmpty else { return .blocked(reason: "展開した結果が空のため、コピーしませんでした") }
            return .ready(PreparedCopy(representations: [PasteboardType.utf8Text: Data(text.utf8)], sourceChangeCount: gen))
        }
    }

    public func write(_ p: PreparedCopy) -> CopyOutcome {
        // 自分の書き込みを見分ける一回限りの印（他アプリのコピーには付かない）
        let nonce = Data(UUID().uuidString.utf8)
        var item = p.representations
        item[ClipboardFilter.ownMarkerType] = nonce
        let writtenGen: Int
        switch pb.replace(with: [item], ifChangeCount: p.sourceChangeCount) {
        case .changed: return .clipboardChanged
        case .failed: return .failed
        case .written(let g): writtenGen = g
        }
        // 読み戻し: 世代 → 項目 → 自分の印（本文より先）→ 本文 → 世代 の順に確かめる。別のコピーの本文は読まない
        let gen = pb.changeCount
        let items = pb.currentItems()
        guard pb.changeCount == gen else { return .superseded }
        guard items.count == 1, items[0].types.contains(ClipboardFilter.ownMarkerType),
              items[0].data(forType: ClipboardFilter.ownMarkerType) == nonce, pb.changeCount == gen else {
            return gen == writtenGen ? .failed : .superseded
        }
        let ok = p.representations.allSatisfy { items[0].data(forType: $0.key) == $0.value }
        guard pb.changeCount == gen else { return .superseded }
        return ok ? .copied(changeCount: gen) : .failed
    }
}
