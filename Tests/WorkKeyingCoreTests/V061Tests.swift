import Foundation
import Testing
@testable import WorkKeyingCore

// v0.6.1: 利用者のフィードバック
// 1. 新機能「前のアプリに戻る」（直前に使っていたアプリへ切り替え、もう一度押すと戻る）
// 2. Chrome リモート デスクトップなどを開いていると Work Keying が反応しなくなる（安全な入力の残留・キーボードの取り込みの検知、
//    止まったイベントタップの復旧）

private let own: Int32 = 999

private func app(_ pid: Int32, _ name: String? = nil) -> RecentApp {
    RecentApp(pid: pid, bundleID: name.map { "com.example.\($0.lowercased())" }, name: name)
}

// MARK: - 前のアプリの履歴

@Suite("v0.6.1 前のアプリに戻る: 履歴と戻る先")
struct V061PreviousAppHistoryTests {
    @Test("前面になったアプリを先頭へ移す（重複しない）。Work Keying 自身・PID の無いものは入れない")
    func activatedOrder() {
        var h = RecentAppHistory(ownPID: own)
        h.activated(app(1, "Safari"))
        h.activated(app(2, "Notes"))
        h.activated(app(own, "Work Keying"))
        h.activated(app(0, "Unknown"))
        h.activated(app(-5, "Bad"))
        h.activated(app(1, "Safari"))
        #expect(h.entries.map(\.pid) == [1, 2])
    }

    @Test("覚えておく件数には上限がある（古いものから捨てる）")
    func capacity() {
        var h = RecentAppHistory(ownPID: own)
        for pid in 1...Int32(RecentAppHistory.capacity + 5) { h.activated(app(pid)) }
        #expect(h.entries.count == RecentAppHistory.capacity)
        #expect(h.entries.first?.pid == Int32(RecentAppHistory.capacity + 5))
        #expect(!h.entries.contains { $0.pid == 1 })
    }

    @Test("押すたびに 2 つのアプリを行き来する（⌘Tab を1回押して離すのと同じ）")
    func toggles() {
        var h = RecentAppHistory(ownPID: own)
        h.activated(app(1, "Safari"))
        h.activated(app(2, "Notes"))
        // 今は Notes。戻る先は Safari
        #expect(h.target(frontPID: 2) { _ in true }?.pid == 1)
        h.activated(app(1, "Safari")) // 切り替えた通知
        #expect(h.target(frontPID: 1) { _ in true }?.pid == 2)
        h.activated(app(2, "Notes"))
        #expect(h.target(frontPID: 2) { _ in true }?.pid == 1)
    }

    @Test("前面が Work Keying（設定画面など）や履歴に無いアプリのときは、最後に使っていたアプリへ戻る")
    func frontNotInHistory() {
        var h = RecentAppHistory(ownPID: own)
        h.activated(app(1, "Safari"))
        h.activated(app(2, "Notes"))
        #expect(h.target(frontPID: own) { _ in true }?.pid == 2)
        #expect(h.target(frontPID: 77) { _ in true }?.pid == 2)
        #expect(h.target(frontPID: nil) { _ in true }?.pid == 2)
    }

    @Test("終了したアプリは飛ばして履歴から消す（終了の通知を取りこぼしても安全）")
    func skipsTerminated() {
        var h = RecentAppHistory(ownPID: own)
        h.activated(app(1, "Safari"))
        h.activated(app(2, "Notes"))
        h.activated(app(3, "Terminal"))
        // Notes は終了の通知が届かないまま終わっていた
        let t = h.target(frontPID: 3) { $0 != 2 }
        #expect(t?.pid == 1)
        #expect(h.entries.map(\.pid) == [3, 1])
        // 終了の通知
        h.terminated(pid: 1)
        #expect(h.target(frontPID: 3) { _ in true } == nil)
        #expect(h.entries.map(\.pid) == [3])
    }

    @Test("前面にできなかったアプリは、動いているので履歴に残したまま次の候補へ進む")
    func excludingTried() {
        var h = RecentAppHistory(ownPID: own)
        h.activated(app(1, "Safari"))
        h.activated(app(2, "Notes"))
        h.activated(app(3, "Terminal"))
        #expect(h.target(frontPID: 3, excluding: [2]) { _ in true }?.pid == 1)
        #expect(h.target(frontPID: 3, excluding: [2, 1]) { _ in true } == nil)
        #expect(h.entries.map(\.pid) == [3, 2, 1])
    }

    @Test("戻る先が無い（起動直後・ほかのアプリをまだ使っていない）ときは nil")
    func noTarget() {
        var h = RecentAppHistory(ownPID: own)
        #expect(h.target(frontPID: 1) { _ in true } == nil)
        h.activated(app(1, "Safari"))
        #expect(h.target(frontPID: 1) { _ in true } == nil)
        #expect(h.candidates(frontPID: 1).isEmpty)
    }

    @Test("表示名と知らせる文")
    func messages() {
        #expect(RecentApp(pid: 1, bundleID: "com.apple.Safari", name: "Safari").displayName == "Safari")
        #expect(RecentApp(pid: 1, bundleID: "com.apple.Safari", name: "  ").displayName == "com.apple.Safari")
        #expect(RecentApp(pid: 1).displayName == "前のアプリ")
        #expect(PreviousAppMessage.switched(to: app(1, "Safari")) == "Safari に切り替え")
        #expect(PreviousAppMessage.activationFailed(app(1, "Safari")) == "Safari を前面にできませんでした")
        #expect(PreviousAppMessage.noTarget.contains("戻る先のアプリがありません"))
    }
}

// MARK: - previousApp の操作・保存形式・テンプレート

