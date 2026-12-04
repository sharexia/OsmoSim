import AudioToolbox
import Foundation

/// 对时用的测试音: 墙上时钟每过一个整秒响 100ms, 整 10 秒那一下音调更高。
///
/// 画面上的毫秒时钟也是墙上时钟, 所以"嘀"应当正好落在画面时钟跳到 .000~.100 的那几帧上,
/// 偏了多少就是 App 端的音画不同步。
struct BeepTone {
    let sampleRate: Double
    let channels: Int
    /// 第 0 个样点对应的墙上时间, 拆成整秒与小数, 避免 1.7e9 量级的 Double 吃掉样点精度。
    private let wallSeconds: Double
    private let wallFraction: Double

    static let beepSeconds = 0.1
    static let rampSeconds = 0.005
    static let amplitude = 0.5

    init(sampleRate: Double = 48000, channels: Int = 2, wallStart: Double) {
        self.sampleRate = sampleRate
        self.channels = channels
        wallSeconds = wallStart.rounded(.down)
        wallFraction = wallStart - wallStart.rounded(.down)
    }

    /// 从第 index 个样点起生成 count 个样点, 交织的 16 bit 有符号 PCM。
    func render(from index: Int64, count: Int) -> [Int16] {
        var out = [Int16](repeating: 0, count: count * channels)
        for k in 0..<count {
            let t = wallFraction + Double(index + Int64(k)) / sampleRate
            let whole = t.rounded(.down)
            let phase = t - whole                       // 本秒内过了多久
            guard phase < Self.beepSeconds else { continue }
            let second = Int64(wallSeconds) + Int64(whole)
            let frequency: Double = second % 10 == 0 ? 1600 : 1000
            // 两端各 5ms 余弦渐变, 免得方波边沿出爆音
            let edge = min(phase, Self.beepSeconds - phase) / Self.rampSeconds
            let envelope = edge >= 1 ? 1 : 0.5 - 0.5 * cos(Double.pi * edge)
            let v = Int16(sin(2 * Double.pi * frequency * phase) * Self.amplitude * envelope * Double(Int16.max))
            for c in 0..<channels { out[k * channels + c] = v }
        }
        return out
    }
}

/// AudioToolbox `AudioConverter` 把 16 bit PCM 编成 AAC-LC 裸帧(不带 ADTS 头), 每帧 1024 样点。
///
/// 编码器有前导延迟(苹果的 AAC 编码器是 2112 样点): 解码出来的第 m 个样点对应输入的第 m - leadingFrames 个。
/// 调用方按 `leadingFrames` 给输出帧打时间戳, 否则声音会比画面晚约 44ms。
final class AacToneEncoder {
    static let framesPerPacket = 1024

    let sampleRate: Int
    let channels: Int
    private(set) var leadingFrames = 2112
    var audioSpecificConfig: Data { Flv.aacAudioSpecificConfig(sampleRate: sampleRate, channels: channels) }

    private var converter: AudioConverterRef?
    private let input: UnsafeMutablePointer<Int16>
    private var inputFrames: UInt32 = 0
    private let output: UnsafeMutableRawPointer
    private let outputCapacity: Int

    /// 输入回调没有数据时返回的自定义状态: 让本轮转换先结束, 编码器状态保留, 下次接着喂。
    /// 不能用"返回 0 包 + noErr", 那表示输入流结束, 编码器会冲刷收尾、之后再也不接数据。
    static let noDataNow: OSStatus = 0x6E6F_6461   // 'noda'

    struct SetupError: Error, CustomStringConvertible {
        let description: String
    }

    init(sampleRate: Int = 48000, channels: Int = 2, bitrate: Int = 128_000) throws {
        self.sampleRate = sampleRate
        self.channels = channels
        input = .allocate(capacity: Self.framesPerPacket * channels)
        outputCapacity = 8192
        output = .allocate(byteCount: outputCapacity, alignment: 16)

        var inFormat = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var outFormat = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.framesPerPacket), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        var ref: AudioConverterRef?
        let status = AudioConverterNew(&inFormat, &outFormat, &ref)
        guard status == noErr, let ref else {
            input.deallocate()
            output.deallocate()
            throw SetupError(description: "AudioConverterNew 失败 \(status)")
        }
        converter = ref

        var rate = UInt32(bitrate)
        AudioConverterSetProperty(ref, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate)
        var prime = AudioConverterPrimeInfo()
        var size = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
        if AudioConverterGetProperty(ref, kAudioConverterPrimeInfo, &size, &prime) == noErr, prime.leadingFrames > 0 {
            leadingFrames = Int(prime.leadingFrames)
        }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        input.deallocate()
        output.deallocate()
    }

    /// 喂 1024 个交织样点, 返回本轮吐出的 AAC 帧(开头几轮因前导延迟可能是空的)。
    func encode(_ pcm: [Int16]) -> [Data] {
        guard let converter, pcm.count == Self.framesPerPacket * channels else { return [] }
        pcm.withUnsafeBufferPointer { input.update(from: $0.baseAddress!, count: pcm.count) }
        inputFrames = UInt32(Self.framesPerPacket)

        var packets: [Data] = []
        let context = Unmanaged.passUnretained(self).toOpaque()
        while true {
            var packetCount: UInt32 = 1
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels), mDataByteSize: UInt32(outputCapacity), mData: output))
            var description = AudioStreamPacketDescription()
            let status = AudioConverterFillComplexBuffer(converter, aacInputProc, context, &packetCount, &list, &description)
            if packetCount > 0 {
                let length = description.mDataByteSize > 0 ? Int(description.mDataByteSize) : Int(list.mBuffers.mDataByteSize)
                packets.append(Data(bytes: output + Int(description.mStartOffset), count: length))
            }
            if status != noErr || packetCount == 0 { break }
        }
        return packets
    }

    fileprivate func provideInput(_ ioPackets: UnsafeMutablePointer<UInt32>, _ ioData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        guard inputFrames > 0 else {
            ioPackets.pointee = 0
            return Self.noDataNow
        }
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        buffers[0].mData = UnsafeMutableRawPointer(input)
        buffers[0].mDataByteSize = inputFrames * UInt32(2 * channels)
        buffers[0].mNumberChannels = UInt32(channels)
        ioPackets.pointee = inputFrames
        inputFrames = 0
        return noErr
    }
}

/// C 回调不能捕获上下文, 编码器实例经 userData 传进来。
private let aacInputProc: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, _, userData in
    guard let userData else { return AacToneEncoder.noDataNow }
    return Unmanaged<AacToneEncoder>.fromOpaque(userData).takeUnretainedValue().provideInput(ioPackets, ioData)
}
