import XCTest
import AppKit
@testable import ClipboardTool

/// T1 四项收尾：截图美化 / 涂抹打码 / 多窗口拼接 / 贴图增强。
final class T1FeatureTests: XCTestCase {

    // MARK: 工具

    private func twoTone(top: NSColor, bottom: NSColor, width: Int, height: Int) -> NSImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        top.setFill(); NSRect(x: 0, y: height / 2, width: width, height: height / 2).fill()
        bottom.setFill(); NSRect(x: 0, y: 0, width: width, height: height / 2).fill()
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        return image
    }

    /// 输出重采样到 1x 位图后按视觉坐标取色（colorAt 行 0 = 视觉顶部）。
    private func pixel(_ image: NSImage, x: CGFloat, y: CGFloat) -> NSColor {
        let size = image.size
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: max(Int(size.width), 1), pixelsHigh: max(Int(size.height), 1),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.colorAt(x: min(max(Int(x), 0), rep.pixelsWide - 1),
                           y: min(max(Int(y), 0), rep.pixelsHigh - 1)) ?? .black
    }

    private func waitUntil(timeout: TimeInterval = 2, _ predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    // MARK: 1. 截图美化

    func testBeautifyIdentityReturnsSameImage() {
        let base = twoTone(top: .red, bottom: .blue, width: 100, height: 60)
        XCTAssertTrue(BeautifyRenderer.render(base, options: BeautifyOptions()) === base)
    }

    func testBeautifyPadsBackgroundAndKeepsOrientation() {
        let base = twoTone(top: .red, bottom: .blue, width: 200, height: 100)
        let out = BeautifyRenderer.render(base, options: BeautifyOptions(cornerRadius: 0, shadow: false, background: .white))
        XCTAssertEqual(out.size.width, 256, accuracy: 0.5)
        XCTAssertEqual(out.size.height, 156, accuracy: 0.5)
        let bg = pixel(out, x: 4, y: 4)
        XCTAssertGreaterThan(min(bg.redComponent, bg.greenComponent, bg.blueComponent), 0.9)
        let top = pixel(out, x: 128, y: 40)
        XCTAssertGreaterThan(top.redComponent, 0.8, "上半应保持红色（不得上下翻转）")
        XCTAssertLessThan(top.blueComponent, 0.3)
        let bottom = pixel(out, x: 128, y: 116)
        XCTAssertGreaterThan(bottom.blueComponent, 0.8, "下半应保持蓝色")
        XCTAssertLessThan(bottom.redComponent, 0.3)
    }

    func testBeautifyCornerClipsToTransparent() {
        let base = twoTone(top: .red, bottom: .blue, width: 100, height: 60)
        let out = BeautifyRenderer.render(base, options: BeautifyOptions(cornerRadius: 20, shadow: false, background: .none))
        XCTAssertEqual(out.size, base.size)
        XCTAssertLessThan(pixel(out, x: 1, y: 1).alphaComponent, 0.15, "圆角外应为透明")
        XCTAssertGreaterThan(pixel(out, x: 50, y: 30).alphaComponent, 0.95)
    }

    func testBeautifyShadowDrawsOutsideContent() {
        let base = twoTone(top: .red, bottom: .blue, width: 100, height: 60)
        let out = BeautifyRenderer.render(base, options: BeautifyOptions(cornerRadius: 0, shadow: true, background: .none))
        XCTAssertEqual(out.size, CGSize(width: 172, height: 132))
        let shadow = pixel(out, x: 50, y: 108)
        XCTAssertGreaterThan(shadow.alphaComponent, 0.02, "内容下方应出现阴影")
        XCTAssertLessThan(shadow.alphaComponent, 0.9, "阴影不应是不透明填充")
        XCTAssertGreaterThan(pixel(out, x: 50, y: 54).alphaComponent, 0.95, "内容本身保持不透明")
    }

    // MARK: 2. 涂抹打码

    func testSmudgeMasksTrailAndLeavesOutsideUntouched() {
        let w = 200, h = 100
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.green.setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
        // 中央 60×60 黑白棋盘：像素化后应变成中灰
        for row in 0..<6 { for col in 0..<6 {
            ((row + col) % 2 == 0 ? NSColor.black : NSColor.white).setFill()
            NSRect(x: 70 + col * 10, y: 20 + row * 10, width: 10, height: 10).fill()
        } }
        NSGraphicsContext.restoreGraphicsState()
        let base = NSImage(size: NSSize(width: w, height: h)); base.addRepresentation(rep)
        let before = pixel(base, x: 100, y: 50)
        var smudge = Annotation(tool: .smudge)
        smudge.points = [CGPoint(x: 0.5, y: 0.5)]
        smudge.lineWidth = 8
        smudge.blockSize = 16
        smudge.displaySize = base.size
        let out = AnnotationController.flatten(image: base, annotations: [smudge])!
        let center = pixel(out, x: 100, y: 50)
        // 原块是纯黑/纯白；像素化后应为混合灰（或至少与原来显著不同）
        let changed = abs(center.redComponent - before.redComponent) + abs(center.greenComponent - before.greenComponent)
            + abs(center.blueComponent - before.blueComponent)
        XCTAssertGreaterThan(changed, 0.15, "轨迹内应被马赛克覆盖")
        let outside = pixel(out, x: 20, y: 50)
        XCTAssertGreaterThan(outside.greenComponent, 0.7, "轨迹外不应改动")
        XCTAssertLessThan(outside.redComponent, 0.3)
    }

    func testSmudgePathBuildsCircleUnion() {
        let path = AnnotationController.smudgePath(points: [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.25, y: 0.25)],
                                                   imageSize: CGSize(width: 200, height: 100), radius: 10)
        XCTAssertFalse(path.isEmpty)
        let box = path.boundingBoxOfPath
        // 第二点靠左上：图像坐标 y = (1-0.25)*100 = 75
        XCTAssertEqual(box.minX, 40, accuracy: 0.5)
        XCTAssertEqual(box.maxX, 110, accuracy: 0.5)
        XCTAssertEqual(box.minY, 40, accuracy: 0.5)
        XCTAssertEqual(box.maxY, 85, accuracy: 0.5)
    }

    func testSmudgeHitTestUsesRenderedRadius() {
        let model = AnnotateModel()
        var smudge = Annotation(tool: .smudge)
        smudge.points = [CGPoint(x: 0.5, y: 0.5)]
        smudge.lineWidth = 8
        smudge.displaySize = CGSize(width: 200, height: 100)
        model.annotations = [smudge]
        // 点距圆心 14pt：在绘制半径 16pt 内，应能选中
        XCTAssertNotNil(model.hitShape(at: CGPoint(x: 114.0 / 200, y: 0.5)))
        // 距圆心 30pt：在半径外，不应命中
        XCTAssertNil(model.hitShape(at: CGPoint(x: 130.0 / 200, y: 0.5)))
    }

    // MARK: 3. 多窗口拼接

    func testStitchWindowsPreservesQuadrantOrientation() {
        // 视觉左上红 / 右上蓝 / 左下绿 / 右下黄
        let w = 300, h = 200
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.red.setFill(); NSRect(x: 0, y: 100, width: 150, height: 100).fill()
        NSColor.blue.setFill(); NSRect(x: 150, y: 100, width: 150, height: 100).fill()
        NSColor.green.setFill(); NSRect(x: 0, y: 0, width: 150, height: 100).fill()
        NSColor.yellow.setFill(); NSRect(x: 150, y: 0, width: 150, height: 100).fill()
        NSGraphicsContext.restoreGraphicsState()
        let base = NSImage(size: NSSize(width: w, height: h)); base.addRepresentation(rep)
        let out = ImageCompose.stitchWindows(image: base, rects: [CGRect(x: 0, y: 0, width: 300, height: 200)])!
        XCTAssertEqual(out.size, base.size)
        let tl = pixel(out, x: 50, y: 50)
        XCTAssertGreaterThan(tl.redComponent, 0.8); XCTAssertLessThan(tl.blueComponent, 0.3)
        let tr = pixel(out, x: 250, y: 50)
        XCTAssertGreaterThan(tr.blueComponent, 0.8); XCTAssertLessThan(tr.redComponent, 0.3)
        let bl = pixel(out, x: 50, y: 150)
        XCTAssertGreaterThan(bl.greenComponent, 0.6); XCTAssertLessThan(bl.redComponent, 0.3)
        let br = pixel(out, x: 250, y: 150)
        XCTAssertGreaterThan(br.redComponent, 0.8); XCTAssertGreaterThan(br.greenComponent, 0.8)
    }

    func testStitchWindowsFillsGapWithDarkBackground() {
        let base = twoTone(top: .green, bottom: .green, width: 300, height: 200)
        let out = ImageCompose.stitchWindows(image: base, rects: [CGRect(x: 0, y: 0, width: 100, height: 100),
                                                                 CGRect(x: 200, y: 100, width: 100, height: 100)])!
        XCTAssertEqual(out.size, CGSize(width: 300, height: 200))
        let gap = pixel(out, x: 150, y: 100)
        XCTAssertLessThan(gap.redComponent, 0.2)
        XCTAssertLessThan(gap.greenComponent, 0.2)
        XCTAssertLessThan(gap.blueComponent, 0.2)
        XCTAssertGreaterThan(pixel(out, x: 50, y: 150).greenComponent, 0.6)
    }

    // MARK: 4. 贴图增强

    func testPinPassThroughTogglesPanelAndCallback() {
        let model = PinModel()
        var seen: [Bool] = []
        model.onPassThroughChange = { seen.append($0) }
        model.passThrough = true
        model.passThrough = false
        XCTAssertEqual(seen, [true, false])

        let controller = PinController.shared
        let image = twoTone(top: .red, bottom: .blue, width: 80, height: 60)
        let panel = controller.pin(image: image, at: NSPoint(x: 240, y: 320))
        defer { controller.close(panel) }
        guard let pin = controller.modelsByPanel[panel] else { return XCTFail("贴图模型应存在") }
        pin.passThrough = true
        XCTAssertTrue(panel.ignoresMouseEvents, "穿透态应忽略鼠标事件")
        pin.passThrough = false
        XCTAssertFalse(panel.ignoresMouseEvents)
    }

    func testInlineToolMappingCoversAllBindings() {
        for (action, tool) in AnnotationToolBindings.all {
            XCTAssertNotNil(InlineScreenshotCanvas.Tool(drawingTool: tool), "\(action) 应映射到原地编辑器工具")
        }
        XCTAssertEqual(InlineScreenshotCanvas.Tool(drawingTool: .text), .text)
        XCTAssertEqual(InlineScreenshotCanvas.Tool(drawingTool: .smudge), .smudge)
    }

    func testPinRotationSwapsPanelBoundingBox() {
        let controller = PinController.shared
        let image = twoTone(top: .red, bottom: .blue, width: 120, height: 80)
        let panel = controller.pin(image: image, at: NSPoint(x: 300, y: 300))
        defer { controller.close(panel) }
        guard let model = controller.modelsByPanel[panel] else { return XCTFail("贴图模型应存在") }
        waitUntil { panel.frame.width > 0 && panel.frame.width < 200 }
        let before = panel.frame.size
        model.angle = 90
        waitUntil { abs(panel.frame.width - before.height) < 2 && abs(panel.frame.height - before.width) < 2 }
        XCTAssertEqual(panel.frame.width, before.height, accuracy: 2)
        XCTAssertEqual(panel.frame.height, before.width, accuracy: 2)
    }

    func testPinOCRGeometryInverseUnderQuarterTurns() {
        let base = CGSize(width: 100, height: 60)
        for angle in [0.0, 90.0, 180.0, 270.0] {
            let rotated = Int(angle / 90) % 2 == 1 ? CGSize(width: 60, height: 100) : base
            let rect = CGRect(origin: .zero, size: rotated)
            let mapped = PinOCRGeometry.unrotatedLocalRect(rect, angle: angle, baseSize: base, rotatedSize: rotated)
            XCTAssertEqual(mapped.minX, 0, accuracy: 0.001, "angle \(angle)")
            XCTAssertEqual(mapped.minY, 0, accuracy: 0.001, "angle \(angle)")
            XCTAssertEqual(mapped.width, 100, accuracy: 0.001, "angle \(angle)")
            XCTAssertEqual(mapped.height, 60, accuracy: 0.001, "angle \(angle)")
        }
    }
}
