import Foundation
import Testing
@testable import WorkKeyingCore

// v0.4.0 第3回独立レビュー（重大1・中4・軽微2）の回帰テスト。

@Suite("v0.4 R3 重大1: 押下の宛先は押下の時点で確定し、確定できない押下は取り込まない")
struct ReviewV04R3PressOriginTests {
    let own: Int32 = 999

    @Test("イベントに付いている宛先が、通知で知っている前面のアプリと同じなら、その宛先で確定する（問い合わせはしない）")
    func eventTargetConfirmed() {
        var queried = 0
        let origin = PressOrigin.confirmed(eventTarget: 100, queried: { queried += 1; return 100 }, notifiedFront: 100, ownPID: own)
        #expect(origin == 100)
        #expect(queried == 0)
    }

    @Test("A → B に切り替わった直後（通知の処理前で、記録はまだ A）に B で押したキーは取り込まない。A に戻っても A へは送られない")
    func staleFrontIsNotCaptured() {
        let (a, b): (Int32, Int32) = (100, 200)
        // 押下の宛先は B。メインスレッドの記録は古い A のまま
        #expect(PressOrigin.confirmed(eventTarget: b, queried: { nil }, notifiedFront: a, ownPID: own) == nil)
        // 取り込まないので、キーはそのまま B に届き、送り直しの対象にならない。
        // 仮に宛先 B のまま待ちに入っても、送るときの前面が A なら A へは送らない
        #expect(PassThroughPolicy.target(origin: b, currentFront: a) == nil)
    }

    @Test("イベントに宛先が付いていないときだけ、その場で問い合わせる。それも通知の記録と食い違えば取り込まない")
    func queriedFallback() {
        #expect(PressOrigin.confirmed(eventTarget: 0, queried: { 100 }, notifiedFront: 100, ownPID: own) == 100)
        #expect(PressOrigin.confirmed(eventTarget: 0, queried: { 200 }, notifiedFront: 100, ownPID: own) == nil)
        #expect(PressOrigin.confirmed(eventTarget: -1, queried: { 100 }, notifiedFront: 100, ownPID: own) == 100)
    }

    @Test("宛先が分からない（イベントにも付いておらず、問い合わせても分からない）押下は取り込まない")
    func unknownIsNotCaptured() {
        #expect(PressOrigin.confirmed(eventTarget: 0, queried: { nil }, notifiedFront: 100, ownPID: own) == nil)
        #expect(PressOrigin.confirmed(eventTarget: 0, queried: { 0 }, notifiedFront: 0, ownPID: own) == nil)
        #expect(PressOrigin.confirmed(eventTarget: 0, queried: { -5 }, notifiedFront: -5, ownPID: own) == nil)
    }

    @Test("前面のアプリ以外（Spotlight などのパネル）に入力している押下は取り込まない。Work Keying 自身のパネルへの入力は取り込む")
    func keyFocusOutsideFrontApp() {
        // 宛先が前面のアプリでも自分でもないプロセス
        #expect(PressOrigin.confirmed(eventTarget: 300, queried: { nil }, notifiedFront: 100, ownPID: own) == nil)
        // 宛先が自分（パネルを開いて入力している。前面のアプリは別）
        #expect(PressOrigin.confirmed(eventTarget: own, queried: { nil }, notifiedFront: 100, ownPID: own) == own)
        // 送り直しは、送るときも自分がキー入力を受けているときだけ
        #expect(PassThroughPolicy.target(origin: own, currentFront: own) == own)
        #expect(PassThroughPolicy.target(origin: own, currentFront: 100) == nil)
    }
}

/// テスト用の入力（タップがメインスレッドへ渡すもの）
private struct Input: Equatable, Sendable {
    var pressed: Bool
    var time: TimeInterval
}

/// アプリと同じ手順で動かす（押した・離したは受信箱から取り出して状態機械へ。時間切れの判定の前に、必ず先に取り出す）
private struct Harness {
    let id = UUID()
    let style: TriggerStyle
    var inbox = GestureInbox<[String], Input, [String]>(rules: [])
    var machine = TriggerGestureMachine()
    var out: [TriggerGestureMachine.Output] = []

