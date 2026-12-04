import Foundation

/// FLV tag 载荷的编码, 即 RTMP 音频(type 8) / 视频(type 9) / 数据(type 18)消息的消息体。
///
/// 推流只需要消息体: 11 字节 tag 头与 PreviousTagSize 只在写 .flv 文件时才有, 这里不产出。
/// 布局与 App 接收端(FlvMediaParser)逐字节对应: 视频头 5 字节(control + packetType + 3 字节 CTS),
/// 音频头 2 字节(0xAF + packetType)。
public enum Flv {
    public static let videoCodecAvc: UInt8 = 7
    public static let audioCodecAac: UInt8 = 10

    /// H.264 NAL 类型。
    public enum NalType {
        public static let idr: UInt8 = 5
        public static let sei: UInt8 = 6
        public static let sps: UInt8 = 7
        public static let pps: UInt8 = 8
        public static let aud: UInt8 = 9
    }

    // MARK: - 视频

    /// Annex-B 字节流拆成 NAL 单元(去掉 3 / 4 字节起始码)。
    /// 下一个起始码前面多出的零字节按 trailing_zero_8bits 处理, 不留在上一个 NAL 末尾; 最后一个 NAL 原样保留。
    public static func nalUnits(fromAnnexB data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(payload: Int, code: Int)] = []   // (NAL 起点, 起始码起点)
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                let codeStart = (i > 0 && bytes[i - 1] == 0) ? i - 1 : i
                starts.append((i + 3, codeStart))
                i += 3
            } else {
                i += 1
            }
        }
        var out: [Data] = []
        for (k, s) in starts.enumerated() {
            let isLast = k + 1 == starts.count
            var end = isLast ? bytes.count : starts[k + 1].code
            while !isLast, end > s.payload, bytes[end - 1] == 0 { end -= 1 }
            if end > s.payload { out.append(Data(bytes[s.payload..<end])) }
        }
        return out
    }

    public static func nalType(_ nal: Data) -> UInt8 {
        guard let first = nal.first else { return 0 }
        return first & 0x1F
    }

    /// AVCDecoderConfigurationRecord(ISO/IEC 14496-15 §5.2.4.1), NAL 长度字段固定 4 字节。
    ///
    /// High 系 profile(100/110/122/144)按规范要追加色度格式与位深; VideoToolbox 出的是 8 bit 4:2:0,
    /// 这里直接写死这组值。App 的解析器只读到 PPS 为止, 尾部多出的字节对它没有影响。
    public static func avcDecoderConfigurationRecord(sps: Data, pps: Data) -> Data {
        let s = [UInt8](sps)
        let profile = s.count > 1 ? s[1] : 0x64
        var w = RtmpByteWriter()
        w.u8(0x01)                                  // configurationVersion
        w.u8(profile)                               // AVCProfileIndication
        w.u8(s.count > 2 ? s[2] : 0x00)             // profile_compatibility
        w.u8(s.count > 3 ? s[3] : 0x28)             // AVCLevelIndication
        w.u8(0xFC | 0x03)                           // 6 位保留 + lengthSizeMinusOne = 3
        w.u8(0xE0 | 0x01)                           // 3 位保留 + numOfSequenceParameterSets = 1
        w.u16(UInt16(sps.count))
        w.bytes(sps)
        w.u8(0x01)                                  // numOfPictureParameterSets
        w.u16(UInt16(pps.count))
        w.bytes(pps)
        if [100, 110, 122, 144].contains(profile) {
            w.u8(0xFC | 0x01)                       // chroma_format_idc = 1 (4:2:0)
            w.u8(0xF8 | 0x00)                       // bit_depth_luma_minus8
            w.u8(0xF8 | 0x00)                       // bit_depth_chroma_minus8
            w.u8(0x00)                              // numOfSequenceParameterSetExt
        }
        return w.data
    }

    /// AVC 序列头: 0x17 + packetType 0 + CTS 0 + avcC。
    public static func avcSequenceHeader(sps: Data, pps: Data) -> Data {
        var w = RtmpByteWriter()
        w.u8(0x10 | videoCodecAvc)
        w.u8(0x00)
        w.u24(0)
        w.bytes(avcDecoderConfigurationRecord(sps: sps, pps: pps))
        return w.data
    }

    /// AVC 帧: control(关键帧 0x17 / 非关键帧 0x27) + packetType 1 + 有符号 24 位 CTS + 若干(4 字节长度 + NAL)。
    public static func avcVideoPacket(nalus: [Data], keyframe: Bool, compositionTimeMs: Int32 = 0) -> Data {
        var w = RtmpByteWriter()
        w.u8((keyframe ? 0x10 : 0x20) | videoCodecAvc)
        w.u8(0x01)
        w.u24(UInt32(bitPattern: compositionTimeMs) & 0xFFFFFF)
        for nal in nalus {
            w.u32(UInt32(nal.count))
            w.bytes(nal)
        }
        return w.data
    }

    /// AVC 序列结束(packetType 2)。App 收到它会当成推流端正常收尾而结束会话。
    public static func avcEndOfSequence() -> Data {
        Data([0x10 | videoCodecAvc, 0x02, 0x00, 0x00, 0x00])
    }

    // MARK: - 音频

    public static let aacSampleRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    /// AudioSpecificConfig 前两字节: 5 位 objectType + 4 位采样率索引 + 4 位声道配置 + 3 位零。
    /// AAC-LC(2) / 48000(索引 3) / 立体声 = 0x11 0x90。
    public static func aacAudioSpecificConfig(sampleRate: Int, channels: Int, objectType: UInt8 = 2) -> Data {
        let index = UInt16(aacSampleRates.firstIndex(of: sampleRate) ?? 3)
        let value = UInt16(objectType & 0x1F) << 11 | index << 7 | UInt16(channels & 0x0F) << 3
        return Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    /// FLV 的 AAC 音频头字节恒为 0xAF: 格式 10(AAC) + 采样率位 3 + 16 bit + 立体声。
    /// 规范要求 AAC 这四个字段固定这么写, 真实参数以 AudioSpecificConfig 为准。
    public static let aacSoundFlags: UInt8 = audioCodecAac << 4 | 3 << 2 | 1 << 1 | 1

    public static func aacSequenceHeader(audioSpecificConfig: Data) -> Data {
        var d = Data([aacSoundFlags, 0x00])
        d.append(audioSpecificConfig)
        return d
    }

    /// 裸 AAC 帧(不带 ADTS 头)。
    public static func aacRawPacket(_ frame: Data) -> Data {
        var d = Data([aacSoundFlags, 0x01])
        d.append(frame)
        return d
    }

    // MARK: - 元数据

    /// `@setDataFrame("onMetaData", {...})`, 推流端在 publish 成功后发的第一条数据消息。
    /// App 接收端目前整条丢弃 type 18, 发它是为了与真机 / OBS / ffmpeg 的序列一致。
    public static func onMetaData(_ properties: [Amf0Property]) -> Data {
        Amf0.encode([.string("@setDataFrame"), .string("onMetaData"), .ecmaArray(properties)])
    }
}

/// 大端写字节。RTMP / FLV / AMF0 里除 message stream id 外全是大端。
struct RtmpByteWriter {
    private(set) var data = Data()

    init(capacity: Int = 64) {
        data.reserveCapacity(capacity)
    }

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(v & 0xFF)) }
    mutating func u24(_ v: UInt32) {
        data.append(UInt8((v >> 16) & 0xFF)); data.append(UInt8((v >> 8) & 0xFF)); data.append(UInt8(v & 0xFF))
    }
    mutating func u32(_ v: UInt32) { u16(UInt16(v >> 16)); u16(UInt16(v & 0xFFFF)) }
    mutating func u64(_ v: UInt64) { u32(UInt32(v >> 32)); u32(UInt32(v & 0xFFFF_FFFF)) }
    /// 小端 32 位, 只给 chunk 消息头里的 message stream id 用。
    mutating func u32LE(_ v: UInt32) {
        data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF)); data.append(UInt8(v >> 24))
    }
    mutating func bytes(_ d: Data) { data.append(d) }
    mutating func bytes<S: Sequence>(_ s: S) where S.Element == UInt8 { data.append(contentsOf: s) }
}
