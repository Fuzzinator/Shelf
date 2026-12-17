import SwiftUI
import WebKit

// Serves the book's files to the web view at epub://book/<path>.
final class EpubSchemeHandler: NSObject, WKURLSchemeHandler {
    let epub: Epub
    init(_ epub: Epub) { self.epub = epub }
    static func url(_ path: String, fragment: String? = nil) -> URL {
        var c = URLComponents()
        c.scheme = "epub"; c.host = "book"; c.path = "/" + path; c.fragment = fragment
        return c.url!
    }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        let path = String(url.path.removingPercentEncoding?.dropFirst() ?? "")
        guard let data = epub.data(for: path) else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
        let response = URLResponse(url: url, mimeType: Self.mime(path), expectedContentLength: data.count, textEncodingName: "utf-8")
        task.didReceive(response); task.didReceive(data); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    private static func mime(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "xhtml", "xml": return "application/xhtml+xml"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "js": return "text/javascript"
        default: return "application/octet-stream"
        }
    }
}

// A web view keeps its handlers alive, so this keeps the model from being held by it.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: ReaderModel?
    init(_ target: ReaderModel) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        MainActor.assumeIsolated { target?.receive(body) }
    }
}

struct ReaderLook: Equatable {
    var size = 20.0
    var theme = "system"       // system, light, sepia, dark
    var font = "publisher"     // publisher, serif, sans
    var dark = false           // what "system" turns out to be
    var json: String {
        let colors: (bg: String, fg: String, hl: String)
        switch theme == "system" ? (dark ? "dark" : "light") : theme {
        case "dark": colors = ("#1C1C1E", "#E5E5EA", "rgba(255,214,10,0.28)")
        case "sepia": colors = ("#F4ECD8", "#5B4636", "rgba(255,170,0,0.30)")
        default: colors = ("#FFFFFF", "#1C1C1E", "rgba(255,214,10,0.40)")
        }
        let family = font == "serif" ? "ui-serif, Georgia, serif" : font == "sans" ? "-apple-system, sans-serif" : ""
        return "{\"size\":\(size),\"bg\":\"\(colors.bg)\",\"fg\":\"\(colors.fg)\",\"hl\":\"\(colors.hl)\",\"family\":\"\(family)\"}"
    }
    var highlight: Color {
        switch theme == "system" ? (dark ? "dark" : "light") : theme {
        case "dark": return Color.yellow.opacity(0.28)
        case "sepia": return Color.orange.opacity(0.3)
        default: return Color.yellow.opacity(0.4)
        }
    }
    var foreground: Color {
        switch theme == "system" ? (dark ? "dark" : "light") : theme {
        case "dark": return Color(red: 0.9, green: 0.9, blue: 0.92)
        case "sepia": return Color(red: 0.357, green: 0.275, blue: 0.212)
        default: return Color(red: 0.11, green: 0.11, blue: 0.12)
        }
    }
    var background: Color {
        switch theme == "system" ? (dark ? "dark" : "light") : theme {
        case "dark": return Color(red: 0.11, green: 0.11, blue: 0.12)
        case "sepia": return Color(red: 0.957, green: 0.925, blue: 0.847)
        default: return .white
        }
    }
}

@MainActor @Observable final class ReaderModel: NSObject, WKNavigationDelegate, UIScrollViewDelegate {
    let epub: Epub
    let webView: WKWebView
    var spine = 0
    var look = ReaderLook()
    var following = true                       // the page keeps up with the audio
    var tapped: Double?                        // where in the page the last tap landed, as a fraction
    private(set) var frac = 0.0                // how far down the page it is
    private(set) var loading = false
    @ObservationIgnored private var pendingFraction: Double?
    @ObservationIgnored private var pendingFragment: String?

    init(_ epub: Epub) {
        self.epub = epub
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(EpubSchemeHandler(epub), forURLScheme: "epub")
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        let controller = webView.configuration.userContentController
        controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.add(WeakHandler(self), name: "shelf")
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.scrollView.delegate = self
        webView.scrollView.contentInsetAdjustmentBehavior = .never
    }

    // MARK: Going places

    func open(_ index: Int, fraction: Double? = nil, fragment: String? = nil) {
        guard epub.spine.indices.contains(index) else { return }
        spine = index; tapped = nil; loading = true
        pendingFraction = fraction; pendingFragment = fragment
        webView.load(URLRequest(url: EpubSchemeHandler.url(epub.spine[index])))
    }
    func open(_ entry: TocEntry) {
        if let i = epub.index(of: entry.path) { open(i, fragment: entry.fragment) }
    }
    func next() { open(spine + 1) }
    func previous() { open(spine - 1) }

    // MARK: The page

