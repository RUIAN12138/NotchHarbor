//
//  HarborMorphArt.swift
//  boringNotch
//
//  Outline morphing ported from morphicons (MIT, guillermolg00)
//  https://github.com/guillermolg00/morphicons
//  Outlines: Lucide (ISC) https://github.com/lucide-icons/lucide
//
//  morphicons pairs two outlines with a Procrustes similarity and then blends
//  them in polar space, so the shape rotates and breathes into the next one
//  instead of sliding point for point. This is the same maths, minus the
//  subpath matching: icons here have two or three strokes, and the missing
//  ones collapse into the centroid instead of being paired by cost.
//

import SwiftUI

enum HarborMorphGlyph: String, CaseIterable {
    case terminal, search, fileText, pencil, users, globe, check, x
    case music, tray, clipboard, calendar, pin, pinOff, dock, settings, headphones, faceId

    /// The outline this glyph leans toward when it breathes. Kept within the
    /// same reading family (run/search, read/write, people/network) so a
    /// shallow round-trip never looks like a different tool took over.
    static func neighbour(of glyph: HarborMorphGlyph) -> HarborMorphGlyph? {
        switch glyph {
        case .terminal: .search
        case .search: .terminal
        case .fileText: .pencil
        case .pencil: .fileText
        case .users: .globe
        case .globe: .users
        case .music: .headphones
        case .headphones: .music
        case .tray: .clipboard
        case .clipboard: .fileText
        case .calendar: .fileText
        case .pin: .pinOff
        case .pinOff: .pin
        case .dock: .terminal
        case .settings: .search
        case .faceId: .users
        case .check, .x: nil
        }
    }
}

enum HarborMorphGlyphs {
    /// Lucide 24×24 outlines, arc-length resampled to 18 points and normalised
    /// to 0…1 so a pair can be blended point for point.
    static let samples = 18

    /// Arc-length resamples normalized 0…1 polylines (from a 24×24 Lucide grid)
    /// into exact `samples`-point arrays compatible with `HarborMorphShape`.
    private static func lucide(_ strokes: [[(Double, Double)]]) -> [[SIMD2<Double>]] {
        strokes.map { stroke in
            let pts = stroke.map { SIMD2<Double>($0.0 / 24.0, $0.1 / 24.0) }
            guard pts.count >= 2 else {
                return Array(repeating: pts.first ?? .zero, count: samples)
            }
            var cum: [Double] = [0]
            for i in 1..<pts.count {
                let d = pts[i] - pts[i - 1]
                cum.append(cum[i - 1] + hypot(d.x, d.y))
            }
            let total = cum.last ?? 0
            guard total > 1e-9 else {
                return Array(repeating: pts[0], count: samples)
            }
            var out: [SIMD2<Double>] = []
            out.reserveCapacity(samples)
            for k in 0..<samples {
                let target = total * Double(k) / Double(samples - 1)
                var seg = 0
                while seg < cum.count - 2 && cum[seg + 1] < target { seg += 1 }
                let len = max(1e-9, cum[seg + 1] - cum[seg])
                let u = min(1, max(0, (target - cum[seg]) / len))
                out.append(pts[seg] + (pts[seg + 1] - pts[seg]) * u)
            }
            return out
        }
    }

    private static func circle(_ cx: Double, _ cy: Double, _ r: Double, segments: Int = 18) -> [(Double, Double)] {
        (0..<segments).map { i in
            let a = Double(i) / Double(segments - 1) * .pi * 2
            return (cx + cos(a) * r, cy + sin(a) * r)
        }
    }

