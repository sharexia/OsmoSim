import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import VideoToolbox

/// 画一张带"毫秒时钟 + 帧号 + 移动竖条"的测试图, 用 VideoToolbox 编成 H.264(Annex-B, 带 AUD)。
/// 手机上看到的时钟与 Mac 屏幕对比即端到端延迟; 竖条停住 = 画面定格。
public final class TestPatternEncoder: @unchecked Sendable {
    public struct Frame {
        public let annexB: Data
        public let isKeyframe: Bool
        public let index: Int
        public let width: Int
        public let height: Int
    }

    public var onFrame: ((Frame) -> Void)?
    /// 画在图上的附加行(当前故障等)。在编码队列上调用。
    public var overlayLines: (() -> [String])?
    /// 画在色条下方的相机状态行(参数 / 云台 / 最近一条控制命令)。在编码队列上调用。
    public var statusLines: (() -> [String])?

    private let queue = DispatchQueue(label: "osmosim.encoder")
    private var session: VTCompressionSession?
    private var pool: CVPixelBufferPool?
    private var timer: DispatchSourceTimer?
    private var width = 1280
    private var height = 720
    private var fps: Double = 30
    private var bitrateKbps = 6000
    private var keyframeInterval: Double = 2
    private var label = ""
    private var noise = true
    private var frameIndex = 0
    private var forceKeyframe = true

    private let previewLock = NSLock()
    private var preview: CGImage?

    public init() {}

    public var latestPreview: CGImage? {
        previewLock.lock(); defer { previewLock.unlock() }
        return preview
    }

    public func start(config: CameraConfig) {
        queue.async {
            self.apply(config: config, force: true)
            self.restartTimer()
        }
    }

