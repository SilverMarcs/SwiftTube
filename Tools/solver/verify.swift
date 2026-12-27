// Runs yt-dlp/ejs test vectors against a helper through the app's own
// YouTubeSignatureSolver. verify.sh compiles the two files together.
// Usage: verify <helper.js> <tests.json> [live player ids...]
import Foundation

struct Vector: Decodable { let input: String; let expected: String }
struct Test: Decodable { let player: String; let n: [Vector]; let sig: [Vector] }

func player(_ id: String) throws -> String {
    let url = URL(string: "https://www.youtube.com/s/player/\(id)/player_ias.vflset/en_US/base.js")!
    return try String(contentsOf: url, encoding: .utf8)
}

/// Solves twice because the app's second call reuses the preprocessed player.
func check(helper: String, player id: String, n: [String], sig: [String],
           passes: (YouTubeSignatureSolver.SolveResponse) -> Bool) -> Bool {
    do {
        let solver = try YouTubeSignatureSolver(playerJavaScript: try player(id), helperScript: helper)
        let request = YouTubeSignatureSolver.SolveRequest(nInputs: n, signatureInputs: sig)
        return try passes(solver.solve(request)) && passes(solver.solve(request))
    } catch {
        print("  \(id): \(error.localizedDescription)")
        return false
    }
}

let arguments = CommandLine.arguments
let helper = try String(contentsOfFile: arguments[1], encoding: .utf8)
let tests = try JSONDecoder().decode([Test].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
var failures = 0

// Each solver has its own JSVirtualMachine, so players are checked in parallel.
// Preprocessing a player is a few CPU-seconds of JavaScript each.
let live = Array(arguments.dropFirst(3))
var results = [(label: String, passed: Bool)?](repeating: nil, count: tests.count + live.count)
let lock = NSLock()
DispatchQueue.concurrentPerform(iterations: results.count) { index in
    let result: (label: String, passed: Bool)
    if index < tests.count {
        let test = tests[index]
        let passed = check(helper: helper, player: test.player,
                           n: test.n.map(\.input), sig: test.sig.map(\.input)) { response in
            test.n.allSatisfy { response.nValues[$0.input] == $0.expected }
                && test.sig.allSatisfy { response.signatureValues[$0.input] == $0.expected }
        }
        result = (test.player, passed)
    } else {
        // Live players have no expected values; a changed n proves the solver ran.
        let id = live[index - tests.count]
        let challenge = "AsW6Eghmt0_ohrLxA"
        let passed = check(helper: helper, player: id, n: [challenge], sig: []) { response in
            response.nValues[challenge].map { !$0.isEmpty && $0 != challenge } ?? false
        }
        result = ("\(id) (live)", passed)
    }
    lock.lock()
    results[index] = result
    lock.unlock()
}

for case let (label, passed)? in results {
    if !passed { failures += 1 }
    print("\(label) \(passed ? "PASS" : "FAIL")")
}

print(failures == 0 ? "All passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
