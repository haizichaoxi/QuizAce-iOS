import UIKit
import WebKit
import UniformTypeIdentifiers

/// 网页版注入壳：内置 WKWebView 打开培训系统，注入 inject.js，工具栏提供网址/题库/自动/刷新。
final class WebViewController: UIViewController {

    // MARK: - 常量

    private let defaults = UserDefaults.standard
    private let urlKey = "qza_url"
    private let autoKey = "qza_auto"
    private let messageName = "qza"

    // MARK: - 视图

    private var webView: WKWebView!
    private var autoButton: UIButton!
    private var roundsButton: UIButton!
    private var displayButton: UIButton!
    private var infoLabel: UILabel!
    private var scriptBridge: ScriptBridge?

    // MARK: - 状态

    private var autoOn = false
    private var rounds = 0            // 计划做几套；0 = 不限
    private var doneRounds = 0
    private var gap = 300             // 点击间隔(ms)，100–1000
    private var displayMode = "all"   // all / answer / none
    private var bankText: String?
    private var bankCount = 0
    private var lastMatched = false
    private var lastScore = 0

    private lazy var bankFileURL: URL = {
        let manager = FileManager.default
        let dir = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? manager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("bank.json")
    }()

    // MARK: - 生命周期

    override func loadView() {
        view = UIView()
        view.backgroundColor = .systemBackground
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupWebView()
        setupToolbar()
        loadBankFromDisk()
        autoOn = defaults.bool(forKey: autoKey)
        autoButton.setTitle(autoOn ? "自动:开" : "自动:关", for: .normal)
        rounds = defaults.integer(forKey: "qza_rounds")
        let savedGap = defaults.integer(forKey: "qza_gap")
        gap = savedGap >= 100 ? min(1000, savedGap) : 300
        displayMode = defaults.string(forKey: "qza_display") ?? "all"
        updateRoundsButton()
        updateDisplayButton()
        updateInfo()
        loadInitialURL()
    }

