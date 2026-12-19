import AppKit
import Foundation
import ScreenCaptureKit

struct ScreenCaptureRect {
    let pointRect: CGRect
    let pixelRect: CGRect
}

enum ScreenshotServiceCoreLogic {
    static func shouldSuppressCaptureFailureAlert(_ error: NSError) -> Bool {
        error.domain == SCStreamErrorDomain && error.code == Int(SCStreamError.userDeclined.rawValue)
    }

    static func resizedImageIfNeeded(_ image: NSImage, maxWidth: Int) -> NSImage {
        guard maxWidth > 0 else { return image }

        let nativePixelSize = pixelSize(of: image)
        guard nativePixelSize.width > CGFloat(maxWidth),
              nativePixelSize.width > 0,
              nativePixelSize.height > 0 else {
            return image
        }

        let scale = CGFloat(maxWidth) / nativePixelSize.width
        let targetWidth = maxWidth
        let targetHeight = max(1, Int((nativePixelSize.height * scale).rounded()))
        guard let rep = ImageSafety.makeBitmapRep(pixelsWide: targetWidth, pixelsHigh: targetHeight),
              let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return image
        }

        let targetSize = NSSize(width: CGFloat(targetWidth), height: CGFloat(targetHeight))
        rep.size = targetSize

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: targetSize),
                   from: .zero,
                   operation: .copy,
                   fraction: 1.0)

        let resized = NSImage(size: targetSize)
        resized.addRepresentation(rep)
        return resized
    }

    private static func pixelSize(of image: NSImage) -> NSSize {
        if let largestBitmap = image.representations
            .compactMap({ $0 as? NSBitmapImageRep })
            .max(by: { lhs, rhs in
                (ImageSafety.pixelCount(width: lhs.pixelsWide, height: lhs.pixelsHigh) ?? 0)
                    < (ImageSafety.pixelCount(width: rhs.pixelsWide, height: rhs.pixelsHigh) ?? 0)
            }),
           largestBitmap.pixelsWide > 0,
           largestBitmap.pixelsHigh > 0 {
            return NSSize(width: CGFloat(largestBitmap.pixelsWide), height: CGFloat(largestBitmap.pixelsHigh))
        }

        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           cgImage.width > 0,
           cgImage.height > 0 {
            return NSSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        }

        return image.size
    }

    static func uniqueScreenshotURL(in directory: URL, baseName: String, fileExists: (String) -> Bool) -> URL {
        let name = baseName.isEmpty ? "Screenshot" : baseName
        return UniqueFileURLLogic.uniqueURL(
            forProposedName: "\(name).png",
            in: directory,
            fileExists: fileExists
        )
    }

    static func screenCaptureRect(rectInScreenPoints rect: CGRect,
                                  screenFrame: CGRect,
                                  scale: CGFloat) -> ScreenCaptureRect? {
        guard scale > 0 else {
            return nil
        }

        let localRectPoints = CGRect(
            x: rect.origin.x - screenFrame.origin.x,
            y: rect.origin.y - screenFrame.origin.y,
            width: rect.width,
            height: rect.height
        )

        let pointBounds = CGRect(origin: .zero, size: screenFrame.size)
        let flippedY = pointBounds.height - (localRectPoints.origin.y + localRectPoints.height)
        let sourceRect = CGRect(x: localRectPoints.origin.x,
                                y: flippedY,
                                width: localRectPoints.width,
                                height: localRectPoints.height)
        let clampedPointRect = sourceRect.integral.intersection(pointBounds)
        guard clampedPointRect.width >= 1, clampedPointRect.height >= 1 else {
            return nil
        }

        let pixelRect = CGRect(x: clampedPointRect.origin.x * scale,
                               y: clampedPointRect.origin.y * scale,
                               width: clampedPointRect.width * scale,
                               height: clampedPointRect.height * scale).integral
        guard pixelRect.width >= 1, pixelRect.height >= 1 else {
            return nil
        }

        return ScreenCaptureRect(pointRect: clampedPointRect, pixelRect: pixelRect)
    }
}
