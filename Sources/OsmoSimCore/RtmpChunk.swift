import Foundation

/// RTMP 消息类型(只列推流端会收发的)。
enum RtmpMessageType: UInt8 {
    case setChunkSize = 1
    case abort = 2
    case acknowledgement = 3
    case userControl = 4
    case windowAckSize = 5
    case setPeerBandwidth = 6
    case audio = 8
    case video = 9
    case amf3Data = 15
    case amf3Command = 17
    case amf0Data = 18
    case amf0Command = 20
    case aggregate = 22
}

/// 一条完整的 RTMP 消息(已由若干 chunk 拼好)。timestamp 是累加后的绝对值。
struct RtmpMessage: Equatable {
    var csid: UInt32
    var typeId: UInt8
    var streamId: UInt32
    var timestamp: UInt32
    var body: Data
}

enum RtmpHandshake {
    static let version: UInt8 = 3
    static let packetLength = 1536

    /// C0 + C1: 版本号 + 4 字节时间 + 4 字节零 + 1528 字节随机。简单握手, 不做 Flash 那套摘要校验。
    static func c0c1(time: UInt32 = 0) -> Data {
        var w = RtmpByteWriter(capacity: 1 + packetLength)
        w.u8(version)
        w.u32(time)
        w.u32(0)
        w.bytes((0..<(packetLength - 8)).map { _ in UInt8.random(in: 0...255) })
        return w.data
    }
}

/// 把消息切成 chunk。
///
/// 每条 chunk stream 的第一条消息用 type 0(绝对时间戳), 之后用 type 1(时间增量 + 长度 + 类型),
/// 超过 chunk size 的部分用 type 3 续传。与 Moblin / librtmp 的做法一致。
/// 时间戳(或增量)≥ 0xFFFFFF 时写扩展时间戳, 而且每个 type 3 续传 chunk 也要带上(App 的解析器按这个读)。
struct RtmpChunkWriter {
    static let extendedMarker: UInt32 = 0xFFFFFF

    var chunkSize = 128
    private var last: [UInt32: (timestamp: UInt32, streamId: UInt32)] = [:]

    mutating func encode(csid: UInt32, typeId: UInt8, streamId: UInt32, timestamp: UInt32, body: Data) -> Data {
        let size = max(1, chunkSize)
        var w = RtmpByteWriter(capacity: body.count + 18 + body.count / size * 5)
        let previous = last[csid]
        let useDelta = previous.map { $0.streamId == streamId && timestamp >= $0.timestamp } ?? false
        let field = useDelta ? timestamp - previous!.timestamp : timestamp
        let extended = field >= Self.extendedMarker

        writeBasicHeader(&w, fmt: useDelta ? 1 : 0, csid: csid)
        w.u24(extended ? Self.extendedMarker : field)
        w.u24(UInt32(body.count))
        w.u8(typeId)
        if !useDelta { w.u32LE(streamId) }
        if extended { w.u32(field) }

        var offset = body.startIndex
        let first = min(size, body.count)
        w.bytes(body[offset..<offset + first])
        offset += first
        while offset < body.endIndex {
            writeBasicHeader(&w, fmt: 3, csid: csid)
            if extended { w.u32(field) }
            let take = min(size, body.endIndex - offset)
            w.bytes(body[offset..<offset + take])
            offset += take
        }
        last[csid] = (timestamp, streamId)
        return w.data
    }

    private func writeBasicHeader(_ w: inout RtmpByteWriter, fmt: UInt8, csid: UInt32) {
        switch csid {
        case 2...63:
            w.u8(fmt << 6 | UInt8(csid))
        case 64...319:
            w.u8(fmt << 6)
            w.u8(UInt8(csid - 64))
        default:
            let v = csid - 64
            w.u8(fmt << 6 | 1)
            w.u8(UInt8(v & 0xFF))
            w.u8(UInt8((v >> 8) & 0xFF))
        }
    }
}

/// 增量解析 chunk 流, 拼出完整消息。四种消息头、1~3 字节 basic header、扩展时间戳都认。
///
/// SetChunkSize 在这里就地生效: 交给调用方再设回来会晚一拍, 同一批字节里紧跟着的 chunk 就按旧值切错了。
struct RtmpChunkReader {
    struct ProtocolError: Error, CustomStringConvertible {
        let description: String
    }

    private(set) var chunkSize = 128
    var maxMessageLength = 16 << 20

    private struct StreamState {
        var timestamp: UInt32 = 0
        var delta: UInt32 = 0
        var length = 0
        var typeId: UInt8 = 0
        var streamId: UInt32 = 0
        var extended = false
        var hasHeader = false
        var body = Data()
    }

