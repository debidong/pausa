import Foundation

/// 我的照片 contrast check (spec §3.5), done once at import: how much black to lay over the photo so
/// white text (clock, quote) keeps 4.5:1 on the brightest 5% of the text zone. Pure math on 8-bit
/// RGB(X) pixels; the app decodes and redraws the photo in sRGB first. Port of
/// pausa-photo-spec/assets/extra-dim.py, which is the reference (sample values in §3.5).
public enum PhotoContrast {
    /// Brightest background white text keeps 4.5:1 on: 1.05 / 4.5 - 0.05 = 0.18333.
    public static let maxBackgroundY = 1.05 / 4.5 - 0.05
    /// The same, as sRGB-encoded grey: g* = 0.4653.
    public static let maxBackgroundG = encode(maxBackgroundY)
    /// Upper bound for photoExtraDim. Pure white needs 0.535, so it only guards against bad input.
    public static let cap = 0.55
    /// The zone is shrunk to this long side (area average) before the percentile, for speed.
    public static let zoneMaxSide = 256

    /// Precomputed WCAG relative-luminance lookup tables for all 256 8-bit sRGB channel values.
    /// Eliminates ~200,000 `pow()` calls per photo while staying bit-for-bit identical to `luminance(_:_:_:)`.
    private static let rLumLUT: [Double] = (0..<256).map { 0.2126 * linear(Double($0) / 255) }
    private static let gLumLUT: [Double] = (0..<256).map { 0.7152 * linear(Double($0) / 255) }
    private static let bLumLUT: [Double] = (0..<256).map { 0.0722 * linear(Double($0) / 255) }

    /// sRGB component (0…1) to linear light.
    public static func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    /// Linear light (0…1) to sRGB-encoded value.
    public static func encode(_ y: Double) -> Double { y <= 0.0031308 ? 12.92 * y : 1.055 * pow(y, 1 / 2.4) - 0.055 }
    /// Relative luminance (WCAG) of an 8-bit sRGB pixel.
    @inline(__always)
    public static func luminance(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Double {
        rLumLUT[Int(r)] + gLumLUT[Int(g)] + bLumLUT[Int(b)]
    }

    /// 95th percentile, nearest rank: the ceil(0.95 n)-th smallest. Empty input -> 0.
    /// Runs in O(n) average time via in-place Quickselect instead of O(n log n) full sort.
    public static func percentile95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        var copy = values
        return percentile95InPlace(&copy)
    }

    private static func percentile95InPlace(_ arr: inout [Double]) -> Double {
        let n = arr.count
        guard n > 0 else { return 0 }
        let target = max(0, Int((0.95 * Double(n)).rounded(.up)) - 1)
        return arr.withUnsafeMutableBufferPointer { buf in
            var lo = 0
            var hi = n - 1
            while lo < hi {
                let mid = (lo + hi) >> 1
                // Median-of-three pivot selection avoids quadratic worst-case on sorted/flat photos.
                if buf[mid] < buf[lo] { buf.swapAt(lo, mid) }
                if buf[hi] < buf[lo] { buf.swapAt(lo, hi) }
                if buf[hi] < buf[mid] { buf.swapAt(mid, hi) }
                let pivot = buf[mid]
                var i = lo
                var j = hi
                while i <= j {
                    while buf[i] < pivot { i += 1 }
                    while buf[j] > pivot { j -= 1 }
                    if i <= j {
                        buf.swapAt(i, j)
                        i += 1
                        j -= 1
                    }
                }
                if target <= j {
                    hi = j
                } else if target >= i {
                    lo = i
                } else {
                    return buf[target]
                }
            }
            return buf[target]
        }
    }

    /// Black layer opacity for an encoded grey g: a = g <= g* ? 0 : 1 - g*/g, rounded UP to 0.01,
    /// at most 0.55. (A 1e-9 slack keeps an exact hundredth from rounding up a step.)
    public static func extraDim(g: Double) -> Double {
        guard g > maxBackgroundG else { return 0 }
        return min(cap, ((1 - maxBackgroundG / g) * 100 - 1e-9).rounded(.up) / 100)
    }
    public static func extraDim(y95: Double) -> Double { extraDim(g: encode(y95)) }

