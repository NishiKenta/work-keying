import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ImageIO
import UniformTypeIdentifiers
import WorkKeyingCore

// MARK: - NSPasteboard アダプタ

/// 取得した時点の世代に結び付いた NSPasteboardItem（世代が変わると中身は読めなくなる）。
final class SystemPasteboardItem: PasteboardItemAccess {
    private let item: NSPasteboardItem
    init(_ item: NSPasteboardItem) { self.item = item }
    var types: [String] { item.types.map(\.rawValue) }
    func data(forType type: String) -> Data? { item.data(forType: NSPasteboard.PasteboardType(type)) }
    func string(forType type: String) -> String? { item.string(forType: NSPasteboard.PasteboardType(type)) }
}

/// NSPasteboard.general の Core 用アダプタ。
///
/// NSPasteboard は、同時に1つのスレッドからだけ使う。普段はメインスレッドだけが使い、`{{clipboard}}` の本文を読む間だけ
/// CopyService の読み取り用キューに貸す（ClipboardMonitor.lendPasteboard 〜 reclaimPasteboard）。貸している間、
/// メインスレッドの監視・プレビュー・コピーはこのアダプタに触れない。
final class SystemPasteboard: PasteboardAccess, @unchecked Sendable {
    static let shared = SystemPasteboard()
    private let pb = NSPasteboard.general

    var changeCount: Int { pb.changeCount }

    func currentItems() -> [PasteboardItemAccess] {
        (pb.pasteboardItems ?? []).map(SystemPasteboardItem.init)
    }

    func replace(with items: [[String: Data]], ifChangeCount expected: Int) -> ReplaceResult {
        // 項目を先に用意し、消去の直前に基準の世代を確かめる（その間の新しいコピーを消さない）
        let objects: [NSPasteboardItem] = items.map { dict in
            let it = NSPasteboardItem()
            for (t, d) in dict { it.setData(d, forType: NSPasteboard.PasteboardType(t)) }
            return it
        }
        guard pb.changeCount == expected else { return .changed }
        // 全消去で得た世代が自分の世代（書き込み後に別のコピーが来ても、そちらの世代を自分のものとして返さない）
        let gen = pb.clearContents()
        guard objects.isEmpty || pb.writeObjects(objects) else { return .failed }
        return .written(changeCount: gen)
    }
}

// MARK: - クリップボード監視

/// changeCount をポーリングし、Core の ClipboardCapture（同一世代・除外判定先行）で取り込む。
/// 画像の変換・ハッシュ・保存はバックグラウンドの直列キューで行い、待ちの合計量に上限を設ける。
@MainActor
final class ClipboardMonitor {
    private let model: AppModel
    private let pb = SystemPasteboard.shared
    private var timer: Timer?
    private var lastChangeCount: Int
    private var recentApps = RecentAppTracker(window: 1.5)
    private var lastFront: String?
    private var ingest = ImageIngestQueue()
    private let imageQueue = DispatchQueue(label: "work-keying.images", qos: .utility)
    /// 世代ごとの機密判定。監視・プレビュー・スニペットのコピーで共有する（一度機密なら時間で許可に戻さない）。
    let ledger = ProtectionLedger()
    /// `{{clipboard}}` の本文をメインスレッド以外で読んでいる間は true（CopyService が切り替える）。
    /// その間、メインスレッドでは NSPasteboard に触れない（監視は次の回に回し、プレビューは本文なしの表示にし、
    /// 新しいコピーは受け付けない）。
    private(set) var isLendingPasteboard = false
    private var lentChangeCount = 0
    /// 再開した直後の1回は、取り込まずに判定だけを記録する（下の setPaused）
    private var judgeOnlyNextPoll = false

    init(model: AppModel) {
        self.model = model
        lastChangeCount = pb.changeCount
    }

    func start() {
        lastFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // 起動時に既にあるコピーは履歴に入れないが、機密判定だけは本文を読まずに記録しておく
        // （後でプレビュー・スニペットが使うときに、手掛かりの期限切れで許可へ変わらないように）
        ClipboardJudgement.prime(pb, hints: currentHints(), excluded: Set(model.settings.excludedBundleIDs), ledger: ledger)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                guard let self else { return }
                // 前のアプリを「直前の前面アプリ」に入れてから、前のアプリ時代のコピーを取り込む
                self.recentApps.didResignFront(self.lastFront, at: ProcessInfo.processInfo.systemUptime)
                self.lastFront = bundleID
                self.poll()
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer?.tolerance = 0.05
    }

    /// 履歴・スニペット・プレビューで共通に使う出所の手掛かり（読み取る時点の前面アプリ＋直前の前面アプリ）。
    /// パネルは前面アプリを切り替えないので、パネル表示中も前面アプリはコピー先のアプリのまま。
    func currentHints() -> SourceHints {
        SourceHints(frontmost: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                    recent: recentApps.recent(now: ProcessInfo.processInfo.systemUptime))
    }

    /// スニペットのプレビュー用。監視・コピーと同じ手掛かりと共有の機密判定で、機密かどうかだけを見る（本文は読まない）。
    func clipboardTextState() -> ClipboardTextState {
        guard !isLendingPasteboard else { return .unstable }
        return ClipboardPreview.metadataState(pb, hints: currentHints(), excluded: Set(model.settings.excludedBundleIDs), ledger: ledger)
    }

    /// 判定済みの世代 changeCount の本文を、これからメインスレッド以外で読む。reclaimPasteboard までメインスレッドでは
    /// NSPasteboard に触れない。
    func lendPasteboard(changeCount: Int) {
        isLendingPasteboard = true
        lentChangeCount = changeCount
    }

    /// 本文の読み取りが終わった（メインスレッドで呼ぶ）。読んでいる間に別のコピーがあったら、その世代は機密として記録する
    /// （コピーした時点の前面アプリで判定できなかったため。履歴にも入れない）。
    func reclaimPasteboard() {
        guard isLendingPasteboard else { return }
        isLendingPasteboard = false
        ClipboardJudgement.protectUnobserved(pb, since: lentChangeCount, ledger: ledger)
    }

    /// 自分のコピーだと確定した世代だけを読み飛ばす（それより新しい別アプリのコピーは取り込む）。
    /// 印（内部識別子）でも除外されるので、これは読み取りを省くためだけのもの。
    func skipOwnChange(_ gen: Int) {
        if lastChangeCount < gen { lastChangeCount = gen }
    }

    /// 処理中の画像の結果を捨てる（履歴の消去・画像保存 OFF・除外設定の変更時）。
    func invalidatePendingImages() { ingest.invalidate() }

    /// 一時停止中は取り込まない。再開したときは、停止中のコピーを取り込まずに今の世代から監視し直す
    /// （停止中のコピーの機密判定だけは、本文を読まずに記録する）。
    private(set) var isPaused = false
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        if paused {
            ingest.invalidate()
        } else {
            // 停止中の世代は判定済み（下の poll）。取り残しがあれば、判定だけ記録して読み飛ばす
            // （判定できなかった世代は読み飛ばさない。判定より先に「確認済み」にしないため）
            judgeOnlyNextPoll = true
            poll()
        }
    }

    func poll() {
        // 本文をメインスレッド以外で読んでいる間は触れない（読み終わった後の回で取り直す）
        guard !isLendingPasteboard else { return }
        if isPaused || judgeOnlyNextPoll {
            judgeOnlyNextPoll = false
            // 停止中も機密判定だけは普段と同じ時点で記録する（本文は読まず、履歴にも入れない）
            lastChangeCount = ClipboardJudgement.observeWhilePaused(pb, lastChangeCount: lastChangeCount, hints: currentHints(),
                                                                    excluded: Set(model.settings.excludedBundleIDs), ledger: ledger)
            return
        }
        let settings = model.settings
        let outcome = ClipboardCapture.capture(
            from: pb,
            lastChangeCount: lastChangeCount,
            hints: currentHints(),
            options: CaptureOptions(excludedBundleIDs: Set(settings.excludedBundleIDs),
                                    saveImages: model.canCaptureImages),
            ledger: ledger
        )
        if let settled = outcome.settledChangeCount { lastChangeCount = settled }
        guard case .captured(_, let payload, let source) = outcome else { return }
        let capturedAt = Date() // 並び順はコピーした時刻で決める（変換が終わった時刻ではない）
        switch payload {
        case .text(let s):
            if let item = ClipboardItem.fromText(s, sourceBundleID: source, now: capturedAt) { model.addToHistory(item) }
        case .image(let data, let isPNG):
            guard let ticket = ingest.admit(bytes: data.count) else { return } // 待ちが多すぎる
            let persister = model.historyPersister
            let job = ImageJob(data: data, isPNG: isPNG, store: model.store, persister: persister, source: source, capturedAt: capturedAt)
            let finish: @MainActor @Sendable (ClipboardItem?) -> Void = { [weak self] item in
                guard let self else { return }
                let valid = self.ingest.complete(ticket)
                guard let item else { return }
                // 変換中に履歴の保存が失敗し始めた・設定が変わった場合は使わない（書いた画像は回収する）
                if valid && self.model.canCaptureImages {
                    self.model.addToHistory(item)
                } else if let name = item.imageFileName {
                    persister.discard(name)
                }
            }
            imageQueue.async {
                let item = ImageStore.store(job)
                DispatchQueue.main.async { MainActor.assumeIsolated { finish(item) } }
            }
        }
    }
}