@Suite("v0.6.1 前のアプリに戻る: 操作の保存形式・設定と書き出しの互換性")
struct V061PreviousAppActionTests {
    @Test("previousApp は {\"previousApp\":{}} で往復する。種類・ラベル・アイコン・初期値")
    func codable() throws {
        let json = String(data: try JSONEncoder().encode(ShortcutAction.previousApp), encoding: .utf8)
        #expect(json == #"{"previousApp":{}}"#)
        #expect(try JSONDecoder().decode(ShortcutAction.self, from: Data(#"{"previousApp":{}}"#.utf8)) == .previousApp)
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x71), action: .previousApp)
        #expect(try JSONDecoder().decode(ShortcutBinding.self, from: try JSONEncoder().encode(b)) == b)
        #expect(ShortcutAction.previousApp.kind == .previousApp)
        #expect(ShortcutAction.previousApp.label() == "前のアプリに戻る")
        #expect(ShortcutAction.Kind.previousApp.symbol == "arrow.uturn.backward.square")
        #expect(ShortcutAction.Kind.allCases.contains(.previousApp))
        #expect(ShortcutAction.Kind.previousApp.defaultAction(snippets: [], folders: []) == .previousApp)
        #expect(ShortcutAction.previousApp.sentCombos.isEmpty && ShortcutAction.previousApp.editCombo == nil)
        #expect(ShortcutAction.previousApp.shortLabel() == "前のアプリ")
        // 操作が2つ書かれたものは読まない
        #expect((try? JSONDecoder().decode(ShortcutAction.self, from: Data(#"{"previousApp":{},"copy":{}}"#.utf8))) == nil)
    }

    @Test("キーを送らないので、どのトリガーも塞がない（単押し・ダブルタップ・長押しどれでも使える）")
    func runnable() {
        var s = AppSettings()
        for trigger in [TriggerStyle.single, .doubleTap, .longPress] {
            let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x71), action: .previousApp, trigger: trigger)
            s.bindings = [b]
            #expect(ShortcutValidator.isRunnable(b, in: s))
        }
    }

    @Test("書き出し: previousApp を使うと形式 6（v0.6.0 までは読まない）。使わなければ今までどおり")
    func exportFormat() throws {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x71), action: .previousApp)
        #expect(b.usesV061Features && !b.usesV06Features && !b.usesV051Features)
        #expect(SettingsExport.currentFormatVersion == 6)
        #expect(SettingsExport(appVersion: "0.6.1", exportedAt: Date(), bindings: [b], snippets: []).formatVersion == 6)
        let todo = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .toggleTodo)
        #expect(SettingsExport(appVersion: "0.6.1", exportedAt: Date(), bindings: [todo], snippets: []).formatVersion == 5)
        var s = AppSettings()
        s.bindings = [b]
        let data = try SettingsTransfer.export(settings: s, snippets: [], appVersion: "0.6.1")
        let parsed = try SettingsTransfer.parse(data).get()
        #expect(parsed.formatVersion == 6)
        #expect(parsed.bindings.map(\.action) == [.previousApp])
        let plan = SettingsTransfer.plan(parsed, current: AppSettings(), currentSnippets: [], mode: .merge)
        #expect(plan.bindings.contains { $0.action == .previousApp })
    }

    @Test("テンプレート「前のアプリに戻る（F15）」を足せる。同じキーが既にあれば足さない")
    func template() throws {
        let t = try #require(ShortcutTemplate.all.first { $0.id == "previous-app-f15" })
        let made = t.make()
        #expect(made.map(\.action) == [.previousApp] && made.first?.combo == KeyCombo(keyCode: 0x71))
        var s = AppSettings()
        #expect(ShortcutTemplate.append(made, to: &s.bindings) == 1)
        #expect(ShortcutValidator.isRunnable(s.bindings.last!, in: s))
        #expect(ShortcutTemplate.append(t.make(), to: &s.bindings) == 0)
    }

    @Test("設定ファイルは形式 7。previousApp を含む設定が往復する")
    func settingsCompatible() throws {
        var s = AppSettings()
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: 0x71), action: .previousApp))
        let decoded = try JSONDecoder().decode(AppSettings.self, from: try JSONEncoder().encode(s))
        #expect(decoded.bindings.last?.action == .previousApp)
        #expect(AppSettings.currentVersion == 7)
    }

    @Test("v0.6.0（形式 6）の設定は移行の合図を出して（複製を作る）形式 7 で保存する。形式 8（未来）は上書きしない")
    func settingsMigration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wk-v061-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        try Data(#"{"version":6,"bindings":[]}"#.utf8).write(to: store.paths.settings)
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(st.settingsMigratedFrom == 6 && st.saveSettingsNow && st.settingsWritable)
        #expect(st.settings.version == 7)
        try Data(#"{"version":8,"bindings":[]}"#.utf8).write(to: store.paths.settings)
        let future = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(future.settingsFromNewerVersion && !future.settingsWritable)
    }
}

// MARK: - キー入力の状態（安全な入力・キーボードの取り込み）

private func sample(secure: Bool = false, owner: Int32? = nil, mode: Int32? = 0, front: Int32? = 10) -> InputHealthSample {
    InputHealthSample(secureInput: secure, secureInputPID: owner, hotKeyMode: mode, frontPID: front)
}

@Suite("v0.6.1 キー入力の状態: 安全な入力の残留・グローバルホットキーの無効化の検知")
struct V061InputHealthTests {
    @Test("グローバルホットキーの動作モードは、意味が確かな値（1・2）だけを無効化とみなす")
    func hotKeyMode() {
        #expect(GlobalHotKeyMode.isDisabled(1) && GlobalHotKeyMode.isDisabled(2))
        #expect(!GlobalHotKeyMode.isDisabled(0) && !GlobalHotKeyMode.isDisabled(nil) && !GlobalHotKeyMode.isDisabled(4))
    }

    @Test("前面のアプリのパスワード欄（安全な入力）は普段どおり。知らせず、アイコンも変えない")
    func secureInFront() {
        var t = InputHealthTracker()
        #expect(t.update(sample(secure: true, owner: 10, front: 10), now: 0) == nil)
        #expect(t.update(sample(secure: true, owner: 10, front: 10), now: 60) == nil)
        #expect(t.status == .secureInputInFront(pid: 10))
        #expect(!t.status.isBlocking)
    }

    @Test("前面にいないアプリが安全な入力を有効にしたまま 3 秒続いたら残留として 1 回だけ知らせる")
    func secureStuck() {
        var t = InputHealthTracker()
        // Chrome（pid 20）が PIN 欄の後、別のアプリ（pid 10）へ切り替えても解除しない
        #expect(t.update(sample(secure: true, owner: 20, front: 10), now: 100) == nil)
        #expect(t.update(sample(secure: true, owner: 20, front: 10), now: 102) == nil)
        #expect(!t.status.isBlocking) // 切り替えの直後は待つ
        #expect(t.update(sample(secure: true, owner: 20, front: 10), now: 103) == .secureInputStuck(pid: 20))
        #expect(t.status == .secureInputStuck(pid: 20) && t.status.isBlocking)
        #expect(t.update(sample(secure: true, owner: 20, front: 10), now: 200) == nil) // 続いても 2 回目は出さない
        // 解除されたら普段どおり。また残ったら、また知らせる
        #expect(t.update(sample(), now: 210) == nil)
        #expect(t.status == .ok)
        _ = t.update(sample(secure: true, owner: 20, front: 10), now: 220)
        #expect(t.update(sample(secure: true, owner: 20, front: 10), now: 223) == .secureInputStuck(pid: 20))
    }