    public func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.invalidateSession()
        }
    }

    /// 分辨率变了就重建编码会话(App 会收到新 SPS); 码率即时生效; 帧率重排计时器。
    public func update(config: CameraConfig) {
        queue.async {
            let fpsChanged = config.fps != self.fps
            self.apply(config: config, force: false)
            if fpsChanged { self.restartTimer() }
        }
    }

    public func requestKeyframe() {
        queue.async { self.forceKeyframe = true }
    }

    // MARK: - 内部

    private func apply(config: CameraConfig, force: Bool) {
        label = config.name
        noise = config.noise
        fps = max(1, config.fps)
        keyframeInterval = max(0.2, config.keyframeIntervalSeconds)
        let sizeChanged = config.width != width || config.height != height
        width = config.width
        height = config.height
        bitrateKbps = config.bitrateKbps
        if force || sizeChanged || session == nil {
            invalidateSession()
            createSession()
        } else if let session {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                 value: NSNumber(value: bitrateKbps * 1000))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                                 value: NSNumber(value: Int(fps * keyframeInterval)))
        }
    }

    private func restartTimer() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let interval = 1.0 / fps
        t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func createSession() {
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { return }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateKbps * 1000))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int(fps * keyframeInterval)))
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        pool = p
        forceKeyframe = true
    }

    private func invalidateSession() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        pool = nil
    }

    private func tick() {
        guard let session, let pool else { return }
        var pbOut: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
        guard let pb = pbOut else { return }
        let index = frameIndex
        frameIndex += 1
        draw(into: pb, index: index)

        var props: CFDictionary?
        if forceKeyframe {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            forceKeyframe = false
        }
        let w = width, h = height
        let pts = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(max(1, Int32(fps.rounded()))))
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self, status == noErr, let sample else { return }
            guard let (data, key) = Self.annexB(from: sample) else { return }
            self.onFrame?(Frame(annexB: data, isKeyframe: key, index: index, width: w, height: h))
        }
    }

    private func draw(into pb: CVPixelBuffer, index: Int) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }

        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // 顶部色条: 解码出错时色块会花
        let bars: [(CGFloat, CGFloat, CGFloat)] = [(1, 1, 1), (1, 1, 0), (0, 1, 1), (0, 1, 0), (1, 0, 1), (1, 0, 0), (0, 0, 1)]
        let barW = CGFloat(w) / CGFloat(bars.count)
        for (i, c) in bars.enumerated() {
            ctx.setFillColor(CGColor(red: c.0 * 0.75, green: c.1 * 0.75, blue: c.2 * 0.75, alpha: 1))
            ctx.fill(CGRect(x: CGFloat(i) * barW, y: CGFloat(h) * 0.86, width: barW + 1, height: CGFloat(h) * 0.14))
        }
        // 移动竖条: 每帧右移, 停住即定格
        let stripeW = max(8, w / 40)
        let x = (index * max(4, w / 160)) % max(1, w - stripeW)
        ctx.setFillColor(CGColor(red: 1, green: 0.55, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: x, y: 0, width: stripeW, height: Int(Double(h) * 0.86)))

        if noise {
            // 右下一块随机像素: 不可压缩, 把码率顶到设定值附近
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let x0 = w * 62 / 100, x1 = w * 96 / 100
            let y0 = h * 4 / 100, y1 = h * 30 / 100   // 像素缓冲从上往下, 这里是画面下方
            for row in (h - y1)..<(h - y0) {
                arc4random_buf(base + row * bpr + x0 * 4, (x1 - x0) * 4)
            }
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        let clock = fmt.string(from: Date())
        let base = CGFloat(min(w, h))
        drawText(ctx, clock, size: base * 0.16, x: CGFloat(w) * 0.06, y: CGFloat(h) * 0.52, color: CGColor(gray: 1, alpha: 1))
        drawText(ctx, String(format: "#%06d  %dx%d  %.0ffps", index, w, h, fps), size: base * 0.06,
                 x: CGFloat(w) * 0.06, y: CGFloat(h) * 0.40, color: CGColor(gray: 0.85, alpha: 1))
        drawText(ctx, "OsmoSim · \(label)", size: base * 0.045, x: CGFloat(w) * 0.06, y: CGFloat(h) * 0.31,
                 color: CGColor(red: 0.5, green: 0.8, blue: 1, alpha: 1))
        // 色条与时钟之间: 手机上看画面就能确认控制命令有没有生效
        for (i, line) in (statusLines?() ?? []).prefix(4).enumerated() {
            drawText(ctx, line, size: base * 0.03, x: CGFloat(w) * 0.06, y: CGFloat(h) * (0.81 - 0.045 * CGFloat(i)),
                     color: CGColor(red: 0.45, green: 1, blue: 0.85, alpha: 1))
        }
        let extra = overlayLines?() ?? []
        for (i, line) in extra.prefix(4).enumerated() {
            drawText(ctx, line, size: base * 0.04, x: CGFloat(w) * 0.06, y: CGFloat(h) * (0.22 - 0.06 * CGFloat(i)),
                     color: CGColor(red: 1, green: 0.4, blue: 0.4, alpha: 1))
        }

        if index % 6 == 0, let image = ctx.makeImage() {
            previewLock.lock(); preview = image; previewLock.unlock()
        }
    }

    private func drawText(_ ctx: CGContext, _ text: String, size: CGFloat, x: CGFloat, y: CGFloat, color: CGColor) {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }

    /// AVCC 样本 → Annex-B: AUD + (关键帧时)SPS/PPS + 各 NAL, 起始码 00 00 00 01。
    static func annexB(from sample: CMSampleBuffer) -> (Data, Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        let startCode = Data([0, 0, 0, 1])
        var out = Data()
        out.append(startCode)
        out.append(contentsOf: [0x09, 0xF0])
        if isKey, let desc = CMSampleBufferGetFormatDescription(sample) {
            for i in 0..<2 {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    out.append(startCode)
                    out.append(ptr, count: size)
                }
            }
        }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                          dataPointerOut: &pointer) == noErr, let pointer else { return nil }
        let raw = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= length {
            let nalLength = Int(raw[offset]) << 24 | Int(raw[offset + 1]) << 16 | Int(raw[offset + 2]) << 8 | Int(raw[offset + 3])
            offset += 4
            guard nalLength > 0, offset + nalLength <= length else { break }
            out.append(startCode)
            out.append(raw + offset, count: nalLength)
            offset += nalLength
        }
        return (out, isKey)
    }
}
