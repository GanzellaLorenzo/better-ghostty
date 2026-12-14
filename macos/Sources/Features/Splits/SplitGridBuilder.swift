import AppKit

/// Builds balanced `SplitTree` layouts for 1, 2, 3, 4 (2x2 grid), or N views.
enum SplitGridBuilder {
    static func build<ViewType: NSView & Codable & Identifiable>(
        from views: [ViewType]
    ) -> SplitTree<ViewType> {
        guard !views.isEmpty else { return SplitTree() }
        let root = buildNode(from: views[...], splitHorizontallyFirst: true)
        return SplitTree(root: root, zoomed: nil)
    }

    private static func buildNode<ViewType: NSView & Codable & Identifiable>(
        from slice: ArraySlice<ViewType>,
        splitHorizontallyFirst: Bool
    ) -> SplitTree<ViewType>.Node {
        precondition(!slice.isEmpty)
        if slice.count == 1 {
            return .leaf(view: slice[slice.startIndex])
        }

        if slice.count == 2 {
            let first = slice[slice.startIndex]
            let second = slice[slice.index(after: slice.startIndex)]
            return .split(.init(
                direction: splitHorizontallyFirst ? .horizontal : .vertical,
                ratio: 0.5,
                left: .leaf(view: first),
                right: .leaf(view: second)
            ))
        }

        if slice.count == 4 && splitHorizontallyFirst {
            // Canonical 2x2 grid:
            // [0 | 1]
            // [2 | 3]
            let i0 = slice.startIndex
            let i1 = slice.index(i0, offsetBy: 1)
            let i2 = slice.index(i0, offsetBy: 2)
            let i3 = slice.index(i0, offsetBy: 3)
            let leftCol: SplitTree<ViewType>.Node = .split(.init(
                direction: .vertical,
                ratio: 0.5,
                left: .leaf(view: slice[i0]),
                right: .leaf(view: slice[i2])
            ))
            let rightCol: SplitTree<ViewType>.Node = .split(.init(
                direction: .vertical,
                ratio: 0.5,
                left: .leaf(view: slice[i1]),
                right: .leaf(view: slice[i3])
            ))
            return .split(.init(
                direction: .horizontal,
                ratio: 0.5,
                left: leftCol,
                right: rightCol
            ))
        }

        let midOffset = slice.count / 2
        let midIndex = slice.index(slice.startIndex, offsetBy: midOffset)
        let leftNode = buildNode(
            from: slice[..<midIndex],
            splitHorizontallyFirst: !splitHorizontallyFirst
        )
        let rightNode = buildNode(
            from: slice[midIndex...],
            splitHorizontallyFirst: !splitHorizontallyFirst
        )
        return .split(.init(
            direction: splitHorizontallyFirst ? .horizontal : .vertical,
            ratio: 0.5,
            left: leftNode,
            right: rightNode
        ))
    }
}
