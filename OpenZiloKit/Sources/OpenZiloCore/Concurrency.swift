import Foundation

/// Thrown when `withTimeout` expires. Mirrors Kotlin's `TimeoutCancellationException`.
public struct TimeoutError: LocalizedError, Equatable {
    public init() {}
    public var errorDescription: String? { "The operation timed out" }
}

/// A one-shot result that any number of tasks can await (Kotlin's `CompletableDeferred`).
/// Awaiting is cancellation-aware; completing twice is ignored.
public final class Promise<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]

    public init() {}

    public var isCompleted: Bool { lock.withLock { result != nil } }

    @discardableResult
    public func resolve(_ value: Result<Value, Error>) -> Bool {
        let pending: [CheckedContinuation<Value, Error>]? = lock.withLock {
            guard result == nil else { return nil }
            result = value
            let current = Array(waiters.values)
            waiters.removeAll()
            return current
        }
        guard let pending else { return false }
        for waiter in pending { waiter.resume(with: value) }
        return true
    }

    @discardableResult public func succeed(_ value: Value) -> Bool { resolve(.success(value)) }
    @discardableResult public func fail(_ error: Error) -> Bool { resolve(.failure(error)) }

    public func value() async throws -> Value {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                let immediate: Result<Value, Error>? = lock.withLock {
                    if let result { return result }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters[id] = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let waiter = lock.withLock { waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

extension Promise where Value == Void {
    @discardableResult public func succeed() -> Bool { resolve(.success(())) }
}

/// A FIFO async mutex (Kotlin's `Mutex`). `lock()` is not cancellable; always pair it with
/// `unlock()`, typically through `defer`.
public final class AsyncLock: @unchecked Sendable {
    private let state = NSLock()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func lock() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let acquired: Bool = state.withLock {
                if locked {
                    waiters.append(continuation)
                    return false
                }
                locked = true
                return true
            }
            if acquired { continuation.resume() }
        }
    }

    public func unlock() {
        let next: CheckedContinuation<Void, Never>? = state.withLock {
            if waiters.isEmpty {
                locked = false
                return nil
            }
            return waiters.removeFirst()
        }
        next?.resume()
    }
}

private final class ResultBox<Value>: @unchecked Sendable {
    var value: Value?
}

/// Runs `operation`, cancelling it and throwing `TimeoutError` if it does not finish in time.
/// The operation must cooperate with cancellation.
public func withTimeout<Value>(
    milliseconds: UInt64,
    _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let box = ResultBox<Value>()
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { box.value = try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: milliseconds * 1_000_000)
            throw TimeoutError()
        }
        _ = try await group.next()
        group.cancelAll()
    }
    guard let value = box.value else { throw CancellationError() }
    return value
}

/// Like `withTimeout` but returns `nil` on timeout (Kotlin's `withTimeoutOrNull`).
public func withTimeoutOrNil<Value>(
    milliseconds: UInt64,
    _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value? {
    do {
        return try await withTimeout(milliseconds: milliseconds, operation)
    } catch is TimeoutError {
        return nil
    }
}

/// A bounded single-consumer queue (Kotlin's `Channel(capacity)`).
public final class AsyncQueue<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var buffer: [Element] = []
    private var closedError: Error?
    private var closed = false
    private var waiter: (id: UUID, continuation: CheckedContinuation<Element, Error>)?

    public init(capacity: Int) {
        self.capacity = capacity
    }

    /// Returns `false` when the queue is full or closed (Kotlin's `trySend(...).isFailure`).
    @discardableResult
    public func send(_ element: Element) -> Bool {
        let continuation: CheckedContinuation<Element, Error>?? = lock.withLock {
            if closed { return .some(nil) }
            if let current = waiter {
                waiter = nil
                return .some(current.continuation)
            }
            if buffer.count >= capacity { return nil }
            buffer.append(element)
            return .some(nil)
        }
        switch continuation {
        case .none: return false
        case .some(.none): return !isClosed
        case .some(.some(let receiver)):
            receiver.resume(returning: element)
            return true
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }

    public func close(_ error: Error? = nil) {
        let receiver: CheckedContinuation<Element, Error>? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            closedError = error
            let current = waiter?.continuation
            waiter = nil
            return current
        }
        receiver?.resume(throwing: error ?? CancellationError())
    }

    public func receive() async throws -> Element {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Element, Error>) in
                let immediate: Result<Element, Error>? = lock.withLock {
                    if !buffer.isEmpty { return .success(buffer.removeFirst()) }
                    if closed { return .failure(closedError ?? CancellationError()) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if waiter != nil { return .failure(RingError.message("Only one receiver is supported")) }
                    waiter = (id, continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let receiver: CheckedContinuation<Element, Error>? = lock.withLock {
                guard let current = waiter, current.id == id else { return nil }
                waiter = nil
                return current.continuation
            }
            receiver?.resume(throwing: CancellationError())
        }
    }
}

/// Fans out values to any number of `AsyncStream` subscribers (Kotlin's `SharedFlow`).
public final class Broadcaster<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]
    private let onDrop: (@Sendable () -> Void)?

    public init(onDrop: (@Sendable () -> Void)? = nil) {
        self.onDrop = onDrop
    }

    public func stream(bufferSize: Int = 256) -> AsyncStream<Element> {
        AsyncStream(bufferingPolicy: .bufferingNewest(bufferSize)) { continuation in
            let id = UUID()
            lock.withLock { continuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { _ = self.continuations.removeValue(forKey: id) }
            }
        }
    }

    public func yield(_ value: Element) {
        let targets = lock.withLock { Array(continuations.values) }
        for continuation in targets {
            if case .dropped = continuation.yield(value) { onDrop?() }
        }
    }
}

/// A thread-safe monotonically increasing counter (Kotlin's `AtomicLong`).
public final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int64 = 0

    public init() {}

    public var value: Int64 { lock.withLock { current } }

    @discardableResult
    public func increment() -> Int64 {
        lock.withLock {
            current += 1
            return current
        }
    }
}

/// Monotonic milliseconds that keep counting while the device sleeps
/// (Android's `SystemClock.elapsedRealtime`).
public func monotonicMilliseconds() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000
}
