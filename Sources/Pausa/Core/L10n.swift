import Foundation

/// App language. `.system` follows macOS preferred languages.
/// Strings are looked up by semantic key (`L("menu.quit")`); the text itself is in App/strings.json.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, zhHans = "zh-Hans", zhHant = "zh-Hant", en, es, ru, fr, vi, th, de, ja, uk
    var id: String { rawValue }

    /// Shown in the picker in its own language (system row is translated).
    var nativeName: String {
        switch self {
        case .system: return L("language.system")
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "English"
        case .es: return "Español"
        case .ru: return "Русский"
        case .fr: return "Français"
        case .vi: return "Tiếng Việt"
        case .th: return "ภาษาไทย"
        case .de: return "Deutsch"
        case .ja: return "日本語"
        case .uk: return "Українська"
        }
    }

    /// Debug-only override (e.g. `--render-settings out.png --lang ru`); never persisted.
    static var override: AppLanguage?

    private final class SystemLanguageCache: @unchecked Sendable {
        let lock = NSLock()
        var cached: AppLanguage?
        var observing = false
    }
    private static let sysCache = SystemLanguageCache()

    private static let cachedLocales: [AppLanguage: Locale] = {
        var map: [AppLanguage: Locale] = [:]
        for l in AppLanguage.allCases where l != .system {
            map[l] = Locale(identifier: l.rawValue)
        }
        return map
    }()

    private static func resolvedSystemLanguage() -> AppLanguage {
        sysCache.lock.lock()
        if !sysCache.observing {
            sysCache.observing = true
            NotificationCenter.default.addObserver(
                forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil
            ) { _ in
                sysCache.lock.lock()
                sysCache.cached = nil
                sysCache.lock.unlock()
            }
        }
        if let hit = sysCache.cached {
            sysCache.lock.unlock()
            return hit
        }
        sysCache.lock.unlock()

        let resolved = fromSystem(Locale.preferredLanguages)
        sysCache.lock.lock()
        sysCache.cached = resolved
        sysCache.lock.unlock()
        return resolved
    }

    /// The concrete language in effect right now (never `.system`).
    static var current: AppLanguage {
        let chosen = override ?? Settings.shared.language
        return chosen == .system ? resolvedSystemLanguage() : chosen
    }

    static func fromSystem(_ preferred: [String]) -> AppLanguage {
        for id in preferred {
            let p = id.lowercased()
            if p.hasPrefix("zh") {
                let trad = ["zh-hant", "zh-tw", "zh-hk", "zh-mo"].contains { p.hasPrefix($0) }
                return trad ? .zhHant : .zhHans
            }
            let primary = p.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? p
            if let match = AppLanguage.allCases.first(where: { $0 != .system && $0.rawValue.lowercased() == primary }) {
                return match
            }
        }
        return .en
    }

    /// For SwiftUI `.environment(\.locale, AppLanguage.current.locale)`: picks PingFang TC glyphs for zh-Hant etc.
    var locale: Locale {
        let concrete = self == .system ? AppLanguage.current : self
        return Self.cachedLocales[concrete] ?? Locale(identifier: concrete.rawValue)
    }
}

/// The name the app shows for itself. The dev build (App/build-app.sh DEV=1) says "Pausa Dev" where
/// the app names itself (menu bar, window titles, About, Quit), so it can't be mistaken for the
/// installed Pausa running next to it. Sentences keep 「Pausa」, so screenshots match the release.
#if PAUSA_DEV
let appName = "Pausa Dev"
#else
let appName = "Pausa"
#endif

/// The text for `key` (e.g. "stats.footnote") in the current language. Missing language -> zh-Hans,
/// missing key -> the key itself (logged in debug builds; scripts/check-strings.py catches it first).
func L(_ key: String, _ args: CVarArg...) -> String {
    let lang = AppLanguage.current
    #if DEBUG
    if L10nTables.zhHans[key] == nil { NSLog("Pausa: no string for key %@", key) }
    #endif
    let fmt = L10nTables.lookup(key, language: lang) ?? key
    return args.isEmpty ? fmt : String(format: fmt, locale: lang.locale, arguments: args)
}

