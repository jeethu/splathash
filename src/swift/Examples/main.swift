// SplatHash Swift example — encode all images in ../../assets/ and print their hashes.

import Foundation
import SplatHash

#if canImport(CoreGraphics) && canImport(ImageIO)
    import CoreGraphics
    import ImageIO

    func loadImageRGBA(path: String) -> (rgba: [UInt8], width: Int, height: Int)? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }
        let width = cgImage.width
        let height = cgImage.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (rgba, width, height)
    }

    func hexString(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    // Find assets directory.
    let searchPaths = ["../assets", "../../assets", "../../../assets", "../../../../assets"]
    var assetsDir: String?
    for p in searchPaths {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
            assetsDir = p
            break
        }
    }

    guard let assetsDir else {
        fputs("assets directory not found\n", stderr)
        exit(1)
    }

    let entries = try FileManager.default.contentsOfDirectory(atPath: assetsDir).sorted()
    for name in entries {
        let ext = (name as NSString).pathExtension.lowercased()
        guard ext == "jpg" || ext == "jpeg" || ext == "png" else { continue }
        let path = assetsDir + "/" + name
        guard let img = loadImageRGBA(path: path) else { continue }
        let hash = SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height)
        print("\(name): \(hexString(hash))")
    }

#else
    fputs("CoreGraphics/ImageIO not available on this platform\n", stderr)
    exit(1)
#endif
