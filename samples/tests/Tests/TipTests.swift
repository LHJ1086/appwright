import Testing
import UIKit

@Suite struct SplitTests {
    @Test func evenSplit() {
        #expect(split(9, 3) == [3, 3, 3])
    }

    @Test(arguments: [2, 4, 5])
    func splitSumsToTotal(people: Int) {
        #expect(split(17, people).reduce(0, +) == 17)
    }

    @Test func requireFirst() throws {
        let first = try #require(split(5, 1).first)
        #expect(first == 5)
    }

    /// Fails on purpose: the remainder goes to the first person, so this is [4, 3, 3].
    @Test func roundingBugOnPurpose() {
        #expect(split(10, 3) == [3,3,3])
    }
}

@MainActor @Test func modelDrivesAView() {
    let model = TipModel()
    model.bill = 100
    model.people = 4
    let label = UILabel()
    label.text = String(format: "%.2f", model.perPerson)
    #expect(label.text == "28.75")
}

/// Its name starts with another test's: a run filtered to `evenSplit` must not pick it up.
@Test func evenSplitOfOne() {
    #expect(split(7, 1) == [7])
}

/// Needs the main run loop to turn (Timer, RunLoop.main), not only the main queue.
@MainActor @Test func mainRunLoopTimerFires() async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in done.resume() }
    }
}
