import Foundation

/// No launchctl, driver, IORegistry or SMAppService access in host tests.
@main
struct AgentShutdownTests {
    static func main() {
        typealias State = AgentShutdown.Activity
        func check(_ states: [State], delivered: Bool = true, ready: Bool,
                   signals: Int, elapsed: Int) {
            var index = 0
            var sent = 0
            var time = 0
            let result = AgentShutdown.prepare(read: {
                defer { index += 1 }
                return states[min(index, states.count - 1)]
            }, stop: {
                sent += 1
                return delivered
            }, now: { TimeInterval(time) }, pause: { time += 1 })
            precondition(result == ready && sent == signals && time == elapsed,
                         "shutdown failed for \(states), result \(result), sent \(sent), elapsed \(time)")
        }

        check([.idle], ready: true, signals: 0, elapsed: 1)
        check([.idle, .active], ready: false, signals: 0, elapsed: 1)
        check([.unknown], ready: false, signals: 0, elapsed: 0)
        check([.active], delivered: false, ready: false, signals: 1, elapsed: 0)
        check([.active, .unknown], ready: false, signals: 1, elapsed: 1)
        check([.active, .active, .idle], ready: true, signals: 1, elapsed: 2)
        check([.active], ready: false, signals: 1, elapsed: 165)
        print("7 agent shutdown checks passed")
    }
}
