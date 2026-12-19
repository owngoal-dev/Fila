import FilaBackendUI
import FilaFormats
import FilaLog
import FilaProtocol
import SnapKit
import Then
import UIKit
import WebKit

final class DocumentViewerViewController: TabContentViewController, WKNavigationDelegate {
    private let handler: DocumentSchemeHandler?
    private lazy var webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration().then {
        $0.websiteDataStore = .nonPersistent()
        $0.mediaTypesRequiringUserActionForPlayback = .all
        if let handler { $0.setURLSchemeHandler(handler, forURLScheme: DocumentSchemeHandler.scheme) }
    }).then {
        $0.allowsLinkPreview = false
        $0.navigationDelegate = self
    }

    private let status = StatusView(content: .loading(String(localized: "Opening…")))
    private var state = State.loading
    private var documentNavigation: WKNavigation?

    private enum State { case loading, shown, reloaded, abandoned }

    init(details: FileDetails, file: DescriptorFile) {
        let name = (details.path as NSString).lastPathComponent
        handler = FileFormat.documentMIMEType(name: name).map {
            DocumentSchemeHandler(file: file, name: name, mimeType: $0)
        }
        super.init(nibName: nil, bundle: nil)
        title = name
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(webView)
        view.addSubview(status)
        webView.snp.makeConstraints { $0.edges.equalTo(view.safeAreaLayoutGuide) }
        status.snp.makeConstraints { $0.edges.equalToSuperview() }

        guard let handler else { return abandon("no document type for its name") }
        DocumentContentRules.load { [weak self] rules in
            guard let self, state == .loading else { return }
            // Fail closed: without content rules the rendered document could reach the network.
            guard let rules else { return abandon("the content rules did not compile") }
            webView.configuration.userContentController.add(rules)
            documentNavigation = webView.load(URLRequest(url: handler.url))
        }
    }

    private func abandon(_ reason: String) {
        guard state != .abandoned else { return }
        state = .abandoned
        FilaLog.info("document viewer: \(reason)")
        webView.stopLoading()
        // Defer replacement out of WebKit delegate / viewDidLoad callbacks.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            viewerContainer?.documentViewerFailed(from: self)
        }
    }

    func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let handler, let url = action.request.url else { return decisionHandler(.cancel) }
        if handler.isDocument(url) { return decisionHandler(.allow) }
        if action.navigationType == .linkActivated {
            decisionHandler(.cancel)
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased()) { UIApplication.shared.open(url) }
            return
        }
        let isSubframe = action.targetFrame.map { !$0.isMainFrame } ?? false
        let isConverted = ["x-apple-ql-id", "about"].contains(url.scheme?.lowercased())
        decisionHandler(isSubframe && isConverted ? .allow : .cancel)
    }

    func webView(_: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard response.canShowMIMEType else {
            decisionHandler(.cancel)
            if response.isForMainFrame { abandon("WebKit cannot show \(response.response.mimeType ?? "its type")") }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_: WKWebView, didFinish _: WKNavigation!) {
        guard state == .loading || state == .reloaded else { return }
        if state == .loading { state = .shown }
        status.removeFromSuperview()
    }

    func webView(_: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(navigation, error)
    }

    func webView(_: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(navigation, error)
    }

    private func failed(_ navigation: WKNavigation?, _ error: Error) {
        guard state == .loading, let navigation, navigation === documentNavigation else { return }
        abandon("the document failed to load: \(error)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        switch state {
        case .shown:
            state = .reloaded
            webView.reload()
        case .loading, .reloaded:
            abandon("WebKit's content process ended")
        case .abandoned:
            break
        }
    }
}

private enum DocumentContentRules {
    private static var compiled: WKContentRuleList?
    private static var waiting: [(WKContentRuleList?) -> Void]?

    private static let identifier = "wiki.qaq.fila.document-offline"
    private static let source = """
    [
      {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^\(DocumentSchemeHandler.scheme):"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^x-apple-ql-id:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^blob:"}, "action": {"type": "ignore-previous-rules"}}
    ]
    """

    static func load(_ completion: @escaping (WKContentRuleList?) -> Void) {
        if let compiled { return completion(compiled) }
        if waiting != nil { waiting?.append(completion); return }
        waiting = [completion]
        guard let store = WKContentRuleListStore.default() else { return finish(nil) }
        store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source) { list, error in
            if let error { FilaLog.warning("document content rules: \(error)") }
            finish(list)
        }
    }

    private static func finish(_ list: WKContentRuleList?) {
        compiled = list
        let callers = waiting ?? []
        waiting = nil
        callers.forEach { $0(list) }
    }
}

private final class DocumentSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "fila-document"
    private static let chunkByteCount = 1024 * 1024
    private static let chunksInFlight = 4

    let url: URL
    private let file: DescriptorFile
    private let name: String
    private let mimeType: String
    private let queue = DispatchQueue(label: "wiki.qaq.fila.document-reader", qos: .userInitiated)
    private var loads: [ObjectIdentifier: Load] = [:]

    init(file: DescriptorFile, name: String, mimeType: String) {
        self.file = file
        self.name = name
        self.mimeType = mimeType
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "document"
        components.path = "/" + name
        url = components.url ?? URL(string: "\(Self.scheme)://document/document")!
        super.init()
    }

    func isDocument(_ url: URL) -> Bool {
        url.scheme?.lowercased() == Self.scheme && url.host == "document" && url.path == "/" + name
    }

    func webView(_: WKWebView, start task: WKURLSchemeTask) {
        guard let requested = task.request.url, isDocument(requested) else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        let load = Load()
        loads[ObjectIdentifier(task)] = load
        let byteCount = file.byteCount
        task.didReceive(URLResponse(url: requested, mimeType: mimeType, expectedContentLength: Int(byteCount), textEncodingName: nil))

        let file = file
        queue.async { [weak self] in
            let slots = DispatchSemaphore(value: Self.chunksInFlight)
            var offset: Int64 = 0
            while !load.isStopped {
                slots.wait()
                let chunk: Result<Data, Error>
                do {
                    let data = try file.read(at: offset, count: Self.chunkByteCount)
                    chunk = data.isEmpty && offset < byteCount ? .failure(ViewerFailure.readFailed(EIO)) : .success(data)
                } catch {
                    chunk = .failure(error)
                }
                if case let .success(data) = chunk { offset += Int64(data.count) }
                let isLast = offset >= byteCount
                DispatchQueue.main.async {
                    defer { slots.signal() }
                    self?.deliver(chunk, isLast: isLast, to: task)
                }
                if case .failure = chunk { return }
                if isLast { return }
            }
        }
    }

    func webView(_: WKWebView, stop task: WKURLSchemeTask) {
        loads.removeValue(forKey: ObjectIdentifier(task))?.stop()
    }

    // Never call into a stopped WKURLSchemeTask; WebKit raises an exception if called after stop.
    private func deliver(_ chunk: Result<Data, Error>, isLast: Bool, to task: WKURLSchemeTask) {
        let key = ObjectIdentifier(task)
        guard let load = loads[key], !load.isStopped else { return }
        switch chunk {
        case let .success(data):
            if !data.isEmpty { task.didReceive(data) }
            if isLast {
                loads.removeValue(forKey: key)
                task.didFinish()
            }
        case let .failure(error):
            loads.removeValue(forKey: key)?.stop()
            task.didFailWithError(error)
        }
    }

    private final class Load: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func stop() { lock.lock(); stopped = true; lock.unlock() }
    }
}
