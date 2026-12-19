import XCTest
import AppKit
import ScreenCaptureKit
@testable import Zoomies

final class ScreenshotServiceCoreLogicTests: XCTestCase {
    func testShouldSuppressCaptureFailureAlertForUserDeclinedPermission() {
        let error = NSError(domain: SCStreamErrorDomain,
                            code: Int(SCStreamError.userDeclined.rawValue),
                            userInfo: nil)

        XCTAssertTrue(ScreenshotServiceCoreLogic.shouldSuppressCaptureFailureAlert(error))
    }

    func testShouldNotSuppressCaptureFailureAlertForOtherErrors() {
        let screenCaptureKitError = NSError(domain: SCStreamErrorDomain,
                                            code: Int(SCStreamError.failedToStart.rawValue),
                                            userInfo: nil)
        let appError = NSError(domain: "ScreenshotService",
                               code: -5,
                               userInfo: nil)

        XCTAssertFalse(ScreenshotServiceCoreLogic.shouldSuppressCaptureFailureAlert(screenCaptureKitError))
        XCTAssertFalse(ScreenshotServiceCoreLogic.shouldSuppressCaptureFailureAlert(appError))
    }

    private func exactPixelImage(pixelsWide: Int, pixelsHigh: Int, pointSize: NSSize? = nil) throws -> NSImage {
        let rep = try XCTUnwrap(ImageSafety.makeBitmapRep(pixelsWide: pixelsWide, pixelsHigh: pixelsHigh))
        let size = pointSize ?? NSSize(width: CGFloat(pixelsWide), height: CGFloat(pixelsHigh))
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    func testResizedImageIfNeededKeepsSmallImage() throws {
        let image = try exactPixelImage(pixelsWide: 80, pixelsHigh: 40)
        let resized = ScreenshotServiceCoreLogic.resizedImageIfNeeded(image, maxWidth: 100)
        XCTAssertTrue(resized === image, "Images already <= maxWidth pixels must not be upscaled or re-rendered")
        XCTAssertEqual(resized.size.width, 80, accuracy: 0.01)
        XCTAssertEqual(resized.size.height, 40, accuracy: 0.01)
    }

    func testResizedImageIfNeededGuardsAgainstUpscalingEvenWhenLogicalSizeExceedsMaxWidth() throws {
        let image = try exactPixelImage(pixelsWide: 80, pixelsHigh: 40, pointSize: NSSize(width: 200, height: 100))
        let resized = ScreenshotServiceCoreLogic.resizedImageIfNeeded(image, maxWidth: 100)
        XCTAssertTrue(resized === image, "Pixel width 80 <= 100 must not upscale even if logical width > 100")
    }

    func testResizedImageIfNeededScalesDownLargeImageToExactPixels() throws {
        let image = try exactPixelImage(pixelsWide: 400, pixelsHigh: 200)
        let resized = ScreenshotServiceCoreLogic.resizedImageIfNeeded(image, maxWidth: 100)
        XCTAssertEqual(resized.size.width, 100, accuracy: 0.01)
        XCTAssertEqual(resized.size.height, 50, accuracy: 0.01)
        let rep = try XCTUnwrap(resized.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        XCTAssertEqual(rep.pixelsWide, 100, "Must downsample eagerly to exact maxWidth pixels, not 2x on Retina")
        XCTAssertEqual(rep.pixelsHigh, 50)
    }

    func testResizedImageIfNeededDownsamplesRetinaImageByPixelWidth() throws {
        // 2x Retina image: 200x100 pixels with 100x50 logical size, maxWidth = 150.
        let image = try exactPixelImage(pixelsWide: 200, pixelsHigh: 100, pointSize: NSSize(width: 100, height: 50))
        let resized = ScreenshotServiceCoreLogic.resizedImageIfNeeded(image, maxWidth: 150)
        let rep = try XCTUnwrap(resized.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        XCTAssertEqual(rep.pixelsWide, 150)
        XCTAssertEqual(rep.pixelsHigh, 75)
        XCTAssertEqual(resized.size.width, 150, accuracy: 0.01)
        XCTAssertEqual(resized.size.height, 75, accuracy: 0.01)
    }

    func testUniqueScreenshotURLUsesFallbackNameAndSuffixes() {
        let dir = URL(fileURLWithPath: "/tmp")
        let taken = Set(["/tmp/Screenshot.png", "/tmp/Screenshot_2.png"])
        let url = ScreenshotServiceCoreLogic.uniqueScreenshotURL(in: dir, baseName: "") { taken.contains($0) }
        XCTAssertEqual(url.lastPathComponent, "Screenshot_3.png")
    }

    func testScreenCaptureRectFlipsToDisplayTopLeftCoordinates() {
        let result = ScreenshotServiceCoreLogic.screenCaptureRect(
            rectInScreenPoints: CGRect(x: 100, y: 50, width: 200, height: 100),
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scale: 2
        )

        XCTAssertEqual(result?.pointRect, CGRect(x: 100, y: 750, width: 200, height: 100))
        XCTAssertEqual(result?.pixelRect, CGRect(x: 200, y: 1500, width: 400, height: 200))
    }

    func testScreenCaptureRectAccountsForSecondaryDisplayOrigin() {
        let result = ScreenshotServiceCoreLogic.screenCaptureRect(
            rectInScreenPoints: CGRect(x: 1500, y: 50, width: 200, height: 100),
            screenFrame: CGRect(x: 1440, y: 0, width: 1280, height: 800),
            scale: 2
        )

        XCTAssertEqual(result?.pointRect, CGRect(x: 60, y: 650, width: 200, height: 100))
        XCTAssertEqual(result?.pixelRect, CGRect(x: 120, y: 1300, width: 400, height: 200))
    }

    func testScreenCaptureRectClampsSelectionToDisplayBounds() {
        let result = ScreenshotServiceCoreLogic.screenCaptureRect(
            rectInScreenPoints: CGRect(x: -20, y: -20, width: 100, height: 100),
            screenFrame: CGRect(x: 0, y: 0, width: 80, height: 80),
            scale: 2
        )

        XCTAssertEqual(result?.pointRect, CGRect(x: 0, y: 0, width: 80, height: 80))
        XCTAssertEqual(result?.pixelRect, CGRect(x: 0, y: 0, width: 160, height: 160))
    }

    func testScreenCaptureRectReturnsNilWhenSelectionFallsOutsideDisplay() {
        let result = ScreenshotServiceCoreLogic.screenCaptureRect(
            rectInScreenPoints: CGRect(x: 500, y: 500, width: 50, height: 50),
            screenFrame: CGRect(x: 0, y: 0, width: 80, height: 80),
            scale: 2
        )

        XCTAssertNil(result)
    }
}
