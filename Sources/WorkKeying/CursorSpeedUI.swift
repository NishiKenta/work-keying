import AppKit
import Carbon
import Combine
import SwiftUI
import WorkKeyingCore

// MARK: 押している間のカーソル速度（v0.4）

struct CursorSpeedPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var tap = CursorSpeedTap.shared
    @StateObject private var _trusted = Box<Bool>(Permissions.accessibilityTrusted)
    private var trusted: Bool { get { _trusted.value } nonmutating set { _trusted.value = newValue } }
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "cursorarrow.motionlines")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Color.teal.gradient)
                        .frame(width: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("キーを押している間だけ、カーソルを速く・ゆっくり").font(.system(size: 13.5, weight: .semibold))
                        Text("例: 右⌥ を押しながら動かすと 1.5 倍速で画面の端へ、右⇧ を押しながらだと 0.4 倍で細かく合わせられます。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    status
                }
            } footer: {
                Text("安全設計: macOS のトラッキング速度（システム設定）は一切書き換えません。キーを押している間に届いたマウス移動だけ、移動量に倍率を掛けた位置へカーソルを置きます（画面の端・ディスプレイの境目で止めます）。キーを離した瞬間・一時停止・Work Keying の終了で、すぐ通常の速さに戻ります。")
                    .footnote()
            }

            Section {
                CursorSpeedLiveStatus(rules: model.settings.cursorSpeedRules)
            } header: { Text("テスト（今の認識状態）") } footer: {
                Text("トリガーのキーを押したままマウス / トラックパッドを動かすと「倍率を掛けた移動」の回数が増えます。増えれば効いています。「押しているキー」に出るのにルールに一致しない場合は、キーを選び直してください（左右を区別します）。")
                    .footnote()
            }

            Section {
                ForEach($model.settings.cursorSpeedRules) { $rule in
                    CursorRuleRow(rule: $rule, bindings: model.settings.bindings) {
                        model.settings.cursorSpeedRules.removeAll { $0.id == rule.id }
                    }
                }
                HStack {
                    Button {
                        let used = Set(model.settings.cursorSpeedRules.map(\.keyCode))
                        let key = CursorSpeedRule.suggestedKeys.first { !used.contains($0) } ?? KeyCode.rightOption
                        model.settings.cursorSpeedRules.append(CursorSpeedRule(enabled: true, keyCode: key, multiplier: CursorSpeedRule.defaultBoost))
                    } label: { Label("ルールを追加", systemImage: "plus") }
                        .disabled(model.settings.cursorSpeedRules.count >= CursorSpeedRule.maxRules)
                    Spacer()
                    Text("\(model.settings.cursorSpeedRules.count) / \(CursorSpeedRule.maxRules)").font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("ルール") } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("修飾キー（右⌥・右⇧ など。左右を区別します）は、押している間もそのまま前面のアプリへ届きます（⌥ を押しながらのドラッグはアプリによって複製などになります）。テンキーなど修飾キー以外のキーは、修飾キーなしで押している間だけ入力（数字など）を止めます（⌥ などを付けた入力・メニューバーの素通し中・キーの記録中は止めません）。")
                    Text("1.5〜3.0 倍は大きな画面・複数のディスプレイの移動に、0.4・0.6 倍は画像編集など細かい位置合わせに向いています。複数のキーを押したときは、最後に押したキーの倍率が効きます。")
                }
                .footnote()
            }

            if !trusted {
                Section {
                    HStack {
                        Label("アクセシビリティの許可が必要です（マウス移動のイベントを調整するため）", systemImage: "hand.raised.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("許可する…") {
                            Permissions.requestAccessibility()
                            Permissions.openAccessibilitySettings()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onReceive(timer) { _ in trusted = Permissions.accessibilityTrusted }
    }

    private var status: some View {
        let active = model.settings.cursorSpeedActive
        let text: String
        let color: Color
        if let m = tap.activeMultiplier {
            text = "×\(String(format: "%g", m)) 適用中"
            color = .teal
        } else if tap.isRunning {
            text = "待機中"
            color = .green
        } else {
            text = active ? "停止中" : "OFF"
            color = .secondary
        }
        return Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundStyle(color)
    }
}

/// 押しているキーと、Work Keying が認識している状態をその場で表示する（v0.5: 実機で効かないときの切り分け）。
/// - 押しているキー: この設定画面が受け取った修飾キー・キーの押下（OS がそのキーをどう報告しているか）
/// - 認識中のキー・倍率を掛けた移動: カーソル速度のイベントタップの状態（0.1 秒ごとに読む）
struct CursorSpeedLiveStatus: View {
    let rules: [CursorSpeedRule]
    @StateObject private var probe = CursorSpeedProbe()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("押しているキー", value: probe.heldKeys.isEmpty ? "—（キーを押してみてください）" : probe.heldKeys.map(KeyNames.name(for:)).joined(separator: " + "),
                ok: probe.heldKeys.contains { code in rules.contains { $0.enabled && $0.keyCode == code } } ? true : nil)
            if let code = probe.heldKeys.last {
                let match = rules.first { $0.enabled && $0.keyCode == code }
                Text(match.map { "\(KeyNames.name(for: code)) はルール \($0.multiplierLabel) のトリガーです" }
                     ?? (rules.contains { $0.keyCode == code } ? "\(KeyNames.name(for: code)) のルールは OFF です" : "\(KeyNames.name(for: code)) はどのルールのトリガーでもありません"))
                    .font(.caption).foregroundStyle(match == nil ? Color.orange : Color.secondary)
            }
            if let d = probe.diagnostics {
                row("Work Keying の認識", value: d.pressed.isEmpty ? "待機中" : d.pressed.map(KeyNames.name(for:)).joined(separator: " + ") + " を押している",
                    ok: d.pressed.isEmpty ? nil : true)
                row("倍率を掛けた移動", value: "\(d.boostedEvents) 回", ok: d.boostedEvents > 0 ? true : nil)
            } else {
                row("イベントタップ", value: rules.contains { $0.enabled && $0.multiplier != 1 } ? "停止中（アクセシビリティの許可・一時停止を確認）" : "ルールが OFF",
                    ok: false)
            }
            if KeyboardLayoutInfo.isJIS {
                Label("JIS 配列のキーボードです。MacBook の JIS 配列には右⌥ がありません（右側は「かな」と右⌘）。右⇧・右⌘・fn などを選んでください（右⌘ は「⌘ 空打ちで英数/かな」と一緒に使うと、離したときにかなに切り替わります）。",
                      systemImage: "keyboard")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .onAppear { probe.start() }
        .onDisappear { probe.stop() }
    }

    private func row(_ title: String, value: String, ok: Bool?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok == true ? "checkmark.circle.fill" : ok == false ? "exclamationmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok == true ? Color.green : ok == false ? Color.orange : Color.secondary)
            Text(title).frame(width: 130, alignment: .leading)
            Text(value).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            Spacer()
        }
        .font(.system(size: 12.5))
    }
}

@MainActor
final class CursorSpeedProbe: ObservableObject {
    @Published private(set) var heldKeys: [UInt32] = []
    @Published private(set) var diagnostics: CursorSpeedEngine.Snapshot?
    private var monitor: Any?
    private var timer: Timer?

    func start() {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { event in
            MainActor.assumeIsolated { CursorSpeedProbe.current?.observe(event) }
            return event
        }
        Self.current = self
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let p = CursorSpeedProbe.current else { return }
                let d = CursorSpeedTap.shared.diagnostics
                if p.diagnostics != d { p.diagnostics = d }
            }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timer?.invalidate()
        timer = nil
        if Self.current === self { Self.current = nil }
    }

    private static weak var current: CursorSpeedProbe?

    private func observe(_ event: NSEvent) {
        let code = UInt32(event.keyCode)
        switch event.type {
        case .flagsChanged:
            guard KeyCode.modifierKeys.contains(code) else { return }
            let raw = UInt64(event.cgEvent?.flags.rawValue ?? 0)
            if ModifierKeyState.isDown(code, flags: raw) {
                if !heldKeys.contains(code) { heldKeys.append(code) }
            } else {
                heldKeys.removeAll { $0 == code }
            }
        case .keyDown:
            if !heldKeys.contains(code) { heldKeys.append(code) }
        case .keyUp:
            heldKeys.removeAll { $0 == code }
        default: break
        }
    }
}