    deinit {
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: messageName)
    }

    // MARK: - UI

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let controller = config.userContentController
        // 所有 frame 都注入：培训系统常把题目放在 iframe 里，inject.js 会用 postMessage 汇总到顶层。
        controller.addUserScript(WKUserScript(source: InjectJS.source,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: false))
        let bridge = ScriptBridge(target: self)
        controller.add(bridge, name: messageName)
        scriptBridge = bridge

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        view.addSubview(webView)
    }

    private func setupToolbar() {
        let bar = UIView()
        bar.backgroundColor = .secondarySystemBackground
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)

        let urlButton = makeButton("网址", action: #selector(editURL))
        let bankButton = makeButton("题库", action: #selector(importBank))
        autoButton = makeButton("自动:关", action: #selector(toggleAuto))
        roundsButton = makeButton("设置", action: #selector(editSettings))
        displayButton = makeButton("显示:全", action: #selector(toggleDisplay))
        let reloadButton = makeButton("刷新", action: #selector(reloadPage))
        [urlButton, bankButton, autoButton, roundsButton, displayButton, reloadButton].forEach { stack.addArrangedSubview($0) }

        infoLabel = UILabel()
        infoLabel.font = .systemFont(ofSize: 11)
        infoLabel.textColor = .secondaryLabel
        infoLabel.text = "未导入题库"
        infoLabel.numberOfLines = 1
        infoLabel.adjustsFontSizeToFitWidth = true
        infoLabel.minimumScaleFactor = 0.8
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(infoLabel)

        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 8),

            infoLabel.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            infoLabel.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            infoLabel.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 4),
            infoLabel.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -4),

            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: bar.topAnchor)
        ])
    }

    private func makeButton(_ title: String, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.7
        button.backgroundColor = .tertiarySystemBackground
        button.layer.cornerRadius = 8
        button.addTarget(self, action: action, for: .touchUpInside)
        button.heightAnchor.constraint(equalToConstant: 34).isActive = true
        return button
    }

    private func updateInfo() {
        var parts: [String] = []
        parts.append(bankCount > 0 ? "题库 \(bankCount) 题" : "未导入题库")
        if bankCount > 0 {
            parts.append(lastMatched ? "命中 \(lastScore)%" : "未命中当前题")
        }
        if rounds > 0 {
            parts.append("第 \(min(doneRounds + 1, rounds))/\(rounds) 套")
        } else {
            parts.append("不限套数")
        }
        parts.append("间隔 \(gap)ms")
        parts.append(displayLabel())
        parts.append(autoOn ? "自动开" : "自动关")
        infoLabel.text = parts.joined(separator: " · ")
    }

    private func displayLabel() -> String {
        switch displayMode {
        case "answer": return "显示答案"
        case "none": return "不显示"
        default: return "显示全部"
        }
    }

    // MARK: - 网址

    private var welcomeHTML: String {
        return """
        <!doctype html>
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>
        body{margin:0;padding:28px 22px;font:15px/1.7 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;color:#1c1c1e;background:#f7f7f9}
        h2{font-size:20px;margin:0 0 12px}
        ol{padding-left:22px;margin:0 0 18px}
        li{margin-bottom:8px}
        code{background:#ececf0;border-radius:4px;padding:1px 5px;font-size:13px}
        .tip{color:#6c6c70;font-size:13px}
        </style></head>
        <body>
        <h2>题库助手</h2>
        <ol>
          <li>点底部「网址」，填入培训系统网页地址并登录。</li>
          <li>点「题库」导入 <code>bank.json</code>（或用 <code>tools/bank2json.py</code> 从 xlsx/.dat 转换）。</li>
          <li>进入答题页后右上角出现面板，显示识别到的题干、选项和题库答案。</li>
          <li>点「自动:开」后会点正确选项，并依次点「确定 / 下一题」。</li>
        </ol>
        <p class="tip">面板「识别」可手动重扫，「收起」变成小球。</p>
        </body></html>
        """
    }

    private func loadInitialURL() {
        if let saved = defaults.string(forKey: urlKey), let url = URL(string: saved) {
            webView.load(URLRequest(url: url))
        } else {
            webView.loadHTMLString(welcomeHTML, baseURL: nil)
        }
    }

    private func normalizedURL(from text: String) -> URL? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if !value.lowercased().hasPrefix("http://") && !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        guard let url = URL(string: value), let host = url.host, host.contains(".") else { return nil }
        return url
    }

    @objc private func editURL() {
        let saved = defaults.string(forKey: urlKey)
        let alert = UIAlertController(title: "培训系统网址", message: "例如 https://cmts.example.com/login", preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "https://..."
            field.text = saved
            field.keyboardType = .URL
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "打开", style: .default) { [weak self, weak alert] _ in
            guard let self = self, let text = alert?.textFields?.first?.text else { return }
            guard let url = self.normalizedURL(from: text) else {
                self.showAlert("网址无效", message: "请输入完整网址，例如 https://cmts.example.com/login")
                return
            }
            self.defaults.set(url.absoluteString, forKey: self.urlKey)
            self.webView.load(URLRequest(url: url))
        })
        present(alert, animated: true)
    }

    @objc private func reloadPage() {
        if webView.url == nil {
            loadInitialURL()
        } else {
            webView.reload()
        }
    }

    // MARK: - 题库

    private func loadBankFromDisk() {
        guard let text = try? String(contentsOf: bankFileURL, encoding: .utf8) else { return }
        bankText = text
        bankCount = WebViewController.countQuestions(in: text)
    }

    private static func countQuestions(in text: String) -> Int {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let list = object as? [Any] else { return 0 }
        return list.count
    }

    @objc private func importBank() {
        let datType = UTType(filenameExtension: "dat") ?? .plainText
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json, datType, .plainText], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    private func importBankFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard let raw = String(data: data, encoding: .utf8) else { throw BankError.encoding }
            let jsonText: String
            if url.pathExtension.lowercased() == "dat" {
                jsonText = try WebViewController.convertDatToJSON(raw)
            } else {
                jsonText = raw
            }
            guard let jsonData = jsonText.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: jsonData),
                  let list = object as? [Any] else { throw BankError.format }
            guard !list.isEmpty else { throw BankError.empty }

            try jsonText.write(to: bankFileURL, atomically: true, encoding: .utf8)
            bankText = jsonText
            bankCount = list.count
            updateInfo()
            pushBank()
        } catch {
            showAlert("导入失败", message: error.localizedDescription)
        }
    }

    /// QACE1 .dat：每行 `Q<TAB>题干<TAB>答案<TAB>选项...`，字段里 \t \n \\ 为转义。
    private static func convertDatToJSON(_ text: String) throws -> String {
        var questions: [[String: Any]] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3, fields[0] == "Q" else { continue }
            var options: [String] = []
            if fields.count > 3 {
                for index in 3..<fields.count {
                    options.append(unescapeField(fields[index]))
                }
            }
            questions.append(["s": unescapeField(fields[1]),
                              "a": unescapeField(fields[2]),
                              "o": options])
        }
        guard !questions.isEmpty else { throw BankError.empty }
        let data = try JSONSerialization.data(withJSONObject: questions)
        guard let json = String(data: data, encoding: .utf8) else { throw BankError.encoding }
        return json
    }

    private static func unescapeField(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        var index = value.startIndex
        while index < value.endIndex {
            let char = value[index]
            if char == "\\" {
                let next = value.index(after: index)
                if next < value.endIndex {
                    switch value[next] {
                    case "t": out.append("\t")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "\\": out.append("\\")
                    default: out.append(value[next])
                    }
                    index = value.index(after: next)
                    continue
                }
            }
            out.append(char)
            index = value.index(after: index)
        }
        return out
    }

    private func pushBank(attempt: Int = 0) {
        guard let text = bankText else { return }
        let js = "window.QZA && window.QZA.setBankText(\(WebViewController.jsStringLiteral(text))); !!(window.QZA && window.QZA.version)"
        webView.evaluateJavaScript(js) { [weak self] result, error in
            guard let self = self else { return }
            if error == nil, let ready = result as? Bool, ready { return }
            guard attempt < 20 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.pushBank(attempt: attempt + 1)
            }
        }
    }

    /// 把 Swift 字符串安全地塞进 JS 字面量（JSON 编码，转义行分隔符）。
    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let json = String(data: data, encoding: .utf8),
              json.count >= 2 else { return "\"\"" }
        let inner = String(json.dropFirst().dropLast())
        return inner
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    // MARK: - 自动

    @objc private func toggleAuto() {
        autoOn.toggle()
        defaults.set(autoOn, forKey: autoKey)
        autoButton.setTitle(autoOn ? "自动:开" : "自动:关", for: .normal)
        syncAutoToPage()
        updateInfo()
    }

    private func syncAutoToPage() {
        let js = "window.QZA && window.QZA.setAuto(\(autoOn ? "true" : "false")); 0"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - 套数与显示

    @objc private func editSettings() {
        let alert = UIAlertController(title: "答题设置",
                                      message: "套数 1–100（0 = 不限）\n点击间隔 100–1000 毫秒",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "套数 1-100"
            field.text = String(self.rounds)
            field.keyboardType = .numberPad
            field.textAlignment = .center
        }
        alert.addTextField { field in
            field.placeholder = "点击间隔 100-1000 ms"
            field.text = String(self.gap)
            field.keyboardType = .numberPad
            field.textAlignment = .center
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self, weak alert] _ in
            guard let self = self else { return }
            let fields = alert?.textFields ?? []
            let roundsText = (fields.count > 0 ? fields[0].text : nil) ?? ""
            let gapText = (fields.count > 1 ? fields[1].text : nil) ?? ""

            var value = Int(roundsText.trimmingCharacters(in: .whitespaces)) ?? 0
            if value < 0 { value = 0 }
            if value > 100 { value = 100 }
            self.rounds = value
            self.doneRounds = 0
            self.defaults.set(value, forKey: "qza_rounds")

            var gapValue = Int(gapText.trimmingCharacters(in: .whitespaces)) ?? 300
            if gapValue < 100 { gapValue = 100 }
            if gapValue > 1000 { gapValue = 1000 }
            self.gap = gapValue
            self.defaults.set(gapValue, forKey: "qza_gap")

            self.updateRoundsButton()
            self.syncSettingsToPage()
            self.updateInfo()
        })
        present(alert, animated: true)
    }

    @objc private func toggleDisplay() {
        let order = ["all", "answer", "none"]
        let index = order.firstIndex(of: displayMode) ?? 0
        displayMode = order[(index + 1) % order.count]
        defaults.set(displayMode, forKey: "qza_display")
        updateDisplayButton()
        syncSettingsToPage()
        updateInfo()
    }

    private func updateRoundsButton() {
        roundsButton.setTitle("设置", for: .normal)
    }

    private func updateDisplayButton() {
        let label: String
        switch displayMode {
        case "answer": label = "显示:答"
        case "none": label = "显示:隐"
        default: label = "显示:全"
        }
        displayButton.setTitle(label, for: .normal)
    }

    private func syncSettingsToPage() {
        let js = "window.QZA && window.QZA.setRounds(\(rounds)); window.QZA && window.QZA.setGap(\(gap)); window.QZA && window.QZA.setDisplay('\(displayMode)'); 0"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - 工具

    private static func boolValue(_ any: Any?) -> Bool? {
        guard let any = any else { return nil }
        if let value = any as? Bool { return value }
        if let value = any as? Int { return value != 0 }
        if let value = any as? NSNumber { return value.boolValue }
        return nil
    }

    private func showAlert(_ title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }
}