struct ImageJob: Sendable {
    let data: Data
    let isPNG: Bool
    let store: DataStore
    /// 画像を書く前に「未確定」として記録する（履歴に載らずに終了しても、次の起動で回収できるように）
    let persister: HistoryPersister
    let source: String?
    let capturedAt: Date
}

enum ImageStore {
    /// 検証済みの画像データを PNG にして 0600 で保存する（バックグラウンドで呼ぶ）。所有する images にだけ書く。
    /// デコード前にピクセル数、変換後にデータ量を確かめる。
    static func store(_ job: ImageJob) -> ClipboardItem? {
        guard let src = CGImageSourceCreateWithData(job.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              ImagePolicy.pixelsAllowed(width: w, height: h)
        else { return nil }
        var png = job.data
        if !job.isPNG {
            guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, cg, nil)
            guard CGImageDestinationFinalize(dest) else { return nil }
            png = out as Data
        }
        guard png.count <= ImagePolicy.maxImageBytes else { return nil }
        let name = UUID().uuidString + ".png"
        // 記録できなければ書かない（履歴に載らずに終了したとき回収できないため）
        guard job.persister.registerUnconfirmed(name) else { return nil }
        do { try job.store.writeImage(png, fileName: name) } catch { job.persister.discard(name); return nil }
        return ClipboardItem(kind: .image, imageFileName: name, imageWidth: w, imageHeight: h,
                             contentHash: "i:" + StableHash.hex(of: png), createdAt: job.capturedAt, sourceBundleID: job.source)
    }

    /// Image I/O でダウンサンプリングした画像（元画像を丸ごとデコードしない）。データは DataStore.readImage で読んだもの。
    static func downsampled(_ data: Data, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

// MARK: - 権限・アクセシビリティ

enum Permissions {
    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// 未許可ならシステムのダイアログを出す。
    @discardableResult
    static func requestAccessibility() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - キー送出

/// 合成キーイベントを作って送る部品。
/// イベントを送る関数は fileprivate で、このファイルの KeyOutput（送出の唯一の窓口）からしか呼べない。
enum KeySender {
    /// Work Keying が送った合成イベントの印（イベントタップで自分の送出を無視する）。
    static let syntheticMark: Int64 = 0x574B_4559

    /// キーを1回押す（key-down + key-up）。
    fileprivate static func post(combo: KeyCombo) -> Bool {
        let down = press(combo, down: true)
        let up = press(combo, down: false)
        return down && up
    }

    /// 修飾キー単体（Fn・右⌥ など）を押したときに立つフラグ（デバイス依存の左右ビットを含む）。
    static func modifierFlag(for keyCode: UInt32) -> CGEventFlags? {
        switch keyCode {
        case KeyCode.fn: return .maskSecondaryFn
        case KeyCode.leftCommand: return CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x08)
        case KeyCode.rightCommand: return CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
        case KeyCode.control: return CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x01)
        case KeyCode.rightControl: return CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x2000)
        case KeyCode.leftShift: return CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x02)
        case KeyCode.rightShift: return CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x04)
        case KeyCode.leftOption: return CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x20)
        case KeyCode.rightOption: return CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        default: return nil
        }
    }

    /// キーを1回押す（key-down + key-up）を、指定したプロセスにだけ届ける（CGEvent.postToPid）。
    /// HID のストリームには流さないので、送るまでに前面のアプリが変わっても、ほかのアプリには届かない
    /// （ダブルタップ・長押しの単押しの送り直し。v0.4 第2回レビュー 重大1）。両方のイベントを作れたときだけ送る。
    /// ⌘V（予約キー）は allowReserved のとき（ペースト専用の経路）だけ送る。
    fileprivate static func post(combo: KeyCombo, toPid pid: pid_t, allowReserved: Bool = false) -> Bool {
        guard AXIsProcessTrusted(), pid > 0, !KeyCode.modifierKeys.contains(combo.keyCode) else { return false }
        guard allowReserved || ShortcutValidator.sendRejection(combo) == nil else { return false }
        let src = CGEventSource(stateID: .combinedSessionState)
        let flags = cgFlags(fromCarbon: combo.modifiers)
        var events: [CGEvent] = []
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(combo.keyCode), keyDown: down) else { return false }
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: syntheticMark)
            events.append(e)
        }
        for e in events { e.postToPid(pid) }
        return true
    }

    /// キーを押す・離す（押しっぱなしの送出用）。修飾キー単体は flagsChanged で送る。
    /// 送れなかった（イベントを作れない・アクセシビリティが未許可）ときは false。
    fileprivate static func press(_ combo: KeyCombo, down: Bool) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let base = cgFlags(fromCarbon: combo.modifiers)
        // ソースは送出のたびにここで作る（スレッド間で共有しない）
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(combo.keyCode), keyDown: down) else { return false }
        if let flag = modifierFlag(for: combo.keyCode) {
            e.type = .flagsChanged
            e.flags = down ? base.union(flag) : base
        } else {
            e.flags = base
        }
        e.setIntegerValueField(.eventSourceUserData, value: syntheticMark)
        e.post(tap: .cghidEventTap)
        return true
    }

    /// パネルで選んだ項目の貼り付け（⌘V の key-down + key-up。v0.5 Instant Paste）。KeyOutput.pasteFromPanel だけが呼ぶ
    /// 専用の経路で、利用者が設定する「キー送出」（KeyOutput.sendOnce）からは ⌘V を送れない（予約のまま）。
    /// 合成の印を付け、Work Keying 自身のイベントタップ（ジェスチャー・カーソル速度・⌘ 空打ち）では取り込まない。
    fileprivate static func postPaste() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let src = CGEventSource(stateID: .combinedSessionState)
        var events: [CGEvent] = []
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(InstantPaste.combo.keyCode), keyDown: down) else { return false }
            e.flags = .maskCommand
            e.setIntegerValueField(.eventSourceUserData, value: syntheticMark)
            events.append(e)
        }
        for e in events { e.post(tap: .cghidEventTap) }
        return true
    }

    /// ショートカットの「ペースト」操作の ⌘V を、指定したプロセスにだけ届ける（v0.5.1 第1回レビュー 高。HID のストリームに
    /// 流さないので、照合の後に前面が変わっても別のアプリには入らない）。合成の印を付ける。両方のイベントを作れたときだけ送る。
    fileprivate static func postPaste(toPid pid: pid_t) -> Bool {
        post(combo: InstantPaste.combo, toPid: pid, allowReserved: true)
    }

    /// 左 Control を1回押す（「Control キーを2回押す」の1回分。key-down + key-up）。
    fileprivate static func tapDoubleControlKey() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let src = CGEventSource(stateID: .combinedSessionState)
        var events: [CGEvent] = []
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(KeyCombo.doubleControlKey.keyCode), keyDown: down) else { return false }
            e.type = .flagsChanged
            e.flags = down ? .maskControl : []
            e.setIntegerValueField(.eventSourceUserData, value: syntheticMark)
            events.append(e)
        }
        for e in events { e.post(tap: .cghidEventTap) }
        return true
    }

    static func cgFlags(fromCarbon m: UInt32) -> CGEventFlags {
        var f: CGEventFlags = []
        if m & KeyCombo.cmd != 0 { f.insert(.maskCommand) }
        if m & KeyCombo.shift != 0 { f.insert(.maskShift) }
        if m & KeyCombo.option != 0 { f.insert(.maskAlternate) }
        if m & KeyCombo.control != 0 { f.insert(.maskControl) }
        return f
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= KeyCombo.cmd }
        if flags.contains(.shift) { m |= KeyCombo.shift }
        if flags.contains(.option) { m |= KeyCombo.option }
        if flags.contains(.control) { m |= KeyCombo.control }
        return m
    }
}

