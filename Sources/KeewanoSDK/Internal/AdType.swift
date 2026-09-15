import Foundation

/// Type of advertisement. The raw `value`s are a wire contract and must not change.
public enum AdType: Int, CaseIterable {
    /// Rewarded video ads - user chooses to watch for in-game rewards.
    case rewarded = 1
    /// Full-screen ads at transition points.
    case interstitial = 2
    /// Small persistent ads displayed on screen.
    case banner = 3
    /// Interactive mini-game ads.
    case playable = 4
    /// List of tasks/offers for rewards.
    case offerwall = 5

    /// Wire value.
    public var value: Int { rawValue }
}