    /// Integer pixel rect: the image cover-cropped (centred) to a screen of aspect w/h, then the
    /// middle 60% wide x 50% high of that crop. Edges rounded half-to-even, like the reference.
    public static func textZone(width w: Int, height h: Int, aspect: Double) -> (x: Int, y: Int, w: Int, h: Int) {
        let iw = Double(w), ih = Double(h)
        let cw = min(iw, ih * aspect), ch = min(ih, iw / aspect)
        let x0 = (iw - cw) / 2, y0 = (ih - ch) / 2
        let zx = x0 + cw * 0.2, zy = y0 + ch * 0.25
        func r(_ v: Double) -> Int { Int(v.rounded(.toNearestOrEven)) }
        let x = r(zx), y = r(zy)
        return (x, y, max(1, r(zx + cw * 0.6) - x), max(1, r(zy + ch * 0.5) - y))
    }

    public struct Result: Equatable {
        public let y95: Double, g: Double, extraDim: Double
    }

    /// The whole §3.5 check. `pixels`: 8-bit RGB first in each pixel (RGBX / RGBA, alpha ignored),
    /// `bytesPerPixel` >= 3, rows `rowBytes` apart. `aspect`: the reference screen's width / height.
    public static func measure(pixels: [UInt8], width: Int, height: Int, bytesPerPixel: Int = 4,
                               rowBytes: Int? = nil, aspect: Double) -> Result {
        pixels.withUnsafeBufferPointer { buf in
            measure(pixels: buf, width: width, height: height, bytesPerPixel: bytesPerPixel, rowBytes: rowBytes, aspect: aspect)
        }
    }

    /// Zero-copy overload accepting a raw CGContext pixel buffer directly (avoids copying 33 MB on 4K imports).
    public static func measure(pixels: UnsafeBufferPointer<UInt8>, width: Int, height: Int, bytesPerPixel: Int = 4,
                               rowBytes: Int? = nil, aspect: Double) -> Result {
        let rb = rowBytes ?? width * bytesPerPixel
        let z = textZone(width: width, height: height, aspect: aspect)
        let k = Double(zoneMaxSide) / Double(max(z.w, z.h))
        guard let srcBase = pixels.baseAddress else {
            return Result(y95: 0, g: 0, extraDim: 0)
        }

        if k >= 1 {
            var ys = [Double]()
            ys.reserveCapacity(z.w * z.h)
            for y in 0..<z.h {
                let rowStart = (z.y + y) * rb + z.x * bytesPerPixel
                for x in 0..<z.w {
                    let s = rowStart + x * bytesPerPixel
                    ys.append(luminance(srcBase[s], srcBase[s + 1], srcBase[s + 2]))
                }
            }
            let y95 = percentile95InPlace(&ys), g = encode(y95)
            return Result(y95: y95, g: g, extraDim: extraDim(g: g))
        }

        // Fused crop + separable box-average downscale using integer channel accumulators:
        // skips the 7.5 MB intermediate cropped RGB copy and inner floating-point multiplications.
        let nw = max(1, Int((Double(z.w) * k).rounded(.toNearestOrEven)))
        let nh = max(1, Int((Double(z.h) * k).rounded(.toNearestOrEven)))
        let spansX = boxSpans(from: z.w, to: nw)
        let spansY = boxSpans(from: z.h, to: nh)

        var mid = [UInt8](repeating: 0, count: nw * z.h * 3)
        mid.withUnsafeMutableBufferPointer { midBuf in
            guard let midBase = midBuf.baseAddress else { return }
            for y in 0..<z.h {
                let srcRow = (z.y + y) * rb + z.x * bytesPerPixel
                let dstRow = y * nw * 3
                for x in 0..<nw {
                    let sp = spansX[x]
                    var sr = 0, sg = 0, sb = 0
                    if sp.hi > sp.lo {
                        var s = srcRow + sp.lo * bytesPerPixel
                        for _ in sp.lo..<sp.hi {
                            sr &+= Int(srcBase[s])
                            sg &+= Int(srcBase[s + 1])
                            sb &+= Int(srcBase[s + 2])
                            s += bytesPerPixel
                        }
                    }
                    let inv = sp.invCount
                    let d = dstRow + x * 3
                    midBase[d] = clampByte(Double(sr) * inv)
                    midBase[d + 1] = clampByte(Double(sg) * inv)
                    midBase[d + 2] = clampByte(Double(sb) * inv)
                }
            }
        }

        var ys = [Double]()
        ys.reserveCapacity(nw * nh)
        mid.withUnsafeBufferPointer { midBuf in
            guard let midBase = midBuf.baseAddress else { return }
            let rowStride = nw * 3
            for y in 0..<nh {
                let sp = spansY[y]
                let inv = sp.invCount
                for x in 0..<nw {
                    var sr = 0, sg = 0, sb = 0
                    if sp.hi > sp.lo {
                        var idx = sp.lo * rowStride + x * 3
                        for _ in sp.lo..<sp.hi {
                            sr &+= Int(midBase[idx])
                            sg &+= Int(midBase[idx + 1])
                            sb &+= Int(midBase[idx + 2])
                            idx += rowStride
                        }
                    }
                    let r = clampByte(Double(sr) * inv)
                    let g = clampByte(Double(sg) * inv)
                    let b = clampByte(Double(sb) * inv)
                    ys.append(luminance(r, g, b))
                }
            }
        }
        let y95 = percentile95InPlace(&ys), g = encode(y95)
        return Result(y95: y95, g: g, extraDim: extraDim(g: g))
    }