    @Test("持ち主が前面に戻ったら待ち時間を数え直す。持ち主が変わったら別の出来事として知らせる")
    func secureOwnerChanges() {
        var t = InputHealthTracker()
        _ = t.update(sample(secure: true, owner: 20, front: 10), now: 0)
        _ = t.update(sample(secure: true, owner: 20, front: 20), now: 2) // 持ち主のアプリへ戻った
        #expect(t.update(sample(secure: true, owner: 20, front: 10), now: 4) == nil)
        #expect(t.update(sample(secure: true, owner: 20, front: 10), now: 6) == nil)
        #expect(t.update(sample(secure: true, owner: 20, front: 10), now: 7) == .secureInputStuck(pid: 20))
        #expect(t.update(sample(secure: true, owner: 30, front: 10), now: 8) == nil)
        #expect(t.update(sample(secure: true, owner: 30, front: 10), now: 11) == .secureInputStuck(pid: 30))
    }

    @Test("安全な入力の持ち主が分からないときは、残留かどうか判断できないので知らせない")
    func secureUnknownOwner() {
        var t = InputHealthTracker()
        for now in stride(from: 0.0, through: 30, by: 2) {
            #expect(t.update(sample(secure: true, owner: nil, front: 10), now: now) == nil)
        }
        #expect(!t.status.isBlocking)
    }

    @Test("グローバルホットキーの無効化は 3 秒続いたら知らせる。同じアプリについては 1 回だけ")
    func hotKeysDisabled() {
        var t = InputHealthTracker()
        #expect(t.update(sample(mode: 1, front: 40), now: 0) == nil)
        #expect(t.status == .ok)
        #expect(t.update(sample(mode: 1, front: 40), now: 3) == .hotKeysDisabled(frontPID: 40))
        #expect(t.status == .hotKeysDisabled(frontPID: 40) && t.status.isBlocking)
        #expect(t.update(sample(mode: 0, front: 40), now: 5) == nil)
        #expect(t.status == .ok)
        // 同じアプリでもう一度（仮想マシンを開き直すなど）: 表示はするが、知らせない
        _ = t.update(sample(mode: 1, front: 40), now: 10)
        #expect(t.update(sample(mode: 1, front: 40), now: 13) == nil)
        #expect(t.status == .hotKeysDisabled(frontPID: 40))
        // 別のアプリ
        _ = t.update(sample(mode: 0, front: 50), now: 20)
        _ = t.update(sample(mode: 1, front: 50), now: 21)
        #expect(t.update(sample(mode: 1, front: 50), now: 24) == .hotKeysDisabled(frontPID: 50))
    }

    @Test("両方のときは、単押しも止まるグローバルホットキーの無効化を表示する")
    func bothPrefersHotKeys() {
        var t = InputHealthTracker()
        _ = t.update(sample(secure: true, owner: 20, mode: 1, front: 10), now: 0)
        let n = t.update(sample(secure: true, owner: 20, mode: 1, front: 10), now: 3)
        #expect(n == .hotKeysDisabled(frontPID: 10))
        #expect(t.status == .hotKeysDisabled(frontPID: 10))
        // ホットキーの無効化が終われば、残っている安全な入力を表示する
        _ = t.update(sample(secure: true, owner: 20, mode: 0, front: 10), now: 5)
        #expect(t.status == .secureInputStuck(pid: 20))
    }

    @Test("メニューの項目・説明。Chrome のときは Chrome を開き直す案内を足す")
    func texts() {
        #expect(InputHealthStatus.ok.menuTitle(appName: "X") == nil)
        #expect(InputHealthStatus.secureInputStuck(pid: 1).menuTitle(appName: "Chrome リモート デスクトップ")?.contains("Chrome リモート デスクトップ") == true)
        #expect(InputHealthStatus.hotKeysDisabled(frontPID: 1).menuTitle(appName: nil)?.contains("ほかのアプリ") == true)
        // CGS の値からは、どのアプリが無効にしたか分からない。前面のアプリと断定しない
        #expect(InputHealthStatus.hotKeysDisabled(frontPID: 1).menuTitle(appName: "UTM")?.contains("可能性") == true)
        #expect(InputHealthStatus.hotKeysDisabled(frontPID: 1).detail(appName: "UTM", bundleID: nil).contains("とは限りません"))
        let chrome = InputHealthStatus.secureInputStuck(pid: 1)
            .detail(appName: "Chrome リモート デスクトップ", bundleID: "com.google.Chrome.app.cmkncekebbebpfilplodngbpllndjkfo")
        #expect(chrome.contains("Chrome を終了（⌘Q）して開き直してください"))
        let other = InputHealthStatus.secureInputStuck(pid: 1).detail(appName: "Terminal", bundleID: "com.apple.Terminal")
        #expect(!other.contains("Chrome") && other.contains("Terminal を終了して開き直すと戻ります"))
        #expect(InputHealthStatus.isChrome(appName: "Google Chrome", bundleID: nil))
        #expect(InputHealthStatus.isChrome(appName: nil, bundleID: "com.google.Chrome"))
        #expect(!InputHealthStatus.isChrome(appName: "Safari", bundleID: "com.apple.Safari"))
        #expect(InputHealthNotice.secureInputStuck(pid: 1).message(appName: "Chrome").contains("ダブルタップ・長押し"))
        #expect(InputHealthNotice.hotKeysDisabled(frontPID: 1).message(appName: "UTM").contains("単押し"))
        #expect(InputHealthStatus.hotKeysDisabled(frontPID: 7).culpritPID == 7 && InputHealthStatus.ok.culpritPID == nil)
    }

    @Test("メニューバーのアイコン: 一時停止・素通し・録音中を、ほかのアプリによる停止より先に出す")
    func menuBarState() {
        #expect(MenuBarState.resolve(paused: false, holdingVoiceKey: false, inputBlocked: true) == .inputBlocked)
        #expect(MenuBarState.resolve(paused: true, holdingVoiceKey: false, inputBlocked: true) == .paused)
        #expect(MenuBarState.resolve(paused: false, holdingVoiceKey: false, passThrough: true, inputBlocked: true) == .passThrough)
        #expect(MenuBarState.resolve(paused: false, holdingVoiceKey: true, inputBlocked: true) == .recording)
        #expect(MenuBarState.resolve(paused: false, holdingVoiceKey: false) == .normal)
        #expect(MenuBarState.inputBlocked.symbolName == "exclamationmark.triangle")
        #expect(MenuBarState.inputBlocked.accessibilityLabel.contains("キー入力を止めています"))
    }
}

// MARK: - イベントタップの復旧

