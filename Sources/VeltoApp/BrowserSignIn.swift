import AppKit
import VeltoCore
import WebKit

/// "Sign in with browser" for ServiceNow: the instance in a Velto window, so single sign-on works as in
/// any browser. The window has its own website data store, so Velto never reads Safari's or Chrome's
/// cookies. Once a Table API call from inside the page answers JSON, the instance's cookies and the
/// page's user token (`g_ck`) become a `BrowserSession` and the window closes.
@MainActor
final class BrowserSignIn: NSObject, NSWindowDelegate {
    /// The open sign-in window; one at a time.
    private static var current: BrowserSignIn?

    private let base: URL
    private let host: String
    private let sourceID: UUID
    private let webView: WKWebView
    private let window: NSWindow
    private var completion: ((BrowserSession?) -> Void)?
    private var watcher: Task<Void, Never>?

    /// Opens the window on `base`. `completion` gets the session, or nil when the window was closed first.
    static func open(_ base: URL, sourceID: UUID, completion: @escaping (BrowserSession?) -> Void) {
        current?.finish(nil)
        // The session's cookies go out in a hand-set Cookie header: only ever over https.
        guard let host = base.host, base.scheme?.lowercased() == "https" else { return completion(nil) }
        let signIn = BrowserSignIn(base: base, host: host, sourceID: sourceID, store: store(for: sourceID), completion: completion)
        current = signIn
        signIn.start()
    }

    /// Persistent, per source on macOS 14 and later, so signing in again can reuse the identity provider's
    /// login. macOS 13 has only the app's own default store, still separate from every browser.
    private static func store(for id: UUID) -> WKWebsiteDataStore {
        if #available(macOS 14, *) { return WKWebsiteDataStore(forIdentifier: id) }
        return .default()
    }

    /// Deletes what the sign-in window stored for a source (cookies, local storage, the identity provider's
    /// login): when the source is removed, stops signing in with the browser, or moves to another server.
    /// An open sign-in window for it closes first, since a store in use can't be removed.
    static func removeData(for id: UUID) {
        if current?.sourceID == id { current?.finish(nil) }
        guard #available(macOS 14, *) else { return }
        Task { try? await WKWebsiteDataStore.remove(forIdentifier: id) }
    }

    /// Every store the sign-in window ever created, and on macOS 13 the app's default store. For "Remove
    /// Velto Data": awaited, so nothing is left behind when the app quits right after.
    static func removeAllData() async {
        current?.finish(nil)
        if #available(macOS 14, *) {
            for id in await WKWebsiteDataStore.allDataStoreIdentifiers { try? await WKWebsiteDataStore.remove(forIdentifier: id) }
        }
        await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    private init(base: URL, host: String, sourceID: UUID, store: WKWebsiteDataStore, completion: @escaping (BrowserSession?) -> Void) {
        self.base = base
        self.host = host
        self.sourceID = sourceID
        self.completion = completion
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 980, height: 760), configuration: configuration)
        window = NSWindow(contentRect: webView.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Sign in to \(host)"
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.delegate = self
    }

    private func start() {
        webView.load(URLRequest(url: base))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Single sign-on ends in a page of the instance, often a single-page app without a new navigation,
        // so ask every two seconds rather than on navigation events alone.
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if let session = await self.signedInSession() { self.finish(session); return }
            }
        }
    }

    /// Runs in the page, on the instance only: a one-row Table API read with the page's token. JSON with
    /// a result list means signed in; a login page or an error means not yet. Returns the token.
    private static let probe = """
        if (location.protocol !== "https:" || location.hostname.toLowerCase() !== host) return null;
        let token = window.g_ck || (window.top && window.top.g_ck) || "";
        if (!token) {
            const page = await fetch("/navpage.do", { credentials: "same-origin" }).catch(() => null);
            const match = page && page.ok ? (await page.text()).match(/g_ck\\s*=\\s*['"]([^'"]+)['"]/) : null;
            token = match ? match[1] : "";
        }
        const response = await fetch("/api/now/table/sys_user?sysparm_limit=1&sysparm_fields=sys_id", {
            credentials: "same-origin", redirect: "manual",
            headers: token ? { "Accept": "application/json", "X-UserToken": token } : { "Accept": "application/json" }
        }).catch(() => null);
        if (!response || response.status !== 200) return null;
        if (!(response.headers.get("content-type") || "").includes("json")) return null;
        const body = await response.json().catch(() => null);
        return body && Array.isArray(body.result) ? token : null;
        """

    private func signedInSession() async -> BrowserSession? {
        guard let page = webView.url, Fetcher.sameOrigin(page, base),
              let result = try? await webView.callAsyncJavaScript(Self.probe, arguments: ["host": host.lowercased()], contentWorld: .page),
              let token = result as? String else { return nil }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard let session = BrowserSession(cookies: cookies, url: base, token: token), !session.cookies.isEmpty else { return nil }
        return session
    }

    private func finish(_ session: BrowserSession?) {
        watcher?.cancel()
        watcher = nil
        let done = completion
        completion = nil
        window.delegate = nil
        window.close()
        if Self.current === self { Self.current = nil }
        done?(session)
    }

    func windowWillClose(_ notification: Notification) { finish(nil) }
}
