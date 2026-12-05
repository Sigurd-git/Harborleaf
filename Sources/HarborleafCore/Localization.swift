import Foundation

public enum HarborleafLanguage: String, CaseIterable, Identifiable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"
    case system

    public static let preferenceKey = "harborleafLanguage"
    public static let defaultLanguage: Self = .simplifiedChinese

    public var id: String { rawValue }

    public static var selected: Self {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? defaultLanguage
    }

    public var resolved: Self {
        guard self == .system else { return self }
        let preferred = Locale.preferredLanguages.first ?? ""
        return preferred.lowercased().hasPrefix("zh") ? .simplifiedChinese : .english
    }

    public var locale: Locale { Locale(identifier: resolved.rawValue) }
}

/// Retains the message template and substitutions until the UI language is known.
public struct HarborleafText: ExpressibleByStringLiteral, ExpressibleByStringInterpolation, Sendable {
    let key: String
    let arguments: [String]

    public init(stringLiteral value: String) {
        key = value
        arguments = []
    }

    public init(stringInterpolation: StringInterpolation) {
        key = stringInterpolation.key
        arguments = stringInterpolation.arguments
    }

    public struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var arguments: [String] = []

        public init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity)
            arguments.reserveCapacity(interpolationCount)
        }

        public mutating func appendLiteral(_ literal: String) {
            key += literal.replacingOccurrences(of: "%", with: "%%")
        }

        public mutating func appendInterpolation<T>(_ value: T) {
            arguments.append(String(describing: value))
            key += "%\(arguments.count)$@"
        }
    }
}

public struct HarborleafLocalizer: Sendable {
    public let language: HarborleafLanguage

    public init(language: HarborleafLanguage) {
        self.language = language.resolved
    }

    public func callAsFunction(_ message: HarborleafText) -> String {
        let template = language == .english ? EnglishStrings.values[message.key] ?? message.key : message.key
        guard !message.arguments.isEmpty else { return template }
        return String(format: template, arguments: message.arguments.map { $0 as CVarArg })
    }
}

public func L(_ message: HarborleafText) -> String {
    HarborleafLocalizer(language: .selected)(message)
}
