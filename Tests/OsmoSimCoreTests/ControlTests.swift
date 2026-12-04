import Network
import XCTest
@testable import OsmoSimCore

/// 控制命令: 载荷与回包按 2026-12-03 / 12-04 真机实测命令表(Pocket 3、Pocket 4、Action 5 Pro)。
final class ControlTests: XCTestCase {
    private func hex(_ s: String) -> Data { Data(hexString: s.replacingOccurrences(of: " ", with: ""))! }

    /// App 发给相机的请求帧(标志 0x40); notify = 通知帧(标志 0x00)。
    private func frame(_ command: String, _ payload: String, receiver: UInt8? = nil, notify: Bool = false) -> DumlFrame {
        let parts = command.split(separator: "/").map { UInt8($0, radix: 16)! }
        let rcv = receiver ?? (parts[0] == 0x04 ? 0x04 : 0x01)
        return DumlFrame(sender: 0x02, receiver: rcv, seq: 0x1234, flags: notify ? 0x00 : 0x40,
                         cmdSet: parts[0], cmdId: parts[1], payload: hex(payload))
    }

    @discardableResult
    private func send(_ c: inout CameraControl, _ command: String, _ payload: String, notify: Bool = false,
                      faults: inout FaultState) -> ControlResult {
        c.process(frame(command, payload, notify: notify), faults: &faults)
    }

    @discardableResult
    private func send(_ c: inout CameraControl, _ command: String, _ payload: String, notify: Bool = false) -> ControlResult {
        var f = FaultState()
        return send(&c, command, payload, notify: notify, faults: &f)
    }

    // MARK: 不要 Pro 的参数

    func testWhiteBalanceAndEv() {
        var c = CameraControl()
        XCTAssertEqual(send(&c, "02/2c", "0614000000").reply?.hex, "00")
        XCTAssertEqual(c.state.whiteBalanceText, "2000K")
        XCTAssertEqual(send(&c, "02/2c", "0664000000").reply?.hex, "00")
        XCTAssertEqual(c.state.whiteBalanceText, "10000K")
        send(&c, "02/2c", "0000000000")
        XCTAssertEqual(c.state.whiteBalanceMode, 0)

        XCTAssertEqual(send(&c, "02/2e", "19").reply?.hex, "00")
        XCTAssertEqual(c.state.evText, "EV +3.0")
        send(&c, "02/2e", "07")
        XCTAssertEqual(c.state.evText, "EV -3.0")
        XCTAssertFalse(c.state.pro, "白平衡、EV 不需要 Pro")
    }

    func testZoomUnitDependsOnModel() {
        var p3 = CameraControl(model: .pocket3)
        XCTAssertEqual(send(&p3, "02/b8", "0a4eb201").reply?.hex, "00")
        XCTAssertEqual(p3.state.zoomRaw, 434)
        XCTAssertEqual(p3.state.zoomText, "2.0×")

        var a5 = CameraControl(model: .action5Pro)
        XCTAssertEqual(a5.state.zoomText, "1.0×", "Action 5 Pro 默认 126 = 1×")
        send(&a5, "02/b8", "0a4efc00")
        XCTAssertEqual(a5.state.zoomText, "2.0×")
    }

    // MARK: Pro 门控

    func testProGatingRepliesE3AndKeepsState() {
        var c = CameraControl()
        let before = c.state
        XCTAssertEqual(send(&c, "02/1e", "0400").reply?.hex, "e3")
        XCTAssertEqual(send(&c, "02/2a", "09").reply?.hex, "e3")
        XCTAssertEqual(send(&c, "02/28", "01e88300000040").reply?.hex, "e3")
        XCTAssertEqual(send(&c, "02/24", "01").reply?.hex, "e3")
        XCTAssertEqual(c.state, before, "未开 Pro 被拒的命令不能改状态")

        // 开 Pro: SET 02/8E 01 01 0000 01 01 → 00; GET 02/8E 00 01 0000 → 00 00 01 0000 01 <v>
        XCTAssertEqual(send(&c, "02/8e", "010100000101").reply?.hex, "00")
        XCTAssertTrue(c.state.pro)
        XCTAssertEqual(send(&c, "02/8e", "00010000").reply?.hex, "00000100000101")

        XCTAssertEqual(send(&c, "02/1e", "0400").reply?.hex, "00")
        XCTAssertEqual(c.state.exposureText, "手动 ISO 50 1/100", "切手动沿用上次手动的值")
        XCTAssertEqual(send(&c, "02/2a", "09").reply?.hex, "00")
        XCTAssertEqual(c.state.isoText, "ISO 6400")
        XCTAssertEqual(send(&c, "02/28", "01e88300000040").reply?.hex, "00")
        XCTAssertEqual(c.state.shutterDenominator, 1000)
        XCTAssertEqual(send(&c, "02/24", "01").reply?.hex, "00")
        XCTAssertEqual(c.state.focusMode, 1)

        XCTAssertEqual(send(&c, "02/8e", "010100000100").reply?.hex, "00")
        XCTAssertEqual(send(&c, "02/8e", "00010000").reply?.hex, "00000100000100", "GET 要回真实的 Pro 状态")
        XCTAssertEqual(send(&c, "02/2a", "03").reply?.hex, "e3")
    }

