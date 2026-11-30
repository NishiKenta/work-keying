import Foundation
@testable import WorkKeyingCore

/// テスト用のクリップボード。読み取りの途中で別のコピーを起こせる。
///
/// 最悪のケースを再現するため、古い世代のハンドルからも「今の」中身が読めてしまう作りにしてある
/// （本物の NSPasteboardItem は世代が変わると読めなくなるが、それに頼らず世代確認で防げることを確かめる）。
final class FakePasteboard: PasteboardAccess {
    var changeCount = 0
    var items: [[String: Data]] = []
    /// data を読んだ回数。n 回目の読み取り時に onRead を呼ぶ。
    var reads = 0
    var onRead: ((FakePasteboard, Int) -> Void)?
    var failWrites = false
    /// NSPasteboard と同じく、失敗しても先に全消去される
    var clearBeforeFailing = true
    /// 読んだ型（機密の本文が読まれていないことを確かめる）
    var readTypes: [String] = []
    /// 遅延提供などで読めない型
    var unreadableTypes: Set<String> = []
    /// replace を呼んだ回数（書き戻しをしていないことを確かめる）
    var replaceCount = 0
    /// 書き込み直後に呼ぶ（直後に別のコピーが来る状況を作る）
    var onReplace: ((FakePasteboard) -> Void)?

    func currentItems() -> [PasteboardItemAccess] {
        items.indices.map { FakeItem(pb: self, index: $0) }
    }

    /// 本番（NSPasteboard）と同じく、全消去で得た世代を自分の世代として返す。
    /// 書き込み直後に onReplace で別のコピーが来ても、返り値は自分の世代のまま。
    func replace(with newItems: [[String: Data]], ifChangeCount expected: Int) -> ReplaceResult {
        guard changeCount == expected else { return .changed }
        replaceCount += 1
        defer { onReplace?(self) }
        items = []
        changeCount += 1 // clearContents
        let gen = changeCount
        if failWrites {
            if !clearBeforeFailing { changeCount -= 1 }
            return .failed
        }
        items = newItems
        return .written(changeCount: gen)
    }

    /// 外部アプリのコピーを模す
    func externalCopy(_ newItems: [[String: Data]]) {
        items = newItems
        changeCount += 1
    }

    static func text(_ s: String, extra: [String: Data] = [:]) -> [[String: Data]] {
        var item: [String: Data] = [PasteboardType.utf8Text: Data(s.utf8)]
        item.merge(extra) { a, _ in a }
        return [item]
    }

    var textReads: Int { readTypes.filter { $0 == PasteboardType.utf8Text }.count }
}

final class FakeItem: PasteboardItemAccess {
    unowned let pb: FakePasteboard
    let index: Int
    init(pb: FakePasteboard, index: Int) {
        self.pb = pb
        self.index = index
    }

    var types: [String] { pb.items.indices.contains(index) ? pb.items[index].keys.sorted() : [] }

    func data(forType type: String) -> Data? {
        pb.reads += 1
        pb.readTypes.append(type)
        pb.onRead?(pb, pb.reads)
        if pb.unreadableTypes.contains(type) { return nil }
        return pb.items.indices.contains(index) ? pb.items[index][type] : nil
    }
}

let opts = CaptureOptions(excludedBundleIDs: Set(ClipboardFilter.defaultExcludedBundleIDs))
let concealed: [String: Data] = [ClipboardFilter.concealedType: Data()]
let noHints = SourceHints(frontmost: nil)
let defaultExcluded = Set(ClipboardFilter.defaultExcludedBundleIDs)

func fileMode(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int ?? -1) & 0o777
}

func tempDir(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
}
