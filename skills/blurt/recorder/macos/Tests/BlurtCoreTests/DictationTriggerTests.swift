// BlurtCore/DictationTrigger.swift: the dictation key's tap / hold logic, event script in, start / stop / cancel out.
import XCTest
@testable import BlurtCore

final class DictationTriggerTests: XCTestCase {
    private func run(_ script: String, key: DictationTrigger.Key = .rightOption, mode: DictationTrigger.Mode = .tap)
        -> [DictationTrigger.Output] {
        var t = DictationTrigger(key: key, mode: mode)
        return t.run(script)
    }

    // MARK: tap mode

    func testTapStartsAndTapStops() {
        XCTAssertEqual(run("ropt-down@0 ropt-up@120"), [.arm, .start])
        XCTAssertEqual(run("ropt-down@0 ropt-up@120 ropt-down@3000 ropt-up@3100"), [.arm, .start, .stop])
    }

    func testSlowPressIsNotATap() {
        XCTAssertEqual(run("ropt-down@0 ropt-up@450"), [.arm])
        XCTAssertEqual(run("ropt-down@0 ropt-up@400"), [.arm, .start])
    }

    func testOptionAsAModifierNeverTriggers() {
        XCTAssertEqual(run("ropt-down@0 key:0@60 ropt-up@120"), [.arm])                         // ⌥A
        XCTAssertEqual(run("ropt-down@0 shift-down@30 key:9@60 shift-up@80 ropt-up@100"), [.arm]) // ⌥⇧V
        XCTAssertEqual(run("shift-down@0 ropt-down@20 ropt-up@90 shift-up@120"), [])            // ⇧ held first
        XCTAssertEqual(run("cmd-down@0 ropt-down@20 ropt-up@90 cmd-up@120"), [])
        XCTAssertEqual(run("ropt-down@0 click@50 ropt-up@100"), [.arm])                         // ⌥-click
    }

    func testLeftOptionDoesNothing() {
        XCTAssertEqual(run("lopt-down@0 lopt-up@100"), [])
        XCTAssertEqual(run("lopt-down@0 ropt-down@10 ropt-up@80 lopt-up@90"), [])              // both ⌥ held
    }

    func testEscapeCancels() {
        XCTAssertEqual(run("ropt-down@0 ropt-up@100 esc@900"), [.arm, .start, .cancel])
        XCTAssertEqual(run("esc@100"), [])                                                      // not dictating
        // after a cancel the next tap starts again
        XCTAssertEqual(run("ropt-down@0 ropt-up@100 esc@900 ropt-down@2000 ropt-up@2100"), [.arm, .start, .cancel, .arm, .start])
    }

    func testTypingWhileDictatingDoesNotStop() {
        XCTAssertEqual(run("ropt-down@0 ropt-up@100 key:4@500 click@700 ropt-down@900 ropt-up@1000"), [.arm, .start, .stop])
    }

    func testResetFromOutside() {
        var t = DictationTrigger(key: .rightOption, mode: .tap)
        XCTAssertEqual(t.run("ropt-down@0 ropt-up@100"), [.arm, .start])
        t.reset(active: false)                       // the app ended it (time limit, the island's button)
        XCTAssertEqual(t.run("ropt-down@2000 ropt-up@2100"), [.arm, .start])
    }

    func testFnKey() {
        XCTAssertEqual(run("fn-down@0 fn-up@100", key: .fn), [.arm, .start])
        XCTAssertEqual(run("ropt-down@0 ropt-up@100", key: .fn), [])
        XCTAssertEqual(run("fn-down@0 key:123@50 fn-up@100", key: .fn), [.arm])                 // Fn-← (Home)
        XCTAssertEqual(run("ropt-down@0 fn-down@10 fn-up@80 ropt-up@90", key: .fn), [])        // ⌥ held: not alone
    }

    // MARK: the default: Fn, auto

    func testDefaultIsFnAuto() {
        XCTAssertEqual(DictationTrigger().key, .fn)
        XCTAssertEqual(DictationTrigger().mode, .auto)
        XCTAssertEqual(DictationTrigger.Key.modifiers.first, .fn)              // Fn first in every picker
        XCTAssertEqual(DictationTrigger.Mode.allCases.first, .auto)
        XCTAssertEqual(DictationTrigger.Key(rawValue: "either_option"), .eitherOption)
        XCTAssertEqual(DictationTrigger.Key(rawValue: "right_option"), .rightOption)   // an explicit choice stays
    }

    // MARK: auto mode (tap = hands-free, hold = push-to-talk)

    private func auto(_ script: String, key: DictationTrigger.Key = .fn) -> [DictationTrigger.Output] {
        run(script, key: key, mode: .auto)
    }

    func testAutoTapIsHandsFree() {
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0"), [.arm])
        XCTAssertEqual(t.deadline, 0.5)                                     // asks for a tick at the hold threshold
        XCTAssertEqual(t.run("fn-up@120"), [.start])
        XCTAssertTrue(t.active)
        XCTAssertFalse(t.pushToTalk)
        XCTAssertNil(t.deadline)                                            // no hold while hands-free
        XCTAssertEqual(t.run("key:4@500 click@700"), [])                    // typing / clicking doesn't stop it
        XCTAssertEqual(t.run("fn-down@3000 fn-up@3100"), [.stop])
        XCTAssertFalse(t.active)
    }

    func testAutoHoldIsPushToTalk() {
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 tick@500"), [.arm, .start])
        XCTAssertTrue(t.pushToTalk)
        XCTAssertEqual(t.run("fn-up@2500"), [.stop])
        XCTAssertFalse(t.pushToTalk)
        // the next short tap is hands-free again
        XCTAssertEqual(t.run("fn-down@4000 fn-up@4100"), [.arm, .start])
        XCTAssertFalse(t.pushToTalk)
    }

    func testAutoBoundary() {
        XCTAssertEqual(auto("fn-down@0 tick@499 fn-up@499"), [.arm, .start])          // under 500 ms: a tap
        XCTAssertEqual(auto("fn-down@0 tick@500 fn-up@510"), [.arm, .start, .stop])   // at 500 ms: push-to-talk
        XCTAssertEqual(auto("fn-down@0 fn-up@650"), [.arm])                           // long, no tick delivered: nothing
    }

    /// `armedDown`: the app opens the mic on `.arm` and closes it once the press can no longer start a dictation.
    func testArmedDownSaysWhenThePressCanStillStart() {
        func states(_ script: String, mode: DictationTrigger.Mode = .auto) -> [Bool] {
            var t = DictationTrigger(key: .fn, mode: mode)
            return DictationTrigger.parse(script).map { e in _ = t.handle(e); return t.armedDown }
        }
        XCTAssertEqual(states("fn-down@0 fn-up@100"), [true, false])                 // a tap: started at the key-up
        XCTAssertEqual(states("fn-down@0 tick@500 fn-up@900"), [true, false, false])  // held: started at the tick
        XCTAssertEqual(states("fn-down@0 key:123@50 fn-up@100"), [true, false, false]) // Fn-←: the mic closes at once
        XCTAssertEqual(states("fn-down@0 click@40 fn-up@90"), [true, false, false])
        XCTAssertEqual(states("fn-down@0 fn-up@650"), [true, false])                  // too long, no tick: closes
        XCTAssertEqual(states("cmd-down@0 fn-down@10 fn-up@60 cmd-up@90"), [false, false, false, false])  // never armed
        XCTAssertEqual(states("fn-down@0 fn-up@100 fn-down@1000 fn-up@1100"), [true, false, false, false]) // the stop press isn't an arm
        XCTAssertEqual(states("fn-down@0 tick@250 fn-up@400", mode: .hold), [true, false, false])
        XCTAssertEqual(states("fn-down@0 fn-up@100", mode: .hold), [true, false])     // let go before 250 ms
    }

    func testAutoStopsHandsFreeWithALongPressToo() {
        XCTAssertEqual(auto("fn-down@0 fn-up@100 fn-down@2000 fn-up@2900"), [.arm, .start, .stop])
    }