    func testPocket3ProSwitchIsSlow() {
        var p3 = CameraControl(model: .pocket3)
        XCTAssertEqual(send(&p3, "02/8e", "010100000101").delayMs, 400)
        XCTAssertEqual(send(&p3, "02/8e", "00010000").delayMs, 0, "查询不慢")
        var p4 = CameraControl(model: .pocket4)
        XCTAssertEqual(send(&p4, "02/8e", "010100000101").delayMs, 0)
    }

    func testShutterWithoutFlagFallsToOneThirtieth() {
        var c = CameraControl()
        send(&c, "02/8e", "010100000101")
        let r = send(&c, "02/28", "01401f00000040")   // 漏了 0x8000 的 1/8000
        XCTAssertEqual(r.reply?.hex, "00", "真机照样回 00")
        XCTAssertEqual(c.state.shutterDenominator, 30)
        send(&c, "02/28", "01409f00000040")
        XCTAssertEqual(c.state.shutterDenominator, 8000)
    }

    func testTapToFocusBurstNeedsNoPro() {
        var c = CameraControl(model: .pocket4)
        XCTAssertEqual(send(&c, "02/22", "02").reply?.hex, "00")
        // x = y = 0.25(3e800000 小端 = 00 00 80 3e)
        XCTAssertEqual(send(&c, "02/30", "0000803e0000803e" + String(repeating: "00", count: 13)).reply?.hex, "00")
        XCTAssertNil(c.state.focusX, "02/30 还不算落定")
        XCTAssertEqual(send(&c, "02/68", "08").reply?.hex, "00")
        XCTAssertEqual(send(&c, "02/32", "00020100" + "0000403f0000403f" + String(repeating: "00", count: 8)).reply?.hex, "00")
        XCTAssertEqual(c.state.focusX, 0.75)
        XCTAssertEqual(c.state.focusY, 0.75)
        XCTAssertFalse(c.state.pro)
    }

    // MARK: 云台

    func testGimbalModeFlipAndParams() {
        var c = CameraControl(model: .pocket4)
        XCTAssertEqual(send(&c, "04/4c", "fe09").reply?.hex, "00")
        XCTAssertTrue(c.state.gimbalFlipped)
        send(&c, "04/14", "2c01000000000414", notify: true)
        send(&c, "04/4c", "fe08")
        XCTAssertEqual(c.state.yaw, 0)
        XCTAssertTrue(c.state.gimbalFlipped, "回中不撤销翻转")
        send(&c, "04/4c", "fe09")
        XCTAssertFalse(c.state.gimbalFlipped)

        XCTAssertEqual(send(&c, "04/4c", "0108").reply?.hex, "00")
        XCTAssertEqual(c.state.gimbalModeText, "FPV")
        send(&c, "04/4c", "0008")
        XCTAssertEqual(c.state.gimbalModeText, "方向锁定")
        send(&c, "04/4c", "0208")
        XCTAssertEqual(send(&c, "04/50", "00040101").reply?.hex, "0000")
        XCTAssertEqual(c.state.gimbalModeText, "俯仰锁定")
        XCTAssertEqual(send(&c, "04/50", "00050102").reply?.hex, "0000")
        // 读 04/50 01 04 05 → 00 01 04 01 <俯仰锁定> 05 01 <速度>
        XCTAssertEqual(send(&c, "04/50", "010405").reply?.hex, "00010401010501" + "02")
        send(&c, "04/50", "00040100")
        XCTAssertEqual(c.state.gimbalModeText, "跟随")
    }

