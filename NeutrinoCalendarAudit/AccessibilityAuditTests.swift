import NeutrinoAudit
import XCTest

/// The system's accessibility checks over the real app, at the usual and the largest text size.
@MainActor
final class AccessibilityAuditTests: XCTestCase {

    func test1SignedOutScreens() throws {
        let audit = AccessibilityAudit(self)
        for size in AccessibilityAudit.TextSize.allCases { try audit.signedOutScreens(size) }
        audit.finish()
    }

    func test2SignedInScreens() throws {
        let audit = AccessibilityAudit(self, prefix: "ncal", server: try AccessibilityAudit.server())
        try audit.signedInScreens(tabs: ["Calendar", "Reminders", "Tasks", "Settings"], keyButton: "Set Up Encryption")
        for size in AccessibilityAudit.TextSize.allCases {
            audit.launch(size)
            for view in ["Day", "Week", "Year", "Agenda", "Month"] {
                audit.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'View:'")).firstMatch.tap()
                audit.app.buttons[view].tap()
                try audit.check(view)
            }
        }
        audit.finish()
    }
}