    init(style: TriggerStyle, rules: [String] = ["rule"]) {
        self.style = style
        _ = inbox.update(rules: rules, enabled: true)
    }

    /// タップが入力を受け取った（今の世代で取り込む）
    mutating func tap(_ pressed: Bool, at time: TimeInterval) {
        inbox.append(Input(pressed: pressed, time: time), isPress: pressed, generation: inbox.generation)
    }

    /// メインスレッドが受信箱を処理する
    mutating func drain() {
        for e in inbox.drain() {
            out += e.pressed ? machine.press(id, style: style, now: e.time, origin: 7) : machine.release(id, style: style, now: e.time)
        }
    }

    /// 時間切れのタイマー（アプリと同じく、先に受け取り済みの入力を取り込んでから判定する）
    mutating func timer(at now: TimeInterval) {
        drain()
        out += machine.expire(id, style: style, now: now)
    }

    /// ルールか、取り込むかどうかを変えた（世代が進んだら、待っている判定を捨てる）
    mutating func update(rules: [String], enabled: Bool) {
        if inbox.update(rules: rules, enabled: enabled) { _ = machine.resetGestures() }
    }
}

@Suite("v0.4 R3 中1: ルール・取り込み状態を変えたら、変える前の押下では発動も送り直しもしない（値が元に戻っても）")
struct ReviewV04R3GenerationTests {
    @Test("ルールか取り込むかどうかが変わるたびに世代が進む。変わらなければ進まない（前面のアプリの切り替えなど）")
    func generationAdvances() {
        var inbox = GestureInbox<[String], Input, [String]>(rules: [])
        #expect(inbox.update(rules: ["a"], enabled: true) == true)
        let g = inbox.generation
        #expect(inbox.update(rules: ["a"], enabled: true) == false)
        #expect(inbox.generation == g)
        #expect(inbox.update(rules: ["a"], enabled: false) == true)
        #expect(inbox.update(rules: ["a"], enabled: true) == true)
        #expect(inbox.generation == g + 2) // 値は元に戻ったが、世代は戻らない
        #expect(inbox.update(rules: ["b"], enabled: true) == true)
    }

    @Test("長押しの途中でルールを無効にし、期限の前に有効に戻しても、古い押下のタイマーでは発動しない")
    func disableAndReenableBeforeDeadline() {
        var h = Harness(style: .longPress)
        h.tap(true, at: 10)
        h.drain()
        h.update(rules: [], enabled: true)      // 無効化
        h.update(rules: ["rule"], enabled: true) // 期限（10.35）の前に元に戻す
        h.timer(at: 10.35 + GestureTiming.expiryGrace)
        #expect(h.out == [])
        // 押し続けていたキーを離しても、送り直しもしない
        h.tap(false, at: 10.6)
        h.drain()
        #expect(h.out == [])
    }

    @Test("ダブルタップの1回目の後でルールを変えて戻したら、2回目を押しても発動せず、1回目の送り直しもしない")
    func doubleTapAcrossChange() {
        var h = Harness(style: .doubleTap)
        h.tap(true, at: 20)
        h.drain()
        h.update(rules: ["other"], enabled: true)
        h.update(rules: ["rule"], enabled: true)
        h.tap(true, at: 20.2) // 変えた後の押下は、新しい1回目
        h.drain()
        #expect(h.out == [])
        h.timer(at: 20.5 + GestureTiming.expiryGrace)
        #expect(h.out == [.passThrough(origin: 7)]) // 送り直すのは、変えた後の押下の1回だけ
    }

    @Test("一時停止・素通しをすぐ戻しても、切り替える前に受信箱に入った押下は捨てる（離脱は必ず返す）")
    func queuedPressAcrossPauseToggle() {
        var h = Harness(style: .longPress)
        h.tap(true, at: 30)                       // まだメインスレッドは処理していない
        h.update(rules: [], enabled: false)       // 一時停止
        h.update(rules: ["rule"], enabled: true)  // すぐ再開（値は元どおり）
        h.tap(false, at: 30.5)
        #expect(h.inbox.drain() == [Input(pressed: false, time: 30.5)]) // 押下は捨て、離脱だけ返す
        h.timer(at: 31)
        #expect(h.out == [])
    }

