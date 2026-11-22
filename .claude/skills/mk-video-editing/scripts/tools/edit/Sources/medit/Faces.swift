import Foundation
import Vision
import ImageIO
import CoreGraphics
import MotionGraphics

/// Face boxes in still images (Apple Vision). Vision downsamples a 4K frame, so faces of 60–150 px in a wide are missed
/// at full frame: the image is also scanned in a tiles×tiles grid with 25 % overlap and the hits are merged.
/// Boxes are pixels with a top-left origin, largest first: {"x","y","w","h","conf"}.
struct FaceDetector {
    var tiles = 3
    var minSize = 40.0

    func detect(path: String) throws -> [[String:Double]] {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath:path) as CFURL,nil),
              let img = CGImageSourceCreateImageAtIndex(src,0,nil) else { throw GraphicsError.invalid("Cannot read image \(path)") }
        let W = CGFloat(img.width), H = CGFloat(img.height)
        var hits = try faces(img)
        if tiles > 1 {
            let tw = W/(CGFloat(tiles)*0.75+0.25), th = H/(CGFloat(tiles)*0.75+0.25)
            for r in 0..<tiles { for c in 0..<tiles {
                let rect = CGRect(x:(CGFloat(c)*tw*0.75).rounded(),y:(CGFloat(r)*th*0.75).rounded(),width:tw.rounded(),height:th.rounded())
                    .intersection(CGRect(x:0,y:0,width:W,height:H))
                guard let tile = img.cropping(to:rect) else { continue }
                for (b,conf) in try faces(tile) {
                    // A box cut by an inner tile edge is a partial face: the neighbouring tile sees all of it.
                    let edge: CGFloat = 4
                    let cut = (b.minX < edge && rect.minX > 0) || (b.minY < edge && rect.minY > 0) ||
                              (b.maxX > rect.width-edge && rect.maxX < W) || (b.maxY > rect.height-edge && rect.maxY < H)
                    if !cut { hits.append((b.offsetBy(dx:rect.minX,dy:rect.minY),conf)) }
                }
            } }
        }
        var kept: [(CGRect,Double)] = []
        for h in hits.sorted(by:{ $0.1 > $1.1 }) where Double(h.0.width) >= minSize {
            if !kept.contains(where:{ overlap($0.0,h.0) > 0.45 }) { kept.append(h) }
        }
        return kept.sorted { $0.0.width*$0.0.height > $1.0.width*$1.0.height }.map {
            ["x":Double($0.0.minX.rounded()),"y":Double($0.0.minY.rounded()),"w":Double($0.0.width.rounded()),
             "h":Double($0.0.height.rounded()),"conf":($0.1*1000).rounded()/1000]
        }
    }

    private func faces(_ img: CGImage) throws -> [(CGRect,Double)] {
        let request = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage:img,options:[:]).perform([request])
        let W = CGFloat(img.width), H = CGFloat(img.height)
        return (request.results ?? []).map { f in
            let b = f.boundingBox
            return (CGRect(x:b.minX*W,y:(1-b.maxY)*H,width:b.width*W,height:b.height*H),Double(f.confidence))
        }
    }

    /// Intersection over the smaller box, so a partial box inside a whole one merges with it.
    private func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width*i.height/min(a.width*a.height,b.width*b.height)
    }
}
