import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.5.1 第1回独立レビュー（docs/codex-review-v051.md）: 高1・中1 の回帰テスト。

private let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)

/// アプリが受け取るイベント（CursorSpeedTap がイベントに書く位置と移動量。移動量は整数のフィールド）
private struct DeliveredEvent {
    var location: CGPoint
    var deltaX: Int64
    var deltaY: Int64
}

/// ワープの小数切り捨て・タップの遅れ（lag 回分ためてから処理）を真似て、×m の移動を処理し、アプリが受け取るイベントを返す。
private func drag(multiplier m: Double, count: Int = 100, dx: CGFloat = 1, dy: CGFloat = 0, lag: Int = 1,
                  start: CGPoint = CGPoint(x: 700, y: 500)) -> (events: [DeliveredEvent], cursor: CGPoint) {
    var cursor = start
    var pending = 0
    var t = CursorBoostTracker()
    t.observe(start)
    var out: [DeliveredEvent] = []
    func drain() {
        while pending > 0 {
            pending -= 1
            guard let step = t.next(cursor: cursor, delta: CGVector(dx: dx, dy: dy), multiplier: m, displays: [screen]) else { continue }
            if let place = step.warp {
                cursor = CGPoint(x: place.x.rounded(.down), y: place.y.rounded(.down)) // ワープは小数を切り捨てる
                t.placed(actual: cursor)
            }
            // CursorSpeedTap と同じく、整数のフィールドに書く（小数を書くと切り捨てられる）
            out.append(DeliveredEvent(location: step.location, deltaX: Int64(step.applied.dx), deltaY: Int64(step.applied.dy)))
        }
    }
    for i in 1...count {
        cursor = CursorMath.clamp(CGPoint(x: cursor.x + dx, y: cursor.y + dy), to: [screen])
        pending += 1
        if i % lag == 0 { drain() }
    }
    drain()
    return (out, cursor)
}

@Suite("v0.5.1 R 中: 減速中のドラッグでアプリに渡す移動量が 0 にならない")
struct ReviewV051DragDeltaTests {
    @Test("×0.6 で +1pt × 100 回: イベントの位置も mouseEventDeltaX の合計も 60pt", arguments: [1, 2, 3, 5])
    func slowDragDeltaMatchesLocation(lag: Int) throws {
        let start = CGPoint(x: 700, y: 500)
        let r = drag(multiplier: 0.6, lag: lag, start: start)
        let last = try #require(r.events.last)
        let sumX = r.events.reduce(Int64(0)) { $0 + $1.deltaX }
        #expect(last.location.x - start.x == 60)
        #expect(sumX == 60) // v0.5.1 初版は仮想の位置の差（0.6）を整数のフィールドに書いて毎回 0、合計 0 だった
        #expect(r.events.allSatisfy { $0.deltaY == 0 })
        #expect(r.cursor.x - start.x == 60)
        // 1 つずつのイベントでも、移動量は直前のイベントの位置からの差と一致する
        var prev = start
        for e in r.events {
            #expect(e.deltaX == Int64(e.location.x.rounded() - prev.x.rounded()))
            prev = e.location
        }
    }

    @Test("加速・斜め・逆向きでも、移動量の合計はイベントの位置の移動と一致する", arguments: [0.3, 0.6, 1.5, 2.0, 3.0])
    func sumsMatchForAllMultipliers(m: Double) throws {
        let start = CGPoint(x: 700, y: 500)
        for (dx, dy) in [(CGFloat(1), CGFloat(0)), (-1, -1), (3, 2)] {
            let r = drag(multiplier: m, count: 40, dx: dx, dy: dy, lag: 2, start: start)
            let last = try #require(r.events.last)
            let sumX = r.events.reduce(Int64(0)) { $0 + $1.deltaX }
            let sumY = r.events.reduce(Int64(0)) { $0 + $1.deltaY }
            #expect(CGFloat(sumX) == last.location.x.rounded() - start.x)
            #expect(CGFloat(sumY) == last.location.y.rounded() - start.y)
            #expect(abs(CGFloat(sumX) - 40 * dx * CGFloat(m)) <= 1 && abs(CGFloat(sumY) - 40 * dy * CGFloat(m)) <= 1)
        }
    }

    @Test("移動量は整数（小数を整数のフィールドへ書いて切り捨てられることが無い）")
    func appliedIsIntegral() {
        var t = CursorBoostTracker()
        t.observe(CGPoint(x: 100, y: 100))
        var cursor = CGPoint(x: 100, y: 100)
        for _ in 0..<20 {
            cursor.x += 1
            guard let s = t.next(cursor: cursor, delta: CGVector(dx: 1, dy: 0), multiplier: 0.6, displays: [screen]) else { continue }
            #expect(s.applied.dx == s.applied.dx.rounded() && s.applied.dy == s.applied.dy.rounded())
            if let w = s.warp {
                cursor = w
                t.placed(actual: w)
            }
        }
        #expect(t.virtual.map { abs($0.x - 112) < 1e-9 } == true)
    }

    @Test("測り直し（押し始め・飛び）の後も、前回アプリに渡した位置からの差になる")
    func deliveredResetsWithTracking() {
        var t = CursorBoostTracker()
        t.observe(CGPoint(x: 100, y: 100))
        _ = t.next(cursor: CGPoint(x: 101, y: 100), delta: CGVector(dx: 1, dy: 0), multiplier: 2, displays: [screen])
        t.placed(actual: CGPoint(x: 102, y: 100))
        // ほかのアプリのワープ（このイベントは OS の位置のまま）→ そこから測り直す
        #expect(t.next(cursor: CGPoint(x: 900, y: 700), delta: CGVector(dx: 1, dy: 0), multiplier: 2, displays: [screen]) == nil)
        #expect(t.delivered == CGPoint(x: 900, y: 700))
        let s = t.next(cursor: CGPoint(x: 901, y: 700), delta: CGVector(dx: 1, dy: 0), multiplier: 2, displays: [screen])
        #expect(s?.location == CGPoint(x: 902, y: 700) && s?.applied == CGVector(dx: 2, dy: 0))
        t.rebase()
        #expect(t.delivered == nil)
    }
}

@Suite("v0.5.1 R 高: コピー・ペースト・カットは確かめた宛先のプロセスにだけ送る")
struct ReviewV051EditTargetTests {
    @Test("単押し: 発動した時点のキー入力の受け取り先へ送る（そのプロセスに固定する）")
    func singlePress() {
        #expect(EditCommandPolicy.target(origin: nil, currentTarget: 501) == 501)
    }

    @Test("ダブルタップ・長押し: 押下の宛先と今の受け取り先が同じときだけ、その宛先へ送る")
    func gestureOrigin() {
        #expect(EditCommandPolicy.target(origin: 501, currentTarget: 501) == 501)
        // 押してから発動までに前面のアプリが変わった → 送らない（別のアプリへの貼り付け・カットを防ぐ）
        #expect(EditCommandPolicy.target(origin: 501, currentTarget: 777) == nil)
    }

    @Test("受け取り先が分からない・不正な PID には送らない")
    func invalid() {
        #expect(EditCommandPolicy.target(origin: nil, currentTarget: nil) == nil)
        #expect(EditCommandPolicy.target(origin: nil, currentTarget: 0) == nil)
        #expect(EditCommandPolicy.target(origin: 501, currentTarget: nil) == nil)
        #expect(EditCommandPolicy.target(origin: 0, currentTarget: 501) == 501) // 宛先の無い押下は単押しと同じ
    }
}