@Suite("v0.6.1 イベントタップの復旧: 通知なしに止まったタップを動かし直す")
struct V061TapRecoveryTests {
    @Test("動かしていない・正常なら何もしない。止められていたら再開、無効・作り直しに失敗して無いなら作り直す")
    func decide() {
        #expect(TapRecovery.decide(wanted: false, hasTap: false, isValid: false, isEnabled: false) == .none)
        #expect(TapRecovery.decide(wanted: true, hasTap: true, isValid: true, isEnabled: true) == .none)
        #expect(TapRecovery.decide(wanted: true, hasTap: true, isValid: true, isEnabled: false) == .reenable)
        #expect(TapRecovery.decide(wanted: true, hasTap: true, isValid: false, isEnabled: false) == .recreate)
        #expect(TapRecovery.decide(wanted: true, hasTap: true, isValid: false, isEnabled: true) == .recreate)
        // 作り直しに失敗してポートが無い: 次の確認でもう一度作り直す
        #expect(TapRecovery.decide(wanted: true, hasTap: false, isValid: false, isEnabled: false) == .recreate)
    }

    @Test("失敗は成功として数えない")
    func result() {
        #expect(TapRecoveryResult.after(.none, succeeded: true) == .none)
        #expect(TapRecoveryResult.after(.reenable, succeeded: true) == .reenabled)
        #expect(TapRecoveryResult.after(.reenable, succeeded: false) == .failed)
        #expect(TapRecoveryResult.after(.recreate, succeeded: true) == .recreated)
        #expect(TapRecoveryResult.after(.recreate, succeeded: false) == .failed)
        #expect(TapRecoveryResult.reenabled.recovered && TapRecoveryResult.recreated.recovered)
        #expect(!TapRecoveryResult.failed.recovered && !TapRecoveryResult.none.recovered)
    }

    @Test("止まっていた後は、溜まっていた入力と、止まる前に取り込みを決めた押下を捨てる")
    func inboxInvalidate() {
        var inbox = GestureInbox<Int, String, [String]>(rules: 0)
        _ = inbox.update(rules: 1, enabled: true)
        let before = inbox.generation
        inbox.append("a", isPress: true, generation: before)
        inbox.invalidate(lost: [])
        #expect(inbox.generation == before + 1)
        // 旧キューの残り（止まる前の世代の押下）が後から届いても捨てる。離脱は届ける
        inbox.append("old", isPress: true, generation: before)
        inbox.append("up", isPress: false, generation: before)
        inbox.append("new", isPress: true, generation: inbox.generation)
        #expect(inbox.drain() == ["up", "new"])
    }
}

// MARK: - 観察できないとき・切り替え中（v0.6.1 第1回レビュー 中3・中4）

@Suite("v0.6.1 第1回レビュー: 画面のロック中は判定しない・前のアプリへの切り替え中の扱い")
struct V061ReviewTests {
    @Test("画面のロック中・ほかの利用者に切り替えている間は、状態を ok に戻して知らせない。戻ったら数え直す")
    func unobservable() {
        var t = InputHealthTracker()
        _ = t.update(InputHealthSample(secureInput: false, secureInputPID: nil, hotKeyMode: 1, frontPID: 40), now: 0)
        #expect(t.update(InputHealthSample(secureInput: false, secureInputPID: nil, hotKeyMode: 4, frontPID: 40, observable: false), now: 3) == nil)
        #expect(t.status == .ok)
        for now in stride(from: 4.0, through: 20, by: 2) {
            #expect(t.update(InputHealthSample(secureInput: true, secureInputPID: 30, hotKeyMode: 1, frontPID: 10, observable: false), now: now) == nil)
        }
        #expect(t.status == .ok)
        // 戻った直後は数え直す（3 秒たってから知らせる）
        #expect(t.update(InputHealthSample(secureInput: false, secureInputPID: nil, hotKeyMode: 1, frontPID: 40), now: 21) == nil)
        #expect(t.update(InputHealthSample(secureInput: false, secureInputPID: nil, hotKeyMode: 1, frontPID: 40), now: 24) == .hotKeysDisabled(frontPID: 40))
    }

    @Test("切り替え中（前面になった通知の前）は、切り替え先を今の前面とみなす。期限を過ぎたら報告どおり")
    func effectiveFront() {
        var s = PreviousAppSwitchSession()
        #expect(s.effectiveFront(reported: 10, now: 0) == 10)
        _ = s.begin(target: app(20, "B"), now: 100)
        #expect(s.effectiveFront(reported: 10, now: 100.5) == 20)
        #expect(s.effectiveFront(reported: 10, now: 100 + PreviousAppSwitchSession.window + 0.1) == 10)
    }

    @Test("切り替え先が前面になったら成功。ほかのアプリが前面になったら切り替えは終わり（成功を知らせない）")
    func activated() {
        var s = PreviousAppSwitchSession()
        _ = s.begin(target: app(20, "B"), now: 0)
        #expect(s.activated(pid: 20) == app(20, "B"))
        #expect(s.pending == nil && s.activated(pid: 20) == nil)
        _ = s.begin(target: app(20, "B"), now: 1)
        #expect(s.activated(pid: 30) == nil && s.pending == nil)
    }

    @Test("期限: 今の切り替えのものだけが効く。古い期限・成功の後・取り消しの後は何もしない")
    func expire() {
        var s = PreviousAppSwitchSession()
        let first = s.begin(target: app(20, "B"), now: 0)
        let second = s.begin(target: app(30, "C"), now: 1)
        #expect(first != second)
        #expect(s.expire(token: first) == nil)
        #expect(s.expire(token: second) == app(30, "C") && s.pending == nil)
        let third = s.begin(target: app(20, "B"), now: 2)
        _ = s.activated(pid: 20)
        #expect(s.expire(token: third) == nil)
        let fourth = s.begin(target: app(20, "B"), now: 3)
        s.cancel()
        #expect(s.expire(token: fourth) == nil && s.effectiveFront(reported: 10, now: 3.1) == 10)
    }
}

// MARK: - 第2回レビュー（中1・中2・軽微3）

/// アプリの GestureKeyTap / AppDelegate と同じ手順（タップのスレッドは受信箱へ入れるだけ、メインは drain で受け取った順に処理する。
/// 時間切れのタイマーも先に drain する）
private struct LossHarness {
    let id = UUID()
    var inbox = GestureInbox<[String], String, [String]>(rules: [])
    var capture = KeyCaptureState<String>()
    var machine = TriggerGestureMachine()
    var log: [String] = []

    init() { _ = inbox.update(rules: ["rule"], enabled: true) }

    /// タップの keyDown（世代は取り込むと決めたときに読み、記録するときにもう一度確かめる。sessionCurrent は記録の時点で
    /// 呼び出し元のタップがまだ現行か。アプリでは記録と同じロックの中で確かめる）
    mutating func keyDown(_ code: UInt32, name: String, decidedAt generation: Int, sessionCurrent: Bool = true) -> KeyCaptureState<String>.Down {
        let r = capture.keyDown(code, enabled: inbox.isCurrent(generation) && sessionCurrent) { name }
        if case .captured = r { inbox.append(name, isPress: true, generation: generation) }
        return r
    }

    /// タップが止まっていた（タップのスレッドで後始末を受信箱へ入れる）
    mutating func lost() { inbox.invalidate(lost: capture.reset()) }

