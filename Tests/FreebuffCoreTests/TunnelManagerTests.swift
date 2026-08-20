import Foundation
import Testing
@testable import FreebuffCore

private final class CallCounter: @unchecked Sendable {
    var value = 0
}

struct TunnelManagerTests {
    @Test
    func extractsQuickTunnelURLFromCloudflaredOutput() {
        let samples = [
            "Your quick Tunnel has been created! Visit it at (https://lucky-foxes-1234.trycloudflare.com)",
            "2026-08-20T10:00:00Z INF +--------------------------------------------------------------------------------------------",
            "|  Your quick Tunnel has been created! Visit it at (https://a1-b2-c3-xyz.trycloudflare.com)",
            "random text without a url",
        ]
        #expect(TunnelManager.extractQuickTunnelURL(from: samples[0]) == "https://lucky-foxes-1234.trycloudflare.com")
        #expect(TunnelManager.extractQuickTunnelURL(from: samples[2]) == "https://a1-b2-c3-xyz.trycloudflare.com")
        #expect(TunnelManager.extractQuickTunnelURL(from: samples[3]) == nil)
    }

    @Test
    func startWithoutBinaryReportsInstallNeeded() async throws {
        let manager = TunnelManager(binaryProbe: { nil })
        let calls = CallCounter()
        manager.stateHandler = { _ in calls.value += 1 }

        manager.start(targetPort: 8877)
        try await Task.sleep(for: .milliseconds(300))

        let snapshot = manager.snapshot()
        guard case .failed(let message) = snapshot.state else {
            Issue.record("expected failed state, got \(snapshot.state)")
            return
        }
        #expect(snapshot.binaryPath == nil)
        #expect(message.contains("cloudflared"))
        #expect(calls.value >= 1)
    }

    @Test
    func startWithInvalidBinaryReportsLaunchFailure() async throws {
        let manager = TunnelManager(binaryProbe: { "/nonexistent/cloudflared" })
        manager.start(targetPort: 8877)
        try await Task.sleep(for: .milliseconds(300))

        guard case .failed(let message) = manager.snapshot().state else {
            Issue.record("expected failed state")
            return
        }
        #expect(message.contains("无法启动"))
    }

    @Test
    func stopWithoutStartKeepsStopped() async throws {
        let manager = TunnelManager(binaryProbe: { nil })
        manager.stop()
        try await Task.sleep(for: .milliseconds(100))
        #expect(manager.snapshot().state == .stopped)
    }

    @Test
    func namedModeWithoutCertificateRequestsLogin() async throws {
        let manager = TunnelManager(binaryProbe: { "/usr/bin/true" }, certProbe: { false })
        manager.start(targetPort: 8877, mode: .named(name: "freebuff-api", hostname: "api.example.com"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(manager.snapshot().state == .needsLogin)
    }

    @Test
    func loginWithoutCertificateReportsFailure() async throws {
        let manager = TunnelManager(binaryProbe: { "/usr/bin/true" }, certProbe: { false })
        manager.loginToCloudflare()
        try await Task.sleep(for: .milliseconds(400))
        guard case .failed(let message) = manager.snapshot().state else {
            Issue.record("expected failed state after incomplete login")
            return
        }
        #expect(message.contains("登录"))
    }

    /// Writes an executable fake-cloudflared script. `tunnel create` and
    /// `tunnel route dns` exit 0 instantly; the spawned `run` process behaves
    /// as the given body describes.
    private func makeCloudflaredScript(_ runBody: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tunnel-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("cloudflared")
        let script = """
        #!/bin/bash
        if [[ "$*" == *"route dns"* || "$*" == *"tunnel create"* ]]; then
          exit 0
        fi
        \(runBody)
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    @Test
    func namedTunnelShowsActiveOnlyAfterEdgeRegisters() async throws {
        let binary = try makeCloudflaredScript("""
        echo "Registered tunnel connection"
        sleep 5
        """)
        let manager = TunnelManager(binaryProbe: { binary }, certProbe: { true })
        manager.start(targetPort: 8877, mode: .named(name: "freebuff-api", hostname: "api2.biggermax.xyz"))
        // Give the spawn + stdout pipeline generous time under parallel test load.
        try await Task.sleep(for: .seconds(3))
        guard case .active(let url) = manager.snapshot().state else {
            Issue.record("expected active after edge connection, got \(manager.snapshot().state)")
            return
        }
        #expect(url == "https://api2.biggermax.xyz")
    }

    @Test
    func namedTunnelFailsWhenEdgeNeverRegisters() async throws {
        // The run process stays alive but never reports a registered edge
        // connection: previously the UI would flip to ACTIVE after 8s anyway.
        let binary = try makeCloudflaredScript("""
        echo "error unable to reach the cloudflare edge"
        sleep 30
        """)
        let manager = TunnelManager(
            binaryProbe: { binary },
            certProbe: { true },
            namedReadyTimeout: 2
        )
        manager.start(targetPort: 8877, mode: .named(name: "freebuff-api", hostname: "api2.biggermax.xyz"))
        try await Task.sleep(for: .seconds(4))
        guard case .failed(let message) = manager.snapshot().state else {
            Issue.record("expected failed, got \(manager.snapshot().state)")
            return
        }
        #expect(message.contains("边缘"))
        #expect(message.contains("edge"))
    }

    @Test
    func namedModeWithCertificateRunsCLISequence() async throws {
        // /usr/bin/true exits instantly with success, so tunnel create/route
        // succeed and the run process keeps restarting until attempts run out.
        let manager = TunnelManager(binaryProbe: { "/usr/bin/true" }, certProbe: { true })
        manager.start(targetPort: 8877, mode: .named(name: "freebuff-api", hostname: "api.example.com"))
        try await Task.sleep(for: .seconds(5))
        let finalState = manager.snapshot().state
        guard case .failed(let message) = finalState else {
            Issue.record("expected failed state, got \(finalState)")
            return
        }
        #expect(message.contains("重试"))
    }
}