import AppKit
import SwiftUI
import WorkKeyingCore

// MARK: - 送るキーの並び（最大 3 つ）・仮想キーのピッカー・相手のアプリへの学習送信（v0.5）

/// 送るキーの並びの編集（1 つ目 → 2 つ目 → 3 つ目）。既定は 1 つで、「＋ キーを追加」で最大 3 つまで。
/// 各キーは録音（同時押し）か「選ぶ」（F13〜F20 などキーボードに無いキー・修飾キーの組み合わせ）で決める。
struct KeyStepsEditor: View {
    @Binding var keys: [KeyCombo]

    var body: some View {
        ForEach(Array(keys.enumerated()), id: \.offset) { i, k in
            HStack(spacing: 8) {
                if keys.count > 1 {
                    Text("\(i + 1)")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.indigo.gradient))
                }
                Text(keys.count > 1 ? "\(i + 1) つ目" : "送るキー").frame(width: 64, alignment: .leading)
                ShortcutRecorder(combo: binding(i), mode: .send)
                KeyPickerMenu(combo: binding(i))
                Spacer()
                if keys.count > 1 {
                    Button { keys = KeySequence.moving(keys, at: i, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless).disabled(i == 0).help("前へ")
                    Button { keys = KeySequence.moving(keys, at: i, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless).disabled(i == keys.count - 1).help("後ろへ")
                    Button { keys = KeySequence.removing(keys, at: i) } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.borderless).help("このキーを削除")
                }
            }
            .id("\(i)-\(k.keyCode)-\(k.modifiers)")
        }
        HStack {
            Button {
                keys = KeySequence.appending(VirtualKeys.suggested(avoiding: Set(keys)), to: keys)
            } label: { Label("キーを追加（最大 \(KeySequence.maxKeys) つ）", systemImage: "plus") }
                .disabled(keys.count >= KeySequence.maxKeys)
            Spacer()
            if keys.count > 1 {
                Text(KeySequence.display(keys)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private func binding(_ i: Int) -> Binding<KeyCombo> {
        Binding(get: { keys.indices.contains(i) ? keys[i] : KeyCombo(keyCode: KeyCode.space) },
                set: { new in
                    guard keys.indices.contains(i) else { return }
                    var k = keys
                    k[i] = new
                    keys = k
                })
    }
}

/// キーを押さずに選ぶメニュー（修飾キーの ⌃⌥⇧⌘ の切り替えと、仮想キー F13〜F20 などのキーの一覧）。
/// 物理キーボード（84 キー配列など）に無いキーも選べる。⌘V は選べない（予約）。
struct KeyPickerMenu: View {
    @Binding var combo: KeyCombo

    var body: some View {
        Menu {
            Section("同時に押す修飾キー") {
                ForEach([(KeyCombo.control, "⌃ Control"), (KeyCombo.option, "⌥ Option"), (KeyCombo.shift, "⇧ Shift"), (KeyCombo.cmd, "⌘ Command")],
                        id: \.0) { m, title in
                    Toggle(title, isOn: Binding(get: { combo.modifiers & m != 0 }, set: { _ in set(VirtualKeys.toggling(m, in: combo)) }))
                        .disabled(combo.isModifierKeyOnly)
                }
            }
            ForEach(VirtualKeys.pickerGroups, id: \.title) { g in
                Menu(g.title) {
                    ForEach(g.keys, id: \.self) { code in
                        Button(KeyNames.name(for: code)) {
                            // 修飾キー単体を選んだら修飾キーは外す（修飾キー単体は flagsChanged で送る）
                            set(KeyCode.modifierKeys.contains(code) ? KeyCombo(keyCode: code) : KeyCombo(keyCode: code, modifiers: combo.modifiers))
                        }
                    }
                }
            }
        } label: { Text("選ぶ") }
            .fixedSize()
            .help("キーを押さずに選ぶ（F13〜F20 などキーボードに無いキー・修飾キーの組み合わせ）")
    }

    private func set(_ new: KeyCombo) {
        if let r = ShortcutValidator.sendRejection(new) {
            NSSound.beep()
            Toast.show(r, symbol: "exclamationmark.triangle.fill")
            return
        }
        combo = new
    }
}

/// 「3 秒後に送信」で相手のアプリ（Typeless・Aqua Voice など）のショートカット登録欄にキーを覚えさせる（1 つの欄に 1 つ）。
/// 待っている間と送った直後は Work Keying のショートカットを止める（HotKeyCenter.setTeaching）。
///
/// 始めた編集画面（owner）とキーに結び付ける（v0.5 第1回レビュー 中1）。編集画面の保存・キャンセル・削除、操作やキーの変更
/// （学習の欄が消える・キーが変わる）、設定ウィンドウを閉じる、一時停止・素通しで、タイマーとショートカットの再開予約を
/// 取り消す。時刻になったときに前面が Work Keying のまま（相手のアプリをクリックしていない）なら送らない。
///
/// 一時停止・素通し・キーの記録の間は始めず、送る時刻にもう一度確かめる。前面のアプリが分からないとき・覚えさせる相手
/// （音声入力のアプリ）が決まっていて前面がそのアプリでないときも送らない（v0.5 第2回レビュー 中2）。
@MainActor
final class KeyTeacher: ObservableObject {
    static let shared = KeyTeacher()

    @Published private(set) var remaining: Int?
    @Published private(set) var lastSent: KeyCombo?
    @Published private(set) var session = TeachSession()
    private var timer: Timer?
    private var resume: DispatchWorkItem?
    private var windowObserver: NSObjectProtocol?

    /// 送ったあと、ショートカットを止めたままにする時間（相手のアプリが登録を終えるまで）
    static let holdAfterSend: TimeInterval = 1.0
    /// 覚えさせる相手のアプリ（音声入力のアプリが決まっているとき）
    private var expectedBundleID: String?

    func start(_ combo: KeyCombo, owner: UUID, expectedBundleID: String? = nil) {
        cancel()
        guard ShortcutValidator.sendRejection(combo) == nil else { NSSound.beep(); return }
        // 一時停止・素通し・キーの記録の間は始めない（中2）
        guard !HotKeyCenter.shared.isStopped else {
            NSSound.beep()
            Toast.show("一時停止・素通し中は送れません。再開してからもう一度試してください", symbol: "pause.circle.fill")
            return
        }
        guard Permissions.accessibilityTrusted else {
            Permissions.requestAccessibility()
            Toast.show("アクセシビリティが未許可のため、キーを送れません", symbol: "hand.raised.fill")
            return
        }
        lastSent = nil
        self.expectedBundleID = expectedBundleID.flatMap { $0.isEmpty ? nil : $0 }
        guard session.start(owner: owner, combo: combo, now: ProcessInfo.processInfo.systemUptime, stopped: HotKeyCenter.shared.isStopped) else {
            return
        }
        HotKeyCenter.shared.setTeaching(true)
        // 設定ウィンドウを閉じたら取り消す
        if let w = NSApp.keyWindow {
            windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
                MainActor.assumeIsolated { KeyTeacher.shared.cancel(owner: owner) }
            }
        }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in MainActor.assumeIsolated { KeyTeacher.shared.tick() } }
    }

    /// 取り消す。owner を渡したときは、その編集画面が始めたものだけ（ほかの欄の学習は続ける）。
    func cancel(owner: UUID? = nil) {
        guard session.cancel(owner: owner) || (owner == nil && (timer != nil || resume != nil)) else { return }
        cleanup()
        resume?.cancel()
        resume = nil
        HotKeyCenter.shared.setTeaching(false)
    }

    private func cleanup() {
        timer?.invalidate()
        timer = nil
        remaining = nil
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        windowObserver = nil
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let app = NSWorkspace.shared.frontmostApplication
        // 前面のアプリ（送り先）。送る時刻には、キー入力の受け取り先（アクセシビリティ）も照合し、食い違えば分からない扱い
        let front = app?.processIdentifier
        let focused = session.isDue(now: now) ? FocusedApp.pid() : nil
        let target: Int32? = focused == nil || focused == front ? front : nil
        let context = TeachSession.Context(frontPID: target, frontBundleID: app?.bundleIdentifier,
                                           ownPID: ProcessInfo.processInfo.processIdentifier,
                                           stopped: HotKeyCenter.shared.isStopped, expectedBundleID: expectedBundleID)
        switch session.tick(now: now, context: context) {
        case .idle: break
        case .counting(let r): if remaining != r { remaining = r }
        case .skippedSelf:
            skip("Work Keying が前面のままだったため送りませんでした。カウントダウンの間に相手のアプリの登録欄をクリックしてください")
        case .skippedStopped:
            skip("一時停止・素通し・キーの記録の間のため送りませんでした")
        case .skippedUnknownTarget:
            skip("送り先のアプリを確かめられなかったため送りませんでした。相手のアプリの登録欄をクリックしてから、もう一度試してください")
        case .skippedOtherApp:
            skip("前面が覚えさせる相手のアプリではなかったため送りませんでした。カウントダウンの間に相手のアプリの登録欄をクリックしてください")
        case .fire(let combo):
            cleanup()
            switch KeyOutput.shared.sendOnce(combo) {
            case .sent:
                lastSent = combo
                HUD.success("\(combo.displayString) を送信しました", symbol: "keyboard.badge.ellipsis")
            case .failed:
                Toast.show("\(combo.displayString) を送れませんでした", symbol: "exclamationmark.triangle.fill")
            case .blocked(let held):
                Toast.show("\(held.displayString) を押し続けている間は送れません", symbol: "exclamationmark.triangle.fill")
            }
            let work = DispatchWorkItem { MainActor.assumeIsolated { HotKeyCenter.shared.setTeaching(false); KeyTeacher.shared.resume = nil } }
            resume = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdAfterSend, execute: work)
        }
    }

