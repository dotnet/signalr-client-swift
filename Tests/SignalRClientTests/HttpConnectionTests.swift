// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

import Foundation
import XCTest
@testable import SignalRClient

private actor NegotiateHttpClient: HttpClient {
    private let negotiateResponse: String

    init(negotiateResponse: String) {
        self.negotiateResponse = negotiateResponse
    }

    func send(request: HttpRequest) async throws -> (StringOrData, HttpResponse) {
        return (.string(negotiateResponse), HttpResponse(statusCode: 200))
    }
}

final class HttpConnectionTests: XCTestCase {
    func testStart_MalformedRedirectUrl_Throws() async {
        var options = HttpConnectionOptions()
        options.httpClient = NegotiateHttpClient(negotiateResponse: #"{"url":"http://["}"#)
        let connection = HttpConnection(url: "http://localhost/hub", options: options)

        do {
            try await connection.start()
            XCTFail("start() should throw for a malformed redirect url")
        } catch {
            XCTAssertEqual(error as? SignalRError, SignalRError.invalidUrl("http://["))
        }
    }
}
