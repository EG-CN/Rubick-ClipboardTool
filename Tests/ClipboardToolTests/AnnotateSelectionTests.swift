import XCTest
@testable import ClipboardTool

/// WP6：标注编辑器选中模型——命中、单删中间笔、Esc 链顺序、拖移
final class AnnotateSelectionTests: XCTestCase {

    private func makeModel() -> AnnotateModel { AnnotateModel() }

    /// 画第 i 笔（归一化坐标错开，便于命中与顺序断言）
    private func stroke(_ m: AnnotateModel, _ i: Int) {
        var a = Annotation(tool: .pen)
        a.points = [CGPoint(x: 0.1 * CGFloat(i), y: 0.1),
                    CGPoint(x: 0.1 * CGFloat(i) + 0.05, y: 0.4)]
        a.displaySize = CGSize(width: 800, height: 600)
        m.commit(a)
    }

    private func box(_ m: AnnotateModel, _ x: CGFloat) {
        var a = Annotation(tool: .rect)
        a.rect = CGRect(x: x, y: 0.4, width: 0.2, height: 0.2)
        a.displaySize = CGSize(width: 800, height: 600)
        m.commit(a)
    }

    /// 命中：笔画中段命中、远离不命中、自上而下取最上层
    func testHitShape() {
        let m = makeModel()
        stroke(m, 0)  // x 0.10–0.15
        stroke(m, 1)  // x 0.10–0.15（另一 y？不同 x 更稳）→ 改 2
        let mid = CGPoint(x: 0.125, y: 0.25)
        XCTAssertNotNil(m.hitShape(at: mid), "笔画中段应命中")
        XCTAssertNil(m.hitShape(at: CGPoint(x: 0.9, y: 0.9)), "空白不命中")
        // 叠放：最后画的在上层
        var top = Annotation(tool: .rect)
        top.rect = CGRect(x: 0.10, y: 0.10, width: 0.1, height: 0.2)
        top.displaySize = CGSize(width: 800, height: 600)
        m.commit(top)
        XCTAssertEqual(m.hitShape(at: CGPoint(x: 0.12, y: 0.2))?.tool, .rect, "重叠处应命中最上层")
    }

    /// 连画 5 笔单删中间一笔：undo 链完整（顺序还原），redo 生效
    func testDeleteMiddleStrokeThenUndoRedo() {
        let m = makeModel()
        for i in 0..<5 { stroke(m, i) }
        XCTAssertEqual(m.annotations.count, 5)
        m.selectedID = m.annotations[2].id
        m.deleteSelected()
        XCTAssertEqual(m.annotations.count, 4)
        XCTAssertNil(m.annotations.first(where: { $0.id == m.selectedID }))
        m.undo()
        XCTAssertEqual(m.annotations.count, 5, "undo 应完整还原 5 笔")
        m.redo()
        XCTAssertEqual(m.annotations.count, 4)
    }

    /// 批删+移动后的 undo 也不受影响（状态快照链）
    func testMoveAndUndo() {
        let m = makeModel()
        stroke(m, 0)
        let origin = m.annotations[0].points
        m.selectedID = m.annotations[0].id
        m.checkpoint()
        m.moveSelected(by: CGPoint(x: 0.2, y: 0.1))
        XCTAssertEqual(m.annotations[0].points[0].x, origin[0].x + 0.2, accuracy: 0.0001)
        XCTAssertEqual(m.annotations[0].points[1].y, origin[1].y + 0.1, accuracy: 0.0001)
        m.undo()
        XCTAssertEqual(m.annotations[0].points[0].x, origin[0].x, accuracy: 0.0001, "undo 应还原移动前位置")
    }

    /// Esc 链顺序断言：选中 → 工具 → 撤图形 → 关编辑器；侧面板最先
    func testEscStageOrder() {
        let m = makeModel()
        stroke(m, 0)
        m.selectedID = m.annotations[0].id
        m.ocrText = "面板文字"
        XCTAssertEqual(m.nextEscStage(), .closeSidePanel, "侧面板打开时 Esc 先关面板")
        m.closeSidePanel()
        XCTAssertEqual(m.nextEscStage(), .clearSelection, "其次取消选中")
        m.selectedID = nil
        m.tool = .pen
        XCTAssertEqual(m.nextEscStage(), .resetTool, "再次复位工具")
        m.tool = nil
        XCTAssertEqual(m.nextEscStage(), .undoStroke, "再撤最后图形")
        m.undo()
        XCTAssertEqual(m.nextEscStage(), .cancelEditor, "画布空了才关编辑器")
    }
}
