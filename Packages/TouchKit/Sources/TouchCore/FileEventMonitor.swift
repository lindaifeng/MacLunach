import CoreServices
import Foundation

public enum FileIndexEvent: Sendable, Hashable {
    case changed(URL)
    case rescanRequired(URL)
}

public final class FileEventMonitor: @unchecked Sendable {
    private final class CallbackBox: Sendable {
        let handler: @Sendable (FileIndexEvent) -> Void
        init(handler: @escaping @Sendable (FileIndexEvent) -> Void) {
            self.handler = handler
        }
    }

    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(label: "me.touch.fsevents", qos: .utility)
    private var stream: FSEventStreamRef?

    public init() {}

    deinit { stop() }

    public func start(roots: [URL], handler: @escaping @Sendable (FileIndexEvent) -> Void) {
        stop()
        guard !roots.isEmpty else { return }
        let box = CallbackBox(handler: handler)
        let paths = roots.map(\.path) as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                return UnsafeRawPointer(Unmanaged<CallbackBox>.fromOpaque(pointer).retain().toOpaque())
            },
            release: { pointer in
                guard let pointer else { return }
                Unmanaged<CallbackBox>.fromOpaque(pointer).release()
            },
            copyDescription: nil
        )
        let createdStream = withExtendedLifetime(box) {
            FSEventStreamCreate(
                kCFAllocatorDefault,
                Self.handleEvents,
                &context,
                paths,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.2,
                UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
            )
        }
        guard let createdStream else { return }
        lock.lock()
        stream = createdStream
        lock.unlock()
        FSEventStreamSetDispatchQueue(createdStream, callbackQueue)
        FSEventStreamStart(createdStream)
    }

    public func stop() {
        lock.lock()
        let activeStream = stream
        stream = nil
        lock.unlock()
        guard let activeStream else { return }
        FSEventStreamStop(activeStream)
        FSEventStreamInvalidate(activeStream)
        FSEventStreamRelease(activeStream)
    }

    public static func coalescedRoots(_ eventPaths: [String]) -> [String] {
        let candidates = Set(eventPaths.map { URL(fileURLWithPath: $0).deletingLastPathComponent().standardizedFileURL.path })
        return candidates
            .sorted { $0.count < $1.count || ($0.count == $1.count && $0 < $1) }
            .reduce(into: [String]()) { roots, candidate in
                if !roots.contains(where: { candidate == $0 || candidate.hasPrefix($0 + "/") }) {
                    roots.append(candidate)
                }
            }
            .sorted()
    }

    private static let handleEvents: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
        let eventPaths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
        let eventFlags = UnsafeBufferPointer(start: flags, count: Int(count))
        for (path, flag) in zip(eventPaths, eventFlags) {
            let url = URL(fileURLWithPath: path)
            let requiresRescan = flag & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0
                || flag & FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped) != 0
                || flag & FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped) != 0
            box.handler(requiresRescan ? .rescanRequired(url) : .changed(url))
        }
    }
}
