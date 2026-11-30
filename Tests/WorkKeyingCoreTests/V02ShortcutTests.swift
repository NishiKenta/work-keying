import Foundation
import Testing
@testable import WorkKeyingCore

// v0.2: 自由ショートカット（外付けテンキー・Aqua Voice・URL・キー送出）と v0.1 設定の互換性。

private let fm = FileManager.default
private let cmdV = KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd)

/// v0.1 が書いた settings.json（v0.1 のコードでエンコードしたもの。version 項目が無い）
private let v01SettingsJSON = """
{
  "bindings" : [
    { "action" : { "showPanel" : {} }, "combo" : { "keyCode" : 49, "modifiers" : 2048 }, "enabled" : true, "id" : "AD4BE065-E6A1-499D-9DF2-7D6A821A583E" },
    { "action" : { "activateApp" : { "bundleID" : "com.apple.Terminal", "name" : "Terminal" } }, "combo" : { "keyCode" : 115, "modifiers" : 0 }, "enabled" : true, "id" : "1DC3F2A1-9227-42E7-9DEF-6BCF41610D47" },
    { "action" : { "activateApp" : { "bundleID" : "com.google.Chrome", "name" : "Google Chrome" } }, "combo" : { "keyCode" : 116, "modifiers" : 0 }, "enabled" : true, "id" : "D33E7894-E007-45E2-92DA-30F5A01E07D0" },
    { "action" : { "screenshotToClipboard" : {} }, "combo" : { "keyCode" : 121, "modifiers" : 0 }, "enabled" : true, "id" : "6916E7FD-4386-46CE-BE1B-B70EB209C348" },
    { "action" : { "toggleDictation" : {} }, "combo" : { "keyCode" : 119, "modifiers" : 0 }, "enabled" : true, "id" : "2C10EDA7-2DE5-48A3-B6DE-250B1FF1334E" },
    { "action" : { "expandSnippet" : { "id" : "00000000-0000-0000-0000-000000000001" } }, "combo" : { "keyCode" : 105, "modifiers" : 0 }, "enabled" : false, "id" : "00000000-0000-0000-0000-000000000009" }
  ],
  "commandKanaSwitch" : false,
  "dictationTrigger" : { "combo" : { "_0" : { "keyCode" : 2, "modifiers" : 2048 } } },
  "excludedBundleIDs" : [ "com.1password.1password", "com.apple.Passwords" ],
  "historyLimit" : 300,
  "saveImages" : true
}
"""

@Suite("v0.2 テンキー: 通常の数字キーと区別して表示・判定する")
struct KeypadTests {
    @Test("⇧Num1 と ⇧1 は別のキーとして表示・照合される")
    func keypadDistinctFromDigits() {
        let num1 = KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift)
        let one = KeyCombo(keyCode: 0x12, modifiers: KeyCombo.shift)
        #expect(num1.displayString == "⇧Num1")
        #expect(one.displayString == "⇧1")
        #expect(num1 != one)
        #expect(num1.isKeypad && !one.isKeypad)
        let b1 = ShortcutBinding(combo: num1, action: .showPanel)
        let b2 = ShortcutBinding(combo: one, action: .screenshotToClipboard)
        #expect(ShortcutValidator.conflicts(in: [b1, b2]).isEmpty)
    }

    @Test("テンキーの数字と記号はすべて Num 付きの名前を持つ")
    func allKeypadNames() {
        for (d, code) in KeyCode.keypadDigits.enumerated() {
            #expect(KeyNames.name(for: code) == "Num\(d)")
            #expect(KeyNames.isKeypad(code))
        }
        let symbols: [UInt32: String] = [
            KeyCode.keypadDecimal: "Num.", KeyCode.keypadMultiply: "Num*", KeyCode.keypadPlus: "Num+",
            KeyCode.keypadClear: "NumClear", KeyCode.keypadDivide: "Num/", KeyCode.keypadEnter: "Num↩ Enter",
            KeyCode.keypadMinus: "Num-", KeyCode.keypadEquals: "Num=", KeyCode.keypadComma: "Num,",
        ]
        for (code, name) in symbols {
            #expect(KeyNames.name(for: code) == name)
            #expect(KeyNames.isKeypad(code))
        }
        #expect(KeyNames.keypadKeys.count == 19)
        // 通常の数字キーはテンキーではない
        for code: UInt32 in [0x1D, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19] { #expect(!KeyNames.isKeypad(code)) }
    }

    @Test("修飾キーなしのテンキーは割り当てられるが、数字入力を奪う警告を出す")
    func bareKeypadWarns() {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad5), action: .showPanel)
        let issues = ShortcutValidator.issues(for: b, in: AppSettings(bindings: [b]))
        #expect(issues.contains { $0.level == .warning && $0.message.contains("テンキー") })
        #expect(ShortcutValidator.isRunnable(b, in: AppSettings(bindings: [b])))
        let shifted = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad5, modifiers: KeyCombo.shift), action: .showPanel)
        #expect(ShortcutValidator.issues(for: shifted, in: AppSettings(bindings: [shifted])).isEmpty)
    }

    @Test("任意の修飾キーの組み合わせを保持する（⇧⌃⌥⌘＋テンキー）")
    func anyModifiers() {
        let all = KeyCombo.cmd | KeyCombo.shift | KeyCombo.option | KeyCombo.control
        let c = KeyCombo(keyCode: KeyCode.keypadEnter, modifiers: all)
        #expect(c.displayString == "⌃⌥⇧⌘Num↩ Enter")
        let data = try! JSONEncoder().encode(c)
        #expect(try! JSONDecoder().decode(KeyCombo.self, from: data) == c)
    }
}

