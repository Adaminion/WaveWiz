// 2026-11-23
import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerFolderChannel(flutterViewController)

    super.awakeFromNib()
  }

  /// Folder chooser with a New Folder button, for export destinations
  /// (lib/ui/folder_picker.dart). The file_picker plugin's folder panel does
  /// not offer one.
  private func registerFolderChannel(_ controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "wavewiz/folders", binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "pickFolder" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any] ?? [:]
      let panel = NSOpenPanel()
      panel.canChooseDirectories = true
      panel.canChooseFiles = false
      panel.allowsMultipleSelection = false
      panel.canCreateDirectories = true
      panel.showsHiddenFiles = false
      panel.prompt = "Choose"
      if let title = args["title"] as? String {
        panel.title = title
        panel.message = title
      }
      if let dir = args["initialDirectory"] as? String, !dir.isEmpty {
        panel.directoryURL = URL(fileURLWithPath: dir)
      }
      let done: (NSApplication.ModalResponse) -> Void = { response in
        result(response == .OK ? panel.url?.path : nil)
      }
      if let window = self {
        panel.beginSheetModal(for: window, completionHandler: done)
      } else {
        done(panel.runModal())
      }
    }
  }
}