    @Test("取り込むと決めたときの世代が今の世代と違う押下は捨てる（決めてから受信箱に入れるまでの間に変わった）")
    func staleGenerationPress() {
        var inbox = GestureInbox<[String], Input, [String]>(rules: [])
        _ = inbox.update(rules: ["a"], enabled: true)
        let decidedAt = inbox.generation
        _ = inbox.update(rules: ["b"], enabled: true)
        inbox.append(Input(pressed: true, time: 1), isPress: true, generation: decidedAt)
        inbox.append(Input(pressed: true, time: 2), isPress: true, generation: inbox.generation)
        #expect(inbox.drain() == [Input(pressed: true, time: 2)])
        #expect(inbox.isEmpty)
    }

    @Test("判定を捨てるのはダブルタップ・長押しだけ。単押し（Carbon）で押し続けているルールは残し、離したときに離す")
    func resetKeepsSinglePress() {
        var m = TriggerGestureMachine()
        let (single, long, double) = (UUID(), UUID(), UUID())
        #expect(m.press(single, style: .single, now: 1) == [.fire])
        _ = m.press(long, style: .longPress, now: 1)
        #expect(m.expire(long, style: .longPress, now: 1.4) == [.fire]) // 長押しで発動して押し続けている
        _ = m.press(double, style: .doubleTap, now: 1)
        // 捨てた ID を返す（呼び出し側がタイマーを取り消し、押し続けているキーを離す）
        #expect(Set(m.resetGestures()) == [long, double])
        #expect(m.deadline(double, style: .doubleTap) == nil)
        #expect(m.release(long, style: .longPress, now: 2) == [])
        #expect(m.release(single, style: .single, now: 2) == [.release])
    }
}

@Suite("v0.4 R3 中2: タップが受け取った入力は、時間切れの判定の前に必ず取り込む")
struct ReviewV04R3OrderingTests {
    @Test("340ms で離した長押しは、390ms の時間切れの処理の時点で受信箱にあれば、発動せず単押しになる")
    func releaseBeforeDeadlineIsIngestedFirst() {
        var h = Harness(style: .longPress)
        h.tap(true, at: 0)
        h.drain()
        h.tap(false, at: 0.34) // タップは受け取ったが、メインスレッドはまだ処理していない
        h.timer(at: 0.35 + GestureTiming.expiryGrace)
        #expect(h.out == [.passThrough(origin: 7)])
    }

    @Test("290ms のダブルタップの2回目は、340ms の時間切れの処理の時点で受信箱にあれば、発動する（1回目を送り直さない）")
    func secondTapBeforeDeadlineIsIngestedFirst() {
        var h = Harness(style: .doubleTap)
        h.tap(true, at: 0)
        h.tap(false, at: 0.05)
        h.drain()
        h.tap(true, at: 0.29)
        h.timer(at: 0.30 + GestureTiming.expiryGrace)
        #expect(h.out == [.fire])
    }

    @Test("受信箱は受け取った順に返す（押した → 離した → 押した の順が入れ替わらない）")
    func drainKeepsOrder() {
        var inbox = GestureInbox<[String], Input, [String]>(rules: [])
        _ = inbox.update(rules: ["a"], enabled: true)
        let inputs = [Input(pressed: true, time: 1), Input(pressed: false, time: 1.1), Input(pressed: true, time: 1.2)]
        for i in inputs { inbox.append(i, isPress: i.pressed, generation: inbox.generation) }
        #expect(inbox.drain() == inputs)
        #expect(inbox.drain() == [])
    }

    @Test("期限まで何も届いていなければ、これまでどおり時間切れで確定する（長押しは発動・ダブルタップは送り直し）")
    func expiryStillWorks() {
        var long = Harness(style: .longPress)
        long.tap(true, at: 0)
        long.timer(at: 0.35 + GestureTiming.expiryGrace)
        #expect(long.out == [.fire])
        var double = Harness(style: .doubleTap)
        double.tap(true, at: 0)
        double.timer(at: 0.30 + GestureTiming.expiryGrace)
        #expect(double.out == [.passThrough(origin: 7)])
    }
}

