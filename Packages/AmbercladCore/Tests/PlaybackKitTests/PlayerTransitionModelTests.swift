import CoreGraphics
import XCTest
@testable import PlaybackKit

final class PlayerTransitionModelTests: XCTestCase {
    private let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)

    // MARK: - Corner radii

    func testCornerRadiiUniformZeroClampLerpAndPath() {
        let uniform = PlayerCornerRadii.uniform(14)
        XCTAssertEqual(uniform, PlayerCornerRadii(topLeading: 14, topTrailing: 14,
                                                  bottomLeading: 14, bottomTrailing: 14))
        XCTAssertFalse(uniform.isZero)
        XCTAssertTrue(PlayerCornerRadii.zero.isZero)

        // 40x10 rect limits every radius to 5, and negatives clamp to zero.
        let clamped = PlayerCornerRadii(
            topLeading: 30, topTrailing: -5, bottomLeading: 4, bottomTrailing: 10
        ).clamped(to: CGRect(x: 0, y: 0, width: 40, height: 10))
        XCTAssertEqual(clamped, PlayerCornerRadii(topLeading: 5, topTrailing: 0,
                                                  bottomLeading: 4, bottomTrailing: 5))

        let zero = PlayerCornerRadii.zero
        let half = PlayerCornerRadii.lerp(uniform, zero, 0.5)
        XCTAssertEqual(half, .uniform(7))
        XCTAssertEqual(PlayerCornerRadii.lerp(uniform, zero, -1), uniform)
        XCTAssertEqual(PlayerCornerRadii.lerp(uniform, zero, 2), zero)

        let rect = CGRect(x: 10, y: 20, width: 100, height: 60)
        let path = uniform.path(in: rect)
        let box = path.boundingBoxOfPath
        XCTAssertEqual(box.minX, 10, accuracy: 0.01)
        XCTAssertEqual(box.minY, 20, accuracy: 0.01)
        XCTAssertEqual(box.maxX, 110, accuracy: 0.01)
        XCTAssertEqual(box.maxY, 80, accuracy: 0.01)

        let flipped = uniform.path(in: rect, verticallyFlipped: true).boundingBoxOfPath
        XCTAssertEqual(flipped.minX, 10, accuracy: 0.01)
        XCTAssertEqual(flipped.minY, 20, accuracy: 0.01)
        XCTAssertEqual(flipped.maxX, 110, accuracy: 0.01)
        XCTAssertEqual(flipped.maxY, 80, accuracy: 0.01)

        // Uniform corners round all four corners: points 1 pt inside each raw
        // corner are cut away, while a zero-radius path fills the whole rect.
        XCTAssertFalse(path.contains(CGPoint(x: rect.minX + 1, y: rect.minY + 1)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - 1, y: rect.minY + 1)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.minX + 1, y: rect.maxY - 1)))
        XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - 1, y: rect.maxY - 1)))
        let flippedPath = uniform.path(in: rect, verticallyFlipped: true)
        XCTAssertFalse(flippedPath.contains(CGPoint(x: rect.minX + 1, y: rect.minY + 1)))
        XCTAssertFalse(flippedPath.contains(CGPoint(x: rect.maxX - 1, y: rect.maxY - 1)))
        let squarePath = zero.path(in: rect)
        XCTAssertTrue(squarePath.contains(CGPoint(x: rect.minX + 1, y: rect.minY + 1)))
        XCTAssertTrue(squarePath.contains(CGPoint(x: rect.maxX - 1, y: rect.maxY - 1)))
        let squareFlippedPath = zero.path(in: rect, verticallyFlipped: true)
        XCTAssertTrue(squareFlippedPath.contains(CGPoint(x: rect.minX + 1, y: rect.minY + 1)))
        XCTAssertTrue(squareFlippedPath.contains(CGPoint(x: rect.maxX - 1, y: rect.maxY - 1)))

        // Clamping large radii to a short rect limits every radius to half the
        // height while keeping the full rect bounds.
        let shortRect = CGRect(x: 0, y: 0, width: 40, height: 10)
        XCTAssertEqual(uniform.clamped(to: shortRect), .uniform(5))
        let shortPath = uniform.path(in: shortRect)
        XCTAssertFalse(shortPath.contains(CGPoint(x: 1, y: 1)))
        XCTAssertFalse(shortPath.contains(CGPoint(x: 39, y: 9)))
        XCTAssertTrue(shortPath.contains(CGPoint(x: 20, y: 5)))
    }

    // MARK: - Stage geometry

    func testMiniRectNormalGeometryAndTinyStageInvariants() {
        let mini = PlayerStageGeometry.miniRect(in: stage)
        XCTAssertEqual(mini.rect.width, 360, accuracy: 0.001)
        XCTAssertEqual(mini.rect.height, 202.5, accuracy: 0.001)
        XCTAssertEqual(mini.rect.maxX, stage.maxX - 18, accuracy: 0.001)
        XCTAssertEqual(mini.rect.maxY, stage.maxY - 18, accuracy: 0.001)
        XCTAssertEqual(mini.rect.width / mini.rect.height, 16.0 / 9.0, accuracy: 0.0001)
        XCTAssertEqual(mini.corners, .uniform(13))

        // Width-limited stage shrinks below the 360 pt cap.
        let narrow = PlayerStageGeometry.miniRect(in: CGRect(x: 0, y: 0, width: 200, height: 900))
        XCTAssertEqual(narrow.rect.width, 164, accuracy: 0.001)
        XCTAssertEqual(narrow.rect.maxX, 182, accuracy: 0.001)

        let sizes: [CGSize] = [
            CGSize(width: 0, height: 0), CGSize(width: 1, height: 1),
            CGSize(width: 10, height: 10), CGSize(width: 36, height: 36),
            CGSize(width: 50, height: 20), CGSize(width: 100, height: 40),
            CGSize(width: 200, height: 120), CGSize(width: 60, height: 500),
            CGSize(width: 360, height: 240), CGSize(width: 1440, height: 900),
        ]
        for size in sizes {
            let tinyStage = CGRect(x: 20, y: 30, width: size.width, height: size.height)
            let rect = PlayerStageGeometry.miniRect(in: tinyStage).rect
            XCTAssertGreaterThanOrEqual(rect.width, 0, "size \(size)")
            XCTAssertGreaterThanOrEqual(rect.height, 0, "size \(size)")
            XCTAssertLessThanOrEqual(rect.width, 360, "size \(size)")
            XCTAssertGreaterThanOrEqual(rect.minX, tinyStage.minX - 0.001, "size \(size)")
            XCTAssertGreaterThanOrEqual(rect.minY, tinyStage.minY - 0.001, "size \(size)")
            XCTAssertLessThanOrEqual(rect.maxX, tinyStage.maxX + 0.001, "size \(size)")
            XCTAssertLessThanOrEqual(rect.maxY, tinyStage.maxY + 0.001, "size \(size)")
            if rect.width > 1 {
                XCTAssertEqual(rect.width / rect.height, 16.0 / 9.0, accuracy: 0.0001, "size \(size)")
            }
        }

        // A short-but-wide stage is height-limited, not wider than the stage.
        let shortStage = PlayerStageGeometry.miniRect(in: CGRect(x: 0, y: 0, width: 800, height: 60))
        XCTAssertEqual(shortStage.rect.height, 24, accuracy: 0.001)
        XCTAssertEqual(shortStage.rect.width, 24 * 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(shortStage.rect.maxY, 42, accuracy: 0.001)
    }

    func testInlineRectFitsSixteenNineAndFallbackRect() {
        let bounds = CGRect(x: 220, y: 120, width: 1000, height: 600)
        let inline = PlayerStageGeometry.inlineRect(fitting: bounds, in: stage)
        XCTAssertEqual(inline.rect.width, 1000, accuracy: 0.001)
        XCTAssertEqual(inline.rect.height, 562.5, accuracy: 0.001)
        XCTAssertEqual(inline.rect.minX, 220, accuracy: 0.001)
        XCTAssertEqual(inline.rect.midY, bounds.midY, accuracy: 0.001)
        XCTAssertEqual(inline.corners, .uniform(14))

        // Tall bounds: the 16:9 rect is width-limited and centered vertically.
        let tall = PlayerStageGeometry.inlineRect(
            fitting: CGRect(x: 100, y: 50, width: 300, height: 500), in: stage
        )
        XCTAssertEqual(tall.rect.width, 300, accuracy: 0.001)
        XCTAssertEqual(tall.rect.height, 168.75, accuracy: 0.001)
        XCTAssertEqual(tall.rect.midY, 300, accuracy: 0.001)

        // Bounds hanging off the stage clamp to the intersection with the stage.
        let clipped = PlayerStageGeometry.inlineRect(
            fitting: CGRect(x: -500, y: 100, width: 1000, height: 500), in: stage
        )
        XCTAssertEqual(clipped.rect.width, 500, accuracy: 0.001)
        XCTAssertEqual(clipped.rect.height, 281.25, accuracy: 0.001)
        XCTAssertEqual(clipped.rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(clipped.rect.midY, 350, accuracy: 0.001)

        // Disjoint bounds yield a zero rect that still carries inline corners.
        let disjoint = PlayerStageGeometry.inlineRect(
            fitting: CGRect(x: 2000, y: 0, width: 400, height: 300), in: stage
        )
        XCTAssertEqual(disjoint.rect, .zero)
        XCTAssertEqual(disjoint.corners, .uniform(14))

        let fallback = PlayerStageGeometry.fallbackInlineRect(in: stage)
        XCTAssertEqual(fallback.rect.minX, 14, accuracy: 0.001)
        XCTAssertEqual(fallback.rect.minY, 52, accuracy: 0.001)
        XCTAssertEqual(fallback.rect.width, 1412, accuracy: 0.001)
        XCTAssertEqual(fallback.rect.height, 1412 * 9.0 / 16.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(fallback.rect.maxY, stage.maxY - 14 + 0.001)
        XCTAssertEqual(fallback.corners, .uniform(14))

        let small = PlayerStageGeometry.fallbackInlineRect(
            in: CGRect(x: 0, y: 0, width: 300, height: 200)
        )
        XCTAssertEqual(small.rect.minY, 52, accuracy: 0.001)
        XCTAssertEqual(small.rect.height, 134, accuracy: 0.001)
        XCTAssertEqual(small.rect.width, 134 * 16.0 / 9.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(small.rect.maxY, 186 + 0.001)

        // Tiny stages: the fallback rect always stays inside the stage; a zero
        // available height clamps the height instead of overflowing the stage.
        let tinySizes: [CGSize] = [
            CGSize(width: 300, height: 0), CGSize(width: 300, height: 20),
            CGSize(width: 300, height: 60), CGSize(width: 300, height: 100),
            CGSize(width: 200, height: 200), CGSize(width: 10, height: 10),
            CGSize(width: 0, height: 0), CGSize(width: 1440, height: 0),
        ]
        for size in tinySizes {
            let tinyStage = CGRect(x: 5, y: 7, width: size.width, height: size.height)
            let rect = PlayerStageGeometry.fallbackInlineRect(in: tinyStage).rect
            XCTAssertGreaterThanOrEqual(rect.width, 0, "size \(size)")
            XCTAssertGreaterThanOrEqual(rect.height, 0, "size \(size)")
            XCTAssertGreaterThanOrEqual(rect.minX, tinyStage.minX - 0.001, "size \(size)")
            XCTAssertGreaterThanOrEqual(rect.minY, tinyStage.minY - 0.001, "size \(size)")
            XCTAssertLessThanOrEqual(rect.maxX, tinyStage.maxX + 0.001, "size \(size)")
            XCTAssertLessThanOrEqual(rect.maxY, tinyStage.maxY + 0.001, "size \(size)")
            if rect.width > 1 {
                XCTAssertEqual(rect.width / rect.height, 16.0 / 9.0, accuracy: 0.0001, "size \(size)")
            }
        }
        // 300x60: top inset clamps to 30, bottom margin to 14 → 16 pt band.
        let shortFallback = PlayerStageGeometry.fallbackInlineRect(
            in: CGRect(x: 0, y: 0, width: 300, height: 60)
        ).rect
        XCTAssertEqual(shortFallback.height, 16, accuracy: 0.001)
        XCTAssertEqual(shortFallback.width, 16 * 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(shortFallback.minY, 30, accuracy: 0.001)
        XCTAssertEqual(shortFallback.maxY, 46, accuracy: 0.001)
        // Zero-height stage: zero-size rect, still positioned inside the stage.
        let zeroHeight = PlayerStageGeometry.fallbackInlineRect(
            in: CGRect(x: 5, y: 7, width: 300, height: 0)
        ).rect
        XCTAssertEqual(zeroHeight.height, 0, accuracy: 0.001)
        XCTAssertEqual(zeroHeight.width, 0, accuracy: 0.001)
        XCTAssertEqual(zeroHeight.minY, 7, accuracy: 0.001)
    }

    func testFullscreenRectFillsStageWithZeroCorners() {
        let full = PlayerStageGeometry.fullscreenRect(in: stage)
        XCTAssertEqual(full.rect, stage)
        XCTAssertEqual(full.corners, .zero)
        XCTAssertTrue(full.corners.isZero)

        let empty = PlayerStageGeometry.fullscreenRect(in: .zero)
        XCTAssertEqual(empty.rect, .zero)
        XCTAssertEqual(empty.corners, .zero)
    }

    func testInterpolatePeekAndCloseRects() {
        let source = PlayerSurfaceRect.uniform(
            CGRect(x: 100, y: 100, width: 800, height: 450), cornerRadius: 14
        )
        let target = PlayerStageGeometry.miniRect(in: stage)

        XCTAssertEqual(PlayerStageGeometry.interpolate(source, target, progress: 0), source)
        XCTAssertEqual(PlayerStageGeometry.interpolate(source, target, progress: 1), target)
        XCTAssertEqual(PlayerStageGeometry.interpolate(source, target, progress: -1), source)
        XCTAssertEqual(PlayerStageGeometry.interpolate(source, target, progress: 4), target)

        let mid = PlayerStageGeometry.interpolate(source, target, progress: 0.5)
        XCTAssertEqual(mid.rect.midX, (source.rect.midX + target.rect.midX) / 2, accuracy: 0.001)
        XCTAssertEqual(mid.rect.midY, (source.rect.midY + target.rect.midY) / 2, accuracy: 0.001)
        XCTAssertEqual(mid.rect.width, (source.rect.width + target.rect.width) / 2, accuracy: 0.001)
        XCTAssertEqual(mid.rect.height, (source.rect.height + target.rect.height) / 2, accuracy: 0.001)
        XCTAssertEqual(mid.corners, .uniform(13.5))

        // Inline uniform 14 -> fullscreen zero: every corner lerps from 14 to 0.
        let fullscreen = PlayerSurfaceRect(
            rect: CGRect(x: 0, y: 0, width: 1200, height: 675),
            corners: .zero
        )
        let cornerMid = PlayerStageGeometry.interpolate(source, fullscreen, progress: 0.5)
        XCTAssertEqual(cornerMid.corners, .uniform(7))

        let peek0 = PlayerStageGeometry.peekRect(from: target, amount: 0)
        XCTAssertEqual(peek0, target)
        let peek1 = PlayerStageGeometry.peekRect(from: target, amount: 1)
        XCTAssertEqual(peek1.rect.width, target.rect.width * 1.06, accuracy: 0.001)
        XCTAssertEqual(peek1.rect.height, target.rect.height * 1.06, accuracy: 0.001)
        XCTAssertEqual(peek1.rect.maxX, target.rect.maxX, accuracy: 0.001)
        XCTAssertEqual(peek1.rect.minY,
                       target.rect.minY - target.rect.height * 0.06 - 10, accuracy: 0.001)
        XCTAssertEqual(peek1.corners, target.corners)
        XCTAssertEqual(PlayerStageGeometry.peekRect(from: target, amount: 9), peek1)

        let close0 = PlayerStageGeometry.closeRect(from: target, progress: 0)
        XCTAssertEqual(close0, target)
        XCTAssertEqual(PlayerStageGeometry.closeRect(from: target, progress: -2), target)
        let close1 = PlayerStageGeometry.closeRect(from: target, progress: 1)
        XCTAssertEqual(close1.rect.width, target.rect.width * 0.9, accuracy: 0.001)
        XCTAssertEqual(close1.rect.height, target.rect.height * 0.9, accuracy: 0.001)
        XCTAssertEqual(close1.rect.maxX, target.rect.maxX, accuracy: 0.001)
        XCTAssertEqual(close1.rect.maxY, target.rect.maxY, accuracy: 0.001)
        XCTAssertEqual(close1.corners, target.corners)
    }

    func testRubberProgressCapsOverscroll() {
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: -10, fullTravel: 240), 0)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: .nan, fullTravel: 240), 0)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 10, fullTravel: 0), 0)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 120, fullTravel: 240), 0.5,
                       accuracy: 1e-9)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 240, fullTravel: 240), 1,
                       accuracy: 1e-9)

        // Just past the endpoint: 1 + excess / (1 + 3 * excess).
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 252, fullTravel: 240),
                       1 + 0.05 / 1.15, accuracy: 1e-9)
        // Huge overscroll saturates at the 1.08 progress limit.
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 480, fullTravel: 240),
                       1.08, accuracy: 1e-9)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 24_000, fullTravel: 240),
                       1.08, accuracy: 1e-9)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 480, fullTravel: 240, limit: 1.0),
                       1.0, accuracy: 1e-9)
        // A custom limit below 1 caps sub-endpoint raw progress too.
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 60, fullTravel: 240, limit: 0.5),
                       0.25, accuracy: 1e-9)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 120, fullTravel: 240, limit: 0.5),
                       0.5, accuracy: 1e-9)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 180, fullTravel: 240, limit: 0.5),
                       0.5, accuracy: 1e-9)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 300, fullTravel: 240, limit: 0.5),
                       0.5, accuracy: 1e-9)
        XCTAssertEqual(PlayerStageGeometry.rubberProgress(distance: 60, fullTravel: 240, limit: -1),
                       0, accuracy: 1e-9)

        var previous: CGFloat = 0
        for distance in stride(from: CGFloat(0), through: 2000, by: 25) {
            let progress = PlayerStageGeometry.rubberProgress(distance: distance, fullTravel: 240)
            XCTAssertGreaterThanOrEqual(progress, previous)
            XCTAssertLessThanOrEqual(progress, 1.08)
            previous = progress
        }
    }

    func testVisibleAnchorRectProxy() {
        let visible = CGRect(x: 200, y: 150, width: 800, height: 450)
        XCTAssertEqual(PlayerStageGeometry.visibleAnchorRect(visible, in: stage), visible)

        // 30% of the height visible: above the 25% threshold, rect is unchanged.
        let mostly = CGRect(x: 200, y: -315, width: 800, height: 450)
        XCTAssertEqual(PlayerStageGeometry.visibleAnchorRect(mostly, in: stage), mostly)

        // Only a 10% sliver visible near the top: 16:9 proxy pinned below the top margin.
        let sliver = CGRect(x: 300, y: -405, width: 800, height: 450)
        let topProxy = PlayerStageGeometry.visibleAnchorRect(sliver, in: stage)
        XCTAssertEqual(topProxy.width, 800, accuracy: 0.01)
        XCTAssertEqual(topProxy.height, 450, accuracy: 0.01)
        XCTAssertEqual(topProxy.minY, 14, accuracy: 0.01)
        XCTAssertEqual(topProxy.midX, 700, accuracy: 0.01)

        // Entirely below the stage: proxy pinned above the bottom margin.
        let below = CGRect(x: 100, y: 1000, width: 600, height: 400)
        let bottomProxy = PlayerStageGeometry.visibleAnchorRect(below, in: stage)
        XCTAssertEqual(bottomProxy.width, 600, accuracy: 0.01)
        XCTAssertEqual(bottomProxy.height, 600 * 9.0 / 16.0, accuracy: 0.01)
        XCTAssertEqual(bottomProxy.maxY, stage.maxY - 14, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(bottomProxy.minX, 14)
        XCTAssertLessThanOrEqual(bottomProxy.maxX, stage.maxX - 14)

        // Degenerate stage or rect: returned unchanged.
        XCTAssertEqual(PlayerStageGeometry.visibleAnchorRect(below, in: .zero), below)
        XCTAssertEqual(PlayerStageGeometry.visibleAnchorRect(.zero, in: stage), .zero)
    }

    // MARK: - Springs

    func testSpringSpecPresetsAndCoefficients() {
        let spec = PlayerSpringSpec.programmaticMinimize
        let omega = 2 * Double.pi / 0.34
        XCTAssertEqual(spec.response, 0.34)
        XCTAssertEqual(spec.dampingFraction, 0.88)
        XCTAssertEqual(spec.stiffness, omega * omega, accuracy: 1e-9)
        XCTAssertEqual(spec.damping, 2 * 0.88 * sqrt(spec.stiffness), accuracy: 1e-9)

        XCTAssertEqual(PlayerSpringSpec.programmaticRestore, PlayerSpringSpec(response: 0.40, dampingFraction: 0.86))
        XCTAssertEqual(PlayerSpringSpec.minimizeRelease, PlayerSpringSpec(response: 0.36, dampingFraction: 0.86))
        XCTAssertEqual(PlayerSpringSpec.restoreRelease, PlayerSpringSpec(response: 0.40, dampingFraction: 0.84))
        XCTAssertEqual(PlayerSpringSpec.cancel, PlayerSpringSpec(response: 0.30, dampingFraction: 0.92))
        XCTAssertEqual(PlayerSpringSpec.close, PlayerSpringSpec(response: 0.22, dampingFraction: 0.90))
        XCTAssertEqual(PlayerSpringSpec.fullscreen, PlayerSpringSpec(response: 0.36, dampingFraction: 0.88))
        XCTAssertLessThan(PlayerSpringSpec.close.response, PlayerSpringSpec.cancel.response)
        XCTAssertLessThan(PlayerSpringSpec.cancel.response, PlayerSpringSpec.programmaticMinimize.response)

        let critical = PlayerSpringSpec(response: 0.3, dampingFraction: 1.0)
        XCTAssertEqual(critical.damping, 2 * sqrt(critical.stiffness), accuracy: 1e-9)

        // Degenerate inputs clamp to safe positive coefficients.
        let tiny = PlayerSpringSpec(response: 0, dampingFraction: 0)
        let clampedOmega = 2 * Double.pi / 0.05
        XCTAssertEqual(tiny.stiffness, clampedOmega * clampedOmega, accuracy: 1e-9)
        XCTAssertGreaterThan(tiny.damping, 0)
    }

    func testSpringSolverIsDeterministic() {
        let steps: [TimeInterval] = [1.0 / 120, 1.0 / 60, 1.0 / 30, 0.05, 1.0 / 240, 0.1]
        var a = PlayerSpringSolver(position: 0, velocity: 0, target: 1, spec: .programmaticMinimize)
        var b = PlayerSpringSolver(position: 0, velocity: 0, target: 1, spec: .programmaticMinimize)
        var firstPosition = 0.0
        for index in 0..<240 {
            let dt = steps[index % steps.count]
            let settledA = a.advance(by: dt)
            let settledB = b.advance(by: dt)
            XCTAssertEqual(settledA, settledB)
            XCTAssertEqual(a.position, b.position, accuracy: 0)
            XCTAssertEqual(a.velocity, b.velocity, accuracy: 0)
            XCTAssertEqual(a.elapsed, b.elapsed, accuracy: 0)
            if index == 0 { firstPosition = a.position }
        }
        XCTAssertGreaterThan(firstPosition, 0)
        XCTAssertLessThan(firstPosition, 0.05)
        XCTAssertEqual(a.position, 1, accuracy: 0)

        // Sub-stepping makes one 1/120 s step identical to two 1/240 s steps.
        var one = PlayerSpringSolver(position: 0, velocity: 0, target: 1, spec: .fullscreen)
        var two = PlayerSpringSolver(position: 0, velocity: 0, target: 1, spec: .fullscreen)
        one.advance(by: 1.0 / 120)
        two.advance(by: 1.0 / 240)
        two.advance(by: 1.0 / 240)
        XCTAssertEqual(one.position, two.position, accuracy: 1e-12)
        XCTAssertEqual(one.velocity, two.velocity, accuracy: 1e-12)
        XCTAssertEqual(one.elapsed, two.elapsed, accuracy: 1e-12)
    }

    func testSpringSolverSettlesWithinBoundsForEveryPreset() {
        let specs: [PlayerSpringSpec] = [
            .programmaticMinimize, .programmaticRestore, .minimizeRelease,
            .restoreRelease, .fullscreen, .cancel, .close,
        ]
        for spec in specs {
            var solver = PlayerSpringSolver(position: 0, velocity: 0, target: 1, spec: spec)
            var frames = 0
            var settled = false
            var maximumPosition = 0.0
            while frames < 300, !settled {
                settled = solver.advance(by: 1.0 / 60)
                maximumPosition = max(maximumPosition, solver.position)
                frames += 1
                XCTAssertTrue(solver.position.isFinite)
                XCTAssertGreaterThan(solver.position, -0.2)
                XCTAssertLessThan(solver.position, 1.3)
            }
            XCTAssertTrue(settled, "did not settle: \(spec)")
            XCTAssertEqual(solver.position, 1, accuracy: 0)
            XCTAssertEqual(solver.velocity, 0, accuracy: 0)
            XCTAssertLessThanOrEqual(solver.elapsed, PlayerSpringSolver.maximumDuration + 1e-9)
            XCTAssertLessThan(solver.elapsed, 1.0)
            XCTAssertGreaterThan(maximumPosition, 0.9)
            XCTAssertLessThan(maximumPosition, 1.25)
        }

        // Reverse flight: bounce from 1 back to 0.
        var reverse = PlayerSpringSolver(position: 1, velocity: 0, target: 0, spec: .cancel)
        var settled = false
        var frames = 0
        while frames < 300, !settled {
            settled = reverse.advance(by: 1.0 / 60)
            frames += 1
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(reverse.position, 0, accuracy: 0)
        XCTAssertEqual(reverse.velocity, 0, accuracy: 0)
        XCTAssertLessThan(reverse.elapsed, 1.0)

        // A huge frame gap is clamped to a stable step instead of exploding.
        var big = PlayerSpringSolver(position: 0, velocity: 0, target: 1, spec: .fullscreen)
        let bigSettled = big.advance(by: 10)
        XCTAssertFalse(bigSettled)
        XCTAssertLessThan(big.elapsed, 0.06)
        XCTAssertTrue(big.position.isFinite)
        XCTAssertGreaterThanOrEqual(big.position, 0)
        XCTAssertLessThanOrEqual(big.position, 1.2)

        // Non-positive dt is ignored.
        var zero = PlayerSpringSolver(position: 0.3, velocity: 0, target: 1, spec: .fullscreen)
        XCTAssertFalse(zero.advance(by: 0))
        XCTAssertFalse(zero.advance(by: -1))
        XCTAssertEqual(zero.position, 0.3)
        XCTAssertEqual(zero.elapsed, 0)
    }

    // MARK: - Pull confirmation gate

    func testWatchPullPolicyAndConfirmationGate() {
        XCTAssertFalse(WatchPullTriggerPolicy.requiresConfirmation(topEntryTime: nil, now: 100))
        XCTAssertTrue(WatchPullTriggerPolicy.requiresConfirmation(topEntryTime: 100, now: 100))
        XCTAssertTrue(WatchPullTriggerPolicy.requiresConfirmation(topEntryTime: 100, now: 100.5))
        XCTAssertFalse(WatchPullTriggerPolicy.requiresConfirmation(topEntryTime: 100, now: 100.51))
        XCTAssertFalse(WatchPullTriggerPolicy.requiresConfirmation(topEntryTime: 100, now: 99.9))

        var gate = WatchPullConfirmationGate()
        // Idle top: no confirmation required, gate stays disarmed.
        XCTAssertTrue(gate.shouldMinimize(at: 5, requiresConfirmation: false))
        XCTAssertFalse(gate.isArmed)

        // Recent top: first committed pull arms the gate and is refused.
        XCTAssertFalse(gate.shouldMinimize(at: 10))
        XCTAssertTrue(gate.isArmed)
        XCTAssertEqual(gate.armedUntil, 13)
        // Second pull inside the 3 s window confirms and consumes the arm.
        XCTAssertTrue(gate.shouldMinimize(at: 12))
        XCTAssertFalse(gate.isArmed)
        // Next pull needs another arm.
        XCTAssertFalse(gate.shouldMinimize(at: 12))
        XCTAssertEqual(gate.armedUntil, 15)
        // Expired arm is discarded and the call re-arms from the new time.
        XCTAssertFalse(gate.shouldMinimize(at: 15.1))
        XCTAssertEqual(gate.armedUntil, 18.1)
        gate.cancel()
        XCTAssertFalse(gate.isArmed)
        XCTAssertFalse(gate.shouldMinimize(at: 16))
        XCTAssertEqual(gate.armedUntil, 19)
        // Custom window is honored.
        gate.cancel()
        XCTAssertFalse(gate.shouldMinimize(at: 20, window: 1.0))
        XCTAssertEqual(gate.armedUntil, 21)
    }

    // MARK: - Gesture tracker

    func testGestureTrackerActivationAndCommit() {
        var tracker = PlayerGestureSpec.pull.makeTracker()
        XCTAssertFalse(tracker.isTracking)
        XCTAssertFalse(tracker.update(rawDistance: 50, at: 0))
        XCTAssertEqual(tracker.rawDistance, 0)

        tracker.begin(at: 10)
        XCTAssertTrue(tracker.isTracking)
        XCTAssertFalse(tracker.update(rawDistance: 3, at: 10.016))
        XCTAssertFalse(tracker.isActive)
        XCTAssertTrue(tracker.update(rawDistance: 8, at: 10.032))
        XCTAssertTrue(tracker.isActive)
        XCTAssertEqual(tracker.progress, 8.0 / 240.0, accuracy: 1e-6)

        let release = tracker.end(at: 10.04)
        XCTAssertFalse(tracker.isTracking)
        XCTAssertFalse(tracker.isActive)
        XCTAssertEqual(release.progress, 8.0 / 240.0, accuracy: 1e-6)
        XCTAssertGreaterThan(release.velocity, 0)
        XCTAssertGreaterThan(release.projected, release.progress)
        XCTAssertFalse(release.shouldCommit)
        // Ending again is a no-op cancelled release.
        XCTAssertEqual(tracker.end(at: 10.05), .cancelled)

        // A quick 100 pt pull projects past the 0.5 commit threshold.
        var commitTracker = PlayerGestureSpec.pull.makeTracker()
        commitTracker.begin(at: 0)
        commitTracker.update(rawDistance: 60, at: 0.008)
        commitTracker.update(rawDistance: 100, at: 0.016)
        let commit = commitTracker.end(at: 0.02)
        XCTAssertEqual(commit.progress, 100.0 / 240.0, accuracy: 1e-6)
        XCTAssertGreaterThan(commit.velocity, 0)
        XCTAssertGreaterThanOrEqual(commit.projected, 0.5)
        XCTAssertTrue(commit.shouldCommit)

        // Stale sample: the release velocity is dropped and a small pull cancels.
        var slowTracker = PlayerGestureSpec.pull.makeTracker()
        slowTracker.begin(at: 0)
        slowTracker.update(rawDistance: 4, at: 0.5)
        let slow = slowTracker.end(at: 1.0)
        XCTAssertEqual(slow.velocity, 0)
        XCTAssertEqual(slow.projected, 4.0 / 240.0, accuracy: 1e-6)
        XCTAssertFalse(slow.shouldCommit)
    }

    func testGestureTrackerRubberCapsAndStaleVelocity() {
        var tracker = PlayerGestureSpec.pull.makeTracker()
        tracker.begin(at: 0)
        tracker.update(rawDistance: 240 * 20, at: 0.016)
        XCTAssertEqual(tracker.progress, 1.08, accuracy: 1e-9)
        XCTAssertEqual(tracker.progress, PlayerStageGeometry.progressLimit, accuracy: 1e-9)
        XCTAssertTrue(tracker.isActive)
        let release = tracker.end(at: 0.02)
        XCTAssertEqual(release.progress, 1.08, accuracy: 1e-9)
        XCTAssertTrue(release.shouldCommit)

        // Velocity requires a sample within the last 0.12 s of release.
        var fresh = PlayerGestureSpec.pull.makeTracker()
        fresh.begin(at: 0)
        fresh.update(rawDistance: 60, at: 0.01)
        fresh.update(rawDistance: 90, at: 0.10)
        let freshRelease = fresh.end(at: 0.20)
        XCTAssertGreaterThan(freshRelease.velocity, 0)

        var expired = PlayerGestureSpec.pull.makeTracker()
        expired.begin(at: 0)
        expired.update(rawDistance: 60, at: 0.01)
        expired.update(rawDistance: 90, at: 0.10)
        let expiredRelease = expired.end(at: 0.25)
        XCTAssertEqual(expiredRelease.velocity, 0)
        XCTAssertEqual(expiredRelease.projected, expiredRelease.progress, accuracy: 1e-9)
    }

    func testGestureSpecPresetsMatchConfiguredThresholds() {
        let pull = PlayerGestureSpec.pull
        XCTAssertEqual(pull.fullTravel, 240)
        XCTAssertEqual(pull.activationDistance, 6)
        XCTAssertEqual(pull.commitThreshold, 0.5)
        XCTAssertEqual(pull.projectionHorizon, 0.12)

        let restore = PlayerGestureSpec.miniRestore
        XCTAssertEqual(restore.fullTravel, 180)
        XCTAssertEqual(restore.activationDistance, 4)
        XCTAssertEqual(restore.commitThreshold, 0.35)
        XCTAssertEqual(restore.projectionHorizon, 0.14)

        let pullTracker = pull.makeTracker()
        XCTAssertEqual(pullTracker.fullTravel, 240)
        XCTAssertEqual(pullTracker.activationDistance, 6)
        XCTAssertEqual(pullTracker.commitThreshold, 0.5)
        XCTAssertEqual(pullTracker.projectionHorizon, 0.12)
        XCTAssertFalse(pullTracker.isTracking)

        let restoreTracker = restore.makeTracker()
        XCTAssertEqual(restoreTracker.fullTravel, 180)
        XCTAssertEqual(restoreTracker.activationDistance, 4)
        XCTAssertEqual(restoreTracker.commitThreshold, 0.35)
        XCTAssertEqual(restoreTracker.projectionHorizon, 0.14)
    }
}