    /// メインスレッドの drain
    mutating func drain(now: TimeInterval) {
        for item in inbox.drainItems() {
            switch item {
            case .lost(let held):
                log.append("lost:\(held.sorted().joined(separator: ","))")
                _ = machine.resetGestures()
            case .input(let name):
                log.append("press:\(name)")
                _ = machine.press(id, style: .doubleTap, now: now, origin: 7)
            }
        }
    }
}

@Suite("v0.6.1 第2回レビュー 中1: 復旧とコールバック・drain・時間切れ・後始末の順序")
struct V061Round2TapOrderTests {
    @Test("後始末は受信箱の列に入り、動かし直した後の入力より必ず先に取り出される（時間切れのタイマーが先に drain しても）")
    func lostIsOrdered() {
        var h = LossHarness()
        // 止まる前の 1 回目（ダブルタップの 1 回目を待っている）
        _ = h.keyDown(1, name: "old", decidedAt: h.inbox.generation)
        h.drain(now: 0)
        #expect(h.machine.deadline(h.id, style: .doubleTap) != nil)
        // タップが止まった → 後始末を列に入れる → 動かし直した後の新しい押下
        _ = h.capture.keyUp(1)
        h.lost()
        _ = h.keyDown(2, name: "new", decidedAt: h.inbox.generation)
        // タイマー（または非同期の drain）のどちらが先でも、後始末 → 新しい押下の順
        h.drain(now: 10)
        #expect(h.log == ["press:old", "lost:", "press:new"])
        // 新しい押下の判定は後始末で捨てられていない
        #expect(h.machine.deadline(h.id, style: .doubleTap) != nil)
    }

    @Test("取り出す前に 2 回止まっても、どちらの後始末も飛ばさない（押していたキーを離し損ねない）")
    func twoLosses() {
        var inbox = GestureInbox<[String], String, [String]>(rules: [])
        _ = inbox.update(rules: ["r"], enabled: true)
        inbox.invalidate(lost: ["a"])
        inbox.append("x", isPress: false, generation: inbox.generation)
        inbox.invalidate(lost: ["b"])
        #expect(inbox.drainItems() == [.lost(["a"]), .lost(["b"])])
        #expect(inbox.drainItems() == [])
    }

    @Test("宛先の問い合わせを待つ間に後始末が入ったら、その押下は取り込まない（キーはそのまま届ける）")
    func staleCallbackDoesNotCapture() {
        var h = LossHarness()
        // タップの古い呼び出し: 取り込むと決めた（世代を読んだ）後、問い合わせを待っている
        let decided = h.inbox.generation
        // その間に復旧が後始末をした
        h.lost()
        // 問い合わせから戻った古い呼び出しは取り込まない
        if case .pass = h.keyDown(5, name: "stale", decidedAt: decided) {} else { Issue.record("古い呼び出しが取り込んだ") }
        #expect(h.capture.isEmpty)
        h.drain(now: 1)
        #expect(h.log == ["lost:"])
        #expect(h.machine.deadline(h.id, style: .doubleTap) == nil)
        // 同じキーの次の押下（今の世代）は普段どおり取り込む
        let next = h.keyDown(5, name: "next", decidedAt: h.inbox.generation)
        if case .captured("next") = next {} else { Issue.record("今の世代の押下を取り込まなかった") }
    }

    @Test("後始末には、止まった時点で押していた扱いのルールが入る（離すため）")
    func lostCarriesHeld() {
        var h = LossHarness()
        _ = h.keyDown(1, name: "hold", decidedAt: h.inbox.generation)
        h.drain(now: 0)
        h.lost()
        h.drain(now: 1)
        #expect(h.log == ["press:hold", "lost:hold"])
    }
}

@Suite("v0.6.1 第2回レビュー 中2: 切り替えを待つ間に戻したとき、前の切り替え先の遅れた通知で今の切り替えを消さない")
struct V061Round2SwitchTests {
    @Test("A→B を待つ間に A へ戻した: 遅れて届いた B の通知の後も A を待ち、A の通知で成功する")
    func lateActivationOfSupersededTarget() {
        var s = PreviousAppSwitchSession()
        _ = s.begin(target: app(20, "B"), now: 0)
        // B の通知の前に押した（切り替え先 B を今の前面とみなし、A へ戻す）
        #expect(s.effectiveFront(reported: 10, now: 0.3) == 20)
        _ = s.begin(target: app(10, "A"), now: 0.3)
        // 前の切り替え先 B の通知が遅れて届く
        #expect(s.activated(pid: 20) == nil)
        #expect(s.pending?.target == app(10, "A"))
        #expect(s.effectiveFront(reported: 20, now: 0.5) == 10)
        // A の通知で成功
        #expect(s.activated(pid: 10) == app(10, "A"))
        #expect(s.pending == nil && s.superseded.isEmpty)
    }

    @Test("A の通知を取りこぼしても、期限の確認は消えない")
    func expireSurvivesLateActivation() {
        var s = PreviousAppSwitchSession()
        _ = s.begin(target: app(20, "B"), now: 0)
        let tokenA = s.begin(target: app(10, "A"), now: 0.3)
        _ = s.activated(pid: 20)
        #expect(s.expire(token: tokenA) == app(10, "A"))
    }

    @Test("前の切り替え先の通知を読み飛ばすのは 1 回だけ。ほかのアプリが前面になったら終わり")
    func supersededOnlyOnce() {
        var s = PreviousAppSwitchSession()
        _ = s.begin(target: app(20, "B"), now: 0)
        _ = s.begin(target: app(10, "A"), now: 0.3)
        #expect(s.activated(pid: 20) == nil && s.pending != nil)
        // B がもう一度前面になった（利用者が選んだ）: 切り替えは終わり
        #expect(s.activated(pid: 20) == nil && s.pending == nil)
        // 別の場合: 利用者がほかのアプリ C を選んだ
        _ = s.begin(target: app(20, "B"), now: 1)
        _ = s.begin(target: app(10, "A"), now: 1.3)
        #expect(s.activated(pid: 30) == nil && s.pending == nil && s.superseded.isEmpty)
    }

    @Test("同じ切り替え先を続けて頼んだときは、その通知を今の切り替えの成功として扱う")
    func sameTargetAgain() {
        var s = PreviousAppSwitchSession()
        _ = s.begin(target: app(20, "B"), now: 0)
        _ = s.begin(target: app(20, "B"), now: 0.5)
        #expect(s.superseded.isEmpty)
        #expect(s.activated(pid: 20) == app(20, "B"))
    }
}