@Suite("v0.4 R3 中3: 押下を止めるタップは、止めた押下の離脱を受け取ってから止める")
struct ReviewV04R3DeferredStopTests {
    @Test("キーを押している間に一時停止しても、離脱を受け取るまでタップを止めない（離脱だけがアプリへ届かない）")
    func waitsForKeyUp() {
        var stop = DeferredTapStop()
        // Space を押して止めている間に、メニューバーから一時停止した
        #expect(stop.request(hasCapturedKeys: true) == false)
        #expect(stop.isPending)
        // まだ別のキーの離脱が残っている
        #expect(stop.keyReleased(hasCapturedKeys: true) == false)
        // 止めた押下の離脱をすべて受け取った → 止める
        #expect(stop.keyReleased(hasCapturedKeys: false) == true)
        #expect(!stop.isPending)
    }

    @Test("止めている押下が無ければ、すぐに止める")
    func stopsImmediatelyWhenIdle() {
        var stop = DeferredTapStop()
        #expect(stop.request(hasCapturedKeys: false) == true)
        #expect(!stop.isPending)
        // 待っていないときの離脱では止めない（動いているタップを止めない）
        #expect(stop.keyReleased(hasCapturedKeys: false) == false)
    }

    @Test("離脱を待っている間に再開したら、止めない")
    func resumeCancels() {
        var stop = DeferredTapStop()
        _ = stop.request(hasCapturedKeys: true)
        stop.cancel()
        #expect(stop.keyReleased(hasCapturedKeys: false) == false)
    }

    @Test("止めた押下の離脱は、ルールを空にした後・一時停止の後も止め続け、押しっぱなしの繰り返しも通さない")
    func capturedKeyStaysSwallowedWhileWaiting() {
        var c = KeyCaptureState<UInt32>()
        _ = c.keyDown(KeyCode.space, enabled: true, match: { KeyCode.space })
        // 一時停止（新しい押下は取り込まない）。押しっぱなしの繰り返しは止める
        guard case .swallow = c.keyDown(KeyCode.space, enabled: false, match: { nil }) else { Issue.record("repeat passed"); return }
        guard case .released = c.keyUp(KeyCode.space) else { Issue.record("key-up passed"); return }
        #expect(c.isEmpty)
    }
}

@Suite("v0.4 R3 中4: Info.plist があるだけの .app は、巡回・起動の候補にしない")
struct ReviewV04R3AppBundleTests {
    /// 一時フォルダに .app の形のフォルダを作る
    final class Fixture {
        let root: URL
        let fm = FileManager.default

        init() throws {
            root = fm.temporaryDirectory.appendingPathComponent("wk-bundle-\(UUID().uuidString)")
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { try? fm.removeItem(at: root) }

        static let validInfo: [String: Any] = ["CFBundleExecutable": "Fixture", "CFBundleIdentifier": "com.example.fixture",
                                               "CFBundlePackageType": "APPL"]

        func app(_ name: String, info: Data?, executable: String? = "Fixture") throws -> URL {
            let app = root.appendingPathComponent(name)
            try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            if let info { try info.write(to: app.appendingPathComponent("Contents/Info.plist")) }
            if let executable { try Data("#!/bin/sh\n".utf8).write(to: app.appendingPathComponent("Contents/MacOS/\(executable)")) }
            return app
        }

        static func plist(_ value: Any) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        }
    }

    @Test("Info.plist がアプリのものとして読め、実行ファイルがあるフォルダだけをアプリとして扱う（リンク経由でも）")
    func validBundle() throws {
        let f = try Fixture()
        let app = try f.app("Valid.app", info: Fixture.plist(Fixture.validInfo))
        #expect(AppBundleCheck.isApplicationBundle(at: app))
        let link = f.root.appendingPathComponent("Link.app")
        try f.fm.createSymbolicLink(at: link, withDestinationURL: app)
        #expect(AppBundleCheck.isApplicationBundle(at: link))
        // バイナリ形式の Info.plist も読める
        let binary = try PropertyListSerialization.data(fromPropertyList: Fixture.validInfo, format: .binary, options: 0)
        #expect(AppBundleCheck.isApplicationBundle(at: try f.app("Binary.app", info: binary)))
    }

