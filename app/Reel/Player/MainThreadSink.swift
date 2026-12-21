import Combine
import Foundation

/// Carries a value across to the main thread without checking that it can be sent; the engine's
/// values are only read there once they arrive.
private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

extension Publisher where Failure == Never {
    /// Like `sink`, but the closure always runs on the main actor. AetherEngine publishes from
    /// its own queues as well as from the main thread. A closure written inside a main-actor
    /// type is main-actor isolated, and Swift 6 stops the app if one runs anywhere else. A value
    /// sent on the main thread is delivered at once, so the player keeps up frame for frame.
    /// Any other value is queued for the main thread.
    ///
    /// Values keep their order: while one sent from another queue is still on its way, a value sent
    /// on the main thread queues behind it rather than overtaking it.
    func sinkOnMain(_ receive: @escaping @MainActor (Output) -> Void) -> AnyCancellable {
        let receive = Unchecked(value: receive)
        let inFlight = InFlight()
        return sink { output in
            let box = Unchecked(value: output)
            if Thread.isMainThread, inFlight.isEmpty {
                MainActor.assumeIsolated { receive.value(box.value) }
            } else {
                inFlight.add()
                DispatchQueue.main.async {
                    inFlight.remove()
                    receive.value(box.value)
                }
            }
        }
    }
}

/// How many values are queued for the main thread for one subscription.
private final class InFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return count == 0 }
    func add() { lock.lock(); count += 1; lock.unlock() }
    func remove() { lock.lock(); count -= 1; lock.unlock() }
}
