import UIKit

extension UICollectionView {
    var rowWidth: CGFloat {
        let insets = adjustedContentInset
        return max(1, bounds.width - insets.left - insets.right)
    }

    // UIKit adds the safe area to the cell's margins. The Duo's tab rail
    // contributes 84 pt even when adjustedContentInset.right is zero.
    var rowMargins: UIEdgeInsets {
        var margins = layoutMargins
        let padding = max(16, margins.left - safeAreaInsets.left, margins.right - safeAreaInsets.right)
        margins.left = padding
        margins.right = padding
        return margins
    }

    // Sizing prototypes have no window, so they don't inherit the rail inset.
    // Measure text at the on-screen content width but return the full row width.
    var readableRowWidth: CGFloat {
        max(1, bounds.width - max(safeAreaInsets.left, adjustedContentInset.left)
            - max(safeAreaInsets.right, adjustedContentInset.right))
    }

    func updateRowWidth(_ previous: inout CGFloat) -> Bool {
        let width = readableRowWidth
        guard width > 1, abs(previous - width) > 0.5 else { return false }
        previous = width
        collectionViewLayout.invalidateLayout()
        if abs(contentOffset.x + adjustedContentInset.left) > 0.5 {
            contentOffset.x = -adjustedContentInset.left
        }
        for view in visibleCells + visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader)
            + visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
            let target = (view as? NewsCollectionViewCell)?.contentView ?? view
            target.layoutMargins.left = rowMargins.left
            target.layoutMargins.right = rowMargins.right
        }
        return true
    }
}
