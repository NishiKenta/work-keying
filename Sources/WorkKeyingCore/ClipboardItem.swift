import Foundation

/// クリップボード履歴の1件。
public struct ClipboardItem: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case text
        case url
        case image
    }

    public var id: UUID
    public var kind: Kind
    /// text / url のときの本文。image のときは nil。
    public var text: String?
    /// image のときの保存ファイル名（データディレクトリ/images 配下）。
    public var imageFileName: String?
    /// 画像のピクセルサイズ（表示用）。
    public var imageWidth: Int?
    public var imageHeight: Int?
    /// 重複判定用のハッシュ（text は本文、image はデータ）。
    public var contentHash: String
    public var createdAt: Date
    public var pinned: Bool
    /// コピー元アプリの Bundle ID（分かる範囲で）。
    public var sourceBundleID: String?

    public init(
        id: UUID = UUID(),
        kind: Kind,
        text: String? = nil,
        imageFileName: String? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        contentHash: String,
        createdAt: Date = Date(),
        pinned: Bool = false,
        sourceBundleID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.imageFileName = imageFileName
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.contentHash = contentHash
        self.createdAt = createdAt
        self.pinned = pinned
        self.sourceBundleID = sourceBundleID
    }

    /// 履歴に入れるテキストの上限（JSON に書いたときの大きさ）。
    /// 件数の上限（2000）× この値が、履歴 JSON の読み込み上限（DataStore.maxJSONBytes）に収まるように決めている。
    public static let maxTextJSONBytes = 128 * 1024

    /// JSON に書いたときの大きさの見積もり（実際以上になる。制御文字は \uXXXX の6文字、" \ / は2文字、それ以外は UTF-8 のまま）。
    public static func jsonEscapedLength(_ s: String) -> Int {
        var n = 0
        for b in s.utf8 {
            switch b {
            case 0..<0x20: n += 6
            case 0x22, 0x5C, 0x2F: n += 2
            default: n += 1
            }
        }
        return n
    }

    /// テキストから text / url の項目を作る。空白だけのテキストと、大きすぎるテキスト（maxTextJSONBytes 超）は nil。
    public static func fromText(_ raw: String, sourceBundleID: String? = nil, now: Date = Date()) -> ClipboardItem? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              jsonEscapedLength(raw) <= maxTextJSONBytes else { return nil }
        return ClipboardItem(
            kind: classify(raw),
            text: raw,
            contentHash: "t:" + StableHash.hex(of: Data(raw.utf8)),
            createdAt: now,
            sourceBundleID: sourceBundleID
        )
    }

    /// 1行の http(s)/ftp/mailto URL なら .url、それ以外は .text。
    public static func classify(_ raw: String) -> Kind {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.contains(where: { $0.isNewline || $0 == " " }) else { return .text }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased() else { return .text }
        switch scheme {
        case "http", "https", "ftp":
            return (url.host?.isEmpty == false) ? .url : .text
        case "mailto":
            return .url
        default:
            return .text
        }
    }

    /// 一覧に出す1行タイトル。
    public var displayTitle: String {
        switch kind {
        case .image:
            if let w = imageWidth, let h = imageHeight { return "画像 \(w)×\(h)" }
            return "画像"
        case .text, .url:
            let firstLine = (text ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isNewline)
                .first.map(String.init) ?? ""
            return firstLine.count > 200 ? String(firstLine.prefix(200)) + "…" : firstLine
        }
    }
}

/// 依存ライブラリなしで使える安定ハッシュ（FNV-1a 64bit ×2 系列）。重複判定用で暗号用途ではない。
public enum StableHash {
    public static func hex(of data: Data) -> String {
        var h1: UInt64 = 0xcbf2_9ce4_8422_2325
        var h2: UInt64 = 0x8422_2325_cbf2_9ce4
        for b in data {
            h1 ^= UInt64(b); h1 &*= 0x0000_0100_0000_01B3
            h2 = (h2 &+ UInt64(b)) &* 0x9E37_79B9_7F4A_7C15
            h2 ^= h2 >> 29
        }
        return String(format: "%016llx%016llx%08x", h1, h2, data.count)
    }
}
