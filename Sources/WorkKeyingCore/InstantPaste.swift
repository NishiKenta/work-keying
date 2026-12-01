import Foundation

// MARK: - 選んだら即ペースト（v0.5 Instant Paste）

/// パネルで項目を選んだときに、コピーに続けて元のアプリへ ⌘V を送るかの判断（純粋なロジック。AppKit の値は呼び出し側が渡す）。
///
/// 送ってよいのは、次のすべてを満たすときだけ（どれかに当たればコピーだけにして、理由を知らせる）:
/// - 自動ペーストが ON で、利用者が「コピーのみ」（⌥）を選んでいない
/// - パネルを開く直前の前面のアプリ（origin）が分かっていて、Work Keying 自身ではない
/// - そのアプリがまだ動いていて、同じ Bundle ID のまま（終了・PID の使い回しでない）
/// - 一時停止・素通し・キーの記録・学習送信の間でない、アクセシビリティが許可されている
/// - 前面のアプリが origin のまま（別のアプリへ切り替えていない・Work Keying が前面になっていない）
/// - キー入力の受け取り先が origin に戻った（パネルがまだキーを受けている間は少し待つ）
/// - origin の中でフォーカスのあるウィンドウ（パネルを開く直前）が変わっていない（同じアプリの別のウィンドウへ貼らない。
///   Round 3 重大1 と同じ観点。ウィンドウを取れなかったアプリは、アプリとフォーカスの照合だけで判断する。パネルの表示中は
///   パネルがキー入力を受けるので、利用者の操作で元のアプリの入力欄が切り替わることはない）
/// - クリップボードが、いま書き込んだ世代のままである（書き込み後に別のコピーが来たら、選んだものと違う内容を貼らない。
///   Round 3 重大2 と同じ観点）
///
/// ⌘V は利用者が設定する「キー送出」では送れない（ShortcutValidator.sendRejection の予約）。ここで決めた貼り付けは、
/// パネルで利用者が明示的に選んだときだけ使う専用の経路（KeyOutput.pasteFromPanel）で送る。
public enum InstantPaste {
    /// 送る組み合わせ（⌘V。物理キーの位置は US 配列の V = 0x09）
    public static let combo = KeyCombo(keyCode: 0x09, modifiers: KeyCombo.cmd)
    /// 書き込んでから最初に確かめるまでの待ち（パネルを閉じてキー入力が元のアプリへ戻るまで）
    public static let initialDelay: TimeInterval = 0.06
    /// キー入力の受け取り先が戻るのを待つ間隔と回数（合計 0.5 秒ほど。戻らなければコピーだけにする）
    public static let retryInterval: TimeInterval = 0.04
    public static let maxAttempts = 12

    /// パネルを開く直前の前面のアプリ
    public struct Origin: Equatable, Sendable {
        public var pid: Int32
        public var bundleID: String?
        public var name: String?
        public init(pid: Int32, bundleID: String?, name: String? = nil) {
            self.pid = pid
            self.bundleID = bundleID
            self.name = name
        }
    }

    /// 選んだときの操作
    public enum Mode: Equatable, Sendable {
        /// コピーして貼り付ける（自動ペースト）
        case paste
        /// コピーだけ（⌥↩・⌥クリック・右クリックの「コピーのみ」・自動ペースト OFF）
        case copyOnly
    }

    /// 設定と、利用者が「コピーのみ」を選んだかから決める。
    public static func mode(autoPasteEnabled: Bool, copyOnlyRequested: Bool) -> Mode {
        autoPasteEnabled && !copyOnlyRequested ? .paste : .copyOnly
    }

    /// 貼り付けずにコピーだけにした理由
    public enum Fallback: Equatable, Sendable {
        /// 利用者がコピーだけを選んだ・自動ペーストが OFF（知らせない）
        case requested
        /// パネルを開く前の前面のアプリが分からない
        case noOrigin
        /// パネルを開く前の前面が Work Keying 自身（設定画面など）
        case originIsSelf
        /// 元のアプリが終了した（または別のアプリに PID が使い回された）
        case originTerminated
        /// 前面が別のアプリへ切り替わった・キー入力の受け取り先が別のアプリ
        case frontChanged
        /// Work Keying 自身が前面・キー入力を受けたまま
        case selfFront
        /// アクセシビリティが未許可（⌘V を送れない）
        case accessibility
        /// 一時停止・素通し・キーの記録・学習送信の間
        case blocked
        /// 次の操作が始まった・取り消した
        case superseded
        /// 同じキーを押し続けている・イベントを作れなかった
        case sendFailed
        /// 書き込んだ後に別のコピーがあった（選んだものと違う内容を貼らない）
        case clipboardChanged
        /// 元のアプリの中で入力先（フォーカスのあるウィンドウ）が変わった
        case focusChanged

