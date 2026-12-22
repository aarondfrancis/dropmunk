import Darwin
import Foundation

extension AppUpdater {
    struct ProcessResult: Sendable {
        let status: Int32
        let stdout: String
        let stderr: String
        let truncated: Bool
    }

    private static let toolQueue = DispatchQueue(
        label: "com.aarondfrancis.osdrop.update-tools", qos: .userInitiated, attributes: .concurrent
    )

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        func check() throws { if lock.withLock({ cancelled }) { throw CancellationError() } }
    }

    /// Runs the blocking wait on its own queue instead of a cooperative thread.
    static func runTool(
        _ executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 120
    ) async throws -> ProcessResult {
        let flag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                toolQueue.async {
                    continuation.resume(with: Result {
                        try runProcess(
                            executable, arguments: arguments, timeoutSeconds: timeoutSeconds,
                            checkCancellation: flag.check
                        )
                    })
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// Read both streams while the child runs. A descendant may inherit the
    /// write ends, so even the final drain must be bounded and cancellable.
    static func runProcess(
        _ executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 120,
        maxRetainedBytes: Int = 256 * 1024,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> ProcessResult {
        try checkCancellation()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        proc.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, next in next }

        let pipes = [Pipe(), Pipe()]
        proc.standardOutput = pipes[0]
        proc.standardError = pipes[1]
        defer { for pipe in pipes { try? pipe.fileHandleForReading.close() } }
        var descriptors = try pipes.map { pipe -> pollfd in
            let fd = pipe.fileHandleForReading.fileDescriptor
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
            return pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        }
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }
        try proc.run()
        for pipe in pipes { try? pipe.fileHandleForWriting.close() }
        defer {
            if proc.isRunning {
                proc.terminate()
                if exited.wait(timeout: .now() + 1) == .timedOut, proc.isRunning {
                    kill(proc.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + 1)
                }
            }
        }

        var output = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        var truncated = false
        let deadline = DispatchTime.now() + timeoutSeconds
        var finalDrainDeadline: DispatchTime?
        while true {
            try checkCancellation()
            if !proc.isRunning {
                if descriptors.allSatisfy({ $0.fd < 0 }) { break }
                if finalDrainDeadline == nil { finalDrainDeadline = .now() + .milliseconds(250) }
            }
            if let finalDrainDeadline, DispatchTime.now() >= finalDrainDeadline {
                truncated = true
                break
            }
            guard DispatchTime.now() < deadline else {
                throw AppUpdaterError.processTimedOut(URL(fileURLWithPath: executable).lastPathComponent)
            }
            if descriptors.allSatisfy({ $0.fd < 0 }) {
                _ = exited.wait(timeout: .now() + .milliseconds(25))
                continue
            }
            let ready = poll(&descriptors, nfds_t(descriptors.count), 25)
            if ready < 0 {
                if errno == EINTR { continue }
                throw POSIXError(.EIO)
            }
            for index in descriptors.indices where descriptors[index].revents != 0 {
                let n = read(descriptors[index].fd, &buffer, buffer.count)
                if n == 0 {
                    descriptors[index].fd = -1
                } else if n > 0 {
                    let keep = min(n, max(0, maxRetainedBytes - output[index].count))
                    output[index].append(contentsOf: buffer.prefix(keep))
                    if keep < n { truncated = true }
                } else if errno != EINTR && errno != EAGAIN {
                    throw POSIXError(.EIO)
                }
            }
        }
        return ProcessResult(
            status: proc.terminationStatus,
            stdout: String(decoding: output[0], as: UTF8.self),
            stderr: String(decoding: output[1], as: UTF8.self),
            truncated: truncated
        )
    }
}
