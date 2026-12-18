import Foundation

// Support types for the IrodoriSpeechCpp package's speech-recognition
// half (ReazonSpeech on speech.cpp).
//
// That package declares its dependency as the package named
// "IrodoriTTS" at its parent directory, which in this repository is
// THIS package — the two repositories share the package name and
// most of the model-bundle API, but this fork's target did not carry
// the file-transfer and memory-observation utilities the ASR sources
// call. They are provided here, with the exact API surface the ASR
// sources use:
//
//   ModelFileTransfer.download(from:bytes:sha256:to:progress:)
//   ProcessMemorySampler() / finish() -> MemoryObservation
//   MemoryObservation.peakMiB
//
// Only the ASR sources need them; the package's speech.cpp TTS
// engine is not used by this repository (TTS here is the Core ML
// IrodoriTTSV5 SDK), so the vendored copy of the package is trimmed
// to its recognition sources — see Packages/README.md.

// MARK: - Verified file transfer

public enum ModelFileTransfer {
    /// Downloads `url` to `destination`, reporting the received byte
    /// count, and accepts the file only when its exact byte count
    /// and SHA-256 match. A partial file is written to a temporary
    /// name first and moved into place only after verification, so
    /// an interrupted or substituted download never poses as the
    /// model. Throws `IrodoriError.invalid` on a mismatch or a
    /// non-200 HTTP status.
    public static func download(from url: URL, bytes: Int64, sha256: String,
                                to destination: URL,
                                progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard url.scheme == "https" else {
            throw IrodoriError.invalid("Use an HTTPS model URL")
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = destination.appendingPathExtension("download")
        try? FileManager.default.removeItem(at: temporary)

        // A classic delegate-driven download task bridged into
        // async/await: the delegate callbacks are the documented way
        // to observe progress and to move the finished file out of
        // the system's temporary location before it is deleted.
        let delegate = TransferDelegate(temporaryFile: temporary, progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.begin(continuation: continuation)
                let task = session.downloadTask(with: url)
                delegate.attach(task)
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
        let size = (try FileManager.default.attributesOfItem(atPath: temporary.path)[.size]
            as? NSNumber)?.int64Value ?? -1
        guard size == bytes else {
            try? FileManager.default.removeItem(at: temporary)
            throw IrodoriError.invalid("Model byte count mismatch")
        }
        let digest = try ModelBundle.checksum(temporary)
        guard digest.caseInsensitiveCompare(sha256) == .orderedSame else {
            try? FileManager.default.removeItem(at: temporary)
            throw IrodoriError.invalid("Model SHA-256 mismatch")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Bridges one download task into a continuation. The system
    /// calls `didCompleteWithError` exactly once per task, which is
    /// where the continuation resumes; the finished body is copied
    /// to the caller's temporary path inside
    /// `didFinishDownloadingTo`, the only moment the system's
    /// location is guaranteed to exist.
    private final class TransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let temporaryFile: URL
        private let progress: @Sendable (Int64) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var task: URLSessionDownloadTask?
        private var failure: Error?

        init(temporaryFile: URL, progress: @escaping @Sendable (Int64) -> Void) {
            self.temporaryFile = temporaryFile
            self.progress = progress
        }

        func begin(continuation: CheckedContinuation<Void, Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        func attach(_ task: URLSessionDownloadTask) {
            lock.lock()
            self.task = task
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            progress(totalBytesWritten)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode,
               status != 200 {
                lock.lock()
                failure = IrodoriError.invalid("Model download failed with HTTP \(status)")
                lock.unlock()
                return
            }
            do {
                try FileManager.default.removeItem(at: temporaryFile)
                try FileManager.default.copyItem(at: location, to: temporaryFile)
            } catch {
                lock.lock()
                failure = error
                lock.unlock()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            let failure = self.failure
            lock.unlock()
            if let failure {
                continuation?.resume(throwing: failure)
            } else if let error {
                continuation?.resume(throwing: error)
            } else {
                continuation?.resume()
            }
        }
    }
}

// MARK: - Process memory observation

/// A snapshot of the process's peak physical footprint while a
/// sampler was running, in the spirit of the ASR package's result
/// reporting: the peak value, how many samples were taken, how many
/// failed, and the widest gap between samples.
public struct MemoryObservation: Sendable {
    public let peakMiB: Double?
    public let sampleCount: Int
    public let errorCount: Int
    public let maxIntervalMilliseconds: Double

    public init(peakMiB: Double?, sampleCount: Int, errorCount: Int,
                maxIntervalMilliseconds: Double) {
        self.peakMiB = peakMiB
        self.sampleCount = sampleCount
        self.errorCount = errorCount
        self.maxIntervalMilliseconds = maxIntervalMilliseconds
    }
}

/// Samples the process's physical footprint (task_vm_info
/// phys_footprint) on a background timer until `finish()` is called.
/// `finish()` is idempotent: the first call stops sampling, later
/// calls return the same observation.
public final class ProcessMemorySampler: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var peakBytes: UInt64 = 0
    private var samples = 0
    private var errors = 0
    private var maxIntervalMs = 0.0
    private var lastSampleTime: Double?
    private var finished: MemoryObservation?

    public init(intervalMilliseconds: Int = 10) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(max(1, intervalMilliseconds)))
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer
        timer.resume()
    }

    private func sample() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime * 1000
        if let last = lastSampleTime { maxIntervalMs = max(maxIntervalMs, now - last) }
        lastSampleTime = now
        if result == KERN_SUCCESS {
            samples += 1
            peakBytes = max(peakBytes, info.phys_footprint)
        } else {
            errors += 1
        }
    }

    @discardableResult
    public func finish() -> MemoryObservation {
        lock.lock()
        defer { lock.unlock() }
        if let finished { return finished }
        timer?.cancel()
        timer = nil
        let observation = MemoryObservation(
            peakMiB: samples > 0 ? Double(peakBytes) / 1_048_576 : nil,
            sampleCount: samples,
            errorCount: errors,
            maxIntervalMilliseconds: maxIntervalMs)
        finished = observation
        return observation
    }

    deinit { timer?.cancel() }
}