        /// HUD に出す説明（requested は nil = 通常の「コピーしました」）
        public var message: String? {
            switch self {
            case .requested: return nil
            case .noOrigin: return "貼り付け先のアプリが分からないため、コピーのみ行いました（⌘V で貼り付けてください）"
            case .originIsSelf: return "Work Keying が前面だったため、コピーのみ行いました（⌘V で貼り付けてください）"
            case .originTerminated: return "元のアプリが終了したため、コピーのみ行いました"
            case .frontChanged: return "前面のアプリが変わったため、コピーのみ行いました（⌘V で貼り付けてください）"
            case .selfFront: return "入力先が元のアプリに戻らなかったため、コピーのみ行いました（⌘V で貼り付けてください）"
            case .accessibility: return "アクセシビリティが未許可のため、コピーのみ行いました（⌘V で貼り付けてください）"
            case .blocked: return "一時停止・素通し中のため、コピーのみ行いました（⌘V で貼り付けてください）"
            case .superseded: return "次の操作が始まったため、貼り付けは取り消しました（コピー済み）"
            case .sendFailed: return "⌘V を送れなかったため、コピーのみ行いました（⌘V で貼り付けてください）"
            case .clipboardChanged: return "直後に別のコピーがあったため、貼り付けませんでした"
            case .focusChanged: return "元のアプリの入力先が変わったため、コピーのみ行いました（⌘V で貼り付けてください）"
            }
        }
    }

    /// 送る直前の状態（呼び出し側が AppKit から読む）
    public struct Snapshot: Equatable, Sendable {
        /// パネルを開く直前の前面のアプリ
        public var origin: Origin?
        /// origin の PID のプロセスが今も動いているか
        public var originRunning: Bool
        /// origin の PID のプロセスの今の Bundle ID（PID の使い回しの確認）
        public var originBundleIDNow: String?
        /// 今の前面のアプリ（NSWorkspace）
        public var frontPID: Int32?
        /// 今キーボードフォーカスのあるアプリ（アクセシビリティの問い合わせ。分からなければ nil）
        public var focusedPID: Int32?
        public var ownPID: Int32
        /// Work Keying のウィンドウ（パネル・設定画面）がキー入力を受けている
        public var ownWindowIsKey: Bool
        public var accessibilityTrusted: Bool
        /// 一時停止・素通し・キーの記録・学習送信の間
        public var blocked: Bool
        /// クリップボードが、いま書き込んだ世代のまま
        public var clipboardUnchanged: Bool
        /// origin の中でフォーカスのあるウィンドウが、パネルを開く直前と同じ（開く直前か今のどちらかで取れなかったときは true）
        public var focusedWindowUnchanged: Bool

        public init(origin: Origin?, originRunning: Bool, originBundleIDNow: String?, frontPID: Int32?, focusedPID: Int32?,
                    ownPID: Int32, ownWindowIsKey: Bool, accessibilityTrusted: Bool, blocked: Bool,
                    clipboardUnchanged: Bool = true, focusedWindowUnchanged: Bool = true) {
            self.origin = origin
            self.originRunning = originRunning
            self.originBundleIDNow = originBundleIDNow
            self.frontPID = frontPID
            self.focusedPID = focusedPID
            self.ownPID = ownPID
            self.ownWindowIsKey = ownWindowIsKey
            self.accessibilityTrusted = accessibilityTrusted
            self.blocked = blocked
            self.clipboardUnchanged = clipboardUnchanged
            self.focusedWindowUnchanged = focusedWindowUnchanged
        }
    }

    public enum Decision: Equatable, Sendable {
        /// このプロセスへ ⌘V を送る
        case paste(pid: Int32)
        /// まだキー入力が元のアプリへ戻っていない。少し待ってからもう一度確かめる
        case wait
        /// 送らない（コピーだけ）
        case copyOnly(Fallback)
    }

    /// 送ってよいか。attempt は 0 から数えた確認の回数（maxAttempts に達したら待たずにコピーだけにする）。
    public static func decide(_ s: Snapshot, attempt: Int, maxAttempts: Int = InstantPaste.maxAttempts) -> Decision {
        guard let origin = s.origin, origin.pid > 0 else { return .copyOnly(.noOrigin) }
        guard origin.pid != s.ownPID else { return .copyOnly(.originIsSelf) }
        guard s.originRunning else { return .copyOnly(.originTerminated) }
        if let expected = origin.bundleID, expected.lowercased() != (s.originBundleIDNow ?? "").lowercased() {
            return .copyOnly(.originTerminated)
        }
        if s.blocked { return .copyOnly(.blocked) }
        guard s.clipboardUnchanged else { return .copyOnly(.clipboardChanged) }
        guard s.accessibilityTrusted else { return .copyOnly(.accessibility) }
        // 前面のアプリ（NSWorkspace）が元のアプリのままか。パネルは前面を奪わないので、変わっていれば利用者が切り替えた
        guard let front = s.frontPID else { return .copyOnly(.frontChanged) }
        if front == s.ownPID { return .copyOnly(.selfFront) }
        guard front == origin.pid else { return .copyOnly(.frontChanged) }
        // キー入力の受け取り先が戻ったか（パネルを閉じた直後は、まだ Work Keying が受けていることがある）
        if s.ownWindowIsKey || s.focusedPID == s.ownPID {
            return attempt + 1 < maxAttempts ? .wait : .copyOnly(.selfFront)
        }
        if let focused = s.focusedPID, focused != origin.pid { return .copyOnly(.frontChanged) }
        guard s.focusedWindowUnchanged else { return .copyOnly(.focusChanged) }
        return .paste(pid: origin.pid)
    }
}
