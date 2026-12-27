import Foundation
import Synchronization
import TernSSH

/// Runs Rust futures on Swift's concurrency runtime.
///
/// The Rust side has no threads of its own for this: a Swift task polls the future on the cooperative
/// pool, sleeps while it waits, and polls again when Rust's waker says so.
nonisolated enum RustRuntime {
    private static let started: Void = unsafe tern_runtime_install { task in
        guard let task = unsafe task else { return }
        startInBackground(unsafe RustTask(task))
    }

    /// Rust starts background tasks of its own (each connection's session loop). They come here.
    /// Call this before connecting; only the first call does anything.
    static func start() { started }

    private static func startInBackground(_ task: consuming RustTask) {
        // A closure can't consume a noncopyable value it captured, except out of an Optional.
        var slot: RustTask? = consume task
        Task.detached(priority: .userInitiated) {
            if let task = slot.take() { await task.finish() }
        }
    }

    /// Runs a task that ends with an object or an error. Throws `CancellationError`, and drops the
    /// future, if this Swift task is cancelled first.
    @concurrent
    static func object(
        _ start: (_ out: UnsafeMutablePointer<OpaquePointer?>, _ error: UnsafeMutablePointer<OpaquePointer?>) -> OpaquePointer?
    ) async throws -> OpaquePointer {
        // Rust writes here during a poll, so these have to outlive the task.
        let out = unsafe Slot<OpaquePointer?>(nil), error = unsafe Slot<OpaquePointer?>(nil)
        guard let task = unsafe start(out.pointer, error.pointer) else { throw RustError.unexplained }
        guard await unsafe RustTask(task).finishUnlessCancelled() else { throw CancellationError() }
        if let object = unsafe out.value { return unsafe object }
        throw RustError(unsafe OwnedError(owning: error.value))
    }
}

/// Memory at a fixed address, for Rust to write a result to.
///
/// Deliberately not `Sendable`: the Swift task that makes one also polls the Rust task that writes to
/// it, so it reads the result after the write, never during it. Nobody else has any business here.
@safe nonisolated final class Slot<Value> {
    let pointer = UnsafeMutablePointer<Value>.allocate(capacity: 1)

    init(_ value: Value) { unsafe pointer.initialize(to: value) }

    deinit {
        unsafe pointer.deinitialize(count: 1)
        unsafe pointer.deallocate()
    }

    /// Unsafe, because the compiler can't check it: read this only once the task that writes it is done.
    @unsafe var value: Value { withExtendedLifetime(self) { unsafe pointer.pointee } }
}

/// Owns a Rust future. It can't be copied, so it is freed exactly once, whichever way it goes.
///
/// `Sendable` because Rust only makes tasks from futures that are `Send`, and because there is no
/// second copy that another thread could poll at the same time.
@safe nonisolated struct RustTask: ~Copyable, @unchecked Sendable {
    private let raw: OpaquePointer

    /// Unsafe, because the compiler can't check it: `raw` must be a `TernTask` that nobody else uses.
    @unsafe init(_ raw: OpaquePointer) { unsafe self.raw = raw }

    deinit { unsafe tern_task_free(raw) }

    /// Polls to the end, even if this Swift task is cancelled.
    ///
    /// Without `@concurrent` this would run on the caller's actor, which for UI code is the main thread.
    @concurrent
    consuming func finish() async {
        let signal = WakeSignal()
        unsafe tern_task_set_waker(raw, signal.makeWaker())
        while unsafe !tern_task_poll(raw) { await signal.wait() }
    }

    /// Polls to the end, or until this Swift task is cancelled. False if it was cancelled first.
    @concurrent
    consuming func finishUnlessCancelled() async -> Bool {
        let signal = WakeSignal()
        unsafe tern_task_set_waker(raw, signal.makeWaker())
        return await withTaskCancellationHandler {
            while !Task.isCancelled {
                if unsafe tern_task_poll(raw) { return true }
                await signal.wait()
            }
            return false
        } onCancel: {
            signal.wake()
        }
    }
}

