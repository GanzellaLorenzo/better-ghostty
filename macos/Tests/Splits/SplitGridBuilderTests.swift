import Testing
@testable import Ghostty

@Suite
struct SplitGridBuilderTests {
    @Test func emptyAndSingleViewTrees() {
        let empty = SplitGridBuilder.build(from: [MockView]())
        #expect(empty.isEmpty)

        let v1 = MockView()
        let single = SplitGridBuilder.build(from: [v1])
        #expect(!single.isSplit)
        #expect(Array(single).map(\.id) == [v1.id])
    }

    @Test func twoPaneHorizontalSplit() {
        let v1 = MockView()
        let v2 = MockView()
        let tree = SplitGridBuilder.build(from: [v1, v2])

        guard case .split(let root) = tree.root,
              case .leaf(let left) = root.left,
              case .leaf(let right) = root.right else {
            Issue.record("Expected 2-pane horizontal split")
            return
        }
        #expect(root.direction == .horizontal)
        #expect(root.ratio == 0.5)
        #expect(left === v1)
        #expect(right === v2)
    }

    @Test func fourPaneTwoByTwoGridLayout() {
        let views = (0..<4).map { _ in MockView() }
        let tree = SplitGridBuilder.build(from: views)

        guard case .split(let root) = tree.root,
              case .split(let leftCol) = root.left,
              case .split(let rightCol) = root.right,
              case .leaf(let topLeft) = leftCol.left,
              case .leaf(let bottomLeft) = leftCol.right,
              case .leaf(let topRight) = rightCol.left,
              case .leaf(let bottomRight) = rightCol.right else {
            Issue.record("Expected 2x2 grid split layout")
            return
        }

        #expect(root.direction == .horizontal)
        #expect(leftCol.direction == .vertical)
        #expect(rightCol.direction == .vertical)
        #expect(topLeft === views[0])
        #expect(topRight === views[1])
        #expect(bottomLeft === views[2])
        #expect(bottomRight === views[3])
    }

    @Test func threeAndFivePaneBalancedLayoutsPreserveAllViews() {
        let three = (0..<3).map { _ in MockView() }
        let threeTree = SplitGridBuilder.build(from: three)
        #expect(Array(threeTree).map(\.id) == three.map(\.id))

        let five = (0..<5).map { _ in MockView() }
        let fiveTree = SplitGridBuilder.build(from: five)
        #expect(Array(fiveTree).map(\.id) == five.map(\.id))
    }
}
