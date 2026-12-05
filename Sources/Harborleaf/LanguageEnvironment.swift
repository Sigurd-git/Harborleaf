import HarborleafCore
import SwiftUI

private struct HarborleafLocalizerKey: EnvironmentKey {
    static let defaultValue = HarborleafLocalizer(language: .defaultLanguage)
}

extension EnvironmentValues {
    var harborleafLocalizer: HarborleafLocalizer {
        get { self[HarborleafLocalizerKey.self] }
        set { self[HarborleafLocalizerKey.self] = newValue }
    }
}

extension View {
    func harborleafLanguage(_ language: HarborleafLanguage) -> some View {
        environment(\.harborleafLocalizer, HarborleafLocalizer(language: language))
            .environment(\.locale, language.locale)
    }
}
