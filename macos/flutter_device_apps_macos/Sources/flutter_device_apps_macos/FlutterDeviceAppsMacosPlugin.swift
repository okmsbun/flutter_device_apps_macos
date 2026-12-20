import Cocoa
import FlutterMacOS

private enum AppActionError: LocalizedError {
  case unavailable, unresolvedPath, launchFailed

  var errorDescription: String? {
    switch self {
    case .unavailable: return "The selected app is unavailable."
    case .unresolvedPath: return "Use the resolved app path from the app lookup."
    case .launchFailed: return "macOS did not report a running app."
    }
  }
}

public class FlutterDeviceAppsMacosPlugin: NSObject, FlutterPlugin {
  private let scanner: MacosAppScanner
  private let searchFolders: AppSearchFolders
  private let searchSpotlight: (@escaping ([URL]) -> Void) -> Void
  private let defaultAppForFile: (URL) -> URL?
  private let appsForFile: (URL) -> [URL]
  private let openFile: (URL, URL, @escaping (Error?) -> Void) -> Void
  private let worker = DispatchQueue(label: "flutter_device_apps_macos/scan", qos: .userInitiated)
  // Measuring bundle sizes can take seconds, so it must not delay other requests.
  private let sizeWorker = DispatchQueue(label: "flutter_device_apps_macos/size", qos: .userInitiated)
  private let openApplication: (URL, @escaping (Error?) -> Void) -> Void
  private let revealApplication: (URL) -> Void
  private let trashApplication: (URL) throws -> Void

  public override convenience init() {
    self.init(scanner: MacosAppScanner(), searchFolders: .shared)
  }

