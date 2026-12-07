import HarborleafCore
import SwiftUI

/// The whole product in three steps, for someone opening it for the first time.
struct WelcomeGuide: View {
    @Environment(\.harborleafLocalizer) private var L
    /// Closes the guide and opens the form for the first connection.
    let start: () -> Void
    let close: () -> Void
    @State private var page: Int

    init(page: Int = 0, start: @escaping () -> Void, close: @escaping () -> Void) {
        self.start = start; self.close = close
        _page = State(initialValue: page)
    }

    static let pages: [(symbol: String, title: HarborleafText, text: HarborleafText, hint: HarborleafText)] = [
        ("plus", "添加一个连接",
         "告诉 Harborleaf 你的服务器在哪里、用哪个账号登录。只需要填一次。",
         "不知道该填什么？把这个窗口给发你账号的人看，请对方帮你填。"),
        ("link", "点“连接”",
         "连上以后，服务器上的文件会出现在 Finder 里，看起来就是一个普通的文件夹。",
         "屏幕顶部菜单栏里的小图标也能连接和断开，不用每次打开这个窗口。"),
        ("folder", "像平常一样使用",
         "直接打开、修改、保存。Harborleaf 会自动把你的修改传到服务器。",
         "没有网络时，已经下载过的文件照样能用，联网后自动同步。需要你做决定时，Harborleaf 会用一句话告诉你该点哪里。")
    ]

    var body: some View {
        let current = Self.pages[page], last = page == Self.pages.count - 1
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                if page == 0 { AppMark(size: 76) }
                else { IconTile(symbol: current.symbol, size: 76) }
                Text(L("第 \(page + 1) 步，共 \(Self.pages.count) 步")).font(.caption.weight(.medium)).foregroundStyle(Theme.accent)
                Text(L(current.title)).font(Theme.display(29)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                Text(L(current.text)).font(.title3).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Text(L(current.hint)).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 40).padding(.top, 40)
            .id(page)
            .transition(.opacity)
            Spacer(minLength: 0)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            ZStack {
                HStack(spacing: 8) {
                    ForEach(Self.pages.indices, id: \.self) { index in
                        Capsule().fill(index == page ? Theme.accent : Color.secondary.opacity(0.25)).frame(width: index == page ? 22 : 8, height: 8)
                    }
                }.accessibilityHidden(true)
                HStack {
                    Button(L("以后再看"), action: close).keyboardShortcut(.cancelAction)
                    Spacer()
                    if page > 0 { Button(L("上一步")) { withAnimation(.easeInOut(duration: 0.2)) { page -= 1 } } }
                    if last {
                        Button(L("添加第一个连接"), action: start).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    } else {
                        Button(L("下一步")) { withAnimation(.easeInOut(duration: 0.2)) { page += 1 } }
                            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    }
                }
                .controlSize(.large)
            }
            .padding(20).background(Theme.surface)
        }
        .frame(width: 520, height: 430).background(Theme.canvas).tint(Theme.controlAccent)
    }
}
