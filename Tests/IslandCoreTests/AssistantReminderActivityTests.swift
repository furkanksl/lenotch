import XCTest
import IslandCore

final class AssistantReminderActivityTests: XCTestCase {
    func testReminderSpecUsesLiveTierAndExpectedGeometry() {
        let spec = ActivitySpec[.assistantReminder]
        XCTAssertEqual(spec.tier, .live)
        XCTAssertEqual(spec.ear, 96)
        XCTAssertEqual(spec.card, CardSize(width: 420, height: 184, radius: 36))
        XCTAssertTrue(spec.opens)
        XCTAssertEqual(spec.padding, 20)
        XCTAssertEqual(spec.title, "Reminder")
        XCTAssertEqual(spec.colorHex, "#64D2FF")
    }

    func testReminderAutoOpensWhenIdleAndStaysQuietWhileTyping() {
        var idle = Island()
        idle.apply(.show(.assistantReminder))
        XCTAssertEqual(idle.activity?.id, .assistantReminder)
        XCTAssertTrue(idle.opened, "Reminder opens its card when the desktop is idle")
        XCTAssertEqual(idle.mode, .card)
        XCTAssertEqual(idle.cardSize(player: CardSize(width: 372, height: 148, radius: 34)),
                       CardSize(width: 420, height: 184, radius: 36))

        var typing = Island()
        typing.apply(.context(DesktopContext(typing: true)))
        let fx = typing.apply(.show(.assistantReminder))
        XCTAssertEqual(typing.activity?.id, .assistantReminder)
        XCTAssertFalse(typing.opened, "Reminder must never steal focus while the user is typing")
        XCTAssertEqual(typing.mode, .compact)
        XCTAssertTrue(fx.contains(.nudge), "Typing suppresses auto-open and nudges the ears instead")
    }

    func testIncomingAlertOutranksReminderAndRestoresItAfterDismissal() {
        var island = Island()
        island.apply(.show(.assistantReminder))
        XCTAssertEqual(island.activity?.id, .assistantReminder)
        XCTAssertTrue(island.opened)

        island.apply(.show(.incoming))
        XCTAssertEqual(island.activity?.id, .incoming, "Alert tier must outrank live reminder")
        XCTAssertEqual(island.background.map(\.id), [.assistantReminder])

        island.apply(.endActivity)
        XCTAssertEqual(island.activity?.id, .assistantReminder, "Reminder returns after the incoming alert finishes")
    }

    func testReminderRespectsFullscreenAndMenuSuppression() {
        var full = Island()
        full.apply(.context(DesktopContext(fullscreen: true)))
        full.apply(.show(.assistantReminder))
        XCTAssertEqual(full.mode, .idle)

        var menu = Island()
        menu.apply(.context(DesktopContext(menuOpen: true)))
        menu.apply(.show(.assistantReminder))
        XCTAssertEqual(menu.mode, .idle)
    }
}
