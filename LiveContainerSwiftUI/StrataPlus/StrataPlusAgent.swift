//
//  StrataPlusAgent.swift
//  Strata+: keeps Strata linked to the Strata Relay, so Claude (custom connector) can read its status and logs
//  and run actions on the phone. While Strata is open it long-polls the relay for commands; it keeps going for
//  as long as iOS lets it after Strata is backgrounded, and reconnects when Strata comes back.
//

import Foundation
import UIKit

@MainActor
final class StrataPlusAgent: ObservableObject {
    static let shared = StrataPlusAgent()
    private static let relayKey = "StrataPlusRelayURL", enabledKey = "StrataPlusAgentEnabled", keyKey = "StrataPlusKey", pairedKey = "StrataPlusPaired"

    @Published var relayURL: String = UserDefaults.standard.string(forKey: "StrataPlusRelayURL") ?? "" {
        didSet { UserDefaults.standard.set(relayURL, forKey: Self.relayKey); paired = false; restart() }
    }
    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: "StrataPlusAgentEnabled") {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey); enabled ? start() : stop() }
    }
    @Published var state = "Off"
    @Published var lastCommand = ""
    @Published private(set) var key: String
    private var paired: Bool {
        get { UserDefaults.standard.string(forKey: Self.pairedKey) == pairedTag }
        set { UserDefaults.standard.set(newValue ? pairedTag : nil, forKey: Self.pairedKey) }
    }
    private var pairedTag: String { base + "|" + key }
    private var loop: Task<Void, Never>?
    private var nextReport = Date.distantPast
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        if let k = UserDefaults.standard.string(forKey: Self.keyKey), k.count >= 32 { key = k }
        else { key = Self.newKey(); UserDefaults.standard.set(key, forKey: Self.keyKey) }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.beginBackground() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.endBackground(); self?.start(); self?.reportSoon() }
        }
    }

    static func newKey() -> String {
        var b = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return Data(b).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    var base: String {
        var s = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty && !s.hasPrefix("http") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        if let r = s.range(of: "/mcp/") { s = String(s[..<r.lowerBound]) }   // someone pasted the connector URL
        return s
    }
    var connectorURL: String { base.isEmpty ? "" : base + "/mcp/" + key }

    func start() {
        guard enabled, !base.isEmpty, loop == nil else { if !enabled { state = "Off" } else if base.isEmpty { state = "Add your relay URL" }; return }
        state = "Connecting…"
        loop = Task { [weak self] in await self?.run() }
    }
    func stop() { loop?.cancel(); loop = nil; state = enabled ? state : "Off" }
    func restart() { stop(); start() }
    func reportSoon() { nextReport = .distantPast }

    /// New key: the relay accepts it because the old one is sent along. The connector URL changes too.
    func changeKey() async -> String {
        let old = key, new = Self.newKey()
        guard let u = URL(string: base + "/pair") else { return "Add your relay URL first" }
        do {
            let (code, _) = try await StrataPlusHTTP.postJSON(u, ["key": new, "old_key": old])
            guard code == 200 else { return "Relay refused the new key (HTTP \(code))" }
            key = new; UserDefaults.standard.set(new, forKey: Self.keyKey); paired = true; restart()
            return "New key set. Update the connector URL in Claude."
        } catch { return error.localizedDescription }
    }

    private func beginBackground() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "Strata+ relay") { [weak self] in Task { @MainActor in self?.endBackground() } }
    }
    private func endBackground() {
        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled && enabled {
            do {
                if !paired { try await pair() }
                if Date() >= nextReport { try await sendReport(); nextReport = Date().addingTimeInterval(90) }
                let cmds = try await poll()
                state = "Connected · Claude can reach this phone"
                failures = 0
                for c in cmds {
                    let id = c["id"] as? String ?? "", action = c["action"] as? String ?? ""
                    let args = c["args"] as? [String: Any] ?? [:]
                    lastCommand = action
                    let r = await StrataPlusActions.run(action, args)
                    _ = try? await StrataPlusHTTP.postJSON(endpoint("result"), ["id": id, "ok": r.ok, "output": r.output])
                    if action != "ping" { reportSoon() }
                    if let after = r.after { try? await sendReport(); await after() }
                }
            } catch let e as PairError {
                state = e.message; StrataPlusLog.add("relay: \(e.message)"); loop = nil; return
            } catch {
                if Task.isCancelled { break }
                if error.localizedDescription.contains("HTTP 403") { paired = false }   // relay forgot us (redeployed): pair again
                failures += 1
                state = "Offline (\(error.localizedDescription)) · retrying"
                try? await Task.sleep(nanoseconds: UInt64(min(30, 2 * failures)) * 1_000_000_000)
            }
        }
        loop = nil
    }

    struct PairError: Error { let message: String }

    private func endpoint(_ p: String) throws -> URL {
        guard let u = URL(string: base + "/d/" + key + "/" + p) else { throw "Bad relay URL" }
        return u
    }

    private func pair() async throws {
        guard let u = URL(string: base + "/pair") else { throw "Bad relay URL" }
        let (code, body) = try await StrataPlusHTTP.postJSON(u, ["key": key])
        if code == 200 { paired = true; StrataPlusLog.add("paired with relay \(base)"); return }
        if code == 409 { throw PairError(message: "This relay is already linked to another phone or key. Redeploy it or use that key.") }
        throw "Pairing failed (HTTP \(code)) \((body as? [String: Any])?["error"] ?? "")"
    }

    private func sendReport() async throws {
        let rep = await StrataPlusActions.report()
        let (code, _) = try await StrataPlusHTTP.postJSON(try endpoint("report"), ["status": rep, "logs": StrataPlusActions.logsForUpload()], timeout: 30)
        if code == 403 { paired = false; throw "Relay rejected the key" }
        guard code == 200 else { throw "Report failed (HTTP \(code))" }
    }

    private func poll() async throws -> [[String: Any]] {
        var c = URLComponents(url: try endpoint("poll"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "wait", value: "20")]
        let d = try await StrataPlusHTTP.get(c.url!, timeout: 35)
        return ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["commands"] as? [[String: Any]] ?? []
    }
}
