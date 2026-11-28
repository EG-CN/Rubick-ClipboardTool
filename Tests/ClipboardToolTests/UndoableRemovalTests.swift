import XCTest
@testable import ClipboardTool

/// WP2：批量删除可撤销——原位恢复、图片数据快照、去重守卫
final class UndoableRemovalTests: XCTestCase {

    private func makeStore() -> HistoryStore {
        HistoryStore(baseDir: FileManager.default.temporaryDirectory
            .appendingPathComponent("cbt-undo-" + UUID().uuidString, isDirectory: true))
    }

    private func textImage() -> NSImage {
        let img = NSImage(size: NSSize(width: 8, height: 8))
        img.lockFocus(); NSColor.red.setFill(); NSBezierPath(rect: NSRect(x: 0, y: 0, width: 8, height: 8)).fill(); img.unlockFocus()
        return img
    }

    /// 单删 → 撤销：条目回到原位置
    func testUndoRestoresOriginalPosition() {
        let store = makeStore()
        store.addText("甲"); store.addText("乙"); store.addText("丙")
        // 列表头部插入，呈现顺序 = [丙, 乙, 甲]
        let names = store.items.compactMap(\.text)
        XCTAssertEqual(names, ["丙", "乙", "甲"])
        guard let undo = store.removeUndoable(store.items[1].id) else { return XCTFail("撤销闭包不应为 nil") }
        XCTAssertEqual(store.items.compactMap(\.text), ["丙", "甲"])
        undo()
        XCTAssertEqual(store.items.compactMap(\.text), ["丙", "乙", "甲"], "撤销后应原位恢复")
    }

    /// 批删 → 撤销：多条按被删时位置升序回插，未删条目不动
    func testRemoveManyUndoableRestoresInPlace() {
        let store = makeStore()
        store.addText("A"); store.addText("B"); store.addText("C"); store.addText("D")
        let order0 = store.items.compactMap(\.text)  // [D, C, B, A]
        let ids = Set([store.items[0].id, store.items[2].id])  // 删 D 与 B
        guard let undo = store.removeManyUndoable(ids) else { return XCTFail("撤销闭包不应为 nil") }
        XCTAssertEqual(store.items.compactMap(\.text), ["C", "A"])
        undo()
        XCTAssertEqual(store.items.compactMap(\.text), order0, "批量撤销后应整列原位恢复")
    }

    /// 图片条目：快照数据恢复后图片文件完好
    func testRemoveManyUndoableRestoresImageData() {
        let store = makeStore()
        store.addImage(textImage())
        // 入库走 ingestQueue 异步（编码/哈希/落盘后台完成）：轮询等待
        var item: ClipboardItem?
        for _ in 0..<150 {
            item = store.items.first
            if item?.imageFile != nil { break }
            // 入库链路最终要回主线程插索引：让 RunLoop 转起来，usleep 会饿死它
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        guard let item, let file = item.imageFile else { return XCTFail("应生成图片文件") }
        let path = store.imagesDir.appendingPathComponent(file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        guard let undo = store.removeUndoable(item.id) else { return XCTFail("撤销闭包不应为 nil") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path), "删除后图片文件应移除")
        undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path), "撤销后图片数据应写回")
        XCTAssertEqual(store.items.first?.kind, .image)
        XCTAssertNotNil(store.items.first?.contentHash)
    }

    /// 去重守卫：删除后同文本重新入册，撤销不得产生重复条目
    func testUndoSkipsDuplicates() {
        let store = makeStore()
        store.addText("重复内容"); store.addText("占位")
        let target = store.items.first { $0.text == "重复内容" }!.id
        guard let undo = store.removeUndoable(target) else { return XCTFail("撤销闭包不应为 nil") }
        XCTAssertEqual(store.items.count, 1)
        store.addText("重复内容")  // 同文本重新入册（新 id）
        XCTAssertEqual(store.items.count, 2)
        undo()  // 去重守卫应跳过：文本相同
        XCTAssertEqual(store.items.compactMap(\.text).filter { $0 == "重复内容" }.count, 1, "重复撤销不得产生重复条目")
    }

    /// 撤销两次：第二次为空操作（条目已在）
    func testDoubleUndoDoesNotDuplicate() {
        let store = makeStore()
        store.addText("唯一")
        let id = store.items[0].id
        let undo1 = store.removeUndoable(id)
        let undo2 = store.removeUndoable(id)  // 已删，应返回 nil
        XCTAssertNotNil(undo1)
        XCTAssertNil(undo2, "重复删除同一 id 应返回 nil")
        undo1?()
        XCTAssertEqual(store.items.count, 1)
    }
}

/// WP3.1：update() 必须保留 show 时的语义态（loading 不得回退 .info）
final class ToastUpdateKindTests: XCTestCase {
    func testUpdatePreservesKind() {
        let toast = Toast.shared
        toast.hide()
        toast.show("识别中", kind: .loading, duration: 0)
        XCTAssertEqual(toast.currentKind, .loading)
        toast.update("仍在识别，大图可能需要十余秒…")
        XCTAssertEqual(toast.currentKind, .loading, "update 后语义态必须保留")
        toast.show("完成", kind: .success)
        XCTAssertEqual(toast.currentKind, .success)
        toast.hide()
        XCTAssertEqual(toast.currentKind, .success, "hide 后回落默认")
    }
}

/// WP5：参数单源——两套标注器档位与默认色
final class RubickSpecTests: XCTestCase {
    func testLineWidths() {
        XCTAssertEqual(RubickSpec.lineWidths, [2, 4, 8])
        XCTAssertTrue(RubickSpec.lineWidths.contains(4), "默认线宽（中=4）必须在档位内")
    }
    func testFontSizes() {
        XCTAssertEqual(RubickSpec.fontSizes, [12, 16, 22, 32])
    }
    func testDefaultColorIndexWithinPalette() {
        XCTAssertTrue(RubickSpec.defaultColorIndex >= 0 && RubickSpec.defaultColorIndex < AnnotationController.palette.count,
                      "默认标注色索引必须落在调色板内")
        XCTAssertEqual(RubickSpec.defaultColorIndex, 1, "默认标注色 = 红（设计裁决）")
    }
}
