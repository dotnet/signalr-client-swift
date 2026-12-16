// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

import XCTest

@testable import SignalRClient

// Serves negotiate, refresh and long polling requests
private actor FakeServer: HttpClient {
    private(set) var requests: [HttpRequest] = []
    private var tokenCount = 0
    private let redirect: Bool
    private let refreshStatusCode: Int
    private let refreshContent: String
    private var refreshRequiredResponses: Int

    init(redirect: Bool = false, refreshStatusCode: Int = 200, refreshContent: String = "{}", refreshRequiredResponses: Int = 0) {
        self.redirect = redirect
        self.refreshStatusCode = refreshStatusCode
        self.refreshContent = refreshContent
        self.refreshRequiredResponses = refreshRequiredResponses
    }

    func nextToken() -> String {
        tokenCount += 1
        return "token\(tokenCount)"
    }

    func requests(_ method: HttpMethod, containing text: String) -> [HttpRequest] {
        return requests.filter { $0.method == method && $0.url.contains(text) }
    }

    func send(request: HttpRequest) async throws -> (StringOrData, HttpResponse) {
        requests.append(request)
        if request.url.contains("/refresh") {
            return (.string(refreshContent), HttpResponse(statusCode: refreshStatusCode))
        }
        if request.url.contains("/negotiate") {
            if redirect && request.url.hasPrefix("http://example.com") {
                return (.string(#"{"url":"http://service.com/hub","accessToken":"service1","tokenLifetimeSeconds":3600}"#), HttpResponse(statusCode: 200))
            }
            return (.string(#"{"connectionId":"id","connectionToken":"connection-token","negotiateVersion":1,"availableTransports":[{"transport":"LongPolling","transferFormats":["Text","Binary"]}]}"#), HttpResponse(statusCode: 200))
        }
        if request.method == .GET {
            // The first poll only establishes the connection
            if refreshRequiredResponses > 0 && requests.filter({ $0.method == .GET }).count > 1 {
                refreshRequiredResponses -= 1
                return (.string(#"{"error":"authentication_refresh_required"}"#), HttpResponse(statusCode: 409))
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return (.string(""), HttpResponse(statusCode: 200))
    }
}

final class HttpConnectionAuthenticationRefreshTests: XCTestCase {
    private func createConnection(_ server: FakeServer, url: String = "http://example.com/hub") -> HttpConnection {
        var options = HttpConnectionOptions()
        options.httpClient = server
        options.headers = ["custom": "value"]
        options.accessTokenFactory = { await server.nextToken() }
        options.logHandler = MockLogHandler()
        return HttpConnection(url: url, options: options)
    }

    private func waitForPoll(_ server: FakeServer, authorization: String) async throws {
        for _ in 0 ..< 300 {
            if await server.requests(.GET, containing: "id=").last?.headers["Authorization"] == authorization {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("No poll with \(authorization)")
    }

    func testRefreshSendsNewTokenAndConnectionToken() async throws {
        let server = FakeServer(refreshContent: #"{"tokenLifetimeSeconds":3600}"#)
        let connection = createConnection(server, url: "http://example.com/hub?q=1")
        try await connection.start(transferFormat: .text)

        let tokenLifetime = try await connection.refreshAuthentication()

        XCTAssertEqual(tokenLifetime, 3600)
        let request = await server.requests(.POST, containing: "/refresh").first
        XCTAssertEqual(request?.url, "http://example.com/hub/refresh?q=1")
        XCTAssertEqual(request?.headers["Authorization"], "Bearer token2")
        XCTAssertEqual(request?.headers["X-SignalR-Connection-Token"], "connection-token")
        XCTAssertEqual(request?.headers["custom"], "value")
        try await waitForPoll(server, authorization: "Bearer token2")
        await connection.stop()
    }

    func testRefreshWithoutTokenLifetime() async throws {
        for content in ["{}", #"{"tokenLifetimeSeconds":null,"accessToken":null}"#, #"{"tokenLifetimeSeconds":0}"#] {
            let connection = createConnection(FakeServer(refreshContent: content))
            try await connection.start(transferFormat: .text)
            let tokenLifetime = try await connection.refreshAuthentication()
            XCTAssertNil(tokenLifetime)
            await connection.stop()
        }
    }

    func testFailedRefreshKeepsTransportToken() async throws {
        let server = FakeServer(refreshStatusCode: 403)
        let connection = createConnection(server)
        try await connection.start(transferFormat: .text)

        do {
            _ = try await connection.refreshAuthentication()
            XCTFail("Refresh should fail")
        } catch {
            XCTAssertEqual(error as? SignalRError, SignalRError.unexpectedResponseCode(403))
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        try await waitForPoll(server, authorization: "Bearer token1")
        await connection.stop()
    }

    func testRefreshThrowsWhenNotStarted() async throws {
        let server = FakeServer()
        let connection = createConnection(server)
        do {
            _ = try await connection.refreshAuthentication()
            XCTFail("Refresh should fail")
        } catch SignalRError.invalidOperation(_) {
        }
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testRefreshAfterRedirect() async throws {
        let server = FakeServer(redirect: true, refreshContent: #"{"accessToken":"service2"}"#)
        let connection = createConnection(server)
        try await connection.start(transferFormat: .text)
        let tokenLifetime = await connection.tokenLifetime
        XCTAssertEqual(tokenLifetime, 3600)
        try await waitForPoll(server, authorization: "Bearer service1")

        _ = try await connection.refreshAuthentication()

        // The refresh goes to the original server with the application's token
        let request = await server.requests(.POST, containing: "/refresh").first
        XCTAssertEqual(request?.url, "http://example.com/hub/refresh")
        XCTAssertEqual(request?.headers["Authorization"], "Bearer token2")
        // And the transport uses the token from the response
        try await waitForPoll(server, authorization: "Bearer service2")
        await connection.stop()

        // A restart goes back to the application's token
        try await connection.start(transferFormat: .text)
        let negotiate = await server.requests(.POST, containing: "http://example.com/hub/negotiate").last
        XCTAssertEqual(negotiate?.headers["Authorization"], "Bearer token3")
        await connection.stop()
    }

    func testRefreshAfterRedirectWithoutNewTransportToken() async throws {
        let server = FakeServer(redirect: true)
        let connection = createConnection(server)
        try await connection.start(transferFormat: .text)
        _ = try await connection.refreshAuthentication()
        try await Task.sleep(nanoseconds: 100_000_000)
        try await waitForPoll(server, authorization: "Bearer service1")
        await connection.stop()
    }

    func testLongPollingRefreshesWhenServerRequiresIt() async throws {
        let server = FakeServer(refreshRequiredResponses: 1)
        let connection = createConnection(server)
        try await connection.start(transferFormat: .text)
        try await waitForPoll(server, authorization: "Bearer token2")
        let refreshes = await server.requests(.POST, containing: "/refresh").count
        XCTAssertEqual(refreshes, 1)
        await connection.stop()
    }

    func testLongPollingUsesRegisteredRefreshHandler() async throws {
        let server = FakeServer(refreshRequiredResponses: 1)
        let connection = createConnection(server)
        let calls = RefreshCounter()
        await connection.onAuthenticationRefreshRequired { [weak connection] in
            await calls.increment()
            _ = try await connection?.refreshAuthentication()
        }
        try await connection.start(transferFormat: .text)
        try await waitForPoll(server, authorization: "Bearer token2")
        let count = await calls.value
        XCTAssertEqual(count, 1)
        await connection.stop()
    }

    func testLongPollingClosesWhenRequiredRefreshFails() async throws {
        // Either the refresh fails, or it succeeds and the server still requires one
        for (refreshStatusCode, expectedStatusCode) in [(403, 403), (200, 409)] {
            let server = FakeServer(refreshStatusCode: refreshStatusCode)
            let refreshes = RefreshCounter()
            let transport = LongPollingTransport(
                httpClient: RefreshRequiredClient(), logger: Logger(logLevel: .debug, logHandler: MockLogHandler()), options: HttpConnectionOptions(),
                authenticationRefresh: {
                    await refreshes.increment()
                    let (_, response) = try await server.send(request: HttpRequest(method: .POST, url: "http://example.com/refresh"))
                    if response.statusCode != 200 {
                        throw SignalRError.unexpectedResponseCode(response.statusCode)
                    }
                }
            )
            let closed = XCTestExpectation(description: "Transport should close")
            await transport.onClose { error in
                XCTAssertEqual(error as? SignalRError, SignalRError.unexpectedResponseCode(expectedStatusCode))
                closed.fulfill()
            }
            try await transport.connect(url: "http://example.com/hub?id=1", transferFormat: .text)
            await fulfillment(of: [closed], timeout: 5)
            let count = await refreshes.value
            XCTAssertEqual(count, 1)
        }
    }

    func testLongPollingCanStopWhileRefreshIsPending() async throws {
        let refresh = PendingRefresh()
        let transport = LongPollingTransport(
            httpClient: RefreshRequiredClient(), logger: Logger(logLevel: .debug, logHandler: MockLogHandler()), options: HttpConnectionOptions(),
            authenticationRefresh: { try await refresh.wait() }
        )
        let closed = XCTestExpectation(description: "Transport should close")
        closed.assertForOverFulfill = true
        await transport.onClose { error in
            XCTAssertNil(error)
            closed.fulfill()
        }
        try await transport.connect(url: "http://example.com/hub?id=1", transferFormat: .text)
        await fulfillment(of: [refresh.started], timeout: 5)

        let stopped = XCTestExpectation(description: "Transport should stop")
        Task {
            try await transport.stop(error: nil)
            stopped.fulfill()
        }
        await fulfillment(of: [stopped, closed], timeout: 2)

        // A late failure is ignored
        await refresh.fail(SignalRError.unexpectedResponseCode(403))
        try await Task.sleep(nanoseconds: 50_000_000)
        let closeError = await transport.closeError
        XCTAssertNil(closeError)
    }

    func testRefreshThrowsForInvalidUrl() async throws {
        let server = FakeServer()
        let connection = createConnection(server)
        try await connection.start(transferFormat: .text)
        await connection.setBaseUrl("http://[invalid")
        do {
            _ = try await connection.refreshAuthentication()
            XCTFail("Refresh should fail")
        } catch {
            XCTAssertEqual(error as? SignalRError, SignalRError.invalidUrl("http://[invalid"))
        }
        await connection.stop()
    }
}

private extension HttpConnection {
    func setBaseUrl(_ url: String) {
        baseUrl = url
    }
}

// A refresh that ignores cancellation, like an access token factory that wraps a callback
private actor PendingRefresh {
    nonisolated let started = XCTestExpectation(description: "Refresh should start")
    private var continuation: CheckedContinuation<Void, Error>?

    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            started.fulfill()
        }
    }

    func fail(_ error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

private actor RefreshCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

private actor RefreshRequiredClient: HttpClient {
    private var connected = false

    func send(request: HttpRequest) async throws -> (StringOrData, HttpResponse) {
        if !connected {
            connected = true
            return (.string(""), HttpResponse(statusCode: 200))
        }
        return (.string(#"{"error":"authentication_refresh_required"}"#), HttpResponse(statusCode: 409))
    }
}

final class HubConnectionAuthenticationRefreshTests: XCTestCase {
    private func createHubConnection(_ connection: MockConnection, refreshBeforeExpiration: TimeInterval? = 300, retryDelays: [TimeInterval] = []) -> HubConnection {
        return HubConnection(
            connection: connection,
            logger: Logger(logLevel: .debug, logHandler: MockLogHandler()),
            hubProtocol: JsonHubProtocol(),
            retryPolicy: DefaultRetryPolicy(retryDelays: retryDelays),
            serverTimeout: nil,
            keepAliveInterval: nil,
            statefulReconnectBufferSize: nil,
            refreshBeforeExpiration: refreshBeforeExpiration
        )
    }

    private func start(_ hubConnection: HubConnection, _ connection: MockConnection) async throws {
        connection.onSend = { data in
            // Only respond to the handshake
            if data.convertToString()?.contains("protocol") == true {
                Task { await hubConnection.processIncomingData(.string("{}\u{1e}")) }
            }
        }
        connection.onStop = { error in
            Task { await connection.onClose?(error) }
        }
        try await hubConnection.start()
    }

    func testManualRefreshCallsHandlers() async throws {
        let connection = MockConnection()
        connection.onRefreshAuthentication = { 60 }
        let hubConnection = createHubConnection(connection, refreshBeforeExpiration: nil)
        let refreshed = XCTestExpectation(description: "Handler should be called")
        await hubConnection.onAuthenticationRefreshed { tokenLifetime in
            XCTAssertEqual(tokenLifetime, 60)
            refreshed.fulfill()
        }
        try await start(hubConnection, connection)

        let tokenLifetime = try await hubConnection.refreshAuthentication()

        XCTAssertEqual(tokenLifetime, 60)
        await fulfillment(of: [refreshed], timeout: 1)
        await hubConnection.stop()
    }

    func testFailedRefreshCallsHandlersAndKeepsConnection() async throws {
        let connection = MockConnection()
        connection.onRefreshAuthentication = { throw SignalRError.unexpectedResponseCode(403) }
        let hubConnection = createHubConnection(connection)
        let failed = XCTestExpectation(description: "Handler should be called")
        await hubConnection.onAuthenticationRefreshFailed { error in
            XCTAssertEqual(error as? SignalRError, SignalRError.unexpectedResponseCode(403))
            failed.fulfill()
        }
        try await start(hubConnection, connection)

        do {
            try await hubConnection.refreshAuthentication()
            XCTFail("Refresh should fail")
        } catch {
            XCTAssertEqual(error as? SignalRError, SignalRError.unexpectedResponseCode(403))
        }

        await fulfillment(of: [failed], timeout: 1)
        let state = await hubConnection.state()
        XCTAssertEqual(state, .Connected)
        await hubConnection.stop()
    }

    func testRefreshThrowsWhenNotConnected() async throws {
        let hubConnection = createHubConnection(MockConnection())
        do {
            try await hubConnection.refreshAuthentication()
            XCTFail("Refresh should fail")
        } catch SignalRError.invalidOperation(_) {
        }
    }

    func testAutomaticRefreshRepeats() async throws {
        let connection = MockConnection()
        let refreshed = XCTestExpectation(description: "Should refresh repeatedly")
        refreshed.expectedFulfillmentCount = 3
        connection.tokenLifetime = 0.2
        connection.onRefreshAuthentication = {
            // Scheduling the next refresh must not cancel the current one
            try Task.checkCancellation()
            return 0.2
        }
        let hubConnection = createHubConnection(connection)
        await hubConnection.onAuthenticationRefreshed { _ in
            XCTAssertFalse(Task.isCancelled)
            refreshed.fulfill()
        }
        try await start(hubConnection, connection)
        await fulfillment(of: [refreshed], timeout: 5)
        await hubConnection.stop()
    }

    func testNoAutomaticRefresh() async throws {
        // Not enabled, no lifetime reported, and not due yet
        for (refreshBeforeExpiration, tokenLifetime) in [(nil, 0.2), (300, nil), (TimeInterval.infinity, 3600)] as [(TimeInterval?, TimeInterval?)] {
            let connection = MockConnection()
            connection.tokenLifetime = tokenLifetime
            connection.onRefreshAuthentication = {
                XCTFail("Should not refresh")
                return nil
            }
            let hubConnection = createHubConnection(connection, refreshBeforeExpiration: refreshBeforeExpiration)
            try await start(hubConnection, connection)
            try await Task.sleep(nanoseconds: 400_000_000)
            await hubConnection.stop()
        }
    }

    func testStopCancelsAutomaticRefresh() async throws {
        let connection = MockConnection()
        connection.tokenLifetime = 0.6
        connection.onRefreshAuthentication = {
            XCTFail("Should not refresh")
            return nil
        }
        let hubConnection = createHubConnection(connection)
        try await start(hubConnection, connection)
        await hubConnection.stop()
        try await Task.sleep(nanoseconds: 600_000_000)
    }

    func testAutomaticRefreshIsScheduledAgainAfterReconnect() async throws {
        let connection = MockConnection()
        connection.tokenLifetime = 3600
        let refreshed = XCTestExpectation(description: "Should refresh after reconnect")
        connection.onRefreshAuthentication = {
            refreshed.fulfill()
            return nil
        }
        let hubConnection = createHubConnection(connection, retryDelays: [0])
        try await start(hubConnection, connection)

        connection.tokenLifetime = 0.2
        await connection.onClose?(nil)
        await fulfillment(of: [refreshed], timeout: 5)
        await hubConnection.stop()
    }

    func testRefreshRequiredByTransportCallsHandlersAndReschedules() async throws {
        let connection = MockConnection()
        connection.tokenLifetime = 3600
        connection.onRefreshAuthentication = { 0.2 }
        let hubConnection = createHubConnection(connection)
        // Once for the transport's refresh, then for the refresh scheduled from its 0.2 second lifetime
        let refreshed = XCTestExpectation(description: "Handlers should be called")
        refreshed.expectedFulfillmentCount = 2
        await hubConnection.onAuthenticationRefreshed { tokenLifetime in
            XCTAssertEqual(tokenLifetime, 0.2)
            refreshed.fulfill()
        }
        try await start(hubConnection, connection)

        try await connection.onAuthenticationRefreshRequired?()

        await fulfillment(of: [refreshed], timeout: 5)
        await hubConnection.stop()
    }

    func testFailedRefreshRequiredByTransportCallsHandlers() async throws {
        let connection = MockConnection()
        connection.onRefreshAuthentication = { throw SignalRError.unexpectedResponseCode(403) }
        let hubConnection = createHubConnection(connection)
        let failed = XCTestExpectation(description: "Handler should be called")
        await hubConnection.onAuthenticationRefreshFailed { error in
            XCTAssertEqual(error as? SignalRError, SignalRError.unexpectedResponseCode(403))
            failed.fulfill()
        }
        try await start(hubConnection, connection)

        do {
            try await connection.onAuthenticationRefreshRequired?()
            XCTFail("Refresh should fail")
        } catch {
            XCTAssertEqual(error as? SignalRError, SignalRError.unexpectedResponseCode(403))
        }
        await fulfillment(of: [failed], timeout: 1)
        await hubConnection.stop()
    }

    func testConcurrentRefreshesShareOneRequest() async throws {
        let connection = MockConnection()
        let refreshes = RefreshCounter()
        connection.onRefreshAuthentication = {
            await refreshes.increment()
            try await Task.sleep(nanoseconds: 200_000_000)
            return 60
        }
        let hubConnection = createHubConnection(connection, refreshBeforeExpiration: nil)
        let handlerCalls = RefreshCounter()
        await hubConnection.onAuthenticationRefreshed { _ in
            await handlerCalls.increment()
        }
        try await start(hubConnection, connection)
        let refreshRequired = connection.onAuthenticationRefreshRequired!

        async let manual = hubConnection.refreshAuthentication()
        async let second = hubConnection.refreshAuthentication()
        async let required: Void = refreshRequired()
        let tokenLifetimes = try await [manual, second]
        try await required

        XCTAssertEqual(tokenLifetimes, [60, 60])
        let refreshCount = await refreshes.value
        let handlerCount = await handlerCalls.value
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(handlerCount, 1)
        await hubConnection.stop()
    }

    func testStopCancelsRefreshInFlightWithoutReportingFailure() async throws {
        let connection = MockConnection()
        connection.onRefreshAuthentication = {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return 60
        }
        let hubConnection = createHubConnection(connection)
        await hubConnection.onAuthenticationRefreshFailed { _ in
            XCTFail("A refresh cancelled by stopping isn't a failure")
        }
        await hubConnection.onAuthenticationRefreshed { _ in
            XCTFail("Should not refresh")
        }
        try await start(hubConnection, connection)

        let refresh = Task { try await hubConnection.refreshAuthentication() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await hubConnection.stop()

        do {
            _ = try await refresh.value
            XCTFail("Refresh should be cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testConnectionLossCancelsRefreshInFlightWithoutReportingFailure() async throws {
        let connection = MockConnection()
        let started = XCTestExpectation(description: "Refresh should start")
        connection.onRefreshAuthentication = {
            started.fulfill()
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return 60
        }
        let hubConnection = createHubConnection(connection, retryDelays: [1])
        await hubConnection.onAuthenticationRefreshFailed { _ in
            XCTFail("A refresh cancelled by losing the connection isn't a failure")
        }
        // Keeps the connection in the reconnecting state while the cancelled refresh completes
        await hubConnection.onReconnecting { _ in
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        try await start(hubConnection, connection)

        let refresh = Task { try await hubConnection.refreshAuthentication() }
        await fulfillment(of: [started], timeout: 5)
        let close = Task { await connection.onClose?(nil) }

        do {
            _ = try await refresh.value
            XCTFail("Refresh should be cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await hubConnection.stop()
        await close.value
    }
}
