import SwiftUI
import WebKit

enum HomeService: String, CaseIterable {
    case home = "Home"
    case music = "Musik"

    var icon: String { self == .home ? "house.fill" : "music.note" }
    var url: URL? {
        guard let value = PrivateMCPAccess.configuration[self == .music ? "musicURL" : "homeURL"],
            let url = URL(string: value), ["http", "https"].contains(url.scheme), url.host != nil
        else { return nil }
        return url
    }
    static var available: Bool { allCases.allSatisfy { $0.url != nil } }

    func matches(_ target: URL) -> Bool {
        guard let url else { return false }
        return url.scheme == target.scheme && url.host == target.host && url.port == target.port
    }
}

struct HomeShortcuts: View {
    let open: (HomeService) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(HomeService.allCases, id: \.self) { service in
                Button {
                    open(service)
                } label: {
                    Label(service.rawValue, systemImage: service.icon)
                        .font(.caption.weight(.medium)).padding(.horizontal, 7).frame(height: 22)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help(service.rawValue + " im Control Panel anzeigen")
            }
        }.foregroundStyle(.primary).background(.primary.opacity(0.07), in: Capsule())
    }
}

@MainActor
final class HomeSession: NSObject, ObservableObject, WKNavigationDelegate {
    // Both transient menu surfaces reuse the authenticated page. The main
    // window can be open at the same time and needs its own NSView.
    static let menu = HomeSession(.home)
    static let main = HomeSession(.home)

    @Published var selection: HomeService
    init(_ initial: HomeService) {
        selection = initial
        super.init()
    }
    @Published var fullPage = false
    let model = HomeModel()
    @Published var errors: [HomeService: String] = [:]
    @Published var loading: Set<HomeService> = []
    private var pages: [HomeService: WKWebView] = [:]

    func page(for service: HomeService) -> WKWebView {
        if let page = pages[service] { return page }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let page = WKWebView(frame: .zero, configuration: configuration)
        page.navigationDelegate = self
        page.allowsBackForwardNavigationGestures = true
        pages[service] = page
        start(service)
        return page
    }

    func start(_ service: HomeService) {
        guard let url = service.url else { return }
        errors[service] = nil
        pages[service]?.load(URLRequest(url: url, timeoutInterval: 15))
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = action.request.url, action.targetFrame == nil || action.targetFrame?.isMainFrame == true else {
            decisionHandler(.allow)
            return
        }
        if let service = HomeService.allCases.first(where: { $0.matches(url) }) {
            // The dashboard opens the music library in a new browser tab.
            if action.targetFrame == nil {
                selection = service
                fullPage = false
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        } else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func update(_ page: WKWebView, loading busy: Bool = false, error: String? = nil) {
        guard let key = pages.first(where: { $0.value === page })?.key else { return }
        if busy { loading.insert(key) } else { loading.remove(key) }
        errors[key] = error
    }

    func webView(_ page: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        update(page, loading: true)
    }
    func webView(_ page: WKWebView, didFinish navigation: WKNavigation!) { update(page) }
    func webView(_ page: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { update(page, error: error.localizedDescription) }
    }
    func webView(_ page: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        webView(page, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webViewWebContentProcessDidTerminate(_ page: WKWebView) { update(page, error: "Die Seite wurde beendet.") }
}

private struct HomePage: NSViewRepresentable {
    let session: HomeSession
    let service: HomeService
    func makeNSView(context: Context) -> WKWebView { session.page(for: service) }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct HomeMusicView: View {
    @ObservedObject private var session: HomeSession
    @ObservedObject private var settings = SettingsStore.shared

    let back: (() -> Void)?
    let initial: HomeService?
    init(menu: Bool = false, initial: HomeService? = nil, back: (() -> Void)? = nil) {
        self.back = back
        self.initial = initial
        self.session = menu ? .menu : .main
    }

    var body: some View {
        let service = session.selection
        let target: HomeService = session.fullPage ? service : .home
        let pinned = settings.pinnedTools.contains(.homeMusic)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let back {
                    Button(action: back) {
                        Image(systemName: "chevron.left").font(.headline).frame(width: 28, height: 30)
                            .background(.primary.opacity(0.07), in: Circle())
                    }.help("Zurück zum Control Panel").accessibilityLabel("Zurück zum Control Panel")
                }
                ForEach(HomeService.allCases, id: \.self) { tab in
                    let active = !session.fullPage && service == tab
                    Button {
                        session.fullPage = false
                        session.selection = tab
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.icon)
                            Text(tab.rawValue).font(.system(size: 13, weight: .semibold))
                        }.padding(.horizontal, 9).frame(height: 32)
                            .foregroundStyle(active ? Color.mint : .secondary)
                            .background(active ? Color.mint.opacity(0.14) : .clear, in: Capsule())
                            .contentShape(Capsule())
                    }.accessibilityAddTraits(active ? .isSelected : [])
                }
                Spacer(minLength: 0)
                if session.loading.contains(target) { ProgressView().controlSize(.small) }
                Menu {
                    Button(pinned ? "Aus der Menüleiste entfernen" : "In der Menüleiste zeigen") {
                        settings.setPinned(.homeMusic, enabled: !pinned)
                    }
                    Divider()
                    ForEach(HomeService.allCases, id: \.self) { tab in
                        Button(tab == .home ? "Home Assistant öffnen" : "Music Assistant öffnen") {
                            session.selection = tab
                            session.fullPage = true
                        }
                    }
                    Button("Neu laden") { session.start(target) }
                    if let url = service.url { Link("Im Browser öffnen", destination: url) }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 30, height: 30)
                        .background(.primary.opacity(0.07), in: Circle())
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Weitere Optionen")
            }.buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if HomeService.available {
                HomeSurface(session: session, model: session.model, target: target)
                    .overlay {
                        if let error = session.errors[target] {
                            VStack(spacing: 12) {
                                Image(systemName: "wifi.slash").font(.largeTitle)
                                Text(target.rawValue + " nicht erreichbar").font(.headline)
                                Text(error).foregroundStyle(.secondary)
                                Button("Erneut verbinden") { session.start(target) }
                            }.multilineTextAlignment(.center).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.regularMaterial)
                        }
                    }
            } else {
                Text("Home & Musik ist auf diesem Mac nicht eingerichtet.")
            }
        }.frame(minWidth: 380, minHeight: 340)
            .background(Color(nsColor: .windowBackgroundColor))
            .onAppear {
                if let initial {
                    session.selection = initial
                    session.fullPage = false
                }
            }
    }
}

private struct HomeSurface: View {
    @ObservedObject var session: HomeSession
    @ObservedObject var model: HomeModel
    let target: HomeService
    @State private var showLogin = false

    var body: some View {
        let native = !session.fullPage && model.connected
        let web = session.fullPage || (!native && showLogin)
        ZStack {
            HomePage(session: session, service: target).id(target)
                .opacity(web ? 1 : 0).allowsHitTesting(web).accessibilityHidden(!web)
            if !web && !native { ProgressView("Zuhause verbinden …") }
            if native {
                HomeDashboard(model: model, selection: $session.selection)
            }
        }
        .task(id: target) {
            guard target == .home else { return }
            let page = session.page(for: .home)
            var attempts = 0
            while !Task.isCancelled {
                await model.refresh(page)
                attempts = model.connected ? 0 : attempts + 1
                showLogin = (attempts >= 3 && page.url?.path.hasPrefix("/auth/") == true) || attempts >= 10
                try? await Task.sleep(nanoseconds: model.connected ? 1_500_000_000 : 600_000_000)
            }
        }
    }
}