    func restyle() { run("window.__shelf && __shelf.apply(\(look.json))") }
    func highlight(_ fraction: Double, scroll: Bool) { guard fraction.isFinite else { return }; run("window.__shelf && __shelf.highlight(\(fraction), \(scroll && following))") }
    func highlightSentence(_ id: String, scroll: Bool) { run("window.__shelf && __shelf.highlightEl(\(Self.quoted(id)), \(scroll && following))") }
    func clearHighlight() { run("window.__shelf && __shelf.clear()") }
    private func run(_ js: String) { webView.evaluateJavaScript(js, completionHandler: nil) }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        run("__shelf.apply(\(look.json)); __shelf.build(\(epub.spine.indices.contains(spine + 1)), \(spine > 0));")
        if let f = pendingFragment { run("__shelf.toFragment(\(Self.quoted(f)))") }
        else if let f = pendingFraction, f.isFinite { run("__shelf.toFraction(\(f))") }
        pendingFragment = nil; pendingFraction = nil
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == "epub" {
            // A link inside the book. Moving to another page is a fresh load.
            let path = String(url.path.removingPercentEncoding?.dropFirst() ?? "")
            if action.navigationType == .linkActivated, let i = epub.index(of: path), i != spine {
                decisionHandler(.cancel); open(i, fragment: url.fragment); return
            }
            return decisionHandler(.allow)
        }
        if action.navigationType == .linkActivated { UIApplication.shared.open(url) }
        decisionHandler(url.scheme == "about" ? .allow : .cancel)
    }
    private static func quoted(_ s: String) -> String {
        (try? JSONSerialization.data(withJSONObject: [s])).flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "\"\""
    }

    // Messages from the page.
    func receive(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "scrolled": frac = message["frac"] as? Double ?? frac
        case "tap": tapped = message["frac"] as? Double
        case "user": if following { following = false }
        case "next": next()
        case "previous": previous()
        default: break
        }
    }

    // The page's own scripts: theme, finding the text, and highlighting a sentence.
    private static let script = """
    (function () {
      if (window.__shelf) return;
      var S = window.__shelf = { blocks: [], cum: [], total: 0, style: null };
      var post = function (o) { try { window.webkit.messageHandlers.shelf.postMessage(o); } catch (e) {} };
      if (document.documentElement) document.documentElement.style.visibility = 'hidden';
      setTimeout(function () { if (document.documentElement) document.documentElement.style.visibility = 'visible'; }, 1500);
      S.apply = function (o) {
        if (!S.style) { S.style = document.createElement('style'); (document.head || document.documentElement).appendChild(S.style); }
        var f = o.family ? 'font-family:' + o.family + ' !important;' : '';
        S.style.textContent =
          'html{-webkit-text-size-adjust:none;background:' + o.bg + ' !important}' +
          'body{background:' + o.bg + ' !important;color:' + o.fg + ' !important;font-size:' + o.size + 'px !important;line-height:1.55 !important;' +
          'margin:0 auto !important;padding:24px 22px 120px !important;max-width:44em !important;box-sizing:border-box;' + f + '}' +
          'body *{color:inherit !important;background-color:transparent !important;' + (o.family ? 'font-family:inherit !important;' : '') + '}' +
          'a{text-decoration:underline}' +
          'img,svg,video{max-width:100% !important;height:auto !important}' +
          '::highlight(shelf){background-color:' + o.hl + ';color:inherit}' +
          '.shelf-hl{background-color:' + o.hl + ' !important}' +
          '.shelf-nav{display:block;text-align:center;padding:18px;margin:24px 0;font:600 17px -apple-system,sans-serif !important;opacity:.7;border-radius:12px;border:1px solid currentColor}';
        document.documentElement.style.visibility = 'visible';
      };
      S.build = function (hasNext, hasPrev) {
        var sel = 'p,h1,h2,h3,h4,h5,h6,li,blockquote,dt,dd,figcaption,pre,td,th,div';
        var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null);
        var map = new Map(), order = [], n;
        while ((n = walker.nextNode())) {
          if (!/\\S/.test(n.nodeValue)) continue;
          var p = n.parentElement && n.parentElement.closest(sel); if (!p) p = document.body;
          var b = map.get(p); if (!b) { b = { el: p, nodes: [], len: 0 }; map.set(p, b); order.push(b); }
          b.nodes.push(n); b.len += n.nodeValue.length;
        }
        S.blocks = order; S.map = map; S.cum = []; var acc = 0;
        order.forEach(function (b) { S.cum.push(acc); acc += b.len; });
        S.total = acc;
        function nav(text, type, first) {
          var d = document.createElement('a'); d.className = 'shelf-nav'; d.textContent = text; d.href = 'javascript:void(0)';
          d.addEventListener('click', function (e) { e.preventDefault(); post({ type: type }); });
          if (first && document.body.firstChild) document.body.insertBefore(d, document.body.firstChild); else document.body.appendChild(d);
        }
        if (hasPrev) nav('Previous chapter', 'previous', true);
        if (hasNext) nav('Next chapter', 'next', false);
      };
      S.at = function (frac) {
        var t = frac * S.total, acc = 0;
        for (var i = 0; i < S.blocks.length; i++) {
          var b = S.blocks[i];
          if (acc + b.len >= t || i === S.blocks.length - 1) return { i: i, off: Math.max(0, Math.min(b.len, t - acc)) };
          acc += b.len;
        }
        return null;
      };
      S.clear = function () {
        if (window.CSS && CSS.highlights) CSS.highlights.delete('shelf');
        var old = document.querySelector('.shelf-hl'); if (old) old.classList.remove('shelf-hl');
      };
      S.highlight = function (frac, scroll) {
        var p = S.at(frac); if (!p) return;
        var b = S.blocks[p.i];
        var text = b.nodes.map(function (n) { return n.nodeValue; }).join('');
        var s = p.off, e = p.off;
        while (s > 0 && !/[.!?\\u2026]/.test(text.charAt(s - 1))) s--;
        while (s < text.length && /[\\s"'\\u201C\\u201D\\u2018\\u2019)]/.test(text.charAt(s))) s++;
        while (e < text.length && !/[.!?\\u2026]/.test(text.charAt(e))) e++;
        e = Math.min(text.length, e + 1);
        while (e < text.length && /["'\\u201D\\u2019)]/.test(text.charAt(e))) e++;
        function locate(off) {
          var acc = 0;
          for (var k = 0; k < b.nodes.length; k++) { var L = b.nodes[k].nodeValue.length; if (off <= acc + L) return [b.nodes[k], off - acc]; acc += L; }
          var last = b.nodes[b.nodes.length - 1]; return [last, last.nodeValue.length];
        }
        S.clear();
        var a = locate(s), z = locate(e), r = document.createRange();
        r.setStart(a[0], a[1]); r.setEnd(z[0], z[1]);
        if (window.CSS && CSS.highlights && window.Highlight) CSS.highlights.set('shelf', new Highlight(r));
        else b.el.classList.add('shelf-hl');
        if (scroll) {
          var rect = r.getBoundingClientRect(), h = window.innerHeight;
          if (rect.top < h * 0.1 || rect.bottom > h * 0.7) window.scrollTo({ top: window.scrollY + rect.top - h * 0.3, behavior: 'smooth' });
        }
      };
      S.highlightEl = function (id, scroll) {
        var el = document.getElementById(id); if (!el) return false;
        var r = document.createRange(); r.selectNodeContents(el);
        S.clear();
        if (window.CSS && CSS.highlights && window.Highlight) CSS.highlights.set('shelf', new Highlight(r));
        else el.classList.add('shelf-hl');
        if (scroll) {
          var rect = r.getBoundingClientRect(), h = window.innerHeight;
          if (rect.top < h * 0.1 || rect.bottom > h * 0.7) window.scrollTo({ top: window.scrollY + rect.top - h * 0.3, behavior: 'smooth' });
        }
        return true;
      };
      S.toFraction = function (frac) {
        var p = S.at(frac); if (!p) return;
        setTimeout(function () { var r = S.blocks[p.i].el.getBoundingClientRect(); window.scrollTo(0, Math.max(0, window.scrollY + r.top - 40)); }, 60);
      };
      S.toFragment = function (id) {
        setTimeout(function () { var el = document.getElementById(id) || document.getElementsByName(id)[0]; if (el) el.scrollIntoView(); }, 60);
      };
      var timer = null;
      window.addEventListener('scroll', function () {
        if (timer) return;
        timer = setTimeout(function () {
          timer = null;
          var lo = 0, hi = S.blocks.length - 1, found = 0;
          while (lo <= hi) {
            var mid = (lo + hi) >> 1;
            if (S.blocks[mid].el.getBoundingClientRect().bottom > 40) { found = mid; hi = mid - 1; } else lo = mid + 1;
          }
          post({ type: 'scrolled', frac: S.total ? S.cum[found] / S.total : 0 });
        }, 250);
      });
      window.addEventListener('touchmove', function () { post({ type: 'user' }); }, { passive: true });
      document.addEventListener('click', function (e) {
        if (e.target.closest && e.target.closest('a')) return;
        var range = document.caretRangeFromPoint ? document.caretRangeFromPoint(e.clientX, e.clientY) : null;
        if (!range) return;
        var node = range.startContainer, index = -1, el = node.nodeType === 1 ? node : node.parentElement;
        while (el && !S.map.has(el)) el = el.parentElement;
        if (!el) return;
        var b = S.map.get(el); index = S.blocks.indexOf(b);
        var off = 0;
        for (var k = 0; k < b.nodes.length; k++) { if (b.nodes[k] === node) { off += range.startOffset; break; } off += b.nodes[k].nodeValue.length; }
        post({ type: 'tap', frac: S.total ? (S.cum[index] + off) / S.total : 0 });
      });
    })();
    """
}
