import Foundation
import PausaCore

/// Stats on this Mac only: one JSON object per line in ~/Library/Application Support/Pausa/breaks.jsonl
/// (Pausa Dev/breaks.jsonl in the dev build), either a break (`BreakRecord`) or a closed work span (`WorkSpan`).
/// Rows past `keepDays` are dropped on read and at launch.
///
/// Each newly written row carries `"row": "break" | "work"` alongside flat fields so old and new builds
/// remain mutually compatible, and `snapshot(now:)` reads, prunes and decodes both row types in one pass.
///
/// The open work span is checkpointed to work-open.json beside it, every few minutes and replaced each
/// time, so the log itself stays append-only. After a crash the next launch appends it as closed at its
/// last checkpoint: at most one checkpoint interval is lost.
final class BreakLog {
    static let keepDays = 30
    static let shared = BreakLog()

    private enum RowTag: String, Codable { case `break`, work }

    private struct TaggedBreak: Encodable {
        let row = RowTag.break
        let start: Date
        let kind: BreakKind
        let planned: Double
        let result: BreakResult
        let appBundleID: String?
        let appName: String?
        let redeemed: Bool?
        init(_ r: BreakRecord) {
            start = r.start; kind = r.kind; planned = r.planned; result = r.result
            appBundleID = r.appBundleID; appName = r.appName
            redeemed = r.redeemed ? true : nil
        }
    }

    private struct TaggedWork: Encodable {
        let row = RowTag.work
        let start: Date
        let end: Date
        let isHold: Bool?
        init(_ w: WorkSpan) {
            start = w.start; end = w.end
            isHold = w.isHold ? true : nil
        }
    }

    /// Decodes both tagged (`"row"`) and legacy untagged JSONL lines in a single pass.
    private struct DecodedRow: Decodable {
        var row: RowTag?
        var start: Date
        var end: Date?
        var kind: BreakKind?
        var planned: Double?
        var result: BreakResult?
        var appBundleID: String?
        var appName: String?
        var redeemed: Bool?
        var isHold: Bool?

        enum Parsed {
            case breakRecord(BreakRecord, agedAt: Date)
            case workSpan(WorkSpan, agedAt: Date)
        }

        var parsed: Parsed? {
            switch row {
            case .break:
                guard let kind, let planned, let result else { return nil }
                return .breakRecord(BreakRecord(start: start, kind: kind, planned: planned, result: result,
                                                appBundleID: appBundleID, appName: appName,
                                                redeemed: redeemed ?? false), agedAt: start)
            case .work:
                guard let end else { return nil }
                return .workSpan(WorkSpan(start: start, end: end, isHold: isHold ?? false), agedAt: end)
            case nil:
                if let kind, let planned, let result {
                    return .breakRecord(BreakRecord(start: start, kind: kind, planned: planned, result: result,
                                                    appBundleID: appBundleID, appName: appName,
                                                    redeemed: redeemed ?? false), agedAt: start)
                }
                if let end {
                    return .workSpan(WorkSpan(start: start, end: end, isHold: isHold ?? false), agedAt: end)
                }
                return nil
            }
        }
    }

    private struct DayAppKey: Hashable {
        let day: Date
        let bundleID: String
    }

    private let url: URL
    private let openURL: URL
    private let appsURL: URL
    private let ignoreDryRun: Bool
    private let calendar: Calendar
    private static let skippedNeedle = Data("skipped".utf8)
    private static let fallbackISOFormatter: ISO8601DateFormatter = ISO8601DateFormatter()
    private static let fallbackISOLock = NSLock()

