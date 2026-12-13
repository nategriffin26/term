// Ported from Hex ios/HEXShared/DictationLanguage.swift (`SpeechLanguagePicker.isEnglish` only).
import Foundation

enum SpeechLanguagePicker {
    /// Whether a BCP 47 identifier is English; nil reads as English.
    static func isEnglish(_ identifier: String?) -> Bool {
        guard let identifier else { return true }
        return Locale(identifier: identifier).language.languageCode?.identifier == "en"
    }
}
