import Foundation

/// クリップボード履歴の並びと上限を管理する値型。
///
/// 並び順: ピン留め（新しい順）→ 通常（新しい順）。
/// 上限を超えたら、ピン留めでない古い項目から捨てる。
public struct ClipboardHistory: Codable, Equatable, Sendable {
    public private(set) var items: [ClipboardItem]
    public var limit: Int

    public init(items: [ClipboardItem] = [], limit: Int = 300) {
        self.items = items
        self.limit = max(1, limit)
        normalize()
    }

    /// 追加する。同じ内容が既にあれば、その項目を先頭へ移す（ピン状態は引き継ぐ）。
    /// 捨てられた項目を返す（画像ファイル削除用）。
    @discardableResult
    public mutating func add(_ item: ClipboardItem) -> [ClipboardItem] {
        var newItem = item
        var dropped: [ClipboardItem] = []
        if let idx = items.firstIndex(where: { $0.contentHash == item.contentHash }) {
            let old = items.remove(at: idx)
            newItem.pinned = old.pinned
            newItem.id = old.id
            // 画像は既存ファイルを使い回し、新しいファイルは捨てる。
            if item.imageFileName != nil, item.imageFileName != old.imageFileName {
                dropped.append(item)
                newItem.imageFileName = old.imageFileName
            }
        }
        items.insert(newItem, at: 0)
        dropped += normalize()
        return dropped
    }

    /// 上限を変えて、溢れた（ピン以外の古い）項目を返す。
    @discardableResult
    public mutating func setLimit(_ newLimit: Int) -> [ClipboardItem] {
        limit = max(1, newLimit)
        return normalize()
    }

    /// 既存項目を「今使った」扱いで先頭へ移す。上限から外れた項目を返す（画像ファイル削除用）。
    @discardableResult
    public mutating func touch(id: UUID, now: Date = Date()) -> [ClipboardItem] {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return [] }
        var item = items.remove(at: idx)
        item.createdAt = now
        items.insert(item, at: 0)
        return normalize()
    }

    /// ピン留めを切り替える。ピン留めが上限を超えているときは、ピンを外した項目や押し出された通常の項目が
    /// 上限から外れることがある。外れた項目を返す（画像ファイル削除用）。
    @discardableResult
    public mutating func togglePin(id: UUID) -> [ClipboardItem] {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return [] }
        items[idx].pinned.toggle()
        return normalize()
    }

    @discardableResult
    public mutating func remove(id: UUID) -> ClipboardItem? {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
        return items.remove(at: idx)
    }

    /// ピン留め以外を消す。消した項目を返す。
    @discardableResult
    public mutating func clearUnpinned() -> [ClipboardItem] {
        let removed = items.filter { !$0.pinned }
        items.removeAll { !$0.pinned }
        return removed
    }

    @discardableResult
    private mutating func normalize() -> [ClipboardItem] {
        let pinned = items.filter(\.pinned).sorted { $0.createdAt > $1.createdAt }
        var unpinned = items.filter { !$0.pinned }.sorted { $0.createdAt > $1.createdAt }
        var dropped: [ClipboardItem] = []
        let room = max(0, limit - pinned.count)
        if unpinned.count > room {
            dropped = Array(unpinned[room...])
            unpinned = Array(unpinned[..<room])
        }
        items = pinned + unpinned
        return dropped
    }
}
