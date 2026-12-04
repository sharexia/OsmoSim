import Foundation

/// 线程安全的事件环形缓冲。界面按 id 增量拉取; 控制口 /events?since= 同样按 id。
public final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SimEvent] = []
    private var nextId = 1
    private let capacity: Int
    /// 同时打到标准输出(无界面运行时有用)。
    public var echoToStdout = false

    public init(capacity: Int = 5000) {
        self.capacity = capacity
    }

    public func add(_ kind: EventKind, _ text: String) {
        lock.lock()
        let event = SimEvent(id: nextId, time: Date(), kind: kind, text: text)
        nextId += 1
        items.append(event)
        if items.count > capacity { items.removeFirst(items.count - capacity) }
        lock.unlock()
        if echoToStdout {
            print("\(Self.timeFormatter.string(from: event.time)) [\(kind.rawValue)] \(text)")
            fflush(stdout)
        }
    }

    public func since(_ id: Int, limit: Int = 1000) -> [SimEvent] {
        lock.lock(); defer { lock.unlock() }
        guard let first = items.firstIndex(where: { $0.id > id }) else { return [] }
        return Array(items[first..<min(items.count, first + limit)])
    }

    public var lastId: Int {
        lock.lock(); defer { lock.unlock() }
        return nextId - 1
    }

    public func clear() {
        lock.lock(); items.removeAll(); lock.unlock()
    }

    public static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}
