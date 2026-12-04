import XCTest
@testable import OsmoSimCore

final class WireTests: XCTestCase {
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

    /// 真 Pocket 3 在 0x01 包里推来的 DUML 帧(2026-12-02 真机日志), CRC8 / CRC16 必须对得上。
    func testDecodesRealCameraFrames() {
        for hex in ["551204c70402964200042700800000002fbb", "551204c70402a84200042700800000003344"] {
            let data = bytes(hex)
            guard let (frame, length) = DumlFrame.decode(data, at: 0) else { return XCTFail("解不开 \(hex)") }
            XCTAssertEqual(length, data.count)
            XCTAssertEqual(frame.sender, 0x04)
            XCTAssertEqual(frame.receiver, 0x02)
            XCTAssertEqual(frame.encode(), data, "重新编码应逐字节一致")
        }
    }

    func testEncodeDecodeRoundTrip() {
        let frame = DumlFrame(sender: 0x07, receiver: 0x02, seq: 0xA001, flags: 0x80, cmdSet: 0x07, cmdId: 0x07,
                              payload: Data([0x00, 0x04]) + Data("Osmo".utf8))
        let encoded = frame.encode()
        XCTAssertEqual(DumlFrame.decode(encoded, at: 0)?.0, frame)
        XCTAssertEqual(DumlFrame.scan(Data([0xAA, 0x55, 0x01]) + encoded, from: 0), [frame])
    }

    /// 传输头与 App 的 TVUIRLDUMLTransportHeader 同格式: 真机 34 字节窗口包头 2280 ab6e 0000 01 66。
    func testTransportHeaderMatchesRealWindowPacket() {
        let header = Transport.header(type: 0x01, payloadLength: 26, session: 0x6EAB, seq: 0)
        XCTAssertEqual(header.hex, "2280ab6e00000166")
    }

    func testIdentityPayloadMatchesRealFormat() {
        var c = CameraConfig()
        c.name = "OsmoPocket3-8A12"
        XCTAssertEqual(c.identityPayload.hex, "00104f736d6f506f636b6574332d38413132")
    }

    func testRemoveParameterSets() {
        let au = bytes("0000000109f0" + "0000000167640028" + "0000000168ee3c80" + "0000000165888400")
        XCTAssertEqual(FakeCamera.removeParameterSets(au).hex, "0000000109f0" + "0000000165888400")
    }
}
