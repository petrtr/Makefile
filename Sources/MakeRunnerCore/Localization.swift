import Foundation

/// Перевод строки интерфейса.
///
/// Ключ — русский текст, как он написан в коде. Переводы лежат в
/// `Resources/<язык>.lproj/Localizable.strings` и копируются в .app при `make app`.
/// Места для значений обозначаются `%@` (или `%1$@`, `%2$@`, если в переводе другой порядок).
/// Без .app (`swift run`, тесты) переводов нет, и возвращается сам ключ.
public func L(_ key: String, _ args: Any...) -> String {
    Localization.format(Localization.bundle.localizedString(forKey: key, value: key, table: nil), args)
}

public enum Localization {
    /// Пакет, в котором ищутся переводы: само приложение.
    public static let bundle = Bundle.main

    /// Подставляет значения вместо `%@` и `%N$@`. Другие `%`-последовательности не трогает,
    /// поэтому текст из Makefile с процентами в значениях не ломается.
    public static func format(_ format: String, _ args: [Any]) -> String {
        guard !args.isEmpty else { return format }
        var result = ""
        var next = 0
        var rest = Substring(format)
        while let percent = rest.firstIndex(of: "%") {
            result += rest[..<percent]
            let after = rest[rest.index(after: percent)...]
            if after.hasPrefix("@") {
                result += next < args.count ? "\(args[next])" : "%@"
                next += 1
                rest = after.dropFirst()
                continue
            }
            let digits = after.prefix { $0.isNumber }
            let tail = after.dropFirst(digits.count)
            if !digits.isEmpty, tail.hasPrefix("$@"), let n = Int(digits), n >= 1, n <= args.count {
                result += "\(args[n - 1])"
                rest = tail.dropFirst(2)
                continue
            }
            result += "%"
            rest = after
        }
        result += rest
        return result
    }
}

/// Формы слова после числа. Формы передаются одной строкой через «|», чтобы переводить их одним ключом:
/// три формы — русские правила (1 цель, 2 цели, 5 целей), две — английские (1 target, 2 targets).
public enum Plural {
    public static func word(_ n: Int, _ forms: String) -> String {
        let parts = forms.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 3:
            let n10 = abs(n) % 10, n100 = abs(n) % 100
            if n10 == 1 && n100 != 11 { return parts[0] }
            if (2...4).contains(n10) && !(12...14).contains(n100) { return parts[1] }
            return parts[2]
        case 2:
            return abs(n) == 1 ? parts[0] : parts[1]
        default:
            return parts.first ?? forms
        }
    }

    /// «5 целей», «1 target».
    public static func count(_ n: Int, _ forms: String) -> String {
        "\(n) \(word(n, forms))"
    }
}
