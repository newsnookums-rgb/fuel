// Fuel for iPhone: the same page as the web and Android versions (index.html), full screen, with the phone
// hooks Android's MainActivity gave it as window.Native. The diary lives on the phone (the page's own storage plus
// a copy in this app's Documents folder) and, once his own Apps Script (Code.gs) is connected in Settings, every
// save also goes to Fuel log iPhone.json in his Drive (his pick, 13 Dec 2026; Drive was off from 30 Nov).
// WKWebView has no synchronous bridge, so the hooks the page reads at once (steps, readLocal, driveName) go
// through prompt(), which WebKit lets the app answer before the page carries on.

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

  // SHIM START: window.Native with the names Android's shell used; Drive goes through his Apps Script
  // (noDrive stays: the workout plan is still not loaded from Drive here)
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
      saveLog: (log, state) => post('saveLog', {log, state}),
      driveName: () => prompt('fuel:driveName') || '',
      pickDrive: () => post('pickDrive')
    };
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
    case "saveLog":
      saveLocal(a["state"] as? String ?? "")
      upload(a["log"] as? String ?? "")
    case "pickDrive": pickDrive()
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

  // Drive, through his own Apps Script (Code.gs beside the page): Settings > Choose Drive file takes its web app
  // link and the key connect() printed, once; a ping proves both before they are kept beside the diary copy.
  // Every save then sends the whole log to Fuel log iPhone.json in his Fuel folder.
  static let logName = "Fuel log iPhone.json"
  private struct Drive: Codable { var url: String; var k: String }
  private var driveFile: URL { docs.appendingPathComponent("drive.json") }
  private var drive: Drive? {
    (try? Data(contentsOf: driveFile)).flatMap { try? JSONDecoder().decode(Drive.self, from: $0) }
  }
  private var sending = false
  private var waiting: String?
  private var bg = UIBackgroundTaskIdentifier.invalid

  private func pickDrive() {
    let box = UIAlertController(title: "Connect to Drive",
                                message: "Paste your Fuel script's web app link (it ends in /exec), then the key connect() printed.",
                                preferredStyle: .alert)
    for (hint, now) in [("https://script.google.com/macros/s/…/exec", drive?.url), ("Key", drive?.k)] {
      box.addTextField { f in
        f.placeholder = hint
        f.text = now
        f.autocorrectionType = .no
        f.autocapitalizationType = .none
        f.clearButtonMode = .whileEditing
      }
    }
    box.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    box.addAction(UIAlertAction(title: "Connect", style: .default) { [weak box] _ in
      let t = (box?.textFields ?? []).map { ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
      let d = Drive(url: t.first ?? "", k: t.count == 2 ? t[1] : "")
      var c = URLComponents(string: d.url)
      c?.queryItems = [URLQueryItem(name: "k", value: d.k), URLQueryItem(name: "a", value: "ping")]
      guard d.url.hasPrefix("https://script.google.com/macros/s/"), d.url.hasSuffix("/exec"), !d.k.isEmpty,
            let ping = c?.url else {
        return self.call("toast(m)", ["m": "The link starts https://script.google.com and ends in /exec; the key goes below it"])
      }
      self.script(URLRequest(url: ping, timeoutInterval: 30)) { ok in
        guard ok else { return self.call("toast(m)", ["m": "Couldn't reach your script with that link and key"]) }
        try? JSONEncoder().encode(d).write(to: self.driveFile, options: .atomic)
        self.call("window.__drive(n)", ["n": Page.logName])
      }
    })
    present(box, animated: true)
  }

  // the whole log on every save, one send at a time with the newest waiting, so an older log never lands last
  private func upload(_ log: String) {
    if sending { waiting = log; return }
    guard let d = drive, let u = URL(string: d.url),
          let obj = try? JSONSerialization.jsonObject(with: Data(log.utf8)),
          let body = try? JSONSerialization.data(withJSONObject: ["k": d.k, "a": "save", "log": obj]) else { return }
    var r = URLRequest(url: u, timeoutInterval: 60)
    r.httpMethod = "POST"
    r.setValue("text/plain", forHTTPHeaderField: "Content-Type")
    r.httpBody = body
    sending = true
    bg = UIApplication.shared.beginBackgroundTask { self.endBg() }  // finishes even if he leaves the app at once
    script(r) { ok in
      self.sending = false
      self.endBg()
      self.call("window.__saved(s)", ["s": ok ? "drive" : "drive-error"])
      if let next = self.waiting { self.waiting = nil; self.upload(next) }
    }
  }

  private func endBg() {
    UIApplication.shared.endBackgroundTask(bg)
    bg = .invalid
  }

  // one call to his script; ok when it answers {"ok":true}. Google answers from a second address, and URLSession
  // follows that redirect, turning the POST into the GET that collects doPost's reply
  private func script(_ r: URLRequest, _ done: @escaping (Bool) -> Void) {
    URLSession.shared.dataTask(with: r) { data, _, _ in
      let o = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
      DispatchQueue.main.async { done(o?["ok"] as? Bool ?? false) }
    }.resume()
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
    case "fuel:driveName":
      completionHandler(drive == nil ? "" : Page.logName)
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
