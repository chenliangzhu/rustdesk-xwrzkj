import UIKit
import Flutter
import AVFoundation
import CoreGraphics
import WebKit

private final class XwrzOfficePdfConverter: NSObject, WKNavigationDelegate {
  private var webView: WKWebView?
  private var completion: ((Result<URL, Error>) -> Void)?
  private var outputURL: URL?
  private var isLandscape: Bool = false
  private var timeoutWorkItem: DispatchWorkItem?

  func convert(
    inputURL: URL,
    outputURL: URL,
    isLandscape: Bool,
    hostWindow: UIWindow?,
    completion: @escaping (Result<URL, Error>) -> Void
  ) {
    self.outputURL = outputURL
    self.isLandscape = isLandscape
    self.completion = completion

    let paperW: CGFloat = isLandscape ? 841.89 : 595.28
    let paperH: CGFloat = isLandscape ? 595.28 : 841.89

    let config = WKWebViewConfiguration()
    let wv = WKWebView(frame: CGRect(x: -2000, y: -2000, width: paperW, height: paperH), configuration: config)
    wv.navigationDelegate = self
    wv.isOpaque = true
    wv.backgroundColor = .white
    if let host = hostWindow {
      host.addSubview(wv)
    }
    self.webView = wv

    let timeout = DispatchWorkItem { [weak self] in
      self?.finish(with: .failure(NSError(
        domain: "XwrzPrint",
        code: -10,
        userInfo: [NSLocalizedDescriptionKey: "文档排版渲染超时，请尝试先转为 PDF 后再打印"]
      )))
    }
    self.timeoutWorkItem = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 25.0, execute: timeout)

