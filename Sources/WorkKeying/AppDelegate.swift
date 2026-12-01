import AppKit
import WorkKeyingCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var monitor: ClipboardMonitor!
    private var copier: CopyService!
    private var panel: PanelController!
    private var settingsWindow: SettingsWindowController!
    private var statusItem: NSStatusItem!
    /// ホットキーの連打・合成キーによる再入を間引く
    private var debouncer = ActionDebouncer(interval: 0.25)
    /// `--demo`（スクリーンショット用）。実際のクリップボードを読まず、グローバルショートカットも登録しない
    private var isDemo = false
    /// 一時停止中（ショートカットを外し、クリップボードを取り込まない）。起動し直すと解除される
    private var isPaused = false
    private var pauseItem: NSMenuItem?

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
        // 音声入力のキーを押し続けている間は、メニューバーのアイコンを「録音中」にする
        KeyOutput.shared.onHoldChange = { [weak self] in self?.updateStatusIcon() }

        setupStatusItem()
        if !demo { monitor.start() } // 見本データのときは実際のクリップボードを読まない

        HotKeyCenter.shared.onAction = { [weak self] binding, pressed in self?.handleHotKey(binding, pressed: pressed) }
        HotKeyCenter.shared.willUnregister = { KeyOutput.shared.releaseAll() }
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
            // --panel-scope snippets / --panel-query yaku（スクリーンショット用）
            if let sc = value("--panel-scope").flatMap(PanelScope.init(rawValue:)) { panel.state.scope = sc }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.panel.show()
                if let sc = value("--panel-scope").flatMap(PanelScope.init(rawValue:)) { self.panel.state.scope = sc }
                if let q = value("--panel-query") { self.panel.state.query = q }
                if let h = value("--panel-hover").flatMap(Int.init) {
                    let list = self.panel.state.entries
                    if list.indices.contains(h) { self.panel.state.hoveredID = list[h].id }
                }
            }
        }
        if args.contains("--show-settings") { settingsWindow.show(section: .shortcuts) }
        if let mode = value("--shortcuts-view").flatMap(ShortcutsViewMode.init(rawValue:)) { settingsWindow.router.shortcutsView = mode }
        if let s = value("--settings-section").flatMap(SettingsSection.init(rawValue:)) {
            // --edit-binding N: N 番目の割り当ての編集画面を開く（スクリーンショット用）
            settingsWindow.show(section: s, editIndex: value("--edit-binding").flatMap(Int.init))
        }
        if let m = value("--hud") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { HUD.success(m, symbol: "waveform") } }
        // 初回（設定未完了）だけオンボーディングを開く。見本データでは --show-onboarding のときだけ
        if demo ? args.contains("--show-onboarding") : model.needsOnboarding {
            OnboardingController.shared.show(model: model, step: value("--onboarding-step").flatMap(Int.init) ?? 0)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        KeyOutput.shared.releaseAll()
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
        guard !isDemo else { return } // 見本データのときはキーを奪わない（普段使いの Work Keying と衝突しない）
        HotKeyCenter.shared.register(s, snippetIDs: Set(model.snippets.map(\.id)))
        if s.commandKanaSwitch && !isPaused {
            if !CommandKanaTap.shared.start() { Permissions.requestAccessibility() }
        } else {
            CommandKanaTap.shared.stop()
        }
    }

    // MARK: アクション

    // キーの送出（1回押し・Control 2回・ホールド）はすべて KeyOutput を通す（同じキーコードの競合を1か所で扱う）

    private func handleHotKey(_ binding: ShortcutBinding, pressed: Bool) {
        if !pressed {
            KeyOutput.shared.release(owner: binding.id)
            return
        }
        // パネルの表示中は、パネルの操作キー（⌘1〜9・⇧↩ など）をパネルの操作として扱う。
        // 同じキーのグローバルショートカットがあっても、画面のキー表示どおりに動かす（v0.3 レビュー 中6）
        if panel.isVisible, let cmd = PanelKeyCommand.from(combo: binding.combo) {
            panel.perform(cmd)
            return
        }
        // 間引くのは同じバインディングの連打だけ（別のキー・別の操作は通す）
        guard debouncer.shouldRun(binding.id.uuidString, now: ProcessInfo.processInfo.systemUptime) else { return }
        run(binding: binding)
    }

    private func run(binding: ShortcutBinding) {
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
            runVoice(v, bindingID: binding.id)
        case .openURL(let raw):
            openURL(raw)
        case .sendKeys(let combo):
            guard ShortcutValidator.sendRejection(combo) == nil else { NSSound.beep(); return } // 予約キー（⌘V）は送らない
            guard requireAccessibility("ショートカットを送れません") else { return }
            report(KeyOutput.shared.sendOnce(combo), sending: combo, done: ("\(combo.displayString) を送信", "keyboard"))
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

    private func runVoice(_ v: VoiceInputConfig, bindingID: UUID) {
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
            report(v.method == .tap ? KeyOutput.shared.sendOnce(v.key) : KeyOutput.shared.hold(v.key, owner: bindingID), sending: v.key,
                   done: ("\(appLabel) 起動", "waveform"))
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
        let open = NSMenuItem(title: "パネルを開く", action: #selector(openPanel), keyEquivalent: "")
        open.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        menu.addItem(open)
        let pause = NSMenuItem(title: "一時停止", action: #selector(togglePause), keyEquivalent: "")
        pause.image = NSImage(systemSymbolName: "pause.circle", accessibilityDescription: nil)
        pause.toolTip = "ショートカットとクリップボードの取り込みを止めます（もう一度選ぶと再開）"
        menu.addItem(pause)
        pauseItem = pause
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
    }

    /// メニューバーのアイコンを今の状態（通常 / 一時停止 / 録音中）に合わせる。SF Symbols のモノクロのテンプレート画像。
    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let state = MenuBarState.resolve(paused: isPaused, holdingVoiceKey: KeyOutput.shared.isHolding)
        let img = NSImage(systemSymbolName: state.symbolName, accessibilityDescription: state.accessibilityLabel)
        img?.isTemplate = true
        button.image = img
        button.toolTip = state.accessibilityLabel
        pauseItem?.state = isPaused ? .on : .off
        pauseItem?.title = isPaused ? "再開" : "一時停止"
    }

    /// 一時停止: ショートカットを外し（押し続けているキーは離す）、クリップボードを取り込まない。再開で元に戻す。
    @objc private func togglePause() {
        isPaused.toggle()
        HotKeyCenter.shared.setPaused(isPaused)
        monitor.setPaused(isPaused)
        if isPaused { CommandKanaTap.shared.stop() } else { applySettings(model.settings) }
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
            snippets[i].tags = [["翻訳", "AI"], ["要約", "AI"], ["開発"], ["メール"]][i % 4]
        }
        let daily = Snippet(title: "日報の見出し", body: "## {{date}} 日報\n- 作成: {{datetime}}\n- 今日やったこと:\n- 明日やること:", keyword: "nippo", tags: ["日報", "定型"])
        snippets.insert(daily, at: 0)
        store.saveSnippets(snippets)
        // 設定画面の見本: 自由ショートカット（テンキー・Aqua Voice・スニペット・URL・キー送出）
        var s = AppSettings()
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
                                          action: .sendKeys(KeyCombo(keyCode: 0x24, modifiers: KeyCombo.cmd))))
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
