import Cocoa
import WebKit

// 設定の保存キー（UserDefaults）
enum SettingKey {
    static let folder = "defaultOutputFolder"
    static let listFormat = "listFormat"
    static let checkUpdates = "checkUpdatesAtLaunch"
    static let skippedVersion = "skippedUpdateVersion"
}

let listFormats: [(value: String, title: String)] = [
    ("txt", "テキスト（.txt）"),
    ("docx", "Word（.docx）"),
    ("md", "Markdown（.md）"),
]

final class SaveBridge: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let token = body["token"] as? String,
              let name = body["name"] as? String,
              let base64 = body["data"] as? String,
              let data = Data(base64Encoded: base64) else { return }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        if let folder = UserDefaults.standard.string(forKey: SettingKey.folder),
           FileManager.default.fileExists(atPath: folder) {
            panel.directoryURL = URL(fileURLWithPath: folder)
        }
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            var ok = false
            if response == .OK, let url = panel.url {
                ok = (try? data.write(to: url)) != nil
            }
            let js = "window.__saveDone && window.__saveDone('\(token)', \(ok))"
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}

final class SettingsBridge: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?

    // 現在の設定を画面側（JavaScript）へ知らせる
    func report() {
        var settings: [String: Any] = [:]
        settings["folder"] = UserDefaults.standard.string(forKey: SettingKey.folder) ?? NSNull()
        settings["listFormat"] = UserDefaults.standard.string(forKey: SettingKey.listFormat) ?? "txt"
        guard let data = try? JSONSerialization.data(withJSONObject: settings),
              let json = String(data: data, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.__appSettings && window.__appSettings(\(json))",
                                    completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        switch action {
        case "getSettings", "getFolder":
            // 以前の版で画面側に保存されていた形式があれば、初回だけ引き継ぐ
            if UserDefaults.standard.string(forKey: SettingKey.listFormat) == nil,
               let local = body["localFormat"] as? String,
               listFormats.contains(where: { $0.value == local }) {
                UserDefaults.standard.set(local, forKey: SettingKey.listFormat)
            }
            report()
        default:
            break
        }
    }
}

// MARK: - 更新チェック

struct UpdateInfo {
    let version: String      // 例: "0.2.0"
    let pageURL: URL
}

enum UpdateChecker {
    static let releasesAPI = URL(string:
        "https://api.github.com/repos/ihsorihemuk52967828/pdf-akaire/releases/latest")!
    static let releasesPage = URL(string:
        "https://github.com/ihsorihemuk52967828/pdf-akaire/releases")!

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    static var enabledAtLaunch: Bool {
        // 未設定のときは確認する
        UserDefaults.standard.object(forKey: SettingKey.checkUpdates) as? Bool ?? true
    }