    let ext = inputURL.pathExtension.lowercased()
    if ["txt", "csv", "md", "log", "json", "xml"].contains(ext),
       let rawData = try? Data(contentsOf: inputURL) {
      let text = String(data: rawData, encoding: .utf8)
        ?? String(
          data: rawData,
          encoding: String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
              CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
          )
        )
        ?? String(decoding: rawData, as: UTF8.self)
      let escaped = text
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
      let html = """
      <!doctype html><html><head><meta charset="utf-8">
      <style>
        body { margin: 0; padding: 8px; background: #fff; color: #111;
               font-family: -apple-system, "PingFang SC", sans-serif;
               font-size: 12.5pt; line-height: 1.58; }
        pre { margin: 0; white-space: pre-wrap; word-wrap: break-word; font-family: inherit; }
      </style></head><body><pre>\(escaped)</pre></body></html>
      """
      wv.loadHTMLString(html, baseURL: nil)
    } else {
      wv.loadFileURL(inputURL, allowingReadAccessTo: inputURL.deletingLastPathComponent())
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    // Allow QuickLook / WebKit layout pass to settle before paginating into A4 PDF
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
      self?.exportPaginatedPdf()
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    finish(with: .failure(error))
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    finish(with: .failure(error))
  }

  private func exportPaginatedPdf() {
    guard let wv = self.webView, let outURL = self.outputURL else { return }
    let paperW: CGFloat = isLandscape ? 841.89 : 595.28
    let paperH: CGFloat = isLandscape ? 595.28 : 841.89
    let paperRect = CGRect(x: 0, y: 0, width: paperW, height: paperH)
    let printableRect = paperRect.insetBy(dx: 28, dy: 28)

    let renderer = UIPrintPageRenderer()
    renderer.addPrintFormatter(wv.viewPrintFormatter(), startingAtPageAt: 0)
    renderer.setValue(NSValue(cgRect: paperRect), forKey: "paperRect")
    renderer.setValue(NSValue(cgRect: printableRect), forKey: "printableRect")

    let pdfData = NSMutableData()
    UIGraphicsBeginPDFContextToData(pdfData, paperRect, nil)
    renderer.prepare(forDrawingPages: NSRange(location: 0, length: renderer.numberOfPages))
    let count = max(1, renderer.numberOfPages)
    let bounds = UIGraphicsGetPDFContextBounds()
    for i in 0..<count {
      UIGraphicsBeginPDFPage()
      renderer.drawPage(at: i, in: bounds)
    }
    UIGraphicsEndPDFContext()

    do {
      try pdfData.write(to: outURL, options: .atomic)
      finish(with: .success(outURL))
    } catch {
      finish(with: .failure(error))
    }
  }

  private func finish(with result: Result<URL, Error>) {
    timeoutWorkItem?.cancel()
    timeoutWorkItem = nil
    webView?.navigationDelegate = nil
    webView?.removeFromSuperview()
    webView = nil
    let cb = completion
    completion = nil
    cb?(result)
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var mobilePrintChannel: FlutterMethodChannel?
  private var pendingSharedFile: [String: String]?
  private var activeConverters: [UUID: XwrzOfficePdfConverter] = [:]

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    do {
      // Mix remote audio with other apps while still respecting silent mode.
      try AVAudioSession.sharedInstance().setCategory(.ambient)
    } catch {
      NSLog("Failed to configure audio mixing: %@", error.localizedDescription)
    }
    dummyMethodToEnforceBundling()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    if url.isFileURL {
      handleIncomingSharedFile(url: url)
      return true
    }
    return super.application(app, open: url, options: options)
  }

  // With the UIScene life cycle, the FlutterViewController only exists once the scene
  // connects, and FlutterAppDelegate reaches its engine through `window`. A launch URL
  // also arrives with the scene instead of in launchOptions, so forward it to plugins here.
  func sceneWillConnect(window: UIWindow?, launchURL: URL?) {
    self.window = window
    GeneratedPluginRegistrant.register(with: self)
    setupMobilePrintChannel()
    var launchOptions: [UIApplication.LaunchOptionsKey: Any] = [:]
    if let launchURL = launchURL {
      launchOptions[.url] = launchURL
    }
    _ = super.application(UIApplication.shared, didFinishLaunchingWithOptions: launchOptions)
  }

  func handleIncomingSharedFile(url: URL) {
    let scoped = url.startAccessingSecurityScopedResource()
    defer {
      if scoped {
        url.stopAccessingSecurityScopedResource()
      }
    }

    let originalName = url.lastPathComponent.isEmpty ? "分享文档.pdf" : url.lastPathComponent
    let inboxDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("xwrz_shared_inbox", isDirectory: true)
    try? FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)

    let stamp = Int(Date().timeIntervalSince1970 * 1000)
    let destURL = inboxDir.appendingPathComponent("\(stamp)_\(originalName)")
    do {
      if FileManager.default.fileExists(atPath: destURL.path) {
        try FileManager.default.removeItem(at: destURL)
      }
      try FileManager.default.copyItem(at: url, to: destURL)
    } catch {
      NSLog("XwrzPrint failed to copy incoming shared file: %@", error.localizedDescription)
      return
    }

    let info: [String: String] = [
      "path": destURL.path,
      "name": originalName,
    ]
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if let channel = self.mobilePrintChannel {
        self.pendingSharedFile = info
        channel.invokeMethod("onSharedFile", arguments: info)
      } else {
        self.pendingSharedFile = info
      }
    }
  }

  private func setupMobilePrintChannel() {
    guard mobilePrintChannel == nil,
          let controller = window?.rootViewController as? FlutterViewController else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "com.xwrzkj/mobile_print",
      binaryMessenger: controller.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      switch call.method {
      case "consumePendingSharedFile":
        let item = self.pendingSharedFile
        self.pendingSharedFile = nil
        result(item)

      case "prepareDocument":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result(FlutterError(code: "BAD_ARGS", message: "缺少文件路径", details: nil))
          return
        }
        let orient = (args["orientation"] as? String) ?? "portrait"
        let explicitName = args["fileName"] as? String
        self.handlePrepareDocument(
          path: path,
          explicitName: explicitName,
          isLandscape: orient.lowercased() == "landscape",
          flutterResult: result
        )

      case "renderPdfPage":
        guard let args = call.arguments as? [String: Any],
              let pdfPath = args["pdfPath"] as? String else {
          result(FlutterError(code: "BAD_ARGS", message: "缺少 PDF 路径", details: nil))
          return
        }
        let pageIndex = (args["pageIndex"] as? Int) ?? 1
        let maxWidth = CGFloat((args["maxWidth"] as? Double) ?? 720.0)
        DispatchQueue.global(qos: .userInitiated).async {
          let png = Self.renderPdfPageToPng(pdfPath: pdfPath, pageNumber: pageIndex, maxWidth: maxWidth)
          DispatchQueue.main.async {
            if let data = png {
              result(FlutterStandardTypedData(bytes: data))
            } else {
              result(nil)
            }
          }
        }

      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.mobilePrintChannel = channel
  }

  private func handlePrepareDocument(
    path: String,
    explicitName: String?,
    isLandscape: Bool,
    flutterResult: @escaping FlutterResult
  ) {
    let inputURL = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: inputURL.path) else {
      flutterResult(FlutterError(code: "NOT_FOUND", message: "所选文件不存在或已被清理", details: nil))
      return
    }

    let rawName = (explicitName?.isEmpty == false) ? explicitName! : inputURL.lastPathComponent
    let ext = inputURL.pathExtension.lowercased()
    let outDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("xwrz_print_ready", isDirectory: true)
    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    // 1. Native PDF file -> inspect page count & render Page 1 thumbnail directly
    if ext == "pdf" {
      DispatchQueue.global(qos: .userInitiated).async {
        guard let doc = CGPDFDocument(inputURL as CFURL), doc.numberOfPages > 0 else {
          DispatchQueue.main.async {
            flutterResult(FlutterError(code: "INVALID_PDF", message: "无法解析该 PDF 文件（可能已加密或损坏）", details: nil))
          }
          return
        }
        let count = doc.numberOfPages
        let preview = Self.renderPdfPageToPng(pdfPath: inputURL.path, pageNumber: 1, maxWidth: 720)
        var resp: [String: Any] = [
          "pdfPath": inputURL.path,
          "fileName": rawName,
          "pageCount": count,
          "sourceKind": "pdf",
        ]
        if let png = preview {
          resp["previewPng"] = FlutterStandardTypedData(bytes: png)
        }
        DispatchQueue.main.async {
          flutterResult(resp)
        }
      }
      return
    }

    let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "bmp", "gif", "tif", "tiff"]
    let outPdfURL = outDir.appendingPathComponent("job_\(Int(Date().timeIntervalSince1970 * 1000)).pdf")

    // 2. Image / Photo (including Apple HEIC) -> crisp A4 vector-framed PDF
    if imageExts.contains(ext) || UIImage(contentsOfFile: inputURL.path) != nil {
      DispatchQueue.global(qos: .userInitiated).async {
        guard let image = UIImage(contentsOfFile: inputURL.path) else {
          DispatchQueue.main.async {
            flutterResult(FlutterError(code: "INVALID_IMAGE", message: "无法读取该图片格式", details: nil))
          }
          return
        }
        let paperW: CGFloat = isLandscape ? 841.89 : 595.28
        let paperH: CGFloat = isLandscape ? 595.28 : 841.89
        let pageRect = CGRect(x: 0, y: 0, width: paperW, height: paperH)
        let contentBox = pageRect.insetBy(dx: 24, dy: 24)

        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        do {
          try renderer.writePDF(to: outPdfURL) { ctx in
            ctx.beginPage()
            UIColor.white.setFill()
            ctx.fill(pageRect)
            let imgSize = image.size
            if imgSize.width > 0 && imgSize.height > 0 {
              let scale = min(contentBox.width / imgSize.width, contentBox.height / imgSize.height)
              let dw = imgSize.width * scale
              let dh = imgSize.height * scale
              let dx = contentBox.minX + (contentBox.width - dw) / 2.0
              let dy = contentBox.minY + (contentBox.height - dh) / 2.0
              image.draw(in: CGRect(x: dx, y: dy, width: dw, height: dh))
            }
          }
          let preview = Self.renderPdfPageToPng(pdfPath: outPdfURL.path, pageNumber: 1, maxWidth: 720)
          var resp: [String: Any] = [
            "pdfPath": outPdfURL.path,
            "fileName": rawName,
            "pageCount": 1,
            "sourceKind": "image",
          ]
          if let png = preview {
            resp["previewPng"] = FlutterStandardTypedData(bytes: png)
          }
          DispatchQueue.main.async {
            flutterResult(resp)
          }
        } catch {
          DispatchQueue.main.async {
            flutterResult(FlutterError(code: "PDF_GEN_ERR", message: "图片排版生成 PDF 失败: \(error.localizedDescription)", details: nil))
          }
        }
      }
      return
    }

    // 3. Office (Word / Excel / PPT) & Text / RTF / HTML -> WKWebView + UIPrintPageRenderer A4 pagination
    let cid = UUID()
    let converter = XwrzOfficePdfConverter()
    activeConverters[cid] = converter
    converter.convert(
      inputURL: inputURL,
      outputURL: outPdfURL,
      isLandscape: isLandscape,
      hostWindow: self.window
    ) { [weak self] res in
      self?.activeConverters.removeValue(forKey: cid)
      switch res {
      case .success(let pdfURL):
        DispatchQueue.global(qos: .userInitiated).async {
          let count = CGPDFDocument(pdfURL as CFURL)?.numberOfPages ?? 1
          let preview = Self.renderPdfPageToPng(pdfPath: pdfURL.path, pageNumber: 1, maxWidth: 720)
          var resp: [String: Any] = [
            "pdfPath": pdfURL.path,
            "fileName": rawName,
            "pageCount": max(1, count),
            "sourceKind": "office",
          ]
          if let png = preview {
            resp["previewPng"] = FlutterStandardTypedData(bytes: png)
          }
          DispatchQueue.main.async {
            flutterResult(resp)
          }
        }
      case .failure(let err):
        flutterResult(FlutterError(code: "OFFICE_CONV_ERR", message: "文档转换失败: \(err.localizedDescription)", details: nil))
      }
    }
  }

  private static func renderPdfPageToPng(pdfPath: String, pageNumber: Int, maxWidth: CGFloat) -> Data? {
    let url = URL(fileURLWithPath: pdfPath)
    guard let doc = CGPDFDocument(url as CFURL),
          doc.numberOfPages > 0 else {
      return nil
    }
    let clampedIndex = max(1, min(doc.numberOfPages, pageNumber))
    guard let page = doc.page(at: clampedIndex) else {
      return nil
    }
    var box = page.getBoxRect(.mediaBox)
    if box.width <= 0 || box.height <= 0 {
      box = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
    }
    let rotation = page.rotationAngle % 360
    let isRotated = (rotation == 90 || rotation == 270 || rotation == -90 || rotation == -270)
    let pageW = isRotated ? box.height : box.width
    let pageH = isRotated ? box.width : box.height

    let scale = maxWidth / max(1.0, pageW)
    let targetSize = CGSize(width: round(pageW * scale), height: round(pageH * scale))

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    format.opaque = true
    let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
    let img = renderer.image { rendererCtx in
      let cg = rendererCtx.cgContext
      cg.setFillColor(UIColor.white.cgColor)
      cg.fill(CGRect(origin: .zero, size: targetSize))

      cg.saveGState()
      cg.translateBy(x: 0, y: targetSize.height)
      cg.scaleBy(x: 1.0, y: -1.0)
      let pdfTransform = page.getDrawingTransform(
        .mediaBox,
        rect: CGRect(origin: .zero, size: targetSize),
        rotate: 0,
        preserveAspectRatio: true
      )
      cg.concatenate(pdfTransform)
      cg.drawPDFPage(page)
      cg.restoreGState()
    }
    return img.pngData()
  }

  public func dummyMethodToEnforceBundling() {
    dummy_method_to_enforce_bundling()
    session_get_rgba(nil, 0)
  }
}
