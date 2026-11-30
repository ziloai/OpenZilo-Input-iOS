import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Port of Input's `permitsDictation`. iOS never shows third-party keyboards in secure text
/// fields, but the checks stay explicit so ring audio is never processed for private fields.
///
/// - Parameters:
///   - hasFocusedField: whether the host app currently has an editable text input.
///   - isSecureTextEntry: `UITextInputTraits.isSecureTextEntry`.
///   - isPrivateContentType: whether the field's content type is a password, one-time code or
///     payment card field (see `isPrivateTextContentType`).
public func permitsDictation(hasFocusedField: Bool, isSecureTextEntry: Bool, isPrivateContentType: Bool) -> Bool {
    hasFocusedField && !isSecureTextEntry && !isPrivateContentType
}

#if canImport(UIKit)
private let privateContentTypes: Set<UITextContentType> = [
    .password, .newPassword, .oneTimeCode, .creditCardNumber, .creditCardSecurityCode,
]

public func isPrivateTextContentType(_ type: UITextContentType?) -> Bool {
    guard let type else { return false }
    return privateContentTypes.contains(type)
}
#endif