    // "v0.2.0" のような文字列を数値の並びにする
    static func parts(_ version: String) -> [Int] {
        version.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            .split(separator: ".")
            .map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // GitHub Releases の最新版を確認する。失敗したら nil を返す（作業は止めない）。
    static func fetchLatest(completion: @escaping (UpdateInfo?) -> Void) {
        var request = URLRequest(url: releasesAPI)
        request.timeoutInterval = 10
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("PDF-Akaire/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            var info: UpdateInfo? = nil
            if let data = data,
               (response as? HTTPURLResponse)?.statusCode == 200,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = object["tag_name"] as? String {
                let page = (object["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPage
                info = UpdateInfo(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")),
                                  pageURL: page)
            }
            DispatchQueue.main.async { completion(info) }
        }.resume()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKUIDelegate, NSWindowDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    let bridge = SaveBridge()
    let settingsBridge = SettingsBridge()

    // 設定ウインドウ
    var settingsWindow: NSWindow?
    var folderLabel: NSTextField!
    var formatPopup: NSPopUpButton!
    var updateCheckbox: NSButton!
    var updateStatusLabel: NSTextField!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

        let shim = """
        if (!window.showSaveFilePicker) {
          window.__saveWaiters = {};
          window.__saveDone = function(token, ok) {
            const w = window.__saveWaiters[token];
            if (w) { delete window.__saveWaiters[token]; ok ? w.resolve() : w.reject(new DOMException('cancelled', 'AbortError')); }
          };
          window.showSaveFilePicker = function(options) {
            const suggestedName = (options && options.suggestedName) || 'file';
            return Promise.resolve({
              createWritable: function() {
                let chunks = [];
                return Promise.resolve({
                  write: function(data) { chunks.push(data); return Promise.resolve(); },
                  close: function() {
                    return new Blob(chunks).arrayBuffer().then(function(buf) {
                      const bytes = new Uint8Array(buf);
                      let binary = '';
                      const step = 32768;
                      for (let i = 0; i < bytes.length; i += step) {
                        binary += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
                      }
                      const token = 't' + Date.now() + Math.random().toString(36).slice(2);
                      return new Promise(function(resolve, reject) {
                        window.__saveWaiters[token] = {resolve: resolve, reject: reject};
                        window.webkit.messageHandlers.save.postMessage({
                          token: token, name: suggestedName, data: btoa(binary)
                        });
                      });
                    });
                  }
                });
              }
            });
          };
        }
        """
        config.userContentController.addUserScript(
            WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.add(bridge, name: "save")
        config.userContentController.add(settingsBridge, name: "settings")

        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 860),
                            configuration: config)
        webView.uiDelegate = self
        bridge.webView = webView
        settingsBridge.webView = webView

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "PDF赤入れ"
        window.contentView = webView
        window.center()
        window.makeKeyAndOrderFront(nil)

        if let resources = Bundle.main.resourceURL {
            let index = resources.appendingPathComponent("index.html")
            webView.loadFileURL(index, allowingReadAccessTo: resources)
        }
        NSApp.activate(ignoringOtherApps: true)

        if UpdateChecker.enabledAtLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.checkForUpdates(manual: false)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 設定ウインドウだけが残っている場合は終了しない
        return settingsWindow?.isVisible != true
    }

    // MARK: 設定ウインドウ

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            buildSettingsWindow()
        }
        refreshSettingsControls()
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func label(_ text: String, bold: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        if bold { field.font = .boldSystemFont(ofSize: 13) }
        return field
    }

    private func buildSettingsWindow() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 330),
                           styleMask: [.titled, .closable],
                           backing: .buffered, defer: false)
        win.title = "PDF赤入れの設定"
        win.isReleasedWhenClosed = false
        win.delegate = self

        folderLabel = NSTextField(wrappingLabelWithString: "")
        folderLabel.font = .systemFont(ofSize: 12)
        folderLabel.textColor = .secondaryLabelColor

        let chooseButton = NSButton(title: "フォルダを選ぶ…",
                                    target: self, action: #selector(chooseFolder(_:)))
        let clearButton = NSButton(title: "指定なしに戻す",
                                   target: self, action: #selector(clearFolder(_:)))
        let folderButtons = NSStackView(views: [chooseButton, clearButton])
        folderButtons.orientation = .horizontal
        folderButtons.spacing = 8

        formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for format in listFormats {
            formatPopup.addItem(withTitle: format.title)
            formatPopup.lastItem?.representedObject = format.value
        }
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged(_:))

        updateCheckbox = NSButton(checkboxWithTitle: "起動時に新しい版を確認する",
                                  target: self, action: #selector(updateCheckboxChanged(_:)))
        let checkNowButton = NSButton(title: "いま確認する",
                                      target: self, action: #selector(checkNow(_:)))
        updateStatusLabel = NSTextField(wrappingLabelWithString: "")
        updateStatusLabel.font = .systemFont(ofSize: 12)
        updateStatusLabel.textColor = .secondaryLabelColor

        let note = NSTextField(wrappingLabelWithString:
            "書き出しのときは、保存ダイアログで出力先をその場で変更できます。" +
            "新しい版の確認では、GitHubへ版の情報だけを問い合わせます。PDFや赤字の内容は送られません。")
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [
            label("既定の出力先フォルダ", bold: true),
            folderLabel,
            folderButtons,
            label("指示一覧の形式", bold: true),
            formatPopup,
            label("新しい版の確認", bold: true),
            updateCheckbox,
            checkNowButton,
            updateStatusLabel,
            note,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            folderLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            updateStatusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            note.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        win.contentView = content
        settingsWindow = win
    }

    private func refreshSettingsControls() {
        let folder = UserDefaults.standard.string(forKey: SettingKey.folder)
        folderLabel.stringValue = folder ?? "（指定なし。保存ダイアログで指定します）"
        let format = UserDefaults.standard.string(forKey: SettingKey.listFormat) ?? "txt"
        if let index = listFormats.firstIndex(where: { $0.value == format }) {
            formatPopup.selectItem(at: index)
        }
        updateCheckbox.state = UpdateChecker.enabledAtLaunch ? .on : .off
        updateStatusLabel.stringValue = "現在の版：\(UpdateChecker.currentVersion)"
    }

    @objc func chooseFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "選ぶ"
        panel.message = "既定の出力先フォルダを選んでください"
        if let folder = UserDefaults.standard.string(forKey: SettingKey.folder) {
            panel.directoryURL = URL(fileURLWithPath: folder)
        }
        if let win = settingsWindow {
            panel.beginSheetModal(for: win) { [weak self] response in
                if response == .OK, let url = panel.url {
                    UserDefaults.standard.set(url.path, forKey: SettingKey.folder)
                    self?.refreshSettingsControls()
                    self?.settingsBridge.report()
                }
            }
        }
    }

    @objc func clearFolder(_ sender: Any?) {
        UserDefaults.standard.removeObject(forKey: SettingKey.folder)
        refreshSettingsControls()
        settingsBridge.report()
    }

    @objc func formatChanged(_ sender: Any?) {
        guard let value = formatPopup.selectedItem?.representedObject as? String else { return }
        UserDefaults.standard.set(value, forKey: SettingKey.listFormat)
        settingsBridge.report()
    }

    @objc func updateCheckboxChanged(_ sender: Any?) {
        UserDefaults.standard.set(updateCheckbox.state == .on, forKey: SettingKey.checkUpdates)
    }

    @objc func checkNow(_ sender: Any?) {
        updateStatusLabel.stringValue = "新しい版を確認しています…"
        checkForUpdates(manual: true)
    }

    // MARK: 更新チェック

    @objc func checkForUpdatesMenu(_ sender: Any?) {
        checkForUpdates(manual: true)
    }

    func checkForUpdates(manual: Bool) {
        UpdateChecker.fetchLatest { [weak self] info in
            guard let self = self else { return }
            guard let info = info else {
                if manual {
                    self.showUpdateMessage("新しい版を確認できませんでした",
                        informative: "インターネットに接続できないか、配布ページに届きませんでした。作業はそのまま続けられます。")
                }
                return
            }
            let current = UpdateChecker.currentVersion
            if UpdateChecker.isNewer(info.version, than: current) {
                let skipped = UserDefaults.standard.string(forKey: SettingKey.skippedVersion)
                if !manual && skipped == info.version {
                    return
                }
                self.showUpdateAvailable(info, current: current)
            } else if manual {
                self.showUpdateMessage("新しい版はありません",
                    informative: "現在の版（\(current)）が最新です。")
            }
            if manual {
                self.updateStatusLabel?.stringValue =
                    "現在の版：\(current)／配布中の最新版：\(info.version)"
            }
        }
    }

    private func showUpdateAvailable(_ info: UpdateInfo, current: String) {
        let alert = NSAlert()
        alert.messageText = "PDF赤入れの新しい版 \(info.version) があります"
        alert.informativeText = "現在の版は \(current) です。配布ページから新しい版をダウンロードして、Applicationsフォルダの「PDF赤入れ.app」と置き換えてください。自動では置き換えません。"
        alert.addButton(withTitle: "配布ページを開く")
        alert.addButton(withTitle: "あとで")
        alert.addButton(withTitle: "この版は知らせない")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(info.pageURL)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(info.version, forKey: SettingKey.skippedVersion)
        default:
            break
        }
    }

    private func showUpdateMessage(_ message: String, informative: String) {
        if settingsWindow?.isVisible == true {
            updateStatusLabel.stringValue = informative
            return
        }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // prompt()
    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "キャンセル")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let response = alert.runModal()
        completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
    }

    // confirm()
    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "キャンセル")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    // alert()
    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
        completionHandler()
    }

    // <input type="file">
    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.begin { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }
}

