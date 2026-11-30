import Foundation

/// 左右 Command の「空打ち」（単独で押して離した）を検出する状態機械。
///
/// 左右の物理キーの状態（デバイス依存フラグ）を別々に受け取り、
/// 空打ちが成立したら切り替え先（英数 or かな）を返す。
/// タップの停止・再開・無効化のときは `reset()` で候補を捨てる（途中のイベント欠落による誤切替を防ぐ）。
public struct CommandKanaDetector: Sendable {
    public enum Output: Equatable, Sendable {
        case eisu   // 左 Command → 英数
        case kana   // 右 Command → かな
    }

    public enum Side: Equatable, Sendable { case left, right }

    private var pending: Side?
    private var pressedAt: TimeInterval = 0
    private var leftDown = false
    private var rightDown = false
    /// これより長く押していたら空打ちとみなさない（秒）。
    public var maxHold: TimeInterval

    public init(maxHold: TimeInterval = 0.6) { self.maxHold = maxHold }

    /// 修飾キー変化。leftDown / rightDown: 左右 Command の物理状態、otherModifiers: Command 以外の修飾キー。
    public mutating func flagsChanged(keyCode: UInt32, leftDown newLeft: Bool, rightDown newRight: Bool, otherModifiers: Bool, time: TimeInterval) -> Output? {
        let wasLeft = leftDown, wasRight = rightDown
        leftDown = newLeft
        rightDown = newRight

        let side: Side?
        switch keyCode {
        case KeyCode.leftCommand: side = .left
        case KeyCode.rightCommand: side = .right
        default: side = nil
        }
        guard let side else {
            pending = nil // Shift など他の修飾キーが動いた
            return nil
        }
        let nowDown = side == .left ? newLeft : newRight
        let wasDown = side == .left ? wasLeft : wasRight
        let otherSideDown = side == .left ? newRight : newLeft

        if nowDown && !wasDown {
            // 押した: 単独押しのときだけ候補にする
            pending = (otherModifiers || otherSideDown) ? nil : side
            pressedAt = time
            return nil
        }
        if !nowDown && wasDown {
            // 離した
            defer { pending = nil }
            guard pending == side, !otherModifiers, !otherSideDown, time - pressedAt <= maxHold else { return nil }
            return side == .left ? .eisu : .kana
        }
        // 状態が変わらない通知（取りこぼし後など）は候補を捨てる
        pending = nil
        return nil
    }

    /// Command を押している間に他のキー・クリックがあったら空打ちではない。
    public mutating func otherInput() {
        pending = nil
    }

    /// イベントタップから届くイベント（AppKit の型に依存しない形）。
    public enum TapEvent: Equatable, Sendable {
        case flagsChanged(keyCode: UInt32, leftDown: Bool, rightDown: Bool, otherModifiers: Bool)
        /// 通常キーの押下・解放（Command を押す前から押していたキーの解放も含む）
        case keyDown
        case keyUp
        /// クリック・スクロール
        case pointer
        /// タップがタイムアウトやユーザー入力で無効化された
        case tapDisabled
    }

    /// タップのイベントをまとめて処理する。キーの押下だけでなく解放・クリックでも空打ち候補を取り消す。
    public mutating func handle(_ event: TapEvent, time: TimeInterval) -> Output? {
        switch event {
        case .flagsChanged(let k, let l, let r, let o):
            return flagsChanged(keyCode: k, leftDown: l, rightDown: r, otherModifiers: o, time: time)
        case .keyDown, .keyUp, .pointer:
            otherInput()
            return nil
        case .tapDisabled:
            reset()
            return nil
        }
    }

    /// タップの停止・再開・無効化時に呼ぶ。
    public mutating func reset() {
        pending = nil
        leftDown = false
        rightDown = false
    }
}
