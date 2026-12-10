import XCTest
@testable import OsmoSimCore

/// 状态推送(00/99): 订阅请求里的键名、推给 App 的值布局与 App(tvugodji)的解析一致, 在相机上直接调会改这些值。
final class StatusPushTests: XCTestCase {

    /// App 发的订阅载荷(同 tvugodji SubscriptionPayload): 02 02 00 00 | u32 | 00×3 | u16 总长 | u16 键名长 | 键名 | 00×4。
    private func subscription(_ key: String) -> Data {
        var p = Data([0x02, 0x02, 0x00, 0x00, 0xDF, 0x69, 0x00, 0x00, 0x00, 0x00, 0x00])
        let name = Data(key.utf8)
        p.appendU16LE(UInt16(2 + name.count + 4))
        p.appendU16LE(UInt16(name.count))
        p.append(name)
        p.append(Data(count: 4))
        return p
    }

    func testSubscriptionKeyIsReadFromTheAppPayload() {
        XCTAssertEqual(FakeCamera.subscribedKey(subscription("cam_expo_param")), "cam_expo_param")
        XCTAssertEqual(FakeCamera.subscribedKey(subscription("cam_lens_state")), "cam_lens_state")
        var push = subscription("cam_status")
        push[1] = 0x06   // 推送, 不是订阅
        XCTAssertNil(FakeCamera.subscribedKey(push))
        XCTAssertNil(FakeCamera.subscribedKey(Data([0x02, 0x02])))
    }

    /// 与 App 读回的偏移对上: 变焦 @14、EV @6(0x10 = 0)、白平衡模式 @4 / 自定义色温 @5~6。
    func testStatusValuesUseTheOffsetsTheAppReads() {
        var control = CameraControl(model: .pocket4)
        XCTAssertNotNil(control.adjustOnCamera(CameraAdjustment(evThirds: 3, whiteBalanceKelvin: 5600, zoom: 2)))
        let state = control.state

        let lens = [UInt8](state.statusValue(for: ControlState.statusLensState)!)
        XCTAssertEqual(Int(lens[14]) | Int(lens[15]) << 8, 434)
        let expo = [UInt8](state.statusValue(for: ControlState.statusExpoParam)!)
        XCTAssertGreaterThanOrEqual(expo.count, 8)
        XCTAssertEqual(expo[6], 0x13)
        let effect = [UInt8](state.statusValue(for: ControlState.statusImageEffect)!)
        XCTAssertGreaterThanOrEqual(effect.count, 9)
        XCTAssertEqual(effect[4], 0x06)
        XCTAssertEqual(Int(effect[5]) | Int(effect[6]) << 8, 56)

        XCTAssertNotNil(control.adjustOnCamera(CameraAdjustment(evThirds: -20, whiteBalanceKelvin: 0)))
        XCTAssertEqual([UInt8](control.state.statusValue(for: ControlState.statusExpoParam)!)[6], 0x07, "夹到 -3 EV")
        XCTAssertEqual([UInt8](control.state.statusValue(for: ControlState.statusImageEffect)!)[4], 0x00, "自动")
        XCTAssertNil(control.state.statusValue(for: "cam_status"), "不模拟的键不推")
        XCTAssertNil(control.adjustOnCamera(CameraAdjustment()), "什么都没带不算调整")
    }
}
