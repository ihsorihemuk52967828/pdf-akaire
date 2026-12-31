import Cocoa
import WebKit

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
        if let folder = UserDefaults.standard.string(forKey: "defaultOutputFolder"),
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

    private func report() {
        let folder = UserDefaults.standard.string(forKey: "defaultOutputFolder")
        let arg = folder.map { "'\($0.replacingOccurrences(of: "'", with: "\\'"))'" } ?? "null"
        webView?.evaluateJavaScript("window.__folderSetting && window.__folderSetting(\(arg))",
                                    completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        switch action {
        case "getFolder":
            report()
        case "clearFolder":
            UserDefaults.standard.removeObject(forKey: "defaultOutputFolder")
            report()
        case "chooseFolder":
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "選ぶ"
            panel.message = "既定の出力先フォルダを選んでください"
            if let folder = UserDefaults.standard.string(forKey: "defaultOutputFolder") {
                panel.directoryURL = URL(fileURLWithPath: folder)
            }
            panel.begin { [weak self] response in
                if response == .OK, let url = panel.url {
                    UserDefaults.standard.set(url.path, forKey: "defaultOutputFolder")
                }
                self?.report()
            }
        default:
            break
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKUIDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    let bridge = SaveBridge()
    let settingsBridge = SettingsBridge()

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
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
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

func makeMenus() {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu()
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
makeMenus()
app.run()
