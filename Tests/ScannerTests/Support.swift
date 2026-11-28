import AppKit
import CoreText
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
@testable import Scanner

/// A plain JPEG of the given pixel size.
func makeJPEG(width: Int, height: Int) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(.white)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(.black)
    context.fill(CGRect(x: width / 10, y: height / 10, width: width / 3, height: height / 20))
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return output as Data
}

/// A PDF of real (not scanned) text, one string per page, optionally with a title.
func makeTextPDF(pages: [String], title: String? = nil) -> Data {
    let output = NSMutableData()
    var info: [CFString: Any] = [:]
    if let title { info[kCGPDFContextTitle] = title }
    var box = CGRect(x: 0, y: 0, width: 595, height: 842)
    let context = CGContext(consumer: CGDataConsumer(data: output as CFMutableData)!, mediaBox: &box,
                            info as CFDictionary)!
    for text in pages {
        context.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        context.textPosition = CGPoint(x: 40, y: 780)
        CTLineDraw(line, context)
        context.endPDFPage()
    }
    context.closePDF()
    return output as Data
}

func temporaryFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ScannerTests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func letters(_ text: String?) -> String {
    (text ?? "").filter(\.isLetter)
}
