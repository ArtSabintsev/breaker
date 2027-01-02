import Foundation
import Network
import XCTest
import CTorNoLzma
@preconcurrency import TorCore

final class TorSlimTests: XCTestCase {
    /// Verifies that the slim C-Tor 0.4.9.18 + OpenSSL 4.1.1 + libevent 2.1.13-stable
    /// static library starts inside `TorThread`, binds its ephemeral loopback ControlPort
    /// with cookie auth, responds to `GETINFO version`, exposes reachable `SocksPort` and
    /// `HTTPTunnelPort` listeners, and cleanly cycles `SETCONF DisableNetwork=1 -> 0`
    /// with fresh re-bound listener ports (matching `App/Network/TorTransport.swift`).
    func testEmbeddedTorControlPortListenersAndDisableNetworkCycle() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TorSlimTests-\(UUID().uuidString)", isDirectory: true)
        let dataDir = baseDir.appendingPathComponent("data", isDirectory: true)
        let cacheDir = baseDir.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let config = TorConfiguration()
        config.ignoreMissingTorrc = true
        config.cookieAuthentication = true
        config.autoControlPort = true
        config.avoidDiskWrites = false
        config.clientOnly = true
        config.dataDirectory = dataDir
        config.cacheDirectory = cacheDir
        config.options = [
            "SocksPort": "127.0.0.1:auto IsolateDestAddr",
            "HTTPTunnelPort": "127.0.0.1:auto IsolateDestAddr",
            "KeepalivePeriod": "60",
            "NewCircuitPeriod": "30",
            "MaxCircuitDirtiness": "600",
        ]

        XCTAssertTrue(config.compile().count.isMultiple(of: 2))

        if TorThread.active == nil {
            let thread = TorThread(configuration: config)
            thread.start()
        }

        let controlPortFile = try XCTUnwrap(config.controlPortFile)
        let (host, controlPort, cookie) = try await waitForControlCredentials(
            controlPortFile: controlPortFile,
            config: config,
            timeoutSeconds: 15
        )
        XCTAssertEqual(host, "127.0.0.1")
        XCTAssertGreaterThan(controlPort, 0)
        XCTAssertFalse(cookie.isEmpty)

        let controller = try await openAuthenticatedController(host: host, port: controlPort, cookie: cookie)

        // 1. Verify GETINFO version reports Tor 0.4.9.18.
        let versionVals = try await getInfo(controller: controller, keys: ["version"])
        XCTAssertEqual(versionVals.count, 1)
        XCTAssertTrue(
            versionVals[0].contains("0.4.9.18"),
            "Expected Tor 0.4.9.18, got: \(versionVals[0])"
        )

        // 2. Verify both SocksPort and HTTPTunnelPort are bound and accepting loopback TCP.
        let (initialSocks, initialHTTP) = try await waitForListeners(controller: controller, timeoutSeconds: 10)
        XCTAssertGreaterThan(initialSocks, 0)
        XCTAssertGreaterThan(initialHTTP, 0)
        XCTAssertNotEqual(initialSocks, initialHTTP)
        try await assertLoopbackTCPReachable(port: initialSocks)
        try await assertLoopbackTCPReachable(port: initialHTTP)

        // 3. Cycle SETCONF DisableNetwork=1 -> verify listeners close -> SETCONF DisableNetwork=0.
        let paused = await setConf(controller: controller, key: "DisableNetwork", value: "1")
        XCTAssertTrue(paused, "SETCONF DisableNetwork=1 must succeed")

        try await Task.sleep(nanoseconds: 300_000_000)

        let disabledState = try await getInfo(controller: controller, keys: ["net/listeners/socks", "net/listeners/httptunnel"])
        XCTAssertEqual(disabledState.count, 2)
        XCTAssertNil(parsePort(disabledState[0]), "SocksPort should close when DisableNetwork=1")
        XCTAssertNil(parsePort(disabledState[1]), "HTTPTunnelPort should close when DisableNetwork=1")

        let resumed = await setConf(controller: controller, key: "DisableNetwork", value: "0")
        XCTAssertTrue(resumed, "SETCONF DisableNetwork=0 must succeed")