@Suite("v0.2 予約キーと安全ガード")
struct GuardTests {
    @Test("トリガーの録音: ⌘V と修飾キー単体は受け付けない")
    func triggerRejection() {
        #expect(ShortcutValidator.triggerRejection(cmdV) != nil)
        #expect(ShortcutValidator.triggerRejection(.fnKey) != nil)
        #expect(ShortcutValidator.triggerRejection(KeyCombo(keyCode: KeyCode.rightOption)) != nil)
        #expect(ShortcutValidator.triggerRejection(KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift)) == nil)
    }

    @Test("送出の録音: ⌘V は受け付けず、Fn など修飾キー単体は受け付ける")
    func sendRejection() {
        #expect(ShortcutValidator.sendRejection(cmdV) != nil)
        #expect(ShortcutValidator.sendRejection(.fnKey) == nil)
        #expect(ShortcutValidator.sendRejection(KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd | KeyCombo.shift)) == nil)
    }

    @Test("設定ファイルで ⌘V を送るよう書き換えても、キー送出・音声入力とも実行しない")
    func reservedSendIsNotRunnable() throws {
        let trigger = KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift)
        for action in [ShortcutAction.sendKeys(cmdV), .voiceInput(VoiceInputConfig(method: .tap, key: cmdV)),
                       .voiceInput(VoiceInputConfig(method: .hold, key: cmdV))] {
            let b = ShortcutBinding(combo: trigger, action: action)
            var s = AppSettings(bindings: [b])
            let data = try JSONEncoder().encode(s)
            s = try JSONDecoder().decode(AppSettings.self, from: data)
            #expect(!ShortcutValidator.isRunnable(s.bindings[0], in: s))
            #expect(ShortcutValidator.issues(for: s.bindings[0], in: s).contains { $0.level == .error && $0.message.contains("⌘V") })
        }
        // 音声入力でもアプリ前面化なら送るキーは関係ない
        let act = ShortcutBinding(combo: trigger, action: .voiceInput(VoiceInputConfig(method: .activateApp, key: cmdV)))
        #expect(ShortcutValidator.isRunnable(act, in: AppSettings(bindings: [act])))
    }

    @Test("トリガー自身に ⌘V・修飾キー単体を書き込んだ設定は登録しない")
    func reservedTriggerNotRunnable() {
        for combo in [cmdV, KeyCombo.fnKey] {
            let b = ShortcutBinding(combo: combo, action: .showPanel)
            #expect(!ShortcutValidator.isRunnable(b, in: AppSettings(bindings: [b])))
        }
    }

    @Test("送出するキーと同じトリガーの割り当ては、再発火を防ぐため無効になる")
    func sentComboBlocksOtherTriggers() {
        let shot = KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd | KeyCombo.shift)
        let sender = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypadPlus, modifiers: KeyCombo.shift), action: .sendKeys(shot))
        let victim = ShortcutBinding(combo: shot, action: .showPanel)
        let s = AppSettings(bindings: [sender, victim])
        #expect(ShortcutValidator.syntheticConflicts(bindings: s.bindings, dictation: s.dictationTrigger, commandKanaSwitch: false) == [victim.id])
        #expect(ShortcutValidator.isRunnable(sender, in: s))
        #expect(!ShortcutValidator.isRunnable(victim, in: s))
        // 送出側を無効にすれば、もう一方は使える
        var s2 = s
        s2.bindings[0].enabled = false
        #expect(ShortcutValidator.isRunnable(s2.bindings[1], in: s2))
        // トリガーと同じキーは送れない
        let loop = ShortcutBinding(combo: shot, action: .sendKeys(shot))
        #expect(!ShortcutValidator.isRunnable(loop, in: AppSettings(bindings: [loop])))
    }

    @Test("重複: 上にある割り当てだけが有効で、下は無効と表示する")
    func duplicates() {
        let k = KeyCombo(keyCode: KeyCode.keypad2, modifiers: KeyCombo.shift)
        let a = ShortcutBinding(combo: k, action: .showPanel)
        let b = ShortcutBinding(combo: k, action: .screenshotToClipboard)
        let s = AppSettings(bindings: [a, b])
        #expect(ShortcutValidator.isRunnable(a, in: s))
        #expect(!ShortcutValidator.isRunnable(b, in: s))
        var off = s
        off.bindings[0].enabled = false   // 一時無効にすると下が有効になる
        #expect(ShortcutValidator.isRunnable(off.bindings[1], in: off))
        #expect(!ShortcutValidator.isRunnable(off.bindings[0], in: off))
    }
}

