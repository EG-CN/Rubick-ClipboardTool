import AppKit
import XCTest
@testable import ClipboardTool

/// WP12.3 双向 positions 的拼接画布与 makePreview 数学（负位置、min/max 边界）
final class StitchLayoutTests: XCTestCase {

    func testDownOnlyMatchesLegacyMath() {
        // 向下单调：positions 0,120,240，frameH 300 → totalH 540；末帧贴画布底、首帧贴画布顶
        let positions = [0, 120, 240]
        XCTAssertEqual(StitchLayout.totalHeight(positions: positions, frameH: 300), 540)
        XCTAssertEqual(StitchLayout.canvasY(pos: 240, minPos: 0, totalH: 540, frameH: 300, skipTop: 0, skipBottom: 0), 0)
        XCTAssertEqual(StitchLayout.canvasY(pos: 0, minPos: 0, totalH: 540, frameH: 300, skipTop: 0, skipBottom: 0), 240)
        XCTAssertEqual(StitchLayout.canvasY(pos: 120, minPos: 0, totalH: 540, frameH: 300, skipTop: 0, skipBottom: 0), 120)
    }

    func testUpOnlyNegativePositions() {
        // 向上：positions 0,-100,-200 → minPos -200, maxPos 0 → totalH = 0 + 300 + 200 = 500
        let positions = [0, -100, -200]
        XCTAssertEqual(StitchLayout.totalHeight(positions: positions, frameH: 300), 500)
        // 基准帧（pos=0，内容最靠下）贴画布底：y = 500 - (0+200) - 300 = 0
        XCTAssertEqual(StitchLayout.canvasY(pos: 0, minPos: -200, totalH: 500, frameH: 300, skipTop: 0, skipBottom: 0), 0)
        // 最上帧（pos=-200）贴画布顶：y = 500 - 0 - 300 = 200
        XCTAssertEqual(StitchLayout.canvasY(pos: -200, minPos: -200, totalH: 500, frameH: 300, skipTop: 0, skipBottom: 0), 200)
        XCTAssertEqual(StitchLayout.canvasY(pos: -100, minPos: -200, totalH: 500, frameH: 300, skipTop: 0, skipBottom: 0), 100)
    }

    func testMixedDownThenUp() {
        // 中途换向：0,120,60 → minPos 0, maxPos 120 → totalH 420；pos=60 块顶距画布顶 60
        let positions = [0, 120, 60]
        XCTAssertEqual(StitchLayout.totalHeight(positions: positions, frameH: 300), 420)
        XCTAssertEqual(StitchLayout.canvasY(pos: 60, minPos: 0, totalH: 420, frameH: 300, skipTop: 0, skipBottom: 0), 60)
    }

    func testSkipsShrinkDrawAndShiftY() {
        // 吸顶 20（非 provider 帧）：块顶 = pos + 20，drawH = 280
        let yTop = StitchLayout.canvasY(pos: 100, minPos: 0, totalH: 400, frameH: 300, skipTop: 20, skipBottom: 0)
        XCTAssertEqual(yTop, 400 - (100 + 20) - 280)
        // 吸底 30：块顶不变，drawH = 270
        let yBottom = StitchLayout.canvasY(pos: 100, minPos: 0, totalH: 400, frameH: 300, skipTop: 0, skipBottom: 30)
        XCTAssertEqual(yBottom, 400 - 100 - 270)
    }

    func testTotalHeightBoundaries() {
        XCTAssertEqual(StitchLayout.totalHeight(positions: [], frameH: 300), 300)
        XCTAssertEqual(StitchLayout.totalHeight(positions: [0], frameH: 300), 300)
        XCTAssertEqual(StitchLayout.totalHeight(positions: [-50], frameH: 300), 300, "单帧画布即帧高（minPos=maxPos=-50）")
        XCTAssertEqual(StitchLayout.totalHeight(positions: [0, 10], frameH: 300), 310)
    }

    func testBacktrackingWithinCapturedRangeDoesNotExtendCanvas() {
        let captured = [0, 300, 600]
        XCTAssertFalse(LongScreenshot.extendsCapturedRange(200, positions: captured), "回滚已拼区域内不重拼")
        XCTAssertFalse(LongScreenshot.extendsCapturedRange(600, positions: captured))
        XCTAssertTrue(LongScreenshot.extendsCapturedRange(601, positions: captured), "向下超过已拼底部才扩展")
        XCTAssertTrue(LongScreenshot.extendsCapturedRange(-1, positions: captured), "向上超过已拼顶部才扩展")
        XCTAssertTrue(LongScreenshot.extendsCapturedRange(0, positions: []))
    }

    func testMakePreviewUpNegativePositions() {
        // makePreview 数学：positions [0,-20]、frameH 30、宽 10（scale=1）→ 输出高 50
        let w = 10, h = 30
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let img = ctx.makeImage()!
        let preview = LongScreenshot.makePreview(images: [img, img], positions: [0, -20],
                                                 stickyTop: 0, stickyBottom: 0, width: 10)
        XCTAssertEqual(preview?.width, 10)
        XCTAssertEqual(preview?.height, 50, "totalH = maxPos(0) + 30 − minPos(−20) = 50")
    }

    func testMakePreviewDownMatchesLegacyHeight() {
        // 向下回归：positions [0,15]、frameH 30 → 旧公式 lastPos + frameH = 45
        let w = 10, h = 30
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let img = ctx.makeImage()!
        let preview = LongScreenshot.makePreview(images: [img, img], positions: [0, 15],
                                                 stickyTop: 0, stickyBottom: 0, width: 10)
        XCTAssertEqual(preview?.height, 45)
    }

    func testMakePreviewPutsUpwardContentAtTop() {
        // 页面向上滚：新帧 pos=-20 是上方内容（红），初始帧 pos=0 是下方内容（蓝）
        let w = 10, h = 30
        func solid(_ color: NSColor) -> CGImage {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(color.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            return ctx.makeImage()!
        }
        let blue = solid(.blue)
        let red = solid(.red)
        let preview = LongScreenshot.makePreview(images: [blue, red], positions: [0, -20],
                                                 stickyTop: 0, stickyBottom: 0, width: 10)!
        let rep = NSBitmapImageRep(cgImage: preview)
        let top = rep.colorAt(x: 5, y: 1) ?? .black
        let bottom = rep.colorAt(x: 5, y: preview.height - 2) ?? .black
        XCTAssertGreaterThan(top.redComponent, 0.8, "向上滚的新画面应显示在预览顶部")
        XCTAssertGreaterThan(bottom.blueComponent, 0.8, "初始画面应留在预览底部")
    }

    func testFinalComposePutsUpwardContentAtTop() {
        let w = 10, h = 30
        func solid(_ color: NSColor) -> CGImage {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(color.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            return ctx.makeImage()!
        }
        let composed = LongScreenshot.compose(images: [solid(.blue), solid(.red)], positions: [0, -20],
                                              stickyTop: 0, stickyBottom: 0)!
        let rep = NSBitmapImageRep(cgImage: composed)
        XCTAssertGreaterThan((rep.colorAt(x: 5, y: 1) ?? .black).redComponent, 0.8)
        XCTAssertGreaterThan((rep.colorAt(x: 5, y: composed.height - 2) ?? .black).blueComponent, 0.8)
    }
}
