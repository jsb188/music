import Foundation
import CoreServices

/// One recursive stream. Event paths scope ordinary scans; dropped/coalesced
/// history and root changes request a complete recovery scan.
public final class FolderMonitor: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "Cadence.folder-events", qos: .utility)

    public init(root: URL, onChange: @escaping @Sendable (FolderChangeBatch) -> Void) throws {
        let handler = FolderEventHandler(onChange: onChange)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(handler).toOpaque(), retain: { pointer in
            guard let pointer else { return nil }
            _ = Unmanaged<FolderEventHandler>.fromOpaque(pointer).retain()
            return pointer
        }, release: { pointer in
            if let pointer { Unmanaged<FolderEventHandler>.fromOpaque(pointer).release() }
        }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        stream = withExtendedLifetime(handler) {
            FSEventStreamCreate(nil, { _, context, count, eventPaths, eventFlags, _ in
                guard let context else { return }
                let handler = Unmanaged<FolderEventHandler>.fromOpaque(context).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
                let recoveryFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
                let recovery = paths.count != count || (0..<count).contains { eventFlags[$0] & recoveryFlags != 0 }
                handler.onChange(FolderChangeBatch(paths: paths, requiresFullScan: recovery))
            }, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, flags)
        }
        guard let stream else { throw LibraryError("Unable to create the folder monitor.") }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); self.stream = nil
            throw LibraryError("Unable to start the folder monitor.")
        }
    }

    deinit {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
    }
}

/// FSEvents owns this callback context until its final pending callback completes;
/// callbacks never dereference a monitor that is being deinitialized.
private final class FolderEventHandler {
    let onChange: @Sendable (FolderChangeBatch) -> Void
    init(onChange: @escaping @Sendable (FolderChangeBatch) -> Void) { self.onChange = onChange }
}
