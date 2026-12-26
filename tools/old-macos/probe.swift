// What tools/test-old-macos.sh asks of the guest's screen, built on the host
// for the oldest macOS the app supports and run in the guest by `tart exec`.
//
//   probe windows <app name>   one line per on-screen window of that app:
//                              "<window id>\t<title>"
//   probe ocr <png>            the text Vision reads in the image, one line each
//   probe texts <process>      what its windows say, through Accessibility
//   probe press <process> <button> [seconds]
//                              presses that button once it is there (15 s)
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
case (2, "access"):
    guard AXIsProcessTrusted() else { fail("this process has no Accessibility grant") }
    guard CGPreflightScreenCaptureAccess() else { fail("this process has no Screen Recording grant") }
default: fail("usage: probe access | windows <app name> | ocr <png> | texts <process> | press <process> <button> [seconds]")
}
