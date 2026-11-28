//
//  StrataPlusSync.swift
//  Strata+: tweak update channels. Each channel is a version.json:
//    { "version": "2.2", "build": 22, "url": "https://…/GameMenu.dylib", "sha256": "…",
//      "file": "GameMenu.dylib", "marker": "GameMenu Universal", "replaces": ["GameMenu 1.", "NoAds 1."],
//      "notes": "…", "moved_to": "https://…/version.json" (optional) }
//  Copies of the tweak already in the Tweaks folders (found by file name or marker text) are updated in place,
//  older tweaks listed in "replaces" are disabled so they don't load twice, and if there's no copy yet it's
//  installed in the global Tweaks folder. Strata signs changed tweaks before each launch.
//

import Foundation

struct SPChannel: Codable, Equatable, Identifiable {
    var url: String
    var name: String = ""
    var version: String = ""
    var status: String = "Not checked yet"
    var checked: Date? = nil
    var id: String { url }
}

@MainActor
final class StrataPlusSync: ObservableObject {
    static let shared = StrataPlusSync()
    static let defaultChannel = "https://raw.githubusercontent.com/guestwho3825/gta5-ios-dotnet/gamemenu/version.json"
    private static let channelsKey = "StrataPlusChannels", autoKey = "StrataPlusAutoSync"

    @Published var channels: [SPChannel] = []
    @Published var syncing = false
    @Published var lastSummary = ""
    @Published var autoSync: Bool = (UserDefaults.standard.object(forKey: "StrataPlusAutoSync") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(autoSync, forKey: Self.autoKey) }
    }
    private var lastSync = Date.distantPast

    init() {
        if let d = UserDefaults.standard.data(forKey: Self.channelsKey), let c = try? JSONDecoder().decode([SPChannel].self, from: d) { channels = c }
        if channels.isEmpty { channels = [SPChannel(url: Self.defaultChannel, name: "GameMenu Universal")] }
    }
    func save() { if let d = try? JSONEncoder().encode(channels) { UserDefaults.standard.set(d, forKey: Self.channelsKey) } }

    func add(_ url: String) -> String {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard u.hasPrefix("https://"), URL(string: u) != nil else { return "Channel URLs must start with https://" }
        if channels.contains(where: { $0.url == u }) { return "Already added" }
        channels.append(SPChannel(url: u)); save(); return "Added"
    }
    func remove(_ url: String) -> Bool {
        let n = channels.count; channels.removeAll { $0.url == url }; save(); return channels.count != n
    }

    func syncIfDue(minInterval: TimeInterval = 300, timeout: TimeInterval = 20) async {
        guard autoSync, !syncing, Date().timeIntervalSince(lastSync) > minInterval else { return }
        await syncAll(timeout: timeout)
    }

    @discardableResult
    func syncAll(timeout: TimeInterval = 20) async -> [String] {
        if syncing { return ["A sync is already running"] }
        syncing = true
        defer { syncing = false; lastSync = Date(); save() }
        var out: [String] = []
        var changed = false
        for url in channels.map({ $0.url }) {
            let (msg, didChange, info) = await syncOne(url, timeout: timeout)
            changed = changed || didChange
            // the list may have changed while we waited (channel removed in the UI): look it up again
            guard let i = channels.firstIndex(where: { $0.url == url }) else { continue }
            if let info {
                if let u = info.url { channels[i].url = u }
                if channels[i].name.isEmpty, let n = info.name { channels[i].name = n }
                if let v = info.version { channels[i].version = v }
            }
            channels[i].status = msg; channels[i].checked = Date()
            out.append("\(channels[i].name.isEmpty ? channels[i].url : channels[i].name): \(msg)")
        }
        lastSummary = out.joined(separator: "\n")
        StrataPlusLog.add("sync: " + out.joined(separator: " | "))
        if changed { await StrataPlusActions.signAllTweaks(force: false) }
        return out
    }

    struct Info { var url: String?; var name: String?; var version: String? }

    private func syncOne(_ channelURL: String, timeout: TimeInterval) async -> (String, Bool, Info?) {
        var info = Info()
        do {
            var manifestURL = channelURL
            var j: [String: Any] = [:]
            for _ in 0...3 {
                guard let u = URL(string: manifestURL) else { return ("Bad channel URL", false, nil) }
                guard let obj = try JSONSerialization.jsonObject(with: try await StrataPlusHTTP.get(u, timeout: timeout)) as? [String: Any] else { return ("version.json unreadable", false, nil) }
                if let moved = obj["moved_to"] as? String, moved.hasPrefix("https://"), moved != manifestURL {
                    manifestURL = moved; continue
                }
                j = obj; break
            }
            if manifestURL != channelURL { info.url = manifestURL }
            guard let dl = j["url"] as? String, dl.hasPrefix("https://"), let dlURL = URL(string: dl),
                  let sha = (j["sha256"] as? String)?.lowercased(), sha.count == 64 else { return ("version.json incomplete", false, info) }
            let version = "\(j["version"] ?? "?")"
            let file = ((j["file"] as? String) ?? dlURL.lastPathComponent).replacingOccurrences(of: "/", with: "")
            guard file.hasSuffix(".dylib") else { return ("Channel file must be a .dylib", false, info) }
            let marker = (j["marker"] as? String) ?? ""
            let replaces = (j["replaces"] as? [String]) ?? []
            info.name = (j["name"] as? String) ?? file
            info.version = version

            // Find copies already installed, and older tweaks this one replaces.
            var copies: [URL] = [], older: [URL] = []
            for f in StrataPlusFiles.allTweakFiles() {
                let base = f.lastPathComponent.replacingOccurrences(of: ".disabled", with: "")
                guard let data = try? Data(contentsOf: f, options: .mappedIfSafe) else { continue }
                if base == file || (!marker.isEmpty && data.range(of: Data(marker.utf8)) != nil) { copies.append(f); continue }
                if StrataPlusFiles.isEnabled(f), replaces.contains(where: { data.range(of: Data($0.utf8)) != nil }) { older.append(f) }
            }
            var changed = false
            for f in older {
                try? FileManager.default.moveItem(at: f, to: f.appendingPathExtension("disabled"))
                StrataPlusLog.add("disabled \(StrataPlusFiles.relative(f)) (replaced by \(file))"); changed = true
            }
            let stale = copies.filter { (try? StrataPlusFiles.sha256(Data(contentsOf: $0))) != sha }
            if !copies.isEmpty && stale.isEmpty { return ("Up to date (\(version))", changed, info) }

            let bin = try await StrataPlusHTTP.get(dlURL, timeout: max(timeout, 30))
            guard StrataPlusFiles.sha256(bin) == sha else { return ("Download didn't match its checksum, not installed", changed, info) }
            guard StrataPlusFiles.isDylib(bin) else { return ("Download isn't an arm64 dylib, not installed", changed, info) }
            let targets = copies.isEmpty ? [LCPath.tweakPath.appendingPathComponent(file)] : stale
            try? FileManager.default.createDirectory(at: LCPath.tweakPath, withIntermediateDirectories: true)
            for t in targets { try StrataPlusFiles.atomicReplace(t, with: bin) }
            StrataPlusLog.add("installed \(file) \(version) → " + targets.map { StrataPlusFiles.relative($0) }.joined(separator: ", "))
            return ("Updated to \(version)" + (j["notes"].map { " · \($0)" } ?? ""), true, info)
        } catch {
            return ("Couldn't check: \(error.localizedDescription)", false, info)
        }
    }
}
