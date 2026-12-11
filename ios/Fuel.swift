// Fuel for iPhone: the same page as the web and Android versions (index.html), full screen, with the phone
// hooks Android's MainActivity gave it as window.Native. Drive is off here (his pick, 30 Nov 2026), so the diary
// lives on the phone: in the page's own storage, plus a copy in this app's Documents folder.
// WKWebView has no synchronous bridge, so the two hooks the page reads at once (steps, readLocal) go through
// prompt(), which WebKit lets the app answer before the page carries on.

import CoreMotion
import ImageIO
import UIKit
import Vision
import WebKit

@main
final class App: UIResponder, UIApplicationDelegate {
  var window: UIWindow?

  func application(_ application: UIApplication,
                   didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    window = UIWindow(frame: UIScreen.main.bounds)
    window?.rootViewController = Page()
    window?.makeKeyAndVisible()
    return true
  }
}

final class Page: UIViewController, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate {
  private var web: WKWebView!
  private let pedometer = CMPedometer()
  private let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
  private var stateFile: URL { docs.appendingPathComponent("fuel_state.json") }

  // SHIM START: window.Native with the names Android's shell used; the Drive card is hidden
  static let shim = """
  (() => {
    const post = (fn, a) => window.webkit.messageHandlers.fuel.postMessage(Object.assign({fn}, a || {}));
    window.Native = {
      noDrive: true,
      get: (id, url) => post('get', {id, url}),
      ocr: (id, data) => post('ocr', {id, data}),
      steps: () => prompt('fuel:steps') || '',
      askSteps: () => post('askSteps'),
      keepAwake: on => post('keepAwake', {on: !!on}),
      readLocal: () => prompt('fuel:readLocal') || '',
      saveLog: (log, state) => post('saveLog', {state}),
      driveName: () => '',
      pickDrive: () => {}
    };
    document.addEventListener('DOMContentLoaded', () => {
      const s = document.createElement('style');
      s.textContent = '.card.set:has(#d-pick){display:none!important}';
      document.head.append(s);
    });
  })();
  """
  // SHIM END

