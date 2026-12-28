import Foundation
import XCTest
@testable import PlaybackKit

final class PlayerKeyboardRoutingTests: XCTestCase {
    private func context(active: Bool = true,
                         onTop: Bool = true,
                         canMinimize: Bool = true,
                         canRestore: Bool = true,
                         textInput: Bool = false) -> PlayerKeyboardContext {
        PlayerKeyboardContext(playbackActive: active,
                              isPlayerOnTop: onTop,
                              canMinimize: canMinimize,
                              canRestore: canRestore,
                              isTextInputFocused: textInput)
    }

    func testTransportKeysRouteWhilePlayerOnTop() {
        let ctx = context()
        for key in [PlayerShortcutKey.space, .k, .p] {
            XCTAssertEqual(PlayerKeyboardRouting.action(for: key, shift: false, context: ctx),
                           .togglePlayPause)
        }
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .leftArrow, shift: false, context: ctx),
                       .skipBackward5)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .rightArrow, shift: false, context: ctx),
                       .skipForward5)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .j, shift: false, context: ctx),
                       .skipBackward10)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .l, shift: false, context: ctx),
                       .skipForward10)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .c, shift: false, context: ctx),
                       .cycleSubtitle)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .a, shift: false, context: ctx),
                       .cycleAudio)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .n, shift: false, context: ctx),
                       .nextEpisode)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .i, shift: false, context: ctx),
                       .toggleMini)
    }

    func testTransportKeysWorkWhileMiniIsDockedInPlaceOfThePlayerRoute() {
        // Mini docked: route popped, presentation still live; same transport
        // actions. Only `I` switches to restore.
        let mini = context(onTop: false, canMinimize: false, canRestore: true)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .space, shift: false, context: mini),
                       .togglePlayPause)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .k, shift: false, context: mini),
                       .togglePlayPause)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .leftArrow, shift: false, context: mini),
                       .skipBackward5)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .rightArrow, shift: false, context: mini),
                       .skipForward5)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .j, shift: false, context: mini),
                       .skipBackward10)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .l, shift: false, context: mini),
                       .skipForward10)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .c, shift: false, context: mini),
                       .cycleSubtitle)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .a, shift: false, context: mini),
                       .cycleAudio)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .n, shift: false, context: mini),
                       .nextEpisode)
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .i, shift: false, context: mini),
                       .toggleMini)
    }

    func testInertWhenIdleOrTextInputFocused() {
        let idle = context(active: false)
        for key in PlayerShortcutKey.allCases {
            XCTAssertNil(PlayerKeyboardRouting.action(for: key, shift: false, context: idle), "\(key)")
            XCTAssertNil(PlayerKeyboardRouting.action(for: key, shift: true, context: idle), "\(key)")
        }
        let typing = context(textInput: true)
        for key in PlayerShortcutKey.allCases {
            XCTAssertNil(PlayerKeyboardRouting.action(for: key, shift: false, context: typing), "\(key)")
            XCTAssertNil(PlayerKeyboardRouting.action(for: key, shift: true, context: typing), "\(key)")
        }
    }

    func testShiftOnlyAcceptsS() {
        let ctx = context()
        XCTAssertEqual(PlayerKeyboardRouting.action(for: .s, shift: true, context: ctx),
                       .skipActiveMarker)
        for key in PlayerShortcutKey.allCases where key != .s {
            XCTAssertNil(PlayerKeyboardRouting.action(for: key, shift: true, context: ctx), "\(key)")
        }
        // Unshifted S is not a shortcut (no accidental skip).
        XCTAssertNil(PlayerKeyboardRouting.action(for: .s, shift: false, context: ctx))
    }

    func testMiniToggleHonorsPlayerRouteState() {
        // On the player route, ended/failed (canMinimize false) → inert.
        let endedOnTop = context(onTop: true, canMinimize: false, canRestore: false)
        XCTAssertNil(PlayerKeyboardRouting.action(for: .i, shift: false, context: endedOnTop))
        // On the player route, canMinimize true → minimize.
        XCTAssertEqual(
            PlayerKeyboardRouting.action(for: .i, shift: false,
                                         context: context(onTop: true, canMinimize: true, canRestore: false)),
            .toggleMini
        )
        // Off route with a live session → restore; without one → inert.
        XCTAssertNil(PlayerKeyboardRouting.action(
            for: .i, shift: false,
            context: context(onTop: false, canMinimize: false, canRestore: false)
        ))
    }

    func testKeyRepeatOnlyForSeeks() {
        XCTAssertTrue(PlayerKeyboardRouting.allowsKeyRepeat(.skipBackward5))
        XCTAssertTrue(PlayerKeyboardRouting.allowsKeyRepeat(.skipForward5))
        XCTAssertTrue(PlayerKeyboardRouting.allowsKeyRepeat(.skipBackward10))
        XCTAssertTrue(PlayerKeyboardRouting.allowsKeyRepeat(.skipForward10))
        for action: PlayerKeyboardAction in [
            .togglePlayPause, .skipActiveMarker, .cycleSubtitle, .cycleAudio,
            .nextEpisode, .toggleMini,
        ] {
            XCTAssertFalse(PlayerKeyboardRouting.allowsKeyRepeat(action), "\(action)")
        }
    }
}
