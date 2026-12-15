# Release History

## 1.0.1

### Bugs Fixed
- Fix MessagePack string encoding to use the UTF-8 byte count in str headers
- Limit MessagePack container nesting depth and validate declared container lengths when decoding
- Fix a crash when a stream item value is null
- Throw `SignalRError.invalidUrl` instead of crashing on malformed negotiate and connect URLs

### Other Changes
- Bound group history and validate input sizes in the AIStream sample server

## 1.0.0

### Features Added
- Support stateful reconnect
- Enable hub protocol version 2
- Add E2E tests

### Bugs Fixed
- Make HubConnectionState Sendable
- Fix address reference cycle between HubConnection and HttpConnection

## 1.0.0-preview.4

### Bugs Fixed

- Fix the accessbility of HttpConnectionOptions

### Features Added

- Support client to server streaming

## 1.0.0-preview.3

### Bugs Fixed

- Fix the WebSocketTransport query issue

## 1.0.0-preview.2

### Bugs Fixed

- Fix the hub protocol version to 1

## 1.0.0-preview.1

### Features Added
- The initial preview release of the library
