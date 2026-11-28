//
//  StrataPlusActions.swift
//  Strata+: the actions Claude can run through the relay, and the status report it reads.
//  Only these actions exist: there is no way to run arbitrary code, and file access stays inside Strata's Documents.
//

import Foundation
import UIKit

struct SPResult {
    var ok: Bool
    var output: Any
    /// Runs after the result has been sent back (for actions that leave Strata, like launching an app).
    var after: (() async -> Void)? = nil
    static func good(_ o: Any) -> SPResult { SPResult(ok: true, output: o) }
    static func bad(_ s: String) -> SPResult { SPResult(ok: false, output: s) }
}

@MainActor
enum StrataPlusActions {
    static var allApps: [LCAppModel] { DataManager.shared.model.apps + DataManager.shared.model.hiddenApps }

    static func run(_ action: String, _ a: [String: Any]) async -> SPResult {
        StrataPlusLog.add("command: \(action) \(a.isEmpty ? "" : StrataPlusJSON.string(a).replacingOccurrences(of: "\n", with: " "))")
        switch action {
        case "ping":
            return .good("pong from \(StrataPlusVersion.display) on \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
        case "refresh_report":
            StrataPlusAgent.shared.reportSoon(); return .good("Report will be sent now")
        case "list_apps":
            return .good(appsInfo())
        case "launch_app":
            guard let bid = a["bundle_id"] as? String else { return .bad("bundle_id is required") }
            guard let app = allApps.first(where: { ($0.appInfo.bundleIdentifier() ?? "") == bid }) else { return .bad("No app with bundle id \(bid). Use list_apps.") }
            guard UIApplication.shared.applicationState == .active else { return .bad("Strata+ is in the background; apps can only be launched while it's open on screen") }
            return SPResult(ok: true, output: "Launching \(app.appInfo.displayName() ?? bid). Strata+ goes offline while the game runs and reconnects when you return to it.", after: {
                try? await Task.sleep(nanoseconds: 600_000_000)
                do { try await app.runApp() } catch { StrataPlusLog.add("launch failed: \(error.localizedDescription)") }
            })
        case "list_tweaks":
            return .good(tweaksInfo())
        case "set_tweak_enabled":
            guard let p = a["path"] as? String, let en = a["enabled"] as? Bool else { return .bad("path and enabled are required") }
            return setTweak(p, enabled: en)
        case "sync_tweaks":
            return .good(await StrataPlusSync.shared.syncAll())
        case "list_channels":
            return .good(StrataPlusSync.shared.channels.map { ["url": $0.url, "name": $0.name, "version": $0.version, "status": $0.status, "checked": $0.checked as Any] })
        case "add_channel":
            guard let u = a["url"] as? String else { return .bad("url is required") }
            let r = StrataPlusSync.shared.add(u); return SPResult(ok: r == "Added", output: r)
        case "remove_channel":
            guard let u = a["url"] as? String else { return .bad("url is required") }
            return StrataPlusSync.shared.remove(u) ? .good("Removed") : .bad("No such channel")
        case "install_tweak":
            return await installTweak(a)
        case "sign_tweaks":
            let r = await signAllTweaks(force: (a["force"] as? Bool) ?? false)
            return SPResult(ok: r.hasPrefix("Signed") || r.hasPrefix("Nothing"), output: r)
        case "get_logs":
            return .good(logs(name: a["name"] as? String, tail: (a["tail_lines"] as? Int) ?? 300))
        case "clear_logs":
            var n = 0
            for f in StrataPlusFiles.logFolders { for u in (try? FileManager.default.contentsOfDirectory(at: f, includingPropertiesForKeys: nil)) ?? [] { if (try? FileManager.default.removeItem(at: u)) != nil { n += 1 } } }
            return .good("Deleted \(n) log files")
        case "list_dir":
            guard let u = StrataPlusFiles.safeURL((a["path"] as? String) ?? "") else { return .bad("Only paths inside Strata's Documents folder are allowed") }
            guard let items = try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]) else { return .bad("Can't list \(StrataPlusFiles.relative(u))") }
            return .good(items.prefix(500).map { it -> [String: Any] in
                let v = try? it.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                return ["name": it.lastPathComponent, "dir": v?.isDirectory ?? false, "size": v?.fileSize ?? 0, "modified": v?.contentModificationDate as Any]
            })
        case "read_file":
            guard let p = a["path"] as? String, let u = StrataPlusFiles.safeURL(p) else { return .bad("Only paths inside Strata's Documents folder are allowed") }
            guard let d = try? Data(contentsOf: u) else { return .bad("Can't read \(p)") }
            let maxB = min(max((a["max_bytes"] as? Int) ?? 100_000, 1), 400_000)
            let part = d.count > maxB ? d.suffix(maxB) : d
            if let s = String(data: part, encoding: .utf8) { return .good(["bytes": d.count, "text": s]) }
            return .good(["bytes": d.count, "sha256": StrataPlusFiles.sha256(d), "note": "binary file", "base64_head": part.prefix(2048).base64EncodedString()])
        case "get_settings":
            return .good(settings(keys: a["keys"] as? [String]))
        case "set_setting":
            return setSetting(a)
        case "certificate_status":
            return .good(await certificateStatus())
        default:
            return .bad("Unknown action \(action)")
        }
    }

    // MARK: - Report

    static func report() async -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        return [
            "strata_plus": StrataPlusVersion.number,
            "strata": (info["StrataMarketingVersion"] as? String) ?? (info["CFBundleShortVersionString"] as? String) ?? "?",
            "livecontainer": LCUtils.getVersionInfo() ?? "",
            "ios": UIDevice.current.systemVersion,
            "device": UIDevice.current.model,
            "app_state": UIApplication.shared.applicationState == .active ? "foreground" : "background",
            "certificate": await certificateStatus(),
            "apps": appsInfo(),
            "tweaks": tweaksInfo(),
            "channels": StrataPlusSync.shared.channels.map { ["name": $0.name, "version": $0.version, "status": $0.status] },
            "strata_plus_log": StrataPlusLog.recent(40),
        ]
    }

    static func appsInfo() -> [[String: Any]] {
        allApps.map { m in
            let i = m.appInfo
            return ["name": i.displayName() ?? "", "bundle_id": i.bundleIdentifier() ?? "", "version": i.version() ?? "",
                    "tweak_folder": i.tweakFolder ?? "", "shared": i.isShared, "jit_needed": i.isJITNeeded, "dont_sign": i.dontSign,
                    "hidden": i.isHidden, "last_launched": i.lastLaunched as Any]
        }
    }

    static func tweaksInfo() -> [[String: Any]] {
        StrataPlusFiles.allTweakFiles().map { f in
            let d = try? Data(contentsOf: f, options: .mappedIfSafe)
            var ver = ""
            if let d {   // pull "GameMenu Universal 2.2 by hihellohejo"-style version strings out of our own tweaks
                for tag in ["GameMenu Universal ", "GameMenu 1.", "EggMenu ", "NoAds "] {
                    if let r = d.range(of: Data(tag.utf8)) {
                        let end = min(r.lowerBound + 60, d.count)
                        ver = String(decoding: d[r.lowerBound..<end].prefix { $0 != 0 }, as: UTF8.self); break
                    }
                }
            }
            return ["path": StrataPlusFiles.relative(f).replacingOccurrences(of: "Tweaks/", with: ""), "enabled": StrataPlusFiles.isEnabled(f),
                    "bytes": d?.count ?? 0, "sha256": d.map { StrataPlusFiles.sha256($0) } ?? "", "signed_ok": checkCodeSignature(f.path), "version": ver]
        }
    }

    static func setTweak(_ rel: String, enabled: Bool) -> SPResult {
        let clean = rel.replacingOccurrences(of: ".disabled", with: "")
        for root in StrataPlusFiles.tweakRoots {
            let on = root.appendingPathComponent(clean), off = root.appendingPathComponent(clean + ".disabled")
            let fm = FileManager.default
            if enabled, fm.fileExists(atPath: off.path) {
                do { try fm.moveItem(at: off, to: on); return .good("Enabled \(clean)") } catch { return .bad(error.localizedDescription) }
            }
            if !enabled, fm.fileExists(atPath: on.path) {
                do { try fm.moveItem(at: on, to: off); return .good("Disabled \(clean)") } catch { return .bad(error.localizedDescription) }
            }
            if fm.fileExists(atPath: enabled ? on.path : off.path) { return .good("Already \(enabled ? "enabled" : "disabled")") }
        }
        return .bad("No tweak at \(clean). Use list_tweaks.")
    }

    static func installTweak(_ a: [String: Any]) async -> SPResult {
        guard let s = a["url"] as? String, s.hasPrefix("https://"), let url = URL(string: s) else { return .bad("url must be https") }
        guard let sha = (a["sha256"] as? String)?.lowercased(), sha.count == 64 else { return .bad("sha256 is required") }
        let name = ((a["name"] as? String) ?? url.lastPathComponent).replacingOccurrences(of: "/", with: "")
        guard name.hasSuffix(".dylib") else { return .bad("name must end in .dylib") }
        var dir = LCPath.tweakPath
        if let f = a["folder"] as? String, !f.isEmpty {
            guard !f.contains("/"), !f.contains("..") else { return .bad("folder must be a plain folder name") }
            dir = dir.appendingPathComponent(f)
        }
        do {
            let bin = try await StrataPlusHTTP.get(url, timeout: 60)
            guard StrataPlusFiles.sha256(bin) == sha else { return .bad("Checksum mismatch, nothing installed") }
            guard StrataPlusFiles.isDylib(bin) else { return .bad("Not an arm64 dylib, nothing installed") }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(name)
            try StrataPlusFiles.atomicReplace(dest, with: bin)
            let signed = await signAllTweaks(force: false)
            StrataPlusLog.add("installed \(StrataPlusFiles.relative(dest)) (\(bin.count) bytes)")
            return .good("Installed \(StrataPlusFiles.relative(dest)). \(signed)")
        } catch { return .bad(error.localizedDescription) }
    }

    @discardableResult
    static func signAllTweaks(force: Bool) async -> String {
        guard LCSharedUtils.certificatePassword() != nil else { return "Nothing to sign: JIT-less mode isn't set up (Strata signs nothing without a certificate)" }
        var folders = StrataPlusFiles.tweakRoots
        for r in StrataPlusFiles.tweakRoots {
            for it in (try? FileManager.default.contentsOfDirectory(at: r, includingPropertiesForKeys: [.isDirectoryKey])) ?? [] {
                if (try? it.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true, !it.lastPathComponent.hasSuffix(".framework") { folders.append(it) }
            }
        }
        var errors: [String] = []
        for f in folders {
            do { try await LCUtils.signTweaks(tweakFolderUrl: f, force: force) } catch { errors.append("\(f.lastPathComponent): \(error.localizedDescription)") }
        }
        let r = errors.isEmpty ? "Signed tweak folders (\(folders.count))" : "Signing errors: " + errors.joined(separator: "; ")
        StrataPlusLog.add(r)
        return r
    }

    static func logFiles() -> [URL] {
        var out: [URL] = []
        for f in StrataPlusFiles.logFolders { out += ((try? FileManager.default.contentsOfDirectory(at: f, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "log" } }
        return out.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func logs(name: String?, tail: Int) -> Any {
        let files = logFiles()
        guard let name, !name.isEmpty else {
            return files.map { f -> [String: Any] in
                let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                return ["name": f.deletingPathExtension().lastPathComponent, "bytes": v?.fileSize ?? 0, "modified": v?.contentModificationDate as Any]
            }
        }
        guard let f = files.first(where: { $0.deletingPathExtension().lastPathComponent == name }) ?? files.first(where: { $0.lastPathComponent.localizedCaseInsensitiveContains(name) }) else {
            return "No log matching \(name). Logs: " + files.map { $0.deletingPathExtension().lastPathComponent }.joined(separator: ", ")
        }
        let text = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
        return text.components(separatedBy: "\n").suffix(max(1, min(tail, 3000))).joined(separator: "\n")
    }

    /// The last part of every log, for the relay (it keeps the newest 200 KB of each).
    static func logsForUpload(maxEach: Int = 60_000) -> [String: String] {
        var out: [String: String] = [:]
        for f in logFiles() {
            guard let d = try? Data(contentsOf: f) else { continue }
            out[f.deletingPathExtension().lastPathComponent] = String(decoding: d.suffix(maxEach), as: UTF8.self)
        }
        return out
    }

    static func settings(keys: [String]?) -> [String: Any] {
        func pick(_ ud: UserDefaults) -> [String: Any] {
            let all = ud.dictionaryRepresentation()
            if let keys { return all.filter { keys.contains($0.key) } }
            return all.filter { $0.key.hasPrefix("LC") || $0.key.hasPrefix("Strata") || $0.key.hasPrefix("strata") }
        }
        return ["standard": StrataPlusJSON.safe(pick(UserDefaults.standard)), "app_group": StrataPlusJSON.safe(pick(LCUtils.appGroupUserDefault))]
    }

    static func setSetting(_ a: [String: Any]) -> SPResult {
        guard let key = a["key"] as? String, !key.isEmpty, let v = a["value"] else { return .bad("key and value are required") }
        if key.hasPrefix("StrataPlusKey") { return .bad("The relay key can only be changed from the Strata+ page") }
        let ud = (a["group"] as? Bool) == true ? LCUtils.appGroupUserDefault : UserDefaults.standard
        switch (a["type"] as? String) ?? "string" {
        case "bool": guard let b = (v as? Bool) ?? (v as? String).map({ $0 == "true" }) else { return .bad("value must be true/false") }; ud.set(b, forKey: key)
        case "int": guard let i = (v as? Int) ?? (v as? String).flatMap({ Int($0) }) else { return .bad("value must be an integer") }; ud.set(i, forKey: key)
        case "double": guard let d = (v as? Double) ?? (v as? String).flatMap({ Double($0) }) else { return .bad("value must be a number") }; ud.set(d, forKey: key)
        case "delete": ud.removeObject(forKey: key)
        default: ud.set("\(v)", forKey: key)
        }
        return .good("Set \(key). Some settings only take effect after Strata restarts.")
    }

    static func certificateStatus() async -> [String: Any] {
        guard LCSharedUtils.certificatePassword() != nil else { return ["jitless_setup": false, "note": "No certificate imported (JIT-less mode off)"] }
        return await withCheckedContinuation { c in
            var done = false
            _ = LCUtils.validateCertificate { status, date, ou, error in
                if done { return }; done = true
                var r: [String: Any] = ["jitless_setup": true, "status": status == 0 ? "valid" : (status == 1 ? "REVOKED" : "unknown")]
                if let date { r["expires"] = date }
                if let ou { r["team"] = ou }
                if let error { r["error"] = error }
                c.resume(returning: r)
            }
        }
    }
}