@Suite("v0.2 URL を開く: 安全なスキームだけ")
struct URLPolicyTests {
    @Test("https とアプリの URL スキームは開ける")
    func allowed() {
        for u in ["https://example.com", "https://example.com/path?q=1#x", "obsidian://open?vault=work", "slack://open",
                  "mailto:someone@example.com", "x-apple.systempreferences:com.apple.preference.keyboard", "  https://example.com  "] {
            #expect((try? URLActionPolicy.validate(u).get()) != nil, "\(u)")
        }
        #expect(URLActionPolicy.isInsecure("http://example.com"))
        #expect((try? URLActionPolicy.validate("http://example.com").get()) != nil)
    }

    @Test("ファイル・スクリプト・共有フォルダ・リモート接続のスキームは開かない")
    func blocked() {
        for (u, scheme) in [("file:///Applications/Calculator.app", "file"), ("FILE:///etc/passwd", "file"),
                            ("javascript:alert(1)", "javascript"), ("data:text/html,hi", "data"),
                            ("smb://server/share", "smb"), ("afp://server", "afp"), ("ssh://host", "ssh"),
                            ("vnc://host", "vnc"), ("x-man-page://ls", "x-man-page"), ("applescript://com.apple.scripteditor", "applescript")] {
            #expect(URLActionPolicy.validate(u) == .failure(.blockedScheme(scheme)), "\(u)")
        }
    }

    @Test("スキームの無い URL・ホストの無い https・空白・長すぎる URL は開かない")
    func malformed() {
        #expect(URLActionPolicy.validate("") == .failure(.empty))
        #expect(URLActionPolicy.validate("example.com") == .failure(.noScheme))
        #expect(URLActionPolicy.validate("1abc://x") == .failure(.noScheme))
        #expect(URLActionPolicy.validate("https://") == .failure(.missingHost))
        #expect(URLActionPolicy.validate("https://exa mple.com") == .failure(.invalidCharacters))
        #expect(URLActionPolicy.validate("https://example.com/\u{0007}") == .failure(.invalidCharacters))
        #expect(URLActionPolicy.validate("https://example.com/" + String(repeating: "a", count: 2100)) == .failure(.tooLong))
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .openURL("file:///tmp/x.command"))
        #expect(!ShortcutValidator.isRunnable(b, in: AppSettings(bindings: [b])))
    }
}