/// キーボードの配列（JIS のときだけ、右⌥ が無いことを案内する）
enum KeyboardLayoutInfo {
    @MainActor static var isJIS: Bool { KBGetLayoutType(Int16(LMGetKbdType())) == kKeyboardJIS }
}

struct CursorRuleRow: View {
    @Binding var rule: CursorSpeedRule
    let bindings: [ShortcutBinding]
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Toggle("", isOn: $rule.enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                Image(systemName: rule.isBoost ? "hare.fill" : "tortoise.fill")
                    .foregroundStyle(rule.isBoost ? Color.orange : Color.teal)
                    .frame(width: 18)
                ShortcutRecorder(combo: keyBinding, mode: .send)
                    .help("クリックして、押している間に効かせるキーを押す（修飾キーは押して離す）")
                Menu {
                    ForEach(CursorSpeedRule.suggestedKeys, id: \.self) { k in
                        Button(KeyNames.name(for: k)) { rule.keyCode = k }
                    }
                } label: { Text("候補") }
                    .fixedSize()
                Spacer()
                Button(action: onDelete) { Image(systemName: "minus.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .help("削除")
            }
            Picker("倍率", selection: $rule.multiplier) {
                ForEach(multipliers, id: \.self) { m in
                    Text(m < 1 ? "×\(String(format: "%g", m)) 精密" : "×\(String(format: "%g", m))").tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(rule.summary).font(.caption).foregroundStyle(.secondary)
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
        .opacity(rule.enabled ? 1 : 0.6)
    }

    private var multipliers: [Double] {
        CursorSpeedRule.presets.contains(rule.multiplier) ? CursorSpeedRule.presets : (CursorSpeedRule.presets + [rule.multiplier]).sorted()
    }

    /// 押している間に効かせるキー（修飾キーの組み合わせは使わず、キーコードだけ）
    private var keyBinding: Binding<KeyCombo> {
        Binding(get: { KeyCombo(keyCode: rule.keyCode) }, set: { rule.keyCode = $0.keyCode })
    }

    private var warning: String? {
        if !rule.isModifierKey, bindings.contains(where: { $0.enabled && $0.combo == KeyCombo(keyCode: rule.keyCode) }) {
            return "修飾キーなしの同じキー（\(rule.keyLabel)）のショートカットがあります。カーソル速度が先にキーを止めるため、そのショートカットは反応しません（⌥ などを付けたショートカットは止めません）"
        }
        if rule.keyCode == KeyCode.fn {
            return "Fn は音声入力アプリ（Typeless・Aqua Voice など）や macOS の音声入力・絵文字にも使われます。ほかのキーをおすすめします"
        }
        if !rule.isModifierKey, !KeyNames.isKeypad(rule.keyCode), !KeyNames.standaloneKeys.contains(rule.keyCode) {
            return "文字キーは押している間の入力を止めます。右⌥ などの修飾キーかテンキーをおすすめします"
        }
        return nil
    }
}
