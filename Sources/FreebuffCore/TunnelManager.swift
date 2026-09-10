import Foundation
import AppKit

public enum TunnelMode: Sendable, Equatable {
    case quick
    case named(name: String, hostname: String)
}

public enum TunnelState: Sendable, Equatable {
    case stopped
    case locating
    case installing
    case loggingIn
    case needsLogin
    case starting
    case active(url: String)
    case failed(message: String)

    public var title: String {
        switch self {
        case .stopped: "未开启"
        case .locating: "正在查找 cloudflared…"
        case .installing: "正在安装 cloudflared…"
        case .loggingIn: "等待浏览器登录…"
        case .needsLogin: "需要登录 Cloudflare"
        case .starting: "正在建立隧道…"
        case .active: "隧道已建立"
        case .failed: "隧道异常"
        }
    }
}

public struct TunnelSnapshot: Sendable, Equatable {
    public let state: TunnelState
    public let binaryPath: String?
    public let activeURL: String?
    /// Set when the hostname's DNS record already existed (it may still point
    /// at a deleted/older tunnel).
    public let dnsWarning: String?

    public init(state: TunnelState, binaryPath: String? = nil, activeURL: String? = nil, dnsWarning: String? = nil) {
        self.state = state
        self.binaryPath = binaryPath
        self.activeURL = activeURL
        self.dnsWarning = dnsWarning
    }
}

/// Thread-safe rolling buffer for scanning cloudflared output.
private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ data: Data) {
        let chunk = String(decoding: data, as: UTF8.self)
        lock.lock()
        text += chunk
        if text.utf8.count > 4096 {
            text = String(text.suffix(2048))
        }
        lock.unlock()
    }

    func quickTunnelURL() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return TunnelManager.extractQuickTunnelURL(from: text)
    }

    func contains(_ needle: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return text.localizedCaseInsensitiveContains(needle)
    }

    func tail(_ limit: Int = 600) -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(text.suffix(limit))
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        text = ""
    }
}

/// Manages cloudflared quick or named-tunnel subprocesses. The tunnel is opt-in
/// and only consumes memory while active; stopping it terminates the child.
public final class TunnelManager: @unchecked Sendable {
    public typealias StateHandler = @Sendable (TunnelSnapshot) -> Void

    private let queue = DispatchQueue(label: "com.freebuff2api.tunnel", qos: .utility)
    private let binaryProbe: @Sendable () -> String?
    private let certProbe: @Sendable () -> Bool

    private static let maxRestartAttempts = 2

    private var process: Process?
    private var pipes: [Pipe] = []
    private let outputBuffer = OutputBuffer()
    private var state: TunnelState = .stopped
    private var binaryPath: String?
    private var activeURL: String?
    private var dnsWarning: String?
    private var pendingFailureMessage: String?
    private var restartAttempts = 0
    private var isStopping = false
    private var lastPort: UInt16 = 8877
    private var lastMode: TunnelMode = .quick
    private let namedReadyTimeout: TimeInterval
    private var terminationObserver: NSObjectProtocol?

    public var stateHandler: StateHandler?

    public init(
        binaryProbe: @escaping @Sendable () -> String? = { TunnelManager.detectCloudflared() },
        certProbe: @escaping @Sendable () -> Bool = { TunnelManager.hasCloudflareCert() },
        // 30s: cloudflared normally registers within a few seconds, so a named
        // tunnel still "starting" after this is genuinely not connected.
        namedReadyTimeout: TimeInterval = 30
    ) {
        self.binaryProbe = binaryProbe
        self.certProbe = certProbe
        self.namedReadyTimeout = namedReadyTimeout
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
        terminateImmediately()
    }

