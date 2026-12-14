import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct TransportOutcome {
    enum Disposition { case retire, retry, disable }
    var disposition: Disposition
    var status: Int = 0
    var country: String?
    var error: String?
}

protocol EventTransport: AnyObject {
    func send(_ body: Data, completion: @escaping (TransportOutcome) -> Void) throws
    func setSuspended(_ suspended: Bool)
    func close()
}

/// URLSession owns native networking. A lock protects the one-request mailbox and the immediate start gate.
final class URLSessionTransport: NSObject, EventTransport, URLSessionDataDelegate, @unchecked Sendable {
    private let options: EventOptions
    private let lock = NSLock()
    private var session: URLSession!
    private var active: Attempt?
    private var suspended = false
    private var closed = false

    private final class Attempt {
        let task: URLSessionUploadTask
        let callback: (TransportOutcome) -> Void
        var status = 0
        var response = Data()
        var oversized = false
        var timer: DispatchSourceTimer?
        init(task: URLSessionUploadTask, callback: @escaping (TransportOutcome) -> Void) {
            self.task = task; self.callback = callback
        }
    }

    init(options: EventOptions, configuration: URLSessionConfiguration = .ephemeral) {
        self.options = options
        super.init()
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = options.requestTimeout
        configuration.timeoutIntervalForResource = options.requestTimeout
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .utility
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    }

    func send(_ body: Data, completion: @escaping (TransportOutcome) -> Void) throws {
        try lock.withLock {
            guard !closed, !suspended, active == nil else { throw SDKError.closed }
            var request = URLRequest(url: options.requestURL)
            request.httpMethod = "POST"
            request.setValue(options.apiKey, forHTTPHeaderField: "X-API-Key")
            request.setValue("application/x-ndjson; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = options.requestTimeout
            let task = session.uploadTask(with: request, from: body)
            let attempt = Attempt(task: task, callback: completion)
            active = attempt
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + options.requestTimeout)
            let id = task.taskIdentifier
            timer.setEventHandler { [weak self] in self?.finish(id: id, error: URLError(.timedOut), uncertain: true) }
            attempt.timer = timer
            timer.resume()
            task.resume()
        }
    }

    func setSuspended(_ value: Bool) {
        let id = lock.withLock { () -> Int? in
            suspended = value
            return value ? active?.task.taskIdentifier : nil
        }
        if let id { finish(id: id, error: URLError(.cancelled), uncertain: true) }
    }

    func close() {
        lock.withLock { closed = true }
        setSuspended(true)
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let accepted = lock.withLock { () -> Bool in
            guard let active, active.task.taskIdentifier == dataTask.taskIdentifier else { return false }
            active.status = status
            return true
        }
        completionHandler(accepted && status != 410 && status != 503 ? .allow : .cancel)
        if accepted && (status == 410 || status == 503) { finish(id: dataTask.taskIdentifier, error: nil, uncertain: false) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            guard let active, active.task.taskIdentifier == dataTask.taskIdentifier, !active.oversized else { return }
            if data.count > 64 - active.response.count { active.oversized = true; active.response.removeAll() }
            else { active.response.append(data) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(id: task.taskIdentifier, error: error, uncertain: false)
    }

    private func finish(id: Int, error: Error?, uncertain: Bool) {
        let completed = lock.withLock { () -> (Attempt, TransportOutcome)? in
            guard let attempt = active, attempt.task.taskIdentifier == id else { return nil }
            active = nil
            attempt.timer?.cancel()
            let outcome = Self.classify(status: attempt.status, uploadedBytes: attempt.task.countOfBytesSent,
                                        error: error, uncertain: uncertain, response: attempt.oversized ? nil : attempt.response)
            return (attempt, outcome)
        }
        if let (attempt, outcome) = completed {
            attempt.task.cancel()
            attempt.callback(outcome)
        }
    }

    static func classify(status: Int, uploadedBytes: Int64, error: Error?, uncertain: Bool, response: Data?) -> TransportOutcome {
        if status == 410 { return TransportOutcome(disposition: .disable, status: status, error: SDKError.disabled.localizedDescription) }
        if status == 503 { return TransportOutcome(disposition: .retry, status: status, error: "HTTP 503") }
        if (200..<300).contains(status), error == nil, !uncertain {
            return TransportOutcome(disposition: .retire, status: status, country: country(from: response))
        }
        // Timeouts, cancellation, and connection loss are ambiguous even when URLSession reports zero bytes.
        let preconnection: Set<Int> = [URLError.cannotFindHost.rawValue, URLError.cannotConnectToHost.rawValue,
                                      URLError.dnsLookupFailed.rawValue, URLError.notConnectedToInternet.rawValue,
                                      URLError.dataNotAllowed.rawValue, URLError.internationalRoamingOff.rawValue,
                                      URLError.callIsActive.rawValue,
                                      URLError.secureConnectionFailed.rawValue, URLError.serverCertificateUntrusted.rawValue,
                                      URLError.serverCertificateHasBadDate.rawValue, URLError.serverCertificateHasUnknownRoot.rawValue,
                                      URLError.serverCertificateNotYetValid.rawValue]
        let nsError = error as NSError?
        let retry = !uncertain && status == 0 && uploadedBytes == 0 && nsError?.domain == NSURLErrorDomain && preconnection.contains(nsError!.code)
        return TransportOutcome(disposition: retry ? .retry : .retire, status: status,
                                error: error?.localizedDescription ?? "HTTP \(status)")
    }

    static func validCountry(_ code: String) -> Bool {
        code.utf8.count == 2 && code.utf8.allSatisfy { (65...90).contains($0) }
    }

    static func country(from data: Data?) -> String? {
        guard let data, data.count <= 64, let value = String(data: data, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.hasPrefix("COUNTRY:") else { return nil }
        let code = String(value.dropFirst(8))
        return validCountry(code) ? code : nil
    }
}
