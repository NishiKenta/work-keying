import Foundation

// MARK: - 他アプリ・macOS 標準のショートカットとの被り（v0.4）

/// macOS 標準のショートカットや、よく常駐するアプリが使いがちなキーと被りそうかを知らせる「優しいヒント」。
/// 実際に被っているかは分からない（アプリの設定次第）ので、エラーにはしない。
public enum ConflictHints {
    public struct Hint: Hashable, Sendable {
        /// 使いそうなもの（例: 「macOS のコピー」「Claude Desktop・Raycast など」）
        public let who: String
        /// macOS 標準のショートカットか（標準のものは「被ります」、アプリのものは「被る可能性」）
        public let isSystem: Bool
    }

    private static let cmd = KeyCombo.cmd, shift = KeyCombo.shift, opt = KeyCombo.option, ctrl = KeyCombo.control

    /// 被りそうなキーの表（キーコードは US 配列の物理キー）
    static let table: [KeyCombo: Hint] = {
        var t: [KeyCombo: Hint] = [:]
        func sys(_ code: UInt32, _ mods: UInt32, _ who: String) { t[KeyCombo(keyCode: code, modifiers: mods)] = Hint(who: who, isSystem: true) }
        func app(_ code: UInt32, _ mods: UInt32, _ who: String) { t[KeyCombo(keyCode: code, modifiers: mods)] = Hint(who: who, isSystem: false) }
        // macOS 標準（どのアプリでも使う編集・ウィンドウ操作）
        sys(0x08, cmd, "macOS のコピー（⌘C）")
        sys(0x07, cmd, "macOS のカット（⌘X）")
        sys(0x06, cmd, "macOS の取り消し（⌘Z）")
        sys(0x06, cmd | shift, "macOS のやり直し（⇧⌘Z）")
        sys(0x00, cmd, "macOS のすべてを選択（⌘A）")
        sys(0x01, cmd, "macOS の保存（⌘S）")
        sys(0x0C, cmd, "アプリの終了（⌘Q）")
        sys(0x0D, cmd, "ウィンドウを閉じる（⌘W）")
        sys(0x04, cmd, "アプリを隠す（⌘H）")
        sys(0x2E, cmd, "ウィンドウをしまう（⌘M）")
        sys(0x03, cmd, "検索（⌘F）")
        sys(0x2D, cmd, "新規（⌘N）")
        sys(0x11, cmd, "新規タブ（⌘T）")
        sys(0x1F, cmd, "開く（⌘O）")
        sys(0x23, cmd, "プリント（⌘P）")
        sys(0x2B, cmd, "アプリの設定（⌘,）")
        sys(0x30, cmd, "アプリの切り替え（⌘Tab）")
        sys(0x30, cmd | shift, "アプリの切り替え（⇧⌘Tab）")
        sys(0x32, cmd, "ウィンドウの切り替え（⌘`）")
        sys(0x31, cmd, "Spotlight（⌘Space。Raycast・Alfred などに置き換えていることも）")
        sys(0x31, cmd | opt, "Finder の検索ウィンドウ（⌥⌘Space）")
        sys(0x31, ctrl, "入力ソースの切り替え（⌃Space）")
        sys(0x31, ctrl | opt, "次の入力ソース（⌃⌥Space）")
        sys(0x31, ctrl | cmd, "絵文字と記号（⌃⌘Space）")
        sys(0x14, cmd | shift, "スクリーンショット（⇧⌘3）")
        sys(0x15, cmd | shift, "スクリーンショット（⇧⌘4）")
        sys(0x17, cmd | shift, "スクリーンショット（⇧⌘5）")
        sys(0x7E, ctrl, "Mission Control（⌃↑）")
        sys(0x7D, ctrl, "アプリケーションウィンドウ（⌃↓）")
        sys(0x7B, ctrl, "左の操作スペースへ（⌃←）")
        sys(0x7C, ctrl, "右の操作スペースへ（⌃→）")
        sys(0x0C, ctrl | cmd, "画面のロック（⌃⌘Q）")
        sys(0x03, ctrl | cmd, "フルスクリーン（⌃⌘F）")
        // よく常駐するアプリ（ランチャー・AI のクイック入力・音声入力）
        app(0x31, opt, "Claude Desktop・Raycast などのクイック入力（⌥Space）")
        app(0x31, opt | shift, "AI アプリ・ランチャーのクイック入力（⇧⌥Space）")
        app(0x31, cmd | shift, "Alfred・Raycast・ChatGPT などのランチャー（⇧⌘Space）")
        app(0x31, ctrl | shift, "音声入力・ランチャー系のアプリ（⌃⇧Space）")
        app(0x31, opt | cmd | ctrl, "ランチャー・AI アプリ（⌃⌥⌘Space）")
        app(0x28, cmd | shift, "ブラウザー・AI アプリの機能（⇧⌘K）")
        return t
    }()

    /// 被りそうなら、その相手と種類を返す。
    public static func hint(for combo: KeyCombo) -> Hint? { table[combo] }

    /// 設定画面に出す文。おすすめの回避策を添える。
    /// ダブルタップ・長押しの単押しは、押したときの前面のアプリへだけ送り直す（ほかのアプリのグローバルショートカットとしては
    /// 動かない。v0.4 第2回レビュー 重大1）。そのため、ほかのアプリのグローバルショートカットと被るときは別のキーをすすめる。
    public static func message(for combo: KeyCombo) -> String? {
        guard let h = hint(for: combo) else { return nil }
        return h.isSystem
            ? "\(h.who) と被ります。別のキーがおすすめです（ダブルタップ・長押しにすると、単押しは前面のアプリへ1回だけ届きます）"
            : "\(h.who) と被る可能性があります。そのアプリのショートカットを使うなら、別のキーがおすすめです"
    }

    /// 単押しのルールは排他（kEventHotKeyExclusive）で登録する。成功したら nil、失敗したら理由を返す。
    /// ほかのアプリが先に排他で登録していると失敗する（共有で登録しても、そのアプリが登録している間は通知が届かないので、
    /// 共有には切り替えない。失敗したキーは次の同期（前面のアプリの切り替えなど）で登録し直す。v0.4 第2回レビュー 中1）。
    public static func registrationFailure(status: Int32) -> String? {
        status == 0 ? nil : registrationFailureMessage(status: status)
    }

    /// macOS がホットキーの登録を拒否したときの説明（OSStatus から）。
    public static func registrationFailureMessage(status: Int32) -> String {
        switch status {
        case -9878: // eventHotKeyExistsErr
            return "ほかのアプリがこのキーを専用で登録しているため、押しても Work Keying には届きません（そのアプリが登録をやめると、自動で使えるようになります）。「キーを変更」から別のキーを選んでください"
        case -9879: // eventHotKeyInvalidErr
            return "macOS がこのキーの登録を拒否しました: このキーの組み合わせはグローバルショートカットに使えません。「キーを変更」から別のキーを選んでください"
        default:
            return "macOS がこのキーの登録を拒否しました（エラー \(status)）。ほかのアプリが使用中の可能性があります。「キーを変更」から別のキーを選んでください"
        }
    }
}
