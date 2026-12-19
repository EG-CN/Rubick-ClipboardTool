import AppKit
import XCTest
@testable import ClipboardTool

/// WP12.1 StitchEngine 双向化：向上负偏移 / 吸底锚区镜像 / 方向锁回归 / 对齐失败
final class StitchBidirectionalTests: XCTestCase {

    /// 每行单一灰度的条纹图，row 从顶部数；shift 模拟内容位移（正=下滚后的画面，负=上滚后的画面）
    private func makeStriped(shift: Int, height: Int = 300) -> CGImage {
        let w = 100
        let ctx = CGContext(data: nil, width: w, height: height, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for row in 0..<height {
            let v = UInt8(truncatingIfNeeded: (row + shift) * 2)
            ctx.setFillColor(CGColor(gray: CGFloat(v) / 255.0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: CGFloat(height - 1 - row), width: CGFloat(w), height: 1))
        }
        return ctx.makeImage()!
    }

    /// 纯色图（gray=奇数时与条纹偶灰永不重合，用于对齐必败用例）
    private func makeSolid(gray: UInt8, height: Int = 300) -> CGImage {
        let w = 100
        let ctx = CGContext(data: nil, width: w, height: height, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: CGFloat(gray) / 255.0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(height)))
        return ctx.makeImage()!
    }

    func testUpScrollReturnsNegative() {
        // 向上滚 37 行 = 内容下移：next[r] == prev[r - 37] → 应返回 -37
        let prev = StitchEngine.Sampler(image: makeStriped(shift: 0))!
        let next = StitchEngine.Sampler(image: makeStriped(shift: -37))!
        XCTAssertEqual(StitchEngine.scrollOffset(prev: prev, next: next, maxSearch: 100, direction: .up), -37)
    }

    func testUpScrollZeroWhenIdentical() {
        let prev = StitchEngine.Sampler(image: makeStriped(shift: 0))!
        let next = StitchEngine.Sampler(image: makeStriped(shift: 0))!
        XCTAssertEqual(StitchEngine.scrollOffset(prev: prev, next: next, maxSearch: 100, direction: .up), 0)
    }

    func testUpScrollAnchorSkipsBottomStickyFooter() {
        // 底部 40 行吸底条内容随滚动"不变"，锚行应避开底部（吸顶逻辑镜像）仍对齐
        func withBottomFooter(_ base: CGImage) -> CGImage {
            let ctx = CGContext(data: nil, width: 100, height: 300, bitsPerComponent: 8, bytesPerRow: 100 * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(base, in: CGRect(x: 0, y: 0, width: 100, height: 300))
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 40))   // 底部 40 行（CG 下部）
            return ctx.makeImage()!
        }
        let prev = StitchEngine.Sampler(image: withBottomFooter(makeStriped(shift: 0)))!
        let next = StitchEngine.Sampler(image: withBottomFooter(makeStriped(shift: -45)))!
        XCTAssertEqual(StitchEngine.scrollOffset(prev: prev, next: next, maxSearch: 100, direction: .up), -45)
    }

    func testDownScrollStillPositive() {
        // 方向锁回归：默认 .down 保持正向搜索（WP12.1 之前行为不变）
        let prev = StitchEngine.Sampler(image: makeStriped(shift: 0))!
        let next = StitchEngine.Sampler(image: makeStriped(shift: 37))!
        XCTAssertEqual(StitchEngine.scrollOffset(prev: prev, next: next, maxSearch: 100), 37)
    }

    func testNoAlignmentReturnsNil() {
        // next 为奇数灰度纯色，prev 条纹全偶灰 → 任何 s 都对不上 → nil
        let prev = StitchEngine.Sampler(image: makeStriped(shift: 0))!
        let next = StitchEngine.Sampler(image: makeSolid(gray: 129))!
        XCTAssertNil(StitchEngine.scrollOffset(prev: prev, next: next, maxSearch: 100))
        XCTAssertNil(StitchEngine.scrollOffset(prev: prev, next: next, maxSearch: 100, direction: .up))
    }

    func testSmallManualShiftIsNotMistakenForNoMovement() {
        // 触控板每次只滚几像素；大幅截图里「变化行不足 5%」不等于没滚动。
        let prev = StitchEngine.Sampler(image: makeStriped(shift: 0, height: 1200))!
        let next = StitchEngine.Sampler(image: makeStriped(shift: 8, height: 1200))!
        XCTAssertEqual(StitchEngine.scrollOffset(prev: prev, next: next, maxSearch: 100), 8)
    }

    func testManualOffsetUsesWheelLedgerOnlyWhenVisualAlignmentFails() {
        XCTAssertEqual(LongScreenshot.resolveManualOffset(visual: 12, expected: 30), 12,
                       "视觉对齐成功时以画面为准")
        XCTAssertEqual(LongScreenshot.resolveManualOffset(visual: 0, expected: 30), 0,
                       "视觉确认画面未动时不能按滚轮账本硬追加")
        XCTAssertEqual(LongScreenshot.resolveManualOffset(visual: nil, expected: 30), 30,
                       "亚像素滚动导致视觉对齐失败时，手动模式靠账本继续推进")
        XCTAssertNil(LongScreenshot.resolveManualOffset(visual: nil, expected: 0))
        XCTAssertNil(LongScreenshot.resolveManualOffset(visual: nil, expected: nil))
    }

    func testUpAndDownAreMirrorImages() {
        // 同一位移：up 视角返回 -20；交换 prev/next 后 down 视角返回 +20
        let a = StitchEngine.Sampler(image: makeStriped(shift: 0))!
        let b = StitchEngine.Sampler(image: makeStriped(shift: -20))!
        XCTAssertEqual(StitchEngine.scrollOffset(prev: a, next: b, maxSearch: 100, direction: .up), -20)
        XCTAssertEqual(StitchEngine.scrollOffset(prev: b, next: a, maxSearch: 100), 20)
    }

    /// 真实窗口的大吸顶栏（标题栏+标签栏）比旧锚带(40..70)更高：
    /// 固定栏会一直“匹配到 0”，但如果拿它当锚点，页面滚动就永远检测不到。
    func testAlignmentFindsScrollBelowLargeFixedHeader() {
        func withFixedHeader(_ base: CGImage, height: Int = 120) -> CGImage {
            let w = base.width, h = base.height
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: h - height, width: w, height: height))
            return ctx.makeImage()!
        }
        let downPrev = StitchEngine.Sampler(image: withFixedHeader(makeStriped(shift: 0)))!
        let downNext = StitchEngine.Sampler(image: withFixedHeader(makeStriped(shift: 45)))!
        XCTAssertEqual(StitchEngine.scrollOffset(prev: downPrev, next: downNext, maxSearch: 100), 45,
                       "固定标题栏下的内容滚动应被识别")

        let upPrev = StitchEngine.Sampler(image: withFixedHeader(makeStriped(shift: 0)))!
        let upNext = StitchEngine.Sampler(image: withFixedHeader(makeStriped(shift: -45)))!
        XCTAssertEqual(StitchEngine.scrollOffset(prev: upPrev, next: upNext, maxSearch: 100, direction: .up), -45,
                       "向上回滚经过固定标题栏也应正确对齐")
    }
}
