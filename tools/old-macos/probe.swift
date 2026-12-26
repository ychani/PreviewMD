// What tools/test-old-macos.sh asks of the guest's screen, built on the host
// for the oldest macOS the app supports and run in the guest by `tart exec`.
//
//   probe windows <app name>   one line per on-screen window of that app:
//                              "<window id>\t<title>"
//   probe ocr <png>            the text Vision reads in the image, one line each
//   probe texts <process>      what its windows say, through Accessibility
//   probe press <process> <button> [seconds]
//                              presses that button once it is there (15 s)
//   probe resize <process> <w> <h>
//                              asks its first window for that size, moves it to
//                              the left, below two notifications, and prints
//                              the size it took
//   probe button <process> <name>
//                              one line: what VoiceOver has for that button
//                              ("<name> | enabled | <width>"; SwiftUI passes on no
//                              tooltip or hint for toolbar buttons); fails unless it
//                              is there and wholly inside its window
//   probe theme Dark|Light     switches the guest's appearance, as System
//                              Settings does (writing the default alone does not)
//   probe shade <png>          "dark" or "light": the middle of the toolbar of a
//                              window that resize placed
//   probe access               exits 0 if it may do all of this
//
// Window titles need Screen Recording and pressing needs Accessibility. The
// guest agent that `tart exec` runs under has both in the macOS 14 and 15
// images; tools/test-old-macos.sh grants them to it in the macOS 13 guest.
// Nothing is granted on the host.
import AppKit
import ApplicationServices
import CoreGraphics
import Vision

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func windows(owner: String) {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        fail("no window list")
    }
    for window in list {
        guard window[kCGWindowOwnerName as String] as? String == owner,
              window[kCGWindowLayer as String] as? Int == 0,
              let id = window[kCGWindowNumber as String] as? Int else { continue }
        print("\(id)\t\(window[kCGWindowName as String] as? String ?? "")")
    }
}

func ocr(path: String) {
    guard let image = NSImage(contentsOfFile: path),
          let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        fail("cannot read \(path)")
    }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    do {
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
    } catch {
        fail("OCR failed: \(error)")
    }
    for observation in request.results ?? [] {
        if let text = observation.topCandidates(1).first?.string { print(text) }
    }
}

// From the kernel: NSWorkspace does not list CoreServicesUIAgent (the owner of
// the "downloaded from the Internet" prompt) in a tool without a run loop.
func pids(of name: String) -> [pid_t] {
    var buffer = [pid_t](repeating: 0, count: 4096)
    let count = Int(proc_listallpids(&buffer, Int32(buffer.count * MemoryLayout<pid_t>.size)))
    return buffer.prefix(max(count, 0)).filter { pid in
        var chars = [CChar](repeating: 0, count: 256)
        return pid > 0 && proc_name(pid, &chars, UInt32(chars.count)) > 0 && String(cString: chars) == name
    }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func elements(of process: String) -> [(element: AXUIElement, role: String, texts: [String])] {
    guard AXIsProcessTrusted() else { fail("this process has no Accessibility grant") }
    var found: [(element: AXUIElement, role: String, texts: [String])] = []
    func walk(_ element: AXUIElement, _ depth: Int) {
        guard depth < 30 else { return }
        let texts = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute]
            .compactMap { attribute(element, $0) as? String }.filter { !$0.isEmpty }
        found.append((element, attribute(element, kAXRoleAttribute) as? String ?? "?", texts))
        for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(child, depth + 1) }
    }
    for pid in pids(of: process) {
        let app = AXUIElementCreateApplication(pid)
        for window in attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] { walk(window, 0) }
    }
    return found
}

func press(process: String, button: String, seconds: Double) {
    let deadline = Date().addingTimeInterval(seconds)
    repeat {
        if let match = elements(of: process).first(where: { $0.role == kAXButtonRole && $0.texts.contains(button) }) {
            let result = AXUIElementPerformAction(match.element, kAXPressAction as CFString)
            guard result == .success else { fail("pressing \"\(button)\" failed: AXError \(result.rawValue)") }
            return
        }
        Thread.sleep(forTimeInterval: 0.5)
    } while Date() < deadline
    fail("\(process) shows no \"\(button)\" button")
}

