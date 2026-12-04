import XCTest
@testable import OsmoSimCore

/// 蓝牙相机状态机: 帧按 App 核心库(TVUGOCommands / TVUGOPayload / StationJoin)的写法构造,
/// 能用真机抓包的地方直接用抓包原文; 回包与真相机的原始回包逐字节比对。
final class BleCameraProtocolTests: XCTestCase {
    // MARK: - 核心库常量与装帧(照 TVUGOCommands.h 抄)

    private let kPairTarget: UInt16 = 0x0702, kPairId: UInt16 = 0x8092, kPairType: UInt32 = 0x450740
    private let kStopTarget: UInt16 = 0x0802, kStopId: UInt16 = 0xEAC8, kStopType: UInt32 = 0x8E0240
    private let kPrepareTarget: UInt16 = 0x0802, kPrepareId: UInt16 = 0x8C12, kPrepareType: UInt32 = 0xE10240
    private let kSetupWifiTarget: UInt16 = 0x0702, kSetupWifiId: UInt16 = 0x8C19, kSetupWifiType: UInt32 = 0x470740
    private let kConfigureTarget: UInt16 = 0x0102, kConfigureId: UInt16 = 0x8C2D, kConfigureType: UInt32 = 0x8E0240
    private let kStartTarget: UInt16 = 0x0802, kStartId: UInt16 = 0x8C2C, kStartType: UInt32 = 0x780840
    private let kScanTarget: UInt16 = 0x1B02, kScanId: UInt16 = 0x8C1A, kScanType: UInt32 = 0xAB0740

    /// 与 C++ Frame(target, id, type, payload) 同义: target = 发送方 | 接收方 << 8, type = flags | set << 8 | id << 16。
    private func coreFrame(_ target: UInt16, _ id: UInt16, _ type: UInt32, _ payload: Data) -> DumlFrame {
        DumlFrame(sender: UInt8(target & 0xFF), receiver: UInt8(target >> 8), seq: id, flags: UInt8(type & 0xFF),
                  cmdSet: UInt8((type >> 8) & 0xFF), cmdId: UInt8((type >> 16) & 0xFF), payload: payload)
    }

    private func packString(_ s: String) -> Data { Data([UInt8(s.utf8.count)]) + Data(s.utf8) }

    private func pairFrame() -> DumlFrame {
        let prefix = Data(" 284ae5b8d76b3375a04a6417ad71bea3".utf8)   // 33 字节固定前缀
        return coreFrame(kPairTarget, kPairId, kPairType, prefix + packString("mbln"))
    }

    private func setupWifiFrame(_ ssid: String, _ password: String) -> DumlFrame {
        coreFrame(kSetupWifiTarget, kSetupWifiId, kSetupWifiType, packString(ssid) + packString(password))
    }

    private var stopFrame: DumlFrame { coreFrame(kStopTarget, kStopId, kStopType, Data([0x01, 0x01, 0x1A, 0x00, 0x01, 0x02])) }
    private var confirmFrame: DumlFrame { coreFrame(kStopTarget, kStopId, kStopType, Data([0x01, 0x01, 0x1A, 0x00, 0x01, 0x01])) }
    private var prepareFrame: DumlFrame { coreFrame(kPrepareTarget, kPrepareId, kPrepareType, Data([0x1A])) }

    /// StationJoin 的帧: 发给 receiver, 序号从 1200 起, flags 0x40。
    private func stationFrame(_ receiver: UInt8, _ seq: UInt16, _ set: UInt8, _ id: UInt8, _ payload: [UInt8] = []) -> DumlFrame {
        DumlFrame(sender: 0x02, receiver: receiver, seq: seq, flags: 0x40, cmdSet: set, cmdId: id, payload: Data(payload))
    }

    // MARK: - 真机抓包(2026-11-30 Android 日志, 本 App 发出的原帧与相机原始回包)