    func testAutoIgnoresShortcutsAndCancels() {
        XCTAssertEqual(auto("fn-down@0 key:123@50 fn-up@100"), [.arm])                           // Fn-← (Home)
        XCTAssertEqual(auto("fn-down@0 tick@500 key:123@700 fn-up@800"), [.arm, .start, .cancel])  // joined while held
        XCTAssertEqual(auto("cmd-down@0 fn-down@10 fn-up@60 cmd-up@90"), [])                       // ⌘ held first
        XCTAssertEqual(auto("fn-down@0 fn-up@100 esc@900"), [.arm, .start, .cancel])
        XCTAssertEqual(auto("fn-down@0 tick@500 esc@600 fn-up@900"), [.arm, .start, .cancel])      // release waited out
        // a stop press that turned into a shortcut doesn't stop
        XCTAssertEqual(auto("fn-down@0 fn-up@100 fn-down@1000 key:123@1050 fn-up@1100"), [.arm, .start])
    }

    func testAutoWithRightOption() {
        XCTAssertEqual(auto("ropt-down@0 ropt-up@100", key: .rightOption), [.arm, .start])
        XCTAssertEqual(auto("ropt-down@0 key:0@60 ropt-up@120", key: .rightOption), [.arm])          // ⌥A
    }

    func testResetEndsPushToTalk() {
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 tick@500"), [.arm, .start])
        t.reset(active: false)                       // the app ended it (time limit)
        XCTAssertFalse(t.pushToTalk)
        XCTAssertEqual(t.run("fn-up@900"), [])        // its release is waited out
    }

    // MARK: either ⌥

    func testEitherOptionTapsWithLeftOrRight() {
        XCTAssertEqual(run("lopt-down@0 lopt-up@100", key: .eitherOption), [.arm, .start])
        XCTAssertEqual(run("ropt-down@0 ropt-up@100", key: .eitherOption), [.arm, .start])
        // start with the left one, stop with the right one
        XCTAssertEqual(run("lopt-down@0 lopt-up@100 ropt-down@2000 ropt-up@2100", key: .eitherOption), [.arm, .start, .stop])
    }

    func testEitherOptionStillIgnoresShortcuts() {
        XCTAssertEqual(run("lopt-down@0 key:0@60 lopt-up@120", key: .eitherOption), [.arm])                         // ⌥A
        XCTAssertEqual(run("lopt-down@0 shift-down@30 key:9@60 shift-up@80 lopt-up@100", key: .eitherOption), [.arm]) // ⌥⇧V
        XCTAssertEqual(run("cmd-down@0 lopt-down@20 lopt-up@90 cmd-up@120", key: .eitherOption), [])
        XCTAssertEqual(run("lopt-down@0 click@50 lopt-up@100", key: .eitherOption), [.arm])                          // ⌥-click
        XCTAssertEqual(run("lopt-down@0 fn-down@20 fn-up@40 lopt-up@90", key: .eitherOption), [.arm])
    }

    func testEitherOptionBothSidesAtOnceIsNotATap() {
        XCTAssertEqual(run("lopt-down@0 ropt-down@10 ropt-up@80 lopt-up@90", key: .eitherOption), [.arm])
        XCTAssertEqual(run("ropt-down@0 lopt-down@10 ropt-up@80 lopt-up@90", key: .eitherOption), [.arm])
        // and the next clean tap works again
        XCTAssertEqual(run("lopt-down@0 ropt-down@10 ropt-up@80 lopt-up@90 lopt-down@500 lopt-up@600", key: .eitherOption),
                       [.arm, .arm, .start])
    }

    func testEitherOptionHold() {
        XCTAssertEqual(run("lopt-down@0 tick@260 lopt-up@1000", key: .eitherOption, mode: .hold), [.arm, .start, .stop])
        XCTAssertEqual(run("lopt-down@0 tick@260 ropt-down@500 ropt-up@550 lopt-up@1000", key: .eitherOption, mode: .hold),
                       [.arm, .start, .cancel])
    }

    /// Issue #39: a remote-control app (UU Remote and the like) posts ⌥ with only the device-independent bit.
    func testOptionPostedByARemoteControlApp() {
        XCTAssertEqual(run("propt-down@0 propt-up@100", key: .rightOption), [.arm, .start])
        XCTAssertEqual(run("propt-down@0 propt-up@100 propt-down@2000 propt-up@2100", key: .rightOption), [.arm, .start, .stop])
        XCTAssertEqual(run("plopt-down@0 plopt-up@100", key: .eitherOption), [.arm, .start])
        XCTAssertEqual(run("propt-down@0 key:0@60 propt-up@120", key: .rightOption), [.arm])             // ⌥A stays a shortcut
        XCTAssertEqual(run("propt-down@0 tick@260 propt-up@1000", key: .rightOption, mode: .hold), [.arm, .start, .stop])
        // a real keyboard's left ⌥ (its side bit set) still isn't the right one
        XCTAssertEqual(run("lopt-down@0 lopt-up@100", key: .rightOption), [])
    }

    func testRightOptionStillIgnoresLeft() {
        XCTAssertEqual(run("lopt-down@0 lopt-up@100", key: .rightOption), [])
        XCTAssertEqual(run("lopt-down@0 lopt-up@100", key: .fn), [])
    }

    // MARK: hold mode

    func testHoldStartsAfterThresholdAndReleaseStops() {
        var t = DictationTrigger(key: .rightOption, mode: .hold)
        XCTAssertEqual(t.run("ropt-down@0"), [.arm])
        XCTAssertEqual(t.deadline, 0.25)
        XCTAssertEqual(t.run("tick@250"), [.start])
        XCTAssertNil(t.deadline)
        XCTAssertEqual(t.run("ropt-up@3000"), [.stop])
    }

    func testHoldTooShortDoesNothing() {
        XCTAssertEqual(run("ropt-down@0 tick@100 ropt-up@200", mode: .hold), [.arm])
    }

    func testHoldCancelsWhenAnotherKeyJoins() {
        XCTAssertEqual(run("ropt-down@0 tick@260 key:0@900 ropt-up@1000", mode: .hold), [.arm, .start, .cancel])
        // ⇧ with a key is a shortcut: cancelled; ⇧ alone twice is the style toggle (testDoubleTapShift)
        XCTAssertEqual(run("ropt-down@0 tick@260 shift-down@900 key:0@920 shift-up@950 ropt-up@1000", mode: .hold), [.arm, .start, .cancel])
        XCTAssertEqual(run("ropt-down@0 tick@260 shift-down@900 shift-up@950 ropt-up@1000", mode: .hold), [.arm, .start, .style, .stop])
        // a key before the threshold: a shortcut, never a start
        XCTAssertEqual(run("ropt-down@0 key:0@100 tick@260 ropt-up@400", mode: .hold), [.arm])
    }

    func testHoldStartsOnLateInputWithoutTick() {
        // no tick delivered, but the key was alone for 300 ms when the click came: started, then cancelled by it
        XCTAssertEqual(run("ropt-down@0 click@300 ropt-up@500", mode: .hold), [.arm, .start, .cancel])
    }

    func testHoldEscape() {
        XCTAssertEqual(run("ropt-down@0 tick@260 esc@600 ropt-up@900", mode: .hold), [.arm, .start, .cancel])
    }

    // MARK: double tap = Return (send)

    func testSingleTapStillStartsAtOnce() {
        // nothing waits for a second tap: the first one starts as it always did
        XCTAssertEqual(auto("fn-down@0 fn-up@100"), [.arm, .start])
        XCTAssertEqual(auto("fn-down@0 fn-up@100 fn-down@3000 fn-up@3100"), [.arm, .start, .stop])
    }

