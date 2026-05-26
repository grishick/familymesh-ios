import Foundation
import UIKit

/// Relay accepts `avatarDataUrl` up to ~350k chars; UserDefaults also struggles with huge strings.
enum ProfileImageCodec {
    /// Max encoded data URL length (conservative vs relay zod limit).
    static let maxDataUrlChars = 320_000
    static let maxPixelDimension: CGFloat = 512

    /// Downscale and JPEG-compress for profile upload; returns `data:image/jpeg;base64,...` or nil.
    static func jpegDataUrlFromPickerData(_ data: Data) -> String? {
        guard let image = UIImage(data: data) else { return nil }
        return jpegDataUrl(from: image)
    }

    static func jpegDataUrl(from image: UIImage) -> String? {
        let w = image.size.width
        let h = image.size.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(maxPixelDimension / w, maxPixelDimension / h, 1)
        let newSize = CGSize(width: w * scale, height: h * scale)
        UIGraphicsBeginImageContextWithOptions(newSize, false, 1)
        image.draw(in: CGRect(origin: .zero, size: newSize))
        let resized = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        let img = resized ?? image

        var q: CGFloat = 0.78
        for _ in 0 ..< 6 {
            guard let jpeg = img.jpegData(compressionQuality: q) else { return nil }
            let b64 = jpeg.base64EncodedString()
            let url = "data:image/jpeg;base64,\(b64)"
            if url.count <= maxDataUrlChars { return url }
            q -= 0.12
        }
        guard let jpeg = img.jpegData(compressionQuality: 0.35) else { return nil }
        return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }
}

enum ChatBackgroundCodec {
    static let maxDataUrlChars = 3_500_000
    static let maxPixelDimension: CGFloat = 1024

    /// Center-crop `image` to 9:16 portrait aspect ratio (minimum zoom: keeps as much of the
    /// image visible as possible while achieving the target aspect).
    static func cropTo916(_ image: UIImage) -> UIImage {
        let targetAspect: CGFloat = 9.0 / 16.0
        let w = image.size.width
        let h = image.size.height
        guard w > 0, h > 0 else { return image }
        let imageAspect = w / h
        guard abs(imageAspect - targetAspect) > 0.001 else { return image }

        let cropRect: CGRect
        if imageAspect > targetAspect {
            // Wider than 9:16 → keep full height, center-crop width
            let cropW = h * targetAspect
            cropRect = CGRect(x: (w - cropW) / 2, y: 0, width: cropW, height: h)
        } else {
            // Taller than 9:16 → keep full width, center-crop height
            let cropH = w / targetAspect
            cropRect = CGRect(x: 0, y: (h - cropH) / 2, width: w, height: cropH)
        }

        let scale = image.scale
        let scaledCrop = CGRect(
            x: cropRect.minX * scale, y: cropRect.minY * scale,
            width: cropRect.width * scale, height: cropRect.height * scale
        )
        guard let cgImage = image.cgImage?.cropping(to: scaledCrop) else { return image }
        return UIImage(cgImage: cgImage, scale: scale, orientation: image.imageOrientation)
    }

    static func jpegDataUrlFromPickerData(_ data: Data) -> String? {
        guard let raw = UIImage(data: data) else { return nil }
        return jpegDataUrl(from: cropTo916(raw))
    }

    static func jpegDataUrl(from image: UIImage) -> String? {
        let cropped = cropTo916(image)
        let w = cropped.size.width
        let h = cropped.size.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(maxPixelDimension / w, maxPixelDimension / h, 1)
        let newSize = CGSize(width: w * scale, height: h * scale)
        UIGraphicsBeginImageContextWithOptions(newSize, false, 1)
        cropped.draw(in: CGRect(origin: .zero, size: newSize))
        let resized = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        let img = resized ?? cropped

        var q: CGFloat = 0.82
        for _ in 0 ..< 7 {
            guard let jpeg = img.jpegData(compressionQuality: q) else { return nil }
            let url = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
            if url.count <= maxDataUrlChars { return url }
            q -= 0.10
        }
        guard let jpeg = img.jpegData(compressionQuality: 0.35) else { return nil }
        return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }

    static func jpegBytesFromPickerData(_ data: Data, maxBytes: Int) -> Data? {
        guard let raw = UIImage(data: data) else { return nil }
        let cropped = cropTo916(raw)
        let w = cropped.size.width
        let h = cropped.size.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(maxPixelDimension / w, maxPixelDimension / h, 1)
        let newSize = CGSize(width: w * scale, height: h * scale)
        UIGraphicsBeginImageContextWithOptions(newSize, false, 1)
        cropped.draw(in: CGRect(origin: .zero, size: newSize))
        let resized = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        let img = resized ?? cropped

        var q: CGFloat = 0.86
        for _ in 0 ..< 7 {
            guard let jpeg = img.jpegData(compressionQuality: q) else { return nil }
            if jpeg.count <= maxBytes { return jpeg }
            q -= 0.10
        }
        return img.jpegData(compressionQuality: 0.35)
    }
}