    /// Fast UTC ISO-8601 parser (`YYYY-MM-DDTHH:MM:SSZ` via integer civil-day math, ~200x faster
    /// than `ISO8601DateFormatter`), with automatic fallback for fractional seconds or timezone offsets.
    private static func parseISO8601(_ str: String) -> Date? {
        let utf8 = Array(str.utf8)
        if utf8.count == 20,
           utf8[4] == 0x2D, utf8[7] == 0x2D, utf8[10] == 0x54,
           utf8[13] == 0x3A, utf8[16] == 0x3A, utf8[19] == 0x5A {
            @inline(__always) func d2(_ i: Int) -> Int? {
                let a = Int(utf8[i]) - 48, b = Int(utf8[i + 1]) - 48
                guard (0...9).contains(a), (0...9).contains(b) else { return nil }
                return a * 10 + b
            }
            if let yHi = d2(0), let yLo = d2(2), let mo = d2(5), let da = d2(8),
               let hr = d2(11), let mi = d2(14), let sc = d2(17),
               (1...12).contains(mo), (1...31).contains(da),
               (0...23).contains(hr), (0...59).contains(mi), (0...59).contains(sc) {
                let y = yHi * 100 + yLo
                let yr = y - (mo <= 2 ? 1 : 0)
                let era = (yr >= 0 ? yr : yr - 399) / 400
                let yoe = yr - era * 400
                let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + da - 1
                let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
                let days = era * 146097 + doe - 719468
                let secs = Double(days) * 86_400 + Double(hr * 3600 + mi * 60 + sc)
                return Date(timeIntervalSince1970: secs)
            }
        }
        fallbackISOLock.lock()
        defer { fallbackISOLock.unlock() }
        return fallbackISOFormatter.date(from: str)
    }