// MARK: - 导航

extension WebViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        lastMatched = false
        updateInfo()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pushBank()
        syncAutoToPage()
        syncSettingsToPage()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        // 登录跳转失败/取消很常见，不弹窗
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // 同上
    }
}

// MARK: - 新窗口

extension WebViewController: WKUIDelegate {

    // 页面里的 alert / confirm / prompt：不处理的话题库系统一句提示就能把答题流程卡死
    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        guard presentedViewController == nil else {
            completionHandler()
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        guard presentedViewController == nil else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard presentedViewController == nil else {
            completionHandler(defaultText)
            return
        }
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { field in field.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak alert] _ in
            completionHandler(alert?.textFields?.first?.text)
        })
        present(alert, animated: true)
    }
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}

// MARK: - 文件选择

extension WebViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        importBankFile(url)
    }
}

// MARK: - JS 回调

extension WebViewController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == messageName, let body = message.body as? [String: Any] else { return }
        if let count = body["bank"] as? Int, count > 0 {
            bankCount = count
        }
        if let matched = WebViewController.boolValue(body["matched"]) {
            lastMatched = matched
        }
        if let score = body["score"] as? Int {
            lastScore = score
        }
        if let auto = WebViewController.boolValue(body["auto"]), auto != autoOn {
            autoOn = auto
            defaults.set(autoOn, forKey: autoKey)
            autoButton.setTitle(autoOn ? "自动:开" : "自动:关", for: .normal)
        }
        if let value = body["rounds"] as? Int, value >= 0 {
            rounds = value
            updateRoundsButton()
        }
        if let value = body["done"] as? Int, value >= 0 {
            doneRounds = value
        }
        if let value = body["gap"] as? Int, value >= 100 {
            gap = min(1000, value)
            defaults.set(gap, forKey: "qza_gap")
        }
        if let mode = body["display"] as? String, ["all", "answer", "none"].contains(mode) {
            displayMode = mode
            defaults.set(mode, forKey: "qza_display")
            updateDisplayButton()
        }
        updateInfo()
    }
}

// MARK: - 防止 WKUserContentController 强引用 WebViewController

private final class ScriptBridge: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - 错误

enum BankError: LocalizedError {
    case encoding
    case format
    case empty

    var errorDescription: String? {
        switch self {
        case .encoding:
            return "文件不是 UTF-8 文本"
        case .format:
            return "题库格式不正确：需要 JSON 数组（可用 tools/bank2json.py 转换 xlsx / .dat）"
        case .empty:
            return "题库里没有题目"
        }
    }
}
