import Foundation

public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case en
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja
    case ko
    case ar

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return L10n.tr("settings.language.system")
        case .en: return "English"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .ar: return "العربية"
        }
    }

    public var locale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        case .en: return Locale(identifier: "en")
        case .zhHans: return Locale(identifier: "zh-Hans")
        case .zhHant: return Locale(identifier: "zh-Hant")
        case .ja: return Locale(identifier: "ja")
        case .ko: return Locale(identifier: "ko")
        case .ar: return Locale(identifier: "ar")
        }
    }

    public var resolvedCode: String {
        switch self {
        case .en:
            return "en"
        case .zhHans:
            return "zh-Hans"
        case .zhHant:
            return "zh-Hant"
        case .ja:
            return "ja"
        case .ko:
            return "ko"
        case .ar:
            return "ar"
        case .system:
            let preferred = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en"
            let lower = preferred.lowercased()
            if lower.hasPrefix("zh") {
                if lower.contains("hant") || lower.contains("tw") || lower.contains("hk") || lower.contains("mo") {
                    return "zh-Hant"
                }
                return "zh-Hans"
            }
            if lower.hasPrefix("ja") {
                return "ja"
            }
            if lower.hasPrefix("ko") {
                return "ko"
            }
            if lower.hasPrefix("ar") {
                return "ar"
            }
            return "en"
        }
    }

    public var isRTL: Bool {
        Locale.Language(identifier: resolvedCode).characterDirection == .rightToLeft
    }
}

public enum L10n {
    public static let languageDefaultsKey = "reloc.language"

    private struct CacheState {
        let language: AppLanguage
        let resolvedCode: String
        let isRTL: Bool
        let bundle: Bundle
        let locale: Locale
    }

    private static let cacheLock = NSLock()
    private static var cachedState: CacheState?
    private static var localeObserverInstalled = false

    private static func resolvedState() -> CacheState {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if !localeObserverInstalled {
            localeObserverInstalled = true
            NotificationCenter.default.addObserver(
                forName: NSLocale.currentLocaleDidChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                invalidateCache()
            }
        }
        if let cachedState {
            return cachedState
        }
        let lang: AppLanguage
        if let raw = UserDefaults.standard.string(forKey: languageDefaultsKey),
           let parsed = AppLanguage(rawValue: raw) {
            lang = parsed
        } else {
            lang = .system
        }
        let code = lang.resolvedCode
        let bundle: Bundle
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let loaded = Bundle(path: path) {
            bundle = loaded
        } else {
            bundle = .main
        }
        let state = CacheState(
            language: lang,
            resolvedCode: code,
            isRTL: lang.isRTL,
            bundle: bundle,
            locale: lang.locale
        )
        cachedState = state
        return state
    }

    public static func invalidateCache() {
        cacheLock.lock()
        cachedState = nil
        cacheLock.unlock()
    }

    public static var currentLanguage: AppLanguage {
        resolvedState().language
    }

    public static var resolvedLanguageCode: String {
        resolvedState().resolvedCode
    }

    public static var isRTL: Bool {
        resolvedState().isRTL
    }

    public static var isChinese: Bool {
        resolvedLanguageCode.lowercased().hasPrefix("zh")
    }

    public static var nominatimAcceptLanguage: String {
        switch resolvedLanguageCode {
        case "zh-Hans": return "zh-CN,zh,en"
        case "zh-Hant": return "zh-TW,zh-HK,zh-Hant,zh,en"
        case "ja": return "ja,en"
        case "ko": return "ko,en"
        case "ar": return "ar,en"
        default: return "en"
        }
    }

    public static var bigDataCloudLanguage: String {
        switch resolvedLanguageCode {
        case "zh-Hans": return "zh"
        case "zh-Hant": return "zh-Hant"
        case "ja": return "ja"
        case "ko": return "ko"
        case "ar": return "ar"
        default: return "en"
        }
    }

    public static var activeBundle: Bundle {
        resolvedState().bundle
    }

    public static func tr(_ key: String) -> String {
        resolvedState().bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    public static func format(_ key: String, _ args: CVarArg...) -> String {
        let state = resolvedState()
        let template = state.bundle.localizedString(forKey: key, value: nil, table: nil)
        return String(format: template, locale: state.locale, arguments: args)
    }

    /// Normalizes localized digits (Arabic-Indic / Extended Arabic-Indic / fullwidth) and decimal/minus punctuation into ASCII,
    /// while stripping invisible BiDi control marks pasted from RTL apps or web pages.
    public static func normalizeNumericString(_ raw: String) -> String {
        var out = String()
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069:
                continue
            case 0x0660...0x0669:
                out.unicodeScalars.append(UnicodeScalar(0x30 + (scalar.value - 0x0660))!)
            case 0x06F0...0x06F9:
                out.unicodeScalars.append(UnicodeScalar(0x30 + (scalar.value - 0x06F0))!)
            case 0xFF10...0xFF19:
                out.unicodeScalars.append(UnicodeScalar(0x30 + (scalar.value - 0xFF10))!)
            case 0x066B, 0xFF0E:
                out.append(".")
            case 0x2212, 0xFF0D:
                out.append("-")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    public static func parseDouble(_ raw: String) -> Double? {
        var trimmed = normalizeNumericString(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains(".") {
            var commaCount = 0
            for ch in trimmed where ch == "," {
                commaCount += 1
            }
            if commaCount == 1 {
                trimmed = trimmed.replacingOccurrences(of: ",", with: ".")
            }
        }
        return Double(trimmed)
    }
}