        let (resumedSocks, resumedHTTP) = try await waitForListeners(controller: controller, timeoutSeconds: 10)
        XCTAssertGreaterThan(resumedSocks, 0)
        XCTAssertGreaterThan(resumedHTTP, 0)
        try await assertLoopbackTCPReachable(port: resumedSocks)
        try await assertLoopbackTCPReachable(port: resumedHTTP)

        // 4. Verify TorX25519KeyPair (linked from tor-slim.a curve25519 + base32).
        let keypair = TorX25519KeyPair()
        XCTAssertNotNil(keypair.privateKey)
        XCTAssertNotNil(keypair.publicKey)
        XCTAssertGreaterThan(keypair.privateKey?.count ?? 0, 40)
        XCTAssertGreaterThan(keypair.publicKey?.count ?? 0, 40)

        // Cleanly disable network before test process exits (do NOT call disconnect(), which sends SIGNAL SHUTDOWN asynchronously).
        _ = await setConf(controller: controller, key: "DisableNetwork", value: "1")
    }

    // MARK: - Helpers

    private func waitForControlCredentials(
        controlPortFile: URL,
        config: TorConfiguration,
        timeoutSeconds: Double
    ) async throws -> (host: String, port: UInt16, cookie: Data) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let text = try? String(contentsOf: controlPortFile, encoding: .utf8),
               let (host, port) = parseControlPortFile(text),
               let cookie = config.cookie,
               !cookie.isEmpty
            {
                return (host, port, cookie)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("Timed out waiting for Tor controlport and cookie files")
        throw CancellationError()
    }

    private func parseControlPortFile(_ text: String) -> (String, UInt16)? {
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("PORT=") else { continue }
            let endpoint = String(line.dropFirst("PORT=".count))
            guard let colon = endpoint.lastIndex(of: ":"),
                  let port = UInt16(endpoint[endpoint.index(after: colon)...]),
                  port > 0
            else { continue }
            let host = String(endpoint[..<colon])
            return (host, port)
        }
        return nil
    }

    private func parsePort(_ raw: String) -> UInt16? {
        for token in raw.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace) {
            let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if let colon = cleaned.lastIndex(of: ":"),
               let port = UInt16(cleaned[cleaned.index(after: colon)...]),
               port > 0
            {
                return port
            }
        }
        return nil
    }

    private func openAuthenticatedController(host: String, port: UInt16, cookie: Data) async throws -> TorController {
        let ctrl = TorController(socketHost: host, port: port)
        if !ctrl.isConnected {
            try ctrl.connect()
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ctrl.authenticate(with: cookie) { ok, err in
                if ok {
                    cont.resume()
                } else {
                    cont.resume(throwing: err ?? NSError(domain: "TorSlimTests", code: 1))
                }
            }
        }
        return ctrl
    }

    private func getInfo(controller: TorController, keys: [String]) async throws -> [String] {
        await withCheckedContinuation { cont in
            controller.getInfoForKeys(keys) { values in
                cont.resume(returning: values)
            }
        }
    }

    private func setConf(controller: TorController, key: String, value: String) async -> Bool {
        await withCheckedContinuation { cont in
            controller.setConfForKey(key, withValue: value) { ok, _ in
                cont.resume(returning: ok)
            }
        }
    }

    private func waitForListeners(controller: TorController, timeoutSeconds: Double) async throws -> (UInt16, UInt16) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let vals = try await getInfo(controller: controller, keys: ["net/listeners/socks", "net/listeners/httptunnel"])
            if vals.count == 2, let s = parsePort(vals[0]), let h = parsePort(vals[1]) {
                return (s, h)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("Timed out waiting for Tor SocksPort and HTTPTunnelPort listeners")
        throw CancellationError()
    }

    private func assertLoopbackTCPReachable(port: UInt16) async throws {
        let nwPort = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let conn = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var done = false
        }
        let gate = Gate()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "TorSlimTests.tcp")
            let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                gate.lock.lock()
                guard !gate.done else {
                    gate.lock.unlock()
                    return
                }
                gate.done = true
                gate.lock.unlock()
                conn.stateUpdateHandler = nil
                conn.cancel()
                cont.resume(with: result)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let err):
                    finish(.failure(err))
                case .cancelled:
                    finish(.failure(CancellationError()))
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3.0) {
                finish(.failure(NSError(domain: "TorSlimTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "TCP probe timed out on port \(port)"])))
            }
        }
    }
}