    private func ensureTerminationObserver() {
        guard terminationObserver == nil else { return }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Best-effort cleanup so no orphaned cloudflared survives app quit.
            self?.terminateImmediately()
        }
    }

    public func snapshot() -> TunnelSnapshot {
        queue.sync {
            TunnelSnapshot(state: state, binaryPath: binaryPath, activeURL: activeURL, dnsWarning: dnsWarning)
        }
    }

    public func start(targetPort: UInt16 = 8877, mode: TunnelMode = .quick) {
        queue.async { [weak self] in
            guard let self else { return }
            self.ensureTerminationObserver()
            guard self.process == nil, !self.isStopping else { return }
            if case .active = self.state { return }
            if case .installing = self.state { return }
            if case .loggingIn = self.state { return }
            self.lastPort = targetPort
            self.lastMode = mode
            self.restartAttempts = 0
            self.startProcessLocked(mode: mode)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            guard let process = self.process else {
                switch self.state {
                case .active, .needsLogin:
                    self.setStateLocked(.stopped)
                default:
                    break
                }
                return
            }
            self.isStopping = true
            let pid = process.processIdentifier
            process.terminate()
            self.queue.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, let current = self.process, current.processIdentifier == pid, self.isStopping else { return }
                self.forceKill(pid)
            }
        }
    }

    /// Opens the browser flow to authorize this machine for named tunnels.
    public func loginToCloudflare() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.process == nil, !self.isStopping else { return }
            guard let binary = self.binaryPath ?? self.binaryProbe() else {
                self.setStateLocked(.failed(message: "未找到 cloudflared，请先安装"))
                return
            }
            self.binaryPath = binary
            self.setStateLocked(.loggingIn)
            let login = Process()
            login.executableURL = URL(fileURLWithPath: binary)
            login.arguments = ["tunnel", "login"]
            login.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            login.standardOutput = Pipe()
            login.standardError = Pipe()
            login.terminationHandler = { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    if self.certProbe() {
                        self.setStateLocked(.stopped)
                    } else {
                        self.setStateLocked(.failed(message: "Cloudflare 登录未完成，请在弹出的浏览器中完成授权后重试"))
                    }
                }
            }
            do {
                try login.run()
            } catch {
                self.setStateLocked(.failed(message: "无法启动 cloudflared：\(error.localizedDescription)"))
            }
        }
    }

    public func installViaBrew() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.process == nil, !self.isStopping else { return }
            if self.binaryProbe() != nil {
                self.setStateLocked(.stopped)
                return
            }
            self.setStateLocked(.installing)
            let brewPath = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
                .first { FileManager.default.isExecutableFile(atPath: $0) }
            guard let brewPath else {
                self.setStateLocked(.failed(message: "未找到 Homebrew，请手动执行：brew install cloudflared"))
                return
            }
            let installer = Process()
            installer.executableURL = URL(fileURLWithPath: brewPath)
            installer.arguments = ["install", "cloudflared"]
            installer.standardOutput = Pipe()
            installer.standardError = Pipe()
            installer.terminationHandler = { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    if let found = self.binaryProbe() {
                        self.binaryPath = found
                        self.setStateLocked(.stopped)
                    } else {
                        self.setStateLocked(.failed(message: "cloudflared 未安装成功，请手动执行：brew install cloudflared"))
                    }
                }
            }
            do {
                try installer.run()
            } catch {
                self.setStateLocked(.failed(message: "无法启动 brew：\(error.localizedDescription)"))
            }
        }
    }

    /// Synchronous teardown used at app termination. Never blocks the caller long.
    public func terminateImmediately() {
        queue.sync {
            for pipe in pipes { pipe.fileHandleForReading.readabilityHandler = nil }
            pipes.removeAll()
            process?.terminate()
            process = nil
        }
    }

    // MARK: - Internals

    private func startProcessLocked(mode: TunnelMode) {
        dnsWarning = nil
        setStateLocked(.locating)
        let found = binaryPath ?? binaryProbe()
        guard let path = found else {
            binaryPath = nil
            activeURL = nil
            setStateLocked(.failed(message: "未找到 cloudflared，请先安装（brew install cloudflared）或点击“自动安装”"))
            return
        }
        binaryPath = path
        activeURL = nil

        switch mode {
        case .quick:
            spawnLocked(
                binary: path,
                arguments: ["tunnel", "--url", "http://127.0.0.1:\(lastPort)", "--no-autoupdate"],
                quickURL: true,
                needle: nil
            )
        case .named(let name, let hostname):
            startNamedLocked(binary: path, name: name, hostname: hostname)
        }
    }

    private func startNamedLocked(binary: String, name: String, hostname: String) {
        setStateLocked(.starting)
        guard certProbe() else {
            setStateLocked(.needsLogin)
            return
        }

        // 1. Create the named tunnel if it doesn't exist yet.
        let create = runCLI(binary: binary, arguments: ["tunnel", "create", name])
        let createOutput = create.output.localizedLowercase
        if create.code != 0, !createOutput.contains("already exists"), !createOutput.contains("已存在") {
            setStateLocked(.failed(message: "创建隧道失败：\(Self.tail(create.output))"))
            return
        }

        // 2. Point the hostname's DNS at the tunnel (idempotent).
        let route = runCLI(binary: binary, arguments: ["tunnel", "route", "dns", name, hostname])
        let routeOutput = route.output.localizedLowercase
        if route.code != 0, !routeOutput.contains("already exists"), !routeOutput.contains("duplicate"), !routeOutput.contains("已存在") {
            setStateLocked(.failed(message: "DNS 路由失败：\(Self.tail(route.output))；请确认该域名已托管在本次登录的 Cloudflare 账号中"))
            return
        }
        if routeOutput.contains("already exists") || routeOutput.contains("duplicate") || routeOutput.contains("已存在") {
            dnsWarning = "该域名已有一条 DNS 记录：若仍无法访问，请到 Cloudflare 控制台确认它指向当前隧道（或删除后重试）"
        }

        // 3. Run the named tunnel, forwarding traffic to the local server.
        spawnLocked(
            binary: binary,
            arguments: ["tunnel", "--url", "http://127.0.0.1:\(lastPort)", "--no-autoupdate", "run", name],
            quickURL: false,
            needle: "registered tunnel connection"
        )
    }

    private func spawnLocked(
        binary: String,
        arguments: [String],
        quickURL: Bool,
        needle: String?
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        outputBuffer.clear()
        pendingFailureMessage = nil

        setStateLocked(.starting)
        do {
            try process.run()
            self.process = process
            pipes = [stdout, stderr]
            monitorOutput(stdout, quickURL: quickURL, needle: needle)
            monitorOutput(stderr, quickURL: quickURL, needle: needle)
            scheduleProcessMonitor()
            // Named tunnels are only reported LIVE once cloudflared registers an
            // edge connection. Without it the UI would show ACTIVE while
            // visitors still get a 1016/timeout (edge unreachable, wrong
            // credentials, stale tunnel, …). Fail loudly instead, with the
            // actual cloudflared output as the reason.
            if needle != nil {
                let pid = process.processIdentifier
                queue.asyncAfter(deadline: .now() + self.namedReadyTimeout) { [weak self] in
                    guard let self,
                          self.process?.processIdentifier == pid,
                          case .starting = self.state,
                          self.activeURL == nil
                    else { return }
                    let tail = Self.tail(self.outputBuffer.tail(400))
                    self.restartAttempts = Self.maxRestartAttempts
                    self.pendingFailureMessage = tail.isEmpty
                        ? "隧道未能在 \(Int(self.namedReadyTimeout)) 秒内连上 Cloudflare 边缘（无输出）"
                        : "隧道未能在 \(Int(self.namedReadyTimeout)) 秒内连上 Cloudflare 边缘：\(tail)"
                    self.process?.terminate()
                }
            }
        } catch {
            self.process = nil
            pipes.removeAll()
            setStateLocked(.failed(message: "无法启动 cloudflared：\(error.localizedDescription)"))
        }
    }

    private func monitorOutput(_ pipe: Pipe, quickURL: Bool, needle: String?) {
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] _ in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            guard let self else { return }
            self.outputBuffer.append(data)
            if quickURL, let url = self.outputBuffer.quickTunnelURL() {
                handle.readabilityHandler = nil
                self.registerActive(url: url)
            } else if let needle, self.outputBuffer.contains(needle) {
                handle.readabilityHandler = nil
                self.signalNamedReady()
            }
        }
    }

    private func signalNamedReady() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.process != nil, self.activeURL == nil, case .starting = self.state,
                  case .named(_, let hostname) = self.lastMode
            else { return }
            self.registerActive(url: "https://\(hostname)")
        }
    }

    private func registerActive(url: String) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.process != nil, self.activeURL == nil, case .starting = self.state else { return }
            self.activeURL = url
            self.setStateLocked(.active(url: url))
        }
    }

    private func runCLI(binary: String, arguments: [String]) -> (code: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        // 先起读、再等退出：waitUntilExit 前不消费管道，子进程写满 pipe buffer 会
        // 阻塞在 write 上永远不退出（死锁）。readabilityHandler 在后台线程消费，
        // 等待循环用 run loop 轮询（而非 Thread.sleep）：既能在等待中派发
        // handler 回调持续排空管道，又能在子进程退出后 ~20ms 内返回。
        let outHandle = stdout.fileHandleForReading
        let errHandle = stderr.fileHandleForReading
        let outBuffer = LockedDataBuffer()
        let errBuffer = LockedDataBuffer()
        outHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            else { outBuffer.append(data) }
        }
        errHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            else { errBuffer.append(data) }
        }
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        outHandle.readabilityHandler = nil
        errHandle.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
            return (-1, "\(binary) timed out after 30s")
        }
        let output = String(decoding: outBuffer.snapshot(), as: UTF8.self)
            + String(decoding: errBuffer.snapshot(), as: UTF8.self)
        return (process.terminationStatus, output)
    }

    /// runCLI 后台线程消费管道用的线程安全字节缓冲（Sendable）。
    private final class LockedDataBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ bytes: Data) {
            lock.lock(); data.append(bytes); lock.unlock()
        }
        func snapshot() -> Data {
            lock.lock(); defer { lock.unlock() }; return data
        }
    }

    /// Polls `isRunning` on the tunnel queue so exit detection never depends on
    /// the unreliable background `Process.terminationHandler`.
    private func scheduleProcessMonitor() {
        let pid = process?.processIdentifier
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            guard let process = self.process, process.processIdentifier == pid else { return }
            if process.isRunning {
                self.scheduleProcessMonitor()
            } else {
                self.processFinished()
            }
        }
    }

    private func processFinished() {
        guard process != nil else { return }
        for pipe in pipes { pipe.fileHandleForReading.readabilityHandler = nil }
        pipes.removeAll()
        process = nil
        if isStopping {
            isStopping = false
            activeURL = nil
            setStateLocked(.stopped)
            return
        }
        if restartAttempts < Self.maxRestartAttempts {
            restartAttempts += 1
            setStateLocked(.starting)
            let mode = lastMode
            queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.process == nil, !self.isStopping else { return }
                self.startProcessLocked(mode: mode)
            }
        } else {
            activeURL = nil
            let message: String
            if let pending = pendingFailureMessage, !pending.isEmpty {
                message = pending
            } else {
                let detail = Self.tail(self.outputBuffer.tail(600))
                message = detail.isEmpty
                    ? "隧道连接中断，已停止重试"
                    : "隧道异常退出：\(detail)，已停止重试"
            }
            pendingFailureMessage = nil
            setStateLocked(.failed(message: message))
        }
    }

    private func forceKill(_ pid: Int32) {
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/bin/kill")
        kill.arguments = ["-9", String(pid)]
        try? kill.run()
    }

    private func setStateLocked(_ newState: TunnelState) {
        state = newState
        if case .active(let url) = newState {
            activeURL = url
            restartAttempts = 0
            pendingFailureMessage = nil
        }
        if case .stopped = newState {
            dnsWarning = nil
        }
        let snapshot = TunnelSnapshot(state: state, binaryPath: binaryPath, activeURL: activeURL, dnsWarning: dnsWarning)
        stateHandler?(snapshot)
    }

    private static func tail(_ text: String, limit: Int = 220) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.components(separatedBy: "\n").filter { !$0.isEmpty }
        return String(lines.suffix(3).joined(separator: " ").suffix(limit))
    }

    // MARK: - Binary discovery & URL parsing

    public static func detectCloudflared() -> String? {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/freebuff2api/cloudflared")
        let candidates = [
            appSupport.path,
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared",
            "/usr/bin/cloudflared",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        let which = Process()
        which.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        which.arguments = ["cloudflared"]
        let output = Pipe()
        which.standardOutput = output
        which.standardError = Pipe()
        guard (try? which.run()) != nil else { return nil }
        which.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    public static func hasCloudflareCert() -> Bool {
        let cert = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cloudflared/cert.pem")
        return FileManager.default.fileExists(atPath: cert.path)
    }

    public static func extractQuickTunnelURL(from text: String) -> String? {
        guard let range = text.range(
            of: #"https://[a-z0-9-]+\.trycloudflare\.com"#,
            options: .regularExpression,
            range: nil,
            locale: nil
        ) else { return nil }
        return String(text[range])
    }
}