    func testDoubleTapWhenIdleCancelsAndSends() {
        // the first tap started a dictation; the second, 120 ms after its release, cancels it and sends
        XCTAssertEqual(auto("fn-down@0 fn-up@90 fn-down@210 fn-up@290"), [.arm, .start, .cancel, .send])
        XCTAssertEqual(run("ropt-down@0 ropt-up@90 ropt-down@200 ropt-up@280"), [.arm, .start, .cancel, .send])  // tap mode
        // too slow for a double tap (the window is 0.65 s): an ordinary stop
        XCTAssertEqual(auto("fn-down@0 fn-up@90 fn-down@760 fn-up@840"), [.arm, .start, .stop])
        // the window is from the first release to the second press
        XCTAssertEqual(auto("fn-down@0 fn-up@90 fn-down@730 fn-up@810"), [.arm, .start, .cancel, .send])
        // the audit's slow double tap (320 ms between the release and the next press) is one now
        XCTAssertEqual(auto("fn-down@0 fn-up@120 fn-down@440 fn-up@560"), [.arm, .start, .cancel, .send])
        // a triple tap: the third starts afresh
        XCTAssertEqual(auto("fn-down@0 fn-up@90 fn-down@200 fn-up@280 fn-down@1500 fn-up@1600"),
                       [.arm, .start, .cancel, .send, .arm, .start])
    }

    func testDoubleTapWhileDictatingStopsThenSends() {
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@100"), [.arm, .start])
        // dictating… the first tap stops (the paste starts at once), the second sends — no mic for it
        XCTAssertEqual(t.run("fn-down@5000 fn-up@5080"), [.stop])
        XCTAssertEqual(t.run("fn-down@5200"), [])
        XCTAssertEqual(t.run("fn-up@5270"), [.send])
        XCTAssertFalse(t.active)
        // a stop press can be long (auto mode): the next quick tap still sends
        XCTAssertEqual(auto("fn-down@0 fn-up@100 fn-down@3000 fn-up@3500 fn-down@3600 fn-up@3680"), [.arm, .start, .stop, .send])
    }

    func testPushToTalkThenDoubleTapSends() {
        // hold to talk, let go (stop), double-tap at once: the first tap does nothing by itself, the second sends
        XCTAssertEqual(auto("fn-down@0 tick@500 fn-up@2500 fn-down@2700 fn-up@2780"), [.arm, .start, .stop])
        XCTAssertEqual(auto("fn-down@0 tick@500 fn-up@2500 fn-down@2700 fn-up@2780 fn-down@2900 fn-up@2980"),
                       [.arm, .start, .stop, .send])
        // the same in hold mode
        XCTAssertEqual(run("ropt-down@0 tick@250 ropt-up@2000 ropt-down@2150 ropt-up@2220 ropt-down@2350 ropt-up@2420", mode: .hold),
                       [.arm, .start, .stop, .send])
        // a tap long after the release is an ordinary start
        XCTAssertEqual(auto("fn-down@0 tick@500 fn-up@2500 fn-down@4000 fn-up@4080"), [.arm, .start, .stop, .arm, .start])
    }

    func testHoldModeDoubleTapSends() {
        // taps start nothing in hold mode; two of them press Return
        XCTAssertEqual(run("ropt-down@0 ropt-up@100 ropt-down@250 ropt-up@330", mode: .hold), [.arm, .send])
        XCTAssertEqual(run("ropt-down@0 ropt-up@100 ropt-down@800 ropt-up@880", mode: .hold), [.arm, .arm])
        // holding the second press is push-to-talk as usual
        XCTAssertEqual(run("ropt-down@0 ropt-up@100 ropt-down@250 tick@500 ropt-up@2000", mode: .hold), [.arm, .start, .stop])
    }

    func testSecondPressHeldIsPushToTalk() {
        // after a stop, a press held past the threshold isn't a tap: it starts push-to-talk
        XCTAssertEqual(auto("fn-down@0 fn-up@100 fn-down@3000 fn-up@3080 fn-down@3200 tick@3710 fn-up@5000"),
                       [.arm, .start, .stop, .start, .stop])
        // and while dictating, a long second press stops (no send)
        XCTAssertEqual(auto("fn-down@0 fn-up@90 fn-down@200 fn-up@800"), [.arm, .start, .stop])
    }

    func testFnWithAnotherKeyIsNeverADoubleTap() {
        // Fn-← between two taps: the second tap is an ordinary one
        XCTAssertEqual(auto("fn-down@0 fn-up@90 key:123@150 fn-down@200 fn-up@280"), [.arm, .start, .stop])
        // the second press joined by a key (Fn-←): no send, the dictation goes on
        XCTAssertEqual(auto("fn-down@0 fn-up@90 fn-down@200 key:123@230 fn-up@280"), [.arm, .start])
        // ⌘ held for the second press: not alone
        XCTAssertEqual(auto("fn-down@0 fn-up@90 cmd-down@150 fn-down@200 fn-up@280 cmd-up@300"), [.arm, .start])
        // a click in between
        XCTAssertEqual(auto("fn-down@0 fn-up@90 click@150 fn-down@200 fn-up@280"), [.arm, .start, .stop])
    }

    func testEscapeBetweenTapsIsNotADoubleTap() {
        XCTAssertEqual(auto("fn-down@0 fn-up@90 esc@150 fn-down@200 fn-up@280"), [.arm, .start, .cancel, .arm, .start])
    }

    func testDoubleTapOff() {
        var t = DictationTrigger()
        t.doubleTap = false
        XCTAssertEqual(t.run("fn-down@0 fn-up@90 fn-down@210 fn-up@290"), [.arm, .start, .stop])
        var h = DictationTrigger(key: .rightOption, mode: .hold)
        h.doubleTap = false
        XCTAssertEqual(h.run("ropt-down@0 ropt-up@100 ropt-down@250 ropt-up@330"), [.arm, .arm])
    }

    func testResetForgetsTheFirstTap() {
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@90"), [.arm, .start])
        t.reset(active: false)               // the app ended it itself
        XCTAssertEqual(t.run("fn-down@200 fn-up@280"), [.arm, .start])
    }

    func testRefusedStartKeepsTheDoubleTap() {
        // the app couldn't start (a recording has the mic, the mic failed): the second tap still sends — Return needs
        // no mic (dict031)
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@90"), [.arm, .start])
        t.reset(active: false, keepTap: true)
        XCTAssertFalse(t.active)
        XCTAssertEqual(t.run("fn-down@200 fn-up@280"), [.send])
    }

    func testDoubleTapWindowIsTheSendWindow() {
        XCTAssertEqual(DictationTrigger.sendWindow, 0.65)
        XCTAssertEqual(DictationTrigger().doubleTapWindow, 0.65)
        // dogfood 1.1.0: stop, then the second tap 0.64 s after the stop tap's release — a send, not a new take
        var d = DictationTrigger()
        XCTAssertEqual(d.run("fn-down@0 fn-up@90 fn-down@3000 fn-up@3090"), [.arm, .start, .stop])
        d.pending = true
        XCTAssertEqual(d.run("fn-down@3730 fn-up@3800"), [.send])
        var t = DictationTrigger()
        t.doubleTapWindow = 0.3
        XCTAssertEqual(t.run("fn-down@0 fn-up@90 fn-down@420 fn-up@500"), [.arm, .start, .stop])
    }

    // MARK: pending (the last take is still being transcribed, polished or pasted)

    func testTapWhilePendingStartsTheNextTake() {
        // dogfood: stop, then a tap 800 ms later (past the double-tap window) to say the next thought - it starts a
        // new take at once (the app pastes in order), instead of being swallowed while the last one is still typed
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@80"), [.arm, .start])
        XCTAssertEqual(t.run("fn-down@10000 fn-up@10070"), [.stop])
        t.pending = true                                                    // the app: transcribing
        XCTAssertEqual(t.run("fn-down@10870"), [.arm])                      // the mic opens on the key-down as usual
        XCTAssertTrue(t.armedDown)
        XCTAssertEqual(t.run("fn-up@10950"), [.start])
        XCTAssertTrue(t.active)
        // held instead: push-to-talk, also while pending
        var h = DictationTrigger()
        h.pending = true
        XCTAssertEqual(h.run("fn-down@0 tick@510 fn-up@2000"), [.arm, .start, .stop])
        // tap mode too
        var m = DictationTrigger(key: .rightOption, mode: .tap)
        m.pending = true
        XCTAssertEqual(m.run("ropt-down@0 ropt-up@90"), [.arm, .start])
    }