  override func loadView() {
    let cfg = WKWebViewConfiguration()
    cfg.userContentController.add(self, name: "fuel")
    cfg.userContentController.addUserScript(
      WKUserScript(source: Page.shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    cfg.allowsInlineMediaPlayback = true  // the barcode camera plays inside the page, not full screen
    web = WKWebView(frame: .zero, configuration: cfg)
    web.uiDelegate = self
    web.navigationDelegate = self
    web.scrollView.contentInsetAdjustmentBehavior = .never  // the page pads itself with env(safe-area-inset-*)
    web.isOpaque = false
    web.backgroundColor = .systemBackground
    view = web
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    let www = Bundle.main.bundleURL.appendingPathComponent("www")
    web.loadFileURL(www.appendingPathComponent("index.html"), allowingReadAccessTo: www)
  }

  // hooks the page posts
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let a = message.body as? [String: Any], let fn = a["fn"] as? String else { return }
    switch fn {
    case "get": get(id: a["id"] as? String ?? "", url: a["url"] as? String ?? "")
    case "ocr": ocr(id: a["id"] as? String ?? "", data: a["data"] as? String ?? "")
    case "keepAwake": UIApplication.shared.isIdleTimerDisabled = a["on"] as? Bool ?? false
    case "askSteps": countSteps { json in self.call("window.__steps(j)", ["j": json ?? "denied"]) }
    case "saveLog": saveLocal(a["state"] as? String ?? "")
    default: break
    }
  }

  // food lookups go out from the app itself, so no browser rule can block them
  private func get(id: String, url: String) {
    guard let u = URL(string: url) else { return reply(id, 0, "") }
    var r = URLRequest(url: u, timeoutInterval: 25)
    r.setValue("Fuel/1 (personal food diary)", forHTTPHeaderField: "User-Agent")
    URLSession.shared.dataTask(with: r) { data, response, _ in
      let code = (response as? HTTPURLResponse)?.statusCode ?? 0
      let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
      DispatchQueue.main.async { self.reply(id, code, body) }
    }.resume()
  }

  // a photo of a nutrition label, read by the phone's own text reader (Vision); nothing leaves the phone.
  // Each bit of text goes back with its box (0 to 1, from the top left) so the page can rebuild the table rows.
  private func ocr(id: String, data: String) {
    DispatchQueue.global(qos: .userInitiated).async {
      guard let bytes = Data(base64Encoded: data.components(separatedBy: ",").last ?? ""),
            let src = CGImageSourceCreateWithData(bytes as CFData, nil),
            let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        return DispatchQueue.main.async { self.reply(id, 0, "[]") }
      }
      let req = VNRecognizeTextRequest()
      req.recognitionLevel = .accurate
      req.usesLanguageCorrection = false
      try? VNImageRequestHandler(cgImage: img, options: [:]).perform([req])
      let lines: [[String: Any]] = (req.results ?? []).compactMap { o in
        guard let t = o.topCandidates(1).first?.string else { return nil }
        let b = o.boundingBox
        return ["t": t, "x": b.minX, "y": 1 - b.maxY, "w": b.width, "h": b.height]
      }
      let json = (try? JSONSerialization.data(withJSONObject: lines)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
      DispatchQueue.main.async { self.reply(id, 200, json) }
    }
  }

  private func reply(_ id: String, _ code: Int, _ body: String) {
    call("window.__native(id, code, body)", ["id": id, "code": code, "body": body])
  }

  private func call(_ js: String, _ args: [String: Any]) {
    web.callAsyncJavaScript(js, arguments: args, in: nil, in: .page, completionHandler: nil)
  }

  // steps from the phone's own step counter, which keeps the last 7 days; shaped like Android's Steps.java
  private func countSteps(_ done: @escaping (String?) -> Void) {
    guard CMPedometer.isStepCountingAvailable() else { return done(nil) }
    let cal = Calendar.current
    let today = cal.startOfDay(for: Date())
    let counts = Counts()  // a box: the query answers arrive on other threads
    let group = DispatchGroup()
    for i in 0..<7 {
      let start = cal.date(byAdding: .day, value: -i, to: today)!
      let end = i == 0 ? Date() : cal.date(byAdding: .day, value: 1, to: start)!
      let key = Page.dayKey(start)
      group.enter()
      pedometer.queryPedometerData(from: start, to: end) { data, _ in
        DispatchQueue.main.async {
          if let n = data?.numberOfSteps.intValue, n > 0 { counts.days[key] = n }
          group.leave()
        }
      }
    }
    group.notify(queue: .main) {
      let status = CMPedometer.authorizationStatus()
      if status == .denied || status == .restricted { return done(nil) }
      let o: [String: Any] = ["days": counts.days, "lastAt": Int(Date().timeIntervalSince1970 * 1000)]
      done((try? JSONSerialization.data(withJSONObject: o)).flatMap { String(data: $0, encoding: .utf8) })
    }
  }

  final class Counts { var days: [String: Int] = [:] }

  static func dayKey(_ d: Date) -> String {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f.string(from: d)
  }

  // the page's whole state after every change, plus the first copy of each day kept for 14 days (as Android v19)
  private func saveLocal(_ state: String) {
    guard !state.isEmpty else { return }
    try? state.write(to: stateFile, atomically: true, encoding: .utf8)
    let day = docs.appendingPathComponent("state_\(Page.dayKey(Date())).json")
    guard !FileManager.default.fileExists(atPath: day.path) else { return }
    try? state.write(to: day, atomically: true, encoding: .utf8)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: docs.path)) ?? []
    for old in names.filter({ $0.hasPrefix("state_") }).sorted().dropLast(14) {
      try? FileManager.default.removeItem(at: docs.appendingPathComponent(old))
    }
  }

  // the synchronous hooks; any other prompt() gets no answer.
  // @objc on the delegate methods: WebKit finds them by name even if a newer SDK words the types differently.
  @objc func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
               initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
    switch prompt {
    case "fuel:steps":
      if CMPedometer.authorizationStatus() == .authorized { countSteps { completionHandler($0 ?? "") } }
      else { completionHandler("") }
    case "fuel:readLocal":
      completionHandler(try? String(contentsOf: stateFile, encoding: .utf8))
    default:
      completionHandler(nil)
    }
  }

  // the camera for barcodes: the phone's own permission prompt still asks once
  @objc func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
               initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
               decisionHandler: @escaping (WKPermissionDecision) -> Void) {
    decisionHandler(.grant)
  }

  // web links open in Safari; the app only ever shows its own page
  @objc func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    if let u = action.request.url, u.scheme == "http" || u.scheme == "https",
       action.targetFrame?.isMainFrame ?? true {
      UIApplication.shared.open(u)
      return decisionHandler(.cancel)
    }
    decisionHandler(.allow)
  }
}