    /// 送らずに終える（ショートカットを再開して知らせる）。
    private func skip(_ message: String) {
        cleanup()
        HotKeyCenter.shared.setTeaching(false)
        NSSound.beep()
        Toast.show(message, symbol: "exclamationmark.triangle.fill")
    }
}

/// 学習送信のボタンと状態の表示。この欄（owner）が始めた学習だけを表示・取り消す。欄が消えた・キーが変わったら取り消す。
struct TeachKeyRow: View {
    let combo: KeyCombo
    /// 覚えさせる相手のアプリ（音声入力のアプリが決まっているとき。前面がこのアプリのときだけ送る）
    var expectedBundleID: String?
    @ObservedObject private var teacher = KeyTeacher.shared
    @StateObject private var _owner = Box<UUID>(UUID())
    private var owner: UUID { _owner.value }

    var body: some View {
        HStack(spacing: 10) {
            if let r = teacher.remaining, teacher.session.isCounting(owner: owner, combo: combo) {
                ZStack {
                    Circle().stroke(Color.accentColor.opacity(0.25), lineWidth: 3)
                    Text("\(r)").font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText(countsDown: true))
                }
                .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(r) 秒後に \(combo.displayString) を送ります").font(.system(size: 12.5, weight: .semibold))
                    Text("今のうちに、相手のアプリのショートカット登録欄をクリックしてください").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("取り消す") { teacher.cancel(owner: owner) }
            } else {
                Image(systemName: teacher.lastSent == combo ? "checkmark.circle.fill" : "keyboard.badge.ellipsis")
                    .font(.system(size: 18))
                    .foregroundStyle(teacher.lastSent == combo ? Color.green : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("送るキー")
                        KeyCaps(combo: combo, size: 10)
                        if VirtualKeys.isVirtual(combo.keyCode) { Text("仮想キー").font(.caption2).foregroundStyle(.secondary) }
                    }
                    .font(.system(size: 12.5))
                    Text(teacher.lastSent == combo ? "送信しました。相手のアプリに登録されたか確かめてください" : "カウントダウンの間に、相手のアプリの登録欄をクリックします")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { teacher.start(combo, owner: owner, expectedBundleID: expectedBundleID) } label: { Label("3 秒後に送信", systemImage: "timer") }
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: teacher.remaining)
        .onChange(of: combo) { teacher.cancel(owner: owner) }
        .onDisappear { teacher.cancel(owner: owner) }
    }
}
