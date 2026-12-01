import SwiftUI
import WorkKeyingCore

/// テンキー配列のビジュアルマップ。ガラスのキーキャップに割り当てを書き、クリックで編集シートを開く。
/// 割り当ての判定（どのルールが動くか・状態）は Core の NumpadKeymap。
struct NumpadMapView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hotKeys: HotKeyCenter
    /// キーを押したときに開く編集シート（割り当てが無いキーは、そのキーをトリガーにした新しいルール）
    let onEdit: (ShortcutBinding) -> Void
    @StateObject private var filter = Box<NumpadKeymap.ModifierFilter>(.shift)
    @Namespace private var ns

    static let unit = CGSize(width: 96, height: 70)
    static let gap: CGFloat = 8

    var body: some View {
        let settings = model.settings
        let slots = NumpadKeymap.slots(filter: filter.value, settings: settings, snippetIDs: Set(model.snippets.map(\.id)))
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text("修飾キー").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                filterPills(settings)
                Spacer()
            }
            HStack(alignment: .top, spacing: 22) {
                grid(slots)
                legend(slots, settings: settings)
            }
        }
    }

    private func filterPills(_ settings: AppSettings) -> some View {
        GlassContainer(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(NumpadKeymap.ModifierFilter.allCases) { f in
                    let selected = filter.value == f
                    let count = NumpadKeymap.assignedCount(filter: f, settings: settings)
                    Button {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { filter.value = f }
                    } label: {
                        HStack(spacing: 5) {
                            Text(f.label).font(.system(size: 12.5, weight: selected ? .semibold : .medium, design: .monospaced))
                            if count > 0 {
                                Text("\(count)").font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .selectionGlass(selected, in: Capsule(), id: "modifier-filter", ns: ns, tint: .accentColor)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(f == .none ? "修飾キーなしのテンキー" : "\(f.label) ＋ テンキー")
                }
            }
        }
    }

    private func grid(_ slots: [NumpadKeymap.Slot]) -> some View {
        let u = Self.unit, g = Self.gap
        let width = CGFloat(NumpadKeymap.columns) * u.width + CGFloat(NumpadKeymap.columns - 1) * g
        let height = CGFloat(NumpadKeymap.rows) * u.height + CGFloat(NumpadKeymap.rows - 1) * g
        return GlassContainer(spacing: g) {
            ZStack(alignment: .topLeading) {
                ForEach(slots) { slot in
                    let k = slot.key
                    let w = CGFloat(k.columnSpan) * u.width + CGFloat(k.columnSpan - 1) * g
                    let h = CGFloat(k.rowSpan) * u.height + CGFloat(k.rowSpan - 1) * g
                    KeypadKeyCap(slot: slot, snippets: model.snippets, failed: slot.primary.map { hotKeys.failedIDs.contains($0.id) } ?? false)
                        .frame(width: w, height: h)
                        .offset(x: CGFloat(k.column) * (u.width + g), y: CGFloat(k.row) * (u.height + g))
                        .onTapGesture { edit(slot) }
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
        }
        .padding(14)
        .glassSurface(RoundedRectangle(cornerRadius: 22, style: .continuous), shadow: true)
    }

    private func legend(_ slots: [NumpadKeymap.Slot], settings: AppSettings) -> some View {
        let assigned = slots.filter { $0.state != .unassigned }
        let unlisted = NumpadKeymap.unlistedKeypadBindings(settings: settings)
        return VStack(alignment: .leading, spacing: 12) {
            Text(filter.value == .none ? "修飾キーなし" : "\(filter.value.label) ＋ テンキー")
                .font(.system(size: 13, weight: .semibold))
            if assigned.isEmpty {
                Text("このフィルタの割り当てはありません。キーをクリックすると、そのキーで新しいルールを作れます。")
                    .footnote()
            } else {
                ForEach(assigned) { slot in
                    HStack(spacing: 8) {
                        KeyCaps(combo: slot.combo, size: 10)
                        Text(slot.primary?.action.label(snippets: model.snippets, folders: model.settings.snippetFolders) ?? "")
                            .font(.system(size: 11.5)).lineLimit(1).truncationMode(.tail)
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                LegendRow(color: .accentColor, text: "有効")
                LegendRow(color: .secondary, text: "無効（スイッチ OFF）")
                LegendRow(color: .red, text: "問題があり実行しない（重複・予約・未許可の URL など）")
            }
            if filter.value == .none {
                Label("修飾キーなしのテンキーは数字入力ができなくなります（専用テンキーなら問題ありません）", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !unlisted.isEmpty {
                Text("このマップに出ないテンキーの割り当て（修飾キー2つ以上など）が \(unlisted.count) 件あります。リスト表示で確認できます。")
                    .footnote()
            }
        }
        .frame(maxWidth: 260, alignment: .leading)
    }

    private func edit(_ slot: NumpadKeymap.Slot) {
        if let b = slot.primary {
            onEdit(b)
        } else {
            // 割り当てが無いキー: そのキーをトリガーにした新しいルール（操作は編集シートで選ぶ）
            onEdit(ShortcutBinding(combo: slot.combo, action: .showPanel))
        }
    }
}

private struct LegendRow: View {
    let color: Color
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// テンキー1つのガラスのキーキャップ（キーの名前・割り当ての操作・状態）。
struct KeypadKeyCap: View {
    let slot: NumpadKeymap.Slot
    let snippets: [Snippet]
    let failed: Bool
    @StateObject private var hover = Box<Bool>(false)

    var body: some View {
        let state = failed ? NumpadKeymap.SlotState.error : slot.state
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top) {
                Text(slot.key.face)
                    .font(.system(size: slot.key.face.count > 2 ? 12 : 17, weight: .semibold, design: .monospaced))
                    .foregroundStyle(state == .unassigned ? Color.secondary : Color.primary)
                Spacer(minLength: 0)
                if state != .unassigned {
                    Circle().fill(dotColor(state)).frame(width: 7, height: 7)
                }
            }
            Spacer(minLength: 0)
            if let b = slot.primary {
                HStack(spacing: 4) {
                    Image(systemName: b.action.kind.symbol)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(b.action.kind.tint)
                    Text(b.action.shortLabel(snippets: snippets))
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(slot.key.rowSpan > 1 ? 3 : 2)
                        .multilineTextAlignment(.leading)
                }
                .opacity(state == .disabled ? 0.55 : 1)
                if slot.bindings.count > 1 {
                    Text("ほか \(slot.bindings.count - 1) 件").font(.system(size: 9)).foregroundStyle(.secondary)
                }
            } else if hover.value {
                Label("割り当てる", systemImage: "plus").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassSurface(RoundedRectangle(cornerRadius: 12, style: .continuous), interactive: true,
                      tint: state == .active ? slot.primary?.action.kind.tint : nil, shadow: false)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(state == .error ? Color.red.opacity(0.7) : Color.clear, lineWidth: 1.2)
        )
        .scaleEffect(hover.value ? 1.03 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: hover.value)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hover.value = $0 }
        .help(help)
    }

    private var help: String {
        guard let b = slot.primary else { return "\(slot.combo.displayString)：クリックして割り当てる" }
        return "\(slot.combo.displayString)：\(b.action.label(snippets: snippets))（クリックして編集）"
    }

    private func dotColor(_ s: NumpadKeymap.SlotState) -> Color {
        switch s {
        case .active: return .accentColor
        case .disabled: return .secondary
        case .error: return .red
        case .unassigned: return .clear
        }
    }
}
