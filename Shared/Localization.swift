import Foundation
import Observation

public enum AppLanguage: String, CaseIterable {
    case system
    case english = "en"
    case simplified = "zh-Hans"
    case traditional = "zh-Hant"

    var title: String {
        switch self {
        case .system: L("Follow System")
        case .english: "English"
        case .simplified: "简体中文"
        case .traditional: "繁體中文"
        }
    }

    var locale: Locale { self == .system ? .autoupdatingCurrent : Locale(identifier: rawValue) }

    private static let bundles: [AppLanguage: Bundle] = {
        #if SWIFT_PACKAGE
        let resources = Bundle.module
        #else
        let resources = Bundle.main
        #endif
        // SwiftPM lowercases .lproj names. Use the spelling in the shipped bundle.
        var result = [AppLanguage: Bundle]()
        for tag in resources.localizations {
            guard let language = allCases.first(where: { $0.rawValue.lowercased() == tag.lowercased() }),
                  let url = resources.url(forResource: tag, withExtension: "lproj") else { continue }
            result[language] = Bundle(url: url)
        }
        #if SWIFT_PACKAGE
        // The CLI's main bundle has no localizations of its own.
        let preferred = Bundle.preferredLocalizations(from: resources.localizations, forPreferences: Locale.preferredLanguages)
        result[.system] = preferred.first.flatMap { resources.url(forResource: $0, withExtension: "lproj") }.flatMap(Bundle.init(url:))
        #else
        result[.system] = resources
        #endif
        return result
    }()

    func string(_ english: String, arguments: [String] = []) -> String {
        let format = Self.bundles[self]?.localizedString(forKey: english, value: english, table: nil) ?? english
        if arguments.isEmpty { return format }
        return String(format: format, arguments: arguments)
    }
}

// Keep the actual value in
// UserDefaults so background callbacks can read it without a second mutable cache.
@Observable public final class LanguageSettings {
    #if SWIFT_PACKAGE
    public static let shared = LanguageSettings(defaults: UserDefaults(suiteName: "local.shenglin.cli")!)
    #else
    public static let shared = LanguageSettings(defaults: .standard)
    #endif
    private let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }

    private var storedLanguage: AppLanguage {
        defaults.string(forKey: "interfaceLanguage").flatMap(AppLanguage.init(rawValue:)) ?? .system
    }

    // On Mac the SwiftUI hosts observe selection once. Tracking every L() in
    // frequently rebuilt rows leaves observers attached until the language changes.
    fileprivate var displayLanguage: AppLanguage {
        #if os(macOS)
        storedLanguage
        #else
        selection
        #endif
    }

    public var selection: AppLanguage {
        get {
            access(keyPath: \.selection)
            return storedLanguage
        }
        set {
            withMutation(keyPath: \.selection) {
                defaults.set(newValue.rawValue, forKey: "interfaceLanguage")
            }
        }
    }
}

/// English is the lookup key and fallback. Only the table provides format strings.
/// Each %@ receives a string so names, codes and ports retain their original spelling.
public func L(_ english: String, _ arguments: Any...) -> String {
    LanguageSettings.shared.displayLanguage.string(english, arguments: arguments.map { String(describing: $0) })
}

/// Live status can outlast a language change. Keep its arguments until display.
struct LocalizedStatus: Equatable, CustomStringConvertible {
    private let english: String
    private let arguments: [String]

    init(_ english: String, _ arguments: Any...) {
        self.english = english
        self.arguments = arguments.map { String(describing: $0) }
    }

    var description: String { LanguageSettings.shared.displayLanguage.string(english, arguments: arguments) }
}
