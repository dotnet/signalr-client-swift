// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

import Foundation

public actor HubConnection {
    private static let defaultTimeout: TimeInterval = 30
    private static let defaultPingInterval: TimeInterval = 15
    private static let defaultStatefulReconnectBufferSize: Int = 100_000_000 // bytes of messages

    private var invocationBinder: DefaultInvocationBinder
    private var invocationHandler: InvocationHandler

    private let serverTimeout: TimeInterval
    private let keepAliveInterval: TimeInterval
    private let logger: Logger
    private let hubProtocol: HubProtocol
    private let connection: ConnectionProtocol
    private let retryPolicy: RetryPolicy
    private let keepAliveScheduler: TimeScheduler
    private let serverTimeoutScheduler: TimeScheduler
    private let statefulReconnectBufferSize: Int
    private let refreshBeforeExpiration: TimeInterval? // nil when automatic authentication refresh is disabled

    private var connectionStarted: Bool = false
    private var receivedHandshakeResponse: Bool = false
    private var invocationId: Int = 0
    private var messageBuffer: MessageBuffer? = nil
    private var connectionStatus: HubConnectionState = .Stopped
    private var stopping: Bool = false
    private var stopDuringStartError: Error?
    private nonisolated(unsafe) var handshakeResolver: ((HandshakeResponseMessage) -> Void)?
    private nonisolated(unsafe) var handshakeRejector: ((Error) -> Void)?
    private var closedHandlers: [(Error?) async -> Void] = []
    private var reconnectingHandlers: [(Error?) async -> Void] = []
    private var reconnectedHandlers: [() async -> Void] = []
    private var authenticationRefreshedHandlers: [(TimeInterval?) async -> Void] = []
    private var authenticationRefreshFailedHandlers: [(Error) async -> Void] = []

    private var stopTask: Task<Void, Never>?
    private var startTask: Task<Void, Error>?
    private var startSuccessfully = false
    private var reconnectDelayTask: Task<Void, Never>?
    private var authenticationRefreshTask: Task<Void, Never>? // the scheduled refresh
    private var authenticationRefreshInFlight: (id: Int, task: Task<TimeInterval?, Error>)?
    private var authenticationRefreshCount = 0
    private var connectionGeneration = 0

    internal init(connection: ConnectionProtocol,
                  logger: Logger,
                  hubProtocol: HubProtocol,
                  retryPolicy: RetryPolicy,
                  serverTimeout: TimeInterval?,
                  keepAliveInterval: TimeInterval?,
                  statefulReconnectBufferSize: Int?,
                  refreshBeforeExpiration: TimeInterval? = nil) {
        self.serverTimeout = serverTimeout ?? HubConnection.defaultTimeout
        self.keepAliveInterval = keepAliveInterval ?? HubConnection.defaultPingInterval
        self.statefulReconnectBufferSize = statefulReconnectBufferSize ?? HubConnection.defaultStatefulReconnectBufferSize
        self.refreshBeforeExpiration = refreshBeforeExpiration

        self.logger = logger
        self.retryPolicy = retryPolicy

        self.connection = connection
        self.hubProtocol = hubProtocol

        self.invocationBinder = DefaultInvocationBinder()
        self.invocationHandler = InvocationHandler()
        self.keepAliveScheduler = TimeScheduler(initialInterval: self.keepAliveInterval)
        self.serverTimeoutScheduler = TimeScheduler(initialInterval: self.serverTimeout)
        self.reconnectedHandlers = []
        self.reconnectingHandlers = []
    }

    public func start() async throws {
        if (connectionStatus != .Stopped) {
            throw SignalRError.invalidOperation("Start client while not in a stopped state.")
        }

        connectionStatus = .Connecting
        logger.log(level: .debug, message: "HubConnection starting")

        startTask = Task {
            do {
                await self.connection.onClose { [weak self] error in
                    guard let self else { return }
                    await self.handleConnectionClose(error: error)
                }
                await self.connection.onReceive { [weak self] prehandledData in
                    guard let self else { return }
                    await self.processIncomingData(prehandledData)
                }
                await self.connection.onAuthenticationRefreshRequired { [weak self] in
                    guard let self else { return }
                    try await self.handleAuthenticationRefreshRequired()
                }

                try await startInternal()
                logger.log(level: .debug, message: "HubConnection started")
                startSuccessfully = true
            } catch {
                connectionStatus = .Stopped
                stopping = false
                await keepAliveScheduler.stop()
                await serverTimeoutScheduler.stop()
                logger.log(level: .debug, message: "HubConnection start failed \(error)")
                throw error
            }
        }

        try await startTask!.value
    }

    public func stop() async {
        // 1. Before the start, it should be Stopped. Just return
        if (connectionStatus == .Stopped) {
            logger.log(level: .debug, message:"Call to HubConnection.stop ignored because it is already in the disconnected state.")
            return
        }

        // 2. Another stop is running, just wait for it
        if stopping {
            logger.log(level: .debug, message:"Call to HubConnection.stop ignored because it is already in the stopping state.")
            await stopTask?.value
            return
        }

        stopping = true
        cancelAuthenticationRefresh(includingInFlight: true)
        await self.connection.setFeature(feature: ConnectionFeature.Reconnect, value: false)

        // In this step, there's no other start running
        stopTask = Task {
            await stopInternal()
        }

        await stopTask!.value
    }

    public func send(method: String, arguments: Any...) async throws {
        let (nonstreamArguments, streamArguments) = splitStreamArguments(arguments: arguments)
        let streamIds = await invocationHandler.createClientStreamIds(count: streamArguments.count)
        let invocationMessage = InvocationMessage(target: method, arguments: AnyEncodableArray(nonstreamArguments), streamIds: streamIds, headers: nil, invocationId: nil)
        logger.log(level: .debug, message: "Sending message to target: \(method)")
        try await sendWithProtocol(invocationMessage)
        launchStreams(streamIds: streamIds, clientStreams: streamArguments)
    }
    
    private func splitStreamArguments(arguments: Any...) -> ([Any], [any AsyncSequence]) {
        var nonstreamArguments: [Any] = []
        var streamArguments: [any AsyncSequence] = []
        for argument in arguments {
            if let stream = argument as? (any AsyncSequence) {
                streamArguments.append(stream)
            } else {
                nonstreamArguments.append(argument)
            }
        }
        return (nonstreamArguments, streamArguments)
    }

    private func launchStreams(streamIds: [String], clientStreams: [any AsyncSequence]) {
        for i in 0 ..< streamIds.count {
            Task {
                let stream = clientStreams[i]
                var err: String? = nil
                do {
                    for try await item in stream {
                        let streamItem = StreamItemMessage(invocationId: streamIds[i], item: AnyEncodable(item), headers: nil)
                        try await sendWithProtocol(streamItem)
                    }
                } catch {
                    err = "\(error)"
                    logger.log(level: .error, message: "Fail to send client stream message :\(error)")
                }
                do {
                    let completionMessage = CompletionMessage(invocationId: streamIds[i], error: err, result: AnyEncodable(nil), headers: nil)
                    try await sendWithProtocol(completionMessage)
                } catch {
                    logger.log(level: .error, message: "Fail to send client stream complete message :\(error)")
                }
            }
        }
    }
    
    public func invoke(method: String, arguments: Any...) async throws -> Void {
        let (nonstreamArguments, streamArguments) = splitStreamArguments(arguments: arguments)
        let streamIds = await invocationHandler.createClientStreamIds(count: streamArguments.count)
        let (invocationId, tcs) = await invocationHandler.create()
        let invocationMessage = InvocationMessage(target: method, arguments: AnyEncodableArray(nonstreamArguments), streamIds: streamIds, headers: nil, invocationId: invocationId)
        logger.log(level: .debug, message: "Invoke message to target: \(method), invocationId: \(invocationId)")
        try await sendWithProtocol(invocationMessage)
        launchStreams(streamIds: streamIds, clientStreams: streamArguments)
        _ = try await tcs.task()
    }

    public func invoke<TReturn>(method: String, arguments: Any...) async throws -> TReturn {
        let (nonstreamArguments, streamArguments) = splitStreamArguments(arguments: arguments)
        let streamIds = await invocationHandler.createClientStreamIds(count: streamArguments.count)
        let (invocationId, tcs) = await invocationHandler.create()
        invocationBinder.registerReturnValueType(invocationId: invocationId, types: TReturn.self)
        let invocationMessage = InvocationMessage(target: method, arguments: AnyEncodableArray(nonstreamArguments), streamIds: streamIds, headers: nil, invocationId: invocationId)
        do {
            logger.log(level: .debug, message: "Invoke message to target: \(method), invocationId: \(invocationId)")
            try await sendWithProtocol(invocationMessage)
            launchStreams(streamIds: streamIds, clientStreams: streamArguments)
        } catch {
            await invocationHandler.cancel(invocationId: invocationId, error: error)
            invocationBinder.removeReturnValueType(invocationId: invocationId)
            throw error
        }

        if let returnVal = (try await tcs.task()) as? TReturn {
            return returnVal
        } else {
            throw SignalRError.invalidOperation("Cannot convert the result of the invocation to the specified type.")
        }
    }

    public func stream<Element>(method: String, arguments: Any...) async throws -> any StreamResult<Element> {
        let (nonstreamArguments, streamArguments) = splitStreamArguments(arguments: arguments)
        let streamIds = await invocationHandler.createClientStreamIds(count: streamArguments.count)
        let (invocationId, stream) = await invocationHandler.createStream()
        invocationBinder.registerReturnValueType(invocationId: invocationId, types: Element.self)
        let StreamInvocationMessage = StreamInvocationMessage(invocationId: invocationId, target: method, arguments: AnyEncodableArray(nonstreamArguments), streamIds: streamIds, headers: nil)
        do {
            logger.log(level: .debug, message: "Stream message to target: \(method), invocationId: \(invocationId)")
            try await sendWithProtocol(StreamInvocationMessage)
            launchStreams(streamIds: streamIds, clientStreams: streamArguments)
        } catch {
            await invocationHandler.cancel(invocationId: invocationId, error: error)
            invocationBinder.removeReturnValueType(invocationId: invocationId)
            throw error
        }

        let typedStream = AsyncThrowingStream<Element, Error> { continuation in
            Task {
                do {
                    for try await item in stream {
                        if let returnVal = item as? Element {
                            continuation.yield(returnVal)
                        } else {
                            throw SignalRError.invalidOperation("Cannot convert the result of the invocation to the specified type.")
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
        let streamResult = DefaultStreamResult(stream: typedStream)
        streamResult.onCancel = {
            do {
                let cancelInvocation = CancelInvocationMessage(invocationId: invocationId, headers: nil)
                await self.invocationHandler.cancel(invocationId: invocationId, error: SignalRError.streamCancelled)
                try await self.sendWithProtocol(cancelInvocation)
            } catch {}
        }

        return streamResult
    }

    internal func on(method: String, types: [Any.Type], handler: @escaping ([Any]) async throws -> Void) {
        invocationBinder.registerSubscription(methodName: method, types: types, handler: handler)
    }

    internal func on(method: String, types: [Any.Type], handler: @escaping ([Any]) async throws -> Any) {
        invocationBinder.registerSubscription(methodName: method, types: types, handler: handler)
    }

    public func off(method: String) {
        invocationBinder.removeSubscrioption(methodName: method)
    }

    public func onClosed(handler: @escaping (Error?) async -> Void) {
        closedHandlers.append(handler)
    }

    private func triggerClosedHandlers(error: Error?) async {
        for handler in closedHandlers {
            await handler(error)
        }
    }

    public func onReconnecting(handler: @escaping (Error?) async -> Void) {
        reconnectingHandlers.append(handler)
    }

    private func triggerReconnectingHandlers(error: Error?) async {
        for handler in reconnectingHandlers {
            await handler(error)
        }
    }

    public func onReconnected(handler: @escaping () async -> Void) {
        reconnectedHandlers.append(handler)
    }

    private func triggerReconnectedHandlers() async {
        for handler in reconnectedHandlers {
            await handler()
        }
    }

    /// Registers a handler that is called after authentication has been refreshed, either automatically or by `refreshAuthentication()`.
    /// The handler receives the new token lifetime in seconds, or nil if the server didn't report one.
    public func onAuthenticationRefreshed(handler: @escaping (TimeInterval?) async -> Void) {
        authenticationRefreshedHandlers.append(handler)
    }

    private func triggerAuthenticationRefreshedHandlers(tokenLifetime: TimeInterval?) async {
        for handler in authenticationRefreshedHandlers {
            await handler(tokenLifetime)
        }
    }

    /// Registers a handler that is called when an authentication refresh fails, either automatic or by `refreshAuthentication()`.
    /// A failed refresh doesn't close the connection and isn't retried automatically.
    public func onAuthenticationRefreshFailed(handler: @escaping (Error) async -> Void) {
        authenticationRefreshFailedHandlers.append(handler)
    }

    private func triggerAuthenticationRefreshFailedHandlers(error: Error) async {
        for handler in authenticationRefreshFailedHandlers {
            await handler(error)
        }
    }

    /// Refreshes the authentication of the active connection without reconnecting.
    /// Gets a new token from `HttpConnectionOptions.accessTokenFactory` and sends it to the server, which must have authentication refresh enabled.
    ///
    /// - Returns: The new token lifetime in seconds, or nil if the server didn't report one.
    @discardableResult
    public func refreshAuthentication() async throws -> TimeInterval? {
        guard connectionStatus == .Connected, !stopping else {
            throw SignalRError.invalidOperation("Cannot refresh authentication when the connection is not active.")
        }

        return try await performAuthenticationRefresh()
    }

    // Called when the server requires a refresh before the transport can continue, such as a long polling 409.
    // It can happen while the connection is still starting.
    private func handleAuthenticationRefreshRequired() async throws {
        guard connectionStatus != .Stopped, !stopping else {
            throw SignalRError.invalidOperation("Cannot refresh authentication when the connection is not active.")
        }
        _ = try await performAuthenticationRefresh()
    }

    // Runs one refresh at a time. A caller that asks while a refresh is in flight shares its result,
    // so that a slower, older response can't replace a newer token, and the handlers are called once per refresh.
    private func performAuthenticationRefresh() async throws -> TimeInterval? {
        if let inFlight = authenticationRefreshInFlight {
            return try await inFlight.task.value
        }

        let generation = connectionGeneration
        authenticationRefreshCount += 1
        let id = authenticationRefreshCount
        // Not a child task, so that a caller being cancelled (for example the scheduled refresh being replaced) doesn't cancel the refresh for the others
        let task = Task { [connection] in try await connection.refreshAuthentication() }
        authenticationRefreshInFlight = (id, task)

        let result: Result<TimeInterval?, Error>
        do {
            result = .success(try await task.value)
        } catch {
            result = .failure(error)
        }
        // Stopping or losing the connection cancels the refresh and forgets it
        let isInFlight = authenticationRefreshInFlight?.id == id
        if isInFlight {
            authenticationRefreshInFlight = nil
        }

        // The connection could have been stopped or restarted while waiting for the response
        let stillCurrent = isInFlight && generation == connectionGeneration && !stopping && connectionStatus != .Stopped
        switch result {
        case .success(let tokenLifetime):
            if stillCurrent {
                // While starting, the lifetime is picked up from the connection once the handshake completes
                if connectionStatus == .Connected {
                    scheduleAuthenticationRefresh(tokenLifetime: tokenLifetime)
                }
                await triggerAuthenticationRefreshedHandlers(tokenLifetime: tokenLifetime)
            }
            return tokenLifetime
        case .failure(let error):
            if stillCurrent {
                logger.log(level: .error, message: "Authentication refresh failed: \(error)")
                await triggerAuthenticationRefreshFailedHandlers(error: error)
            } else {
                logger.log(level: .debug, message: "Authentication refresh ended after the connection closed: \(error)")
            }
            throw error
        }
    }

    private func scheduleAuthenticationRefresh(tokenLifetime: TimeInterval?) {
        guard let refreshBeforeExpiration = refreshBeforeExpiration, let tokenLifetime = tokenLifetime else {
            return
        }

        cancelAuthenticationRefresh()

        // Wait for at least half of the lifetime, so that short-lived tokens don't cause constant refreshes
        let delay = max(tokenLifetime / 2, tokenLifetime - refreshBeforeExpiration)
        logger.log(level: .debug, message: "Scheduling an authentication refresh in \(delay) seconds")
        authenticationRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return // cancelled
            }
            await self?.runScheduledAuthenticationRefresh()
        }
    }

    private func runScheduledAuthenticationRefresh() async {
        guard !Task.isCancelled else { return }
        // Forget the current task so that scheduling the next refresh doesn't cancel it
        authenticationRefreshTask = nil
        // Errors are logged and reported to the onAuthenticationRefreshFailed handlers
        _ = try? await refreshAuthentication()
    }

    private func cancelAuthenticationRefresh(includingInFlight: Bool = false) {
        authenticationRefreshTask?.cancel()
        authenticationRefreshTask = nil
        if includingInFlight {
            // Otherwise a transport waiting for the refresh would hold up stopping
            authenticationRefreshInFlight?.task.cancel()
            authenticationRefreshInFlight = nil
        }
    }

    public func state() -> HubConnectionState {
        return connectionStatus
    }

    private func stopInternal() async {
        let previousStatus = connectionStatus
        if (previousStatus == .Stopped) {
            logger.log(level: .debug,message:"Call to HubConnection.stop ignored because it is already in the disconnected state.")
            return
        }
        logger.log(level: .debug,message:"Stopping HubConnection.")

        let startTask = self.startTask

        if (previousStatus == .Connected) {
            Task {
                do {
                    let closeMessage = CloseMessage(error: nil, allowReconnect: nil)
                    try await sendWithProtocol(closeMessage)
                } catch {
                    // Ignore, this is a best effort attempt to let the server know the client closed gracefully.
                }
            }
        }

        stopDuringStartError = SignalRError.connectionAborted
        handshakeRejector?(SignalRError.connectionAborted)

        // If currently waiting in a reconnect delay, cancel it and complete close immediately (TS parity)
        if let delayTask = reconnectDelayTask {
            logger.log(level: .debug, message: "Connection stopped during reconnect delay. Done reconnecting.")
            delayTask.cancel()
            reconnectDelayTask = nil
            await completeClose(error: nil)
            return
        }

        await connection.stop(error: nil)

        do {
            try await startTask?.value
        } catch {
            // If start failed, already in stopped state
        }
    }

    @Sendable internal func handleConnectionClose(error: Error?) async {
        logger.log(level: .information, message: "Connection closed")
        cancelAuthenticationRefresh(includingInFlight: true)
        stopDuringStartError = error ?? SignalRError.connectionAborted

        // Should not happen? It should either changed to stopped in another complete (which has called close handler) or in start() via throw
        if (connectionStatus == .Stopped) {
            logger.log(level: .warning, message: "Connection is stopped during connection close. It won't trigger close handlers.")
            return
        }

        stopDuringStartError = SignalRError.connectionAborted
        handshakeRejector?(SignalRError.connectionAborted)

        if (stopping) {
            await completeClose(error: error)
            return
        }

        // Several status possible
        // 1. Connecting: In this case, we're still in the control of start(), don't reconnect here but let start() fail (throw error in startInternal())
        // 2. Connected: In this case, we should reconnect
        // 3. Reconnecting: In this case, we're in the control of previous reconnect(), let that function handle the reconnection

        if (connectionStatus == .Connected) {
            do {
                try await reconnect(error: error)
            } catch {
                logger.log(level: .warning, message: "Connection reconnect failed: \(error)")
            }
        }
    }

    internal func reconnect(error: Error?) async throws {
        var retryCount = 0
        let startTime = DispatchTime.now()
        var elapsed: TimeInterval = 0.0
        var lastError: Error? = error

        // reconnect
        while let interval = retryPolicy.nextRetryInterval(retryContext: RetryContext(
            retryCount: retryCount,
            elapsed: elapsed,
            retryReason: lastError
        )) {
            try Task.checkCancellation()
            if (stopping) {
                break
            }

            logger.log(level: .debug, message: "Connection reconnecting")
            connectionStatus = .Reconnecting
            await triggerReconnectingHandlers(error: lastError)
            if (connectionStatus != .Reconnecting) {
                logger.log(level: .debug, message: "Connection left the reconnecting state in onreconnecting callback. Done reconnecting.")
                break
            }

            do {
                try await startInternal()

                // ConnectionState updated inside
                await triggerReconnectedHandlers()
                return
            } catch {
                lastError = error
                logger.log(level: .warning, message: "Connection reconnect failed: \(error)")
            }

            if (stopping) {
                break
            }

            // Sleep for next retry, but keep a handle so stop() can cancel immediately
            reconnectDelayTask = Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    // cancellation expected
                }
            }
            await reconnectDelayTask?.value
            reconnectDelayTask = nil

            retryCount += 1
            elapsed = Double(DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds) / 1_000_000_000
        }

        logger.log(level: .warning, message: "Connection reconnect exceeded retry policy")
        await completeClose(error: lastError)
    }

    // Internal for testing
    @Sendable internal func processIncomingData(_ prehandledData: StringOrData) async {
        var data: StringOrData? = prehandledData
        if (!receivedHandshakeResponse) {
            do {
                data = try processHandshakeResponse(prehandledData)
                receivedHandshakeResponse = true
            } catch {
                // close connection
            }
        }

        if (data == nil) {
            return
        }

        // show the data now
        if case .string(let str) = data {
            logger.log(level: .debug, message: "Received data: \(str)")
        } else if case .data(let data) = data {
            logger.log(level: .debug, message: "Received data: \(data)")
        }

        do {
            let hubMessage = try hubProtocol.parseMessages(input: data!, binder: invocationBinder)
            for message in hubMessage {
                if let messageBuffer = self.messageBuffer {
                    if !(try await messageBuffer.shouldProcessMessage(message)) {
                        // Don't process the message, we are either waiting for a SequenceMessage or received a duplicate message
                        continue
                    }
                }
                await dispatchMessage(message)
            }
        } catch {
            logger.log(level: .error, message: "Error parsing messages: \(error)")
        }
    }

    func dispatchMessage(_ message: HubMessage) async {
        await serverTimeoutScheduler.refreshSchduler()

        switch message {
        case let message as InvocationMessage:
            // Invoke a method
            logger.log(level: .debug, message: "Invocation message received for method: \(message.target)")
            do {
                try await invokeClientMethod(message: message)
            } catch {
                logger.log(level: .error, message: "Error invoking method: \(error)")
            }
            break
        case let message as StreamItemMessage:
            logger.log(level: .debug, message: "Stream item message received for invocation: \(message.invocationId!)")
            await invocationHandler.setStreamItem(message: message)
            break
        case let message as CompletionMessage:
            logger.log(level: .debug, message: "Completion message received for invocation: \(message.invocationId!), error: \(message.error ?? "nil"), result: \(message.result.value ?? "nil")")
            await invocationHandler.setResult(message: message)
            invocationBinder.removeReturnValueType(invocationId: message.invocationId!)
            break
        case _ as PingMessage:
            // Don't care about the content of ping
            break
        case let message as CloseMessage:
            logger.log(level: .information, message: "Close message received from server.")
            let error = message.error != nil ? SignalRError.invalidOperation("Server returned an error on close: " + message.error!) : nil
            // See https://github.com/dotnet/aspnetcore/blob/v9.0.9/src/SignalR/clients/ts/signalr/src/HubConnection.ts#L645
            if message.allowReconnect == true {
                Task {
                    await connection.stop(error: error)
                }
            } else {
                // We cannot await stopInternal() here, but subsequent calls to stop() will await this if stopInternal() is still ongoing.
                self.stopTask = Task {
                    await stopInternal()
                }
            }

            break;
        case let message as AckMessage:
            let result = await self.messageBuffer?.ack(sequenceId: message.sequenceId);
            if (result == false) {
                logger.log(level: .warning, message: "Ack message received for sequenceId: \(message.sequenceId), but failed.")
            }
            break
        case let message as SequenceMessage:
            if let messageBuffer = self.messageBuffer {
                await messageBuffer.resetSequenceMessage(message: message)
            } else {
                logger.log(level: .warning, message: "Sequence message received but no message buffer is available.")
            }
            break
        default:
            logger.log(level: .warning, message: "Unknown message type: \(message)")
        }
    }

    private func invokeClientMethod(message: InvocationMessage) async throws {
        guard let handler = invocationBinder.getHandler(methodName: message.target) else {
            logger.log(level: .warning, message: "No handler registered for method: \(message.target)")
            if let invocationId = message.invocationId {
                logger.log(level: .warning, message: "No result given for method: \(message.target), and invocationId: \(invocationId)")
                let completionMessage = CompletionMessage(invocationId: invocationId, error: "No handler registered for method: \(message.target)", result: AnyEncodable(nil), headers: nil)
                try await sendWithProtocol(completionMessage)
            }
            return            
        }

        let expectResponse = message.invocationId != nil
        if (expectResponse) {
            var result: Any? = try await handler(message.arguments.value ?? [])
            if (result is Void) {
                // Void is not encodeable
                result = nil
            }
            let completionMessage = CompletionMessage(invocationId: message.invocationId!, error: nil, result: AnyEncodable(result), headers: nil)
            try await sendWithProtocol(completionMessage)
        } else {
            _ = try await handler(message.arguments.value ?? [])
        }
    }

    private func completeClose(error: Error?) async {
        connectionStatus = .Stopped
        stopping = false
        cancelAuthenticationRefresh(includingInFlight: true)
        await keepAliveScheduler.stop()
        await serverTimeoutScheduler.stop()

        if (self.messageBuffer != nil) {
            await self.messageBuffer?.close()
            self.messageBuffer = nil
        }

        // Either throw from start(), either call close handlers
        if (startSuccessfully) {
            startSuccessfully = false
            await triggerClosedHandlers(error: error)
        }
    }

    private func startInternal() async throws {
        try Task.checkCancellation()

        guard stopping == false else {
            throw SignalRError.invalidOperation("Stopping is called")
        }

        logger.log(level: .debug, message: "Starting HubConnection")

        stopDuringStartError = nil
        connectionGeneration += 1
        await keepAliveScheduler.stop() // make sure to stop the keepalive scheduler
        await serverTimeoutScheduler.stop() // make sure to stop the server timeout scheduler

        try await connection.start(transferFormat: hubProtocol.transferFormat)

        // After connection open, perform handshake
        var version = hubProtocol.version
        if !(await connection.features[ConnectionFeature.Reconnect] as? Bool ?? false) {
            // Stateful Reconnect starts with HubProtocol version 2, newer clients connecting to older servers will fail to connect due to
            // the handshake only supporting version 1, so we will try to send version 1 during the handshake to keep old servers working.
            version = 1;
        }

        receivedHandshakeResponse = false
        let handshakeRequest = HandshakeRequestMessage(protocol: hubProtocol.name, version: version)

        logger.log(level: .debug, message: "Sending handshake request message.")

        do {
            _ = try await withUnsafeThrowingContinuation { continuation in 
                var hanshakeFinished: Bool = false
                handshakeResolver = { message in
                    if (hanshakeFinished) {
                        return
                    }
                    hanshakeFinished = true
                    continuation.resume(returning: message)
                }
                handshakeRejector = { error in
                    if (hanshakeFinished) {
                        return
                    }
                    hanshakeFinished = true
                    continuation.resume(throwing: error)
                }

                // Send handshake request
                Task {
                    do {
                        try await self.sendMessageInternal(.string(HandshakeProtocol.writeHandshakeRequest(handshakeRequest: handshakeRequest)))
                        logger.log(level: .debug, message: "Sent handshake request message with version: \(version), protocol: \(hubProtocol.name)")
                    } catch {
                        self.handshakeRejector?(error)
                    }
                }
            }

            let useStatefulReconnect = await (self.connection.features[ConnectionFeature.Reconnect] as? Bool) == true
            if useStatefulReconnect {
                self.messageBuffer = MessageBuffer(
                    bufferSize: self.statefulReconnectBufferSize,
                    hubProtocol: self.hubProtocol,
                    connection: self.connection
                )
                try await self.messageBuffer?.ResetDequeue();
                await self.connection.setFeature(
                    feature: ConnectionFeature.Disconnected, 
                    value: { [weak self] () async -> Void in
                        _ = await self?.messageBuffer?.disconnected()
                })
                await self.connection.setFeature(
                    feature: ConnectionFeature.Resend, 
                    value: { [weak self] () async -> Any? in
                        return try? await self?.messageBuffer?.resend()
                })
            }

            if (!(await connection.inherentKeepAlive)) {
                await keepAliveScheduler.start {
                    do {
                        let state = self.state()
                        if (state == .Connected) {
                            try await self.sendPing()
                        }
                    } catch {
                        self.logger.log(level: .debug, message: "Error sending ping: \(error)") // We don't care about this error
                    }
                }
            }
            await serverTimeoutScheduler.start {
                self.logger.log(level: .warning, message: "Server timeout")
                await self.connection.stop(error: SignalRError.serverTimeout(self.serverTimeout))
            }

            let tokenLifetime = await connection.tokenLifetime

            guard stopDuringStartError == nil else {
                throw stopDuringStartError!
            }

            // IMPORTANT: There should be no async code start from here. Otherwise, we may lost the control of the connection lifecycle
            // Either the error throw by stopDuringStartError, either it's connected status so `handleConnectionClose` can call reconnect there.

            connectionStatus = .Connected
            scheduleAuthenticationRefresh(tokenLifetime: tokenLifetime)

            logger.log(level: .debug, message: "Handshake completed")
        } catch {
            logger.log(level: .error, message: "Handshake failed: \(error)")
            throw error
        }
    }

    private func sendMessageInternal(_ content: StringOrData) async throws {
        await resetKeepAlive()
        try await connection.send(content)
    }

    private func sendWithProtocol(_ message: HubMessage) async throws {
        if self.messageBuffer != nil {
            try await self.messageBuffer?.send(message: message)
        }
        else {
            let data = try hubProtocol.writeMessage(message: message)
            try await sendMessageInternal(data)
        }
    }

    private func processHandshakeResponse(_ content: StringOrData) throws -> StringOrData? {
        var remainingData: StringOrData?
        var handshakeResponse: HandshakeResponseMessage

        do {
            (remainingData, handshakeResponse) = try HandshakeProtocol.parseHandshakeResponse(data: content)
        } catch {
            logger.log(level: .error, message: "Error parsing handshake response: \(error)")
            handshakeRejector?(error)
            throw error
        }

        if (handshakeResponse.error != nil) {
            logger.log(level: .error, message: "Server returned handshake error: \(handshakeResponse.error!)") 
            let error = SignalRError.handshakeError(handshakeResponse.error!)
            handshakeRejector?(error)
            throw error
        } else {
            logger.log(level: .debug, message: "Handshake compeleted")
        }

        handshakeResolver?(handshakeResponse)
        return remainingData
    }

    private func resetKeepAlive() async {
        let inherentKeepAlive = await connection.inherentKeepAlive
        if (inherentKeepAlive) {
            await keepAliveScheduler.stop()
            return
        }

        await keepAliveScheduler.refreshSchduler()
    }

    private func sendPing() async throws {
        let pingMessage = PingMessage()
        try await sendWithProtocol(pingMessage)
    }

    private class SubscriptionEntity {
        public let types: [Any.Type]
        public let callback: ([Any]) async throws -> Any

        init(types: [Any.Type], callback: @escaping ([Any]) async throws -> Any) {
            self.types = types
            self.callback = callback
        }
    }

    private struct DefaultInvocationBinder: InvocationBinder, @unchecked Sendable {
        private let lock = DispatchSemaphore(value: 1)
        private var subscriptionHandlers: [String: SubscriptionEntity] = [:]
        private var returnValueHandler: [String: Any.Type] = [:]

        mutating func registerSubscription(methodName: String, types: [Any.Type], handler: @escaping ([Any]) async throws -> Any) {
            lock.wait()
            defer { lock.signal() }
            subscriptionHandlers[methodName] = SubscriptionEntity(types: types, callback: handler)
        }

        mutating func removeSubscrioption(methodName: String) {
            lock.wait()
            defer { lock.signal() }
            subscriptionHandlers[methodName] = nil
        }

        mutating func registerReturnValueType(invocationId: String, types: Any.Type) {
            lock.wait()
            defer { lock.signal() }
            returnValueHandler[invocationId] = types
        }

        mutating func removeReturnValueType(invocationId: String) {
            lock.wait()
            defer { lock.signal() }
            returnValueHandler[invocationId] = nil
        }

        func getHandler(methodName: String) -> (([Any]) async throws -> Any)? {
            lock.wait()
            defer { lock.signal() }
            return subscriptionHandlers[methodName]?.callback
        }

        func getReturnType(invocationId: String) -> (any Any.Type)? {
            lock.wait()
            defer { lock.signal() }
            return returnValueHandler[invocationId]
        }

        func getParameterTypes(methodName: String) -> [any Any.Type] {
            lock.wait()
            defer { lock.signal() }
            return subscriptionHandlers[methodName]?.types ?? []
        }

        func getStreamItemType(streamId: String) -> (any Any.Type)? {
            lock.wait()
            defer { lock.signal() }
            return returnValueHandler[streamId] 
        }   
    }

    private actor InvocationHandler {
        private var invocations: [String: InvocationType] = [:]
        private var id = 0

        func create() async -> (String, TaskCompletionSource<Any?>) {
            let id = nextId()
            let tcs = TaskCompletionSource<Any?>()
            invocations[id] = .Invocation(tcs)
            return (id, tcs)
        }

        func createStream() async -> (String, AsyncThrowingStream<Any?, Error>) {
            let id = nextId()
            let stream = AsyncThrowingStream<Any?, Error> { continuation in
                invocations[id] = .Stream(continuation)
            }
            return (id, stream)
        }
        
        func createClientStreamIds(count: Int) -> [String] {
            var streamIds: [String] = []
            for _ in 0 ..< count {
                streamIds.append(nextId())
            }
            return streamIds
        }

        func setResult(message: CompletionMessage) async {
            if let invocation = invocations[message.invocationId!] {
                invocations[message.invocationId!] = nil

                if case .Invocation(let tcs) = invocation {
                    if (message.error != nil) {
                        _ = await tcs.trySetResult(.failure(SignalRError.invocationError(message.error!)))
                    } else {
                        _ = await tcs.trySetResult(.success(message.result.value))
                    }
                } else if case .Stream(let continuation) = invocation {
                    if (message.error != nil) {
                        continuation.finish(throwing: SignalRError.invocationError(message.error!))
                    } else {
                        if (message.result.value != nil) {
                            continuation.yield(message.result.value!)
                        }
                        continuation.finish()
                    }
                }
            }
        }

        func setStreamItem(message: StreamItemMessage) async {
            if let invocation = invocations[message.invocationId!] {
                if case .Stream(let continuation) = invocation {
                    continuation.yield(message.item.value)
                }
            }
        }

        func cancel(invocationId: String, error: Error) async {
            if let invocation = invocations[invocationId] {
                invocations[invocationId] = nil
                if case .Invocation(let tcs) = invocation {
                    _ = await tcs.trySetResult(.failure(error))
                } else if case .Stream(let continuation) = invocation {
                    continuation.finish(throwing: error)
                }
            } 
        }

        private func nextId() -> String {
            id = id + 1
            return String(id)
        }

        private enum InvocationType {
            case Invocation(TaskCompletionSource<Any?>)
            case Stream(AsyncThrowingStream<Any?, Error>.Continuation)
        }
    }

    private class DefaultStreamResult<Element>: StreamResult {
        internal var onCancel: (() async -> Void)?
        public var stream: AsyncThrowingStream<Element, Error>

        init(stream: AsyncThrowingStream<Element, Error>) {
            self.stream = stream
        }

        func cancel() async {
            await onCancel?()
        }
    }
}

public enum HubConnectionState: Sendable {
    // The connection is stopped. Start can only be called if the connection is in this state.
    case Stopped
    case Connecting
    case Connected
    case Reconnecting
}
