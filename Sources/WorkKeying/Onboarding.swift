import AppKit
import Combine
import SwiftUI
import WorkKeyingCore

/// 初回起動時（設定未完了時）だけ開く、3ステップの軽いオンボーディング。
///
/// ① アクセシビリティ権限の確認と、システム設定を開く案内 ② 始め方の選択（ゼロから自分で組む / サンプルから始める）
/// ③ 完了とショートカットの確認。いつでもスキップでき（ウィンドウを閉じてもスキップ扱い）、設定 › 一般 から再表示できる。
@MainActor
final class OnboardingController: NSObject, NSWindowDelegate {
    static let shared = OnboardingController()
    private var window: NSWindow?
    private var model: AppModel?
    private var finished = false

    func show(model: AppModel, step: Int = 0) {
        self.model = model
        finished = false
        let w = window ?? {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 520),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.isMovableByWindowBackground = true
            w.delegate = self
            return w
        }()
        window = w
        let host = NSHostingView(rootView: OnboardingView(model: model, initialStep: step) { [weak self] template in
            self?.finish(template: template)
        })
        w.contentView = GlassBackdrop.make(content: host, cornerRadius: 0, fallbackMaterial: .underWindowBackground)
        w.title = "Work Keying へようこそ"
        w.center()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// template が nil ならスキップ（割り当ては変えない）。どちらもオンボーディングを完了にする。
    private func finish(template: OnboardingTemplate?) {
        guard let model, !finished else { return }
        finished = true
        let added = model.completeOnboarding(template: template)
        window?.close()
        if template != nil {
            HUD.success(added > 0 ? "サンプルから \(added) 件のショートカットを追加しました" : "設定を保存しました", symbol: "checkmark.seal.fill")
        }
    }