  init(
    scanner: MacosAppScanner,
    searchFolders: AppSearchFolders = AppSearchFolders(),
    searchSpotlight: @escaping (@escaping ([URL]) -> Void) -> Void = SpotlightAppSearch.search,
    defaultAppForFile: @escaping (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) },
    appsForFile: @escaping (URL) -> [URL] = { NSWorkspace.shared.urlsForApplications(toOpen: $0) },
    openFile: @escaping (URL, URL, @escaping (Error?) -> Void) -> Void = { file, app, finish in
      NSWorkspace.shared.open([file], withApplicationAt: app, configuration: .init()) { runningApp, error in
        finish(error ?? (runningApp == nil ? AppActionError.launchFailed : nil))
      }
    },
    openApplication: @escaping (URL, @escaping (Error?) -> Void) -> Void = { url, finish in
      NSWorkspace.shared.openApplication(at: url, configuration: .init()) { app, error in
        finish(error ?? (app == nil ? AppActionError.launchFailed : nil))
      }
    },
    revealApplication: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
    trashApplication: @escaping (URL) throws -> Void = {
      try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }
  ) {
    self.scanner = scanner
    self.searchFolders = searchFolders
    self.searchSpotlight = searchSpotlight
    self.defaultAppForFile = defaultAppForFile
    self.appsForFile = appsForFile
    self.openFile = openFile
    self.openApplication = openApplication
    self.revealApplication = revealApplication
    self.trashApplication = trashApplication
    super.init()
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "flutter_device_apps_macos/methods",
      binaryMessenger: registrar.messenger
    )
    let instance = FlutterDeviceAppsMacosPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    do {
      switch call.method {
      case "listApps":
        let options = try AppListOptions(arguments: call.arguments)
        let scan: ([URL]) -> Void = { candidates in
          self.performQuery(
            errorCode: "ERR_LIST", includesSize: options.includeSize, result: result
          ) { roots in
            try self.scanner.listApps(
              options: options, additionalRoots: roots, spotlightCandidates: candidates
            ).map(Self.encodeApp)
          }
        }
        if options.includeSpotlight {
          searchSpotlight(scan)
        } else {
          scan([])
        }
      case "listRunningApps":
        DispatchQueue.main.async {
          result(NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }.map(Self.encodeRunningApp))
        }
      case "getDefaultAppForFile":
        let arguments = try AppMethodArguments(call.arguments, method: call.method)
        let path = try arguments.absolutePath("filePath")
        performQuery(errorCode: "ERR_DEFAULT_APP", result: result) { _ in
          guard let url = self.defaultAppForFile(URL(fileURLWithPath: path)),
                url.isFileURL else { return nil }
          return try self.scanner.getApp(target: .appPath(url.path), options: AppListOptions())
        }
      case "listAppsForFile":
        let arguments = try AppMethodArguments(call.arguments, method: call.method)
        let path = try arguments.absolutePath("filePath")
        performQuery(errorCode: "ERR_FILE_HANDLERS", result: result) { _ in
          let targets = self.appsForFile(URL(fileURLWithPath: path))
            .filter(\.isFileURL)
            .map { AppLookupTarget.appPath($0.path) }
          return try self.scanner.getApps(targets: targets, options: AppListOptions())
        }
      case "openFileWithApp":
        let arguments = try AppMethodArguments(call.arguments, method: call.method)
        let path = try arguments.absolutePath("filePath")
        let target = try AppLookupTarget.appPath(arguments.absolutePath("appPath"))
        performAppAction(target, errorCode: "ERR_OPEN_FILE", result: result) { app, finish in
          self.openFile(URL(fileURLWithPath: path), app, finish)
        }
      case "addAppSearchFolder":
        addAppSearchFolder(result: result)
      case "listAppSearchFolders":
        perform(errorCode: "ERR_SEARCH_FOLDERS", result: result) { self.searchFolders.list() }
      case "removeAppSearchFolder":
        let arguments = try AppMethodArguments(call.arguments, method: call.method)
        guard let id = try arguments.string("id"),
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw AppScanError.invalidArgument("A search folder id is required")
        }
        perform(errorCode: "ERR_SEARCH_FOLDERS", result: result) {
          try self.searchFolders.remove(id: id)
          return nil
        }
      case "getApp":
        let request = try AppLookupRequest(arguments: call.arguments)
        performQuery(
          errorCode: "ERR_GET", includesSize: request.options.includeSize, result: result
        ) { _ in
          try self.scanner.getApp(target: request.target, options: request.options).map(Self.encodeApp)
        }
      case "getApps":
        let request = try AppBatchLookupRequest(arguments: call.arguments)
        performQuery(
          errorCode: "ERR_GET_APPS", includesSize: request.options.includeSize, result: result
        ) { _ in
          try self.scanner.getApps(targets: request.targets, options: request.options).map(Self.encodeApp)
        }
      case "getAppIcon":
        try performLookup(call, errorCode: "ERR_GET_ICON", result: result) { target in
          try self.scanner.getAppIcon(target: target).map { FlutterStandardTypedData(bytes: $0) }
        }
      case "isAppInstalled":
        try performLookup(call, errorCode: "ERR_QUERY", result: result) { target in
          try self.scanner.isAppInstalled(target: target)
        }
      case "isSystemApp":
        try performLookup(call, errorCode: "ERR_QUERY", result: result) { target in
          try self.scanner.isSystemApp(target: target)
        }
      case "isAppLaunchable":
        try performLookup(call, errorCode: "ERR_QUERY", result: result) { target in
          try self.scanner.isAppLaunchable(target: target)
        }
      case "detectAppFrameworks", "detectAppTechnologies":
        try performLookup(call, errorCode: "ERR_FRAMEWORK_SCAN", result: result) { target in
          try self.scanner.detectAppTechnologies(
            target: target, includeAdditionalTechnologies: call.method == "detectAppTechnologies"
          )
        }
      case "getInstallSourceInfo":
        try performLookup(call, errorCode: "ERR_INSTALL_SOURCE", result: result) { target in
          try self.scanner.getInstallSourceInfo(target: target)
        }
      case "getDeclaredCapabilities":
        try performLookup(call, errorCode: "ERR_CAPABILITIES", result: result) { target in
          try self.scanner.getDeclaredCapabilities(target: target)?.mapValues(Self.encodePropertyListValue)
        }
      case "openApp":
        let target = try AppMethodArguments(call.arguments, method: call.method).lookupTarget()
        performAppAction(target, errorCode: "ERR_OPEN", result: result, action: openApplication)
      case "revealAppInFinder":
        let target = try AppMethodArguments(call.arguments, method: call.method).lookupTarget()
        performAppAction(target, errorCode: "ERR_REVEAL", result: result) { url, finish in
          self.revealApplication(url)
          finish(nil)
        }
      case "moveAppToTrash":
        let target = try AppMethodArguments(call.arguments, method: call.method).lookupTarget()
        guard case .appPath(let path) = target else {
          throw AppScanError.invalidArgument("moveAppToTrash requires an absolute appPath")
        }
        performAppAction(target, errorCode: "ERR_TRASH", result: result) { url, finish in
          guard url.path == path else { throw AppActionError.unresolvedPath }
          try self.trashApplication(url)
          finish(nil)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    } catch {
      result(FlutterError(code: "ARG", message: error.localizedDescription, details: nil))
    }
  }

  private static func encodeRunningApp(_ app: NSRunningApplication) -> [String: Any] {
    var fields: [String: Any] = ["isActive": app.isActive]
    fields["appName"] = app.localizedName
    fields["bundleIdentifier"] = app.bundleIdentifier
    fields["appPath"] = app.bundleURL?.path
    let pid = app.processIdentifier
    if pid > 0 { fields["processIdentifier"] = Int(pid) }
    return fields
  }

  private static func encodeApp(_ app: [String: Any]) -> [String: Any] {
    var encoded = app
    if let bytes = app["iconBytes"] as? Data {
      encoded["iconBytes"] = FlutterStandardTypedData(bytes: bytes)
    }
    return encoded
  }

  private static func encodePropertyListValue(_ value: Any) -> Any {
    switch value {
    case let dictionary as [String: Any]: return dictionary.mapValues(encodePropertyListValue)
    case let array as [Any]: return array.map(encodePropertyListValue)
    case let data as Data: return FlutterStandardTypedData(bytes: data)
    case let date as Date: return date.ISO8601Format()
    default: return value
    }
  }

  private func addAppSearchFolder(result: @escaping FlutterResult) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.treatsFilePackagesAsDirectories = false
    panel.message = "Choose a folder to scan for apps."
    panel.begin { response in
      guard response == .OK, let folder = panel.url else {
        result(nil)
        return
      }
      self.perform(errorCode: "ERR_SEARCH_FOLDERS", result: result) {
        defer { folder.stopAccessingSecurityScopedResource() }
        return try self.searchFolders.add(folder)
      }
    }
  }

  private func performLookup(
    _ call: FlutterMethodCall, errorCode: String, result: @escaping FlutterResult,
    operation: @escaping (AppLookupTarget) throws -> Any?
  ) throws {
    let arguments = try AppMethodArguments(call.arguments, method: call.method)
    let target = try arguments.lookupTarget()
    performQuery(errorCode: errorCode, result: result) { _ in try operation(target) }
  }

  private func performQuery(
    errorCode: String, includesSize: Bool = false, result: @escaping FlutterResult,
    operation: @escaping ([URL]) throws -> Any?
  ) {
    perform(errorCode: errorCode, on: includesSize ? sizeWorker : worker, result: result) {
      let access = self.searchFolders.start()
      defer { access.stop() }
      return try operation(access.urls)
    }
  }

  private func performAppAction(
    _ target: AppLookupTarget, errorCode: String, result: @escaping FlutterResult,
    action: @escaping (URL, @escaping (Error?) -> Void) throws -> Void
  ) {
    worker.async {
      let access = self.searchFolders.start()
      func finish(_ error: Error?) {
        access.stop()
        let response = error.map { failure in
          let native = failure as NSError
          let code = (failure as? AppActionError) == .unavailable ? "APP_UNAVAILABLE" : errorCode
          return FlutterError(
            code: code, message: native.localizedDescription,
            details: ["domain": native.domain, "code": native.code]
          )
        }
        DispatchQueue.main.async { result(response) }
      }

      do {
        guard let (url, _) = try self.scanner.resolveApp(target: target) else {
          throw AppActionError.unavailable
        }
        try action(url, finish)
      } catch {
        finish(error)
      }
    }
  }

  private func perform(
    errorCode: String, on queue: DispatchQueue? = nil, result: @escaping FlutterResult,
    operation: @escaping () throws -> Any?
  ) {
    (queue ?? worker).async {
      do {
        let response = try operation()
        DispatchQueue.main.async { result(response) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: errorCode, message: error.localizedDescription, details: nil))
        }
      }
    }
  }
}
