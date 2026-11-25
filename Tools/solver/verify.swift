// Runs yt-dlp/ejs test vectors against a helper inside JavaScriptCore, using
// the same globals as YouTubeSignatureSolver.
// Usage: verify <helper.js> <tests.json> [extra player ids...]
import Foundation
import JavaScriptCore

struct Vector: Decodable { let input: String; let expected: String }
struct Test: Decodable { let player: String; let n: [Vector]; let sig: [Vector] }

let prelude = #"""
globalThis.XMLHttpRequest = { prototype: {} };
globalThis.URL = class URL {
    constructor(url) {
        this.href = url;
        const match = url.match(/^(https?:)\/\/([^/:]+)(:(\d+))?(\/[^?#]*)?(\?[^#]*)?(#.*)?$/);
        this.protocol = match ? match[1] : '';
        this.hostname = match ? match[2] : '';
        this.port = match && match[4] ? match[4] : '';
        this.pathname = match && match[5] ? match[5] : '/';
        this.search = match && match[6] ? match[6] : '';
        this.hash = match && match[7] ? match[7] : '';
    }
};
globalThis.navigator = {
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36'
};
const window = Object.assign(Object.create(null), globalThis);
window.location = new URL("https://www.youtube.com/watch?v=cathode");
const document = {};
let self = globalThis;
"""#

func player(_ id: String) throws -> String {
    let url = URL(string: "https://www.youtube.com/s/player/\(id)/player_ias.vflset/en_US/base.js")!
    return try String(contentsOf: url, encoding: .utf8)
}

func solve(helper: String, player: String, n: [String], sig: [String]) -> [[String: String]]? {
    let context = JSContext(virtualMachine: JSVirtualMachine())!
    var exception: String?
    context.exceptionHandler = { _, value in exception = value?.toString() }
    context.evaluateScript(prelude)
    context.evaluateScript(helper)
    let input: [String: Any] = [
        "type": "player", "player": player, "output_preprocessed": false,
        "requests": [["type": "n", "challenges": n], ["type": "sig", "challenges": sig]],
    ]
    let json = String(data: try! JSONSerialization.data(withJSONObject: input), encoding: .utf8)!
    context.setObject(json, forKeyedSubscript: "input" as NSString)
    guard let output = context.evaluateScript("JSON.stringify(jsc(JSON.parse(input)))")?.toString(),
          let object = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
          let responses = object["responses"] as? [[String: Any]]
    else {
        print("  exception: \(exception ?? "none")")
        return nil
    }
    return responses.map { response in
        if let error = response["error"] as? String { print("  error: \(error.prefix(200))") }
        return response["data"] as? [String: String] ?? [:]
    }
}

let arguments = CommandLine.arguments
let helper = try String(contentsOfFile: arguments[1], encoding: .utf8)
let tests = try JSONDecoder().decode([Test].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
var failures = 0

for test in tests {
    let results = solve(helper: helper, player: try player(test.player),
                        n: test.n.map(\.input), sig: test.sig.map(\.input))
    let passed = results.map { results in
        test.n.allSatisfy { results[0][$0.input] == $0.expected }
            && test.sig.allSatisfy { results[1][$0.input] == $0.expected }
    } ?? false
    if !passed { failures += 1 }
    print("\(test.player) \(passed ? "PASS" : "FAIL")")
}

// Live players have no expected values; a changed n proves the solver ran.
for id in arguments.dropFirst(3) {
    let challenge = "AsW6Eghmt0_ohrLxA"
    let solved = solve(helper: helper, player: try player(id), n: [challenge], sig: [])?[0][challenge]
    let passed = solved.map { !$0.isEmpty && $0 != challenge } ?? false
    if !passed { failures += 1 }
    print("\(id) (live) \(passed ? "PASS" : "FAIL")")
}

print(failures == 0 ? "All passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