func makeMenus(delegate: AppDelegate) {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu()
    let about = appMenu.addItem(withTitle: "PDF赤入れについて",
                                action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                                keyEquivalent: "")
    about.target = NSApp
    appMenu.addItem(NSMenuItem.separator())
    let settings = appMenu.addItem(withTitle: "設定…",
                                   action: #selector(AppDelegate.showSettings(_:)),
                                   keyEquivalent: ",")
    settings.target = delegate
    let check = appMenu.addItem(withTitle: "新しい版を確認…",
                                action: #selector(AppDelegate.checkForUpdatesMenu(_:)),
                                keyEquivalent: "")
    check.target = delegate
    appMenu.addItem(NSMenuItem.separator())
    appMenu.addItem(withTitle: "PDF赤入れを終了",
                    action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appMenuItem.submenu = appMenu

    let editMenuItem = NSMenuItem()
    mainMenu.addItem(editMenuItem)
    let editMenu = NSMenu(title: "編集")
    editMenu.addItem(withTitle: "取り消す", action: Selector(("undo:")), keyEquivalent: "z")
    let redo = editMenu.addItem(withTitle: "やり直す", action: Selector(("redo:")), keyEquivalent: "Z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    editMenu.addItem(NSMenuItem.separator())
    editMenu.addItem(withTitle: "切り取る", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "すべてを選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenuItem.submenu = editMenu

    NSApp.mainMenu = mainMenu
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
makeMenus(delegate: delegate)
app.run()