@Suite("v0.2 Aqua Voice / 音声入力の呼び出し")
struct VoiceInputTests {
    @Test("既定は Aqua Voice・Fn・押しっぱなし・未起動なら起動")
    func defaults() {
        let v = VoiceInputConfig()
        #expect(v.appName == "Aqua Voice" && v.key == .fnKey && v.method == .hold && v.launchIfNeeded)
        #expect(v.sendsKey && v.hasApp)
        #expect(ShortcutAction.voiceInput(v).sentCombo == .fnKey)
        #expect(ShortcutAction.voiceInput(VoiceInputConfig(method: .activateApp)).sentCombo == nil)
        #expect(KeyCombo.fnKey.displayString == "fn")
    }

    @Test("プリセットは Aqua Voice の一般的な呼び出し方（Fn ホールド・トグル・任意キー・前面化）と macOS 音声入力をそろえる")
    func presets() {
        let ids = VoiceInputConfig.presets.map(\.id)
        #expect(Set(ids).count == ids.count)
        let methods = Set(VoiceInputConfig.presets.map(\.config.method))
        #expect(methods == Set(VoiceInputConfig.Method.allCases))
        #expect(VoiceInputConfig.presets.filter { $0.config.appName == "Aqua Voice" }.count == 4)
        for p in VoiceInputConfig.presets {
            let b = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift), action: .voiceInput(p.config))
            let errors = ShortcutValidator.issues(for: b, in: AppSettings(bindings: [b])).filter { $0.level == .error }
            #expect(errors.isEmpty, "\(p.id): \(errors)")
        }
    }

    @Test("欠けた項目は既定値で補って読む")
    func decodeMissingFields() throws {
        let v = try JSONDecoder().decode(VoiceInputConfig.self, from: Data(#"{"method":"tap"}"#.utf8))
        #expect(v == VoiceInputConfig(method: .tap))
        let empty = try JSONDecoder().decode(VoiceInputConfig.self, from: Data("{}".utf8))
        #expect(empty == VoiceInputConfig())
    }

    @Test("アプリ前面化はアプリ名か Bundle ID が必要")
    func activateNeedsApp() {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .voiceInput(VoiceInputConfig(appName: " ", method: .activateApp)))
        #expect(!ShortcutValidator.isRunnable(b, in: AppSettings(bindings: [b])))
        let app = ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .activateApp(bundleID: "", name: ""))
        #expect(!ShortcutValidator.isRunnable(app, in: AppSettings(bindings: [app])))
        let byName = ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .activateApp(bundleID: "", name: "Aqua Voice"))
        #expect(ShortcutValidator.isRunnable(byName, in: AppSettings(bindings: [byName])))
    }
}

@Suite("v0.2 テンプレートとリスト編集")
struct TemplateTests {
    @Test("テンプレートは既存と同じキーを追加しない（何度押しても重複しない）")
    func appendSkipsDuplicates() {
        var bindings = ShortcutBinding.flowLite84Preset()
        let n1 = ShortcutTemplate.append(ShortcutBinding.numpadPreset(), to: &bindings)
        #expect(n1 == 5)
        #expect(ShortcutTemplate.append(ShortcutBinding.numpadPreset(), to: &bindings) == 0)
        #expect(ShortcutTemplate.append(ShortcutBinding.flowLite84Preset(), to: &bindings) == 0)
        #expect(bindings.count == 10)
        #expect(Set(bindings.map(\.id)).count == 10) // 追加分は新しい ID
        #expect(ShortcutValidator.conflicts(in: bindings).isEmpty)
    }

    @Test("すべてのテンプレートを足しても、エラーのある割り当てが無い")
    func templatesAreValid() {
        var s = AppSettings(bindings: [])
        for t in ShortcutTemplate.all { _ = ShortcutTemplate.append(t.make(), to: &s.bindings) }
        for b in s.bindings {
            let errors = ShortcutValidator.issues(for: b, in: s).filter { $0.level == .error }
            #expect(errors.isEmpty, "\(b.combo.displayString): \(errors)")
        }
    }

