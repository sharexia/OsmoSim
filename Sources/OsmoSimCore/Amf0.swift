import Foundation

/// AMF0 值。RTMP 的命令(connect / createStream / publish …)和 onMetaData 都用它编码。
///
/// 编码只产出推流端用得到的类型; 解码多认几种(日期、长字符串、严格数组、undefined),
/// 免得服务端回包里带了一个没见过的类型就整条解不开。
public indirect enum Amf0Value: Equatable {
    case number(Double)
    case boolean(Bool)
    case string(String)
    case object([Amf0Property])
    case null
    case undefined
    case ecmaArray([Amf0Property])
    case strictArray([Amf0Value])
    /// 毫秒级 Unix 时间。时区字段按规范恒写 0, 解码时忽略。
    case date(Double)

    /// 对象 / ECMA 数组按键取值; 其他类型返回 nil。
    public subscript(key: String) -> Amf0Value? {
        switch self {
        case .object(let properties), .ecmaArray(let properties):
            return properties.first { $0.key == key }?.value
        default:
            return nil
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }
}

/// 对象属性。用数组而不是字典: AMF0 对象的键是有序的, 有的服务端按顺序解析。
public struct Amf0Property: Equatable {
    public let key: String
    public let value: Amf0Value

    public init(_ key: String, _ value: Amf0Value) {
        self.key = key
        self.value = value
    }
}

public enum Amf0 {
    enum Marker: UInt8 {
        case number = 0x00
        case boolean = 0x01
        case string = 0x02
        case object = 0x03
        case null = 0x05
        case undefined = 0x06
        case ecmaArray = 0x08
        case objectEnd = 0x09
        case strictArray = 0x0A
        case date = 0x0B
        case longString = 0x0C
    }

    public struct DecodeError: Error, CustomStringConvertible {
        public let description: String
    }

    /// 嵌套上限。服务端回包不会超过两三层, 设上限只为防住畸形数据把递归打穿。
    private static let maxDepth = 32

    // MARK: - 编码

    public static func encode(_ values: [Amf0Value]) -> Data {
        var w = RtmpByteWriter()
        for value in values { encode(value, into: &w) }
        return w.data
    }

    static func encode(_ value: Amf0Value, into w: inout RtmpByteWriter) {
        switch value {
        case .number(let n):
            w.u8(Marker.number.rawValue)
            w.u64(n.bitPattern)
        case .boolean(let b):
            w.u8(Marker.boolean.rawValue)
            w.u8(b ? 1 : 0)
        case .string(let s):
            let utf8 = Data(s.utf8)
            if utf8.count > 0xFFFF {
                w.u8(Marker.longString.rawValue)
                w.u32(UInt32(utf8.count))
            } else {
                w.u8(Marker.string.rawValue)
                w.u16(UInt16(utf8.count))
            }
            w.bytes(utf8)
        case .object(let properties):
            w.u8(Marker.object.rawValue)
            encodeProperties(properties, into: &w)
        case .null:
            w.u8(Marker.null.rawValue)
        case .undefined:
            w.u8(Marker.undefined.rawValue)
        case .ecmaArray(let properties):
            w.u8(Marker.ecmaArray.rawValue)
            w.u32(UInt32(properties.count))
            encodeProperties(properties, into: &w)
        case .strictArray(let items):
            w.u8(Marker.strictArray.rawValue)
            w.u32(UInt32(items.count))
            for item in items { encode(item, into: &w) }
        case .date(let ms):
            w.u8(Marker.date.rawValue)
            w.u64(ms.bitPattern)
            w.u16(0)
        }
    }

    /// 属性表: 每项 = 2 字节键长 + 键(无类型标记) + 值, 以 00 00 09 结尾。
    private static func encodeProperties(_ properties: [Amf0Property], into w: inout RtmpByteWriter) {
        for p in properties {
            // 键只有 2 字节长度, 超长的键截断而不是写出一个对端解不开的包。
            let key = Data(p.key.utf8).prefix(0xFFFF)
            w.u16(UInt16(key.count))
            w.bytes(key)
            encode(p.value, into: &w)
        }
        w.u16(0)
        w.u8(Marker.objectEnd.rawValue)
    }

    // MARK: - 解码

    /// 把一段字节解成值序列(RTMP 命令消息体就是若干个 AMF0 值首尾相接)。
    public static func decode(_ data: Data) throws -> [Amf0Value] {
        var reader = Reader(bytes: [UInt8](data))
        var out: [Amf0Value] = []
        while reader.remaining > 0 {
            out.append(try reader.value(depth: 0))
        }
        return out
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        var remaining: Int { bytes.count - index }

        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, remaining >= n else { throw DecodeError(description: "AMF0 数据不足: 要 \(n) 字节, 剩 \(remaining)") }
            defer { index += n }
            return bytes[index..<index + n]
        }

        mutating func u8() throws -> UInt8 { try take(1).first! }

        mutating func be(_ n: Int) throws -> UInt64 {
            try take(n).reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func utf8(_ n: Int) throws -> String {
            String(decoding: try take(n), as: UTF8.self)
        }

        mutating func value(depth: Int) throws -> Amf0Value {
            guard depth < Amf0.maxDepth else { throw DecodeError(description: "AMF0 嵌套过深") }
            let raw = try u8()
            guard let marker = Marker(rawValue: raw) else {
                throw DecodeError(description: String(format: "不支持的 AMF0 类型 0x%02x", raw))
            }
            switch marker {
            case .number: return .number(Double(bitPattern: try be(8)))
            case .boolean: return .boolean(try u8() != 0)
            case .string: return .string(try utf8(Int(try be(2))))
            case .longString: return .string(try utf8(Int(try be(4))))
            case .object: return .object(try properties(depth: depth))
            case .null: return .null
            case .undefined: return .undefined
            case .ecmaArray:
                _ = try be(4)   // 声明的个数不可信(有的实现写 0), 以结束标记为准
                return .ecmaArray(try properties(depth: depth))
            case .strictArray:
                let count = Int(try be(4))
                guard count <= remaining else { throw DecodeError(description: "AMF0 严格数组个数越界 \(count)") }
                var items: [Amf0Value] = []
                for _ in 0..<count { items.append(try value(depth: depth + 1)) }
                return .strictArray(items)
            case .date:
                let ms = Double(bitPattern: try be(8))
                _ = try be(2)
                return .date(ms)
            case .objectEnd:
                throw DecodeError(description: "AMF0 意外的对象结束标记")
            }
        }

        mutating func properties(depth: Int) throws -> [Amf0Property] {
            var out: [Amf0Property] = []
            while true {
                let keyLength = Int(try be(2))
                if keyLength == 0 {
                    // 空键后面紧跟 0x09 才是结束; 个别实现在结束前漏写 0x09, 数据用完也当结束
                    if remaining == 0 { return out }
                    let next = try u8()
                    if next == Marker.objectEnd.rawValue { return out }
                    index -= 1
                    out.append(Amf0Property("", try value(depth: depth + 1)))
                    continue
                }
                let key = try utf8(keyLength)
                out.append(Amf0Property(key, try value(depth: depth + 1)))
            }
        }
    }
}
