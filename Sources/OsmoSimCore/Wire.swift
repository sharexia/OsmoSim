import Foundation

// MARK: - 字节工具

extension Data {
    mutating func appendU8(_ v: UInt8) { append(v) }
    mutating func appendU16LE(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func appendU24LE(_ v: UInt32) { append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF)); append(UInt8((v >> 16) & 0xFF)) }
    mutating func appendU32LE(_ v: UInt32) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF)); append(UInt8((v >> 16) & 0xFF)); append(UInt8(v >> 24))
    }

    func u8(_ i: Int) -> UInt8 { self[startIndex + i] }
    func u16LE(_ i: Int) -> UInt16 { UInt16(u8(i)) | (UInt16(u8(i + 1)) << 8) }
    func u24LE(_ i: Int) -> UInt32 { UInt32(u8(i)) | (UInt32(u8(i + 1)) << 8) | (UInt32(u8(i + 2)) << 16) }
    func u32LE(_ i: Int) -> UInt32 { u24LE(i) | (UInt32(u8(i + 3)) << 24) }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: - DJI CRC(与 App 的 TVUIRLDJICrc 同参数)

enum DJICrc {
    private static func reflect8(_ v: UInt8) -> UInt8 {
        var x = v
        x = ((x & 0xF0) >> 4) | ((x & 0x0F) << 4)
        x = ((x & 0xCC) >> 2) | ((x & 0x33) << 2)
        x = ((x & 0xAA) >> 1) | ((x & 0x55) << 1)
        return x
    }

    private static func reflect16(_ v: UInt16) -> UInt16 {
        var x = v
        x = ((x & 0xFF00) >> 8) | ((x & 0x00FF) << 8)
        x = ((x & 0xF0F0) >> 4) | ((x & 0x0F0F) << 4)
        x = ((x & 0xCCCC) >> 2) | ((x & 0x3333) << 2)
        x = ((x & 0xAAAA) >> 1) | ((x & 0x5555) << 1)
        return x
    }

    /// 多项式 0x31, 初值 0xEE, 输入输出反射。
    static func crc8<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        var crc: UInt8 = 0xEE
        for b in bytes {
            crc ^= reflect8(b)
            for _ in 0..<8 { crc = (crc & 0x80) != 0 ? (crc << 1) ^ 0x31 : crc << 1 }
        }
        return reflect8(crc)
    }

    /// 多项式 0x1021, 初值 0x496C, 输入输出反射。
    static func crc16<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        var crc: UInt16 = 0x496C
        for b in bytes {
            crc ^= UInt16(reflect8(b)) << 8
            for _ in 0..<8 { crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
        }
        return reflect16(crc)
    }
}

// MARK: - DUML 帧

/// DUML 帧: 55 | 长度 10 位 + 版本 1 | CRC8 | target(u16) | 序号(u16) | type(u24) | 载荷 | CRC16。
/// target = 发送方 | 接收方 << 8; type = 标志 | 命令集 << 8 | 命令 << 16(标志 0x80 = 回包)。
public struct DumlFrame: Equatable {
    public var sender: UInt8
    public var receiver: UInt8
    public var seq: UInt16
    public var flags: UInt8
    public var cmdSet: UInt8
    public var cmdId: UInt8
    public var payload: Data

    public init(sender: UInt8, receiver: UInt8, seq: UInt16, flags: UInt8, cmdSet: UInt8, cmdId: UInt8, payload: Data) {
        self.sender = sender
        self.receiver = receiver
        self.seq = seq
        self.flags = flags
        self.cmdSet = cmdSet
        self.cmdId = cmdId
        self.payload = payload
    }

    public var isReply: Bool { flags & 0x80 != 0 }
    public var command: String { String(format: "%02x/%02x", cmdSet, cmdId) }