    func testRelativeAngleDirectionDependsOnModel() {
        var p3 = CameraControl(model: .pocket3)
        let r3 = send(&p3, "04/14", "2c01000000000414", notify: true)
        XCTAssertNil(r3.reply, "转角是通知帧, 不回")
        XCTAssertEqual(p3.state.yaw, 30, accuracy: 0.01, "Pocket 3 偏航 +30 右转")

        var p4 = CameraControl(model: .pocket4)
        send(&p4, "04/14", "2c01000000000414", notify: true)
        XCTAssertEqual(p4.state.yaw, -30, accuracy: 0.01, "Pocket 4 同一条命令左转")

        // 绝对: 偏航 +30, 俯仰 160(水平 = 180) → 右转 30, 抬头 20
        send(&p4, "04/14", "2c01000040060514", notify: true)
        XCTAssertEqual(p4.state.yaw, 30, accuracy: 0.01)
        XCTAssertEqual(p4.state.pitch, 20, accuracy: 0.01)
        send(&p4, "04/14", "0000000008070514", notify: true)
        XCTAssertEqual(p4.state.poseText, "正前 水平")
    }

    func testStickIsNotifyAndDropsOutOfRange() {
        var c = CameraControl(model: .pocket4)
        let r = send(&c, "04/01", "00040000 2606 0080 2200", notify: true)   // 俯仰 1024, 水平 1574
        XCTAssertNil(r.reply)
        XCTAssertEqual(c.state.stickPan, 1574)
        XCTAssertGreaterThan(c.state.yaw, 0, "水平轴大 = 右转")
        let yaw = c.state.yaw
        send(&c, "04/01", "0004000010270080 2200", notify: true)         // 水平 10000, 超出范围
        XCTAssertEqual(c.state.stickPan, 1574, "超出 474~1574 真机丢弃")
        XCTAssertEqual(c.state.yaw, yaw)
    }

    func testActionHasNoGimbal() {
        var c = CameraControl(model: .action5Pro)
        let r = send(&c, "04/4c", "fe09")
        XCTAssertNil(r.reply)
        XCTAssertFalse(c.state.gimbalFlipped)
    }

    // MARK: 回包规则与故障

    func testNotifyFrameExecutesWithoutReply() {
        var c = CameraControl()
        let r = send(&c, "02/2e", "13", notify: true)
        XCTAssertNil(r.reply)
        XCTAssertEqual(c.state.ev, 0x13)
    }

    func testUnknownAndMalformedReplyE0() {
        var c = CameraControl()
        XCTAssertEqual(send(&c, "02/77", "01").reply?.hex, "e0")
        XCTAssertEqual(send(&c, "02/b8", "0a").reply?.hex, "e0")
        XCTAssertEqual(c.state, CameraControl().state)
    }

    func testControlFaults() {
        var c = CameraControl()
        var f = FaultState()

        f.controlErrorCode = 0xE0
        XCTAssertEqual(send(&c, "02/2e", "19", faults: &f).reply?.hex, "e0")
        XCTAssertEqual(c.state.ev, 0x10, "回错误码时不执行")
        f.controlErrorCode = 0

        f.controlDropReplies = 2
        XCTAssertNil(send(&c, "02/2e", "19", faults: &f).reply)
        XCTAssertEqual(c.state.ev, 0x19, "丢回包时命令照样执行")
        XCTAssertNil(send(&c, "02/2e", "13", faults: &f).reply)
        XCTAssertEqual(f.controlDropReplies, 0)
        XCTAssertEqual(send(&c, "02/2e", "10", faults: &f).reply?.hex, "00")

        f.controlReplyDelayMs = 700
        XCTAssertEqual(send(&c, "02/2e", "10", faults: &f).delayMs, 700)
        f.controlReplyDelayMs = 0

        f.controlStuck = true
        XCTAssertNil(send(&c, "02/8e", "00010000", faults: &f).reply, "相机模块卡住: 心跳查询也不回")
        XCTAssertNil(send(&c, "02/2c", "0614000000", faults: &f).reply)
        XCTAssertEqual(c.state.whiteBalanceMode, 0, "卡住时不执行")
        XCTAssertEqual(send(&c, "04/4c", "fe09", faults: &f).reply?.hex, "00", "云台 0x04 不受相机模块卡住影响")
    }

    func testHandlesOnlyControlCommands() {
        XCTAssertTrue(CameraControl.handles(frame("02/2c", "00")))
        XCTAssertTrue(CameraControl.handles(frame("02/68", "08")))
        XCTAssertTrue(CameraControl.handles(frame("04/14", "00", notify: true)))
        XCTAssertFalse(CameraControl.handles(frame("02/09", "00")), "Nano 门控仍走原分支")
        XCTAssertFalse(CameraControl.handles(frame("09/a8", "00")))
        XCTAssertFalse(CameraControl.handles(frame("00/88", "00")))
    }

