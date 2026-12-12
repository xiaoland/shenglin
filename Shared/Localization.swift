import Foundation

#if SWIFT_PACKAGE
// A CLI has no localized main bundle. Let Foundation match the user's language list
// against the resource bundle itself, including region and script preferences.
private let messages: Bundle = {
    let resources = Bundle.module
    let language = Bundle.preferredLocalizations(
        from: resources.localizations, forPreferences: Locale.preferredLanguages
    ).first ?? "en"
    return Bundle(url: resources.bundleURL.appendingPathComponent("\(language).lproj")) ?? resources
}()
#else
private let messages = Bundle.main
#endif

/// English is the lookup key and fallback. Only the table provides format strings.
/// Each %@ receives a string so names, codes and ports retain their original spelling.
public func L(_ english: String, _ arguments: Any...) -> String {
    let format = messages.localizedString(forKey: english, value: english, table: nil)
    if arguments.isEmpty { return format }
    return String(format: format, arguments: arguments.map { String(describing: $0) })
}
