import Foundation

/// Decides how the page moves while Captura scrolls by itself. It touches
/// nothing itself, so tests can play a made-up page against it.
///
/// Between two frames the page moves by a part of the area only. When a frame
/// does not match, scrolling stops at once, goes back to where the page was
/// known, and tries again more carefully. It never goes on over a gap.
struct AutoScroller {
    enum Ending { case endOfPage, lost }

    /// Points for one frame.
    private let stride: CGFloat
    private let height: CGFloat
    /// Still to scroll before the next frame counts. Negative goes back.
    private var budget: CGFloat
    private var sent: CGFloat = 0
    /// `sent` when the last matching frame was taken, and the current one.
    private var matchedAt: CGFloat = 0, frameAt: CGFloat = 0
    private var wasGoingBack = false
    private var still = 0, misses = 0, losses = 0

    /// Looking for the place where the page still matched.
    private(set) var isSearching = false
    /// Nothing new for a moment: the end of the page, or it is loading.
    var isWaiting: Bool { still >= 3 }

    /// Frames without anything new until this is the end of the page. A page
    /// that loads its next part needs a few seconds.
    static let patience = 13
    private static let triesToMatch = 9, triesAtOnePlace = 3

    /// `height` of the area, in points. Two steps can fall between two frames,
    /// and they must still share enough of the page.
    init(height: CGFloat) {
        self.height = height
        stride = max(24, (height * 0.3).rounded())
        budget = stride
    }

    /// How far to scroll now, a few times per frame. Negative is back up.
    mutating func tick() -> CGFloat {
        let most = (stride / 6).rounded(.up)
        let move = min(max(budget, -most), most)
        budget -= move
        sent += move
        return move
    }

    /// A picture is being taken now.
    mutating func frameStarts() {
        frameAt = sent
        wasGoingBack = budget < 0
    }

    /// What became of that picture. Says when there is nothing left to do.
    mutating func frameEnded(_ result: ScrollStitcher.AddResult) -> Ending? {
        switch result {
        case .appended, .unchanged, .back:
            matchedAt = frameAt
            if case .appended = result { losses = 0; still = 0 } else { still = isSearching ? 0 : still + 1 }
            budget = isSearching ? (stride / 2).rounded() : stride
            isSearching = false
            return still >= Self.patience ? .endOfPage : nil

        case .noMatch, .rejected:
            still = 0
            if !isSearching {
                isSearching = true
                misses = 0
                losses += 1
                if losses > Self.triesAtOnePlace { return .lost }
            } else if wasGoingBack {
                // On the way back: only what comes after that counts.
                return nil
            }
            misses += 1
            let away = max(0, sent - matchedAt)
            budget = switch misses {
            case 1: -(away * 0.6).rounded()
            case 2: -away
            // It may have jumped further than it was told.
            case 5, 7: -(height * 0.6).rounded()
            // A moment for a page that is still loading.
            default: 0
            }
            return misses >= Self.triesToMatch ? .lost : nil
        }
    }
}