    func windowWillClose(_ notification: Notification) {
        // 閉じるボタンもスキップとして扱う（次の起動で何度も開かない）
        if !finished, let model {
            finished = true
            model.completeOnboarding(template: nil)
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    let onFinish: (OnboardingTemplate?) -> Void
    @StateObject private var step: Box<Int>
    @StateObject private var template = Box<OnboardingTemplate>(.standard)
    @StateObject private var trusted = Box<Bool>(Permissions.accessibilityTrusted)
    @Namespace private var ns
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(model: AppModel, initialStep: Int = 0, onFinish: @escaping (OnboardingTemplate?) -> Void) {
        self.model = model
        self.onFinish = onFinish
        _step = StateObject(wrappedValue: Box(min(max(initialStep, 0), 2)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                progress
                Spacer()
                Button("スキップ") { onFinish(nil) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("あとで 設定 › 一般 からもう一度表示できます")
            }
            .padding(.top, 34)
            .padding(.horizontal, 28)
            Group {
                switch step.value {
                case 0: permissionStep
                case 1: templateStep
                default: doneStep
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
            .id(step.value)
            HStack {
                if step.value > 0 {
                    Button("戻る") { go(step.value - 1) }
                }
                Spacer()
                if step.value < 2 {
                    Button("次へ") { go(step.value + 1) }.keyboardShortcut(.defaultAction)
                } else {
                    Button("はじめる") { onFinish(template.value) }.keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
            .padding(24)
        }
        .frame(width: 600, height: 520)
        .onReceive(timer) { _ in trusted.value = Permissions.accessibilityTrusted }
    }

    private func go(_ s: Int) {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { step.value = s }
    }

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(0..<3) { i in
                Capsule()
                    .fill(i <= step.value ? Color.accentColor : Color.primary.opacity(0.15))
                    .frame(width: i == step.value ? 26 : 8, height: 8)
            }
            Text("\(step.value + 1) / 3").font(.caption).foregroundStyle(.secondary).padding(.leading, 4)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: step.value)
    }

    // ① アクセシビリティ
    private var permissionStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            title("アクセシビリティ権限", "音声入力の呼び出し（Typeless・Aqua Voice など）・キーの送出・カーソル速度の変更・⌘ 空打ちで英数/かな を使うときに必要です。クリップボード履歴とスニペットのコピーだけなら、許可しなくても使えます。")
            HStack(spacing: 14) {
                Image(systemName: trusted.value ? "checkmark.shield.fill" : "hand.raised.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(trusted.value ? Color.green : Color.orange)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 4) {
                    Text(trusted.value ? "許可されています" : "まだ許可されていません").font(.system(size: 14, weight: .semibold))
                    Text(trusted.value ? "キーの送出を使えます。" : "システム設定 › プライバシーとセキュリティ › アクセシビリティ で Work Keying を ON にしてください。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !trusted.value {
                    Button("システム設定を開く") {
                        Permissions.requestAccessibility()
                        Permissions.openAccessibilitySettings()
                    }
                }
            }
            .padding(16)
            .glassSurface(RoundedRectangle(cornerRadius: 16, style: .continuous))
            Text("ad-hoc 署名のため、アップデートすると許可が外れることがあります。その場合は一覧から Work Keying を一度削除して入れ直してください。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // ② 始め方（v0.4: 自分で組むのが主。サンプルは補助）
    private var templateStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            title("始め方を選ぶ", "Work Keying は、キー・押し方・操作（アプリ巡回・音声入力・キー送出など）を自由に組み合わせて使います。まずはシンプルに始めて、設定 › ショートカット の「＋ ルールを追加」で自分好みに組むのがおすすめです。")
            GlassContainer(spacing: 10) {
                VStack(spacing: 10) {
                    ForEach(OnboardingTemplate.allCases) { t in templateCard(t) }
                }
            }
        }
    }

    private func templateCard(_ t: OnboardingTemplate) -> some View {
        let selected = template.value == t
        return Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { template.value = t }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: t == .standard ? "plus.square.dashed" : "square.grid.3x3.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 6) {
                    Text(t.title).font(.system(size: 14, weight: .semibold))
                    Text(t.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        ForEach(preview(t).prefix(5)) { b in KeyCaps(combo: b.combo, size: 9.5) }
                    }
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .selectionGlass(selected, in: RoundedRectangle(cornerRadius: 16, style: .continuous), id: "template-selection", ns: ns,
                            tint: .accentColor, idle: Color.primary.opacity(0.04))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // ③ 完了
    private var doneStep: some View {
        let bindings = result(template.value)
        return VStack(alignment: .leading, spacing: 14) {
            title("準備ができました", "次のショートカットで使えます。パネルでは ⌘1〜⌘9 で上位をすぐコピー、⇧↩ で書式なしコピーができます。ルールは 設定 › ショートカット の「＋ ルールを追加」でいつでも足せます。")
            VStack(alignment: .leading, spacing: 8) {
                ForEach(bindings) { b in
                    HStack(spacing: 10) {
                        KeyCaps(combo: b.combo, size: 11)
                            .frame(width: 120, alignment: .leading)
                        Image(systemName: b.action.kind.symbol).foregroundStyle(b.action.kind.tint).frame(width: 16)
                        Text(b.action.label(snippets: model.snippets, folders: model.settings.snippetFolders)).font(.system(size: 12.5)).lineLimit(1)
                        Spacer()
                    }
                }
            }
            .padding(16)
            .glassSurface(RoundedRectangle(cornerRadius: 16, style: .continuous))
            Text("Work Keying はメニューバーに常駐します（アイコン: ⌘ の四角）。設定はメニューバーのアイコン › 設定… から開けます。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func title(_ t: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t).font(.system(size: 24, weight: .bold))
            Text(detail).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// テンプレートに入る割り当て（カードの見本）。
    private func preview(_ t: OnboardingTemplate) -> [ShortcutBinding] {
        var b: [ShortcutBinding] = []
        t.apply(to: &b)
        return b
    }

    /// 完了後の割り当て（今の割り当て＋テンプレート）。
    private func result(_ t: OnboardingTemplate) -> [ShortcutBinding] {
        var b = model.settings.bindings
        t.apply(to: &b)
        return Array(b.prefix(8))
    }
}
