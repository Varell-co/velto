import Foundation

@MainActor
enum RunLoopTimer {
    static func schedule(interval: TimeInterval, repeats: Bool, tolerance: TimeInterval = 0,
                         _ action: @escaping @MainActor @Sendable () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            // The main run loop owns the timer, including during AppKit menu and modal tracking.
            MainActor.assumeIsolated { action() }
        }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
}