/// CLDR cardinal plural categories for the 11 app languages (what a stringsdict would pick).
/// Keys: "key.one" / ".few" / ".many" / ".other"; missing categories fall back to ".other".
enum Plural {
    static func category(_ n: Int, _ lang: AppLanguage) -> String {
        switch lang {
        case .en, .es, .de: return n == 1 ? "one" : "other"
        case .fr: return n == 0 || n == 1 ? "one" : "other"
        case .ru, .uk:
            let m10 = n % 10, m100 = n % 100
            if m10 == 1 && m100 != 11 { return "one" }
            if (2...4).contains(m10) && !(12...14).contains(m100) { return "few" }
            return "many"
        default: return "other"   // zh-Hans, zh-Hant, ja, vi, th: no plural forms
        }
    }
    static func pick(_ key: String, _ n: Int) -> String {
        let lang = AppLanguage.current
        let table = L10nTables.table(for: lang)
        return table["\(key).\(category(n, lang))"] ?? table["\(key).other"]
            ?? L10nTables.zhHans["\(key).other"] ?? key
    }
}

/// Every UI string lives in App/strings.json (copied into Resources by App/build-app.sh):
/// `{ "<page>.<name>": { "zh-Hans": "...", "zh-Hant": "...", "en": "...", ... } }`, keys sorted, so a
/// page's strings sit together. Code calls L("<key>"); edit the copy in the JSON, not here.
/// Plurals: "<key>.one" / ".few" / ".many" / ".other" (see `Plural`). scripts/check-strings.py checks
/// that every key has all 11 languages, format specifiers match, and no key is unused or missing.
///
/// Only the active language table (plus `zh-Hans` fallback) is materialized in memory during normal runs;
/// switching languages swaps the active slice without keeping 9 unused locales resident in heap.
enum L10nTables {
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var zhFallback: [String: String]?
        var activeLang: AppLanguage?
        var activeTable: [String: String] = [:]
    }
    private static let storage = Storage()

    private static var stringsURL: URL? {
        let urls = [Bundle.main.url(forResource: "strings", withExtension: "json"),
                    URL(fileURLWithPath: "App/strings.json")].compactMap { $0 }   // 2nd: `swift run` from the repo
        return urls.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func loadLanguages(_ wanted: Set<AppLanguage>) -> [AppLanguage: [String: String]] {
        guard let url = stringsURL,
              let data = try? Data(contentsOf: url),
              let rows = try? JSONDecoder().decode([String: [String: String]].self, from: data) else {
            NSLog("Pausa: strings.json not found, showing source strings")
            return [:]
        }
        var tables: [AppLanguage: [String: String]] = [:]
        for l in wanted { tables[l] = Dictionary(minimumCapacity: rows.count) }
        for (key, row) in rows {
            for l in wanted {
                if let text = row[l.rawValue] {
                    tables[l, default: [:]][key] = text
                }
            }
        }
        return tables
    }

    static func table(for lang: AppLanguage) -> [String: String] {
        let concrete = lang == .system ? AppLanguage.current : lang
        storage.lock.lock()
        if concrete == .zhHans, let zh = storage.zhFallback {
            storage.lock.unlock()
            return zh
        }
        if storage.activeLang == concrete, storage.zhFallback != nil {
            let hit = storage.activeTable
            storage.lock.unlock()
            return hit
        }
        let needZh = storage.zhFallback == nil
        storage.lock.unlock()

        var wanted: Set<AppLanguage> = [concrete]
        if needZh { wanted.insert(.zhHans) }
        let loaded = loadLanguages(wanted)

        storage.lock.lock()
        if storage.zhFallback == nil {
            storage.zhFallback = loaded[.zhHans] ?? [:]
        }
        let table = (concrete == .zhHans) ? (storage.zhFallback ?? [:]) : (loaded[concrete] ?? [:])
        if concrete != .zhHans {
            storage.activeLang = concrete
            storage.activeTable = table
        }
        storage.lock.unlock()
        return table
    }

    static func lookup(_ key: String, language lang: AppLanguage) -> String? {
        let primary = table(for: lang)
        if let v = primary[key] { return v }
        return lang == .zhHans ? nil : zhHans[key]
    }

    static var zhHans: [String: String] { table(for: .zhHans) }

    /// Full table across all languages (loaded on demand for debug verification tools only).
    static var all: [AppLanguage: [String: String]] {
        loadLanguages(Set(AppLanguage.allCases.filter { $0 != .system }))
    }
}