    @Test("Info.plist がフォルダ・空のファイル・壊れた内容・辞書でない・リンクのものは、アプリとして扱わない")
    func invalidInfoPlist() throws {
        let f = try Fixture()
        // Info.plist がフォルダ
        let dir = try f.app("Dir.app", info: nil)
        try f.fm.createDirectory(at: dir.appendingPathComponent("Contents/Info.plist"), withIntermediateDirectories: true)
        #expect(!AppBundleCheck.isApplicationBundle(at: dir))
        // 空のファイル・壊れた property list・辞書でない property list
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("Empty.app", info: Data())))
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("Broken.app", info: Data("<plist><dict>".utf8))))
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("Array.app", info: Fixture.plist(["Fixture"]))))
        // Info.plist が無い
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("Missing.app", info: nil)))
        // Info.plist がリンク（通常のファイルではない）
        let linked = try f.app("Linked.app", info: nil)
        let real = f.root.appendingPathComponent("real-info.plist")
        try Fixture.plist(Fixture.validInfo).write(to: real)
        try f.fm.createSymbolicLink(at: linked.appendingPathComponent("Contents/Info.plist"), withDestinationURL: real)
        #expect(!AppBundleCheck.isApplicationBundle(at: linked))
    }

    @Test("実行ファイルの指定が無い・ファイル名でない・実行ファイルが無い・フォルダのものは、アプリとして扱わない")
    func invalidExecutable() throws {
        let f = try Fixture()
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("NoKey.app", info: Fixture.plist(["CFBundleIdentifier": "com.example.x"]))))
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("EmptyName.app", info: Fixture.plist(["CFBundleExecutable": ""]))))
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("NotString.app", info: Fixture.plist(["CFBundleExecutable": 1]))))
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("Path.app", info: Fixture.plist(["CFBundleExecutable": "../MacOS/Fixture"]))))
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("DotDot.app", info: Fixture.plist(["CFBundleExecutable": ".."]))))
        #expect(!AppBundleCheck.isApplicationBundle(at: try f.app("NoExe.app", info: Fixture.plist(Fixture.validInfo), executable: nil)))
        let exeDir = try f.app("ExeDir.app", info: Fixture.plist(Fixture.validInfo), executable: nil)
        try f.fm.createDirectory(at: exeDir.appendingPathComponent("Contents/MacOS/Fixture"), withIntermediateDirectories: true)
        #expect(!AppBundleCheck.isApplicationBundle(at: exeDir))
        // フォルダでない .app
        let file = f.root.appendingPathComponent("File.app")
        try Data().write(to: file)
        #expect(!AppBundleCheck.isApplicationBundle(at: file))
        #expect(!AppBundleCheck.isApplicationBundle(at: f.root.appendingPathComponent("Nothing.app")))
    }

    @Test("Info.plist の内容から実行ファイルの名前を取り出す（アプリの Info.plist として読めなければ nil）")
    func executableName() throws {
        #expect(AppBundleCheck.executableName(infoPlist: try Fixture.plist(Fixture.validInfo)) == "Fixture")
        #expect(AppBundleCheck.executableName(infoPlist: Data()) == nil)
        #expect(AppBundleCheck.executableName(infoPlist: Data("not a plist".utf8)) == nil)
        #expect(AppBundleCheck.executableName(infoPlist: try Fixture.plist(["CFBundleExecutable": "a/b"])) == nil)
    }

    @Test("名前で探した候補も、Info.plist がフォルダ・空・壊れているものは選ばない（Bundle ID を指定しなくても）")
    func resolverRejectsFakeBundles() throws {
        let f = try Fixture()
        let dir = try f.app("Fixture.app", info: nil)
        try f.fm.createDirectory(at: dir.appendingPathComponent("Contents/Info.plist"), withIntermediateDirectories: true)
        _ = try f.app("Empty.app", info: Data())
        _ = try f.app("Broken.app", info: Data("<plist>".utf8))
        let real = try f.app("Real.app", info: Fixture.plist(Fixture.validInfo))
        let r = AppResolver(lookupBundleID: { _ in nil }, bundleIDAt: { _ in nil },
                            exists: { FileManager.default.fileExists(atPath: $0.path) },
                            searchDirectories: [f.root], isBundle: AppBundleCheck.isApplicationBundle)
        #expect(r.resolve(bundleID: "", name: "Fixture", path: "") == nil)
        #expect(r.resolve(bundleID: "", name: "Empty", path: "") == nil)
        #expect(r.resolve(bundleID: "", name: "Broken", path: "") == nil)
        #expect(r.resolve(bundleID: "", name: "", path: dir.path) == nil)
        #expect(!r.prefersPickedPath(bundleID: "", path: dir.path))
        #expect(r.resolve(bundleID: "", name: "Real", path: "")?.lastPathComponent == real.lastPathComponent)
    }
}