    static let outlines: [HarborMorphGlyph: [[SIMD2<Double>]]] = [
        .check: [[SIMD2(0.833, 0.250), SIMD2(0.794, 0.289), SIMD2(0.755, 0.328), SIMD2(0.716, 0.367), SIMD2(0.677, 0.406), SIMD2(0.638, 0.445), SIMD2(0.599, 0.485), SIMD2(0.560, 0.524), SIMD2(0.521, 0.563), SIMD2(0.482, 0.602), SIMD2(0.442, 0.641), SIMD2(0.403, 0.680), SIMD2(0.363, 0.694), SIMD2(0.323, 0.656), SIMD2(0.284, 0.617), SIMD2(0.245, 0.578), SIMD2(0.206, 0.539), SIMD2(0.167, 0.500)]],
        .fileText: [[SIMD2(0.625, 0.083), SIMD2(0.467, 0.083), SIMD2(0.310, 0.092), SIMD2(0.193, 0.173), SIMD2(0.167, 0.327), SIMD2(0.167, 0.484), SIMD2(0.167, 0.642), SIMD2(0.167, 0.800), SIMD2(0.265, 0.915), SIMD2(0.422, 0.917), SIMD2(0.580, 0.917), SIMD2(0.733, 0.897), SIMD2(0.823, 0.788), SIMD2(0.833, 0.631), SIMD2(0.833, 0.473), SIMD2(0.829, 0.315), SIMD2(0.737, 0.195), SIMD2(0.625, 0.083)], [SIMD2(0.583, 0.083), SIMD2(0.583, 0.110), SIMD2(0.583, 0.136), SIMD2(0.583, 0.163), SIMD2(0.583, 0.189), SIMD2(0.583, 0.216), SIMD2(0.583, 0.242), SIMD2(0.597, 0.263), SIMD2(0.616, 0.282), SIMD2(0.634, 0.301), SIMD2(0.653, 0.320), SIMD2(0.674, 0.333), SIMD2(0.701, 0.333), SIMD2(0.727, 0.333), SIMD2(0.754, 0.333), SIMD2(0.780, 0.333), SIMD2(0.807, 0.333), SIMD2(0.833, 0.333)], [SIMD2(0.417, 0.375), SIMD2(0.412, 0.375), SIMD2(0.407, 0.375), SIMD2(0.402, 0.375), SIMD2(0.397, 0.375), SIMD2(0.392, 0.375), SIMD2(0.387, 0.375), SIMD2(0.382, 0.375), SIMD2(0.377, 0.375), SIMD2(0.373, 0.375), SIMD2(0.368, 0.375), SIMD2(0.363, 0.375), SIMD2(0.358, 0.375), SIMD2(0.353, 0.375), SIMD2(0.348, 0.375), SIMD2(0.343, 0.375), SIMD2(0.338, 0.375), SIMD2(0.333, 0.375)], [SIMD2(0.667, 0.542), SIMD2(0.647, 0.542), SIMD2(0.627, 0.542), SIMD2(0.608, 0.542), SIMD2(0.588, 0.542), SIMD2(0.569, 0.542), SIMD2(0.549, 0.542), SIMD2(0.529, 0.542), SIMD2(0.510, 0.542), SIMD2(0.490, 0.542), SIMD2(0.471, 0.542), SIMD2(0.451, 0.542), SIMD2(0.431, 0.542), SIMD2(0.412, 0.542), SIMD2(0.392, 0.542), SIMD2(0.373, 0.542), SIMD2(0.353, 0.542), SIMD2(0.333, 0.542)], [SIMD2(0.667, 0.708), SIMD2(0.647, 0.708), SIMD2(0.627, 0.708), SIMD2(0.608, 0.708), SIMD2(0.588, 0.708), SIMD2(0.569, 0.708), SIMD2(0.549, 0.708), SIMD2(0.529, 0.708), SIMD2(0.510, 0.708), SIMD2(0.490, 0.708), SIMD2(0.471, 0.708), SIMD2(0.451, 0.708), SIMD2(0.431, 0.708), SIMD2(0.412, 0.708), SIMD2(0.392, 0.708), SIMD2(0.373, 0.708), SIMD2(0.353, 0.708), SIMD2(0.333, 0.708)]],
        .globe: [[SIMD2(0.917, 0.500), SIMD2(0.885, 0.649), SIMD2(0.804, 0.777), SIMD2(0.683, 0.867), SIMD2(0.538, 0.908), SIMD2(0.388, 0.894), SIMD2(0.252, 0.828), SIMD2(0.150, 0.716), SIMD2(0.093, 0.576), SIMD2(0.093, 0.424), SIMD2(0.150, 0.284), SIMD2(0.252, 0.172), SIMD2(0.388, 0.106), SIMD2(0.538, 0.092), SIMD2(0.683, 0.133), SIMD2(0.804, 0.223), SIMD2(0.885, 0.351), SIMD2(0.917, 0.500)], [SIMD2(0.500, 0.083), SIMD2(0.500, 0.176), SIMD2(0.500, 0.269), SIMD2(0.500, 0.362), SIMD2(0.500, 0.455), SIMD2(0.500, 0.548), SIMD2(0.500, 0.641), SIMD2(0.500, 0.733), SIMD2(0.500, 0.826), SIMD2(0.500, 0.826), SIMD2(0.500, 0.733), SIMD2(0.500, 0.641), SIMD2(0.500, 0.548), SIMD2(0.500, 0.455), SIMD2(0.500, 0.362), SIMD2(0.500, 0.269), SIMD2(0.500, 0.176), SIMD2(0.500, 0.083)], [SIMD2(0.083, 0.500), SIMD2(0.132, 0.500), SIMD2(0.181, 0.500), SIMD2(0.230, 0.500), SIMD2(0.279, 0.500), SIMD2(0.328, 0.500), SIMD2(0.377, 0.500), SIMD2(0.426, 0.500), SIMD2(0.475, 0.500), SIMD2(0.525, 0.500), SIMD2(0.574, 0.500), SIMD2(0.623, 0.500), SIMD2(0.672, 0.500), SIMD2(0.721, 0.500), SIMD2(0.770, 0.500), SIMD2(0.819, 0.500), SIMD2(0.868, 0.500), SIMD2(0.917, 0.500)]],
        .pencil: [[SIMD2(0.882, 0.284), SIMD2(0.788, 0.191), SIMD2(0.690, 0.144), SIMD2(0.597, 0.237), SIMD2(0.503, 0.331), SIMD2(0.410, 0.424), SIMD2(0.316, 0.518), SIMD2(0.223, 0.611), SIMD2(0.144, 0.717), SIMD2(0.099, 0.841), SIMD2(0.195, 0.890), SIMD2(0.314, 0.836), SIMD2(0.415, 0.751), SIMD2(0.508, 0.658), SIMD2(0.602, 0.564), SIMD2(0.695, 0.471), SIMD2(0.789, 0.377), SIMD2(0.882, 0.284)], [SIMD2(0.625, 0.208), SIMD2(0.635, 0.218), SIMD2(0.645, 0.228), SIMD2(0.654, 0.238), SIMD2(0.664, 0.248), SIMD2(0.674, 0.257), SIMD2(0.684, 0.267), SIMD2(0.694, 0.277), SIMD2(0.703, 0.287), SIMD2(0.713, 0.297), SIMD2(0.723, 0.306), SIMD2(0.733, 0.316), SIMD2(0.743, 0.326), SIMD2(0.752, 0.336), SIMD2(0.762, 0.346), SIMD2(0.772, 0.355), SIMD2(0.782, 0.365), SIMD2(0.792, 0.375)]],
        .search: [[SIMD2(0.792, 0.458), SIMD2(0.766, 0.577), SIMD2(0.701, 0.680), SIMD2(0.605, 0.752), SIMD2(0.489, 0.784), SIMD2(0.368, 0.774), SIMD2(0.260, 0.721), SIMD2(0.178, 0.632), SIMD2(0.133, 0.519), SIMD2(0.133, 0.398), SIMD2(0.178, 0.285), SIMD2(0.260, 0.196), SIMD2(0.368, 0.143), SIMD2(0.489, 0.132), SIMD2(0.605, 0.164), SIMD2(0.701, 0.237), SIMD2(0.766, 0.339), SIMD2(0.792, 0.458)], [SIMD2(0.875, 0.875), SIMD2(0.864, 0.864), SIMD2(0.854, 0.854), SIMD2(0.843, 0.843), SIMD2(0.833, 0.833), SIMD2(0.822, 0.822), SIMD2(0.812, 0.812), SIMD2(0.801, 0.801), SIMD2(0.791, 0.791), SIMD2(0.780, 0.780), SIMD2(0.770, 0.770), SIMD2(0.759, 0.759), SIMD2(0.749, 0.749), SIMD2(0.738, 0.738), SIMD2(0.727, 0.727), SIMD2(0.717, 0.717), SIMD2(0.706, 0.706), SIMD2(0.696, 0.696)]],
        .terminal: [[SIMD2(0.167, 0.708), SIMD2(0.196, 0.679), SIMD2(0.225, 0.650), SIMD2(0.254, 0.621), SIMD2(0.283, 0.592), SIMD2(0.311, 0.564), SIMD2(0.340, 0.535), SIMD2(0.369, 0.506), SIMD2(0.398, 0.477), SIMD2(0.398, 0.440), SIMD2(0.369, 0.411), SIMD2(0.340, 0.382), SIMD2(0.311, 0.353), SIMD2(0.283, 0.324), SIMD2(0.254, 0.295), SIMD2(0.225, 0.266), SIMD2(0.196, 0.237), SIMD2(0.167, 0.208)], [SIMD2(0.500, 0.792), SIMD2(0.520, 0.792), SIMD2(0.539, 0.792), SIMD2(0.559, 0.792), SIMD2(0.578, 0.792), SIMD2(0.598, 0.792), SIMD2(0.618, 0.792), SIMD2(0.637, 0.792), SIMD2(0.657, 0.792), SIMD2(0.676, 0.792), SIMD2(0.696, 0.792), SIMD2(0.716, 0.792), SIMD2(0.735, 0.792), SIMD2(0.755, 0.792), SIMD2(0.775, 0.792), SIMD2(0.794, 0.792), SIMD2(0.814, 0.792), SIMD2(0.833, 0.792)]],
        .users: [[SIMD2(0.667, 0.875), SIMD2(0.666, 0.823), SIMD2(0.651, 0.776), SIMD2(0.614, 0.739), SIMD2(0.578, 0.703), SIMD2(0.541, 0.666), SIMD2(0.502, 0.633), SIMD2(0.453, 0.625), SIMD2(0.401, 0.625), SIMD2(0.349, 0.625), SIMD2(0.297, 0.625), SIMD2(0.248, 0.633), SIMD2(0.209, 0.666), SIMD2(0.172, 0.703), SIMD2(0.136, 0.739), SIMD2(0.099, 0.776), SIMD2(0.084, 0.823), SIMD2(0.083, 0.875)], [SIMD2(0.542, 0.292), SIMD2(0.529, 0.351), SIMD2(0.497, 0.402), SIMD2(0.448, 0.439), SIMD2(0.390, 0.455), SIMD2(0.330, 0.449), SIMD2(0.276, 0.423), SIMD2(0.235, 0.378), SIMD2(0.212, 0.322), SIMD2(0.212, 0.261), SIMD2(0.235, 0.205), SIMD2(0.276, 0.161), SIMD2(0.330, 0.134), SIMD2(0.390, 0.129), SIMD2(0.448, 0.145), SIMD2(0.497, 0.181), SIMD2(0.529, 0.232), SIMD2(0.542, 0.292)], [SIMD2(0.917, 0.875), SIMD2(0.917, 0.858), SIMD2(0.917, 0.841), SIMD2(0.917, 0.824), SIMD2(0.917, 0.808), SIMD2(0.914, 0.791), SIMD2(0.905, 0.777), SIMD2(0.895, 0.764), SIMD2(0.885, 0.750), SIMD2(0.874, 0.737), SIMD2(0.864, 0.724), SIMD2(0.854, 0.710), SIMD2(0.843, 0.697), SIMD2(0.833, 0.684), SIMD2(0.823, 0.670), SIMD2(0.812, 0.657), SIMD2(0.802, 0.644), SIMD2(0.792, 0.630)], [SIMD2(0.667, 0.130), SIMD2(0.667, 0.149), SIMD2(0.667, 0.168), SIMD2(0.667, 0.187), SIMD2(0.667, 0.206), SIMD2(0.667, 0.225), SIMD2(0.667, 0.244), SIMD2(0.667, 0.263), SIMD2(0.667, 0.282), SIMD2(0.667, 0.301), SIMD2(0.667, 0.320), SIMD2(0.667, 0.339), SIMD2(0.667, 0.358), SIMD2(0.667, 0.377), SIMD2(0.667, 0.396), SIMD2(0.667, 0.415), SIMD2(0.667, 0.434), SIMD2(0.667, 0.453)]],
        .x: [[SIMD2(0.750, 0.250), SIMD2(0.721, 0.279), SIMD2(0.691, 0.309), SIMD2(0.662, 0.338), SIMD2(0.632, 0.368), SIMD2(0.603, 0.397), SIMD2(0.574, 0.426), SIMD2(0.544, 0.456), SIMD2(0.515, 0.485), SIMD2(0.485, 0.515), SIMD2(0.456, 0.544), SIMD2(0.426, 0.574), SIMD2(0.397, 0.603), SIMD2(0.368, 0.632), SIMD2(0.338, 0.662), SIMD2(0.309, 0.691), SIMD2(0.279, 0.721), SIMD2(0.250, 0.750)], [SIMD2(0.250, 0.250), SIMD2(0.279, 0.279), SIMD2(0.309, 0.309), SIMD2(0.338, 0.338), SIMD2(0.368, 0.368), SIMD2(0.397, 0.397), SIMD2(0.426, 0.426), SIMD2(0.456, 0.456), SIMD2(0.485, 0.485), SIMD2(0.515, 0.515), SIMD2(0.544, 0.544), SIMD2(0.574, 0.574), SIMD2(0.603, 0.603), SIMD2(0.632, 0.632), SIMD2(0.662, 0.662), SIMD2(0.691, 0.691), SIMD2(0.721, 0.721), SIMD2(0.750, 0.750)]],
        .music: lucide([
            [(9, 18), (9, 5), (21, 3), (21, 16)],
            circle(6, 18, 3),
            circle(18, 16, 3),
        ]),
        .tray: lucide([
            [(22, 12), (16, 12), (14, 15), (10, 15), (8, 12), (2, 12)],
            [(5.4, 5.1), (2, 12), (2, 18), (4, 20), (20, 20), (22, 18), (22, 12), (18.6, 5.1), (17, 4), (7, 4), (5.4, 5.1)],
        ]),
        .clipboard: lucide([
            [(8, 4), (6, 4), (4, 6), (4, 20), (6, 22), (18, 22), (20, 20), (20, 6), (18, 4), (16, 4)],
            [(9, 2), (15, 2), (16, 3), (16, 5), (15, 6), (9, 6), (8, 5), (8, 3), (9, 2)],
            [(8, 12), (16, 12)],
            [(8, 16), (14, 16)],
        ]),
        .calendar: lucide([
            [(3, 6), (5, 4), (19, 4), (21, 6), (21, 20), (19, 22), (5, 22), (3, 20), (3, 6)],
            [(3, 10), (21, 10)],
            [(8, 2), (8, 6)],
            [(16, 2), (16, 6)],
        ]),
        .pin: lucide([
            [(12, 17), (12, 22)],
            [(5, 17), (19, 17), (17, 13), (16, 6), (18, 4), (6, 4), (8, 6), (7, 13), (5, 17)],
        ]),
        .pinOff: lucide([
            [(12, 17), (12, 22)],
            [(5, 17), (19, 17), (17, 13), (16, 6), (18, 4), (6, 4), (8, 6), (7, 13), (5, 17)],
            [(3, 3), (21, 21)],
        ]),
        .dock: lucide([
            [(3, 5), (5, 3), (19, 3), (21, 5), (21, 19), (19, 21), (5, 21), (3, 19), (3, 5)],
            [(8, 3), (9, 7), (15, 7), (16, 3)],
        ]),
        .settings: lucide([
            circle(12, 12, 3.2),
            circle(12, 12, 7.6),
            [(12, 2), (12, 4.4)],
            [(12, 19.6), (12, 22)],
            [(2, 12), (4.4, 12)],
            [(19.6, 12), (22, 12)],
        ]),
        .headphones: lucide([
            [(3, 14), (3, 12), (4.2, 7.6), (7.5, 4.3), (12, 3), (16.5, 4.3), (19.8, 7.6), (21, 12), (21, 14)],
            [(3, 14), (6, 14), (7, 15), (7, 19), (6, 20), (4, 20), (3, 19), (3, 14)],
            [(21, 14), (18, 14), (17, 15), (17, 19), (18, 20), (20, 20), (21, 19), (21, 14)],
        ]),
        .faceId: lucide([
            [(3, 7), (3, 5), (5, 3), (7, 3)],
            [(17, 3), (19, 3), (21, 5), (21, 7)],
            [(21, 17), (21, 19), (19, 21), (17, 21)],
            [(7, 21), (5, 21), (3, 19), (3, 17)],
            [(9, 15), (10.5, 16.5), (13.5, 16.5), (15, 15)],
        ]),
    ]
}

    /// Optimal similarity (θ, σ) between two centred point sets, and the
    /// tangent-free polar blend morphicons uses: P(t) = c(t) + σᵗ·R(tθ)·[(1−t)a + t·b].
    struct HarborMorphShape: Shape {
        var progress: CGFloat
        let from: [[SIMD2<Double>]]
        let to: [[SIMD2<Double>]]

        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        func path(in rect: CGRect) -> Path {
            var path = Path()
            let t = Double(min(1.25, max(-0.15, progress)))
            let centreA = Self.centroid(from)
            let centreB = Self.centroid(to)
            let count = max(from.count, to.count)

            for index in 0..<count {
                let a = from.indices.contains(index) ? from[index] : Self.collapsed(centreA)
                let b = to.indices.contains(index) ? to[index] : Self.collapsed(centreB)
                let ca = Self.centroid([a])
                let cb = Self.centroid([b])
                let sim = Self.similarity(a, b, ca, cb)
                let scale = pow(sim.sigma, t)
                let angle = sim.theta * t
                let cosA = cos(angle) * scale
                let sinA = sin(angle) * scale
                let cx = ca.x + (cb.x - ca.x) * t
                let cy = ca.y + (cb.y - ca.y) * t
                // `to` is pulled back into the `from` frame first: the blend
                // below re-applies σᵗ·R(tθ), so at t = 1 it must land exactly
                // on `to` rather than on a rotated, rescaled copy of it.
                let cosTheta = cos(sim.theta)
                let sinTheta = sin(sim.theta)
                let inverse = 1 / sim.sigma
                var started = false
                for j in 0..<a.count {
                    let ax = a[j].x - ca.x
                    let ay = a[j].y - ca.y
                    let rawX = b[min(j, b.count - 1)].x - cb.x
                    let rawY = b[min(j, b.count - 1)].y - cb.y
                    let bx = (cosTheta * rawX + sinTheta * rawY) * inverse
                    let by = (-sinTheta * rawX + cosTheta * rawY) * inverse
                    let px = ax + (bx - ax) * t
                    let py = ay + (by - ay) * t
                    let point = CGPoint(
                        x: rect.minX + CGFloat(cx + px * cosA - py * sinA) * rect.width,
                        y: rect.minY + CGFloat(cy + px * sinA + py * cosA) * rect.height
                    )
                    if started { path.addLine(to: point) } else { path.move(to: point); started = true }
                }
            }
            return path
        }

        static func collapsed(_ centre: SIMD2<Double>) -> [SIMD2<Double>] {
            Array(repeating: centre, count: HarborMorphGlyphs.samples)
        }

        static func centroid(_ subpaths: [[SIMD2<Double>]]) -> SIMD2<Double> {
            let all = subpaths.flatMap { $0 }
            guard !all.isEmpty else { return .zero }
            let sum = all.reduce(SIMD2<Double>(0, 0), +)
            return sum / Double(all.count)
        }

        static func similarity(_ a: [SIMD2<Double>], _ b: [SIMD2<Double>],
                               _ ca: SIMD2<Double>, _ cb: SIMD2<Double>) -> (theta: Double, sigma: Double) {
            var sxx = 0.0, sxy = 0.0, syx = 0.0, syy = 0.0, na = 0.0
            for i in 0..<min(a.count, b.count) {
                let ax = a[i].x - ca.x, ay = a[i].y - ca.y
                let bx = b[i].x - cb.x, by = b[i].y - cb.y
                sxx += ax * bx; syy += ay * by
                sxy += ax * by; syx += ay * bx
                na += ax * ax + ay * ay
            }
            let theta = atan2(sxy - syx, sxx + syy)
            let numerator = cos(theta) * (sxx + syy) + sin(theta) * (sxy - syx)
            var sigma = na > 1e-12 ? numerator / na : 1
            if !(sigma > 1e-6) { sigma = 1e-6 }
            return (theta, sigma)
        }
    }
