import AppKit
import XCTest
@testable import ClipboardTool

final class MosaicTests: XCTestCase {
    private let width = 200
    private let frameHeight = 30
    private let stickyTop = 5
    private let stickyBottom = 2

    private func makeFrame(body: NSColor, header: NSColor = .red, footer: NSColor = .green) -> CGImage {
        let w = width, h = frameHeight
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(body.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(header.cgColor)
        ctx.fill(CGRect(x: 0, y: h - stickyTop, width: w, height: stickyTop))
        ctx.setFillColor(footer.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: stickyBottom))
        return ctx.makeImage()!
    }

    private func color(_ image: CGImage, y: Int) -> NSColor {
        NSBitmapImageRep(cgImage: image).colorAt(x: width / 2, y: y) ?? .black
    }

    func testDownScrollStoresNewBodyStripAndKeepsHeaderOnce() {
        var mosaic = LongShotMosaic(width: width, stickyTop: stickyTop, stickyBottom: stickyBottom)
        mosaic.addFrame(image: makeFrame(body: .blue), position: 0)
        mosaic.addFrame(image: makeFrame(body: .cyan), position: 10)

        XCTAssertEqual(mosaic.totalHeight, 40, "30px 帧向下扩展 10px")
        guard let out = mosaic.compose() else { return XCTFail("拼接失败") }
        XCTAssertEqual(out.height, 40)
        XCTAssertGreaterThan(color(out, y: 1).redComponent, 0.8, "顶部固定栏只保留一次")
        XCTAssertGreaterThan(color(out, y: 8).blueComponent, 0.8, "原帧正文")
        XCTAssertGreaterThan(color(out, y: 33).blueComponent, 0.8, "新帧正文")
        XCTAssertLessThan(color(out, y: 33).redComponent, 0.2)
        XCTAssertGreaterThan(color(out, y: 38).greenComponent, 0.8, "底部固定栏取最新")
        // 拼贴中间不能再出现红色固定栏
        for y in [12, 20, 28] {
            let c = color(out, y: y)
            XCTAssertLessThan(c.redComponent, 0.2, "y=\(y) 不应出现重复的吸顶栏")
        }
    }

    func testUpScrollReplacesTopHeaderAndPrependsOnlyNewBody() {
        var mosaic = LongShotMosaic(width: width, stickyTop: stickyTop, stickyBottom: stickyBottom)
        mosaic.addFrame(image: makeFrame(body: .blue), position: 0)
        mosaic.addFrame(image: makeFrame(body: .orange), position: -10)

        XCTAssertEqual(mosaic.totalHeight, 40, "向上扩展 10px 后总高一致")
        guard let out = mosaic.compose() else { return XCTFail("拼接失败") }
        XCTAssertGreaterThan(color(out, y: 1).redComponent, 0.8, "新顶部固定栏在最上方")
        let y8 = color(out, y: 8)
        XCTAssertGreaterThan(y8.redComponent, 0.8)
        XCTAssertGreaterThan(y8.greenComponent, 0.4, "向上滚的新正文位于顶部固定栏下")
        XCTAssertGreaterThan(color(out, y: 20).blueComponent, 0.8, "旧正文仍在原位")
        XCTAssertGreaterThan(color(out, y: 38).greenComponent, 0.8, "底部固定栏仍保留")
    }

    func testFixedRowsDetectTopAndBottomStickyBars() {
        let a = StitchEngine.Sampler(image: makeFrame(body: .blue))!
        let b = StitchEngine.Sampler(image: makeFrame(body: .orange))!
        XCTAssertEqual(StitchEngine.fixedRows(prev: a, current: b, fromTop: true), stickyTop)
        XCTAssertEqual(StitchEngine.fixedRows(prev: a, current: b, fromTop: false), stickyBottom)
    }

    func testMosaicPreviewKeepsTopDownOrientation() {
        var mosaic = LongShotMosaic(width: width, stickyTop: stickyTop, stickyBottom: stickyBottom)
        mosaic.addFrame(image: makeFrame(body: .blue), position: 0)
        mosaic.addFrame(image: makeFrame(body: .orange), position: -10)
        guard let preview = mosaic.makePreview(width: width) else { return XCTFail("预览失败") }
        XCTAssertEqual(preview.height, 40)
        XCTAssertGreaterThan(color(preview, y: 1).redComponent, 0.8, "预览顶部应为吸顶栏")
        let topBody = color(preview, y: 8)
        XCTAssertGreaterThan(topBody.redComponent, 0.8, "向上滚的新正文应在顶部")
        XCTAssertGreaterThan(topBody.greenComponent, 0.4)
        XCTAssertGreaterThan(color(preview, y: 20).blueComponent, 0.8, "旧正文应在下方")
    }
}
