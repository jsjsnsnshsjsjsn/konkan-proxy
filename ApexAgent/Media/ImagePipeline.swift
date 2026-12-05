//
//  ImagePipeline.swift
//  ApexAgent
//
//  All image decoding goes through ImageIO with explicit thumbnailing, so a
//  48 MP photo never materialises as a full-resolution bitmap in RAM. This is
//  the difference between analysing 30 photos and being jetsam-killed at #12.
//

import Foundation
import ImageIO
import UIKit
import CoreGraphics

enum ImagePipeline {

    /// Downscales to a bounded long edge and re-encodes as JPEG.
    /// Peak memory ≈ decoded thumbnail only (≤ ~12 MB for 1568px RGBA).
    static func downscaledJPEG(url: URL,
                               maxEdge: CGFloat = 1568,
                               quality: CGFloat = 0.82) -> Data? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: quality)
    }

    /// 200px thumbnail for chat bubbles and the media strip.
    static func thumbnail(url: URL, maxEdge: CGFloat = 200) -> Data? {
        downscaledJPEG(url: url, maxEdge: maxEdge, quality: 0.6)
    }

    static func pixelSize(url: URL) -> (width: Int, height: Int)? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (width, height)
    }

    /// Splits a very tall screenshot into overlapping tiles so OCR/vision
    /// models see legible text. Returns tile JPEGs (each ≤ 1568px edge).
    static func tiles(url: URL, maxTiles: Int = 6) -> [Data] {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
              height > 2.2 * width else {
            // Not an extreme aspect ratio: a single downscale suffices.
            return [downscaledJPEG(url: url)].compactMap { $0 }
        }

        guard let full = CGImageSourceCreateImageAtIndex(source, 0, options) else { return [] }

        let tileHeight = max(1, Int(width * 1.4))
        let count = min(maxTiles, Int(ceil(height / CGFloat(tileHeight))))
        var output: [Data] = []

        for index in 0..<count {
            let originY = min(Int(height) - tileHeight, index * tileHeight)
            guard originY >= 0 else { continue }
            let rect = CGRect(x: 0, y: originY, width: Int(width), height: tileHeight)
            guard let cropped = full.cropping(to: rect) else { continue }
            let scaled = downscaled(cropped, maxEdge: 1568)
            if let data = scaled.jpegData(compressionQuality: 0.8) {
                output.append(data)
            }
        }
        return output.isEmpty ? [downscaledJPEG(url: url)].compactMap { $0 } : output
    }

    static func downscaled(_ image: CGImage, maxEdge: CGFloat) -> UIImage {
        let longEdge = CGFloat(max(image.width, image.height))
        guard longEdge > maxEdge else { return UIImage(cgImage: image) }
        let scale = maxEdge / longEdge
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
