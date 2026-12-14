import Foundation
#if canImport(UIKit)
import UIKit

protocol BackgroundTaskApplication: AnyObject {
    func beginBackgroundTask(withName taskName: String?, expirationHandler handler: (@MainActor @Sendable () -> Void)?) -> UIBackgroundTaskIdentifier
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

extension UIApplication: BackgroundTaskApplication {}

/// Main-thread lease whose expiration remains valid independently of the tracker's lifetime.
final class BackgroundTaskLease {
    private var token = UIBackgroundTaskIdentifier.invalid
    private(set) var isFinished = false
    private let end: (UIBackgroundTaskIdentifier) -> Void

    init(begin: (@escaping () -> Void) -> UIBackgroundTaskIdentifier, end: @escaping (UIBackgroundTaskIdentifier) -> Void) {
        self.end = end
        // UIKit owns this callback until expiration or endBackgroundTask.
        let created = begin { [self] in finish() }
        if isFinished {
            if created != .invalid { end(created) }
        } else { token = created; isFinished = created == .invalid }
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        let finishedToken = token
        token = .invalid
        if finishedToken != .invalid { end(finishedToken) }
    }
}
#endif

/// iOS application lifecycle adapter; URLSession and a dispatch timer need no per-frame pump.
public final class EventTracker: @unchecked Sendable {
    public let client: EventClient
    private let center: NotificationCenter
    private let lock = NSLock()
    private var closed = false
    private var observers: [NSObjectProtocol] = []
    #if canImport(UIKit)
    private var backgroundTask: BackgroundTaskLease?
    private var suspensionVersion: UInt64 = 0
    private let beginTask: (@escaping () -> Void) -> UIBackgroundTaskIdentifier
    private let endTask: (UIBackgroundTaskIdentifier) -> Void
    #endif

    public convenience init(options: EventOptions) throws {
        guard Thread.isMainThread else { throw SDKError.invalidInput("Create EventTracker on the main thread") }
        #if canImport(UIKit)
        let client = try EventClient(options: options, initiallySuspended: UIApplication.shared.applicationState != .active)
        self.init(client: client)
        #else
        self.init(client: try EventClient(options: options))
        #endif
    }

    #if canImport(UIKit)
    init(client: EventClient, center: NotificationCenter = .default,
         application: BackgroundTaskApplication? = UIApplication.shared as UIApplication?,
         beginTask: ((@escaping () -> Void) -> UIBackgroundTaskIdentifier)? = nil,
         endTask: ((UIBackgroundTaskIdentifier) -> Void)? = nil) {
        self.client = client; self.center = center
        self.beginTask = beginTask ?? { expiration in
            guard let application else { return .invalid }
            return application.beginBackgroundTask(withName: "Databuckets persistence", expirationHandler: { expiration() })
        }
        self.endTask = endTask ?? { application?.endBackgroundTask($0) }
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.isClosed else { return }
            self.suspend()
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.isClosed else { return }
            do { try self.client.setSuspended(false) } catch { self.close() }
        })
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in self?.close() })
    }
    #else
    init(client: EventClient, center: NotificationCenter = .default) { self.client = client; self.center = center }
    #endif

    private var isClosed: Bool { lock.withLock { closed } }

    #if canImport(UIKit)
    private func suspend() {
        if backgroundTask == nil || backgroundTask!.isFinished {
            backgroundTask = BackgroundTaskLease(begin: beginTask, end: endTask)
        }
        let lease = backgroundTask!
        suspensionVersion &+= 1
        let version = suspensionVersion
        do {
            try client.setSuspended(true).observe { [weak self] result in
                // Close owns the lease until the entire accepted queue, not just this suspension, drains.
                guard let self, !self.isClosed else { return }
                if case .failure = result { self.close(); return }
                // Several queued suspensions can share one lease. Only the latest may release it.
                guard self.suspensionVersion == version else { return }
                lease.finish()
            }
        } catch { close() }
    }

    private func endBackgroundTask() {
        backgroundTask?.finish()
        backgroundTask = nil
    }
    #endif

    public func close() {
        let removed = lock.withLock { () -> [NSObjectProtocol]? in
            guard !closed else { return nil }
            closed = true
            let removed = observers
            observers.removeAll()
            return removed
        }
        guard let removed else { return }
        for observer in removed { center.removeObserver(observer) }
        client.close()
        #if canImport(UIKit)
        // Keep the lease until accepted work has drained, even when close runs off-main.
        client.completion.observe { [self] _ in endBackgroundTask() }
        #endif
    }

    deinit {
        for observer in observers { center.removeObserver(observer) }
        #if canImport(UIKit)
        if let lease = backgroundTask { client.completion.observe { _ in lease.finish() } }
        #endif
        client.close()
    }
}