@Suite("v0.6.1 第2回レビュー 軽微3: グローバルホットキーの無効化が続いている間は、前面のアプリが変わっても知らせ直さない")
struct V061Round2HotKeyTests {
    @Test("同じ無効化の間に前面のアプリが変わっても知らせない。可能性のあるアプリは無効化が始まったときの前面のアプリのまま")
    func frontChangeDoesNotRenotify() {
        var t = InputHealthTracker()
        _ = t.update(sample(mode: 1, front: 40), now: 0)
        #expect(t.update(sample(mode: 1, front: 40), now: 3) == .hotKeysDisabled(frontPID: 40))
        for (i, front) in [50, 60, 50, 70].enumerated() {
            #expect(t.update(sample(mode: 1, front: Int32(front)), now: 5 + Double(i) * 2) == nil)
            #expect(t.status == .hotKeysDisabled(frontPID: 40))
        }
        // 無効化が終わって、別のアプリでまた始まったら知らせる
        _ = t.update(sample(mode: 0, front: 50), now: 20)
        _ = t.update(sample(mode: 1, front: 50), now: 21)
        #expect(t.update(sample(mode: 1, front: 50), now: 24) == .hotKeysDisabled(frontPID: 50))
    }

    @Test("待っている間（3 秒未満）に前面のアプリが変わっても、無効化が始まったときから数える")
    func candidateFixedWhileWaiting() {
        var t = InputHealthTracker()
        _ = t.update(sample(mode: 1, front: 40), now: 0)
        _ = t.update(sample(mode: 1, front: 50), now: 2)
        #expect(t.update(sample(mode: 1, front: 50), now: 3) == .hotKeysDisabled(frontPID: 40))
        #expect(t.update(sample(mode: 1, front: 60), now: 5) == nil)
    }

    @Test("文言は前面のアプリと断定しない")
    func texts() {
        let title = InputHealthStatus.hotKeysDisabled(frontPID: 1).menuTitle(appName: "UTM") ?? ""
        #expect(title.contains("可能性") && !title.contains("前面の UTM"))
        #expect(InputHealthStatus.hotKeysDisabled(frontPID: 1).detail(appName: "UTM", bundleID: nil).contains("無効化が始まったときに前面だった UTMとは限りません"))
        #expect(!InputHealthNotice.hotKeysDisabled(frontPID: 1).message(appName: "UTM").contains("前面の"))
    }
}

// MARK: - 第3回レビュー（中1・中2）

/// テスト用のタップ（OS が止める・動かし直す）。復旧のゲートの closure から読み書きする
private final class FakeTap: @unchecked Sendable {
    private let lock = NSLock()
    private var _enabled = true
    private var _resets = 0
    private var _inputs: [String] = []
    private var _session = 1

    var enabled: Bool { lock.lock(); defer { lock.unlock() }; return _enabled }
    var resets: Int { lock.lock(); defer { lock.unlock() }; return _resets }
    var inputs: [String] { lock.lock(); defer { lock.unlock() }; return _inputs }
    var session: Int { lock.lock(); defer { lock.unlock() }; return _session }

    func disable() { lock.lock(); _enabled = false; lock.unlock() }
    func enable() { lock.lock(); _enabled = true; lock.unlock() }
    func recreate() { lock.lock(); _session += 1; _enabled = true; lock.unlock() }
    /// 入力の状態を捨てる（受け取り済みの入力も捨てる）
    func reset() { lock.lock(); _resets += 1; _inputs.removeAll(); lock.unlock() }
    func input(_ s: String) { lock.lock(); _inputs.append(s); lock.unlock() }

    func recover(_ gate: TapRecoveryGate) -> TapRecoveryResult {
        gate.recover(probe: { (wanted: true, hasTap: true, isValid: true, isEnabled: enabled) },
                     reset: { reset() }, reenable: { enable(); return true }, recreate: { recreate(); return true })
    }

    @discardableResult
    func notice(_ gate: TapRecoveryGate, session: Int) -> Bool {
        gate.disabledNotice(isCurrent: { session == self.session }, isEnabled: { enabled }, reset: { reset() }, reenable: { enable() })
    }
}

@Suite("v0.6.1 第3回レビュー 中1: 定期の確認と停止の通知で、復旧を二重に行わない")
struct V061Round3TapGateTests {
    @Test("停止の通知が先に動かし直していたら、定期の確認は何もしない")
    func noticeFirst() {
        let gate = TapRecoveryGate(), tap = FakeTap()
        tap.disable()
        #expect(tap.notice(gate, session: 1))
        tap.input("new")
        #expect(tap.recover(gate) == .none)
        #expect(tap.resets == 1 && tap.inputs == ["new"])
    }

    @Test("定期の確認が先に動かし直していたら、遅れて届いた停止の通知は何もしない（動かし直した後の入力を捨てない）")
    func periodicFirst() {
        let gate = TapRecoveryGate(), tap = FakeTap()
        tap.disable()
        #expect(tap.recover(gate) == .reenabled)
        tap.input("new")
        #expect(!tap.notice(gate, session: 1))
        #expect(tap.resets == 1 && tap.inputs == ["new"])
    }

    @Test("作り直した後に、外したタップの停止の通知が届いても何もしない")
    func staleSession() {
        let gate = TapRecoveryGate(), tap = FakeTap()
        let recreated = gate.recover(probe: { (wanted: true, hasTap: true, isValid: false, isEnabled: false) },
                                     reset: { tap.reset() }, reenable: { true }, recreate: { tap.recreate(); return true })
        #expect(recreated == .recreated)
        tap.input("new")
        tap.disable() // 外したタップ（世代 1）の通知と同時に、今のタップが止まっていても
        #expect(!tap.notice(gate, session: 1))
        #expect(tap.resets == 1 && tap.inputs == ["new"])
    }

    @Test("同時に動いても、1回止まるごとに入力の状態を捨てるのは1回だけ")
    func concurrent() {
        let gate = TapRecoveryGate(), tap = FakeTap()
        let rounds = 300
        for _ in 0..<rounds {
            tap.disable()
            DispatchQueue.concurrentPerform(iterations: 2) { k in
                if k == 0 { tap.notice(gate, session: 1) } else { _ = tap.recover(gate) }
            }
            #expect(tap.enabled)
        }
        #expect(tap.resets == rounds)
    }
}

@Suite("v0.6.1 第3回レビュー 中2: 通知の前に何回戻しても、前の頼みの通知を今の頼みの成功と取り違えない")
struct V061Round3SwitchTests {
    /// A（10）が前面のとき B→A→B→A と頼む
    private func flipFlop() -> (PreviousAppSwitchSession, Int) {
        var s = PreviousAppSwitchSession()
        _ = s.begin(target: app(20, "B"), now: 0)
        _ = s.begin(target: app(10, "A"), now: 0.1)
        _ = s.begin(target: app(20, "B"), now: 0.2)
        let last = s.begin(target: app(10, "A"), now: 0.3)
        return (s, last)
    }

