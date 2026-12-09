import Foundation

/// Decides whether an app or Finder window should be moved onto the target
/// desktop and display, skipped because the user already moved to another
/// desktop, or left alone.
enum WindowPlacementRelocationDecision: Equatable {
    case noChange
    case relocate(moveSpace: Bool, repositionDisplay: Bool)
    case skipUserLeftTargetSpace

    static func decide(
        isWindowOnTargetSpace: Bool,
        isWrongDisplay: Bool,
        currentSpaceOnTargetDisplay: UInt64?,
        targetSpaceID: UInt64
    ) -> Self {
        guard !isWindowOnTargetSpace || isWrongDisplay else {
            return .noChange
        }
        if let currentSpace = currentSpaceOnTargetDisplay,
           currentSpace != targetSpaceID {
            return .skipUserLeftTargetSpace
        }
        return .relocate(
            moveSpace: !isWindowOnTargetSpace,
            repositionDisplay: isWrongDisplay
        )
    }
}
