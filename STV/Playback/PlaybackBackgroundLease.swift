import UIKit

/// A PiP episode can end before the next URL/file has resolved. Keep the app alive for that
/// bounded handover; release the assertion on success, failure, cancellation or OS expiry.
@MainActor final class PlaybackBackgroundLease {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    /// Called when the OS expires the assertion (1.0.60): the holder
    /// must drop its reference so a later ensure can begin a fresh one
    /// instead of guarding on a dead lease forever.
    var onExpire: (() -> Void)?
    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "player episode handover") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.end()
                self.onExpire?()
            }
        }
    }
    /// True once the OS expired (or we ended) the assertion (1.0.63):
    /// holders must not guard on a dead lease forever.
    var isInvalid: Bool { identifier == .invalid }
    func end() {
        guard identifier != .invalid else { return }
        let old = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(old)
    }
}
