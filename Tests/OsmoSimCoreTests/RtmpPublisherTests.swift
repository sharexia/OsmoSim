import Network
import XCTest
@testable import OsmoSimCore

final class RtmpPublisherTests: XCTestCase {
    private func bytes(_ hex: String) -> Data {
        let clean = hex.filter { !$0.isWhitespace }
        var d = Data()
        var i = clean.startIndex
        while i < clean.endIndex {
            let j = clean.index(i, offsetBy: 2)
            d.append(UInt8(clean[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    // MARK: - AMF0

    func testAmf0CommandLayout() {
        let encoded = Amf0.encode([
            .string("connect"), .number(1),
            .object([Amf0Property("app", .string("live"))]),
            .null, .boolean(true),
        ])
        XCTAssertEqual(encoded.hex,
                       "020007636f6e6e656374" +           // "connect"
                       "003ff0000000000000" +             // 1.0
                       "03" + "0003617070" + "0200046c697665" + "000009" +
                       "05" + "0101")
        XCTAssertEqual(try Amf0.decode(encoded).count, 5)
    }

    func testAmf0EcmaArrayAndLongString() throws {
        let ecma = Amf0.encode([.ecmaArray([Amf0Property("width", .number(1920))])])
        XCTAssertEqual(ecma.hex, "08" + "00000001" + "0005" + "7769647468" + "00409e000000000000" + "000009")

        let long = String(repeating: "a", count: 70000)
        let encoded = Amf0.encode([.string(long)])
        XCTAssertEqual(encoded.prefix(5).hex, "0c00011170")
        XCTAssertEqual(try Amf0.decode(encoded), [.string(long)])
    }

    func testAmf0RoundTripOfServerReply() throws {
        let info = Amf0Value.object([
            Amf0Property("level", .string("status")),
            Amf0Property("code", .string("NetConnection.Connect.Success")),
            Amf0Property("nested", .strictArray([.number(1), .undefined, .date(1000)])),
        ])
        let values: [Amf0Value] = [.string("_result"), .number(1), .null, info]
        let decoded = try Amf0.decode(Amf0.encode(values))
        XCTAssertEqual(decoded, values)
        XCTAssertEqual(decoded[3]["code"]?.stringValue, "NetConnection.Connect.Success")
        XCTAssertThrowsError(try Amf0.decode(Data([0x02, 0x00, 0x09, 0x41])), "长度越界应报错")
    }

    // MARK: - FLV

    func testAnnexBSplit() {
        // 4 字节 / 3 字节起始码混用, 起始码前多出的零(trailing_zero_8bits)不算上一个 NAL 的
        let au = bytes("0000000109f0" + "000000016764001f" + "00" + "00000168ee3c80" + "0000000165888400")
        XCTAssertEqual(Flv.nalUnits(fromAnnexB: au).map(\.hex), ["09f0", "6764001f", "68ee3c80", "65888400"])
    }

    func testAvcSequenceHeaderLayout() {
        let sps = bytes("6764002aacd940")
        let pps = bytes("68ee3c80")
        let header = Flv.avcSequenceHeader(sps: sps, pps: pps)
        XCTAssertEqual(header.hex,
                       "1700000000" +                     // 关键帧 + AVC, 序列头, CTS 0
                       "0164002a" + "ff" + "e1" +         // version / profile / compat / level, NAL 长度 4, 1 个 SPS
                       "0007" + sps.hex + "01" + "0004" + pps.hex +
                       "fdf8f800")                        // High profile: 4:2:0, 8 bit, 0 个 SPS 扩展
        // Baseline 不带 High 扩展
        XCTAssertEqual(Flv.avcDecoderConfigurationRecord(sps: bytes("6742c01e"), pps: pps).count, 6 + 2 + 4 + 1 + 2 + 4)
    }

    func testAvcFrameLayout() {
        let key = Flv.avcVideoPacket(nalus: [bytes("65888400"), bytes("0601")], keyframe: true)
        XCTAssertEqual(key.hex, "1701000000" + "0000000465888400" + "000000020601")
        let inter = Flv.avcVideoPacket(nalus: [bytes("419a")], keyframe: false, compositionTimeMs: -1)
        XCTAssertEqual(inter.hex, "2701ffffff" + "00000002419a")
        XCTAssertEqual(Flv.avcEndOfSequence().hex, "1702000000")
    }

    func testAacLayout() {
        XCTAssertEqual(Flv.aacAudioSpecificConfig(sampleRate: 48000, channels: 2).hex, "1190")
        // 与 App 核心测试里的 AAC-LC / 44100 / 2ch 序列头 AF 00 12 10 一致
        XCTAssertEqual(Flv.aacSequenceHeader(audioSpecificConfig: Flv.aacAudioSpecificConfig(sampleRate: 44100, channels: 2)).hex,
                       "af001210")
        XCTAssertEqual(Flv.aacRawPacket(bytes("2110")).hex, "af012110")
    }

    func testOnMetaDataLayout() throws {
        let body = Flv.onMetaData([Amf0Property("width", .number(1920))])
        XCTAssertEqual(body.prefix(16 + 13).hex,
                       "02000d" + Data("@setDataFrame".utf8).hex + "02000a" + Data("onMetaData".utf8).hex)
        let values = try Amf0.decode(body)
        XCTAssertEqual(values[2]["width"]?.numberValue, 1920)
    }

    // MARK: - chunk

    func testChunkWriterHeaders() {
        var w = RtmpChunkWriter()
        let first = w.encode(csid: 3, typeId: 20, streamId: 0, timestamp: 0, body: Data([0xAA]))
        XCTAssertEqual(first.hex, "03" + "000000" + "000001" + "14" + "00000000" + "aa")
        // 同一 chunk stream 第二条: type 1, 只带时间增量 + 长度 + 类型
        let second = w.encode(csid: 3, typeId: 20, streamId: 0, timestamp: 40, body: Data([0xBB, 0xCC]))
        XCTAssertEqual(second.hex, "43" + "000028" + "000002" + "14" + "bbcc")
        // 换了 message stream id 必须回到 type 0(type 1 不带 stream id)
        let third = w.encode(csid: 3, typeId: 20, streamId: 1, timestamp: 40, body: Data([0xDD]))
        XCTAssertEqual(third.prefix(12).hex, "03" + "000028" + "000001" + "14" + "01000000")

        // 超过 chunk size 的部分用 type 3 续传
        var split = RtmpChunkWriter()
        let big = split.encode(csid: 5, typeId: 9, streamId: 1, timestamp: 0, body: Data(repeating: 1, count: 300))
        XCTAssertEqual(big.count, 12 + 128 + 1 + 128 + 1 + 44)
        XCTAssertEqual(big[12 + 128], 0xC5)
    }

    func testExtendedTimestampAlsoInContinuationChunks() {
        var w = RtmpChunkWriter()
        w.chunkSize = 4
        let out = w.encode(csid: 4, typeId: 8, streamId: 1, timestamp: 0x0100_0000, body: Data(repeating: 7, count: 6))
        XCTAssertEqual(out.hex, "04" + "ffffff" + "000006" + "08" + "01000000" + "01000000" + "07070707" +
                                "c4" + "01000000" + "0707")
    }

    func testChunkReaderRoundTripByteByByte() throws {
        var w = RtmpChunkWriter()
        var stream = w.encode(csid: 2, typeId: 1, streamId: 0, timestamp: 0, body: RtmpControl.u32Body(100))
        w.chunkSize = 100
        let originals = [
            RtmpMessage(csid: 3, typeId: 20, streamId: 0, timestamp: 0, body: Amf0.encode([.string("connect")])),
            RtmpMessage(csid: 5, typeId: 9, streamId: 1, timestamp: 0, body: Data((0..<450).map { UInt8($0 & 0xFF) })),
            RtmpMessage(csid: 5, typeId: 9, streamId: 1, timestamp: 33, body: Data(repeating: 9, count: 250)),
            RtmpMessage(csid: 4, typeId: 8, streamId: 1, timestamp: 21, body: Data(repeating: 8, count: 10)),
            RtmpMessage(csid: 5, typeId: 9, streamId: 1, timestamp: 0x0123_4567, body: Data(repeating: 3, count: 230)),
            RtmpMessage(csid: 70, typeId: 18, streamId: 1, timestamp: 5, body: Data([1, 2, 3])),      // 2 字节 basic header
            RtmpMessage(csid: 400, typeId: 18, streamId: 1, timestamp: 6, body: Data([4])),           // 3 字节 basic header
        ]
        for m in originals {
            stream.append(w.encode(csid: m.csid, typeId: m.typeId, streamId: m.streamId, timestamp: m.timestamp, body: m.body))
        }
        var reader = RtmpChunkReader()
        var got: [RtmpMessage] = []
        for byte in stream { got += try reader.push(Data([byte])) }
        XCTAssertEqual(reader.chunkSize, 100)
        XCTAssertEqual(got.first?.typeId, 1)
        XCTAssertEqual(Array(got.dropFirst()), originals)
    }

    // MARK: - 地址 / 音频

    func testUrlParsing() {
        let url = RtmpURL("rtmp://192.168.1.5:1935/live/abc-123")
        XCTAssertEqual(url?.host, "192.168.1.5")
        XCTAssertEqual(url?.port, 1935)
        XCTAssertEqual(url?.app, "live")
        XCTAssertEqual(url?.streamKey, "abc-123")
        XCTAssertEqual(url?.tcUrl, "rtmp://192.168.1.5:1935/live")
        XCTAssertEqual(RtmpURL("RTMP://phone.local/live/k/extra")?.streamKey, "k/extra")
        XCTAssertEqual(RtmpURL("rtmp://phone.local/live/k")?.port, 1935)
        XCTAssertEqual(RtmpURL("rtmp://[fe80::1]:8899/live/k")?.host, "fe80::1")
        XCTAssertEqual(RtmpURL("rtmp://[fe80::1]:8899/live/k")?.port, 8899)
        XCTAssertNil(RtmpURL("http://1.2.3.4/live/k"))
        XCTAssertNil(RtmpURL("rtmp://1.2.3.4/live"))
        XCTAssertNil(RtmpURL("rtmp://1.2.3.4:99999/live/k"))
    }

    func testBeepFollowsWallClockSecond() {
        // 第 0 个样点落在某秒的 .950: 前 50ms 静音, 之后 100ms 是"嘀"
        let tone = BeepTone(wallStart: 1_700_000_000.95)
        XCTAssertTrue(tone.render(from: 0, count: 2300).allSatisfy { $0 == 0 })
        let beep = tone.render(from: 2400 + 480, count: 480)     // 进入整秒 10~20ms
        XCTAssertGreaterThan(beep.map { abs(Int($0)) }.max() ?? 0, 10000)
        XCTAssertTrue(tone.render(from: 2400 + 4900, count: 1000).allSatisfy { $0 == 0 })
    }

    func testAacEncoderProducesRawFrames() throws {
        let encoder = try AacToneEncoder()
        let tone = BeepTone(wallStart: 0)
        var packets: [Data] = []
        for i in 0..<20 { packets += encoder.encode(tone.render(from: Int64(i * 1024), count: 1024)) }
        XCTAssertGreaterThanOrEqual(packets.count, 16, "前导延迟最多吃掉开头几帧")
        XCTAssertTrue(packets.allSatisfy { !$0.isEmpty && $0.count < 2048 })
        XCTAssertNotEqual(packets.first?.prefix(2), Data([0xFF, 0xF1]), "应是裸 AAC, 不带 ADTS 头")
        XCTAssertGreaterThan(encoder.leadingFrames, 0)
    }

    // MARK: - 回环: 真推流端 ↔ 测试内的最小 RTMP 服务端

    private func fastConfig() -> RtmpStreamConfig {
        var c = RtmpStreamConfig()
        c.width = 320
        c.height = 240
        c.fps = 20
        c.bitrateKbps = 400
        c.keyframeIntervalSeconds = 1
        c.noise = false
        c.reconnectDelaySeconds = 0.3
        c.setupTimeoutSeconds = 5
        return c
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return condition()
    }

    /// 一次会话应满足的协议顺序: connect → createStream → publish → onMetaData, 序列头先于帧, 首帧是关键帧。
    private func assertWellFormed(_ s: MiniRtmpServer.Session, port: UInt16, file: StaticString = #filePath, line: UInt = #line) {
        func first(_ e: String) -> Int { s.log.firstIndex(of: e) ?? Int.max }
        XCTAssertEqual(s.tcUrl, "rtmp://127.0.0.1:\(port)/live", file: file, line: line)
        XCTAssertEqual(s.streamKey, "osmo-key", file: file, line: line)
        XCTAssertLessThan(first("connect"), first("createStream"), file: file, line: line)
        XCTAssertLessThan(first("releaseStream"), first("createStream"), file: file, line: line)
        XCTAssertLessThan(first("createStream"), first("publish"), file: file, line: line)
        XCTAssertLessThan(first("publish"), first("meta"), file: file, line: line)
        XCTAssertLessThan(first("vh"), min(first("v"), first("vk")), "AVC 序列头应先于视频帧", file: file, line: line)
        XCTAssertLessThan(first("ah"), first("a"), "AAC 序列头应先于音频帧", file: file, line: line)
        XCTAssertLessThan(first("vk"), first("v"), "第一个视频帧应是关键帧", file: file, line: line)
        XCTAssertEqual(s.audioConfig?.hex, "1190", file: file, line: line)
        XCTAssertTrue(s.layoutOK, s.problems.joined(separator: "; "), file: file, line: line)
        XCTAssertEqual(s.videoTimestamps, s.videoTimestamps.sorted(), "视频时间戳应单调", file: file, line: line)
        XCTAssertEqual(s.audioTimestamps, s.audioTimestamps.sorted(), "音频时间戳应单调", file: file, line: line)
        XCTAssertLessThan(s.videoTimestamps.first ?? .max, 1000, "每条连接时间戳从 0 附近起", file: file, line: line)
    }

    func testPublishSequenceAndReconnectAfterServerClose() throws {
        let server = MiniRtmpServer()
        let port = try server.start()
        defer { server.stop() }
        let publisher = RtmpPublisher(config: fastConfig())
        defer { publisher.stop() }
        XCTAssertTrue(publisher.start(url: "rtmp://127.0.0.1:\(port)/live/osmo-key"))

        XCTAssertTrue(waitUntil(10) { server.session(0).map { $0.videoFrames >= 3 && $0.audioFrames >= 5 } ?? false },
                      "首条连接应推起来: \(server.session(0)?.log.prefix(20) ?? [])")
        assertWellFormed(server.session(0)!, port: port)

        server.closeCurrent()
        XCTAssertTrue(waitUntil(10) { server.session(1).map { $0.videoFrames >= 3 && $0.audioFrames >= 5 } ?? false },
                      "服务端关连接后应重连并重新推起来")
        assertWellFormed(server.session(1)!, port: port)

        let status = publisher.status()
        XCTAssertEqual(status.state, .streaming)
        XCTAssertGreaterThanOrEqual(status.reconnects, 1)
        XCTAssertGreaterThanOrEqual(status.publishes, 2)
        XCTAssertGreaterThan(status.bytesSent, 0)

        publisher.stop()
        XCTAssertTrue(waitUntil(3) { server.session(1)?.log.contains("deleteStream") ?? false }, "停止时应发 FCUnpublish / deleteStream")
    }

    func testStallDropAndRefuseReconnect() throws {
        let server = MiniRtmpServer()
        let port = try server.start()
        defer { server.stop() }
        let publisher = RtmpPublisher(config: fastConfig())
        defer { publisher.stop() }
        publisher.start(url: "rtmp://127.0.0.1:\(port)/live/osmo-key")
        XCTAssertTrue(waitUntil(10) { (server.session(0)?.videoFrames ?? 0) >= 3 })

        // 卡住: 连接不断, 音视频停; 结束后视频从关键帧接上
        publisher.stall(seconds: 0.8)
        Thread.sleep(forTimeInterval: 0.25)
        let frozen = server.session(0)!.log.count
        Thread.sleep(forTimeInterval: 0.35)
        XCTAssertEqual(server.session(0)!.log.count, frozen, "卡住期间不该再有媒体")
        XCTAssertEqual(server.sessionCount, 1)
        XCTAssertTrue(waitUntil(5) { (server.session(0)!.log.count) > frozen + 3 })
        let resumed = server.session(0)!.log[frozen...].first { $0 == "v" || $0 == "vk" }
        XCTAssertEqual(resumed, "vk", "卡住结束后第一帧应是关键帧")

        // 主动断开 + 1 秒内拒绝重连
        publisher.refuseReconnect(seconds: 1.0)
        publisher.dropConnection()
        Thread.sleep(forTimeInterval: 0.7)
        XCTAssertEqual(server.sessionCount, 1, "拒绝重连期间不该有新连接")
        XCTAssertTrue(waitUntil(5) { (server.session(1)?.videoFrames ?? 0) >= 3 }, "拒绝期过后应重连")
        assertWellFormed(server.session(1)!, port: port)
        XCTAssertEqual(publisher.status().reconnects, 1)
    }
}

// MARK: - 测试内的最小 RTMP 服务端

/// 只够把推流端的状态机走完并记录收到了什么。应答序列照抄 App 的 TVUGORtmpSession:
/// connect → WindowAck(500000) + SetPeerBandwidth + SetChunkSize(65536) + _result; createStream → _result(1);
/// publish → onStatus(NetStream.Publish.Start)。tcUrl 路径不是 /live 就断开, 同样照抄。
final class MiniRtmpServer: @unchecked Sendable {
    final class Session {
        var log: [String] = []
        var tcUrl: String?
        var streamKey: String?
        var audioConfig: Data?
        var videoFrames = 0
        var audioFrames = 0
        var videoTimestamps: [UInt32] = []
        var audioTimestamps: [UInt32] = []
        var problems: [String] = []
        var layoutOK: Bool { problems.isEmpty }
    }

    private final class Conn {
        let nw: NWConnection
        let session = Session()
        var buffer = Data()
        var sentS0S1S2 = false
        var handshakeDone = false
        var reader = RtmpChunkReader()
        var writer = RtmpChunkWriter()
        init(_ nw: NWConnection) { self.nw = nw }
    }

    private let queue = DispatchQueue(label: "osmosim.test.rtmp-server")
    private var listener: NWListener?
    private var current: Conn?
    private var sessions: [Session] = []

    func start() throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
        listener.start(queue: queue)
        self.listener = listener
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw NSError(domain: "MiniRtmpServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "监听没起来"])
        }
        return port
    }

    func stop() {
        queue.sync {
            current?.nw.cancel()
            listener?.cancel()
        }
    }

    func closeCurrent() {
        queue.sync { current?.nw.cancel() }
    }

    func session(_ index: Int) -> Session? {
        queue.sync { index < sessions.count ? sessions[index] : nil }
    }

    var sessionCount: Int { queue.sync { sessions.count } }

    private func accept(_ nw: NWConnection) {
        current?.nw.cancel()
        let conn = Conn(nw)
        current = conn
        sessions.append(conn.session)
        nw.start(queue: queue)
        receive(conn)
    }

    private func receive(_ conn: Conn) {
        conn.nw.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.handle(conn, data) }
            if done || error != nil { return }
            self.receive(conn)
        }
    }

    private func send(_ conn: Conn, _ data: Data) {
        conn.nw.send(content: data, completion: .idempotent)
    }

    private func handle(_ conn: Conn, _ data: Data) {
        var payload = data
        if !conn.handshakeDone {
            conn.buffer.append(data)
            if !conn.sentS0S1S2, conn.buffer.count >= 1 + 1536 {
                let c0c1 = conn.buffer.prefix(1537)
                if c0c1.first != 3 { conn.session.problems.append("C0 != 3") }
                var reply = Data([3])
                reply.append(Data(count: 1536))                 // S1
                reply.append(c0c1.dropFirst())                  // S2 = C1 回声
                send(conn, reply)
                conn.sentS0S1S2 = true
                conn.buffer.removeFirst(1537)
            }
            guard conn.sentS0S1S2, conn.buffer.count >= 1536 else { return }
            conn.buffer.removeFirst(1536)                       // C2
            conn.handshakeDone = true
            payload = conn.buffer
            conn.buffer = Data()
        }
        do {
            for m in try conn.reader.push(payload) { handleMessage(conn, m) }
        } catch {
            conn.session.problems.append("chunk 解析失败: \(error)")
            conn.nw.cancel()
        }
    }

    private func reply(_ conn: Conn, csid: UInt32, type: RtmpMessageType, streamId: UInt32 = 0, _ body: Data) {
        send(conn, conn.writer.encode(csid: csid, typeId: type.rawValue, streamId: streamId, timestamp: 0, body: body))
    }

    private func handleMessage(_ conn: Conn, _ m: RtmpMessage) {
        let s = conn.session
        let b = [UInt8](m.body)
        switch m.typeId {
        case RtmpMessageType.amf0Command.rawValue:
            guard let values = try? Amf0.decode(m.body), let name = values.first?.stringValue else {
                s.problems.append("命令解不开")
                return
            }
            s.log.append(name)
            let txn = values.count > 1 ? values[1] : .number(0)
            switch name {
            case "connect":
                s.tcUrl = values.count > 2 ? values[2]["tcUrl"]?.stringValue : nil
                guard let url = s.tcUrl, url.hasSuffix("/live") else {
                    s.problems.append("tcUrl 路径不是 /live")
                    conn.nw.cancel()
                    return
                }
                reply(conn, csid: 2, type: .windowAckSize, RtmpControl.u32Body(500_000))
                reply(conn, csid: 2, type: .setPeerBandwidth, RtmpControl.setPeerBandwidth(10_000_000))
                reply(conn, csid: 2, type: .setChunkSize, RtmpControl.u32Body(65536))
                conn.writer.chunkSize = 65536
                let info = Amf0Value.object([Amf0Property("level", .string("status")),
                                             Amf0Property("code", .string("NetConnection.Connect.Success"))])
                reply(conn, csid: m.csid, type: .amf0Command, Amf0.encode([.string("_result"), txn, .null, info]))
            case "createStream":
                reply(conn, csid: m.csid, type: .amf0Command, Amf0.encode([.string("_result"), txn, .null, .number(1)]))
            case "publish":
                s.streamKey = values.count > 3 ? values[3].stringValue : nil
                let info = Amf0Value.object([Amf0Property("level", .string("status")),
                                             Amf0Property("code", .string("NetStream.Publish.Start"))])
                reply(conn, csid: m.csid, type: .amf0Command, streamId: m.streamId,
                      Amf0.encode([.string("onStatus"), txn, .null, info]))
            default:
                break
            }
        case RtmpMessageType.amf0Data.rawValue:
            let values = (try? Amf0.decode(m.body)) ?? []
            if values.first?.stringValue == "@setDataFrame", values.count > 2, values[1].stringValue == "onMetaData" {
                s.log.append("meta")
            } else {
                s.problems.append("数据消息不是 @setDataFrame onMetaData")
            }
        case RtmpMessageType.video.rawValue:
            guard b.count >= 5, b[0] & 0x0F == 7 else {
                s.problems.append("视频不是 AVC")
                return
            }
            if b[1] == 0 {
                s.log.append("vh")
                if b.count < 11 || b[5] != 1 || b[10] & 0x1F != 1 { s.problems.append("avcC 结构不对") }
            } else if b[1] == 1 {
                let key = b[0] >> 4 == 1
                s.log.append(key ? "vk" : "v")
                s.videoFrames += 1
                s.videoTimestamps.append(m.timestamp)
                // NAL 长度字段之和必须正好用完消息体
                var i = 5
                var types: [UInt8] = []
                while i + 4 < b.count {
                    let n = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
                    types.append(b[i + 4] & 0x1F)
                    i += 4 + max(1, n)
                }
                if i != b.count { s.problems.append("NAL 长度与消息体对不上") }
                if types.contains(where: { [7, 8, 9].contains($0) }) { s.problems.append("帧里带了参数集 / AUD: \(types)") }
                if key != types.contains(5) { s.problems.append("关键帧标志与 IDR 不符: key=\(key) \(types)") }
            }
        case RtmpMessageType.audio.rawValue:
            guard b.count >= 2, b[0] == 0xAF else {
                s.problems.append("音频不是 AAC")
                return
            }
            if b[1] == 0 {
                s.log.append("ah")
                s.audioConfig = Data(b[2...])
            } else {
                s.log.append("a")
                s.audioFrames += 1
                s.audioTimestamps.append(m.timestamp)
            }
        default:
            break
        }
    }
}
