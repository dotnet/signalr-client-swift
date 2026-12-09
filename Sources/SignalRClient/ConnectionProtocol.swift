// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

import Foundation

enum ConnectionFeature: String, CaseIterable {
    case Reconnect = "reconnect"
    case Resend = "resend"
    case Disconnected = "disconnected"
}

protocol ConnectionProtocol: AnyObject, Sendable {
    func onReceive(_ handler: @escaping Transport.OnReceiveHandler) async
    func onClose(_ handler: @escaping Transport.OnCloseHander) async
    func start(transferFormat: TransferFormat) async throws
    func send(_ data: StringOrData) async throws
    func stop(error: Error?) async
    var inherentKeepAlive: Bool { get async }
    var features: [ConnectionFeature: Any] { get async }
    func setFeature(feature: ConnectionFeature, value: Any) async
    // The access token lifetime from the latest negotiate or refresh response, nil if the server didn't report one
    var tokenLifetime: TimeInterval? { get async }
    // Returns the new access token lifetime, nil if the server didn't report one
    func refreshAuthentication() async throws -> TimeInterval?
    // Called when the server requires an authentication refresh before the transport can continue.
    // The handler does the refresh, so that it's reported and scheduled like any other refresh.
    func onAuthenticationRefreshRequired(_ handler: (@Sendable () async throws -> Void)?) async
}