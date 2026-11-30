import Foundation

/// Localized string from `Localizable.strings`.
func L(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

/// Localized format string (`%1$d`, `%1$@`, ...) from `Localizable.strings` or, for plurals,
/// `Localizable.stringsdict`.
func L(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), locale: Locale.current, arguments: arguments)
}