/// キー送出の唯一の窓口（メインスレッド）。単発の送出・音声入力のトグル・Control 2回・英数/かな・ホールドのすべてがここを通る。
///
/// 同じ仮想キーコードへの競合を1か所で扱う（規則は Core の HoldLedger）:
/// - 押し続けているキーコードには、1回押し（key-down + key-up）を送らない。送る直前に毎回確かめる
///   （Control 2回の2回目のように、後から送る分も送る時点で確かめる）
/// - 同じキーコードを別の修飾キーで同時に押し続けない（⌃Space と ⌥Space など）
/// - 同じ組み合わせを複数の割り当てが押しているときは、最後の1つが離されるまで key-up を送らない
@MainActor
final class KeyOutput {
    static let shared = KeyOutput()

    enum Outcome: Equatable {
        case sent
        /// 送れなかった（イベントを作れない・アクセシビリティが未許可）
        case failed
        /// 同じキーコードを押し続けているので送らなかった（押し続けている組み合わせ）
        case blocked(KeyCombo)
    }

    private var holds = HoldLedger()
    /// 押し続けているキーが変わった（メニューバーのアイコンの「録音中」表示に使う）
    var onHoldChange: (() -> Void)?
    /// 音声入力などのキーを押し続けているか
    var isHolding: Bool { !holds.heldKeys.isEmpty }
    /// 割り当てごとの押しっぱなしの上限タイマー（離した通知が来ない場合でもキーを押したままにしない）
    private var holdTimers: [UUID: DispatchWorkItem] = [:]
    /// key-up を送れなかったキーの再試行
    private var upRetry: Timer?
    private static let maxHold: TimeInterval = 120
    private static let doubleControlInterval: TimeInterval = 0.08

    /// 押し続けている、同じキーコードの組み合わせ。
    private func held(sameKeyAs key: KeyCombo) -> KeyCombo? {
        holds.blocksSingleSend(of: key) ? holds.heldKeys.first { $0.keyCode == key.keyCode } : nil
    }

    /// キーを1回押す（key-down + key-up）。利用者が発動した新しい操作の入口なので、実行中の複数キーの送出（と貼り付けの
    /// 待ち）の残りを取り消してから送る（v0.5 第2回レビュー 中1: 単発のキーが別のルールの並びの途中に混ざらない）。
    func sendOnce(_ combo: KeyCombo) -> Outcome {
        sequences.willSend(.newAction)
        return sendStep(combo)
    }

    /// 1 個のキーを送る（複数キーの送出の各ステップと sendOnce が使う。取り消しはしない）。
    /// ⌘V（予約）は、どの割り当てからも送らない（貼り付けは pasteFromPanel の専用の経路だけ）。
    private func sendStep(_ combo: KeyCombo) -> Outcome {
        guard ShortcutValidator.sendRejection(combo) == nil else { return .failed }
        if let held = held(sameKeyAs: combo) { return .blocked(held) }
        return KeySender.post(combo: combo) ? .sent : .failed
    }

    /// 複数キーの送出の結果（最後のステップまで見てから知らせる）
    enum SequenceResult: Equatable {
        /// すべてのキーを送った
        case finished
        /// このキーを送れなかった（残りは送らない）
        case failed(KeyCombo, Outcome)
        /// 途中で取り消した（残りは送らない）
        case cancelled(KeySequenceGate.CancelReason)
    }

    /// 実行中の複数キーの送出（1 つだけ。新しく始めると前の残りは取り消す）
    private var sequences = KeySequenceGate()

    /// 2〜3 個のキーを順番に送る（v0.5。第1回レビュー 重大1）。
    ///
    /// 送出は従来どおり HID のストリームへ送る（OS・ほかのアプリのグローバルショートカットにも効くように）。そのかわり
    /// 1 つ目を送る前と、2 つ目以降を送る直前に毎回、次を確かめ、どれかに当たれば残りを送らない:
    /// - この送出がまだ最新か（新しい送出が始まった・登録を外した・一時停止で cancelSequences が呼ばれた）
    /// - 一時停止・素通し・学習・キーの記録の間でないか（isBlocked）
    /// - 元のルールが今も同じ内容で実行できるか（isRuleCurrent。変更・削除・無効化）
    /// - キー入力の受け取り先が、始めたときのアプリのままか（destination。同じ前面のまま別のアプリの入力欄へ移った場合も含む）
    /// 各キーは送る直前に、押し続けているキーとの競合も確かめる（sendOnce と同じ規則）。結果は最後に completion で知らせる。
    ///
    /// origin を渡すと、それを送り先として固定する（ダブルタップ・長押しの押下の宛先。押してから発動までの間に前面を切り替えて
    /// いたら、1 つ目を送る前に取り消す。v0.5 第2回レビュー 重大1）。渡さなければ、始めた時点の受け取り先。
    func sendSequence(_ keys: [KeyCombo], bindingID: UUID, origin: Int32? = nil, isRuleCurrent: @escaping @MainActor () -> Bool,
                      isBlocked: @escaping @MainActor () -> Bool, destination: @escaping @MainActor () -> Int32?,
                      completion: @escaping @MainActor (SequenceResult) -> Void) {
        let keys = Array(keys.prefix(KeySequence.maxKeys))
        guard !keys.isEmpty else { completion(.failed(KeyCombo(keyCode: KeyCode.space), .failed)); return }
        let run = sequences.begin(bindingID: bindingID, destination: origin.flatMap { $0 > 0 ? $0 : nil } ?? destination())
        step(0, keys, run: run, isRuleCurrent: isRuleCurrent, isBlocked: isBlocked, destination: destination, completion: completion)
    }

    private func step(_ i: Int, _ keys: [KeyCombo], run: KeySequenceGate.Run, isRuleCurrent: @escaping @MainActor () -> Bool,
                      isBlocked: @escaping @MainActor () -> Bool, destination: @escaping @MainActor () -> Int32?,
                      completion: @escaping @MainActor (SequenceResult) -> Void) {
        if case .cancel(let reason) = sequences.check(run, blocked: isBlocked(), ruleCurrent: isRuleCurrent(), destination: destination()) {
            sequences.finish(run)
            completion(.cancelled(reason))
            return
        }
        sequences.willSend(.step)
        let o = sendStep(keys[i])
        guard o == .sent else {
            sequences.finish(run)
            completion(.failed(keys[i], o))
            return
        }
        guard i + 1 < keys.count else {
            sequences.finish(run)
            completion(.finished)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + KeySequence.stepInterval) {
            MainActor.assumeIsolated {
                KeyOutput.shared.step(i + 1, keys, run: run, isRuleCurrent: isRuleCurrent, isBlocked: isBlocked,
                                      destination: destination, completion: completion)
            }
        }
    }

    /// 実行中の複数キーの送出の残り（と貼り付けの待ち）を取り消す（新しい操作を始める・ホットキーの登録を外す・一時停止・
    /// 素通し・終了）。
    func cancelSequences() { sequences.cancelAll() }

    // MARK: 選んだら即ペースト（v0.5 Instant Paste）

    enum PasteResult: Equatable {
        case pasted
        case copyOnly(InstantPaste.Fallback)
    }

    /// 貼り付けの待ちを複数キーの送出と同じ枠で扱うための ID（新しい送出・取り消しで、待っている貼り付けも取り消す）
    private static let pasteRunID = UUID()

