//
//  StrataPlusCore.swift
//  Strata+ by hihellohejo: shared helpers (logging, files, JSON, HTTP).
//

import Foundation
import CryptoKit

enum StrataPlusVersion {
    static let number = "1.0"
    static let display = "Strata+ " + number
}

/// Strata+'s own log, kept in memory and in Documents/GameMenuLogs/StrataPlus.log so Claude can read it.
enum StrataPlusLog {
    private static let lock = NSLock()
    private static var lines: [String] = []
    static func add(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "[\(f.string(from: Date()))] \(s)"
        lock.lock(); lines.append(line); if lines.count > 400 { lines.removeFirst(lines.count - 400) }; lock.unlock()
        NSLog("[Strata+] %@", s)
        let url = StrataPlusFiles.logsFolder.appendingPathComponent("StrataPlus.log")
        if let d = (line + "\n").data(using: .utf8) {
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() }
            else { try? d.write(to: url) }
        }
    }
    static func recent(_ n: Int = 60) -> [String] { lock.lock(); defer { lock.unlock() }; return Array(lines.suffix(n)) }
}

enum StrataPlusFiles {
    /// Where GameMenu / EggMenu / the updater write their logs (they find it from their own Tweaks path).
    static var logsFolder: URL {
        let u = LCPath.docPath.appendingPathComponent("GameMenuLogs")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var logFolders: [URL] {
        var a = [LCPath.docPath.appendingPathComponent("GameMenuLogs")]
        let g = LCPath.lcGroupDocPath.appendingPathComponent("GameMenuLogs")
        if g.standardizedFileURL.path != a[0].standardizedFileURL.path { a.append(g) }
        return a
    }
    static var tweakRoots: [URL] {
        var a = [LCPath.tweakPath]
        if LCPath.lcGroupTweakPath.standardizedFileURL.path != LCPath.tweakPath.standardizedFileURL.path { a.append(LCPath.lcGroupTweakPath) }
        return a
    }
    /// Every .dylib (and .dylib.disabled) in the tweak roots and their direct subfolders.
    static func allTweakFiles() -> [URL] {
        let fm = FileManager.default
        var out: [URL] = []
        for root in tweakRoots {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for it in items {
                let isDir = (try? it.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir && !it.lastPathComponent.hasSuffix(".framework") {
                    for sub in (try? fm.contentsOfDirectory(at: it, includingPropertiesForKeys: nil)) ?? [] where isTweakName(sub.lastPathComponent) { out.append(sub) }
                } else if isTweakName(it.lastPathComponent) { out.append(it) }
            }
        }
        return out
    }
    static func isTweakName(_ n: String) -> Bool { n.hasSuffix(".dylib") || n.hasSuffix(".dylib.disabled") }
    static func isEnabled(_ u: URL) -> Bool { u.lastPathComponent.hasSuffix(".dylib") }

    /// Resolves a path the phone was asked about, refusing anything outside Strata's Documents folders.
    static func safeURL(_ rel: String) -> URL? {
        let roots = [LCPath.docPath, LCPath.lcGroupDocPath].map { $0.standardizedFileURL.path }
        let candidate: URL
        if rel.hasPrefix("/") { candidate = URL(fileURLWithPath: rel) } else { candidate = LCPath.docPath.appendingPathComponent(rel) }
        let p = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        for r in roots { if p == r || p.hasPrefix(r + "/") { return URL(fileURLWithPath: p) } }
        return nil
    }
    static func relative(_ u: URL) -> String {
        let p = u.standardizedFileURL.path
        for r in [LCPath.docPath, LCPath.lcGroupDocPath].map({ $0.standardizedFileURL.path }) where p.hasPrefix(r + "/") { return String(p.dropFirst(r.count + 1)) }
        return p
    }
    static func sha256(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    static func isDylib(_ d: Data) -> Bool {
        guard d.count > 32 else { return false }
        let magic = d.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self) }
        let type = d.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self) }
        return magic == 0xfeedfacf && type == 6   // MH_MAGIC_64, MH_DYLIB
    }
    /// Swaps a file's contents in one step (new inode, so Strata re-checks and re-signs it before the next launch).
    static func atomicReplace(_ dest: URL, with data: Data) throws {
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".strataplus-\(UUID().uuidString).tmp")
        try data.write(to: tmp)
        if FileManager.default.fileExists(atPath: dest.path) {
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: dest)
        }
    }
}

enum StrataPlusHTTP {
    static func session(timeout: TimeInterval) -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = timeout
        c.timeoutIntervalForResource = timeout + 10
        return URLSession(configuration: c)
    }
    static func get(_ url: URL, timeout: TimeInterval = 20) async throws -> Data {
        let (d, r) = try await session(timeout: timeout).data(from: url)
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw "HTTP \(code) from \(url.host ?? "server")" }
        return d
    }
    static func postJSON(_ url: URL, _ body: Any, timeout: TimeInterval = 20) async throws -> (Int, Any?) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: StrataPlusJSON.safe(body))
        let (d, r) = try await session(timeout: timeout).data(for: req)
        return ((r as? HTTPURLResponse)?.statusCode ?? 0, try? JSONSerialization.jsonObject(with: d))
    }
}

enum StrataPlusJSON {
    /// Makes any value safe for JSONSerialization.
    static func safe(_ v: Any?) -> Any {
        guard let v else { return NSNull() }
        switch v {
        case let s as String: return s
        case let b as Bool: return b
        case let n as NSNumber: return n
        case let i as Int: return i
        case let d as Double: return d.isFinite ? d : 0
        case let date as Date: return ISO8601DateFormatter().string(from: date)
        case let data as Data: return "<\(data.count) bytes>"
        case let u as URL: return u.absoluteString
        case let a as [Any]: return a.map { safe($0) }
        case let dict as [String: Any]: return dict.mapValues { safe($0) }
        case let dict as NSDictionary:
            var o: [String: Any] = [:]; for (k, val) in dict { o["\(k)"] = safe(val) }; return o
        case let arr as NSArray: return arr.map { safe($0) }
        default: return "\(v)"
        }
    }
    static func string(_ v: Any) -> String {
        if let s = v as? String { return s }
        guard let d = try? JSONSerialization.data(withJSONObject: safe(v), options: [.prettyPrinted, .sortedKeys]) else { return "\(v)" }
        return String(data: d, encoding: .utf8) ?? "\(v)"
    }
}