    func testDoubleTapAfterStopStillSendsWhilePending() {
        // the stop tap, then a tap within the window: the double tap's second one - Return once the paste is in
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@90 fn-down@42500 fn-up@42580"), [.arm, .start, .stop])
        t.pending = true
        XCTAssertEqual(t.run("fn-down@42900 fn-up@42980"), [.send])
        XCTAssertFalse(t.active)
        // two quick taps while pending, outside the stop's window: a take starts and the second tap cancels it and
        // sends (the app queues Return after the paste)
        var s = DictationTrigger()
        XCTAssertEqual(s.run("fn-down@0 fn-up@90 fn-down@42500 fn-up@42580"), [.arm, .start, .stop])
        s.pending = true
        XCTAssertEqual(s.run("fn-down@43300 fn-up@43380 fn-down@43500 fn-up@43580"), [.arm, .start, .cancel, .send])
        XCTAssertFalse(s.active)
    }

    func testThirdTapOfADoubleTapIsABounce() {
        // dict019: the double tap's second press, then a third 120 ms later - the third never starts a take
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@90 fn-down@42500 fn-up@42580"), [.arm, .start, .stop])
        XCTAssertEqual(t.run("fn-down@42900 fn-up@42980"), [.send])
        XCTAssertEqual(t.run("fn-down@43100 fn-up@43180"), [])
        XCTAssertFalse(t.active)
        // idle: tap, tap (send), tap -> nothing; a tap once the window has passed starts as usual
        var i = DictationTrigger()
        XCTAssertEqual(i.run("fn-down@0 fn-up@80 fn-down@200 fn-up@280 fn-down@400 fn-up@480"), [.arm, .start, .cancel, .send])
        XCTAssertEqual(i.run("fn-down@2000 fn-up@2080"), [.arm, .start])
    }

    func testEscCancelsTheTakeOnItsWay() {
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@90 fn-down@5000 fn-up@5080"), [.arm, .start, .stop])
        XCTAssertEqual(t.run("esc@5200"), [])                               // nothing on its way: Esc is the app's
        t.pending = true
        XCTAssertEqual(t.run("esc@5300"), [.cancel])
        XCTAssertFalse(t.active)
        // a dictation listening: Esc cancels that one, as before
        var l = DictationTrigger()
        l.pending = true
        XCTAssertEqual(l.run("fn-down@0 fn-up@90 esc@900"), [.arm, .start, .cancel])
    }

    func testTapRightAfterAnAutomaticEndDoesNothing() {
        // the 5-minute limit ended the take; the user's "stop" tap a moment later must not start a new one
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@90"), [.arm, .start])
        t.endedByItself(at: 300)
        XCTAssertFalse(t.active)
        XCTAssertEqual(t.run("fn-down@301000 fn-up@301080"), [])
        XCTAssertFalse(t.active)
        // the next tap is a new take
        XCTAssertEqual(t.run("fn-down@302000 fn-up@302080"), [.arm, .start])
        // the late stop 3.5 s after the end, while the island still says the take ended, is a stop too (v0.9
        // dogfood: with a 2 s grace it started a new take under that line)
        var e = DictationTrigger()
        _ = e.run("fn-down@0 fn-up@90")
        e.endedByItself(at: 300)
        XCTAssertEqual(DictationTrigger.limitGrace, 4)
        XCTAssertEqual(e.run("fn-down@303500 fn-up@303580"), [])
        // after the grace a tap starts again
        var g = DictationTrigger()
        _ = g.run("fn-down@0 fn-up@90")
        g.endedByItself(at: 300)
        XCTAssertEqual(g.run("fn-down@304500 fn-up@304580"), [.arm, .start])
        // a quick double tap right after the end still sends
        var d = DictationTrigger()
        _ = d.run("fn-down@0 fn-up@90")
        d.endedByItself(at: 300)
        XCTAssertEqual(d.run("fn-down@300500 fn-up@300580 fn-down@300700 fn-up@300780"), [.send])
    }

    /// Fn+← (Home) within the first second is a shortcut: no "Cancelled" line; Esc, or later, still says it.
    func testAKeyJoiningRightAwayIsAShortcut() {
        XCTAssertTrue(DictationTrigger.joinedEarly(esc: false, listening: true, elapsed: 0.4, finalPieces: 0))
        XCTAssertFalse(DictationTrigger.joinedEarly(esc: true, listening: true, elapsed: 0.4, finalPieces: 0))
        XCTAssertFalse(DictationTrigger.joinedEarly(esc: false, listening: true, elapsed: 1.5, finalPieces: 0))
        XCTAssertFalse(DictationTrigger.joinedEarly(esc: false, listening: true, elapsed: 0.8, finalPieces: 1))
        XCTAssertFalse(DictationTrigger.joinedEarly(esc: false, listening: false, elapsed: 0.2, finalPieces: 0))
    }

    func testMissesSayWhatTheModeWants() {
        var h = DictationTrigger(key: .fn, mode: .hold)
        XCTAssertEqual(h.run("fn-down@0 fn-up@90"), [.arm])
        XCTAssertEqual(h.miss, .tappedInHoldMode)
        XCTAssertEqual(h.run("fn-down@2000 tick@2250 fn-up@4000"), [.arm, .start, .stop])
        XCTAssertNil(h.miss)
        var t = DictationTrigger(key: .rightOption, mode: .tap)
        XCTAssertEqual(t.run("ropt-down@0 ropt-up@900"), [.arm])
        XCTAssertEqual(t.miss, .heldInTapMode)
        XCTAssertEqual(t.run("ropt-down@2000 ropt-up@2080"), [.arm, .start])
        XCTAssertNil(t.miss)
        // the founder (2026-10-30): said while the key is still down, once the press is past a tap — and once per press
        var held = DictationTrigger(key: .rightOption, mode: .tap)
        _ = held.run("ropt-down@0")
        XCTAssertEqual(held.deadline ?? 0, 0.4, accuracy: 0.001)
        _ = held.run("tick@450")
        XCTAssertEqual(held.takeMiss(), .heldInTapMode)
        XCTAssertNil(held.deadline)
        XCTAssertEqual(held.run("ropt-up@1500"), [])
        XCTAssertNil(held.miss)
        // auto mode uses both: never a miss
        var a = DictationTrigger()
        _ = a.run("fn-down@0 fn-up@90 fn-down@900 fn-up@990")
        XCTAssertNil(a.miss)
    }

    /// review: the miss stayed set until the next dictation-key press, so every other key and click re-reported it
    func testAMissIsReportedOnce() {
        var h = DictationTrigger(key: .fn, mode: .hold)
        _ = h.run("fn-down@0 fn-up@90")
        XCTAssertEqual(h.takeMiss(), .tappedInHoldMode)
        XCTAssertNil(h.takeMiss())
        // the keys and the click that follow don't bring it back
        _ = h.run("key:0@500 click@700")
        XCTAssertNil(h.takeMiss())
        XCTAssertNil(h.miss)
    }