    private struct BoxSpan {
        let lo: Int
        let hi: Int
        let invCount: Double
    }

    @inline(__always)
    private static func clampByte(_ v: Double) -> UInt8 {
        UInt8(max(0, min(255, v.rounded())))
    }

    private static func boxSpans(from n: Int, to m: Int) -> [BoxSpan] {
        let scale = Double(n) / Double(m), support = scale * 0.5
        return (0..<m).map { i in
            let c = (Double(i) + 0.5) * scale
            let rawLo = max(0, Int(c - support + 0.5)), rawHi = min(n, Int(c + support + 0.5))
            var lo = rawHi
            var hi = rawLo
            for j in rawLo..<rawHi {
                let t = (Double(j) - c + 0.5) / scale
                if t >= -0.5 && t < 0.5 {
                    if lo == rawHi { lo = j }
                    hi = j + 1
                }
            }
            if lo >= hi {
                return BoxSpan(lo: 0, hi: 0, invCount: 0)
            }
            return BoxSpan(lo: lo, hi: hi, invCount: 1.0 / Double(hi - lo))
        }
    }

    /// Area-average shrink of a packed RGB plane, separable (rows, then columns) with each pass
    /// rounded to 8 bits, the way Pillow's BOX filter does it.
    static func boxResize(_ src: [UInt8], width w: Int, height h: Int, to nw: Int, _ nh: Int) -> [UInt8] {
        let spansX = boxSpans(from: w, to: nw)
        let spansY = boxSpans(from: h, to: nh)
        var mid = [UInt8](repeating: 0, count: nw * h * 3)
        src.withUnsafeBufferPointer { srcBuf in
            mid.withUnsafeMutableBufferPointer { midBuf in
                guard let sb = srcBuf.baseAddress, let mb = midBuf.baseAddress else { return }
                for y in 0..<h {
                    let sRow = y * w * 3
                    let mRow = y * nw * 3
                    for x in 0..<nw {
                        let sp = spansX[x]
                        var r = 0, g = 0, b = 0
                        if sp.hi > sp.lo {
                            var s = sRow + sp.lo * 3
                            for _ in sp.lo..<sp.hi {
                                r &+= Int(sb[s]); g &+= Int(sb[s + 1]); b &+= Int(sb[s + 2])
                                s += 3
                            }
                        }
                        let inv = sp.invCount
                        let d = mRow + x * 3
                        mb[d] = clampByte(Double(r) * inv)
                        mb[d + 1] = clampByte(Double(g) * inv)
                        mb[d + 2] = clampByte(Double(b) * inv)
                    }
                }
            }
        }
        var out = [UInt8](repeating: 0, count: nw * nh * 3)
        mid.withUnsafeBufferPointer { midBuf in
            out.withUnsafeMutableBufferPointer { outBuf in
                guard let mb = midBuf.baseAddress, let ob = outBuf.baseAddress else { return }
                let rowStride = nw * 3
                for y in 0..<nh {
                    let sp = spansY[y]
                    let inv = sp.invCount
                    let oRow = y * rowStride
                    for x in 0..<nw {
                        var r = 0, g = 0, b = 0
                        if sp.hi > sp.lo {
                            var idx = sp.lo * rowStride + x * 3
                            for _ in sp.lo..<sp.hi {
                                r &+= Int(mb[idx]); g &+= Int(mb[idx + 1]); b &+= Int(mb[idx + 2])
                                idx += rowStride
                            }
                        }
                        let d = oRow + x * 3
                        ob[d] = clampByte(Double(r) * inv)
                        ob[d + 1] = clampByte(Double(g) * inv)
                        ob[d + 2] = clampByte(Double(b) * inv)
                    }
                }
            }
        }
        return out
    }
}