    /// パネルで選んだ項目をクリップボードへ書いた後に、元のアプリへ ⌘V を送る（利用者がパネルで明示的に選んだときだけ）。
    ///
    /// 少し待ってから（パネルを閉じてキー入力が元のアプリへ戻るまで）、送る直前に snapshot で今の状態を読み、
    /// InstantPaste.decide が貼り付けてよいと決めたときだけ送る。待っている間に新しい操作・一時停止などで取り消されたら送らない。
    func pasteFromPanel(snapshot: @escaping @MainActor () -> InstantPaste.Snapshot,
                        completion: @escaping @MainActor (PasteResult) -> Void) {
        let run = sequences.begin(bindingID: Self.pasteRunID, destination: nil) // 前の送出の残りは取り消す（中1）
        DispatchQueue.main.asyncAfter(deadline: .now() + InstantPaste.initialDelay) {
            MainActor.assumeIsolated { KeyOutput.shared.pasteAttempt(0, run: run, snapshot: snapshot, completion: completion) }
        }
    }

    private func pasteAttempt(_ attempt: Int, run: KeySequenceGate.Run, snapshot: @escaping @MainActor () -> InstantPaste.Snapshot,
                              completion: @escaping @MainActor (PasteResult) -> Void) {
        guard sequences.isCurrent(run) else { completion(.copyOnly(.superseded)); return }
        switch InstantPaste.decide(snapshot(), attempt: attempt) {
        case .wait:
            DispatchQueue.main.asyncAfter(deadline: .now() + InstantPaste.retryInterval) {
                MainActor.assumeIsolated {
                    KeyOutput.shared.pasteAttempt(attempt + 1, run: run, snapshot: snapshot, completion: completion)
                }
            }
        case .copyOnly(let reason):
            sequences.finish(run)
            completion(.copyOnly(reason))
        case .paste:
            sequences.finish(run)
            // 同じキー（V）を押し続けている割り当てがあれば送らない（sendOnce と同じ規則）
            guard held(sameKeyAs: InstantPaste.combo) == nil, KeySender.postPaste() else {
                completion(.copyOnly(.sendFailed))
                return
            }
            completion(.pasted)
        }
    }

    /// ショートカットの「ペースト」操作（v0.5.1）。利用者がその操作をルールに明示的に割り当てて押したときだけ、パネルの
    /// 「選んだら即ペースト」と同じ専用の経路（KeySender.postPaste。合成の印付きで、Work Keying 自身のタップは取り込まない）で
    /// ⌘V を送る。「キーを送る」（sendOnce）からは今までどおり ⌘V を送れない（予約のまま）。
    /// 一時停止・素通し・学習・キーの記録の間（blocked）は送らない。同じキー（V）を押し続けている割り当てがあれば送らない。
    /// 送り先は pid のプロセスだけ（postToPid。v0.5.1 第1回レビュー 高: 照合の後に前面が変わっても別のアプリに貼り付けない）。
    func paste(blocked: Bool, toPid pid: pid_t) -> Outcome {
        sequences.willSend(.newAction) // 新しい操作（実行中の複数キーの送出・貼り付けの待ちの残りは取り消す）
        guard !blocked, pid > 0 else { return .failed }
        if let held = held(sameKeyAs: InstantPaste.combo) { return .blocked(held) }
        return KeySender.postPaste(toPid: pid) ? .sent : .failed
    }

    /// キーを1回押す（key-down + key-up）を、指定したプロセスにだけ届ける（単押しの送り直し）。
    /// 新しい操作として、実行中の複数キーの送出の残りは取り消す（中1）。
    func sendOnce(_ combo: KeyCombo, toPid pid: pid_t) -> Outcome {
        sequences.willSend(.newAction)
        guard ShortcutValidator.sendRejection(combo) == nil else { return .failed }
        if let held = held(sameKeyAs: combo) { return .blocked(held) }
        return KeySender.post(combo: combo, toPid: pid) ? .sent : .failed
    }

    /// 「Control キーを2回押す」を送る。2回目は少し後に送るので、送る時点でもう一度確かめる
    /// （その間に左 Control のホールドが始まっていたら、2回目は送らない）。
    func doubleControl() -> Outcome {
        sequences.willSend(.newAction) // 新しい操作（中1）
        let first = tapDoubleControlKey()
        guard first == .sent else { return first }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.doubleControlInterval) {
            MainActor.assumeIsolated { _ = KeyOutput.shared.tapDoubleControlKey() }
        }
        return .sent
    }

    private func tapDoubleControlKey() -> Outcome {
        if let held = held(sameKeyAs: .doubleControlKey) { return .blocked(held) }
        return KeySender.tapDoubleControlKey() ? .sent : .failed
    }

    /// owner（割り当て）が key を押し続ける。release(owner:) か上限時間で離す。
    func hold(_ key: KeyCombo, owner: UUID) -> Outcome {
        sequences.willSend(.newAction) // 新しい操作（中1。離す処理は取り消さない）
        release(owner: owner)
        switch holds.press(owner: owner, key: key) {
        case .conflict(let held):
            return .blocked(held)
        case .sendDown:
            guard KeySender.press(key, down: true) else {
                // key-down を送れなかった。押していない扱いに戻す（key-up も送らない）
                _ = holds.release(owner: owner)
                return .failed
            }
        case .shared:
            break
        }
        let work = DispatchWorkItem { MainActor.assumeIsolated { KeyOutput.shared.release(owner: owner) } }
        holdTimers[owner] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxHold, execute: work)
        onHoldChange?()
        return .sent
    }

    func release(owner: UUID) {
        holdTimers.removeValue(forKey: owner)?.cancel()
        if let key = holds.release(owner: owner) { sendUp(key) }
        onHoldChange?()
    }

    /// 押し続けているキーをすべて離す（ホットキーを登録し直す・一時停止する・終了するとき）。
    func releaseAll() {
        sequences.cancelAll() // 複数キーの送出の残りも送らない（v0.5 第1回レビュー 重大1）
        for (_, w) in holdTimers { w.cancel() }
        holdTimers.removeAll()
        for key in holds.releaseAll() { sendUp(key) }
        onHoldChange?()
    }

    /// key-up を送る。送れなければ（権限の失効など）覚えておき、送れるまで1秒ごとに再試行する。
    private func sendUp(_ key: KeyCombo) {
        if KeySender.press(key, down: false) {
            holds.upSucceeded(key)
            return
        }
        holds.upFailed(key)
        guard upRetry == nil else { return }
        upRetry = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { KeyOutput.shared.retryUps() }
        }
    }

    private func retryUps() {
        for k in holds.pendingUps where KeySender.press(k, down: false) { holds.upSucceeded(k) }
        if holds.pendingUps.isEmpty {
            upRetry?.invalidate()
            upRetry = nil
        }
    }
}

// MARK: - クリップボードへコピー

/// パネルを開く直前の貼り付け先（v0.5 Instant Paste）。開いた時点の前面のアプリと、そのアプリでフォーカスのあるウィンドウ。
@MainActor
struct PanelPasteTarget {
    let origin: InstantPaste.Origin?
    /// フォーカスのあるウィンドウ（アクセシビリティで取れたときだけ）。貼る直前に同じウィンドウかを確かめる
    let focusedWindow: AXUIElement?

    /// 今の前面のアプリを記録する（パネルを開く直前に呼ぶ。パネルは前面を奪わないので、開いた後でも同じ値になる）。
    static func capture() -> PanelPasteTarget {
        guard let app = NSWorkspace.shared.frontmostApplication else { return PanelPasteTarget(origin: nil, focusedWindow: nil) }
        let origin = InstantPaste.Origin(pid: app.processIdentifier, bundleID: app.bundleIdentifier, name: app.localizedName)
        return PanelPasteTarget(origin: origin, focusedWindow: Self.focusedWindow(pid: app.processIdentifier))
    }

    /// そのアプリのフォーカスのあるウィンドウ（応答の遅いアプリで待たないよう、短い時間上限で問い合わせる）。
    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        guard pid > 0, AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement) // 型は上で確かめた
    }

    /// 開いたときのウィンドウと同じか（どちらかが取れないときは、アプリとフォーカスの照合に任せて true）。
    func focusedWindowUnchanged() -> Bool {
        guard let before = focusedWindow, let pid = origin?.pid, let now = Self.focusedWindow(pid: pid) else { return true }
        return CFEqual(before, now)
    }
}