    public func encode() -> Data {
        var d = Data()
        let total = 13 + payload.count
        d.appendU8(0x55)
        d.appendU8(UInt8(total & 0xFF))
        d.appendU8(UInt8(0x04 | ((total >> 8) & 0x03)))
        d.appendU8(DJICrc.crc8(d))
        d.appendU16LE(UInt16(sender) | (UInt16(receiver) << 8))
        d.appendU16LE(seq)
        d.appendU24LE(UInt32(flags) | (UInt32(cmdSet) << 8) | (UInt32(cmdId) << 16))
        d.append(payload)
        d.appendU16LE(DJICrc.crc16(d))
        return d
    }

    /// 从 data 的 offset 处解一帧; 成功返回帧与帧长。
    public static func decode(_ data: Data, at offset: Int) -> (DumlFrame, Int)? {
        guard offset + 13 <= data.count, data.u8(offset) == 0x55 else { return nil }
        let length = Int(data.u8(offset + 1)) | (Int(data.u8(offset + 2) & 0x03) << 8)
        guard length >= 13, offset + length <= data.count, (data.u8(offset + 2) >> 2) == 0x01 else { return nil }
        let start = data.startIndex + offset
        guard DJICrc.crc8(data[start..<(start + 3)]) == data.u8(offset + 3) else { return nil }
        guard DJICrc.crc16(data[start..<(start + length - 2)]) == data.u16LE(offset + length - 2) else { return nil }
        let target = data.u16LE(offset + 4)
        let type = data.u24LE(offset + 8)
        let frame = DumlFrame(sender: UInt8(target & 0xFF), receiver: UInt8(target >> 8),
                              seq: data.u16LE(offset + 6),
                              flags: UInt8(type & 0xFF), cmdSet: UInt8((type >> 8) & 0xFF), cmdId: UInt8(type >> 16),
                              payload: Data(data[(start + 11)..<(start + length - 2)]))
        return (frame, length)
    }

    /// 扫描 data 从 offset 起的全部 DUML 帧(跳过不认识的字节)。
    public static func scan(_ data: Data, from offset: Int) -> [DumlFrame] {
        var frames: [DumlFrame] = []
        var i = offset
        while i + 13 <= data.count {
            if data.u8(i) == 0x55, let (frame, length) = decode(data, at: i) {
                frames.append(frame)
                i += length
            } else {
                i += 1
            }
        }
        return frames
    }
}

// MARK: - UDP 9004 传输层

/// 包类型(传输头第 6 字节)。
public enum PacketType: UInt8 {
    case handshake = 0x00
    case telemetry = 0x01   // 34 字节为窗口; 更长的是窗口 + 状态推送
    case video = 0x02
    case reply = 0x03
    case ack = 0x04
    case command = 0x05
}

public enum Transport {
    /// 8 字节传输头: [u16 0x8000|总长][u16 会话][u16 传输序号][u8 包类型][u8 前 7 字节异或]。
    public static func header(type: UInt8, payloadLength: Int, session: UInt16, seq: UInt16) -> Data {
        var d = Data(capacity: 8 + payloadLength)
        d.appendU16LE(UInt16(0x8000 | ((8 + payloadLength) & 0x3FFF)))
        d.appendU16LE(session)
        d.appendU16LE(seq)
        d.appendU8(type)
        d.appendU8(d.reduce(0, ^))
        return d
    }

    public static func packet(type: PacketType, session: UInt16, seq: UInt16, payload: Data) -> Data {
        var d = header(type: type.rawValue, payloadLength: payload.count, session: session, seq: seq)
        d.append(payload)
        return d
    }

    public struct Parsed {
        public let session: UInt16
        public let seq: UInt16
        public let type: UInt8
        public let data: Data
    }

    public static func parse(_ data: Data) -> Parsed? {
        guard data.count >= 8 else { return nil }
        return Parsed(session: data.u16LE(2), seq: data.u16LE(4), type: data.u8(6), data: data)
    }
}

// MARK: - 设备地址

public enum DUMLAddress {
    public static let app: UInt8 = 0x02
    public static let camera: UInt8 = 0x01
    public static let wifi: UInt8 = 0x07
    public static let gimbal: UInt8 = 0x03
    public static let dm368Id1: UInt8 = 0x28
    public static let dm368Id2: UInt8 = 0x48
    public static let liveEncoder: UInt8 = 0x08
}