    private let realPairTx = "553304c202079280400745203238346165356238643736623333373561303461363431376164373162656133046d626c6ece5a"
    private let realPairRx = "550f04a207029280c0074500016dd5"
    private let realStopTx = "551304030208c8ea40028e01011a0001029219"
    private let realStopRx = "550e04660802c8eac0028e005b92"
    private let realPrepareTx = "550e04660208128c4002e11a11df"
    private let realPrepareRx = "550e04660802128cc002e1002082"
    private let realSetupWifiRx = "550f04a20702198cc00747000037b0"
    private let realConfigureTx = "5513040302012d8c40028e01011a0001007516"
    private let realConfigureRx = "550e046601022d8cc0028ee372e7"
    private let realStartRx = "550e046608022c8cc00878006dc1"
    private let realConfirmTx = "551304030208c8ea40028e01011a000101092b"
    private let realScanTx = "550d0433021b1a8c4007abd98e"
    private let realScanRx = "550e046607021a8cc007ab006190"
    /// Action 5 Pro 启动推流(旧二进制载荷)。
    private let realStartBinaryTx = "555a042a02082c8c400878004a000a93180200030000003f0072746d703a2f2f3139322e3136382e332e32333a"
        + "31393337302f6c6976652f35663134386431353863613933643763636436376136643237643361353665637558"
    /// Pocket 4 启动推流(JSON 载荷)。
    private let realStartJsonTx = "55d304b702082c8c40087801c3000a9318020103000000b8007b22456e68616e63656452544d50223a74727565"
        + "2c22636f646563223a2248455643222c226f7269656e746174696f6e223a226c616e647363617065222c2272746d7041646472657373223a"
        + "2272746d703a5c2f5c2f3139322e3136382e332e32333a31393337305c2f6c6976655c2f3030316466323362326435616331303963316463"
        + "623332656635326461393435222c22737570706f727453746f704c697665223a66616c73652c2277617465726d61726b223a307d765c"
    /// 推流中状态包(电量 49)。
    private let realStatusRx = "552f046305027803000d0200de0e0000e3fdffff0000000000000000680100310000000000002004000000000159b5"
    /// Mimo 抓包里 Action 5 Pro 推来的单片 AP 列表(5 条)。
    private let realApListRx = "555b04ee0702bc004007ac011104001201010201004e45544745415236322d35470e01010201005456552d55362d"
        + "310e01010201005456552d55362d320e01010201005456552d55362d330e01010201005456552d55362d34121d"

    // MARK: - 工具

