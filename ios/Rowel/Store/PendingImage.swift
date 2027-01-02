import Foundation
import ImageIO
import UIKit

/// 还没发出去的一张图：base64 直接塞进 `session/prompt` 的 content，不需要先上传。
///
/// `base64` 与 56pt 缩略图在选中图片时后台算一次并缓存：输入区每次重绘不再
/// `UIImage(data:)`，发送时也不在主线程给整张图做 base64。
struct PendingImage: Identifiable, Equatable {
    /// D1 §7.4 单文件上限：10 MiB。
    static let maxBytes = 10 * 1024 * 1024
    /// D1 §7.4 每条消息的附件上限：4 个。
    static let maxCount = 4

    /// 选中图片后的预检结果：可发送，或一句给人看的原因。
    enum PreflightResult {
        case ready(PendingImage)
        case rejected(String)
    }

    let id: UUID
    let data: Data
    let mediaType: String
    let name: String?
    let base64: String
    let thumbnail: UIImage?

    /// 默认值保留给只拿得到原图的调用方；正常路径走 `prepared`（后台算好两项缓存）。
    init(id: UUID = UUID(), data: Data, mediaType: String, name: String?,
         base64: String? = nil, thumbnail: UIImage? = nil) {
        self.id = id
        self.data = data
        self.mediaType = mediaType
        self.name = name
        self.base64 = base64 ?? data.base64EncodedString()
        self.thumbnail = thumbnail
    }

    /// 选中图片后的准备：只在后台调用一次，产出上行 base64 与显示用缩略图。
    static func prepared(data: Data, mediaType: String, name: String?, pixelSide: CGFloat) -> PendingImage {
        PendingImage(
            data: data,
            mediaType: mediaType,
            name: name,
            base64: data.base64EncodedString(),
            thumbnail: makeThumbnail(from: data, pixelSide: pixelSide)
        )
    }

    /// 按魔数识别 D1 §7.4 允许的四种格式，不信任扩展名与 Content-Type。
    static func mediaType(for data: Data) -> String? {
        let header = [UInt8](data.prefix(12))
        if header.count >= 3, header[0] == 0xFF, header[1] == 0xD8, header[2] == 0xFF {
            return "image/jpeg"
        }
        if header.count >= 8, header[0] == 0x89, header[1] == 0x50, header[2] == 0x4E, header[3] == 0x47,
           header[4] == 0x0D, header[5] == 0x0A, header[6] == 0x1A, header[7] == 0x0A {
            return "image/png"
        }
        if header.count >= 6, header[0] == 0x47, header[1] == 0x49, header[2] == 0x46,
           header[3] == 0x38, header[4] == 0x37 || header[4] == 0x39, header[5] == 0x61 {
            return "image/gif"
        }
        if header.count >= 12, header[0] == 0x52, header[1] == 0x49, header[2] == 0x46, header[3] == 0x46,
           header[8] == 0x57, header[9] == 0x45, header[10] == 0x42, header[11] == 0x50 {
            return "image/webp"
        }
        return nil
    }

    /// 选中图片后的预检与准备：只接受 D1 §7.4 的格式与大小；HEIC/HEIF 等
    /// 系统可解码但服务端不收的格式转成 JPEG，再按同一规则复查。
    /// 只应在后台调用一次：产出上行 base64 与显示用缩略图。
    static func preflight(data rawData: Data, pixelSide: CGFloat) -> PreflightResult {
        guard !rawData.isEmpty else { return .rejected("图片内容为空") }
        guard rawData.count <= maxBytes else { return .rejected("单张图片不能超过 10 MiB") }
        var data = rawData
        var mediaType = Self.mediaType(for: data)
        if mediaType == nil {
            guard let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.85),
                  let jpegType = Self.mediaType(for: jpeg) else {
                return .rejected("仅支持 JPEG、PNG、GIF、WebP 图片")
            }
            data = jpeg
            mediaType = jpegType
        }
        guard let mediaType else { return .rejected("仅支持 JPEG、PNG、GIF、WebP 图片") }
        guard data.count <= maxBytes else { return .rejected("单张图片不能超过 10 MiB") }
        return .ready(prepared(
            data: data,
            mediaType: mediaType,
            name: "image." + fileExtension(for: mediaType),
            pixelSide: pixelSide
        ))
    }

    private static func fileExtension(for mediaType: String) -> String {
        switch mediaType {
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        default: return "jpg"
        }
    }

    static func == (lhs: PendingImage, rhs: PendingImage) -> Bool { lhs.id == rhs.id }

    /// ImageIO 在解码时直接降采样，不把整张原图解成位图。
    private static func makeThumbnail(from data: Data, pixelSide: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(pixelSide.rounded())),
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
