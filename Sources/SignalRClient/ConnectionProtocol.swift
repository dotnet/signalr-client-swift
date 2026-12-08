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
    // The access token lifetime from the negotiate response, nil if the server didn't report one
    var initialTokenLifetime: TimeInterval? { get async }
    // Returns the new access token lifetime, nil if the server didn't report one
    func refreshAuthentication() async throws -> TimeInterval?
}