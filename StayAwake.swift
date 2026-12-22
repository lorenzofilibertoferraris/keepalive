import Foundation
import IOKit.pwr_mgt
import Combine

// "Stay Awake" — prevents idle sleep while the lid is OPEN, no admin needed
// (an IOKit power assertion, like `caffeinate`). Complements Keep Awake ·
// Lid Closed, which needs `pmset disablesleep` and an admin prompt.
@MainActor
final class StayAwakeManager: ObservableObject {
    static let instance = StayAwakeManager()

    @Published var active = false
    private var assertionID: IOPMAssertionID = 0

    private init() {}

    func setActive(_ on: Bool) {
        if on {
            guard !active else { return }
            let ok = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Keepalive — Stay Awake" as CFString,
                &assertionID)
            active = (ok == kIOReturnSuccess)
        } else {
            guard active else { return }
            IOPMAssertionRelease(assertionID)
            active = false
        }
    }
}