    private func bytes(_ hex: String) -> Data {
        var d = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            d.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    private func frame(_ hex: String, file: StaticString = #filePath, line: UInt = #line) -> DumlFrame {
        let data = bytes(hex)
        guard let (f, length) = DumlFrame.decode(data, at: 0), length == data.count else {
            XCTFail("抓包帧解不开 \(hex.prefix(30))", file: file, line: line)
            return DumlFrame(sender: 0, receiver: 0, seq: 0, flags: 0, cmdSet: 0, cmdId: 0, payload: Data())
        }
        return f
    }

    private func make(_ model: BleCameraModel, _ tweak: (inout BleCameraConfig) -> Void = { _ in }) -> BleCameraProtocol {
        var c = BleCameraConfig()
        c.model = model
        c.delays = .immediate
        tweak(&c)
        let p = BleCameraProtocol(config: c)
        _ = p.connect(now: 0)
        return p
    }

    private func notified(_ out: [BleOutput]) -> [Data] {
        out.compactMap { if case .notify(let d) = $0 { return d } else { return nil } }
    }

    private func decoded(_ out: [BleOutput]) -> [DumlFrame] {
        notified(out).compactMap { DumlFrame.decode($0, at: 0)?.0 }
    }

    private func events(_ out: [BleOutput]) -> [BleCameraEvent] {
        out.compactMap { if case .event(let e) = $0 { return e } else { return nil } }
    }

    private func errors(_ out: [BleOutput]) -> [String] {
        out.compactMap { if case .log(.error, let t) = $0 { return t } else { return nil } }
    }

    /// 只有一条回包时取出它的载荷。
    private func replyPayload(_ out: [BleOutput], file: StaticString = #filePath, line: UInt = #line) -> [UInt8]? {
        let frames = decoded(out)
        XCTAssertEqual(frames.count, 1, "应恰好一条回包", file: file, line: line)
        guard let f = frames.first else { return nil }
        XCTAssertTrue(f.isReply, "应为回包", file: file, line: line)
        return [UInt8](f.payload)
    }

    /// 照核心库 ReadWifiScanPart + ParseWifiScanResult 解 AP 列表推送。
    private func parseApList(_ payload: Data) -> (index: Int, total: Int, ssids: [String], attributes: [[UInt8]]) {
        let b = [UInt8](payload)
        var index = 1, total = 1
        if b.count >= 2 {
            let t = Int(b[1] >> 4), i = Int(b[1] & 0x0F)
            if t != 0, i != 0, i <= t { (index, total) = (i, t) }
        }
        var ssids: [String] = [], attributes: [[UInt8]] = []
        var i = 4
        while i < b.count {
            let length = Int(b[i])
            if length < 6 || i + length > b.count { break }
            attributes.append(Array(b[(i + 1)..<(i + 6)]))
            ssids.append(String(decoding: b[(i + 6)..<(i + length)], as: UTF8.self))
            i += length
        }
        return (index, total, ssids, attributes)
    }

    // MARK: - RTMP 推流链

    /// Action 5 Pro 走完整条推流链: 每条回包与真 Action 5 Pro 的原始回包逐字节一致。
    func testAction5ProRtmpFlowMatchesRealCameraBytes() {
        let p = make(.a5p)
        var out = p.receive(frame(realPairTx), now: 0)
        XCTAssertEqual(notified(out).map(\.hex), [realPairRx])
        XCTAssertEqual(events(out), [.paired(viaConfirmation: false)])

        XCTAssertEqual(notified(p.receive(frame(realStopTx), now: 0)).map(\.hex), [realStopRx])
        XCTAssertEqual(notified(p.receive(frame(realPrepareTx), now: 0)).map(\.hex), [realPrepareRx])

        out = p.receive(setupWifiFrame("TVU-Test", "secret123"), now: 0)
        XCTAssertEqual(notified(out).map(\.hex), [realSetupWifiRx])
        XCTAssertEqual(events(out), [.wifiSetup(ssid: "TVU-Test", password: "secret123", result: .success)])

        XCTAssertEqual(notified(p.receive(frame(realConfigureTx), now: 0)).map(\.hex), [realConfigureRx])

        // 新协议机型: 回了启动推流也不推, 等 confirm
        out = p.receive(frame(realStartBinaryTx), now: 0)
        XCTAssertEqual(notified(out).map(\.hex), [realStartRx])
        XCTAssertTrue(events(out).isEmpty)
        XCTAssertTrue(p.snapshot.waitingForConfirm)

        out = p.receive(frame(realConfirmTx), now: 0)
        XCTAssertEqual(notified(out).map(\.hex), [realStopRx], "confirm 借用 stop 的序号与命令, 回包同为 00")
        let expected = BleStreamRequest(url: "rtmp://192.168.3.23:19370/live/5f148d158ca93d7ccd67a6d27d3a56ec",
                                        resolution: .r1080p, resolutionByte: 0x0A, fps: 30, bitrateKbps: 6291,
                                        model: .a5p, format: .binary)
        XCTAssertEqual(events(out), [.startStreaming(expected)])
        XCTAssertTrue(errors(out).isEmpty)
        XCTAssertTrue(p.snapshot.streaming)
    }

    /// Pocket 4 走 JSON 载荷, 地址里的 \/ 要还原; 同样等 confirm。
    func testPocket4ParsesJsonStartStreamingAndWaitsForConfirm() {
        let p = make(.p4)
        _ = p.receive(pairFrame(), now: 0)
        _ = p.receive(stopFrame, now: 0)
        _ = p.receive(prepareFrame, now: 0)
        _ = p.receive(setupWifiFrame("office", "pw"), now: 0)
        var out = p.receive(frame(realStartJsonTx), now: 0)
        XCTAssertEqual(notified(out).map(\.hex), [realStartRx])
        XCTAssertTrue(events(out).isEmpty)
        XCTAssertTrue(errors(out).isEmpty, "\(errors(out))")

        out = p.receive(confirmFrame, now: 0)
        guard case .startStreaming(let request)? = events(out).first else { return XCTFail("应开始推流") }
        XCTAssertEqual(request.url, "rtmp://192.168.3.23:19370/live/001df23b2d5ac109c1dcb32ef52da945")
        XCTAssertEqual(request.format, .json)
        XCTAssertEqual(request.codec, "HEVC")
        XCTAssertEqual(request.enhancedRtmp, true)
        XCTAssertEqual(request.resolution, .r1080p)
        XCTAssertEqual(request.fps, 30)
        XCTAssertEqual(request.bitrateKbps, 6291)
        XCTAssertEqual(request.model, .p4)
    }

    /// Pocket 3 不发 configure、不追 confirm: 回启动推流的同时就开始推。载荷用 Moblin 的 OA4 测试向量。
    func testPocket3StartsStreamingWithoutConfirm() {
        let p = make(.p3)
        _ = p.receive(pairFrame(), now: 0)
        _ = p.receive(stopFrame, now: 0)
        _ = p.receive(prepareFrame, now: 0)
        _ = p.receive(setupWifiFrame("office", "pw"), now: 0)
        let payload = bytes("0031000a7017020003000000260072746d703a2f2f3131302e3134342e392e3234303a313933352f7075626c6973682f6c697665")
        let out = p.receive(coreFrame(kStartTarget, kStartId, kStartType, payload), now: 0)
        XCTAssertEqual(replyPayload(out), [0x00])
        let expected = BleStreamRequest(url: "rtmp://110.144.9.240:1935/publish/live", resolution: .r1080p,
                                        resolutionByte: 0x0A, fps: 30, bitrateKbps: 6000, model: .p3, format: .binary)
        XCTAssertEqual(events(out), [.startStreaming(expected)])
        XCTAssertTrue(errors(out).isEmpty, "\(errors(out))")
    }

    /// 载荷格式与机型不符: 照回 00(App 只认序号), 但不推流并报错。
    func testStartStreamingFormatMismatchDoesNotStream() {
        let p4 = make(.p4)
        _ = p4.receive(prepareFrame, now: 0)
        var out = p4.receive(frame(realStartBinaryTx), now: 0)
        XCTAssertEqual(replyPayload(out), [0x00])
        out += p4.receive(confirmFrame, now: 0)
        XCTAssertTrue(events(out).isEmpty)
        XCTAssertFalse(errors(out).isEmpty)

        let p3 = make(.p3)
        _ = p3.receive(prepareFrame, now: 0)
        out = p3.receive(frame(realStartJsonTx), now: 0)
        XCTAssertEqual(replyPayload(out), [0x00])
        XCTAssertTrue(events(out).isEmpty)
        XCTAssertFalse(errors(out).isEmpty)
    }

    /// 推流中每秒推状态包, 格式与真机一致, App 从载荷第 20 字节取电量; 停止后不再推。
    func testStatusPushCarriesBatteryUntilStopped() {
        XCTAssertEqual(BleCameraProtocol.deviceStatusFrame(seq: 0x0378, battery: 49).hex, realStatusRx)

        let p = make(.p3) { $0.batteryPercent = 77 }
        _ = p.receive(prepareFrame, now: 0)
        let payload = bytes("0031000a7017020003000000260072746d703a2f2f3131302e3134342e392e3234303a313933352f7075626c6973682f6c697665")
        _ = p.receive(coreFrame(kStartTarget, kStartId, kStartType, payload), now: 10)
        XCTAssertTrue(p.poll(now: 10.5).isEmpty)

        let pushes = decoded(p.poll(now: 11))
        XCTAssertEqual(pushes.count, 1)
        guard let status = pushes.first else { return }
        // 核心库: type == 0x020D00 且载荷 ≥ 21 字节才取电量
        XCTAssertEqual(status.flags, 0x00)
        XCTAssertEqual(status.cmdSet, 0x0D)
        XCTAssertEqual(status.cmdId, 0x02)
        XCTAssertGreaterThanOrEqual(status.payload.count, BlePayload.batteryOffset + 1)
        XCTAssertEqual([UInt8](status.payload)[BlePayload.batteryOffset], 77)
        XCTAssertEqual(decoded(p.poll(now: 12)).count, 1)

        let out = p.receive(stopFrame, now: 12.2)
        XCTAssertEqual(replyPayload(out), [0x00])
        XCTAssertEqual(events(out), [.stopStreaming])
        XCTAssertTrue(p.poll(now: 20).isEmpty)
    }

    /// 会话开头的停流是清残留: 回包照回, 但不算"停止推流"事件。
    func testCleanupStopIsNotAStopEvent() {
        let p = make(.a5p)
        let out = p.receive(stopFrame, now: 0)
        XCTAssertEqual(replyPayload(out), [0x00])
        XCTAssertTrue(events(out).isEmpty)
    }

    /// RTMP 推流链的配网失败码。
    func testRtmpWifiSetupFailureCodes() {
        for (result, payload) in [(BleWifiJoinResult.wrongPassword, [UInt8]([0x01, 0x01])),
                                  (.networkNotFound, [0x01, 0xFF])] {
            let p = make(.a5p) { $0.wifiJoinResult = result }
            _ = p.receive(prepareFrame, now: 0)
            let out = p.receive(setupWifiFrame("office", "bad"), now: 0)
            XCTAssertEqual(replyPayload(out), payload)
            XCTAssertEqual(events(out), [.wifiSetup(ssid: "office", password: "bad", result: result)])
        }
        let silent = make(.a5p) { $0.wifiJoinResult = .noReply }
        _ = silent.receive(prepareFrame, now: 0)
        XCTAssertTrue(notified(silent.receive(setupWifiFrame("office", "x"), now: 0)).isEmpty)
        XCTAssertTrue(notified(silent.poll(now: 100)).isEmpty)
    }

    /// 回包延迟按设置走: 配网默认 4 秒才回。
    func testRealisticDelaysHoldRepliesBack() {
        var c = BleCameraConfig()
        c.model = .p3
        let p = BleCameraProtocol(config: c)
        _ = p.connect(now: 0)
        XCTAssertTrue(notified(p.receive(pairFrame(), now: 0)).isEmpty)
        XCTAssertEqual(p.nextDue ?? -1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(decoded(p.poll(now: 0.1)).first?.payload, Data([0x00, 0x01]))
        _ = p.receive(prepareFrame, now: 1)
        XCTAssertTrue(p.poll(now: 3.4).isEmpty)
        XCTAssertEqual(decoded(p.poll(now: 3.5)).count, 1)
        _ = p.receive(setupWifiFrame("office", "pw"), now: 4)
        XCTAssertTrue(p.poll(now: 7.9).isEmpty)
        XCTAssertEqual(decoded(p.poll(now: 8)).first?.payload, Data([0x00, 0x00]))
    }

    // MARK: - 配对确认

    /// 首次配对: 回 00 02, 过一会儿相机发 07/46; App 原序号回 [00] 即确认。之后重连记得已配对。
    func testPairingConfirmationOnceThenRemembered() {
        var c = BleCameraConfig()
        c.pairing = .confirmOnce
        c.delays = .immediate
        c.delays.pairMs = 100
        c.delays.confirmRequestMs = 3000
        let p = BleCameraProtocol(config: c)
        _ = p.connect(now: 0)

        XCTAssertTrue(notified(p.receive(pairFrame(), now: 0)).isEmpty)
        XCTAssertEqual(decoded(p.poll(now: 0.1)).first?.payload, Data([0x00, 0x02]))
        XCTAssertTrue(p.snapshot.awaitingConfirmation)
        XCTAssertTrue(decoded(p.poll(now: 3.0)).isEmpty)

        let out = p.poll(now: 3.2)
        guard let request = decoded(out).first else { return XCTFail("应发 07/46") }
        XCTAssertEqual(request.flags, 0x40)
        XCTAssertEqual(request.sender, 0x07)
        XCTAssertEqual(request.receiver, 0x02)
        XCTAssertEqual(request.cmdSet, 0x07)
        XCTAssertEqual(request.cmdId, 0x46)
        XCTAssertEqual(events(out), [.paired(viaConfirmation: true)])

        // 核心库 LinkBS: Frame(kPairTarget, 原序号, 0x4607C0, [00])
        let answer = p.receive(coreFrame(kPairTarget, request.seq, 0x4607C0, Data([0x00])), now: 3.5)
        XCTAssertTrue(errors(answer).isEmpty)
        XCTAssertTrue(errors(p.poll(now: 20)).isEmpty, "应答了就不该再报没应答")

        _ = p.disconnect(now: 30)
        _ = p.connect(now: 31)
        XCTAssertEqual(decoded(p.receive(pairFrame(), now: 31) + p.poll(now: 31.2)).first?.payload, Data([0x00, 0x01]))
    }

    func testPairingConfirmationUnansweredIsReported() {
        let p = make(.p3) { $0.pairing = .confirmEveryTime }
        let out = p.receive(pairFrame(), now: 0)
        XCTAssertEqual(decoded(out).map { [UInt8]($0.payload) }, [[0x00, 0x02], []])
        XCTAssertTrue(errors(p.poll(now: 5.9)).isEmpty)
        XCTAssertFalse(errors(p.poll(now: 6)).isEmpty)

        _ = p.disconnect(now: 10)
        _ = p.connect(now: 11)
        XCTAssertEqual(decoded(p.receive(pairFrame(), now: 11)).first?.payload, Data([0x00, 0x02]), "每次都要确认")
    }

    func testNeverConfirmSendsNoConfirmationRequest() {
        let p = make(.p4) { $0.pairing = .neverConfirm }
        let out = p.receive(pairFrame(), now: 0) + p.poll(now: 1000)
        XCTAssertEqual(decoded(out).map { [UInt8]($0.payload) }, [[0x00, 0x02]])
        XCTAssertTrue(events(out).isEmpty)
    }

    func testWrongConfirmationAnswerIsReported() {
        let p = make(.p3) { $0.pairing = .confirmOnce }
        let request = decoded(p.receive(pairFrame(), now: 0)).last!
        let out = p.receive(coreFrame(kPairTarget, request.seq &+ 1, 0x4607C0, Data([0x00])), now: 1)
        XCTAssertFalse(errors(out).isEmpty)
    }

    // MARK: - Wi-Fi 扫描

    func testWifiScanRepliesThenPushesListCoreCanParse() {
        let p = make(.a5p)
        let out = p.receive(frame(realScanTx), now: 0)
        let frames = notified(out)
        XCTAssertEqual(frames.first?.hex, realScanRx, "回包来自 0x07, 与真机一致")
        XCTAssertEqual(frames.count, 2)
        guard frames.count == 2, let push = DumlFrame.decode(frames[1], at: 0)?.0 else { return }
        XCTAssertEqual(push.flags, 0x40)
        XCTAssertEqual(push.cmdSet, 0x07)
        XCTAssertEqual(push.cmdId, 0xAC)
        XCTAssertEqual(push.sender, 0x07)
        let parsed = parseApList(push.payload)
        XCTAssertEqual(parsed.total, 1)
        XCTAssertEqual(parsed.ssids, BleAccessPoint.defaults.map(\.ssid))
        XCTAssertEqual(parsed.attributes.first, [0x01, 0x01, 0x00, 0x01, 0x00])
        XCTAssertEqual(events(out), [.accessPointsPushed(count: BleAccessPoint.defaults.count, parts: 1)])
    }

    /// 用来验证 AP 列表格式的解析器本身对真机推送也解得对。
    func testApListParserMatchesRealCapture() {
        let push = frame(realApListRx)
        let parsed = parseApList(push.payload)
        XCTAssertEqual(parsed.ssids, ["NETGEAR62-5G", "TVU-U6-1", "TVU-U6-2", "TVU-U6-3", "TVU-U6-4"])
        XCTAssertEqual(parsed.total, 1)
    }

    func testApListSplitsIntoTwoParts() {
        let forced = BlePayload.accessPointLists(BleAccessPoint.defaults, forceSplit: true)
        XCTAssertEqual(forced.count, 2)
        XCTAssertEqual(forced.map { [UInt8]($0)[1] }, [0x21, 0x22])
        XCTAssertEqual(forced.flatMap { parseApList($0).ssids }, BleAccessPoint.defaults.map(\.ssid))

        // 真机在一帧装不下时才拆: 60 条长名一定拆, 每帧不超过 DUML 上限
        let many = (0..<60).map { BleAccessPoint(ssid: "OsmoSim-Long-Network-Name-\($0)") }
        let parts = BlePayload.accessPointLists(many)
        XCTAssertGreaterThanOrEqual(parts.count, 2)
        for (i, part) in parts.enumerated() {
            XCTAssertLessThanOrEqual(part.count + 13, 1000)
            let parsed = parseApList(part)
            XCTAssertEqual(parsed.index, i + 1)
            XCTAssertEqual(parsed.total, parts.count)
        }
        XCTAssertEqual(parts.flatMap { parseApList($0).ssids }, many.map(\.ssid))

        let p = make(.p3) { $0.splitAccessPointList = true }
        let out = p.receive(frame(realScanTx), now: 0)
        XCTAssertEqual(notified(out).count, 3)
        XCTAssertEqual(events(out), [.accessPointsPushed(count: BleAccessPoint.defaults.count, parts: 2)])
    }

    // MARK: - 低延迟入网(StationJoin)

    /// Pocket 3 / Action 5 Pro: 身份照回, 角色查不了回 E0, 切 STA 回单字节 00, 入网回 00 00。
    func testStationJoinForModelsWithoutRoleQuery() {
        for model in [BleCameraModel.p3, .a5p] {
            let p = make(model)
            _ = p.receive(pairFrame(), now: 0)
            // 保活: 发给 0xF0, 不回
            XCTAssertTrue(notified(p.receive(stationFrame(0xF0, 0x802B, 0x00, 0x2B, [0x01, 0x01]), now: 0)).isEmpty)

            let identity = p.receive(stationFrame(0x07, 1200, 0x07, 0x07), now: 0)
            XCTAssertEqual(notified(identity).map(\.hex), [DumlFrame(sender: 0x07, receiver: 0x02, seq: 1200, flags: 0xC0,
                cmdSet: 0x07, cmdId: 0x07, payload: Data([0x00, 0x0C]) + Data("OsmoSim-0001".utf8)).encode().hex])
            XCTAssertEqual(replyPayload(p.receive(stationFrame(0x08, 1201, 0x02, 0xE1, [0x01]), now: 0)), [0x00])
            XCTAssertEqual(replyPayload(p.receive(stationFrame(0x07, 1202, 0x07, 0x39, [0x00]), now: 0)), [0xE0], "\(model)")
            XCTAssertEqual(replyPayload(p.receive(stationFrame(0x07, 1203, 0x07, 0x48, [0x01]), now: 0)), [0x00], "\(model)")

            let join = p.receive(stationFrame(0x07, 1204, 0x07, 0x47, [UInt8](packString("office") + packString("secret-pw"))), now: 0)
            XCTAssertEqual(replyPayload(join), [0x00, 0x00])
            XCTAssertEqual(events(join), [.stationJoined(ssid: "office")])
            XCTAssertEqual(p.snapshot.keepalives, 1)
        }
    }

    /// Pocket 4: 角色先读 00 00(AP), 切 STA 回 00 00, 稍后轮询读回 00 01; 之后再入网直接报 00 01。
    func testStationJoinForPocket4ReadsRoleBack() {
        let p = make(.p4) {
            $0.delays.switchStationMs = 300
            $0.delays.roleSwitchMs = 1000
        }
        _ = p.receive(pairFrame(), now: 0)
        XCTAssertEqual(replyPayload(p.receive(stationFrame(0x07, 1203, 0x07, 0x39, [0x00]), now: 0)), [0x00, 0x00])
        XCTAssertTrue(notified(p.receive(stationFrame(0x07, 1204, 0x07, 0x48, [0x01]), now: 0)).isEmpty)
        XCTAssertEqual(replyPayload(p.poll(now: 0.3)), [0x00, 0x00])
        XCTAssertEqual(replyPayload(p.receive(stationFrame(0x07, 1205, 0x07, 0x39, [0x00]), now: 0.5)), [0x00, 0x00],
                       "切换还没完成")
        _ = p.poll(now: 1.4)
        XCTAssertEqual(replyPayload(p.receive(stationFrame(0x07, 1206, 0x07, 0x39, [0x00]), now: 2.5)), [0x00, 0x01])
        let join = p.receive(stationFrame(0x07, 1207, 0x07, 0x47, [UInt8](packString("office") + packString("pw"))), now: 12)
        XCTAssertEqual(replyPayload(join), [0x00, 0x00])
        XCTAssertEqual(events(join), [.stationJoined(ssid: "office")])

        // 断开再来: 相机已是 STA
        _ = p.disconnect(now: 20)
        _ = p.connect(now: 21)
        XCTAssertEqual(replyPayload(p.receive(stationFrame(0x07, 1203, 0x07, 0x39, [0x00]), now: 21)), [0x00, 0x01])
    }

    func testStationJoinFailureCodes() {
        let cases: [(BleWifiJoinResult, [UInt8]?, BleCameraEvent?)] = [
            (.wrongPassword, [0x01, 0x01], .stationJoinFailed(ssid: "office", result: .wrongPassword)),
            (.networkNotFound, [0x01, 0xFF], .stationJoinFailed(ssid: "office", result: .networkNotFound)),
            (.alreadyOnNetwork, [0x00, 0x00, 0x00], .stationJoined(ssid: "office")),
            (.noReply, nil, nil),
        ]
        for (result, payload, event) in cases {
            let p = make(.p3) { $0.wifiJoinResult = result }
            let request = stationFrame(0x07, 1210, 0x07, 0x47, [UInt8](packString("office") + packString("pw")))
            // 找不到网络时 App 隔 5 秒重试, 共 3 次: 每次都照样回
            for attempt in 0..<(result == .networkNotFound ? 3 : 1) {
                let out = p.receive(request, now: Double(attempt) * 5) + p.poll(now: Double(attempt) * 5 + 100)
                XCTAssertEqual(decoded(out).map { [UInt8]($0.payload) }, payload.map { [$0] } ?? [], "\(result)")
                XCTAssertEqual(events(out), event.map { [$0] } ?? [], "\(result)")
            }
        }
    }

    // MARK: - 其它

    func testUnknownCommandIsLoggedNotAnswered() {
        let p = make(.p3)
        let out = p.receive(stationFrame(0x1C, 1300, 0x53, 0x10, [0x01]), now: 0)
        XCTAssertTrue(notified(out).isEmpty)
        XCTAssertTrue(out.contains { if case .log(.command, let t) = $0 { return t.contains("未知命令") } else { return false } })
    }

    /// 断开后, 未到点的回包作废, 不会发给下一个连上的 App。
    func testDisconnectDropsPendingReplies() {
        var c = BleCameraConfig()
        let p = BleCameraProtocol(config: c)
        _ = p.connect(now: 0)
        _ = p.receive(pairFrame(), now: 0)
        _ = p.disconnect(now: 0.05)
        _ = p.connect(now: 0.06)
        XCTAssertTrue(notified(p.poll(now: 10)).isEmpty)
        c.model = .p4
        p.update(config: c)
        XCTAssertEqual(p.config.model, .p4)
    }

    func testAdvertisedNameFormatAndPartialConfigPatch() throws {
        var c = BleCameraConfig()
        XCTAssertEqual(c.advertisedName, "OsmoSim-P3-0001")
        c.model = .a5p
        c.id = "0042"
        XCTAssertEqual(c.advertisedName, "OsmoSim-A5P-0042")

        let patched = try BleCameraConfig().merged(withJSON: Data(#"{"model":"P4","delays":{"pairMs":5}}"#.utf8))
        XCTAssertEqual(patched.model, .p4)
        XCTAssertEqual(patched.delays.pairMs, 5)
        XCTAssertEqual(patched.delays.prepareMs, BleReplyDelays().prepareMs)
        XCTAssertEqual(patched.cameraName, "OsmoSim-0001")
    }

    // MARK: - 拼帧

    func testAssemblerJoinsSplitWritesAndSeparatesStickyFrames() {
        let long = bytes(realStartJsonTx)
        var a = DumlStreamAssembler()
        XCTAssertTrue(a.append(long.prefix(100), now: 0).isEmpty)
        XCTAssertTrue(a.append(long.dropFirst(100).prefix(100), now: 0.1).isEmpty)
        XCTAssertEqual(a.append(long.dropFirst(200), now: 0.2), [long])

        let two = bytes(realStopTx) + bytes(realPrepareTx)
        XCTAssertEqual(a.append(two, now: 1), [bytes(realStopTx), bytes(realPrepareTx)])

        // 前面夹着脏字节(含一个假的 0x55)也能对齐到真帧
        XCTAssertEqual(a.append(Data([0x00, 0x55, 0x01, 0x02]) + bytes(realPairTx), now: 2), [bytes(realPairTx)])
        XCTAssertGreaterThan(a.droppedBytes, 0)
    }

    func testAssemblerDropsStaleHalfFrame() {
        let long = bytes(realStartJsonTx)
        var a = DumlStreamAssembler()
        XCTAssertTrue(a.append(long.prefix(50), now: 0).isEmpty)
        // 超过 1 秒, 半截作废; 新来的整帧照常解出
        XCTAssertEqual(a.append(bytes(realStopTx), now: 1.5), [bytes(realStopTx)])
        XCTAssertEqual(a.timeouts, 1)
        XCTAssertEqual(a.pendingBytes, 0)
    }
}
