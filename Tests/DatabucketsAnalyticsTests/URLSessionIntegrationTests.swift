import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DatabucketsAnalytics

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((StubProtocol) -> Void)?
    static func install(_ handler: @escaping (StubProtocol) -> Void) { lock.withLock { self.handler = handler } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.lock.withLock { Self.handler }?(self) }
    override func stopLoading() {}
    func respond(_ status: Int, body: String? = nil, finish: Bool = true) {
        // Explicit framing prevents Apple's MIME sniffing from holding an unfinished mock response.
        let headers = ["Content-Type": "application/octet-stream", "X-Content-Type-Options": "nosniff",
                       "Content-Length": String((body?.utf8.count ?? 0) + (finish ? 0 : 1024))]
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let body { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
        if finish { client?.urlProtocolDidFinishLoading(self) }
    }
}

final class URLSessionIntegrationTests: XCTestCase {
    func testRedirectDelegateRejectsCredentialForwardingAndIgnoresLateCallbacks() throws {
        let transport = transport()
        defer { transport.close() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://original.invalid/push")!)
        let redirect = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        transport.urlSession(session, task: task, willPerformHTTPRedirection: redirect,
            newRequest: URLRequest(url: URL(string: "https://different.invalid/push")!)) { XCTAssertNil($0) }
        transport.urlSession(session, dataTask: task, didReceive: redirect) { XCTAssertEqual($0, .cancel) }
        let nonHTTP = URLResponse(url: task.originalRequest!.url!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
        transport.urlSession(session, dataTask: task, didReceive: nonHTTP) { XCTAssertEqual($0, .cancel) }
        transport.urlSession(session, dataTask: task, didReceive: Data("COUNTRY:US".utf8))
        transport.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
        // Late delegate messages above cannot create or resolve an upload.
        let done = expectation(description: "new request")
        StubProtocol.install { $0.respond(200, body: "COUNTRY:VN") }
        try transport.send(Data("{}\n".utf8)) { XCTAssertEqual($0.country, "VN"); done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testOnlyOneNativeUploadAndCloseCompletesItOnce() throws {
        StubProtocol.install { _ in }
        let transport = transport()
        let done = expectation(description: "closed upload")
        try transport.send(Data("{}\n".utf8)) { XCTAssertEqual($0.disposition, .retire); done.fulfill() }
        XCTAssertThrowsError(try transport.send(Data("{}\n".utf8)) { _ in XCTFail("Second upload") })
        transport.close(); transport.close()
        wait(for: [done], timeout: 2)
        transport.setSuspended(false)
        XCTAssertThrowsError(try transport.send(Data("{}\n".utf8)) { _ in XCTFail("Closed transport") })
    }

    func testPreconnectionFailureThroughNativeDelegateCanRetry() throws {
        for code: URLError.Code in [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive] {
            let done = expectation(description: "offline: \(code)")
            StubProtocol.install { stub in stub.client?.urlProtocol(stub, didFailWithError: URLError(code)) }
            let transport = transport()
            defer { transport.close() }
            try transport.send(Data("{}\n".utf8)) { XCTAssertEqual($0.disposition, .retry, "\(code)"); done.fulfill() }
            wait(for: [done], timeout: 2)
        }
    }

    private func transport(timeout: TimeInterval = 1) -> URLSessionTransport {
        var options = testOptions(); options.requestTimeout = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSessionTransport(options: options, configuration: configuration)
    }

    func testNativeRequestHeadersQueryAndCountryResponse() throws {
        let done = expectation(description: "response")
        StubProtocol.install { stub in
            XCTAssertEqual(stub.request.httpMethod, "POST")
            XCTAssertEqual(stub.request.value(forHTTPHeaderField: "X-API-Key"), "test-key")
            XCTAssertEqual(stub.request.value(forHTTPHeaderField: "Content-Type"), "application/x-ndjson; charset=utf-8")
            XCTAssertEqual(stub.request.url?.query, "resolve_country=true")
            stub.respond(200, body: "COUNTRY:VN")
        }
        let transport = transport()
        defer { transport.close() }
        try transport.send(Data("{\"event_name\":\"test\"}\n".utf8)) {
            XCTAssertEqual($0.disposition, .retire)
            XCTAssertEqual($0.status, 200)
            XCTAssertEqual($0.country, "VN")
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
    }

    func test503And410AreResolvedWithoutWaitingForResponseBody() throws {
        for status in [503, 410] {
            let done = expectation(description: "HTTP \(status)")
            StubProtocol.install { $0.respond(status, finish: false) }
            let transport = transport()
            try transport.send(Data("{}\n".utf8)) {
                XCTAssertEqual($0.disposition, status == 503 ? .retry : .disable)
                XCTAssertEqual($0.status, status)
                done.fulfill()
            }
            wait(for: [done], timeout: 0.5)
            transport.close()
        }
    }

    func testDeadlineRetiresAStalledUploadAndAllowsNextRequest() throws {
        let started = expectation(description: "stalled upload started")
        let done = expectation(description: "deadline")
        done.assertForOverFulfill = true
        StubProtocol.install { _ in started.fulfill() }
        // The same transport must also complete a real delegate round trip after the timeout.
        // A 50 ms budget made that second request depend on Simulator scheduling speed.
        let transport = transport(timeout: 1)
        defer { transport.close() }
        try transport.send(Data("{}\n".utf8)) {
            XCTAssertEqual($0.disposition, .retire)
            XCTAssertNotNil($0.error)
            done.fulfill()
        }
        wait(for: [started, done], timeout: 3)
        let next = expectation(description: "next upload")
        StubProtocol.install { $0.respond(204) }
        try transport.send(Data("{}\n".utf8)) { XCTAssertEqual($0.status, 204); next.fulfill() }
        wait(for: [next], timeout: 3)
    }

    @MainActor
    func testStalledNativeUploadDoesNotBlockPersistenceOrClientShutdown() async throws {
        var options = testOptions()
        options.requestTimeout = 60
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let started = expectation(description: "native upload stalls without a response")
        started.assertForOverFulfill = true
        StubProtocol.install { _ in started.fulfill() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let transport = URLSessionTransport(options: options, configuration: configuration)
        let client = try EventClient(options: options, transport: transport, metadata: [:],
            installationTime: { -1 }, legacy: { LegacyState() }, automaticTimer: false)
        defer { client.close() }
        try await client.ready.value
        try await client.flush().value
        await fulfillment(of: [started], timeout: 3)
        for index in Int64(0)..<10 {
            try await client.track("during-stalled-upload", fields: ["index": .integer(index)]).value
        }
        let persisted = expectation(description: "persistence finishes while networking remains stalled")
        let barrier = try client.persist()
        barrier.observe(on: .global()) { result in
            if case .failure(let error) = result { XCTFail("Persistence failed: \(error)") }
            persisted.fulfill()
        }
        await fulfillment(of: [persisted], timeout: 3)
        let closed = expectation(description: "shutdown cancels the upload without waiting for its 60-second deadline")
        client.completion.observe(on: .global()) { result in
            if case .failure(let error) = result { XCTFail("Shutdown failed: \(error)") }
            closed.fulfill()
        }
        client.close()
        await fulfillment(of: [closed], timeout: 3)
        guard client.completion.isCompleted else { return XCTFail("Client shutdown is stuck") }
        let recovered = try DiskQueue(options: options)
        defer { recovered.close() }
        var rows: [[String: JSONValue]] = []
        while let id = recovered.newestID {
            rows += try events(recovered.read(id).body)
            try recovered.retire(id)
        }
        XCTAssertEqual(rows.filter { $0["event_name"] == "during-stalled-upload" }
            .compactMap { $0["index"]?.integer }.sorted(), Array(Int64(0)..<10))
        XCTAssertFalse(rows.contains { $0["event_name"] == "session_start" }, "The uncertain attempted batch must not replay")
    }

    func testSuspensionCancelsUncertainUploadAndGatesNewStarts() throws {
        let started = expectation(description: "started")
        let cancelled = expectation(description: "cancelled")
        StubProtocol.install { _ in started.fulfill() }
        let transport = transport()
        defer { transport.close() }
        try transport.send(Data("{}\n".utf8)) { XCTAssertEqual($0.disposition, .retire); cancelled.fulfill() }
        wait(for: [started], timeout: 2)
        transport.setSuspended(true)
        wait(for: [cancelled], timeout: 2)
        XCTAssertThrowsError(try transport.send(Data("{}\n".utf8)) { _ in XCTFail("Must not start") })
    }

    func testOversizedResponseIsDiscardedWithoutFailingSuccessfulUpload() throws {
        let done = expectation(description: "oversized")
        StubProtocol.install { $0.respond(200, body: String(repeating: "x", count: 100_000)) }
        let transport = transport()
        defer { transport.close() }
        try transport.send(Data("{}\n".utf8)) {
            XCTAssertEqual($0.disposition, .retire)
            XCTAssertEqual($0.status, 200)
            XCTAssertNil($0.country)
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
    }
}