/// The link between a Rust waker and the Swift task that polls. Any number of wakes between two
/// polls count as one.
nonisolated final class WakeSignal: Sendable {
    @safe private enum State {
        case idle
        case woken
        case waiting(UnsafeContinuation<Void, Never>)
    }

    private let state = Mutex(State.idle)

    /// Any thread, any number of times, also during a poll and after the last one.
    func wake() {
        let waiter = unsafe state.withLock { state -> UnsafeContinuation<Void, Never>? in
            guard case .waiting(let continuation) = state else {
                state = .woken
                return nil
            }
            // Taken out under the lock, so nobody can resume it twice.
            state = .idle
            return unsafe continuation
        }
        unsafe waiter?.resume()
    }

    /// Waits for a wake since the last `wait()`. Only one task may wait.
    func wait() async {
        if takeWake() {
            // Woken during the poll. Let others run first, or a busy future would keep this thread.
            await Task.yield()
            return
        }
        await unsafe withUnsafeContinuation { continuation in
            let woken = state.withLock { state in
                if case .woken = state {
                    state = .idle
                    return true
                }
                unsafe state = .waiting(continuation)
                return false
            }
            if woken { unsafe continuation.resume() }
        }
    }

    private func takeWake() -> Bool {
        state.withLock { state in
            guard case .woken = state else { return false }
            state = .idle
            return true
        }
    }

    /// A waker that owns a reference to this signal, until Rust gives it back.
    func makeWaker() -> TernWaker {
        unsafe TernWaker(object: TernObject(retaining: self), vtable: Self.vtable.pointer)
    }

    private static let vtable = unsafe VTable(TernWakerVTable(
        wake: { unsafe Unmanaged<WakeSignal>.fromOpaque($0!).takeUnretainedValue().wake() },
        release: { unsafe TernObject.release($0) }
    ))
}

// MARK: - Objects

extension TernObject {
    /// Lends Rust an object until Rust calls `release`, which has to be in the table that goes with it.
    /// Rust's callbacks get the object from any thread, also from several at once, so it has to be
    /// `Sendable`. Don't make a `TernObject` any other way: this is where the compiler checks that.
    nonisolated init<Object: AnyObject & Sendable>(retaining object: Object) {
        unsafe self.init(ctx: Unmanaged.passRetained(object).toOpaque())
    }

    /// Takes the object back, whatever its class.
    nonisolated static func release(_ ctx: UnsafeMutableRawPointer?) {
        unsafe Unmanaged<AnyObject>.fromOpaque(ctx!).release()
    }
}

/// A table of C functions for Rust, at an address that stays valid and unchanged for good. Keep it in a
/// `static let`: every new one stays in memory.
///
/// `Sendable` because nothing can change the table any more, and functions that capture nothing may be
/// called from any thread.
@safe nonisolated struct VTable<Functions: BitwiseCopyable>: @unchecked Sendable {
    let pointer: UnsafePointer<Functions>

    /// Unsafe, because the compiler can't check it: `functions` must hold nothing but C functions.
    @unsafe init(_ functions: Functions) {
        let memory = UnsafeMutablePointer<Functions>.allocate(capacity: 1)
        unsafe memory.initialize(to: functions)
        unsafe pointer = UnsafePointer(memory)
    }
}

// MARK: - Values

/// Why something failed in Rust. The callers turn it into `SSHClientError` or `KeyImportError`.
nonisolated struct RustError: Error, Equatable {
    let code: TernErrorCode
    let detail: String

    /// Rust gave neither a result nor a reason, which takes a bug there.
    static let unexplained = RustError(code: TernErrorCode_Internal, detail: "")

    init(code: TernErrorCode, detail: String) {
        self.code = code
        self.detail = detail
    }

    init(_ error: consuming OwnedError?) {
        switch consume error {
        case let error?: self.init(code: error.code, detail: error.detail)
        case nil: self = .unexplained
        }
    }
}

/// Owns an error from Rust. It can't be copied, so it is freed exactly once.
@safe nonisolated struct OwnedError: ~Copyable {
    private let raw: OpaquePointer

    /// Takes over what Rust wrote to an `error` pointer. Nil if Rust didn't write one.
    ///
    /// Unsafe, because the compiler can't check it: `raw` must be a `TernError` that nobody else frees
    /// or uses again. Call this once, right where Rust hands the error over.
    @unsafe init?(owning raw: OpaquePointer?) {
        guard let raw = unsafe raw else { return nil }
        unsafe self.raw = raw
    }

    deinit { unsafe tern_error_free(raw) }

    var code: TernErrorCode { unsafe tern_error_code(raw) }
    var detail: String { unsafe tern_error_detail(raw).string }
}

extension TernSlice {
    /// A copy of the bytes.
    nonisolated var copy: Data { unsafe data.map { unsafe Data(bytes: $0, count: Int(len)) } ?? Data() }
    nonisolated var string: String { unsafe String(decoding: copy, as: UTF8.self) }
}

extension TernBuffer {
    /// Copies the bytes out, then wipes and frees Rust's.
    nonisolated consuming func take<Copy>(_ copy: (UnsafeBufferPointer<UInt8>) -> Copy) -> Copy {
        defer { unsafe tern_buffer_free(self) }
        return unsafe copy(UnsafeBufferPointer(start: data, count: Int(len)))
    }
}

extension ContiguousBytes {
    /// Lends the bytes to Rust for one call.
    nonisolated func withSlice<Result>(_ body: (TernSlice) throws -> Result) rethrows -> Result {
        try unsafe withUnsafeBytes { bytes in
            try unsafe body(TernSlice(data: bytes.bindMemory(to: UInt8.self).baseAddress, len: UInt(bytes.count)))
        }
    }
}
