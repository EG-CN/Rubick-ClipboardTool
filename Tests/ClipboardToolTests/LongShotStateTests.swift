import XCTest
@testable import ClipboardTool

/// WP12.2 长截图状态机逐迁移断言（微信式方向控制）
final class LongShotStateTests: XCTestCase {

    func testCanonicalChain() {
        // 工单链：idle → running(down) → paused → running(up) → edge(bottom) → finish
        var m = LongShotStateMachine()
        XCTAssertEqual(m.state, .idle)
        XCTAssertTrue(m.start(.down)); XCTAssertEqual(m.state, .running(.down))
        XCTAssertTrue(m.togglePause()); XCTAssertEqual(m.state, .paused)
        XCTAssertTrue(m.start(.up)); XCTAssertEqual(m.state, .running(.up))
        XCTAssertTrue(m.markEdge(.up)); XCTAssertEqual(m.state, .edge(.up))
        XCTAssertTrue(m.finish())
    }

    func testEdgeBlocksSameDirectionAllowsOther() {
        var m = LongShotStateMachine()
        _ = m.start(.down)
        _ = m.markEdge(.down)
        XCTAssertEqual(m.state, .edge(.down))
        XCTAssertFalse(m.start(.down), "已到底方向按钮置灰：同向重启拒绝")
        XCTAssertTrue(m.start(.up), "到底后仍可向上滚回")
        XCTAssertEqual(m.state, .running(.up))
    }

    func testReverseOnlyWhileRunningDifferentDirection() {
        var m = LongShotStateMachine()
        XCTAssertFalse(m.reverse(.up), "idle 不能反向")
        _ = m.start(.down)
        XCTAssertFalse(m.reverse(.down), "同向不算反向")
        XCTAssertTrue(m.reverse(.up))
        XCTAssertEqual(m.state, .running(.up))
        _ = m.togglePause()
        XCTAssertFalse(m.reverse(.down), "paused 不走 reverse，选向走 start")
    }

    func testPauseInvalidFromIdleAndEdge() {
        var m = LongShotStateMachine()
        XCTAssertFalse(m.togglePause(), "idle 无暂停语义")
        _ = m.start(.down); _ = m.markEdge(.down)
        XCTAssertFalse(m.togglePause(), "edge 态采集已自动停止，无暂停语义")
    }

    func testMarkEdgeOnlyFromMatchingRunning() {
        var m = LongShotStateMachine()
        XCTAssertFalse(m.markEdge(.down), "idle 不可 markEdge")
        _ = m.start(.down)
        XCTAssertFalse(m.markEdge(.up), "方向不匹配不可 markEdge")
        XCTAssertTrue(m.markEdge(.down))
        XCTAssertEqual(m.state, .edge(.down))
    }

    func testResumeGoesToLastDirection() {
        var m = LongShotStateMachine()
        _ = m.start(.up)
        _ = m.togglePause()
        XCTAssertTrue(m.togglePause())
        XCTAssertEqual(m.state, .running(.up), "「继续」回 lastDirection")
    }

    func testResetStopsInjectionAfterDegrade() {
        var m = LongShotStateMachine()
        _ = m.start(.down)
        XCTAssertEqual(m.state, .running(.down))
        m.reset()
        XCTAssertEqual(m.state, .idle)
        XCTAssertFalse(m.togglePause(), "降级手动后不应残留暂停/继续语义")
    }
}