    @Test("B→A→B→A: 通知が順に届くと、4回目の A の通知で初めて成功する")
    func allNotificationsInOrder() {
        var (s, _) = flipFlop()
        #expect(s.superseded == [20: 2, 10: 1])
        #expect(s.activated(pid: 20) == nil) // 1回目の B
        #expect(s.activated(pid: 10) == nil) // 2回目の A（前の頼み。4回目の成功にしない）
        #expect(s.pending?.target == app(10, "A"))
        #expect(s.activated(pid: 20) == nil) // 3回目の B
        #expect(s.activated(pid: 10) == app(10, "A")) // 4回目の A
        #expect(s.pending == nil && s.superseded.isEmpty)
    }

    @Test("B→A→B→A: 2回目の A の通知の後も期限の確認は残る")
    func expireSurvivesOldA() {
        var (s, last) = flipFlop()
        _ = s.activated(pid: 20)
        _ = s.activated(pid: 10)
        #expect(s.expire(token: last) == app(10, "A"))
    }

    @Test("前の頼みの通知が OS にまとめられて届かなくても、期限の時点の前面で成否を決められる")
    func coalesced() {
        var (s, last) = flipFlop()
        // A の通知が1回だけ届いた（前の頼みのものとして読み飛ばす。成功は期限で確かめる）
        #expect(s.activated(pid: 10) == nil)
        #expect(s.pending != nil)
        #expect(s.expire(token: last) == app(10, "A"))
    }

    @Test("何回戻しても、ほかのアプリが前面になったら切り替えは終わり")
    func otherAppEnds() {
        var (s, _) = flipFlop()
        _ = s.begin(target: app(20, "B"), now: 0.4)
        _ = s.begin(target: app(10, "A"), now: 0.5)
        #expect(s.superseded == [20: 3, 10: 2])
        #expect(s.activated(pid: 30) == nil && s.pending == nil && s.superseded.isEmpty)
    }
}

// MARK: - 第4回レビュー（中1・中2）

@Suite("v0.6.1 第4回レビュー 中1: 作り直しの前後で、古いタップの呼び出しが受信箱に記録しない")
struct V061Round4RecreateTests {
    @Test("作り直すときは、外す（世代を古くする）→ 入力の状態を捨てる → 作り直す の順")
    func order() {
        let gate = TapRecoveryGate()
        var order: [String] = []
        let r = gate.recover(probe: { (wanted: true, hasTap: true, isValid: false, isEnabled: false) },
                             reset: { order.append("reset") }, reenable: { order.append("reenable"); return true },
                             retire: { order.append("retire") }, recreate: { order.append("recreate"); return true })
        #expect(r == .recreated && order == ["retire", "reset", "recreate"])
        // 再開では外さない
        order.removeAll()
        _ = gate.recover(probe: { (wanted: true, hasTap: true, isValid: true, isEnabled: false) },
                         reset: { order.append("reset") }, reenable: { order.append("reenable"); return true },
                         retire: { order.append("retire") }, recreate: { order.append("recreate"); return true })
        #expect(order == ["reset", "reenable"])
    }

    @Test("外す前に古いタップが記録した押下は捨てられ、外した後に記録しようとした押下は記録されない（世代はまだ今のものでも）")
    func oldCallbackAroundRetire() {
        let gate = TapRecoveryGate()
        var h = LossHarness()
        var session = 1
        // 古いタップの呼び出し: 入口の確認は通っている。外す前に記録した
        _ = h.keyDown(1, name: "beforeRetire", decidedAt: h.inbox.generation, sessionCurrent: session == 1)
        var afterRetire: KeyCaptureState<String>.Down?
        _ = gate.recover(
            probe: { (wanted: true, hasTap: true, isValid: false, isEnabled: false) },
            reset: { h.lost() },
            reenable: { true },
            retire: {
                session += 1
                // 外した直後（入力の状態を捨てる前）に、別の古い呼び出しが記録しようとする。受信箱の世代はまだ今のもの
                afterRetire = h.keyDown(2, name: "afterRetire", decidedAt: h.inbox.generation, sessionCurrent: session == 1)
            },
            recreate: { true })
        if case .pass = afterRetire {} else { Issue.record("外した後の古い呼び出しが取り込んだ") }
        h.drain(now: 1)
        #expect(h.log == ["lost:beforeRetire"])
        #expect(h.capture.isEmpty)
        // 作り直した後の新しいタップの押下は普段どおり
        let next = h.keyDown(2, name: "new", decidedAt: h.inbox.generation, sessionCurrent: session == 2)
        if case .captured("new") = next {} else { Issue.record("新しいタップの押下を取り込まなかった") }
    }
}

@Suite("v0.6.1 第4回レビュー 中2: 通知が順不同で届いても、前の頼みの通知が残っている間は確定しない")
struct V061Round4OutOfOrderTests {
    private func flipFlop() -> (PreviousAppSwitchSession, Int) {
        var s = PreviousAppSwitchSession()
        _ = s.begin(target: app(20, "B"), now: 0)
        _ = s.begin(target: app(10, "A"), now: 0.1)
        _ = s.begin(target: app(20, "B"), now: 0.2)
        let last = s.begin(target: app(10, "A"), now: 0.3)
        return (s, last)
    }

    @Test("B→A→B→A に B→A→A→B の順で届く: どの A でも成功と確定せず、期限の確認が残る（実際の前面で決める）")
    func outOfOrder() {
        var (s, last) = flipFlop()
        #expect(s.activated(pid: 20) == nil)
        #expect(s.activated(pid: 10) == nil)
        // 3つ目は A。前の頼みの B の通知がまだ残っているので、今の頼みの通知かどうか分からない
        #expect(s.activated(pid: 10) == nil)
        #expect(s.pending?.token == last)
        // 最後に B（前面は B かもしれない）
        #expect(s.activated(pid: 20) == nil)
        #expect(s.pending?.token == last)
        // 期限で、呼び出し側が実際の前面を確かめる
        #expect(s.expire(token: last) == app(10, "A"))
    }

    @Test("前の頼みの通知がすべて届いた後の切り替え先の通知は、成功として確定する")
    func confirmsAfterAllSuperseded() {
        var (s, _) = flipFlop()
        _ = s.activated(pid: 20)
        _ = s.activated(pid: 20)
        _ = s.activated(pid: 10)
        #expect(s.superseded.isEmpty)
        #expect(s.activated(pid: 10) == app(10, "A"))
    }

    @Test("前の頼みの通知が残っている間でも、ほかのアプリが前面になったら切り替えは終わり")
    func otherAppStillEnds() {
        var (s, _) = flipFlop()
        _ = s.activated(pid: 10)
        #expect(s.activated(pid: 30) == nil && s.pending == nil)
    }
}

// MARK: - 第5回レビュー（中1）