    private var buffer: [UInt8] = []
    private var streams: [UInt32: StreamState] = [:]

    mutating func push(_ data: Data) throws -> [RtmpMessage] {
        buffer.append(contentsOf: data)
        var messages: [RtmpMessage] = []
        var index = 0
        while let (consumed, message) = try parseChunk(at: index) {
            index += consumed
            guard let message else { continue }
            if message.typeId == RtmpMessageType.setChunkSize.rawValue, message.body.count >= 4 {
                let b = [UInt8](message.body.prefix(4))
                let value = (UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])) & 0x7FFF_FFFF
                guard value >= 1 else { throw ProtocolError(description: "SetChunkSize 为 0") }
                chunkSize = Int(value)
            }
            messages.append(message)
        }
        if index > 0 { buffer.removeFirst(index) }
        return messages
    }

    /// 解析从 start 开始的一个 chunk。字节不够返回 nil 且不改任何状态(下次带着更多字节重来)。
    private mutating func parseChunk(at start: Int) throws -> (Int, RtmpMessage?)? {
        let available = buffer.count
        var i = start
        guard i < available else { return nil }
        let b0 = buffer[i]
        i += 1
        let fmt = Int(b0 >> 6)
        var csid = UInt32(b0 & 0x3F)
        if csid == 0 {
            guard i + 1 <= available else { return nil }
            csid = 64 + UInt32(buffer[i])
            i += 1
        } else if csid == 1 {
            guard i + 2 <= available else { return nil }
            csid = 64 + UInt32(buffer[i]) + UInt32(buffer[i + 1]) << 8
            i += 2
        }

        let headerLength = [11, 7, 3, 0][fmt]
        guard i + headerLength <= available else { return nil }
        let old = streams[csid] ?? StreamState()
        var s = old
        let continuing = !old.body.isEmpty
        if fmt == 3, !old.hasHeader {
            throw ProtocolError(description: "csid \(csid) 第一个 chunk 就是 type 3")
        }
        if continuing, fmt != 3 {
            throw ProtocolError(description: "csid \(csid) 消息没收完就来了新消息头(type \(fmt))")
        }

        var field: UInt32 = 0
        if fmt <= 2 { field = be(i, 3) }
        if fmt <= 1 {
            s.length = Int(be(i + 3, 3))
            s.typeId = buffer[i + 6]
        }
        if fmt == 0 {
            s.streamId = UInt32(buffer[i + 7]) | UInt32(buffer[i + 8]) << 8 | UInt32(buffer[i + 9]) << 16 | UInt32(buffer[i + 10]) << 24
        }
        i += headerLength

        if fmt <= 2 { s.extended = field == RtmpChunkWriter.extendedMarker }
        if s.extended {
            guard i + 4 <= available else { return nil }
            let value = be(i, 4)
            i += 4
            if fmt <= 2 { field = value }
        }

        if !continuing {
            switch fmt {
            case 0:
                s.timestamp = field
                s.delta = field
            case 1, 2:
                s.delta = field
                s.timestamp &+= field
            default:
                // type 3 开新消息: 沿用上一条的增量(紧跟 type 0 时增量就是它的绝对时间戳, 与 ffmpeg 一致)
                s.timestamp &+= s.delta
            }
            s.hasHeader = true
            guard s.length <= maxMessageLength else {
                throw ProtocolError(description: "消息过大 \(s.length) 字节")
            }
        }

        let take = min(chunkSize, s.length - s.body.count)
        guard i + take <= available else { return nil }
        s.body.append(contentsOf: buffer[i..<i + take])
        i += take

        var message: RtmpMessage?
        if s.body.count >= s.length {
            message = RtmpMessage(csid: csid, typeId: s.typeId, streamId: s.streamId, timestamp: s.timestamp, body: s.body)
            s.body = Data()
        }
        streams[csid] = s
        return (i - start, message)
    }

    private func be(_ at: Int, _ count: Int) -> UInt32 {
        var v: UInt32 = 0
        for k in 0..<count { v = v << 8 | UInt32(buffer[at + k]) }
        return v
    }
}

/// 常用控制消息的消息体。
enum RtmpControl {
    static func u32Body(_ v: UInt32) -> Data {
        var w = RtmpByteWriter()
        w.u32(v)
        return w.data
    }

    static func setPeerBandwidth(_ v: UInt32, limitType: UInt8 = 2) -> Data {
        var w = RtmpByteWriter()
        w.u32(v)
        w.u8(limitType)
        return w.data
    }

    /// User Control 事件: 2 字节事件类型 + 4 字节参数。
    static func userControl(event: UInt16, value: UInt32) -> Data {
        var w = RtmpByteWriter()
        w.u16(event)
        w.u32(value)
        return w.data
    }
}