func frame(_ element: AXUIElement) -> CGRect? {
    var origin = CGPoint.zero, size = CGSize.zero
    guard let position = attribute(element, kAXPositionAttribute), let extent = attribute(element, kAXSizeAttribute),
          AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

// Two notification banners ("Extension Added") reach down to 240 points and
// would cover the toolbar.
let windowTop = 250

func resize(process: String, width: Double, height: Double) {
    guard let window = elements(of: process).first(where: { $0.role == kAXWindowRole })?.element else {
        fail("\(process) has no window")
    }
    var origin = CGPoint(x: 40, y: Double(windowTop)), size = CGSize(width: width, height: height)
    AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
    Thread.sleep(forTimeInterval: 0.5)
    guard let now = frame(window) else { fail("the window has no size") }
    print("\(Int(now.width))x\(Int(now.height))")
}

func describe(process: String, button: String) {
    let all = elements(of: process)
    guard let window = all.first(where: { $0.role == kAXWindowRole }), let outer = frame(window.element) else {
        fail("\(process) has no window")
    }
    guard let match = all.first(where: { [kAXButtonRole, kAXRadioButtonRole].contains($0.role) && $0.texts.contains(button) }),
          let inner = frame(match.element) else {
        fail("no \"\(button)\" button; the buttons: "
             + all.filter { $0.role == kAXButtonRole }.map { $0.texts.joined(separator: "/") }.joined(separator: ", "))
    }
    guard outer.contains(inner), inner.width > 0 else { fail("\"\(button)\" at \(inner) is not inside the window \(outer)") }
    let enabled = attribute(match.element, kAXEnabledAttribute) as? Bool ?? false
    print("\(button) | \(enabled ? "enabled" : "disabled") | \(Int(inner.width))")
}

// SkyLight's own switch: System Events needs an Apple Events grant that the
// guest agent does not have. Only ever run in a throwaway guest.
func theme(dark: Bool) {
    guard let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
          let set = dlsym(lib, "SLSSetAppearanceThemeLegacy") else { fail("no appearance switch") }
    unsafeBitCast(set, to: (@convention(c) (Bool) -> Void).self)(dark)
    Thread.sleep(forTimeInterval: 1)
}

func shade(path: String) {
    guard let data = FileManager.default.contents(atPath: path), let image = NSBitmapImageRep(data: data),
          let screen = NSScreen.main else { fail("cannot read \(path)") }
    // Between the title and the view picker, 8 points below the window's top.
    let scale = Double(image.pixelsWide) / screen.frame.width
    guard let color = image.colorAt(x: Int(340 * scale), y: Int(Double(windowTop + 8) * scale))?.usingColorSpace(.deviceRGB) else {
        fail("no pixel there")
    }
    print(color.brightnessComponent < 0.5 ? "dark" : "light")
}

let args = CommandLine.arguments
switch (args.count, args.count > 1 ? args[1] : "") {
case (3, "windows"): windows(owner: args[2])
case (3, "ocr"): ocr(path: args[2])
case (3, "texts"):
    for item in elements(of: args[2]) where !item.texts.isEmpty {
        print("\(item.role): \(item.texts.joined(separator: " | "))")
    }
case (4, "press"), (5, "press"):
    press(process: args[2], button: args[3], seconds: args.count == 5 ? Double(args[4]) ?? 15 : 15)
case (5, "resize"): resize(process: args[2], width: Double(args[3]) ?? 0, height: Double(args[4]) ?? 0)
case (4, "button"): describe(process: args[2], button: args[3])
case (3, "theme"): theme(dark: args[2] == "Dark")
case (3, "shade"): shade(path: args[2])
case (2, "access"):
    guard AXIsProcessTrusted() else { fail("this process has no Accessibility grant") }
    guard CGPreflightScreenCaptureAccess() else { fail("this process has no Screen Recording grant") }
default: fail("usage: probe access | windows <app name> | ocr <png> | texts <process> | press <process> <button> [seconds] | resize <process> <w> <h> | button <process> <name> | theme Dark|Light | shade <png>")
}
