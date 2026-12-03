import AppKit
import Combine
import WorkKeyingCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var monitor: ClipboardMonitor!
    private var copier: CopyService!
    private var panel: PanelController!
    private var settingsWindow: SettingsWindowController!
    private var statusItem: NSStatusItem!
    /// ToDo パネル（v0.6.0）と、メニューバーの ToDo ボタン（クリックで開閉・未完了の件数）
    private var todoPanel: TodoPanelController!
    private var todoStatusItem: NSStatusItem?
    private var todoMenuItem: NSMenuItem?
    private var todoCountCancellable: AnyCancellable?
    /// ホットキーの連打・合成キーによる再入を間引く
    private var debouncer = ActionDebouncer(interval: 0.25)
    /// `--demo`（スクリーンショット用）。実際のクリップボードを読まず、グローバルショートカットも登録しない
    private var isDemo = false
    /// 一時停止中（ショートカットを外し、クリップボードを取り込まない）。起動し直すと解除される
    private var isPaused = false
    private var pauseItem: NSMenuItem?
    /// ほかのアプリがキー入力を止めているときの案内（v0.6.1。止められていないときは隠す）
    private var inputHealthItem: NSMenuItem?
    private var inputHealthSeparator: NSMenuItem?
    /// ショートカットの素通し（v0.4）。一定時間でもとに戻す
    private var passThroughItem: NSMenuItem?
    private var passThroughEnd: DispatchWorkItem?
    static let passThroughMinutes = 5
    /// ダブルタップ・長押しの判定（v0.4）
    private var gestures = TriggerGestureMachine()
    private var gestureTimers: [UUID: DispatchWorkItem] = [:]
    private var gestureUnavailableNotified = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = ProcessInfo.processInfo.arguments
        let demo = args.contains("--demo")
        isDemo = demo
        // 保存先は Bundle ID が違っても共通なので、別の版（保存先のロックに対応していないかもしれない旧版）が
        // 起動している間は、保存先を開く前に起動をやめる（見本データは別の場所を使うので対象外）
        if !demo, let other = foreignCopies().first {
            quitWithAlert("別の版の Work Keying が起動しています",
                 "同時に使うと保存先のデータが壊れるおそれがあるため、この Work Keying は起動しません。起動中の Work Keying（\(other.bundleIdentifier ?? "Bundle ID なし")）を終了してから、もう一度開いてください。")
            return
        }
        // 保存先は固定（Application Support/WorkKeying）。--demo のときだけ、新しく作る一時ディレクトリの見本データを使う
        model = demo ? AppModel(paths: DemoData.prepare(), environment: [:], isDemo: true) : AppModel()
        // 保存先を使えるのは1つのプロセスだけ（保存先のディレクトリの排他ロック）。取れなければ何も読み書きせずに終了する
        if model.store.lockedByAnotherInstance {
            quitWithAlert("Work Keying は既に起動しています",
                 "別の Work Keying がデータの保存先を使用中です。この Work Keying は終了します。")
            return
        }
        if !demo { watchForeignCopies() }
        let store = model.store
        ThumbnailCache.shared.reader = { store.readImage($0) }
        monitor = ClipboardMonitor(model: model)
        copier = CopyService(model: model, monitor: monitor)
        panel = PanelController(model: model, copier: copier)
        settingsWindow = SettingsWindowController(model: model)
        panel.onOpenSettings = { [weak self] in self?.settingsWindow.show() }
        todoPanel = TodoPanelController(model: model.todo)
        todoPanel.onOpenSettings = { [weak self] in self?.settingsWindow.show(section: .todo) }
        // クリップボードのパネルと ToDo のパネルは同時に表示しない（どの入口から開いても、表示の直前に相手を閉じる）
        todoPanel.willShow = { [weak self] in self?.panel.hide(animated: false) }
        panel.willShow = { [weak self] in self?.todoPanel.hide(animated: false) }
        todoPanel.isToggleButtonWindow = { [weak self] w in w === self?.todoStatusItem?.button?.window }
        todoPanel.anchorRect = { [weak self] in
            guard let item = self?.todoStatusItem, item.isVisible, let b = item.button, let w = b.window else { return nil }
            return w.convertToScreen(b.convert(b.bounds, to: nil))
        }
        // 音声入力のキーを押し続けている間は、メニューバーのアイコンを「録音中」にする
        KeyOutput.shared.onHoldChange = { [weak self] in self?.updateStatusIcon() }

        setupStatusItem()
        // 未完了の件数が変わったらメニューバーの件数を更新する（objectWillChange の後、値が変わってから読む）
        todoCountCancellable = model.todo.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateTodoButton() } }
        }
        if !demo { monitor.start() } // 見本データのときは実際のクリップボードを読まない

        // 単押し（Carbon のホットキー）
        HotKeyCenter.shared.onAction = { [weak self] binding, pressed in
            self?.handleKey(binding, pressed: pressed, now: ProcessInfo.processInfo.systemUptime, origin: HotKeyCenter.shared.frontmost().pid)
        }
        // ダブルタップ・長押し（HID の段階のイベントタップ。押した時刻と、押下の宛先のプロセスはタップの中で確定する）
        GestureKeyTap.shared.onEvent = { [weak self] e in self?.handleKey(e.binding, pressed: e.pressed, now: e.time, origin: e.origin) }
        // ルールか、キーを取り込むかどうか（一時停止・素通し・キーの記録）が変わったら、待っている判定を捨てる
        GestureKeyTap.shared.onInvalidate = { [weak self] in self?.invalidateGestures() }
        // タップが止まっていた: 押していたキーを離し、待っているダブルタップ・長押しの判定とタイマーをすべて捨てる
        // （離した後の1回目の押下を待っている判定も、止まっていた間の2回目を取りこぼしているので捨てる。v0.6.1 第1回レビュー 中1）。
        // onEvent と同じく drain の中で受け取った順に呼ばれるので、動かし直した後の入力・時間切れの判定より必ず先に処理される
        // （v0.6.1 第2回レビュー 中1）
        GestureKeyTap.shared.onLost = { [weak self] bindings in
            for b in bindings {
                KeyOutput.shared.release(owner: b.id)
                self?.resetGesture(b.id)
            }
            self?.invalidateGestures()
        }
        // 一時停止・素通し・キーの記録の間は、カーソル速度のトリガーキーも止めない（入力を奪う範囲をそろえる）
        HotKeyCenter.shared.onCaptureChange = { capture in CursorSpeedTap.shared.setKeyCapture(capture) }
        HotKeyCenter.shared.willUnregister = { [weak self] in
            KeyOutput.shared.releaseAll()
            self?.resetGestures()
        }
        // 前面のアプリが変わったら、アプリ別の有効範囲に合わせて登録を差し替える（範囲外のルールのキーはそのアプリへ届く）
        HotKeyCenter.shared.didUnregisterBinding = { [weak self] id in
            KeyOutput.shared.release(owner: id)
            self?.resetGesture(id)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { HotKeyCenter.shared.sync() }
        }
        // 「前のアプリに戻る」の履歴（v0.6.1。見本データでも追う。キーは奪わない）
        PreviousAppService.shared.start()
        // 安全な入力の残留・キーボードの取り込みの検知と、止まったイベントタップの復旧（v0.6.1。見本データではタップを使わない）
        if !demo {
            InputHealthMonitor.shared.onChange = { [weak self] in self?.updateStatusIcon() }
            InputHealthMonitor.shared.start()
        }
        panel.state.clipboardState = { [weak monitor] in monitor?.clipboardTextState() ?? .unstable }
        model.onImagesInvalidated = { [weak monitor] in monitor?.invalidatePendingImages() }
        applySettings(model.settings)
        model.onSettingsChanged = { [weak self] s in self?.applySettings(s) }
        // スニペットを消したら、それを指すルールの登録を外す（削除済みのスニペットのルールは実行しない）
        model.onSnippetsChanged = { [weak self] in
            guard let self else { return }
            self.applySettings(self.model.settings)
        }

        // アクセシビリティは ⌘ 空打ち・音声入力トグルを使うときだけ求める（履歴・スニペットのコピーには不要）

        switch model.importRecovery {
        case .restored:
            Toast.show("前回の設定の取り込みが途中で止まっていたため、取り込み前の設定に戻しました", symbol: "arrow.uturn.backward.circle.fill")
        case .failed:
            Toast.show("前回の設定の取り込みが途中で止まっていますが、取り込み前への復旧を完了できませんでした。設定・スニペットの変更は保存しません。設定 › 一般 を確認してください",
                       symbol: "exclamationmark.triangle.fill")
        case .none: break
        }
        if !model.store.isAvailable {
            Toast.show("データの保存先を使えないため、履歴と設定は保存されません", symbol: "exclamationmark.triangle.fill")
        } else if model.unreadableFiles.contains(where: { $0 != DataStore.importJournalName }) {
            Toast.show("保存ファイルを読み込めなかったため、上書きせずに残しています。設定 › 一般 を確認してください", symbol: "exclamationmark.triangle.fill")
        } else if !model.legacyDataLocations.isEmpty {
            Toast.show("以前の保存先（WORK_KEYING_DATA_DIR）のデータは読み込みません。設定 › 一般 を確認してください", symbol: "info.circle.fill")
        }

        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        if args.contains("--show-panel") {
            // --panel-tab folder:1 / --panel-query yaku（スクリーンショット用）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.panel.show()
                if let t = value("--panel-tab").flatMap({ PanelTab.parse($0, folders: self.model.settings.snippetFolders) }) { self.panel.state.tab = t }
                if args.contains("--panel-save") { self.panel.beginSave() }
                if let q = value("--panel-query") { self.panel.state.query = q }
                if let h = value("--panel-hover").flatMap(Int.init) {
                    let list = self.panel.state.entries
                    if list.indices.contains(h) { self.panel.state.hoveredID = list[h].id }
                }
            }
        }
        // --todo-markdown <path>（見本データのときだけ）: ToDo を指定した .md と同期する（スクリーンショット用）
        if demo, let raw = value("--todo-markdown"), case .success(let p) = MarkdownSyncTarget.canonicalPath(raw) {
            model.settings.todo = TodoSettings(markdownSyncEnabled: true, markdownPath: p)
        }
        // --show-todo（スクリーンショット用）: ToDo パネルを開く。--todo-show-completed で完了済みを開き、--todo-select N で N 番目を選ぶ
        if args.contains("--show-todo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                self.todoPanel.show()
                if args.contains("--todo-show-completed") { self.todoPanel.state.showCompleted = true }
                if let n = value("--todo-select").flatMap(Int.init) {
                    let ids = self.todoPanel.state.visibleIDs
                    if ids.indices.contains(n) { self.todoPanel.state.selection = ids[n] }
                }
                if let h = value("--todo-hover").flatMap(Int.init) {
                    let ids = self.todoPanel.state.visibleIDs
                    if ids.indices.contains(h) { self.todoPanel.state.hoveredID = ids[h] }
                }
                if let q = value("--todo-input") { self.todoPanel.state.input = q }
                // --todo-add 本文（見本データのときだけ）: 追加の経路（保存・Markdown への書き込み）を確かめる
                if demo, let t = value("--todo-add") { self.model.todo.perform(.add(t)) }
            }
        }
        if args.contains("--show-settings") { settingsWindow.show(section: .shortcuts) }
        if let mode = value("--shortcuts-view").flatMap(ShortcutsViewMode.init(rawValue:)) { settingsWindow.router.shortcutsView = mode }
        if let s = value("--settings-section").flatMap(SettingsSection.init(rawValue:)) {
            // --edit-binding N: N 番目の割り当ての編集画面を開く（スクリーンショット用）
            settingsWindow.show(section: s, editIndex: value("--edit-binding").flatMap(Int.init))
        }
        if let m = value("--hud") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { HUD.success(m, symbol: "waveform") } }
        // --cycle-hud N: 見本の巡回ルールの HUD を、N 番目を今のアプリにして出し続ける（スクリーンショット用）
        if demo, let n = value("--cycle-hud").flatMap(Int.init),
           let cfg = model.settings.bindings.lazy.compactMap({ b -> CycleAppsConfig? in if case .cycleApps(let c) = b.action { return c } else { return nil } }).first {
            let available = AppCycleService.availability(cfg.apps, launchIfNeeded: true)
            let cur = min(max(n, 0), cfg.apps.count - 1)
            let show: @MainActor @Sendable () -> Void = {
                CycleHUD.show(apps: cfg.apps, current: cur, upcoming: AppCycler.next(count: cfg.apps.count, current: cur) { available[$0] },
                              available: available)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { show() }
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in MainActor.assumeIsolated { show() } }
        }
        // 初回（設定未完了）だけオンボーディングを開く。見本データでは --show-onboarding のときだけ
        if demo ? args.contains("--show-onboarding") : model.needsOnboarding {
            OnboardingController.shared.show(model: model, step: value("--onboarding-step").flatMap(Int.init) ?? 0)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        KeyOutput.shared.releaseAll()
        CursorSpeedTap.shared.shutdown() // 押している扱いを捨てる（OS の設定は最初から変えていない）
        model?.flush() // 起動をやめたときは、まだ無い
    }

    // MARK: 同時起動の防止

    /// ほかに起動している、別の版の Work Keying（判定は Core の InstanceGuard）。
    private func foreignCopies() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter(isForeignCopy)
    }

    private func isForeignCopy(_ app: NSRunningApplication) -> Bool {
        InstanceGuard.isForeignCopy(executableName: app.executableURL?.lastPathComponent, bundleID: app.bundleIdentifier,
                                    pid: app.processIdentifier, ownBundleID: Bundle.main.bundleIdentifier,
                                    ownPID: ProcessInfo.processInfo.processIdentifier)
    }

    /// 理由を表示して終了する（保存先には触れない）。
    private func quitWithAlert(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "終了")
        alert.runModal()
        NSApp.terminate(nil)
    }

    /// 起動中に別の版の Work Keying が起動したら、その版に終了を求める
    /// （ロックに対応した版は自分で起動をやめる。対応していない旧版は、放っておくと同じ保存先を同時に更新する）。
    private func watchForeignCopies() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let app, self.isForeignCopy(app) else { return }
                let asked = app.terminate()
                Toast.show(asked ? "後から起動した別の版の Work Keying を終了しました（保存先を同時に使えないため）"
                                 : "別の版の Work Keying が起動しています。データを守るため、どちらかを終了してください",
                           symbol: "exclamationmark.triangle.fill")
            }
        }
    }

    private func applySettings(_ s: AppSettings) {
        HUD.enabled = s.showsHUD
        // ToDo の保存先（ローカル / Markdown）とメニューバーのボタン（見本データでも反映する）
        model.todo.apply(settings: s.validated().todo)
        updateTodoButton()
        guard !isDemo else { return } // 見本データのときはキーを奪わない（普段使いの Work Keying と衝突しない）
        HotKeyCenter.shared.register(s, snippetIDs: Set(model.snippets.map(\.id)))
        // 使えなくなったときに1回だけ知らせる（設定を変えるたびには出さない）
        let unavailable = HotKeyCenter.shared.gestureUnavailable
        defer { gestureUnavailableNotified = unavailable }
        if unavailable, !gestureUnavailableNotified {
            Permissions.requestAccessibility()
            Toast.show("アクセシビリティが未許可のため、ダブルタップ・長押しのショートカットは動きません（キーはそのまま前面のアプリへ届きます）",
                       symbol: "hand.raised.fill")
        }
        applyTaps(s)
    }

    /// ⌘ 空打ち・カーソル速度のタップを、設定と一時停止の状態に合わせる。一時停止でタップを止めるのもここ（止める経路を
    /// 1つにする。カーソル速度のタップは、押下を止めたキーの離脱を受け取ってから止まる。v0.4 第3回レビュー 中3）。
    private func applyTaps(_ s: AppSettings) {
        if s.commandKanaSwitch && !isPaused {
            if !CommandKanaTap.shared.start() { Permissions.requestAccessibility() }
        } else {
            CommandKanaTap.shared.stop()
        }
        // 押している間だけカーソルの速さを変える（v0.4。タップを入れられなければ権限を求める）
        if !CursorSpeedTap.shared.apply(rules: s.validated().cursorSpeedRules, paused: isPaused, keyCapture: !HotKeyCenter.shared.isBlocked) {
            Permissions.requestAccessibility()
            Toast.show("アクセシビリティが未許可のため、カーソル速度の変更を使えません", symbol: "hand.raised.fill")
        }
    }

    // MARK: アクション

    // キーの送出（1回押し・Control 2回・ホールド）はすべて KeyOutput を通す（同じキーコードの競合を1か所で扱う）

    /// 押した・離した通知を、押し方（単押し・ダブルタップ・長押し）に合わせて発動・離す・送り直すに変える。
    /// 判定は押した・離した時刻で確定する（タイマーが遅れても結果は変わらない）。
    private func handleKey(_ binding: ShortcutBinding, pressed: Bool, now: TimeInterval, origin: Int32) {
        let out = pressed ? gestures.press(binding.id, style: binding.trigger, now: now, origin: origin)
                          : gestures.release(binding.id, style: binding.trigger, now: now)
        scheduleGestureTimer(binding)
        for o in out { perform(o, binding: binding) }
    }

    /// 発動・送り直しは、そのルールが今も同じ内容で有効なときだけ（押下・タイマーが届く前に無効化・削除・変更された古いルール、
    /// 一時停止・素通し・キーの記録の間は実行しない。v0.4 第2回レビュー 中2）。離す（押し続けているキーの key-up）は必ず行う。
    ///
    /// ダブルタップ・長押しの発動は、押下の宛先（押した時点で確定したプロセス）を発動まで保ち、発動する時点のキー入力の受け取り先と
    /// 照合する。今の前面のアプリがルールの範囲外なら発動しない（押してから時間切れまでの間に別のアプリへ切り替えても、
    /// 切り替え先では発動しない。v0.5 第2回レビュー 重大1）。複数キーの送出は、この宛先のまま続くときだけ各ステップを送る。
    private func perform(_ out: TriggerGestureMachine.Output, binding: ShortcutBinding) {
        switch out {
        case .release:
            KeyOutput.shared.release(owner: binding.id)
        case .fire:
            guard HotKeyCenter.shared.isCurrent(binding) else { return }
            let front = HotKeyCenter.shared.frontmost()
            switch FirePolicy.decide(style: binding.trigger, scope: binding.scope, origin: gestures.origin(binding.id),
                                     currentTarget: binding.usesEventTap ? keyTargetPID() : front.pid, frontmostBundleID: front.bundleID) {
            case .fire(let destination):
                fire(binding, origin: binding.usesEventTap ? destination : nil)
            case .outOfScope:
                break // 範囲外のアプリでは何もしない（キーは押下の時点で止めているので、送り直しもしない）
            case .destinationChanged:
                Toast.show("押している間に前面のアプリが変わったため、\(binding.combo.displayString) のルールは実行しませんでした",
                           symbol: "arrow.uturn.right.circle")
            }
        case .passThrough(let origin):
            guard HotKeyCenter.shared.isCurrent(binding) else { return }
            passThrough(binding, origin: origin)
        }
    }

    /// ダブルタップの2回目待ち・長押しの判定の時間切れを予約する。期限より少し後（GestureTiming.expiryGrace）に処理し、
    /// 期限より前に押した・離した入力（イベントの発生時刻で判定する）を OS がタップへ届けるのを待つ（v0.4 第2回レビュー 中3）。
    /// 時間切れの判定の前に、タップが受け取り済みの入力をすべて状態機械へ反映する（受け取り済みの入力より先に、発動・送り直しを
    /// 確定させない。v0.4 第3回レビュー 中2）。
    private func scheduleGestureTimer(_ binding: ShortcutBinding) {
        gestureTimers.removeValue(forKey: binding.id)?.cancel()
        guard let due = gestures.deadline(binding.id, style: binding.trigger) else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 先に取り込む（ここで届いた離脱・2回目の押下が、下の判定の前に反映される。タイマーも取り直される）
                GestureKeyTap.shared.drain()
                for o in self.gestures.expire(binding.id, style: binding.trigger, now: ProcessInfo.processInfo.systemUptime) {
                    self.perform(o, binding: binding)
                }
                self.scheduleGestureTimer(binding)
            }
        }
        gestureTimers[binding.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due + GestureTiming.expiryGrace - ProcessInfo.processInfo.systemUptime),
                                      execute: work)
    }

    private func resetGesture(_ id: UUID) {
        gestureTimers.removeValue(forKey: id)?.cancel()
        gestures.reset(id)
    }

    /// 一時停止・素通し・キーの記録を始めたときは、待っている判定（ダブルタップの1回目など）を捨てる（送り直さない）。
    private func resetGestures() {
        for (_, w) in gestureTimers { w.cancel() }
        gestureTimers.removeAll()
        gestures.resetAll()
    }

    /// ダブルタップ・長押しのルールか、キーを取り込むかどうかが変わった（世代が進んだ）。待っている判定（1回目の押下・
    /// 長押しの途中）とそのタイマーを捨て、変わる前の押下では発動も送り直しもしない（無効にしてすぐ戻した・一時停止して
    /// すぐ再開した、のように値が元に戻っても同じ。v0.4 第3回レビュー 中1）。押し続けているキー（ホールド式の音声入力）は離す。
    private func invalidateGestures() {
        for id in gestures.resetGestures() {
            gestureTimers.removeValue(forKey: id)?.cancel()
            KeyOutput.shared.release(owner: id)
        }
    }

    /// 今キー入力を受け取るプロセス。Work Keying のウィンドウ・パネルがキー入力を受けているなら自分、それ以外は前面のアプリ。
    private func keyTargetPID() -> Int32 {
        NSApp.keyWindow != nil ? ProcessInfo.processInfo.processIdentifier : HotKeyCenter.shared.frontmost().pid
    }

    /// 発動しなかった押下（ダブルタップの1回目だけ・長押しの前に離した）を、1回だけ送り直す。
    /// origin は、押下の時点で確定したその押下の宛先のプロセス（タップがイベント自体の宛先から決める。前面のアプリの切り替えの
    /// 通知で更新する記録からは決めない。v0.4 第3回レビュー 重大1）。
    /// 送るときにキー入力を受け取るプロセスが origin と違えば送らない（別のアプリで操作が実行されないように。v0.4 レビュー 重大2）。
    /// 送るときも、origin のプロセスにだけ届ける（CGEvent.postToPid。照合の後に前面が変わっても、ほかのアプリには
    /// 届かない。v0.4 第2回レビュー 重大1）。そのため、送り直した単押しはほかのアプリのグローバルショートカットとしては動かない。
    /// 送れなかった・同じキーを押し続けているので送らなかったときは知らせる（v0.4 レビュー 中1）。
    private func passThrough(_ binding: ShortcutBinding, origin: Int32) {
        guard ShortcutValidator.sendRejection(binding.combo) == nil else { return }
        guard let pid = PassThroughPolicy.target(origin: origin, currentFront: keyTargetPID()) else {
            Toast.show("前面のアプリが変わったため、\(binding.combo.displayString) の単押しは送り直しませんでした", symbol: "arrow.uturn.right.circle")
            return
        }
        report(KeyOutput.shared.sendOnce(binding.combo, toPid: pid), sending: binding.combo)
    }

    /// origin は、ダブルタップ・長押しの押下の宛先（複数キーの送出の送り先として固定する。単押しは nil = 始めた時点の受け取り先）。
    private func fire(_ binding: ShortcutBinding, origin: Int32? = nil) {
        // パネルの表示中は、パネルの操作キー（⌘1〜9・⇧↩ など）をパネルの操作として扱う。
        // 同じキーのグローバルショートカットがあっても、画面のキー表示どおりに動かす（v0.3 レビュー 中6）
        if panel.isVisible, let cmd = PanelKeyCommand.from(combo: binding.combo) {
            panel.perform(cmd)
            return
        }
        // 間引くのは同じバインディングの連打だけ（別のキー・別の操作は通す）。アプリの巡回は速く連打して進めるので間引かない
        // （Carbon のホットキーは押しっぱなしでも繰り返し届かない）
        let isCycle: Bool = { if case .cycleApps = binding.action { return true } else { return false } }()
        guard isCycle || debouncer.shouldRun(binding.id.uuidString, now: ProcessInfo.processInfo.systemUptime) else { return }
        run(binding: binding, origin: origin)
    }

    private func run(binding: ShortcutBinding, origin: Int32?) {
        // 利用者が発動した新しい操作の入口。実行中の複数キーの送出（と貼り付けの待ち）の残りは取り消す（v0.5 第2回レビュー 中1。
        // キーを送る操作は KeyOutput の入口でも取り消す。押し続けているキーの離脱は別に扱う）
        KeyOutput.shared.cancelSequences()
        switch binding.action {
        case .showPanel:
            panel.toggle()
        case .activateApp(let bundleID, let name, let path):
            AppLocator.toggleFront(bundleID: bundleID, name: name, path: path)
        case .screenshotToClipboard:
            panel.hide(animated: false)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-i", "-c"] // 範囲選択（Space でウィンドウ選択）→ クリップボード
            try? p.run()
        case .toggleDictation:
            guard requireAccessibility("音声入力を切り替えられません") else { return }
            switch model.settings.validated().dictationTrigger {
            case .doubleControl: report(KeyOutput.shared.doubleControl(), sending: .doubleControlKey, done: ("音声入力", "mic.fill"))
            case .combo(let c): report(KeyOutput.shared.sendOnce(c), sending: c, done: ("音声入力", "mic.fill")) // 予約キー（⌘V）は validated() で除かれる
            }
        case .expandSnippet(let id):
            copier.copySnippet(id: id)
        case .voiceInput(let v):
            runVoice(v, binding: binding, origin: origin)
        case .openURL(let raw):
            openURL(raw)
        case .sendKeys(let combo):
            guard ShortcutValidator.sendRejection(combo) == nil else { NSSound.beep(); return } // 予約キー（⌘V）は送らない
            guard requireAccessibility("ショートカットを送れません") else { return }
            report(KeyOutput.shared.sendOnce(combo), sending: combo, done: ("\(combo.displayString) を送信", "keyboard"))
        case .sendKeySequence(let keys):
            // 予約キー（⌘V）を含む並び・空の並び・上限を超える並びは送らない（設定画面でもエラーになり登録されない）
            guard !keys.isEmpty, keys.count <= KeySequence.maxKeys, !keys.contains(where: { ShortcutValidator.sendRejection($0) != nil }) else {
                NSSound.beep()
                return
            }
            guard requireAccessibility("ショートカットを送れません") else { return }
            sendKeys(keys, binding: binding, origin: origin, done: ("\(KeySequence.display(keys)) を送信", "keyboard"))
        case .openSnippetFolder(let id):
            guard model.settings.snippetFolders.contains(where: { $0.id == id }) else { NSSound.beep(); return }
            panel.show(tab: .folder(id))
        case .cycleApps(let cfg):
            panel.hide(animated: false)
            AppCycleService.cycle(bindingID: binding.id, config: cfg)
        case .copy, .cut, .paste:
            runEditCommand(binding, origin: origin)
        case .missionControl:
            MissionControl.open { error in Toast.show(error, symbol: "exclamationmark.triangle.fill") }
        case .toggleTodo:
            todoPanel.toggle()
        case .previousApp:
            panel.hide(animated: false)
            PreviousAppService.shared.switchBack()
        }
    }

    /// コピー・ペースト・カット（v0.5.1）。一時停止・素通しの間は送らない。
    /// 送り先は、ダブルタップ・長押しなら押下の宛先（origin）、単押しなら今のキー入力の受け取り先。送る直前に今の受け取り先と
    /// 照合し、違えば送らない。送るときはそのプロセスにだけ直接届ける（postToPid。v0.5.1 第1回レビュー 高: 照合の後に前面が
    /// 変わっても、クリップボードの内容が別のアプリに入る・別のアプリの選択がカットされることがない）。
    /// ⌘V は予約キーなので、ペーストだけはペースト専用の経路（KeyOutput.paste）で送る。
    private func runEditCommand(_ binding: ShortcutBinding, origin: Int32?) {
        guard let combo = binding.action.editCombo, !HotKeyCenter.shared.isBlocked else { return }
        guard requireAccessibility("\(binding.action.kind.label)を送れません") else { return }
        guard let pid = EditCommandPolicy.target(origin: origin, currentTarget: keyTargetPID()) else {
            Toast.show("前面のアプリが変わったため、\(binding.action.kind.label)は送りませんでした", symbol: "arrow.uturn.right.circle")
            return
        }
        if binding.action == .paste {
            report(KeyOutput.shared.paste(blocked: HotKeyCenter.shared.isBlocked, toPid: pid), sending: combo)
        } else {
            report(KeyOutput.shared.sendOnce(combo, toPid: pid), sending: combo)
        }
    }

    /// Web URL か許可済みのスキームだけを開く。開くアプリが無ければ知らせる。
    private func openURL(_ raw: String) {
        let fail: @MainActor (String) -> Void = { Toast.show($0, symbol: "exclamationmark.triangle.fill") }
        guard case .success(let parsed) = URLActionPolicy.validate(raw), let handler = NSWorkspace.shared.urlForApplication(toOpen: parsed) else {
            fail(URLActionPolicy.validate(raw).failureMessage ?? "この URL を開くアプリがありません")
            return
        }
        // 今そのスキームを開くアプリ（Bundle ID とインストール先）を、許可したときのアプリと比べる（変わっていたら開かない）
        switch URLActionPolicy.check(raw, approvals: model.settings.urlSchemeApprovals, currentHandler: URLHandler.ref(of: handler)) {
        case .success(let url):
            if URLActionPolicy.webSchemes.contains(url.scheme?.lowercased() ?? "") {
                // Web ページは既定のブラウザーで開く
                if NSWorkspace.shared.open(url) { HUD.success("\(url.host ?? "URL") を開きます", symbol: "link") } else { fail("URL を開けませんでした") }
            } else {
                // 独自スキームは、いま確かめたアプリを指定して開く（既定のアプリの設定に任せない）
                URLHandler.open(url, withApplicationAt: handler) { error in if let error { fail(error) } }
            }
        case .failure(let r):
            fail(r.message)
        }
    }

    private func runVoice(_ v: VoiceInputConfig, binding: ShortcutBinding, origin: Int32?) {
        let bindingID = binding.id
        let appLabel = v.appName.isEmpty ? "音声入力アプリ" : v.appName
        switch v.method {
        case .systemDictation:
            guard requireAccessibility("音声入力を切り替えられません") else { return }
            report(KeyOutput.shared.doubleControl(), sending: .doubleControlKey, done: ("音声入力", "mic.fill"))
        case .activateApp:
            AppLocator.activate(bundleID: v.bundleID, name: v.appName) { error in
                if let error { Toast.show(error, symbol: "exclamationmark.triangle.fill") }
            }
        case .tap, .hold:
            guard ShortcutValidator.sendRejection(v.key) == nil else { NSSound.beep(); return }
            guard requireAccessibility("\(appLabel)を呼び出せません") else { return }
            // アプリが起動していなければ（前面にせず）起動する。起動直後はキーを受け取れないので、もう一度押してもらう
            if v.launchIfNeeded, v.hasApp, !AppLocator.isRunning(bundleID: v.bundleID, name: v.appName) {
                AppLocator.launchInBackground(bundleID: v.bundleID, name: v.appName) { error in
                    if let error {
                        Toast.show(error, symbol: "exclamationmark.triangle.fill")
                    } else {
                        Toast.show("\(appLabel) を起動しました。準備ができたらもう一度押してください", symbol: "waveform")
                    }
                }
                return
            }
            if v.method == .tap, v.keysToSend.count > 1 {
                guard !v.keysToSend.contains(where: { ShortcutValidator.sendRejection($0) != nil }) else { NSSound.beep(); return }
                sendKeys(v.keysToSend, binding: binding, origin: origin, done: ("\(appLabel) 起動", "waveform"))
                return
            }
            report(v.method == .tap ? KeyOutput.shared.sendOnce(v.key) : KeyOutput.shared.hold(v.key, owner: bindingID), sending: v.key,
                   done: ("\(appLabel) 起動", "waveform"))
        }
    }

    /// 2〜3 個のキーを順番に送り、最後のステップの結果で知らせる（v0.5 第1回レビュー 重大1）。
    /// 途中で一時停止・素通し・ルールの変更・送り先のアプリの切り替えがあれば、残りは送らない。
    private func sendKeys(_ keys: [KeyCombo], binding: ShortcutBinding, origin: Int32?, done: (message: String, symbol: String)) {
        KeyOutput.shared.sendSequence(
            keys, bindingID: binding.id, origin: origin,
            isRuleCurrent: { HotKeyCenter.shared.isCurrent(binding) },
            isBlocked: { HotKeyCenter.shared.isBlocked },
            destination: { FocusedApp.pid() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier }
        ) { [weak self] result in
            switch result {
            case .finished: HUD.success(done.message, symbol: done.symbol)
            case .failed(let key, let o): self?.report(o, sending: key)
            case .cancelled(.superseded): break // 次の送出が始まった（その結果を知らせる）
            case .cancelled(let reason): Toast.show(reason.message, symbol: "exclamationmark.triangle.fill")
            }
        }
    }

    /// 送出の結果を知らせる。送れたときは HUD（設定で OFF にできる。フォーカスは奪わない）、
    /// 送れなかった・同じキーコードを押し続けているので送らなかったときは通知する。
    private func report(_ outcome: KeyOutput.Outcome, sending key: KeyCombo, done: (message: String, symbol: String)? = nil) {
        switch outcome {
        case .sent:
            if let done { HUD.success(done.message, symbol: done.symbol) }
        case .failed:
            Toast.show("\(key.displayString) を送れませんでした", symbol: "exclamationmark.triangle.fill")
        case .blocked(let held):
            NSSound.beep()
            Toast.show("\(held.displayString) を押し続けている間は、同じキー（\(key.displayString)）を送れません", symbol: "exclamationmark.triangle.fill")
        }
    }

    private func requireAccessibility(_ what: String) -> Bool {
        guard Permissions.accessibilityTrusted else {
            Permissions.requestAccessibility()
            Toast.show("アクセシビリティが未許可のため\(what)", symbol: "hand.raised.fill")
            return false
        }
        return true
    }

    // MARK: メニューバー

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatusIcon()
        let menu = NSMenu()
        // ほかのアプリがキー入力を止めているときだけ、いちばん上に案内を出す（選ぶと詳しい説明と直し方）
        let health = NSMenuItem(title: "", action: #selector(showInputHealth), keyEquivalent: "")
        health.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        health.isHidden = true
        menu.addItem(health)
        inputHealthItem = health
        let healthSeparator = NSMenuItem.separator()
        healthSeparator.isHidden = true
        menu.addItem(healthSeparator)
        inputHealthSeparator = healthSeparator
        let open = NSMenuItem(title: "パネルを開く", action: #selector(openPanel), keyEquivalent: "")
        open.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        menu.addItem(open)
        let todo = NSMenuItem(title: "ToDo を開く", action: #selector(toggleTodoPanel), keyEquivalent: "")
        todo.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: nil)
        menu.addItem(todo)
        todoMenuItem = todo
        let pause = NSMenuItem(title: "一時停止", action: #selector(togglePause), keyEquivalent: "")
        pause.image = NSImage(systemSymbolName: "pause.circle", accessibilityDescription: nil)
        pause.toolTip = "ショートカットとクリップボードの取り込みを止めます（もう一度選ぶと再開）"
        menu.addItem(pause)
        pauseItem = pause
        let pt = NSMenuItem(title: "", action: #selector(togglePassThrough), keyEquivalent: "")
        pt.image = NSImage(systemSymbolName: "arrow.uturn.right.square", accessibilityDescription: nil)
        pt.toolTip = "ショートカットだけを止めて、キーを前面のアプリへそのまま届けます（クリップボードの取り込みは続けます）。\(Self.passThroughMinutes) 分で自動的に戻ります"
        menu.addItem(pt)
        passThroughItem = pt
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "設定…", action: #selector(openSettings), keyEquivalent: ",")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(settings)
        let guide = NSMenuItem(title: "はじめのガイド…", action: #selector(openOnboarding), keyEquivalent: "")
        guide.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        menu.addItem(guide)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Work Keying を終了", action: #selector(quit), keyEquivalent: "q"))
        for item in menu.items { item.target = self }
        statusItem.menu = menu
        setupTodoStatusItem()
    }

    /// メニューバーの ToDo ボタン（v0.6.0）。メインのアイコンの左隣に出る。クリックで ToDo パネルを開閉し、
    /// 右クリック（⌃クリック）で小さなメニューを出す。未完了の件数を控えめに横へ出す（0 件のときは出さない）。
    private func setupTodoStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "WorkKeyingTodo"
        if let b = item.button {
            let img = NSImage(systemSymbolName: "checklist", accessibilityDescription: "ToDo")
            img?.isTemplate = true
            b.image = img
            b.imagePosition = .imageLeading
            b.target = self
            b.action = #selector(todoButtonClicked(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            b.toolTip = "ToDo（クリックで開閉・右クリックでメニュー）"
        }
        todoStatusItem = item
        updateTodoButton()
    }

    /// ToDo ボタンの表示・件数と、メニューの項目の名前を今の状態に合わせる。
    private func updateTodoButton() {
        guard let model else { return }
        let t = model.settings.todo
        let count = model.todo.openCount
        todoStatusItem?.isVisible = t.showsMenuBarButton
        if let b = todoStatusItem?.button {
            if let text = TodoBadge.text(openCount: count, enabled: t.showsBadge) {
                b.attributedTitle = NSAttributedString(string: text, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                    .baselineOffset: 0.5,
                ])
                b.imagePosition = .imageLeading
            } else {
                b.title = ""
                b.imagePosition = .imageOnly
            }
            b.setAccessibilityLabel(count > 0 ? "ToDo（未完了 \(count) 件）" : "ToDo")
        }
        // メニューを開くクリックでパネルは閉じるので、メニューの項目はいつも「開く」
        todoMenuItem?.title = count > 0 ? "ToDo を開く（未完了 \(count) 件）" : "ToDo を開く"
    }

    @objc private func todoButtonClicked(_ sender: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            showTodoButtonMenu()
        } else {
            todoPanel.toggle()
            updateTodoButton()
        }
    }

    /// ToDo ボタンの右クリックのメニュー
    private func showTodoButtonMenu() {
        guard let item = todoStatusItem else { return }
        todoPanel.hide(animated: false)
        let m = NSMenu()
        let open = NSMenuItem(title: "ToDo を開く", action: #selector(toggleTodoPanel), keyEquivalent: "")
        open.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: nil)
        m.addItem(open)
        let done = model.todo.completedItems.count
        let clear = NSMenuItem(title: done > 0 ? "完了済み \(done) 件を整理" : "完了済みを整理", action: #selector(clearCompletedTodos),
                               keyEquivalent: "")
        clear.isEnabled = done > 0
        m.addItem(clear)
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "ToDo の設定…", action: #selector(openTodoSettings), keyEquivalent: ""))
        m.addItem(NSMenuItem(title: "このボタンを隠す", action: #selector(hideTodoButton), keyEquivalent: ""))
        for i in m.items { i.target = self }
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil // 次の左クリックはパネルの開閉に戻す
    }

    @objc private func toggleTodoPanel() { DispatchQueue.main.async { self.todoPanel.toggle(); self.updateTodoButton() } }
    @objc private func clearCompletedTodos() {
        let n = model.todo.completedItems.count
        // 整理できたときだけ成功を出す（保存の失敗はモデルが知らせる。v0.6.0 第1回レビュー 中3）
        model.todo.perform(.clearCompleted) { outcome in
            if outcome.succeeded { HUD.success("完了済み \(n) 件を整理しました", symbol: "checkmark.circle.fill") }
        }
    }
    @objc private func openTodoSettings() { settingsWindow.show(section: .todo) }
    @objc private func hideTodoButton() {
        model.settings.todo.showsMenuBarButton = false
        HUD.success("ToDo ボタンを隠しました（設定 › ToDo で戻せます）", symbol: "eye.slash")
    }

    /// メニューバーのアイコンを今の状態（通常 / 一時停止 / 録音中）に合わせる。SF Symbols のモノクロのテンプレート画像。
    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let health = InputHealthMonitor.shared
        let state = MenuBarState.resolve(paused: isPaused, holdingVoiceKey: KeyOutput.shared.isHolding,
                                         passThrough: HotKeyCenter.shared.isPassThrough, inputBlocked: health.status.isBlocking)
        let img = NSImage(systemSymbolName: state.symbolName, accessibilityDescription: state.accessibilityLabel)
        img?.isTemplate = true
        button.image = img
        button.toolTip = state.accessibilityLabel
        pauseItem?.state = isPaused ? .on : .off
        pauseItem?.title = isPaused ? "再開" : "一時停止"
        let passing = HotKeyCenter.shared.isPassThrough
        passThroughItem?.state = passing ? .on : .off
        passThroughItem?.title = passing ? "素通しを終了（ショートカットを再開）" : "ショートカットを \(Self.passThroughMinutes) 分間素通し"
        passThroughItem?.isEnabled = !isPaused
        let healthTitle = health.menuTitle
        inputHealthItem?.title = healthTitle ?? ""
        inputHealthItem?.toolTip = healthTitle == nil ? nil : health.detail
        inputHealthItem?.isHidden = healthTitle == nil
        inputHealthSeparator?.isHidden = healthTitle == nil
    }

    /// キー入力を止めているアプリと、直し方を説明する（メニューの案内を選んだとき）。
    @objc private func showInputHealth() {
        let health = InputHealthMonitor.shared
        health.check()
        guard let title = health.menuTitle else {
            HUD.success("キー入力を止めているアプリはありません", symbol: "checkmark.circle.fill")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = health.status.isBlocking ? .warning : .informational
        alert.messageText = title.replacingOccurrences(of: "⚠︎ ", with: "")
        alert.informativeText = health.detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// ショートカットの素通し: すべてのホットキーを外し、同じキーを前面のアプリ（Claude Desktop など）へそのまま届ける。
    /// クリップボードの取り込み・カーソル速度は続ける。一定時間で自動的に戻す（戻し忘れでショートカットが効かないままにしない）。
    @objc private func togglePassThrough() {
        let on = !HotKeyCenter.shared.isPassThrough
        passThroughEnd?.cancel()
        passThroughEnd = nil
        HotKeyCenter.shared.setPassThrough(on)
        if on {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, HotKeyCenter.shared.isPassThrough else { return }
                    HotKeyCenter.shared.setPassThrough(false)
                    self.updateStatusIcon()
                    HUD.success("ショートカットの素通しを終了しました", symbol: "play.circle.fill")
                }
            }
            passThroughEnd = work
            DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(Self.passThroughMinutes * 60), execute: work)
        }
        updateStatusIcon()
        HUD.success(on ? "ショートカットを \(Self.passThroughMinutes) 分間素通しします" : "ショートカットを再開しました",
                    symbol: on ? "arrow.uturn.right.circle.fill" : "play.circle.fill")
    }

    /// 一時停止: ショートカットを外し（押し続けているキーは離す）、クリップボードを取り込まない。再開で元に戻す。
    /// タップは、設定の反映と同じ経路（applyTaps）で止める。カーソル速度のタップは、押下を止めたキーの離脱を受け取ってから
    /// 止まる（すぐに外すと、止めた押下の離脱だけがアプリへ届く。v0.4 第3回レビュー 中3）。
    @objc private func togglePause() {
        isPaused.toggle()
        HotKeyCenter.shared.setPaused(isPaused)
        monitor.setPaused(isPaused)
        if isPaused {
            applyTaps(model.settings)
        } else {
            applySettings(model.settings)
        }
        updateStatusIcon()
        HUD.success(isPaused ? "一時停止しました" : "再開しました", symbol: isPaused ? "pause.circle.fill" : "play.circle.fill")
    }

    @objc private func openPanel() { DispatchQueue.main.async { self.panel.show() } }
    @objc private func openSettings() { settingsWindow.show() }
    @objc private func openOnboarding() { OnboardingController.shared.show(model: model) }
    @objc private func quit() { NSApp.terminate(nil) }
}