    func testNearMissDoubleTapIsAQuickStop() {
        // the second press 700 ms after the first release: outside the window, so the first tap's dictation stops —
        // but it was a near miss, and the app sends instead of "nothing heard" when nothing was
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 fn-up@120 fn-down@820 fn-up@940"), [.arm, .start, .stop])
        XCTAssertTrue(t.quickStop)
        // a real stop seconds later is not
        var s = DictationTrigger()
        XCTAssertEqual(s.run("fn-down@0 fn-up@120 fn-down@3000 fn-up@3080"), [.arm, .start, .stop])
        XCTAssertFalse(s.quickStop)
        // nor one with a key between, nor a long stop press, nor with double tap off
        var k = DictationTrigger()
        XCTAssertEqual(k.run("fn-down@0 fn-up@120 key:4@300 fn-down@820 fn-up@940"), [.arm, .start, .stop])
        XCTAssertFalse(k.quickStop)
        var l = DictationTrigger()
        XCTAssertEqual(l.run("fn-down@0 fn-up@120 fn-down@820 fn-up@1600"), [.arm, .start, .stop])
        XCTAssertFalse(l.quickStop)
        var o = DictationTrigger()
        o.doubleTap = false
        XCTAssertEqual(o.run("fn-down@0 fn-up@120 fn-down@820 fn-up@940"), [.arm, .start, .stop])
        XCTAssertFalse(o.quickStop)
        // tap mode the same
        var m = DictationTrigger(key: .rightOption, mode: .tap)
        XCTAssertEqual(m.run("ropt-down@0 ropt-up@100 ropt-down@830 ropt-up@920"), [.arm, .start, .stop])
        XCTAssertTrue(m.quickStop)
    }

    // MARK: the physical event stream

    func testRepeatedKeyDownIsOnePress() {
        // the same Fn change reported twice (two listeners overlapping, a repeat): one press, its hold time unchanged
        XCTAssertEqual(auto("fn-down@0 fn-down@40 fn-up@90"), [.arm, .start])
        XCTAssertEqual(auto("fn-down@0 fn-down@200 tick@500 fn-up@2000"), [.arm, .start, .stop])
        // a repeat on the double tap's second press keeps it the second tap
        XCTAssertEqual(auto("fn-down@0 fn-up@90 fn-down@200 fn-down@230 fn-up@280"), [.arm, .start, .cancel, .send])
        // a release reported twice: the second one does nothing
        XCTAssertEqual(auto("fn-down@0 fn-up@90 fn-up@100"), [.arm, .start])
    }

    func testEventTimeUsesTheEventsOwnClock() {
        let now = 3_516_593.68
        // Apple Silicon: mach ticks (125/3 ns each); an event 120 ms ago
        let ticks = UInt64((now - 0.12) * 1e9 * 3 / 125)
        XCTAssertEqual(DictationTrigger.eventTime(raw: ticks, now: now, ticksToNs: 125.0 / 3), now - 0.12, accuracy: 0.001)
        // nanoseconds (Intel, or a fixed CoreGraphics)
        let ns = UInt64((now - 0.3) * 1e9)
        XCTAssertEqual(DictationTrigger.eventTime(raw: ns, now: now, ticksToNs: 125.0 / 3), now - 0.3, accuracy: 0.001)
        XCTAssertEqual(DictationTrigger.eventTime(raw: ns, now: now, ticksToNs: 1), now - 0.3, accuracy: 0.001)
        // a synthetic event (0), or one that makes no sense: the time it reached us
        XCTAssertEqual(DictationTrigger.eventTime(raw: 0, now: now, ticksToNs: 125.0 / 3), now)
        XCTAssertEqual(DictationTrigger.eventTime(raw: UInt64((now + 5) * 1e9), now: now, ticksToNs: 1), now)
        XCTAssertEqual(DictationTrigger.eventTime(seconds: now - 0.2, now: now), now - 0.2)
        XCTAssertEqual(DictationTrigger.eventTime(seconds: 12, now: now), now)
        // a double tap whose second press was handled 400 ms late still reads as one with the events' own times
        var t = DictationTrigger()
        _ = t.handle(.flags(keyCode: 63, flags: 0x80_0000, time: 0))
        _ = t.handle(.flags(keyCode: 63, flags: 0, time: 0.09))
        _ = t.handle(.flags(keyCode: 63, flags: 0x80_0000, time: 0.25))     // stamped 0.25 (the event), not 0.65 (handled)
        XCTAssertEqual(t.handle(.flags(keyCode: 63, flags: 0, time: 0.33)), [.cancel, .send])
    }

    func testGlobeKeyDownIsPartOfTheFnPress() {
        // some keyboards send a keyDown (179) with the Globe key: not a shortcut, not "another key between the taps"
        XCTAssertEqual(auto("fn-down@0 key:179@10 fn-up@90"), [.arm, .start])
        XCTAssertEqual(auto("fn-down@0 fn-up@90 key:179@100 fn-down@200 key:179@210 fn-up@280"), [.arm, .start, .cancel, .send])
        // with an ⌥ key it is just another key
        XCTAssertEqual(run("ropt-down@0 key:179@10 ropt-up@90"), [.arm])
    }

    // MARK: the style toggle (dictation-styles.md §3.2): ⇧ during a take, the island

    func testShiftAloneTogglesTheStyle() {
        // hands-free (auto tap): ⇧ tapped twice while talking → two toggles; the dictation goes on and stops normally
        XCTAssertEqual(auto("fn-down@0 fn-up@90 shift-down@1000 shift-up@1080 shift-down@2000 shift-up@2060 fn-down@3000 fn-up@3080"),
                       [.arm, .start, .style, .style, .stop])
        // the right ⇧ too
        XCTAssertEqual(auto("fn-down@0 fn-up@90 rshift-down@1000 rshift-up@1080"), [.arm, .start, .style])
        // tap mode, right ⌥
        XCTAssertEqual(run("ropt-down@0 ropt-up@100 shift-down@500 shift-up@560 ropt-down@900 ropt-up@1000"), [.arm, .start, .style, .stop])
    }

    func testCommandAloneTogglesTranslation() {
        // hands-free: ⌘ tapped while talking → translate; either ⌘; the dictation goes on and stops normally
        XCTAssertEqual(auto("fn-down@0 fn-up@90 cmd-down@1000 cmd-up@1080 fn-down@3000 fn-up@3080"), [.arm, .start, .translate, .stop])
        XCTAssertEqual(auto("fn-down@0 fn-up@90 rcmd-down@1000 rcmd-up@1080"), [.arm, .start, .translate])
        // ⇧ and ⌘ each their own toggle, in any order
        XCTAssertEqual(auto("fn-down@0 fn-up@90 shift-down@500 shift-up@560 cmd-down@800 cmd-up@860"), [.arm, .start, .style, .translate])
        // a resting thumb (held past a second) is no toggle; ⌘V is a shortcut, not a toggle; ⇧⌘ is a chord, neither
        XCTAssertEqual(auto("fn-down@0 fn-up@90 cmd-down@1000 cmd-up@2200"), [.arm, .start])
        XCTAssertEqual(auto("fn-down@0 fn-up@90 cmd-down@1000 key:9@1040 cmd-up@1080"), [.arm, .start])
        XCTAssertEqual(auto("fn-down@0 fn-up@90 shift-down@1000 cmd-down@1020 cmd-up@1060 shift-up@1080"), [.arm, .start])
        // not dictating: ⌘ is any other modifier (Fn+⌘ is a shortcut: no start)
        XCTAssertEqual(auto("cmd-down@0 cmd-up@60"), [])
        XCTAssertEqual(auto("fn-down@0 cmd-down@20 cmd-up@60 fn-up@90"), [.arm])
        // the island's left half
        XCTAssertEqual(auto("fn-down@0 fn-up@90 island-translate@500 island@700"), [.arm, .start, .translate, .style])
    }

    func testCommandInPushToTalkTogglesWithoutCancelling() {
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 tick@500"), [.arm, .start])
        XCTAssertEqual(t.run("cmd-down@800 cmd-up@870"), [.translate])
        XCTAssertTrue(t.active)
        XCTAssertEqual(t.run("fn-up@2000"), [.stop])
        // ⌘ with a key while held: a shortcut — push-to-talk is cancelled, as before
        XCTAssertEqual(run("ropt-down@0 tick@260 cmd-down@600 key:9@640 cmd-up@660 ropt-up@1500", mode: .hold), [.arm, .start, .cancel])
    }

