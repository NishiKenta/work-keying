import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkKeyingCore

// MARK: ショートカット（自由に追加・編集・削除・ON/OFF できる一覧）

struct ShortcutsPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var router: SettingsRouter
    @StateObject private var _showReset = Box<Bool>(false)
    private var showReset: Bool { get { _showReset.value } nonmutating set { _showReset.value = newValue } }
    /// 編集中の割り当て（シートで編集し、「保存」で反映する）
    @StateObject private var editing: Box<ShortcutBinding?>
    @StateObject private var _notice = Box<String?>(nil)
    private var notice: String? { get { _notice.value } nonmutating set { _notice.value = newValue } }

    init(model: AppModel, router: SettingsRouter) {
        self.model = model
        self.router = router
        // スニペットの「ショートカットを割り当て」・--edit-binding から来たときは、その編集シートを開く
        _editing = StateObject(wrappedValue: Box(router.pendingEdit))
    }

    @ObservedObject private var hotKeys = HotKeyCenter.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("表示", selection: $router.shortcutsView) {
                    ForEach(ShortcutsViewMode.allCases) { m in Label(m.label, systemImage: m.symbol).tag(m) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                Text("\(model.settings.bindings.count) 件のルール").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28)
            .padding(.top, 10)
            Group {
                switch router.shortcutsView {
                case .list: listForm
                case .keymap:
                    ScrollView {
                        NumpadMapView(model: model, hotKeys: hotKeys) { b in editing.value = b }
                            .padding(.horizontal, 24)
                            .padding(.vertical, 16)
                    }
                }
            }
        }
        .onAppear { router.pendingEdit = nil }
        .confirmationDialog("ショートカットを初期設定（⌥Space でパネルを開く）に戻しますか？", isPresented: $_showReset.value) {
            Button("初期設定に戻す", role: .destructive) { model.resetShortcutsToPreset() }
        } message: {
            Text("今の割り当てはすべて置き換わります。")
        }
        .sheet(item: $editing.value) { b in
            BindingEditor(original: b, model: model,
                          onSave: { new, approvals in
                              // ルールと URL の許可を1回でまとめて反映する（キャンセルしたときは何も変えない）
                              var s = model.settings
                              if let i = s.bindings.firstIndex(where: { $0.id == new.id }) { s.bindings[i] = new } else { s.bindings.append(new) }
                              s.urlSchemeApprovals = approvals
                              model.settings = s
                              editing.value = nil
                          },
                          onCancel: { editing.value = nil },
                          onDelete: {
                              model.settings.bindings.removeAll { $0.id == b.id }
                              editing.value = nil
                          })
        }
    }

    private var listForm: some View {
        let settings = model.settings
        return Form {
            if hotKeys.handlerFailed {
                Section {
                    Label("macOS からショートカットを受け取る準備に失敗しました。Work Keying を再起動してください。", systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                }
            }
            Section {
                if settings.bindings.isEmpty {
                    Text("割り当てがありません。下の「ルールを追加」か「テンプレートから追加」で作れます。")
                        .foregroundStyle(.secondary)
                }
                ForEach($model.settings.bindings) { $b in
                    BindingRow(binding: $b, snippets: model.snippets,
                               issues: ShortcutValidator.issues(for: b, in: settings, snippetIDs: Set(model.snippets.map(\.id)))
                                   + (hotKeys.failedIDs.contains(b.id)
                                      ? [ShortcutIssue(.error, "macOS がこのキーの登録を拒否しました（ほかのアプリやシステムが使用中の可能性）")] : []),
                               onEdit: { editing.value = b },
                               onDelete: { model.settings.bindings.removeAll { $0.id == b.id } })
                }
                .onMove { model.settings.bindings.move(fromOffsets: $0, toOffset: $1) }
            } header: {
                Text("割り当て（\(settings.bindings.count) 件）")
            } footer: {
                Text("キー欄をクリックして押すとトリガーを変えられます。行をクリックすると操作を編集できます。同じキーが複数あるときは上にあるものが有効です。⌘V（手動の貼り付け用）と Work Keying が送るキーは割り当てられません。")
                    .footnote()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                HStack {
                    Menu {
                        ForEach(ShortcutAction.Kind.addable, id: \.self) { kind in
                            Button { addRule(kind) } label: { Label(kind.label, systemImage: kind.symbol) }
                        }
                    } label: {
                        Label("ルールを追加", systemImage: "plus")
                    }
                    .fixedSize()
                    Menu {
                        ForEach(ShortcutTemplate.all) { t in
                            Button { applyTemplate(t) } label: { Text(t.title) }
                        }
                    } label: {
                        Label("テンプレートから追加", systemImage: "square.grid.2x2")
                    }
                    .fixedSize()
                    Spacer()
                    Button("初期設定に戻す…") { showReset = true }
                }
                if let notice {
                    Text(notice).footnote()
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("外付けテンキーは「Num 1」のように通常の数字キー（1）と区別して記録します（例: ⇧ Num 1）。上の「テンキー配列」で、割り当てをテンキーの形で確認・編集できます。")
                    Text("テンプレート: \(ShortcutTemplate.all.map(\.title).joined(separator: " / "))。同じキーが既にあるものは追加しません。")
                }
                .footnote()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    /// 空いている F13〜F20（無ければ F13）。新しいルールの仮のトリガー。
    static func spareCombo(_ bindings: [ShortcutBinding]) -> KeyCombo {
        let used = Set(bindings.map(\.combo))
        let spare: [UInt32] = [0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A]
        return spare.map { KeyCombo(keyCode: $0) }.first { !used.contains($0) } ?? KeyCombo(keyCode: 0x69)
    }

    /// 空いている F13〜F20 を仮のトリガーにして、新しいルールを編集画面で開く（保存するまで一覧には入らない）。
    private func addRule(_ kind: ShortcutAction.Kind) {
        editing.value = ShortcutBinding(combo: Self.spareCombo(model.settings.bindings), action: kind.defaultAction(snippets: model.snippets))
    }

    private func applyTemplate(_ t: ShortcutTemplate) {
        let n = ShortcutTemplate.append(t.make(), to: &model.settings.bindings)
        notice = n == 0 ? "「\(t.title)」のキーはすべて割り当て済みです" : "「\(t.title)」から \(n) 件追加しました"
    }
}

extension ShortcutAction.Kind {
    /// 「ルールを追加」に出す操作（v0.1 の音声入力トグルは voiceInput に統合したので出さない）
    static let addable: [ShortcutAction.Kind] = [.showPanel, .voiceInput, .activateApp, .openURL, .sendKeys, .screenshotToClipboard, .expandSnippet]

    func defaultAction(snippets: [Snippet]) -> ShortcutAction {
        switch self {
        case .showPanel: return .showPanel
        case .voiceInput: return .voiceInput(VoiceInputConfig())
        case .activateApp: return .activateApp(bundleID: "", name: "")
        case .openURL: return .openURL("https://")
        case .sendKeys: return .sendKeys(KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd | KeyCombo.shift))
        case .screenshotToClipboard: return .screenshotToClipboard
        case .toggleDictation: return .toggleDictation
        case .expandSnippet: return snippets.first.map { .expandSnippet(id: $0.id) } ?? .showPanel
        }
    }

    var tint: Color {
        switch self {
        case .showPanel: return .blue
        case .voiceInput: return .cyan
        case .activateApp: return .teal
        case .openURL: return .green
        case .sendKeys: return .indigo
        case .screenshotToClipboard: return .pink
        case .toggleDictation: return .red
        case .expandSnippet: return .purple
        }
    }
}

struct BindingRow: View {
    @Binding var binding: ShortcutBinding
    let snippets: [Snippet]
    let issues: [ShortcutIssue]
    let onEdit: () -> Void
    let onDelete: () -> Void
    @StateObject private var _hovering = Box<Bool>(false)
    private var hovering: Bool { get { _hovering.value } nonmutating set { _hovering.value = newValue } }

    var body: some View {
        let hasError = issues.contains { $0.level == .error }
        HStack(spacing: 10) {
            ActionIcon(action: binding.action)
            VStack(alignment: .leading, spacing: 2) {
                Text(binding.action.label(snippets: snippets)).lineLimit(1).truncationMode(.middle)
                ForEach(issues, id: \.self) { issue in
                    Label(issue.message, systemImage: issue.level == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(issue.level == .error ? Color.red : Color.orange)
                        .lineLimit(2)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onEdit)
            Spacer(minLength: 8)
            ShortcutRecorder(combo: $binding.combo, mode: .trigger)
            Toggle("", isOn: $binding.enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .help(binding.enabled ? "一時的に無効にする" : "有効にする")
            Button(action: onEdit) {
                Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("編集")
            Button(action: onDelete) {
                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0.35)
            .help("削除")
        }
        .onHover { hovering = $0 }
        .opacity(binding.enabled && !hasError ? 1 : 0.6)
    }
}

struct ActionIcon: View {
    let action: ShortcutAction
    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(action.kind.tint.gradient)
            .frame(width: 24, height: 24)
            .overlay(Image(systemName: action.kind.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white))
    }
}

// MARK: 編集シート

struct BindingEditor: View {
    let original: ShortcutBinding
    @ObservedObject var model: AppModel
    let onSave: (ShortcutBinding, [URLSchemeApproval]) -> Void
    let onCancel: () -> Void
    let onDelete: () -> Void
    @StateObject private var draft: Box<ShortcutBinding>
    /// URL の独自スキームの許可（編集中の下書き。「保存」で設定に反映する）
    @StateObject private var approvals: Box<[URLSchemeApproval]>
    @StateObject private var _recordError = Box<String?>(nil)
    private var recordError: String? { get { _recordError.value } nonmutating set { _recordError.value = newValue } }

    init(original: ShortcutBinding, model: AppModel, onSave: @escaping (ShortcutBinding, [URLSchemeApproval]) -> Void,
         onCancel: @escaping () -> Void, onDelete: @escaping () -> Void) {
        self.original = original
        self.model = model
        self.onSave = onSave
        self.onCancel = onCancel
        self.onDelete = onDelete
        _draft = StateObject(wrappedValue: Box(original))
        _approvals = StateObject(wrappedValue: Box(model.settings.urlSchemeApprovals))
    }

    private var isNew: Bool { !model.settings.bindings.contains { $0.id == original.id } }

    /// 保存後の設定で見た問題（重複・合成キーとの衝突も含めて判定する）
    private var issues: [ShortcutIssue] {
        var s = model.settings
        if let i = s.bindings.firstIndex(where: { $0.id == draft.value.id }) { s.bindings[i] = draft.value } else { s.bindings.append(draft.value) }
        s.urlSchemeApprovals = approvals.value
        return ShortcutValidator.issues(for: draft.value, in: s, snippetIDs: Set(model.snippets.map(\.id)))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ActionIcon(action: draft.value.action)
                Text(isNew ? "ルールを追加" : "ルールを編集").font(.headline)
                Spacer()
                Toggle("有効", isOn: $draft.value.enabled).toggleStyle(.switch).controlSize(.small)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 8)
            Form {
                Section {
                    LabeledContent("トリガー") {
                        ShortcutRecorder(combo: $draft.value.combo, mode: .trigger) { recordError = $0 }
                    }
                    if let recordError {
                        Label(recordError, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    }
                    Picker("操作", selection: kindBinding) {
                        ForEach(kinds, id: \.self) { k in Label(k.label, systemImage: k.symbol).tag(k) }
                    }
                } footer: {
                    Text("修飾キー（⇧ ⌃ ⌥ ⌘）と任意のキーの組み合わせを押して記録します。外付けテンキーは Num1 のように通常の数字キーと区別されます。Esc で取り消し。")
                        .footnote()
                }
                ActionFields(action: $draft.value.action, approvals: $approvals.value, model: model)
                if !issues.isEmpty {
                    Section {
                        ForEach(issues, id: \.self) { i in
                            Label(i.message, systemImage: i.level == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(i.level == .error ? Color.red : Color.orange)
                                .font(.callout)
                        }
                    } header: { Text("確認") }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if !isNew { Button("削除", role: .destructive, action: onDelete) }
                Spacer()
                Button("キャンセル", action: onCancel).keyboardShortcut(.cancelAction)
                Button("保存") { onSave(draft.value, approvals.value) }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 560, height: 600)
    }

    private var kinds: [ShortcutAction.Kind] {
        draft.value.action.kind == .toggleDictation ? ShortcutAction.Kind.addable + [.toggleDictation] : ShortcutAction.Kind.addable
    }

    private var kindBinding: Binding<ShortcutAction.Kind> {
        Binding(
            get: { draft.value.action.kind },
            set: { k in if k != draft.value.action.kind { draft.value.action = k.defaultAction(snippets: model.snippets) } }
        )
    }
}

/// 操作ごとの入力欄。
struct ActionFields: View {
    @Binding var action: ShortcutAction
    @Binding var approvals: [URLSchemeApproval]
    @ObservedObject var model: AppModel

    var body: some View {
        switch action {
        case .voiceInput(let v):
            VoiceInputFields(config: Binding(get: { v }, set: { action = .voiceInput($0) }))
        case .activateApp(let id, let name, let path):
            Section {
                HStack {
                    Button("アプリを選択…") { chooseApp() }
                    Spacer()
                    if let url = appURL(id: id, name: name, path: path) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 20, height: 20)
                        Text(url.lastPathComponent).foregroundStyle(.secondary)
                    } else {
                        Label("見つかりません", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    }
                }
                TextField("Bundle ID", text: Binding(get: { id }, set: { action = .activateApp(bundleID: $0.trimmingCharacters(in: .whitespaces), name: name, path: path) }),
                          prompt: Text("com.google.Chrome"))
                TextField("アプリ名", text: Binding(get: { name }, set: { action = .activateApp(bundleID: id, name: $0, path: path) }),
                          prompt: Text("Google Chrome"))
            } header: { Text("アプリ") } footer: {
                Text("起動していなければ起動し、前面に出します（前面のときにもう一度押すと隠します）。Bundle ID を指定したときは、その ID のアプリだけを起動します（同じ名前の別のアプリは使いません）。「アプリを選択…」で選んだ場所のアプリがあれば、同じ Bundle ID の別のコピーよりも優先し、その場所のアプリだけを起動します。")
                    .footnote()
            }
        case .openURL(let u):
            Section {
                TextField("URL", text: Binding(get: { u }, set: { action = .openURL($0) }), prompt: Text("https://example.com"))
                URLStatus(raw: u, approvals: $approvals)
            } header: { Text("URL") } footer: {
                Text("https:// の Web ページはそのまま開けます。アプリの URL スキーム（例: obsidian://、slack://、mailto:）は、開くアプリを確認して「このスキームを許可」を押したものだけ開きます。file: やスクリプト（javascript: など）、共有フォルダ（smb: など）は開きません。")
                    .footnote()
            }
        case .sendKeys(let c):
            Section {
                LabeledContent("送るキー") {
                    ShortcutRecorder(combo: Binding(get: { c }, set: { action = .sendKeys($0) }), mode: .send)
                }
            } header: { Text("送出") } footer: {
                Text("前面のアプリへこのキーを送ります（アクセシビリティ権限が必要）。⌘V は手動の貼り付け用に予約しているため送れません。Fn・右⌥ など修飾キー単体も記録できます。")
                    .footnote()
            }
        case .expandSnippet(let id):
            Section {
                Picker("スニペット", selection: Binding(get: { id }, set: { action = .expandSnippet(id: $0) })) {
                    ForEach(model.snippets) { s in Text(s.title.isEmpty ? "無題" : s.title).tag(s.id) }
                    if !model.snippets.contains(where: { $0.id == id }) { Text("（削除済み）").tag(id) }
                }
            } footer: {
                Text("展開してクリップボードへコピーします（貼り付けは ⌘V）。").footnote()
            }
        case .toggleDictation:
            Section {
                Text("v0.1 の音声入力トグルです（送り方は 設定 › 一般 の「音声入力」）。Aqua Voice などを使う場合は「音声入力を呼び出す」に切り替えてください。")
                    .footnote()
            }
        case .showPanel:
            Section { Text("クリップボード履歴とスニペットのパネルを開きます（もう一度押すと閉じます）。").footnote() }
        case .screenshotToClipboard:
            Section { Text("範囲を選んでスクリーンショットを撮り、クリップボードへ入れます（macOS の screencapture）。").footnote() }
        }
    }

    private func appURL(id: String, name: String, path: String) -> URL? {
        MainActor.assumeIsolated { AppLocator.url(bundleID: id, name: name, path: path) }
    }

    private func chooseApp() {
        let p = NSOpenPanel()
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowedContentTypes = [.application]
        p.allowsMultipleSelection = false
        p.prompt = "選択"
        guard p.runModal() == .OK, let url = p.url else { return }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        // 選んだ場所も保存する（Launch Services で見つからない場所のアプリでも、次回同じアプリを解決できるように）
        action = .activateApp(bundleID: Bundle(url: url)?.bundleIdentifier ?? "", name: name, path: url.path)
    }
}

/// URL の検査結果と、独自スキームを開くアプリの確認・許可。許可は開くアプリと結び付け、編集シートの「保存」で反映する。
struct URLStatus: View {
    let raw: String
    @Binding var approvals: [URLSchemeApproval]

    var body: some View {
        switch URLActionPolicy.validate(raw) {
        case .failure(let r):
            Label(r.message, systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(.red)
        case .success(let url):
            let scheme = url.scheme?.lowercased() ?? ""
            let handler = NSWorkspace.shared.urlForApplication(toOpen: url)
            if URLActionPolicy.webSchemes.contains(scheme) {
                Label("Web ページとして開きます", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
            } else if let handler {
                // 許可は、開くアプリの Bundle ID とインストール先の両方に結び付ける（同じ ID の別のコピーには引き継がない）
                let app = MainActor.assumeIsolated { URLHandler.ref(of: handler) }
                let approval = approvals.first { $0.scheme == scheme }
                LabeledContent {
                    if approval?.matches(app) == true {
                        Button("許可を取り消す") { approvals.removeAll { $0.scheme == scheme } }.controlSize(.small)
                    } else {
                        Button(approval == nil ? "このスキームを許可" : "このアプリで許可し直す") {
                            approvals.removeAll { $0.scheme == scheme }
                            approvals.append(URLSchemeApproval(scheme: scheme, app: app))
                        }.controlSize(.small)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: handler.path)).resizable().frame(width: 18, height: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(scheme): を開くアプリ: \(appName(handler))").font(.caption)
                            Text("\(app.handler) — \((app.path as NSString).abbreviatingWithTildeInPath)")
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                if let approval, !approval.matches(app) {
                    Text(approval.isUsable
                         ? "許可したときのアプリ（\(approval.handler) — \((approval.path as NSString).abbreviatingWithTildeInPath)）から変わりました。確認してから許可し直してください。"
                         : "以前の許可にはアプリのインストール先の記録がありません。開くアプリを確認してから許可し直してください。")
                        .font(.caption).foregroundStyle(.orange)
                } else if approval == nil {
                    Text("アプリ固有の URL は、そのアプリの中で接続や変更を行うことがあります。開くアプリを確認してから許可してください。許可は「保存」で反映します。")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else {
                Label("\(scheme): を開くアプリが見つかりません", systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func appName(_ url: URL) -> String {
        FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

/// 「音声入力を呼び出す」の入力欄（Aqua Voice のプリセットと設定ガイド）。
struct VoiceInputFields: View {
    @Binding var config: VoiceInputConfig

    var body: some View {
        Section {
            Menu {
                ForEach(VoiceInputConfig.presets) { p in
                    Button { config = p.config } label: { Text(p.title) }
                }
            } label: {
                Label(presetTitle ?? "プリセットを選ぶ", systemImage: "waveform")
            }
            if let detail = VoiceInputConfig.presets.first(where: { $0.config == config })?.detail {
                Text(detail).footnote()
            }
        } header: { Text("音声入力（Aqua Voice など）") }

        Section {
            Picker("呼び出し方", selection: $config.method) {
                ForEach(VoiceInputConfig.Method.allCases, id: \.self) { m in Text(m.label).tag(m) }
            }
            if config.sendsKey {
                LabeledContent("送るキー") {
                    ShortcutRecorder(combo: $config.key, mode: .send)
                }
                HStack(spacing: 6) {
                    Text("よく使うキー:").footnote()
                    ForEach([KeyCombo.fnKey, KeyCombo(keyCode: KeyCode.rightOption), KeyCombo(keyCode: KeyCode.rightCommand),
                             KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.control | KeyCombo.option)], id: \.self) { k in
                        Button(k.displayString) { config.key = k }.controlSize(.small)
                    }
                }
            }
            if config.method != .systemDictation {
                TextField("アプリ名", text: $config.appName, prompt: Text(VoiceInputConfig.aquaVoiceName))
                TextField("Bundle ID（任意）", text: $config.bundleID, prompt: Text("空ならアプリ名で探します"))
                if config.sendsKey {
                    Toggle("起動していなければ起動する", isOn: $config.launchIfNeeded)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Aqua Voice の設定ガイド: Aqua Voice の起動キー（既定は Fn）と、ここの「送るキー」を同じにします。Aqua Voice 側が押しっぱなし式なら「ホールド」、押すたびに切り替える式なら「トグル」を選びます。")
                Text("Fn が絵文字ビューアや macOS の音声入力を開いてしまう場合は、システム設定 › キーボード の「🌐キーを押して」を「何もしない」にするか、Aqua Voice の起動キーを右⌥ や ⌃⌥Space などに変えて、同じキーをここに記録してください。キーの送出にはアクセシビリティ権限が必要です。")
            }
            .footnote()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var presetTitle: String? { VoiceInputConfig.presets.first { $0.config == config }?.title }
}

// MARK: キーの記録

/// キーの録音を1か所で管理する。同時に録音できるのは1つの欄だけで、録音中はホットキーをすべて外す。
///
/// - 録音を始めた欄のウィンドウのイベントだけを読む（ほかのウィンドウの入力・Work Keying 自身が送った合成キーは拾わない）
/// - ウィンドウのキー状態が外れた・閉じた・アプリが非アクティブになった・ほかの欄で録音を始めた・欄が消えたときに取り消す
/// - 終わったら（どの理由でも）ホットキーを最後の設定で登録し直す。モニターを作れなければ録音を始めない
@MainActor
final class KeyRecorder: ObservableObject {
    static let shared = KeyRecorder()

    @Published private(set) var activeID: UUID?
    private var monitor: Any?
    private weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var mode: ShortcutRecorder.Mode = .trigger
    private var onKey: ((KeyCombo) -> Void)?
    /// 修飾キー単体の候補（押した後にほかのキーが来なければ、離したときに記録する）
    private var pendingModifier: UInt32?

    func isRecording(_ id: UUID) -> Bool { activeID == id }

    @discardableResult
    func start(id: UUID, mode: ShortcutRecorder.Mode, onKey: @escaping (KeyCombo) -> Void) -> Bool {
        cancel()
        guard let window = NSApp.keyWindow else { return false }
        HotKeyCenter.shared.suspend()
        guard let m = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged], handler: { event in
            let consumed = MainActor.assumeIsolated { KeyRecorder.shared.consume(event) }
            return consumed ? nil : event
        }) else {
            HotKeyCenter.shared.resume()
            return false
        }
        monitor = m
        self.window = window
        self.mode = mode
        self.onKey = onKey
        pendingModifier = nil
        activeID = id
        let nc = NotificationCenter.default
        let cancelAll: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated { KeyRecorder.shared.cancel() } }
        observers = [
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: cancelAll),
            nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main, using: cancelAll),
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: cancelAll),
        ]
        return true
    }

    /// 録音をやめる。id を渡したときは、その欄の録音のときだけやめる。
    func cancel(id: UUID? = nil) {
        if let id, id != activeID { return }
        guard activeID != nil || monitor != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        window = nil
        onKey = nil
        pendingModifier = nil
        activeID = nil
        HotKeyCenter.shared.resume()
    }

    /// 録音に使ったイベントなら true（アプリには渡さない）。
    fileprivate func consume(_ event: NSEvent) -> Bool {
        // 録音を始めたウィンドウ以外の入力はそのまま通す
        guard let window, event.window === window else { return false }
        // Work Keying 自身が送った合成キー（⌘ 空打ちの英数/かな・送出したショートカット）は記録しない
        if let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == KeySender.syntheticMark { return true }
        if event.type == .flagsChanged {
            handleFlags(event)
            return true
        }
        pendingModifier = nil
        if event.keyCode == 0x35, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad]).isEmpty {
            cancel() // Esc で取り消し
            return true
        }
        finish(KeyCombo(keyCode: UInt32(event.keyCode), modifiers: KeySender.carbonModifiers(from: event.modifierFlags)))
        return true
    }

    private func finish(_ combo: KeyCombo) {
        let handler = onKey
        cancel()
        handler?(combo)
    }

    /// 送出用: 修飾キーを1つだけ押して離したら、その修飾キー単体を記録する。
    private func handleFlags(_ event: NSEvent) {
        guard mode == .send else { return }
        let code = UInt32(event.keyCode)
        guard KeyCode.modifierKeys.contains(code) else { return }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control, .function])
        if let p = pendingModifier, p == code, !isDown(code, flags) {
            finish(KeyCombo(keyCode: code))
        } else if isDown(code, flags), flags.subtracting(Self.flag(for: code)).isEmpty {
            pendingModifier = code
        } else {
            pendingModifier = nil
        }
    }

    static func flag(for code: UInt32) -> NSEvent.ModifierFlags {
        switch code {
        case KeyCode.fn: return .function
        case KeyCode.leftCommand, KeyCode.rightCommand: return .command
        case KeyCode.control, KeyCode.rightControl: return .control
        case KeyCode.leftShift, KeyCode.rightShift: return .shift
        case KeyCode.leftOption, KeyCode.rightOption: return .option
        default: return []
        }
    }

    private func isDown(_ code: UInt32, _ flags: NSEvent.ModifierFlags) -> Bool {
        let f = Self.flag(for: code)
        return !f.isEmpty && flags.contains(f)
    }
}

/// クリックしてからキーを押すと、その組み合わせを記録するボタン（システム設定のショートカット欄と同じ操作感）。
///
/// - trigger: グローバルショートカットのトリガー。修飾キー単体は記録しない。⌘V は記録しない
/// - send: 送出するキー。Fn・右⌥ など修飾キー単体も記録できる（押して離すと記録）。⌘V は記録しない
struct ShortcutRecorder: View {
    enum Mode { case trigger, send }

    @Binding var combo: KeyCombo
    var mode: Mode = .trigger
    /// 記録できなかったときの理由（nil で消す）
    var onMessage: ((String?) -> Void)? = nil
    @ObservedObject private var recorder = KeyRecorder.shared
    @StateObject private var _id = Box<UUID>(UUID())
    private var id: UUID { _id.value }

    var body: some View {
        let recording = recorder.isRecording(id)
        Button {
            if recording {
                recorder.cancel(id: id)
            } else {
                let binding = $combo
                let mode = mode
                let onMessage = onMessage
                recorder.start(id: id, mode: mode) { new in
                    Self.accept(new, mode: mode, into: binding, onMessage: onMessage)
                }
            }
        } label: {
            Group {
                if recording {
                    Text("キーを押してください…")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.accentColor)
                } else {
                    KeyCaps(combo: combo, size: 11)
                }
            }
                .frame(minWidth: 96)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(recording ? AnyShapeStyle(.background.opacity(0.9)) : AnyShapeStyle(Color.primary.opacity(0.04)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(recording ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: recording ? 1.5 : 0.5)
                )
        }
        .buttonStyle(.plain)
        .help(mode == .trigger ? "クリックしてトリガーのキーを押す" : "クリックして送るキーを押す（Fn など修飾キー単体は押して離す）")
        .onDisappear { recorder.cancel(id: id) }
    }

    private static func accept(_ new: KeyCombo, mode: Mode, into binding: Binding<KeyCombo>, onMessage: ((String?) -> Void)?) {
        let rejection = mode == .trigger ? ShortcutValidator.triggerRejection(new) : ShortcutValidator.sendRejection(new)
        if let rejection {
            NSSound.beep()
            if let onMessage { onMessage(rejection) } else { Toast.show(rejection, symbol: "exclamationmark.triangle.fill") }
            return
        }
        onMessage?(nil)
        binding.wrappedValue = new
    }
}


extension View {
    /// 設定画面の注記（小さい灰色の文字・左揃え）
    func footnote() -> some View {
        font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