/// 履歴・スニペットを選んだときの処理。クリップボードへコピーし、パネルから自動ペーストを頼まれたときだけ、続けて元のアプリへ
/// ⌘V を送る（v0.5 Instant Paste。送る前の確認は Core の InstantPaste、送出は KeyOutput.pasteFromPanel の専用の経路）。
/// 自分の書き込みには内部の印を付けるので、貼り付けたスニペットが履歴に重複して積まれることはない（ClipboardMonitor が読み飛ばす）。
///
/// 1. 画像はファイルをバックグラウンドで読む（選んだ時点の世代を基準にし、待つ間の新しいコピーは上書きしない）
/// 2. スニペットは ClipboardCopier.prepare — 除外判定と本文を同じ世代・監視と同じ手掛かり・共有の機密判定で読む（機密なら中止）。
///    `{{clipboard}}` を使うスニペットは、機密の判定（メインスレッド）→ 本文の取得（読み取り用のキュー）→ 展開と書き込み
///    （メインスレッド）の順に行い、本文の取得でメインスレッドを待たせない（大きな本文・応答の遅い提供元。v0.3 第3回レビュー 中3）
/// 3. 1回だけ書く。元の内容の保存・復元はしない（貼り付けた後もクリップボードには選んだ内容が残る）
@MainActor
final class CopyService {
    private let model: AppModel
    private let monitor: ClipboardMonitor
    private let copier = ClipboardCopier(pasteboard: SystemPasteboard.shared)
    private var token = OperationToken()
    private let fileQueue = DispatchQueue(label: "work-keying.copy-files", qos: .userInitiated)
    /// `{{clipboard}}` の本文を読むキュー（直列。読んでいる間、メインスレッドは NSPasteboard に触れない）
    private let clipboardQueue = DispatchQueue(label: "work-keying.clipboard-text", qos: .userInitiated)

    init(model: AppModel, monitor: ClipboardMonitor) {
        self.model = model
        self.monitor = monitor
    }

    func copy(_ entry: PanelEntry, transform: TextTransform = .none, paste: PanelPasteTarget? = nil) {
        // 前のスニペットがクリップボードの本文を読んでいる間は、NSPasteboard に触れずに断る
        guard !monitor.isLendingPasteboard else {
            Toast.show("前のスニペットがクリップボードを読み取り中です。少し待ってから、もう一度試してください", symbol: "hourglass")
            return
        }
        let op = token.begin() // 前の読み込み待ちは無効になる
        let baseline = SystemPasteboard.shared.changeCount
        loadContent(entry, transform: transform) { [weak self] content, touchID in
            guard let self, self.token.isCurrent(op) else { return }
            guard let content else {
                Toast.show(transform == .trimmed ? "空白を除くと空になるため、コピーしませんでした" : "履歴の内容を読み込めませんでした",
                           symbol: "exclamationmark.triangle.fill")
                return
            }
            guard case .snippet(let snippet) = content, snippet.usesClipboard else {
                self.finish(content, fetched: nil, baseline: touchID == nil ? nil : baseline, touchID: touchID, transform: transform, paste: paste)
                return
            }
            // {{clipboard}}: 1/3 本文を読まずに、機密でないことだけを確かめる
            let excluded = Set(self.model.settings.excludedBundleIDs)
            switch self.copier.clipboardGate(hints: self.monitor.currentHints(), excluded: excluded, ledger: self.monitor.ledger) {
            case .blocked(let reason):
                Toast.show(reason, symbol: "lock.fill")
            case .open(let gen):
                // 2/3 判定した世代の本文を、メインスレッド以外で読む（読んでいる間、メインスレッドは NSPasteboard に触れない）
                let monitor = self.monitor
                let pb = SystemPasteboard.shared
                monitor.lendPasteboard(changeCount: gen)
                self.clipboardQueue.async {
                    let fetched = ClipboardCopier.fetchClipboardText(pb, changeCount: gen, excluded: excluded)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            monitor.reclaimPasteboard()
                            // 3/3 今の世代をもう一度判定し、取得した世代と同じときだけ展開して書く
                            guard self.token.isCurrent(op) else { return } // 待っている間に次の項目を選んだ
                            self.finish(content, fetched: fetched, baseline: nil, touchID: nil, transform: transform, paste: paste)
                        }
                    }
                }
            }
        }
    }

    /// 準備（機密の判定・展開）をして、1回だけ書く。
    private func finish(_ content: CopyContent, fetched: ClipboardTextFetch?, baseline: Int?, touchID: UUID?, transform: TextTransform,
                        paste: PanelPasteTarget?) {
        let prep = copier.prepare(
            content,
            baselineChangeCount: baseline,
            hints: monitor.currentHints(),
            excluded: Set(model.settings.excludedBundleIDs),
            ledger: monitor.ledger,
            transform: transform,
            fetched: fetched
        )
        guard case .ready(let prepared) = prep else {
            if case .blocked(let reason) = prep { Toast.show(reason, symbol: "lock.fill") }
            return
        }
        switch copier.write(prepared) {
        case .copied(let gen):
            monitor.skipOwnChange(gen)
            if let touchID { model.touch(touchID) }
            let copied = touchID == nil ? "スニペットをコピーしました" : transform.doneMessage
            guard let paste else {
                HUD.success(copied, symbol: "doc.on.clipboard.fill")
                return
            }
            let pasted = touchID == nil ? "スニペットを貼り付けました" : transform.pastedMessage
            KeyOutput.shared.pasteFromPanel(snapshot: { Self.pasteSnapshot(paste, writtenChangeCount: gen) }) { result in
                switch result {
                case .pasted: HUD.success(pasted, symbol: "doc.on.clipboard.fill")
                case .copyOnly(let reason):
                    if let message = reason.message {
                        Toast.show(message, symbol: "doc.on.clipboard")
                    } else {
                        HUD.success(copied, symbol: "doc.on.clipboard.fill")
                    }
                }
            }
        case .clipboardChanged:
            Toast.show("読み込み中に新しいコピーがあったため中止しました", symbol: "exclamationmark.triangle.fill")
        case .superseded:
            Toast.show("直後に別のコピーがあったため、そちらを残しました", symbol: "exclamationmark.triangle.fill")
        case .failed:
            Toast.show("クリップボードへのコピーに失敗しました", symbol: "exclamationmark.triangle.fill")
        }
    }

    /// 貼り付ける直前の状態（Core の InstantPaste.decide に渡す）。
    private static func pasteSnapshot(_ target: PanelPasteTarget, writtenChangeCount gen: Int) -> InstantPaste.Snapshot {
        let app = target.origin.flatMap { NSRunningApplication(processIdentifier: $0.pid) }
        return InstantPaste.Snapshot(
            origin: target.origin,
            originRunning: app.map { !$0.isTerminated } ?? false,
            originBundleIDNow: app?.bundleIdentifier,
            frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            focusedPID: FocusedApp.pid(),
            ownPID: ProcessInfo.processInfo.processIdentifier,
            ownWindowIsKey: NSApp.keyWindow != nil,
            accessibilityTrusted: Permissions.accessibilityTrusted,
            blocked: HotKeyCenter.shared.isBlocked,
            clipboardUnchanged: SystemPasteboard.shared.changeCount == gen,
            focusedWindowUnchanged: target.focusedWindowUnchanged()
        )
    }

    /// スニペットをショートカットから直接コピーする（パネルなし）。
    func copySnippet(id: UUID) {
        guard let s = model.snippets.first(where: { $0.id == id }) else { NSSound.beep(); return }
        copy(.snippet(s))
    }

    /// 書き込む内容を用意する。画像ファイルの読み込みはバックグラウンドで行う。
    private func loadContent(_ entry: PanelEntry, transform: TextTransform,
                             completion: @escaping @MainActor @Sendable (CopyContent?, UUID?) -> Void) {
        switch entry {
        case .snippet(let s):
            completion(.snippet(s), nil)
        case .clip(let item):
            switch item.kind {
            case .text, .url:
                // 書式なし・空白を除く変換は Core（CopyRepresentations）で行う
                guard let reps = CopyRepresentations.text(for: item, transform: transform) else { completion(nil, nil); return }
                completion(.item(reps), item.id)
            case .image:
                guard let name = item.imageFileName, model.store.imagesAvailable else { completion(nil, nil); return }
                let id = item.id
                let store = model.store
                fileQueue.async {
                    let data = store.readImage(name) // 確認済みの images から、リンクをたどらずに読む
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { completion(data.map { .item([PasteboardType.png: $0]) }, id) }
                    }
                }
            }
        }
    }
}