    func testShiftInPushToTalkTogglesWithoutCancelling() {
        // auto held past 300 ms: push-to-talk; a lone ⇧ while held is the toggle, and letting go still stops
        var t = DictationTrigger()
        XCTAssertEqual(t.run("fn-down@0 tick@500"), [.arm, .start])
        XCTAssertTrue(t.pushToTalk)
        XCTAssertEqual(t.run("shift-down@800 shift-up@870"), [.style])
        XCTAssertTrue(t.active)
        XCTAssertEqual(t.run("fn-up@2000"), [.stop])
        // hold mode the same
        XCTAssertEqual(run("ropt-down@0 tick@260 shift-down@600 shift-up@650 ropt-up@1500", mode: .hold), [.arm, .start, .style, .stop])
    }

    func testShiftWithAnotherKeyIsNoToggle() {
        // ⇧A (a capital) while hands-free: no toggle, nothing cancelled
        XCTAssertEqual(auto("fn-down@0 fn-up@90 shift-down@1000 key:0@1050 shift-up@1100"), [.arm, .start])
        // ⇧ with a click
        XCTAssertEqual(auto("fn-down@0 fn-up@90 shift-down@1000 click@1050 shift-up@1100"), [.arm, .start])
        // push-to-talk: ⇧ + a key is a shortcut → cancelled, as before
        XCTAssertEqual(auto("fn-down@0 tick@500 shift-down@800 key:0@820 shift-up@870 fn-up@2000"), [.arm, .start, .cancel])
        // ⇧ held for a long time (a resting finger) is no toggle
        XCTAssertEqual(auto("fn-down@0 fn-up@90 shift-down@1000 shift-up@2500"), [.arm, .start])
        // not dictating: ⇧ is just a key
        XCTAssertEqual(auto("shift-down@0 shift-up@60"), [])
    }

    func testFnShiftIsAShortcutNotAStart() {
        // ⇧ with the start press is a modifier like any other: no take starts (Fn+⇧ no longer starts in Structured)
        XCTAssertFalse(auto("shift-down@0 fn-down@20 fn-up@110 shift-up@150").contains(.start))
        XCTAssertFalse(auto("fn-down@0 shift-down@50 shift-up@120 tick@500 fn-up@900").contains(.start))
        // Fn+⇧+← (select to the line start) is a shortcut, not a start
        XCTAssertFalse(auto("fn-down@0 shift-down@30 key:123@60 shift-up@90 fn-up@120").contains(.start))
        // with an ⌥ key ⇧ stays a modifier: ⌥⇧V and Blurt's ⌥⇧ shortcuts never start anything
        XCTAssertEqual(run("shift-down@0 ropt-down@20 ropt-up@90 shift-up@120"), [])
        XCTAssertEqual(auto("shift-down@0 lopt-down@20 lopt-up@90 shift-up@120", key: .eitherOption), [])
        // a plain start still starts
        XCTAssertEqual(auto("fn-down@0 fn-up@90"), [.arm, .start])
        // while dictating, ⇧ + Fn is neither a stop nor a toggle (a press that turned into a shortcut)
        XCTAssertEqual(auto("fn-down@0 fn-up@90 shift-down@1000 fn-down@1050 fn-up@1120 shift-up@1200"), [.arm, .start])
    }

    func testIslandClickTogglesAndNeverCancels() {
        // push-to-talk: a click elsewhere cancels it, a click on the island is the style chip
        XCTAssertEqual(auto("fn-down@0 tick@500 island@800 fn-up@2000"), [.arm, .start, .style, .stop])
        XCTAssertEqual(auto("fn-down@0 tick@500 click@800 fn-up@2000"), [.arm, .start, .cancel])
        XCTAssertEqual(auto("fn-down@0 fn-up@90 island@500 island@900"), [.arm, .start, .style, .style])
        // not dictating: nothing
        XCTAssertEqual(auto("island@100"), [])
    }

    func testParseFlags() {
        let e = DictationTrigger.parse("ropt-down@0 shift-down@10 ropt-up@20")
        XCTAssertEqual(e, [.flags(keyCode: 61, flags: 0x80040, time: 0), .flags(keyCode: 56, flags: 0xA0040, time: 0.01),
                           .flags(keyCode: 61, flags: 0x20000, time: 0.02)])
    }

    // MARK: modifier tap modes (structured / translate): single, double

    /// a trigger with the default key/mode but modifier tap modes overridden
    private func modTap(_ script: String, shift: DictationTrigger.ModifierTap = .single, command: DictationTrigger.ModifierTap = .single)
        -> [DictationTrigger.Output] {
        var t = DictationTrigger()
        t.modifierTapShift = shift
        t.modifierTapCommand = command
        return t.run(script)
    }

    func testSingleModeFiresOnOneTapForBothKeys() {
        // the setting back on "single": one ⇧ / ⌘ let go while dictating toggles at once
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 shift-down@1000 shift-up@1080"), [.arm, .start, .style])
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 cmd-down@1000 cmd-up@1080"), [.arm, .start, .translate])
        // a hold of either key is still not a toggle (a finger resting on it)
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 shift-down@1000 shift-up@2200"), [.arm, .start])
    }