    /// Fast UTC ISO-8601 formatter matching `JSONEncoder.DateEncodingStrategy.iso8601` byte-for-byte.
    private static func formatISO8601(_ date: Date) -> String {
        let totalSecs = Int64(floor(date.timeIntervalSince1970))
        var days = totalSecs / 86_400
        var rem = totalSecs % 86_400
        if rem < 0 { rem += 86_400; days -= 1 }
        let z = days + 719468
        let era = (z >= 0 ? z : z - 146096) / 146097
        let doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let yBase = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = Int(doy - (153 * mp + 2) / 5 + 1)
        let m = Int(mp + (mp < 10 ? 3 : -9))
        let y = Int(yBase + (m <= 2 ? 1 : 0))
        let hr = Int(rem / 3600)
        let mi = Int((rem % 3600) / 60)
        let sc = Int(rem % 60)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, hr, mi, sc)
    }

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, enc in
            var c = enc.singleValueContainer()
            try c.encode(BreakLog.formatISO8601(date))
        }
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let c = try dec.singleValueContainer()
            let s = try c.decode(String.self)
            guard let date = BreakLog.parseISO8601(s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid ISO8601 date: \(s)")
            }
            return date
        }
        return d
    }()
    private var appBuffer: [DayAppKey: (name: String, seconds: Double)] = [:]
    private var appDirty = false
    private var directoryReady = false
    private var cachedDayBounds: (start: Date, end: Date)?
    private(set) var mutationVersion: UInt64 = 0
    private var cachedSnapshotEntry: (version: UInt64, cut: Date, breaks: [BreakRecord], work: [WorkSpan])?

    private var canWrite: Bool { ignoreDryRun || !Settings.dryRun }

    init(url: URL = BreakLog.defaultURL, now: Date = Date(), calendar: Calendar = .current, ignoreDryRun: Bool = false) {
        self.url = url
        self.openURL = url.deletingLastPathComponent().appendingPathComponent("work-open.json")
        self.appsURL = url.deletingLastPathComponent().appendingPathComponent("apps.json")
        self.calendar = calendar
        self.ignoreDryRun = ignoreDryRun
        loadAppUsage(now: now)
        recoverOpenSpan()
        _ = snapshot(now: now)
    }

    private func ensureDirectory() {
        guard !directoryReady else { return }
        if (try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil {
            directoryReady = true
        }
    }

    private func fastStartOfDay(for date: Date) -> Date {
        if let b = cachedDayBounds, date >= b.start, date < b.end {
            return b.start
        }
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        cachedDayBounds = (start, end)
        return start
    }

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(appName, isDirectory: true).appendingPathComponent("breaks.jsonl")
    }

    func append(_ r: BreakRecord) { appendLine(TaggedBreak(r)) }
    func append(_ w: WorkSpan) { appendLine(TaggedWork(w)); try? FileManager.default.removeItem(at: openURL) }

    /// Marks the most recent unredeemed skipped break within `window` seconds as `redeemed = true`
    /// when a break of matching or higher tier (`completedKind == .long || r.kind == .short`) completes.
    /// Fast path: scans backwards over raw slices containing `"skipped"` first so the common case
    /// (no recent skip to redeem) returns without decoding or rewriting the whole 30-day log.
    @discardableResult
    func redeemRecentSkip(by completedKind: BreakKind, at now: Date, window: TimeInterval = 300) -> Bool {
        guard canWrite, let data = try? Data(contentsOf: url), !data.isEmpty else { return false }
        let rawLines = data.split(separator: 0x0A)
        let cut = Stats.keepFrom(now: now, days: Self.keepDays, calendar: calendar)

        var targetLineIndex: Int?
        var targetRecord: BreakRecord?
        for i in rawLines.indices.reversed() {
            let slice = rawLines[i]
            guard slice.range(of: Self.skippedNeedle) != nil else { continue }
            guard let decoded = try? decoder.decode(DecodedRow.self, from: slice),
                  case .breakRecord(let r, let agedAt)? = decoded.parsed,
                  agedAt >= cut else { continue }
            if r.result == .skipped, !r.redeemed,
               completedKind == .long || r.kind == .short {
                let elapsed = now.timeIntervalSince(r.start)
                if elapsed >= -5 && elapsed <= window + r.planned {
                    targetLineIndex = i
                    targetRecord = r
                    break
                }
            }
        }
        guard let idx = targetLineIndex, var row = targetRecord else {
            return false
        }
        row.redeemed = true
        guard let updatedLine = try? encoder.encode(TaggedBreak(row)) else { return false }

        var body = Data()
        body.reserveCapacity(data.count + 32)
        for i in rawLines.indices {
            if i == idx {
                body.append(updatedLine)
                body.append(0x0A)
            } else {
                body.append(contentsOf: rawLines[i])
                body.append(0x0A)
            }
        }
        ensureDirectory()
        try? body.write(to: url, options: .atomic)
        mutationVersion &+= 1
        cachedSnapshotEntry = nil
        return true
    }

    /// The span still running, as of now. Replaces the previous checkpoint.
    func checkpoint(_ w: WorkSpan) {
        guard canWrite, let data = try? encoder.encode(w) else { return }
        ensureDirectory()
        try? data.write(to: openURL, options: .atomic)
    }

    private func recoverOpenSpan() {
        guard let data = try? Data(contentsOf: openURL) else { return }
        if let w = try? decoder.decode(WorkSpan.self, from: data), w.end > w.start { appendLine(TaggedWork(w)) }
        try? FileManager.default.removeItem(at: openURL)
    }

    private func appendLine<T: Encodable>(_ r: T) {
        guard canWrite, var line = try? encoder.encode(r) else { return }
        line.append(0x0A)
        ensureDirectory()
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd(); try? h.write(contentsOf: line)
        } else {
            directoryReady = false
            ensureDirectory()
            try? line.write(to: url, options: .atomic)
        }
        mutationVersion &+= 1
        cachedSnapshotEntry = nil
    }

    /// Reads `breaks.jsonl` once, drops corrupt or expired rows (> `keepDays`), rewrites atomically only
    /// if any rows were dropped, and returns both breaks and work spans from that single pass.
    func snapshot(now: Date = Date()) -> (breaks: [BreakRecord], work: [WorkSpan]) {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return ([], []) }
        let rawLines = data.split(separator: 0x0A)
        let cut = Stats.keepFrom(now: now, days: Self.keepDays, calendar: calendar)
        var breaks: [BreakRecord] = []
        var work: [WorkSpan] = []
        var kept: [Data.SubSequence] = []
        kept.reserveCapacity(rawLines.count)

        for slice in rawLines {
            guard let decoded = try? decoder.decode(DecodedRow.self, from: slice),
                  let parsed = decoded.parsed else { continue }
            switch parsed {
            case .breakRecord(let r, let agedAt):
                guard agedAt >= cut else { continue }
                breaks.append(r)
                kept.append(slice)
            case .workSpan(let w, let agedAt):
                guard agedAt >= cut else { continue }
                work.append(w)
                kept.append(slice)
            }
        }

        if canWrite, kept.count != rawLines.count {
            var body = Data()
            for slice in kept {
                body.append(contentsOf: slice)
                body.append(0x0A)
            }
            ensureDirectory()
            try? body.write(to: url, options: .atomic)
        }
        return (breaks, work)
    }

    /// Versioned in-memory snapshot used while the Stats tab is open so per-minute live refreshes avoid
    /// re-reading and ISO8601-decoding `breaks.jsonl` when no rows were appended or redeemed.
    func cachedSnapshot(now: Date = Date()) -> (breaks: [BreakRecord], work: [WorkSpan]) {
        let cut = Stats.keepFrom(now: now, days: Self.keepDays, calendar: calendar)
        if let hit = cachedSnapshotEntry, hit.version == mutationVersion, hit.cut == cut {
            return (hit.breaks, hit.work)
        }
        let fresh = snapshot(now: now)
        cachedSnapshotEntry = (version: mutationVersion, cut: cut, breaks: fresh.breaks, work: fresh.work)
        return fresh
    }

    var hasCachedSnapshotForTest: Bool { cachedSnapshotEntry != nil }

    func releaseCachedSnapshot() {
        cachedSnapshotEntry = nil
    }

    func all(now: Date = Date()) -> [BreakRecord] { snapshot(now: now).breaks }
    func work(now: Date = Date()) -> [WorkSpan] { snapshot(now: now).work }

    private func loadAppUsage(now: Date) {
        guard let data = try? Data(contentsOf: appsURL),
              let rows = try? decoder.decode([AppUsageRecord].self, from: data) else { return }
        let cut = Stats.keepFrom(now: now, days: Self.keepDays, calendar: calendar)
        var pruned = false
        for r in rows where r.seconds > 0 && !r.bundleID.isEmpty {
            let day = fastStartOfDay(for: r.day)
            guard day >= cut else { pruned = true; continue }
            let key = DayAppKey(day: day, bundleID: r.bundleID)
            let prev = appBuffer[key]
            appBuffer[key] = (r.appName.isEmpty ? (prev?.name ?? r.bundleID) : r.appName, (prev?.seconds ?? 0) + r.seconds)
        }
        if pruned { appDirty = true; flushAppUsage(now: now) }
    }

    func recordAppUsage(bundleID: String, appName: String, seconds: Double, at date: Date) {
        guard seconds > 0, !bundleID.isEmpty else { return }
        let day = fastStartOfDay(for: date)
        let key = DayAppKey(day: day, bundleID: bundleID)
        let prev = appBuffer[key]
        appBuffer[key] = (appName.isEmpty ? (prev?.name ?? bundleID) : appName, (prev?.seconds ?? 0) + seconds)
        appDirty = true
    }

    func subtractAppUsage(bundleID: String, seconds: Double, at date: Date) {
        guard seconds > 0, !bundleID.isEmpty else { return }
        let key = DayAppKey(day: fastStartOfDay(for: date), bundleID: bundleID)
        guard let prev = appBuffer[key] else { return }
        let left = prev.seconds - seconds
        if left <= 0.001 {
            appBuffer.removeValue(forKey: key)
        } else {
            appBuffer[key] = (prev.name, left)
        }
        appDirty = true
    }

    func flushAppUsage(now: Date = Date()) {
        guard canWrite, appDirty else { return }
        let cut = Stats.keepFrom(now: now, days: Self.keepDays, calendar: calendar)
        appBuffer = appBuffer.filter { $0.key.day >= cut }
        let records = appBuffer.map {
            AppUsageRecord(day: $0.key.day, bundleID: $0.key.bundleID, appName: $0.value.name, seconds: $0.value.seconds)
        }
        guard let data = try? encoder.encode(records) else { return }
        ensureDirectory()
        try? data.write(to: appsURL, options: .atomic)
        appDirty = false
    }

    func appUsage(now: Date = Date()) -> [AppUsageRecord] {
        let cut = Stats.keepFrom(now: now, days: Self.keepDays, calendar: calendar)
        return appBuffer.compactMap { entry in
            guard entry.key.day >= cut else { return nil }
            return AppUsageRecord(day: entry.key.day, bundleID: entry.key.bundleID, appName: entry.value.name, seconds: entry.value.seconds)
        }
    }

    func clear() {
        appBuffer.removeAll()
        appDirty = false
        directoryReady = false
        mutationVersion &+= 1
        cachedSnapshotEntry = nil
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: openURL)
        try? FileManager.default.removeItem(at: appsURL)
    }

    /// The old per-day short-break counter (`DailyCount`) wrote one UserDefaults key a day and never read it.
    /// Runs once per domain and records a marker so subsequent launches skip materializing `dictionaryRepresentation()`.
    static func removeLegacyKeys(defaults ud: UserDefaults = PausaDefaults.store) {
        guard !ud.bool(forKey: DefaultsKey.didRemoveLegacyShortCountKeys) else { return }
        for k in ud.dictionaryRepresentation().keys where k.hasPrefix(DefaultsKey.legacyShortCountPrefix) {
            ud.removeObject(forKey: k)
        }
        ud.set(true, forKey: DefaultsKey.didRemoveLegacyShortCountKeys)
    }
}