    @Test("テンキーの見本は ⇧＋テンキーで、Aqua Voice の呼び出しを含む")
    func numpadPreset() {
        let p = ShortcutBinding.numpadPreset()
        #expect(p.allSatisfy { $0.combo.isKeypad && $0.combo.modifiers == KeyCombo.shift })
        #expect(p.contains { if case .voiceInput(let v) = $0.action { return v.appName == "Aqua Voice" } else { return false } })
    }
}

@Suite("v0.2 設定の互換性（v0.1 からの移行）")
struct SettingsCompatTests {
    @Test("v0.1 の settings.json をそのまま読み、割り当て6件と送り方を保つ")
    func readsV01() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(v01SettingsJSON.utf8))
        #expect(s.version == 1)
        #expect(s.bindings.count == 6)
        #expect(s.bindings.map(\.action.kind) == [.showPanel, .activateApp, .activateApp, .screenshotToClipboard, .toggleDictation, .expandSnippet])
        #expect(s.bindings[5].enabled == false)
        #expect(s.dictationTrigger == .combo(KeyCombo(keyCode: 2, modifiers: KeyCombo.option)))
        #expect(s.bindings.allSatisfy { ShortcutValidator.issues(for: $0, in: s).allSatisfy { $0.level != .error } })
    }

    @Test("v0.1 の設定で起動すると移行扱い（保存前に複製し、version 2 で保存）。内容は変えない")
    func startupMigration() throws {
        let root = tempDir("wk-v02-migrate")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        try Data(v01SettingsJSON.utf8).write(to: store.paths.settings)
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(st.settingsMigratedFrom == 1)
        #expect(st.saveSettingsNow)
        #expect(st.settings.version == AppSettings.currentVersion)
        #expect(st.settings.bindings.count == 6)

        // アプリの起動と同じ順序: 複製 → 保存
        let backup = try #require(store.backupFile(DataPaths.settingsName, label: "v1"))
        #expect(store.saveSettings(st.settings))
        #expect(try String(contentsOf: root.appendingPathComponent(backup), encoding: .utf8) == v01SettingsJSON)
        let reloaded = try #require(store.loadSettings().value)
        #expect(reloaded == st.settings)
        let again = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(again.settingsMigratedFrom == nil && !again.saveSettingsNow) // 2回目は移行しない
    }

    @Test("v0.2 の新しい操作を含む設定は保存・読み込みで変わらない")
    func roundTripV02() throws {
        var s = AppSettings()
        _ = ShortcutTemplate.append(ShortcutBinding.numpadPreset(), to: &s.bindings)
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypadMultiply, modifiers: KeyCombo.shift), action: .openURL("https://example.com"), enabled: false))
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad9, modifiers: KeyCombo.control), action: .voiceInput(VoiceInputConfig(appName: "Superwhisper", bundleID: "com.example.sw", method: .tap, key: KeyCombo(keyCode: KeyCode.rightOption), launchIfNeeded: false))))
        let root = tempDir("wk-v02-roundtrip")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.saveSettings(s))
        #expect(store.loadSettings().value == s)
    }

    @Test("知らない操作（新しい版の設定）は読めないものとして扱い、上書きしない")
    func unknownActionIsUnreadable() throws {
        let root = tempDir("wk-v02-future")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let future = v01SettingsJSON.replacingOccurrences(of: #""showPanel" : {}"#, with: #""teleport" : {}"#)
        try Data(future.utf8).write(to: store.paths.settings)
        let sl = store.loadSettings()
        #expect(!sl.writable)
        let st = StartupState.resolve(settings: sl, history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(st.unreadableFiles == [DataPaths.settingsName] && !st.settingsWritable && !st.saveSettingsNow)
    }

    @Test("v0.1 の音声入力トグルは引き続き実行でき、操作の表示名も変わらない種類で残る")
    func legacyDictationStillRuns() {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.end), action: .toggleDictation)
        #expect(ShortcutValidator.isRunnable(b, in: AppSettings(bindings: [b])))
        #expect(!ShortcutAction.Kind.allCases.isEmpty)
    }
}
