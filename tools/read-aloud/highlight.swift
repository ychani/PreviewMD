// Where Read Aloud's word highlight is in pictures of the PreviewMD window.
//
//   highlight <png>...   one line per picture: "<name> <x> <y>" or "<name> none"
//
// Exit 0 when the highlight moved on through the text: at least four places,
// each after the one before it (further right, or on a lower line). Exit 1
// otherwise. The colour is preview.css's --read-word-bg in Light over the page.
import AppKit

func place(_ path: String) -> (x: Int, y: Int)? {
    guard let data = FileManager.default.contents(atPath: path), let rep = NSBitmapImageRep(data: data),
          let cg = rep.cgImage else {
        FileHandle.standardError.write(Data("cannot read \(path)\n".utf8)); exit(2)
    }
    let w = cg.width, h = cg.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    var n = 0, left = w, top = h
    // Below the toolbar: the yellow window button up there has this colour.
    for y in (h / 8)..<h {
        for x in 0..<w {
            let i = (y * w + x) * 4
            let r = px[i], g = px[i + 1], b = px[i + 2]
            if r > 235, g > 165, g < 215, b < 130 { n += 1; left = min(left, x); top = min(top, y) }
        }
    }
    return n >= 60 ? (left, top) : nil
}

var places: [(x: Int, y: Int)] = [], forward = true
for path in CommandLine.arguments.dropFirst() {
    let name = (path as NSString).lastPathComponent
    guard let p = place(path) else { print("\(name) none"); continue }
    print("\(name) \(p.x) \(p.y)")
    if let last = places.last {
        let sameLine = abs(p.y - last.y) <= 4
        if sameLine, abs(p.x - last.x) <= 2 { continue }
        if sameLine ? p.x < last.x : p.y < last.y { forward = false }
    }
    places.append(p)
}
print("\(places.count) places, \(forward ? "always onward" : "NOT always onward")")
exit(places.count >= 4 && forward ? 0 : 1)