// MARK: - グローバルホットキー（Carbon。アクセシビリティ権限なしで動く）

/// ショートカットの受け取り口。
///
/// - 単押しのルールは Carbon のホットキーを排他で登録する（ほかのアプリの同じホットキーへは通知させない）。ほかのアプリが
///   先に排他で登録していたら失敗として表示し、次の同期で登録し直す（共有での登録には切り替えない。v0.4 第2回レビュー 中1）
/// - ダブルタップ・長押しのルールは Carbon に登録せず、GestureKeyTap（HID の段階のイベントタップ）で扱う
/// - 前面のアプリに合わせて登録を差し替える（アプリ別の有効範囲。「指定アプリでは無効」のアプリにはキーがそのまま届く）
/// - 一時停止・素通し・キーの記録の間は、どの受け取り口もキーを取り込まない（onCaptureChange でカーソル速度にも伝える）
@MainActor
final class HotKeyCenter: ObservableObject {
    private struct Registered {
        let ref: EventHotKeyRef
        let regID: UInt32
        let binding: ShortcutBinding
    }

    /// 登録中のキー → 登録
    private var registered: [KeyCombo: Registered] = [:]
    /// 登録 ID → 割り当て。ID は登録のたびに増やし使い回さない（登録し直す前のイベントを新しいルールに対応付けない）
    private var registry = HotKeyRegistry<ShortcutBinding>()
    /// 今あるスニペットの ID（削除済みのスニペットを指すルールは登録しない）
    private var lastSnippetIDs: Set<UUID>?
    private var handlerInstalled = false
    /// 押した（true）・離した（false）。離した通知はホールド式の音声入力で使う
    var onAction: ((ShortcutBinding, Bool) -> Void)?
    /// すべての登録を外す直前（押し続けているキーを離すため）
    var willUnregister: (() -> Void)?
    /// 1つのルールの登録を外した（前面のアプリが変わった・設定を変えた）。そのルールが押し続けているキーを離すため
    var didUnregisterBinding: ((UUID) -> Void)?
    /// キーを取り込むか（一時停止・素通し・キーの記録の間は false）が変わった
    var onCaptureChange: ((Bool) -> Void)?
    /// 前面のアプリ（アプリ別の有効範囲の判定・送り直し先の確認に使う）
    var frontmost: () -> (bundleID: String?, pid: Int32) = {
        let app = NSWorkspace.shared.frontmostApplication
        return (app?.bundleIdentifier, app?.processIdentifier ?? 0)
    }
    /// macOS が登録を拒否した割り当てと、その理由（設定画面に表示する。設定上の衝突とは別）
    @Published private(set) var failures: [UUID: String] = [:]
    var failedIDs: Set<UUID> { Set(failures.keys) }
    /// ダブルタップ・長押しのルールがあるのに、イベントタップを使えない（アクセシビリティが未許可）
    @Published private(set) var gestureUnavailable = false
    /// ホットキーの受け取り口を用意できなかった（すべてのショートカットが反応しない）
    @Published private(set) var handlerFailed = false
    /// キーの録音中は登録しない。録音が終わったら最後の設定で登録し直す
    private(set) var isSuspended = false
    /// 一時停止中（メニューバーの「一時停止」）は登録しない。再開で最後の設定を登録し直す
    private(set) var isPaused = false
    /// 素通し中（メニューバーの「ショートカットを素通し」。キーはそのまま前面のアプリへ届く）
    @Published private(set) var isPassThrough = false
    private var lastSettings: AppSettings?

    static let shared = HotKeyCenter()

    /// 相手のアプリに仮想キーを覚えさせている（「3 秒後に送信」の待ち時間と送った直後。v0.5）
    private(set) var isTeaching = false

    /// キーを取り込まない状態か（録音中・一時停止中・素通し中・相手のアプリにキーを覚えさせている間）
    var isBlocked: Bool { isSuspended || isPaused || isPassThrough || isTeaching }

    /// 利用者が止めている状態か（録音中・一時停止中・素通し中）。学習送信そのものが止めている状態（isTeaching）は含めない
    /// （学習送信の開始・発火の確認に使う。v0.5 第2回レビュー 中2）。
    var isStopped: Bool { isSuspended || isPaused || isPassThrough }

    /// このルールを今も実行してよいか（取り込みを止めていない・今の設定に同じ内容で残っていて実行できる・今の前面のアプリが
    /// ルールの範囲に入っている）。押下・タイマーが届いた時点と、複数キーの各ステップの前に確かめ、無効化・削除・変更された
    /// 古いルール（v0.4 第2回レビュー 中2）や、範囲外のアプリへ切り替えた後（v0.5 第2回レビュー 重大1）では実行しない。
    func isCurrent(_ b: ShortcutBinding) -> Bool {
        guard !isBlocked, let lastSettings else { return false }
        return b.isStillCurrent(in: lastSettings, snippetIDs: lastSnippetIDs) && b.scope.allows(frontmostBundleID: frontmost().bundleID)
    }

    /// 問題（予約キー・合成キーとの衝突・重複・危険な URL など）のある割り当ては登録しない（ShortcutValidator.isRunnable）。
    func register(_ settings: AppSettings, snippetIDs: Set<UUID>? = nil) {
        lastSettings = settings
        if let snippetIDs { lastSnippetIDs = snippetIDs }
        sync()
    }

    /// 今の設定・前面のアプリで登録すべきものに合わせる（変わったキーだけを外す・登録する）。
    func sync() {
        guard let settings = lastSettings else { return }
        let front = frontmost()
        var runnable: [ShortcutBinding] = []
        var claimed = Set<KeyCombo>()
        for b in settings.bindings where ShortcutValidator.isRunnable(b, in: settings, snippetIDs: lastSnippetIDs) && !claimed.contains(b.combo) {
            claimed.insert(b.combo) // 範囲外でも、同じキーの下のルールに譲らない（上にあるものが有効、の規則のまま）
            runnable.append(b)
        }
        let gestures = runnable.filter(\.usesEventTap)
        // ダブルタップ・長押し（範囲の判定はタップの中で、押した時点の前面のアプリで行う）
        let tapOK = GestureKeyTap.shared.apply(rules: isBlocked ? [] : gestures, enabled: !isBlocked, front: front)
        let unavailable = !isBlocked && !gestures.isEmpty && !tapOK
        if gestureUnavailable != unavailable { gestureUnavailable = unavailable }
        guard !isBlocked else { return }
        installHandlerIfNeeded()
        var desired: [KeyCombo: ShortcutBinding] = [:]
        for b in runnable where !b.usesEventTap && b.isActive(frontmostBundleID: front.bundleID) { desired[b.combo] = b }
        for (combo, r) in registered where desired[combo] != r.binding {
            unregister(combo)
        }
        let ids = Set(runnable.map(\.id))
        var newFailures = failures.filter { ids.contains($0.key) }
        for (combo, b) in desired where registered[combo] == nil {
            let id = registry.add(b)
            let r = registerHotKey(combo, id: id)
            if let message = ConflictHints.registrationFailure(status: Int32(r.status)) {
                // 失敗したキーは登録しないまま。次の同期（前面のアプリの切り替え・設定の変更）でもう一度試す
                registry.remove(id)
                newFailures[b.id] = message
            } else if let ref = r.ref {
                registered[combo] = Registered(ref: ref, regID: id, binding: b)
                newFailures[b.id] = nil
            }
        }
        if failures != newFailures { failures = newFailures }
    }

