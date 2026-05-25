// winlist.swift — dump every on-screen window across all Spaces using the
// CoreGraphics window list (no Accessibility, no Space switching, ~instant).
// Output: one TSV line per window:
//   <windowNumber>\t<ownerPID>\t<layer>\t<ownerName>\t<windowTitle>
// Layer 0 == normal app windows; menubar/Dock/wallpaper/etc. use other layers.
// The <windowTitle> column is only populated when this binary (or its
// responsible parent, Hammerspoon) has Screen Recording permission; otherwise
// it is empty and the chooser falls back to app-name search only.
//   `winlist --request`  triggers the one-time Screen Recording prompt.
import CoreGraphics
import Foundation

if CommandLine.arguments.contains("--request") {
    let granted = CGRequestScreenCaptureAccess()
    print("screen_recording_granted=\(granted)")
    exit(0)
}

func clean(_ s: String) -> String {
    return s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
}

let opts: CGWindowListOption = [.optionAll]
guard let infoList = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
    exit(0)
}
var out = ""
for info in infoList {
    let number = info[kCGWindowNumber as String] as? Int ?? -1
    let pid = info[kCGWindowOwnerPID as String] as? Int ?? -1
    let layer = info[kCGWindowLayer as String] as? Int ?? 999
    let owner = clean(info[kCGWindowOwnerName as String] as? String ?? "")
    let title = clean(info[kCGWindowName as String] as? String ?? "")
    out += "\(number)\t\(pid)\t\(layer)\t\(owner)\t\(title)\n"
}
FileHandle.standardOutput.write(out.data(using: .utf8)!)