@Suite("v0.4 R3 軽微1: 成果物の置き換えのロックは OS のファイルロック（持ち主の記録・残ったロックの取り直しが無い）")
struct ReviewV04R3ReplaceLockTests {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let lib = repo.appendingPathComponent("scripts/lib/replace-lock.sh").path

    final class Sandbox {
        let dir: URL
        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("wk-lock-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: dir) }
        var lock: String { dir.appendingPathComponent("replace.flock").path }
        var log: URL { dir.appendingPathComponent("log") }
    }

    /// ロックの関数を読み込んだ bash で script を実行する（$1 = ロックのファイル、$2 = 記録用のファイル）
    static func bash(_ script: String, _ box: Sandbox, stdin: Pipe? = nil, stdout: Pipe? = nil) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", ". \"$0\"; " + script, lib, box.lock, box.log.path]
        p.standardInput = stdin ?? FileHandle.nullDevice
        p.standardOutput = stdout ?? FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    @Test("ロックを持ったプロセスが強制終了されても、ロックは OS が外し、次の取得はすぐ成功する")
    func killedOwnerReleasesLock() throws {
        let box = try Sandbox()
        // 持ち主: ロックを取り、標準入力を待つ（子プロセスを作らずに待つ）
        let (input, output) = (Pipe(), Pipe())
        let owner = try Self.bash("acquire_replace_lock \"$1\" 10 && echo locked && read -r _", box, stdin: input, stdout: output)
        #expect(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).contains("locked"))
        // 持っている間は、ほかのプロセスは取れない（待つ時間を過ぎたら失敗）
        let blocked = try Self.bash("acquire_replace_lock \"$1\" 0.3", box)
        blocked.waitUntilExit()
        #expect(blocked.terminationStatus == 1)
        // 持ち主を強制終了する（終了時の後始末は走らない）
        kill(owner.processIdentifier, SIGKILL)
        owner.waitUntilExit()
        let started = Date()
        let next = try Self.bash("acquire_replace_lock \"$1\" 10", box)
        next.waitUntilExit()
        #expect(next.terminationStatus == 0)
        #expect(Date().timeIntervalSince(started) < 5)
        // ロック用のファイルは残っていてよい（中身は持ち主の記録ではない）
        #expect((try? Data(contentsOf: URL(fileURLWithPath: box.lock)))?.isEmpty == true)
    }

    @Test("同時に走らせても、ロックの中の処理は1つずつ（始まりと終わりが入り交じらない）")
    func mutualExclusion() throws {
        let box = try Sandbox()
        let workers = try (0..<6).map { i in
            try Self.bash("acquire_replace_lock \"$1\" 60 || exit 9; echo \"start \(i)\" >> \"$2\"; sleep 0.05; echo \"end \(i)\" >> \"$2\"", box)
        }
        for w in workers {
            w.waitUntilExit()
            #expect(w.terminationStatus == 0)
        }
        let lines = String(decoding: try Data(contentsOf: box.log), as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(lines.count == 12)
        for i in stride(from: 0, to: lines.count - 1, by: 2) {
            #expect(lines[i].hasPrefix("start "))
            #expect(lines[i + 1] == lines[i].replacingOccurrences(of: "start", with: "end"))
        }
    }
}
