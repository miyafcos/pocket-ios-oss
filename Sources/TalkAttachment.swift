import UIKit

/// The reduction a picked photo goes through before upload: the web app's
/// rule (app.js IMAGE_ATTACH_*), so the phone and the browser send the same
/// thing. The server takes a JSON body of 6 MB, base64 included, which is
/// about 4.5 MB of picture; a full-size phone photo came back 413 on
/// 2026-09-15 when nothing was reduced.
enum TalkAttachment {
    static let maxDimension: CGFloat = 2000
    static let quality: CGFloat = 0.85
    static let maxBytes = 4 * 1024 * 1024

    static func reducedSize(_ size: CGSize) -> CGSize? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxDimension / max(size.width, size.height))
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    /// JPEG data no wider or taller than `maxDimension`, or nil when even the
    /// reduced picture is over the byte limit.
    static func jpeg(_ image: UIImage) -> Data? {
        guard let size = reducedSize(image.size) else { return nil }
        let scaled: UIImage
        if size != image.size || image.scale != 1 {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1 // pixels, not points: the picker image carries its own scale
            scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
        } else {
            scaled = image
        }
        guard let data = scaled.jpegData(compressionQuality: quality), data.count <= maxBytes else { return nil }
        return data
    }
}