    func testReplyFrameBytes() {
        let request = frame("02/8e", "00010000")
        let out = FakeCamera.replyFrame(to: request, payload: hex("00000100000101"))
        XCTAssertEqual(out.sender, 0x01)
        XCTAssertEqual(out.receiver, 0x02)
        XCTAssertEqual(out.seq, 0x1234)
        XCTAssertEqual(out.flags, 0x80)
        XCTAssertEqual(out.command, "02/8e")
        let encoded = out.encode()
        XCTAssertEqual(DumlFrame.decode(encoded, at: 0)?.0, out, "CRC 与长度字段要能被 App 解开")
        XCTAssertEqual(encoded.count, 13 + 7)
    }

    func testControlReportEncodesToJson() throws {
        let report = FakeCamera().controlReport()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = try XCTUnwrap(String(data: try encoder.encode(report), encoding: .utf8))
        for key in ["\"model\":\"pocket3\"", "\"summary\"", "\"commands\"", "\"pro\":false"] {
            XCTAssertTrue(json.contains(key), "GET /control 缺 \(key)")
        }
    }

    // MARK: 走网络: 自推预览按机型

    /// 只控制链路(App 不发 09/A8): Pocket 4 注册后自己推视频, Pocket 3 一个视频包都没有; 02/8E 查询按真机格式回。
    func testSelfPushDependsOnModel() throws {
        let p4 = try runControlOnly(model: .pocket4, tcpPort: 17_301, udpPort: 19_304)
        XCTAssertEqual(p4.proReply, "00000100000100")
        XCTAssertGreaterThan(p4.videoPackets, 0, "Pocket 4 不开预览也推")

        let p3 = try runControlOnly(model: .pocket3, tcpPort: 17_311, udpPort: 19_314)
        XCTAssertEqual(p3.proReply, "00000100000100")
        XCTAssertEqual(p3.videoPackets, 0, "Pocket 3 不开预览就没有视频")
    }

    private struct LinkResult { var proReply: String?; var videoPackets: Int }

    private func runControlOnly(model: CameraModel, tcpPort: UInt16, udpPort: UInt16) throws -> LinkResult {
        let camera = FakeCamera()
        var config = CameraConfig()
        config.tcpPort = tcpPort
        config.udpPort = udpPort
        config.bindAddress = "127.0.0.1"
        config.model = model
        camera.update(config: config)
        camera.start()
        defer { camera.stop() }
        Thread.sleep(forTimeInterval: 0.4)

        let lock = NSLock()
        var received: [Data] = []
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: udpPort)!, using: .udp)
        let ready = DispatchSemaphore(value: 0)
        conn.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        func receive() {
            conn.receiveMessage { data, _, _, error in
                if let data { lock.lock(); received.append(data); lock.unlock() }
                if error == nil { receive() }
            }
        }
        conn.start(queue: .global())
        guard ready.wait(timeout: .now() + 3) == .success else { throw XCTSkip("UDP 连不上本机") }
        defer { conn.cancel() }
        receive()

        let session: UInt16 = 0x4321
        // 握手: 10 字节, 第 8–9 字节是基序号
        conn.send(content: Transport.packet(type: .handshake, session: session, seq: 0, payload: Data([0x10, 0x00])), completion: .idempotent)
        Thread.sleep(forTimeInterval: 0.3)
        // 命令包: 传输头 + 12 字节路由头 + APP 声明 00/88 + Pro 查询 02/8E(与 App 只控制模式发的一样, 不发 02/68、09/A8)
        let presence = DumlFrame(sender: 0x02, receiver: 0x28, seq: 1, flags: 0x40, cmdSet: 0x00, cmdId: 0x88,
                                 payload: hex("1700 4623 7c41 5050 0000 0000 0002"))
        let query = DumlFrame(sender: 0x02, receiver: 0x01, seq: 2, flags: 0x40, cmdSet: 0x02, cmdId: 0x8E, payload: hex("00010000"))
        var body = Data()
        body.appendU16LE(0x0010)
        body.appendU16LE(0x0018)
        body.append(contentsOf: [0, 0, 0, 0, 1, 0x01, 0, 0])
        body.append(presence.encode())
        body.append(query.encode())
        conn.send(content: Transport.packet(type: .command, session: session, seq: 0x18, payload: body), completion: .idempotent)
        Thread.sleep(forTimeInterval: 2.0)

        lock.lock(); let packets = received; lock.unlock()
        var result = LinkResult(proReply: nil, videoPackets: 0)
        for p in packets where p.count >= 8 {
            switch p.u8(6) {
            case PacketType.video.rawValue:
                result.videoPackets += 1
            case PacketType.reply.rawValue:
                for f in DumlFrame.scan(p, from: 20) where f.command == "02/8e" { result.proReply = f.payload.hex }
            default: break
            }
        }
        return result
    }
}
