import Foundation
import ImageIO
import Testing
import UIKit

@testable import Trio

@Suite("Voice meal photo") @MainActor struct VoiceMealPhotoTests {
    private func image(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    @Test("Large image: longest side 1024, decodes as JPEG", arguments: [
        (3000.0, 2000.0), (2000.0, 3000.0)
    ]) func downscales(size: (Double, Double)) throws {
        let jpeg = try #require(VoiceMealPhoto.prepare(image(width: size.0, height: size.1)))
        let props = try properties(jpeg)
        let width = try #require(props[kCGImagePropertyPixelWidth] as? Int)
        let height = try #require(props[kCGImagePropertyPixelHeight] as? Int)
        #expect(max(width, height) == 1024)
        #expect(UIImage(data: jpeg) != nil)
        #expect(jpeg.starts(with: [0xFF, 0xD8]))
    }

    @Test("Small image is not scaled up") func noUpscale() throws {
        let jpeg = try #require(VoiceMealPhoto.prepare(image(width: 300, height: 200)))
        let props = try properties(jpeg)
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 300)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 200)
    }

    /// ImageIO always writes a structural Exif block (pixel size, colour space); anything that describes the
    /// shot, the device or the time would be a leak.
    @Test("No GPS, no device/time data (TIFF and EXIF hold structural keys only) in the output") func noMetadata() throws {
        let jpeg = try #require(VoiceMealPhoto.prepare(image(width: 2000, height: 1500)))
        let props = try properties(jpeg)
        #expect(props[kCGImagePropertyGPSDictionary] == nil)
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [String: Any] ?? [:]
        let tiffStructural: Set<String> = ["XResolution", "YResolution", "ResolutionUnit", "Orientation"]
        #expect(Set(tiff.keys).isSubset(of: tiffStructural), "TIFF keys: \(tiff.keys)")
        let structural: Set<String> = [
            kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
            kCGImagePropertyExifColorSpace, kCGImagePropertyExifComponentsConfiguration,
            kCGImagePropertyExifVersion, kCGImagePropertyExifFlashPixVersion
        ].map { $0 as String }.reduce(into: []) { $0.insert($1) }
        let exif = props[kCGImagePropertyExifDictionary] as? [String: Any] ?? [:]
        #expect(Set(exif.keys).isSubset(of: structural), "unexpected EXIF keys: \(Set(exif.keys).subtracting(structural))")
    }

    /// The library path (`prepare(imageData:)`) gets the original file, metadata included.
    @Test("Library data with GPS and camera EXIF: ≤1024 px, no GPS, no camera data") func libraryDataStripped() throws {
        let cgImage = try #require(image(width: 3000, height: 2000).cgImage)
        let source = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(source, "public.jpeg" as CFString, 1, nil))
        let metadata: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 52.23, kCGImagePropertyGPSLongitude: 21.01],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Test lens"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test phone"]
        ]
        CGImageDestinationAddImage(destination, cgImage, metadata as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        #expect(try properties(source as Data)[kCGImagePropertyGPSDictionary] != nil, "fixture must carry GPS")

        let jpeg = try #require(VoiceMealPhoto.prepare(imageData: source as Data))
        let props = try properties(jpeg)
        let width = try #require(props[kCGImagePropertyPixelWidth] as? Int)
        let height = try #require(props[kCGImagePropertyPixelHeight] as? Int)
        #expect(max(width, height) <= 1024)
        #expect(props[kCGImagePropertyGPSDictionary] == nil)
        let exif = props[kCGImagePropertyExifDictionary] as? [String: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [String: Any] ?? [:]
        #expect(exif[kCGImagePropertyExifLensModel as String] == nil)
        #expect(tiff[kCGImagePropertyTIFFModel as String] == nil)
    }

    @Test("Undecodable library data gives nil") func libraryGarbage() {
        #expect(VoiceMealPhoto.prepare(imageData: Data([0x00, 0x01, 0x02])) == nil)
    }

    @Test("Image without pixels gives nil") func empty() {
        #expect(VoiceMealPhoto.prepare(UIImage()) == nil)
    }
}