@Suite("v0.6.1 第5回レビュー 中1: 古いタップからの呼び出しは、取り込みの状態に一切触れずに通す")
struct V061Round5StaleTapTests {
    @Test("今のタップで押下を取り込んだ後、古いタップの離脱が来ても記録を解かずに通す。今のタップの離脱で解く")
    func staleKeyUp() {
        var c = KeyCaptureState<String>()
        if case .captured("now") = c.keyDown(1, fromCurrentTap: true, enabled: true, match: { "now" }) {} else { Issue.record("取り込まなかった") }
        if case .pass = c.keyUp(1, fromCurrentTap: false) {} else { Issue.record("古い離脱が状態を変えた") }
        #expect(c.codes == [1])
        if case .released("now") = c.keyUp(1, fromCurrentTap: true) {} else { Issue.record("今の離脱で解けなかった") }
        #expect(c.isEmpty)
    }

    @Test("古いタップの押下は、取り込み中のキーでも止めずに通し、新しく取り込みもしない")
    func staleKeyDown() {
        var c = KeyCaptureState<String>()
        _ = c.keyDown(1, fromCurrentTap: true, enabled: true, match: { "now" })
        // 取り込み中のキーと同じキー（今のタップなら繰り返しとして止める）
        if case .pass = c.keyDown(1, fromCurrentTap: false, enabled: true, match: { "old" }) {} else { Issue.record("古い押下を止めた") }
        // 別のキー（今のタップなら取り込む）
        if case .pass = c.keyDown(2, fromCurrentTap: false, enabled: true, match: { "old" }) {} else { Issue.record("古い押下を取り込んだ") }
        #expect(c.codes == [1])
        if case .swallow = c.keyDown(1, fromCurrentTap: true, enabled: true, match: { "x" }) {} else { Issue.record("今の繰り返しを止めなかった") }
    }

    @Test("古いタップの呼び出しは、離脱を待っているキーの記録も変えない")
    func staleDoesNotTouchAwaitingRelease() {
        var c = KeyCaptureState<String>()
        _ = c.keyDown(3, fromCurrentTap: true, enabled: true, match: { "now" })
        c.forget { _ in true } // 取りこぼしとして解いた（本来の離脱を待つ）
        #expect(c.staleCodes == [3])
        _ = c.keyDown(3, fromCurrentTap: false, enabled: true, match: { "old" })
        _ = c.keyUp(3, fromCurrentTap: false)
        #expect(c.staleCodes == [3])
        if case .staleRelease = c.keyUp(3, fromCurrentTap: true) {} else { Issue.record("今の遅れた離脱を止めなかった") }
    }

    @Test("カーソル速度: 古いタップのトリガーキーの押下は取り込まず、今の押下の状態を変えない")
    func staleCursorKeyDown() {
        var c = KeyCaptureState<UInt32>()
        if case .pass = c.keyDown(0x31, fromCurrentTap: false, enabled: true, match: { 0x31 }) {} else { Issue.record("古い押下を取り込んだ") }
        #expect(c.isEmpty)
        _ = c.keyDown(0x31, fromCurrentTap: true, enabled: true, match: { 0x31 })
        if case .pass = c.keyDown(0x31, fromCurrentTap: false, enabled: true, match: { 0x31 }) {} else { Issue.record("古い押下を止めた") }
        if case .pass = c.keyUp(0x31, fromCurrentTap: false) {} else { Issue.record("古い離脱が状態を変えた") }
        #expect(c.codes == [0x31])
    }

    @Test("受信箱: 今の押下の後に古いタップの離脱が来ても、離脱を記録しない（今の押下の判定は続く）")
    func staleKeyUpDoesNotReachInbox() {
        var h = LossHarness()
        _ = h.keyDown(1, name: "now", decidedAt: h.inbox.generation)
        h.drain(now: 0)
        if case .released = h.capture.keyUp(1, fromCurrentTap: false) { h.inbox.append("up", isPress: false, generation: h.inbox.generation) }
        h.drain(now: 0.1)
        #expect(h.log == ["press:now"])
        #expect(h.capture.codes == [1] && h.machine.deadline(h.id, style: .doubleTap) != nil)
    }
}

// MARK: - 第6回レビュー（中1）

/// スレッドをまたいで読み書きする数（テスト用）
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.lock(); value += 1; lock.unlock() }
    var current: Int { lock.lock(); defer { lock.unlock() }; return value }
}

@Suite("v0.6.1 第6回レビュー 中1: タップを外すのと、古いタップの呼び出しのカーソル操作を交差させない")
struct V061Round6FenceTests {
    @Test("whileCurrent の中で処理している間は、外す（retire）が終わるまで待つ。外した後は古い世代の処理を実行しない")
    func retireWaitsForBody() {
        let fence = TapSessionFence()
        let id = fence.begin()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let retired = DispatchSemaphore(value: 0)
        let moves = Counter()
        DispatchQueue.global().async {
            _ = fence.whileCurrent(id) {
                entered.signal()
                release.wait() // カーソルを動かしている途中
                moves.add()
            }
        }
        entered.wait()
        DispatchQueue.global().async {
            fence.retire()
            retired.signal()
        }
        // 処理の途中では外せない
        #expect(retired.wait(timeout: .now() + 0.1) == .timedOut)
        release.signal()
        #expect(retired.wait(timeout: .now() + 2) == .success)
        #expect(moves.current == 1)
        // 外した後の古いタップの呼び出しは、確認も処理も行わずに通す
        #expect(fence.whileCurrent(id) { moves.add() } == nil)
        #expect(moves.current == 1 && !fence.isCurrent(id))
    }

    @Test("同時に動いても、外し終えた後に古い世代の処理（カーソル操作）は1回も行われない")
    func noBodyAfterRetire() {
        for _ in 0..<50 {
            let fence = TapSessionFence()
            let id = fence.begin()
            let moves = Counter()
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                for _ in 0..<2_000 { _ = fence.whileCurrent(id) { moves.add() } }
                done.signal()
            }
            fence.retire()
            let atRetire = moves.current
            done.wait()
            #expect(moves.current == atRetire)
        }
    }

    @Test("新しいタップの世代は、古い世代を外した後に始まり、古いトークンでは処理しない")
    func newSession() {
        let fence = TapSessionFence()
        let old = TapSessionToken(fence: fence, id: fence.begin())
        fence.retire()
        let new = TapSessionToken(fence: fence, id: fence.begin())
        #expect(old.whileCurrent { 1 } == nil && !old.isCurrent())
        #expect(new.whileCurrent { 1 } == 1 && new.isCurrent())
        // タップの呼び出しでないもの（復旧の後始末）はいつも実行する
        #expect(TapSessionToken.always.whileCurrent { 2 } == 2 && TapSessionToken.always.isCurrent())
    }
}
