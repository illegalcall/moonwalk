import Foundation
import IOKit.pwr_mgt
import Testing
@testable import MoonwalkClient

@Test func anUpdateWaitsUntilNothingWasInUseForTheWholeRest() {
    var rest = Rest()
    let start = ContinuousClock.now
    func over(_ used: Bool, _ s: Double) -> Bool { rest.over(used: used, now: start + .seconds(s)) }
    #expect(!over(false, 0))
    #expect(!over(false, 299))
    #expect(!over(true, 299.5))
    #expect(!over(false, 301))
    #expect(!over(false, 600))
    #expect(over(false, 601))
}

@Test func whatIsNewIsSaidOnceAndNotAtTheFirstStart() {
    let text = "Moonwalk 0.1.2: it hears you better.\n"
    #expect(whatsNew(text, version: "0.1.2", told: "0.1.1", usedBefore: true) == "Moonwalk 0.1.2: it hears you better.")
    #expect(whatsNew(text, version: "0.1.2", told: nil, usedBefore: true) != nil)
    #expect(whatsNew(text, version: "0.1.2", told: nil, usedBefore: false) == nil)
    #expect(whatsNew(text, version: "0.1.2", told: "0.1.2", usedBefore: true) == nil)
    #expect(whatsNew(text, version: "0.1.3", told: "0.1.2", usedBefore: true) == nil)
}

@MainActor @Test func whatMoonwalkDoesOrShowsKeepsAnUpdateAway() {
    let c = AppController(source: URL(filePath: "/nowhere"), defaults: TestDefaults(), environment: [:])
    #expect(!c.inUse)
    let uses: [(inout LauncherState) -> Void] = [
        { $0.status = .thinking }, { $0.status = .acting }, { $0.status = .held }, { $0.mic = true }, { $0.micStarting = true },
        { $0.live.on = true }, { $0.queue = ["open Mail"] },
    ]
    for use in uses {
        var s = LauncherState()
        use(&s)
        c.island.model.state = s
        #expect(c.inUse)
        c.island.model.state = LauncherState()
        #expect(!c.inUse)
    }
    c.island.model.show(reply: "Which one?", error: false, streaming: false)
    #expect(c.inUse)
    c.island.model.closeBubble()
    c.model.server = .installing
    #expect(c.inUse)
    c.model.server = .stopped
    #expect(!c.inUse)
    #expect(c.applicationShouldTerminate(.shared) == .terminateNow)
    c.updates.installing = true
    c.island.model.state.mic = true
    #expect(c.applicationShouldTerminate(.shared) == .terminateCancel)
    #expect(c.applicationShouldTerminate(.shared) == .terminateNow, "the user can still quit")
}

@MainActor @Test func aQuitAfterACalledOffUpdateStaysAQuit() {
    let d = TestDefaults()
    #expect(!Updates.quitAgain(d))
    d.set(Date(), forKey: "quitAt")
    #expect(Updates.quitAgain(d))
    #expect(!Updates.quitAgain(d), "the next start is the user's")
    d.set(Date(timeIntervalSinceNow: -61), forKey: "quitAt")
    #expect(!Updates.quitAgain(d))
}

@Test func anAppThatKeepsTheDisplayOnKeepsAnUpdateAway() {
    let me = getpid()
    #expect(!displayKeptOn { $0 == me })
    var id: IOPMAssertionID = 0
    #expect(IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "test" as CFString, &id) == kIOReturnSuccess)
    #expect(displayKeptOn { $0 == me })
    #expect(!displayKeptOn { _ in false })
    IOPMAssertionRelease(id)
    #expect(!displayKeptOn { $0 == me })
}