/// `--demo` 起動時に、毎回新しく作る一時ディレクトリへ見本データを用意する（スクリーンショット用。本番データにも既存のフォルダにも触らない）。
enum DemoData {
    static func prepare() -> DataPaths {
        let paths = DataPaths.demo()
        let store = DataStore(paths: paths)

        var h = ClipboardHistory(limit: 300)
        let now = Date()
        // コピー元は macOS 標準のアプリ（一覧にアプリのアイコンを出す）
        let texts: [(String, TimeInterval, String)] = [
            ("https://example.com/work-keying/pull/1", 3600 * 26, "com.apple.Safari"),
            ("週次レポート: 売上 +12%・問い合わせ 38 件・次回の打ち合わせは木曜 15:00", 3600 * 3, "com.apple.Notes"),
            ("let panel = KeyPanel(contentRect: rect, styleMask: [.nonactivatingPanel], backing: .buffered, defer: false)", 3600 * 2, "com.apple.Terminal"),
            ("12/8 リリース準備チェックリスト\n- 変更履歴\n- スクリーンショット\n- 配布用 DMG", 1800, "com.apple.Notes"),
            ("https://www.apple.com/jp/macos/", 600, "com.apple.Safari"),
            ("  お世話になっております。先日はお打ち合わせのお時間をいただきありがとうございました。  ", 120, "com.apple.mail"),
        ]
        for (t, ago, src) in texts {
            h.add(ClipboardItem.fromText(t, sourceBundleID: src, now: now.addingTimeInterval(-ago))!)
        }
        // スクショ風の画像
        if let png = sampleImagePNG() {
            let name = "\(UUID().uuidString).png"
            try? store.writeImage(png, fileName: name)
            h.add(ClipboardItem(kind: .image, imageFileName: name, imageWidth: 1440, imageHeight: 900,
                                contentHash: "i:demo", createdAt: now.addingTimeInterval(-40), sourceBundleID: "com.apple.Preview"))
        }
        if let id = h.items.first(where: { $0.text?.hasPrefix("12/8") == true })?.id { h.togglePin(id: id) }
        store.saveHistory(h)
        // スニペットの見本（タグ・変数つき）
        var snippets = Snippet.defaults
        for i in snippets.indices {
            snippets[i].tags = i < 4 ? [["翻訳", "AI"], ["要約", "AI"], ["開発"], ["メール"]][i] : ["挨拶"]
        }
        let daily = Snippet(title: "日報の見出し", body: "## {{date}} 日報\n- 作成: {{datetime}}\n- 今日やったこと:\n- 明日やること:", keyword: "nippo",
                            tags: ["日報", "定型"], folderID: SnippetFolder.phrasesID)
        snippets.insert(daily, at: 0)
        // v0.5: フォルダ（定型文・プロンプト・返信）
        var s = AppSettings()
        let replies = SnippetFolder(title: "返信")
        s.snippetFolders.append(replies)
        snippets.append(Snippet(title: "日程調整", body: "ご都合のよい日時を 2〜3 候補いただけますと幸いです。", keyword: "nittei", folderID: replies.id))
        snippets.append(Snippet(title: "受領の連絡", body: "資料を受け取りました。確認して明日中にご連絡します。", keyword: "juryo", folderID: replies.id))
        store.saveSnippets(snippets)
        // 設定画面の見本: 自由ショートカット（アプリ巡回・テンキー・音声入力・スニペット・URL・キー送出・押し方・アプリの範囲）
        // 2 番目（--edit-binding 1）: アプリの巡回（macOS 標準のアプリ）
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .cycleApps(CycleAppsConfig(apps: [
            CycleApp(bundleID: "com.apple.Safari", name: "Safari"),
            CycleApp(bundleID: "com.apple.Notes", name: "メモ"),
            CycleApp(bundleID: "com.apple.Terminal", name: "ターミナル"),
            CycleApp(bundleID: "com.apple.iCal", name: "カレンダー"),
            CycleApp(bundleID: "com.apple.finder", name: "Finder"),
        ]))))
        // 3 番目（--edit-binding 2）: ダブルタップの音声入力（Typeless）。ターミナルでは無効
        var typeless = VoiceApp.typeless.defaultConfig
        typeless.key = KeyCombo(keyCode: 0x50) // v0.5: 仮想キー F19 を Typeless に覚えさせて送る
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.cmd | KeyCombo.shift),
                                          action: .voiceInput(typeless), trigger: .doubleTap,
                                          scope: AppScope(mode: .exclude, apps: [ScopedApp(bundleID: "com.apple.Terminal", name: "ターミナル")])))
        _ = ShortcutTemplate.append(ShortcutBinding.numpadPreset(), to: &s.bindings)
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad4, modifiers: KeyCombo.shift),
                                          action: .expandSnippet(id: daily.id)))
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad5, modifiers: KeyCombo.shift),
                                          action: .expandSnippet(id: snippets[1].id)))
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypadMinus, modifiers: KeyCombo.shift),
                                          action: .activateApp(bundleID: "com.apple.Notes", name: "Notes")))
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypadMultiply, modifiers: KeyCombo.shift),
                                          action: .openURL("https://github.com/"), enabled: false))
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypadEnter, modifiers: KeyCombo.shift),
                                          action: .sendKeys(KeyCombo(keyCode: 0x24, modifiers: KeyCombo.cmd)), trigger: .longPress))
        // v0.5: 3 つのキーを順に送る（⌘A → ⌘C → ⌃⌥F19）・スニペットフォルダを直接開く
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypadDivide, modifiers: KeyCombo.shift),
                                          action: .sendKeys([KeyCombo(keyCode: 0x00, modifiers: KeyCombo.cmd), KeyCombo(keyCode: 0x08, modifiers: KeyCombo.cmd),
                                                             KeyCombo(keyCode: 0x50, modifiers: KeyCombo.control | KeyCombo.option)])))
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad6, modifiers: KeyCombo.shift),
                                          action: .openSnippetFolder(id: SnippetFolder.promptsID)))
        // v0.6.0: ToDo を開閉（⌃⌥T）と、ToDo の見本（未完了 5 件・完了済み 2 件）
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: 0x11, modifiers: KeyCombo.control | KeyCombo.option), action: .toggleTodo))
        var todos = TodoList()
        for (i, t) in ["週次レポートの数字を更新する", "12/8 リリース用の DMG を作る", "デザインレビューのコメントに返信",
                       "経費精算（11 月分）を提出", "Obsidian の今日のメモを整理", "請求書を送る", "スクリーンショットを撮り直す"].enumerated() {
            todos.apply(.add(t), now: now.addingTimeInterval(TimeInterval(i - 10) * 600))
        }
        for t in todos.items where ["請求書を送る", "スクリーンショットを撮り直す"].contains(t.title) {
            todos.apply(.setDone(t.id, true), now: now)
        }
        store.saveTodos(todos)
        // カーソル速度の見本（右⌥ で加速・右⇧ で精密）
        s.cursorSpeedRules = [CursorSpeedRule(enabled: true, keyCode: KeyCode.rightOption, multiplier: 2.5),
                              CursorSpeedRule(enabled: true, keyCode: KeyCode.rightShift, multiplier: 0.4)]
        store.saveSettings(s)
        return paths
    }

    private static func sampleImagePNG() -> Data? {
        let size = NSSize(width: 720, height: 450)
        let img = NSImage(size: size, flipped: false) { r in
            NSGradient(colors: [NSColor.systemIndigo, NSColor.systemTeal])?.draw(in: r, angle: -35)
            NSColor.white.withAlphaComponent(0.92).setFill()
            NSBezierPath(roundedRect: r.insetBy(dx: 70, dy: 60), xRadius: 18, yRadius: 18).fill()
            let colors: [NSColor] = [.systemBlue, .systemOrange, .systemGreen, .systemPink]
            for i in 0..<4 {
                colors[i].setFill()
                let h = CGFloat([150, 220, 120, 260][i])
                NSBezierPath(roundedRect: NSRect(x: 130 + CGFloat(i) * 120, y: 100, width: 70, height: h), xRadius: 8, yRadius: 8).fill()
            }
            return true
        }
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