    /// 排他で登録する（ほかのアプリの同じホットキーへは通知させない。ほかのアプリが先に排他で登録していれば失敗する）。
    private func registerHotKey(_ combo: KeyCombo, id: UInt32) -> (status: OSStatus, ref: EventHotKeyRef?) {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x574B_4559), id: id) // 'WKEY'
        let options = OptionBits(kEventHotKeyExclusive)
        let status = RegisterEventHotKey(combo.keyCode, combo.modifiers, hkID, GetApplicationEventTarget(), options, &ref)
        return (status, status == noErr ? ref : nil)
    }

    /// 1つのキーの登録を外す。
    private func unregister(_ combo: KeyCombo) {
        guard let r = registered.removeValue(forKey: combo) else { return }
        UnregisterEventHotKey(r.ref)
        registry.remove(r.regID)
        didUnregisterBinding?(r.binding.id)
    }

    /// 一時停止する（すべてのホットキーを外し、押し続けているキーを離す）・再開する（最後の設定で登録し直す）。
    func setPaused(_ paused: Bool) {
        if paused { KeyTeacher.shared.cancel() } // 学習送信も取り消す（v0.5 第1回レビュー 中1）
        guard paused != isPaused else { return }
        isPaused = paused
        blockedChanged()
    }

    /// 素通しにする（すべてのショートカットを外し、キーを前面のアプリへそのまま届ける）・やめる。
    func setPassThrough(_ on: Bool) {
        if on { KeyTeacher.shared.cancel() }
        guard on != isPassThrough else { return }
        isPassThrough = on
        blockedChanged()
    }

    /// 相手のアプリにキーを覚えさせている間は、すべてのショートカットを外す（送った仮想キー・設定中に押したキーで
    /// Work Keying のルールが動き、音声入力などが始まらないように。v0.5）。
    func setTeaching(_ on: Bool) {
        guard on != isTeaching else { return }
        isTeaching = on
        blockedChanged()
    }

    /// 設定画面でキーを記録している間は、すべてのショートカットを外す。
    func suspend() {
        KeyTeacher.shared.cancel() // キーの記録を始めたら学習送信も取り消す（v0.5 第2回レビュー 中2）
        guard !isSuspended else { return }
        isSuspended = true
        blockedChanged()
    }

    /// 記録が終わった。最後の設定で登録し直す。
    func resume() {
        guard isSuspended else { return }
        isSuspended = false
        blockedChanged()
    }

    private func blockedChanged() {
        if isBlocked { unregisterAll() }
        sync()
        onCaptureChange?(!isBlocked)
    }

    private func unregisterAll() {
        willUnregister?()
        for (_, r) in registered { UnregisterEventHotKey(r.ref) }
        registered.removeAll()
        registry.removeAll()
    }

    fileprivate func fire(id: UInt32, pressed: Bool) {
        if let b = registry.value(for: id) { onAction?(b, pressed) }
    }

    private func installHandlerIfNeeded() {
        guard !handlerInstalled else { return }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hkID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            let id = hkID.id
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            DispatchQueue.main.async { MainActor.assumeIsolated { HotKeyCenter.shared.fire(id: id, pressed: pressed) } }
            return noErr
        }, specs.count, &specs, nil, nil)
        // 失敗したら次の登録でもう一度試す（成功するまで handlerInstalled を立てない）
        handlerInstalled = status == noErr
        if handlerFailed != (status != noErr) { handlerFailed = status != noErr }
    }
}

// MARK: - Command 空打ちで 英数 / かな

/// CGEventTap で左右 Command の単独押しを検出する（アクセシビリティ権限が必要）。
/// タップはメインの RunLoop に置き、状態はすべてメインで扱う。判定は Core の CommandKanaDetector。
@MainActor
final class CommandKanaTap {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var detector = CommandKanaDetector()
    private(set) var isRunning = false
    /// 持ち主が動かしている（start が成功し、stop していない）。作り直しに失敗してタップが無い間も true のまま、定期的な確認で
    /// 作り直しを続ける（v0.6.1 第1回レビュー 中2）
    private var wanted = false
    /// 復旧（定期の確認・停止の通知）を1つずつ行う（どちらもメインで動くが、定期の確認が先に動かし直した後に遅れて届いた
    /// 停止の通知で、候補をもう一度捨てない。v0.6.1 第3回レビュー 中1）
    private let gate = TapRecoveryGate()

    static let shared = CommandKanaTap()

    // IOKit のデバイス依存フラグ（左右 Command）
    private static let leftCmdMask: UInt64 = 0x0000_0008
    private static let rightCmdMask: UInt64 = 0x0000_0010

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        detector.reset()
        let types: [CGEventType] = [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, _ in
                // メイン RunLoop で呼ばれる
                MainActor.assumeIsolated { CommandKanaTap.shared.handle(type: type, event: event) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil
        ) else { return false }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isRunning = true
        wanted = true
        return true
    }

    func stop() {
        wanted = false
        teardown()
    }

    /// 今のタップを外す（作り直しの前にも使う。wanted は変えない）。
    private func teardown() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        isRunning = false
        detector.reset()
    }

    /// 止まっていたら動かし直す（v0.6.1。定期的な確認から呼ぶ）。止まっていた間の入力は取りこぼしているので、動かし直す前に
    /// 候補を捨てる。再開・作り直しに失敗したら .failed（次の確認でもう一度試す。v0.6.1 第1回レビュー 中1・中2）。
    @discardableResult
    func recoverIfNeeded() -> TapRecoveryResult {
        gate.recover(
            probe: { (wanted: wanted, hasTap: tap != nil, isValid: tap.map { CFMachPortIsValid($0) } ?? false,
                      isEnabled: tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false) },
            reset: { _ = detector.handle(.tapDisabled, time: 0) },
            reenable: {
                guard let tap else { return false }
                CGEvent.tapEnable(tap: tap, enable: true)
                return CGEvent.tapIsEnabled(tap: tap)
            },
            recreate: {
                teardown()
                return start()
            })
    }

    private func handle(type: CGEventType, event: CGEvent) {
        let tapEvent: CommandKanaDetector.TapEvent
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // 無効化中のイベントは失われているので、候補を捨ててから再開する（定期の確認が先に動かし直していたら何もしない）
            gate.disabledNotice(
                isCurrent: { tap != nil },
                isEnabled: { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? true },
                reset: { _ = detector.handle(.tapDisabled, time: 0) },
                reenable: { if let tap { CGEvent.tapEnable(tap: tap, enable: true) } })
            return
        case .flagsChanged:
            if event.getIntegerValueField(.eventSourceUserData) == KeySender.syntheticMark { return }
            let flags = event.flags
            let others = flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn])
            tapEvent = .flagsChanged(
                keyCode: UInt32(event.getIntegerValueField(.keyboardEventKeycode)),
                leftDown: flags.rawValue & Self.leftCmdMask != 0,
                rightDown: flags.rawValue & Self.rightCmdMask != 0,
                otherModifiers: !others.isEmpty
            )
        case .keyDown:
            if event.getIntegerValueField(.eventSourceUserData) == KeySender.syntheticMark { return }
            tapEvent = .keyDown
        case .keyUp:
            if event.getIntegerValueField(.eventSourceUserData) == KeySender.syntheticMark { return }
            tapEvent = .keyUp
        default:
            tapEvent = .pointer
        }
        switch detector.handle(tapEvent, time: ProcessInfo.processInfo.systemUptime) {
        // 英数/かな も送出の窓口を通す（同じキーを押し続けている間は送らない）
        case .eisu: _ = KeyOutput.shared.sendOnce(KeyCombo(keyCode: KeyCode.jisEisu))
        case .kana: _ = KeyOutput.shared.sendOnce(KeyCombo(keyCode: KeyCode.jisKana))
        case nil: break
        }
    }
}

// MARK: - 小さな通知（トースト）

/// エラー・注意の通知。v0.3 から HUD（ガラスのカプセル・フォーカスを奪わない）で出す。設定の HUD の ON/OFF に関係なく出す。
@MainActor
enum Toast {
    static func show(_ message: String, symbol: String = "info.circle.fill") {
        HUD.notice(message, symbol: symbol)
    }
}

// MARK: - アプリの検索・起動・前面化