    func testDoubleTapCommand() {
        // a single ⌘ tap does nothing; two quick taps toggle
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 cmd-down@1000 cmd-up@1080", command: .double), [.arm, .start])
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 cmd-down@1000 cmd-up@1080 cmd-down@1200 cmd-up@1280", command: .double),
                       [.arm, .start, .translate])
        // too slow: two single taps, no toggle
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 cmd-down@1000 cmd-up@1080 cmd-down@1500 cmd-up@1580", command: .double),
                       [.arm, .start])
        // three quick taps: one toggle, the third tap starts a new pair (no repeat)
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 cmd-down@1000 cmd-up@1080 cmd-down@1200 cmd-up@1280 cmd-down@1400 cmd-up@1480", command: .double),
                       [.arm, .start, .translate])
        // after the toggle, a quick tap in the cooldown does nothing
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 cmd-down@1000 cmd-up@1080 cmd-down@1200 cmd-up@1280 cmd-down@1350 cmd-up@1430", command: .double),
                       [.arm, .start, .translate])
        // ⇧⌘ chord: neither (either order — ⇧ first, or ⌘ first)
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 shift-down@1000 cmd-down@1020 cmd-up@1060 shift-up@1080", command: .double), [.arm, .start])
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 cmd-down@1000 shift-down@1020 shift-up@1060 cmd-up@1080", command: .double), [.arm, .start])
        // not dictating: ⌘ is any other modifier
        XCTAssertEqual(modTap("cmd-down@0 cmd-up@60 cmd-down@100 cmd-up@160", command: .double), [])
    }

    func testDoubleTapShift() {
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 shift-down@1000 shift-up@1080 shift-down@1200 shift-up@1280", shift: .double),
                       [.arm, .start, .style])
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 shift-down@1000 shift-up@1080", shift: .double), [.arm, .start])
        // a capital (⇧A) is still no toggle
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 shift-down@1000 key:0@1050 shift-up@1100", shift: .double), [.arm, .start])
        // ⇧⌘ in either order: neither toggle
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 cmd-down@1000 shift-down@1020 shift-up@1060 cmd-up@1080", shift: .double), [.arm, .start])
        // after a fire, a third tap inside the cooldown does nothing
        XCTAssertEqual(modTap("fn-down@0 fn-up@90 shift-down@1000 shift-up@1080 shift-down@1200 shift-up@1280 shift-down@1350 shift-up@1430",
                              shift: .double), [.arm, .start, .style])
    }

    /// What the app ships with (Dictation reads this): ⇧ and ⌘ both ask on a double tap — same gesture, no confusion
    func testShippedDefaultIsDoubleForBothKeys() {
        XCTAssertEqual(DictationTrigger.shippedModifierTap, .double)
        var t = DictationTrigger()
        t.modifierTapShift = DictationTrigger.shippedModifierTap
        t.modifierTapCommand = DictationTrigger.shippedModifierTap
        XCTAssertEqual(t.run("fn-down@0 fn-up@90"), [.arm, .start])
        XCTAssertEqual(t.run("shift-down@1000 shift-up@1080"), [])          // one ⇧ tap: nothing (the old style toggle is gone)
        XCTAssertEqual(t.run("shift-down@1200 shift-up@1280"), [.style])     // the second one, inside the window
        XCTAssertEqual(t.run("cmd-down@2500 cmd-up@2580"), [])
        XCTAssertEqual(t.run("cmd-down@2620 cmd-up@2700"), [.translate])
    }

    func testModifierTapPerKeyOverride() {
        // ⇧ double, ⌘ single: each key keeps its own mode (the way back for a user who liked one tap)
        var t = DictationTrigger()
        t.modifierTapShift = .double
        t.modifierTapCommand = .single
        XCTAssertEqual(t.run("fn-down@0 fn-up@90"), [.arm, .start])
        XCTAssertEqual(t.run("cmd-down@1000 cmd-up@1080"), [.translate])
        XCTAssertEqual(t.run("shift-down@2000 shift-up@2080"), [])
        XCTAssertEqual(t.run("shift-down@2200 shift-up@2280"), [.style])
    }

    // MARK: dual shortcuts (primary + secondary)

    func testSecondaryKeyOverlapAndNormalization() {
        XCTAssertTrue(DictationTrigger.Key.fn.overlaps(.fn))
        XCTAssertFalse(DictationTrigger.Key.fn.overlaps(.rightOption))
        XCTAssertFalse(DictationTrigger.Key.fn.overlaps(.eitherOption))
        XCTAssertTrue(DictationTrigger.Key.rightOption.overlaps(.eitherOption))
        XCTAssertTrue(DictationTrigger.Key.eitherOption.overlaps(.rightOption))
        XCTAssertEqual(DictationTrigger.Key.secondaryChoices(for: .fn), [.rightOption, .eitherOption, .rightCommand, .rightControl])
        XCTAssertEqual(DictationTrigger.Key.secondaryChoices(for: .rightOption), [.fn, .rightCommand, .rightControl])
        XCTAssertEqual(DictationTrigger.Key.secondaryChoices(for: .eitherOption), [.fn, .rightCommand, .rightControl])
        XCTAssertNil(DictationTrigger.Key.normalizedSecondary(.fn, primary: .fn))
        XCTAssertNil(DictationTrigger.Key.normalizedSecondary(.eitherOption, primary: .rightOption))
        XCTAssertEqual(DictationTrigger.Key.normalizedSecondary(.rightOption, primary: .fn), .rightOption)
        XCTAssertEqual(DictationTrigger.Key.normalizedSecondary(.fn, primary: .eitherOption), .fn)
    }

    func testDualKeysBothStartStopAndCrossKeyHandsFree() {
        var t = DictationTrigger(key: .fn, secondaryKey: .rightOption, mode: .auto)
        XCTAssertTrue(t.usesFn)
        XCTAssertEqual(t.activeKeys, [.fn, .rightOption])
        // start with Fn, stop with Right Option
        XCTAssertEqual(t.run("fn-down@0 fn-up@80"), [.arm, .start])
        XCTAssertTrue(t.active)
        XCTAssertEqual(t.run("ropt-down@1000 ropt-up@1080"), [.stop])
        XCTAssertFalse(t.active)
        // start with Right Option, stop with Fn
        XCTAssertEqual(t.run("ropt-down@2000 ropt-up@2080"), [.arm, .start])
        XCTAssertTrue(t.active)
        XCTAssertEqual(t.run("fn-down@3000 fn-up@3080"), [.stop])
        XCTAssertFalse(t.active)
        // push-to-talk with Right Option while Fn is primary
        XCTAssertEqual(t.run("ropt-down@4000 tick@4510"), [.arm, .start])
        XCTAssertTrue(t.pushToTalk)
        XCTAssertEqual(t.run("ropt-up@5000"), [.stop])
        XCTAssertFalse(t.active)
        // left Option is NOT active when secondary is rightOption
        XCTAssertEqual(t.run("lopt-down@6000 lopt-up@6080"), [])
    }

    /// The first run's drawn key and the Shortcuts page's row go down with either key, and up when neither is held.
    func testEitherKeyIsSeenGoingDown() {
        typealias K = DictationTrigger.Key
        let fn: UInt64 = 0x80_0000, ropt: UInt64 = 0x8_0040, lopt: UInt64 = 0x8_0020
        let two = DictationTrigger(key: .fn, secondaryKey: .rightOption, mode: .auto)
        func after(_ t: DictationTrigger, _ code: Int, _ flags: UInt64, combo: Bool = false) -> Bool? {
            t.keyDown(after: .flags(keyCode: code, flags: flags, time: 0), comboDown: combo)
        }
        XCTAssertEqual(after(two, 63, fn), true)
        XCTAssertEqual(after(two, 63, 0), false)
        XCTAssertEqual(after(two, 61, ropt), true)
        XCTAssertEqual(after(two, 61, 0), false)
        XCTAssertEqual(after(two, 61, ropt | fn), true)
        XCTAssertEqual(after(two, 61, fn), true, "fn is still held")
        XCTAssertNil(after(two, 58, lopt), "left Option is neither key")
        XCTAssertNil(two.keyDown(after: .keyDown(keyCode: 0, time: 0), comboDown: false))
        XCTAssertNil(after(DictationTrigger(key: .fn, mode: .auto), 61, ropt), "one key: the other is nothing")
        // a combination, with a second key beside it
        guard let combo = K(rawValue: "ctrl+Space") else { return XCTFail("ctrl+Space is a key") }
        let mixed = DictationTrigger(key: combo, secondaryKey: .rightOption, mode: .auto)
        XCTAssertEqual(mixed.activeKeys, [combo, .rightOption])
        XCTAssertEqual(mixed.keyDown(after: .press(down: true, time: 0), comboDown: false), true)
        XCTAssertEqual(after(mixed, 61, 0, combo: true), true)
        XCTAssertEqual(mixed.keyDown(after: .press(down: false, time: 0), comboDown: true), false)
        XCTAssertEqual(after(mixed, 61, ropt), true)
    }

    func testDualKeysCrossKeyDoubleTapSend() {
        var t = DictationTrigger(key: .fn, secondaryKey: .rightOption, mode: .auto)
        // tap Fn (starts), then quick tap Right Option within doubleTapWindow → cancels + sends
        XCTAssertEqual(t.run("fn-down@0 fn-up@80 ropt-down@200 ropt-up@270"), [.arm, .start, .cancel, .send])
        XCTAssertFalse(t.active)
        // hands-free stop with Fn, quick follow-up with Right Option → sends
        XCTAssertEqual(t.run("ropt-down@1500 ropt-up@1580"), [.arm, .start])
        XCTAssertEqual(t.run("fn-down@3000 fn-up@3070 ropt-down@3200 ropt-up@3260"), [.stop, .send])
    }

    func testDualKeysChordCancelsAndWaitReleaseIgnoresOtherKeyUp() {
        var t = DictationTrigger(key: .fn, secondaryKey: .rightOption, mode: .auto)
        // holding Fn while pressing Right Option before start threshold → treated as chord, never starts
        XCTAssertEqual(t.run("fn-down@0 ropt-down@50 ropt-up@90 fn-up@120"), [.arm])
        XCTAssertFalse(t.active)
        // push-to-talk on Fn, Right Option pressed mid-hold → cancels into waitRelease;
        // releasing Right Option BEFORE releasing Fn must NOT drop out of waitRelease or allow stray start/stop
        XCTAssertEqual(t.run("fn-down@1000 tick@1500"), [.arm, .start])
        XCTAssertTrue(t.pushToTalk)
        XCTAssertEqual(t.run("ropt-down@1600"), [.cancel])
        XCTAssertFalse(t.active)
        XCTAssertEqual(t.run("ropt-up@1650"), [])
        // still in waitRelease until Fn releases
        XCTAssertEqual(t.run("fn-up@1700"), [])
        XCTAssertFalse(t.active)
        // afterwards either key works normally again
        XCTAssertEqual(t.run("ropt-down@2500 ropt-up@2580"), [.arm, .start])
        XCTAssertTrue(t.active)
    }

    func testDualKeysGlobeKeyDownWorksWhenFnIsSecondary() {
        var t = DictationTrigger(key: .rightOption, secondaryKey: .fn, mode: .auto)
        XCTAssertTrue(t.usesFn)
        // Globe keyCode 179 keyDown while Fn is secondary must NOT cancel a Fn press
        XCTAssertEqual(t.run("fn-down@0 key:179@5 fn-up@80"), [.arm, .start])
        XCTAssertTrue(t.active)
        XCTAssertEqual(t.run("ropt-down@1000 ropt-up@1080"), [.stop])
        XCTAssertFalse(t.active)
        // Globe keyCode 179 while Option is held IS another key and cancels the Option press
        XCTAssertEqual(t.run("ropt-down@2000 key:179@2020 ropt-up@2080"), [.arm])
        XCTAssertFalse(t.active)
    }

    func testDualKeysKeyChangeNeverDeadlocksWaitReleaseOrDown() {
        // Repro A: holding Fn in push-to-talk, config removes Fn and resets active → Right Option must keep working
        var t = DictationTrigger(key: .fn, secondaryKey: .rightOption, mode: .auto)
        XCTAssertEqual(t.run("fn-down@0 tick@510"), [.arm, .start])
        XCTAssertTrue(t.pushToTalk)
        t.key = .rightOption
        t.secondaryKey = nil
        t.reset(active: false)
        // Fn release is now an untracked key, and Right Option must immediately work without deadlock
        XCTAssertEqual(t.run("fn-up@600"), [])
        XCTAssertEqual(t.run("ropt-down@700 ropt-up@780"), [.arm, .start])
        XCTAssertTrue(t.active)
        XCTAssertEqual(t.run("ropt-down@1700 ropt-up@1780"), [.stop])

        // Repro B: Fn held in .down (before start threshold) when secondary .fn is removed
        var t2 = DictationTrigger(key: .rightOption, secondaryKey: .fn, mode: .auto)
        XCTAssertEqual(t2.run("fn-down@0"), [.arm])
        t2.secondaryKey = nil
        XCTAssertEqual(t2.run("ropt-down@500 ropt-up@580"), [.arm, .start])
        XCTAssertTrue(t2.active)

        // Repro C: dropped fn-up during .waitRelease recovers when flags on ropt-down show Fn is already up
        var t3 = DictationTrigger(key: .fn, secondaryKey: .rightOption, mode: .auto)
        XCTAssertEqual(t3.run("fn-down@0 tick@510 key:0@600"), [.arm, .start, .cancel])
        // fn-up is dropped; user later presses Right Option alone (flags have only right Option bit, not Fn)
        XCTAssertEqual(t3.run("ropt-down@1200 ropt-up@1280"), [.arm, .start])
        XCTAssertTrue(t3.active)
    }

    func testDualKeysChordReleasingFirstKeyFirstStaysInWaitReleaseUntilSecondUp() {
        var t = DictationTrigger(key: .fn, secondaryKey: .rightOption, mode: .auto)
        let fnMask: UInt64 = 0x800000
        let roptMask: UInt64 = 0x80000 | 0x40
        // Hold Fn into push-to-talk
        XCTAssertEqual(t.handle(.flags(keyCode: 63, flags: fnMask, time: 0.0)), [.arm])
        XCTAssertEqual(t.handle(.tick(time: 0.51)), [.start])
        // Press Right Option while Fn is held → cancels into waitRelease (both physically down)
        XCTAssertEqual(t.handle(.flags(keyCode: 61, flags: fnMask | roptMask, time: 0.7)), [.cancel])
        // Release Fn FIRST while Right Option stays down → must stay in waitRelease (holdingCode transfers to 61)
        XCTAssertEqual(t.handle(.flags(keyCode: 63, flags: roptMask, time: 0.8)), [])
        // Repeat flagsChanged on Right Option while still down must NOT arm or start
        XCTAssertEqual(t.handle(.flags(keyCode: 61, flags: roptMask, time: 0.85)), [])
        // Releasing Right Option finishes waitRelease without starting
        XCTAssertEqual(t.handle(.flags(keyCode: 61, flags: 0, time: 0.9)), [])
        XCTAssertFalse(t.active)
        // Next clean tap works
        XCTAssertEqual(t.run("ropt-down@2000 ropt-up@2080"), [.arm, .start])
        XCTAssertTrue(t.active)
    }

    func testASecondKeyBesideACombinationKeepsItsOwnRules() throws {
        let combo = try XCTUnwrap(DictationTrigger.Key(rawValue: "cmd+shift+Space"))
        var t = DictationTrigger(key: combo, secondaryKey: .fn, mode: .auto)
        XCTAssertEqual(t.activeKeys, [combo, .fn])
        // push-to-talk on the second key: the combination's ⇧ and ⌘ are the toggles they are for any key
        XCTAssertEqual(t.run("fn-down@0 tick@510"), [.arm, .start])
        XCTAssertEqual(t.run("shift-down@900 shift-up@980"), [.style])
        XCTAssertEqual(t.run("cmd-down@1500 cmd-up@1580"), [.translate])
        XCTAssertEqual(t.run("fn-up@3000"), [.stop])
        // … and one that joins before anything started makes the press a shortcut
        XCTAssertEqual(t.run("fn-down@5000 cmd-down@5050 cmd-up@5080 fn-up@5120"), [.arm])
        XCTAssertFalse(t.active)
        // the combination cancelled while still held: the second key doesn't end the wait
        XCTAssertEqual(t.run("hot-down@7000 tick@7510 key:8@7700"), [.arm, .start, .cancel])
        XCTAssertEqual(t.run("fn-down@7800 fn-up@7900 hot-up@8000"), [])
        XCTAssertFalse(t.active)
        XCTAssertEqual(t.run("fn-down@9000 fn-up@9080"), [.arm, .start])
    }

    func testDualKeysEitherOptionWithFn() {
        var t = DictationTrigger(key: .fn, secondaryKey: .eitherOption, mode: .auto)
        // Left Option starts, Fn stops
        XCTAssertEqual(t.run("lopt-down@0 lopt-up@80"), [.arm, .start])
        XCTAssertTrue(t.active)
        XCTAssertEqual(t.run("fn-down@1000 fn-up@1080"), [.stop])
        XCTAssertFalse(t.active)
        // Right Option starts, Left Option stops
        XCTAssertEqual(t.run("ropt-down@2000 ropt-up@2080"), [.arm, .start])
        XCTAssertTrue(t.active)
        XCTAssertEqual(t.run("lopt-down@3000 lopt-up@3080"), [.stop])
        XCTAssertFalse(t.active)
    }
}

/// The iPhone's talk bar is the same key: a press from elsewhere goes through the same rules.
final class DictationRemoteKeyTests: XCTestCase {
    func testAPressFromThePhoneActsAsTheKey() {
        for key in DictationTrigger.Key.modifiers {
            var t = DictationTrigger()
            t.key = key
            var out = t.handle(key.event(down: true, time: 1))
            XCTAssertTrue(out.contains(.arm), "\(key)")
            out = t.handle(key.event(down: false, time: 1.1))
            XCTAssertTrue(out.contains(.start), "\(key): a tap starts hands-free")
            _ = t.handle(key.event(down: true, time: 3))
            out = t.handle(key.event(down: false, time: 3.1))
            XCTAssertTrue(out.contains(.stop), "\(key): and the next one stops it")
        }
    }
}