/// Bundle ID・選んだ場所・アプリ名でアプリを探し、起動・前面化する（解決の規則は Core の AppResolver）。
/// 起動・前面化の結果は完了ハンドラーで返す（失敗を成功として表示しない）。
@MainActor
enum AppLocator {
    /// アプリ名で探す場所（/Applications・~/Applications・システムのアプリ）
    static var searchDirectories: [URL] {
        [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/Applications/Utilities"),
         URL(fileURLWithPath: "/System/Applications"), URL(fileURLWithPath: "/System/Applications/Utilities"),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    }

    static var resolver: AppResolver {
        AppResolver(lookupBundleID: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
                    bundleIDAt: { Bundle(url: $0)?.bundleIdentifier },
                    exists: { FileManager.default.fileExists(atPath: $0.path) },
                    searchDirectories: searchDirectories,
                    isBundle: isBundleDirectory)
    }

    /// アプリのバンドルの実体か（リンクをたどった先のフォルダで、Info.plist がアプリのものとして読め、実行ファイルがある。
    /// Info.plist があるだけでは認めない。v0.4 第3回レビュー 中4）
    nonisolated static func isBundleDirectory(_ url: URL) -> Bool { AppBundleCheck.isApplicationBundle(at: url) }

    static func url(bundleID: String, name: String, path: String = "") -> URL? {
        resolver.resolve(bundleID: bundleID, name: name, path: path)
    }

    /// 起動中のアプリ。Bundle ID があれば ID だけで探す（同名の別アプリを使わない）。
    static func running(bundleID: String, name: String, path: String = "") -> NSRunningApplication? {
        let id = bundleID.trimmingCharacters(in: .whitespaces)
        // 選んだ場所のアプリが使えるなら、その場所で起動しているものだけを探す（同じ ID の別コピーは使わない）
        if resolver.prefersPickedPath(bundleID: id, path: path) {
            let target = URL(fileURLWithPath: path)
            return NSWorkspace.shared.runningApplications.first { $0.bundleURL.map { AppResolver.samePlace($0, target) } ?? false }
        }
        if !id.isEmpty { return NSRunningApplication.runningApplications(withBundleIdentifier: id).first }
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.localizedName == n || $0.bundleURL?.deletingPathExtension().lastPathComponent == n }
    }

    static func isRunning(bundleID: String, name: String, path: String = "") -> Bool { running(bundleID: bundleID, name: name, path: path) != nil }

    /// 前面に出す（起動していなければ起動）。結果（成功・失敗の理由）を完了ハンドラーで返す。
    static func activate(bundleID: String, name: String, path: String = "", completion: @escaping @MainActor (String?) -> Void) {
        if let app = running(bundleID: bundleID, name: name, path: path) {
            app.unhide()
            completion(app.activate(options: [.activateAllWindows]) ? nil : "\(displayName(name, bundleID)) を前面にできませんでした")
            return
        }
        open(bundleID: bundleID, name: name, path: path, activates: true) { _, error in completion(error) }
    }

    /// 既に前面なら隠す（もう一度押すと元のアプリに戻れる）。それ以外は前面に出す。失敗は通知する。
    static func toggleFront(bundleID: String, name: String, path: String = "") {
        if let app = running(bundleID: bundleID, name: name, path: path), app.isActive {
            app.hide()
            return
        }
        activate(bundleID: bundleID, name: name, path: path) { error in
            if let error { NSSound.beep(); Toast.show(error, symbol: "exclamationmark.triangle.fill") }
        }
    }

    /// 前面にせずに起動する（音声入力アプリをキーで呼び出す前の準備）。
    static func launchInBackground(bundleID: String, name: String, completion: @escaping @MainActor (String?) -> Void) {
        open(bundleID: bundleID, name: name, path: "", activates: false) { _, error in completion(error) }
    }

    /// 前面にせずに起動し、起動したアプリを返す（アプリの巡回: 前面にするかは呼び出し側が、最新の要求かを確かめてから決める）。
    static func launch(bundleID: String, name: String, path: String, completion: @escaping @MainActor (NSRunningApplication?, String?) -> Void) {
        open(bundleID: bundleID, name: name, path: path, activates: false, completion: completion)
    }

    static func displayName(_ name: String, _ bundleID: String) -> String {
        name.isEmpty ? (bundleID.isEmpty ? "アプリ" : bundleID) : name
    }

    private static func open(bundleID: String, name: String, path: String, activates: Bool,
                             completion: @escaping @MainActor (NSRunningApplication?, String?) -> Void) {
        guard let url = url(bundleID: bundleID, name: name, path: path) else {
            completion(nil, "\(displayName(name, bundleID)) が見つかりません\(bundleID.isEmpty ? "" : "（Bundle ID \(bundleID) のアプリ）")")
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activates
        // 解決した場所のアプリだけを開く（同じ Bundle ID の、別の場所で起動中のコピーに置き換えさせない）
        cfg.allowsRunningApplicationSubstitution = false
        let label = displayName(name, bundleID)
        Task { @MainActor in
            do {
                let app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                // 起動したアプリが、解決した場所・Bundle ID のものかを確かめる（違えば成功として扱わない）
                let ok = AppResolver.launchMatches(requested: url, bundleID: bundleID,
                                                   launchedURL: app.bundleURL, launchedBundleID: app.bundleIdentifier)
                completion(ok ? app : nil, ok ? nil : "\(label) として起動したアプリが、指定した場所・Bundle ID のものか確認できませんでした")
            } catch {
                completion(nil, "\(label) を起動できませんでした（\(error.localizedDescription)）")
            }
        }
    }
}

// MARK: - URL を開くアプリ

@MainActor
enum URLHandler {
    /// URL を開くアプリ（Bundle ID とインストール先）。独自スキームの許可と比べ、確かめたこのアプリを指定して開く。
    static func ref(of appURL: URL) -> URLHandlerRef {
        let path = appURL.resolvingSymlinksInPath().standardizedFileURL.path
        return URLHandlerRef(handler: Bundle(url: appURL)?.bundleIdentifier ?? path, path: path)
    }

    /// 確かめたアプリ（appURL）を指定して URL を開く。既定のアプリの設定には任せない
    /// （確かめてから開くまでの間に既定のアプリが変わっても、確かめたアプリ以外には渡さない）。
    static func open(_ url: URL, withApplicationAt appURL: URL, completion: @escaping @MainActor (String?) -> Void) {
        let cfg = NSWorkspace.OpenConfiguration()
        // 同じ Bundle ID の、別の場所で起動中のコピーに置き換えさせない
        cfg.allowsRunningApplicationSubstitution = false
        let bundleID = Bundle(url: appURL)?.bundleIdentifier ?? ""
        Task { @MainActor in
            do {
                let app = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg)
                let ok = AppResolver.launchMatches(requested: appURL, bundleID: bundleID,
                                                   launchedURL: app.bundleURL, launchedBundleID: app.bundleIdentifier)
                completion(ok ? nil : "URL を開いたアプリが、確認したアプリか確かめられませんでした")
            } catch {
                completion("URL を開けませんでした（\(error.localizedDescription)）")
            }
        }
    }
}

extension Result where Failure == URLActionPolicy.Rejection {
    var failureMessage: String? {
        if case .failure(let r) = self { return r.message }
        return nil
    }
}

// MARK: - ミッションコントロール（v0.5.1）

/// ミッションコントロールを開く。OS の ⌃↑ ショートカット（利用者が変更・無効化していることがある）は送らず、
/// /System/Applications/Mission Control.app を直接起動する（起動するたびにミッションコントロールの表示が切り替わる）。
@MainActor
enum MissionControl {
    static let bundleID = "com.apple.exposelauncher"
    static let defaultURL = URL(fileURLWithPath: "/System/Applications/Mission Control.app")

    /// 起動する Mission Control.app の場所（標準の場所に無ければ Bundle ID で探す）
    static var appURL: URL? {
        if FileManager.default.fileExists(atPath: defaultURL.path) { return defaultURL }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    static func open(onError: @escaping @MainActor @Sendable (String) -> Void) {
        guard let url = appURL else {
            onError("Mission Control.app が見つかりません")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            guard error != nil else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { onError("ミッションコントロールを開けませんでした") } }
        }
    }
}
