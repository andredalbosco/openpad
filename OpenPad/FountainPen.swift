// Pen geometry adapted from Nibpad InkCore for Noteful 1.5.3 (217).
import Foundation
import CoreGraphics

/// The middle fountain nib in Noteful 1.5.3 (217), with motion smoothing set to 2.
/// Coordinates are in page units. Base is the internal radius, e.g. 2.079 for 0.8 mm.
/// Supply a stable identity for each original event; reuse it during corrections.
struct FountainPen {
    private struct Sample {
        let id: Int
        let travel: Double
    }

    private let base: Double
    private let zoom: Double
    let pencil: Bool
    private var points: [InkPoint] = []
    private var samples: [Sample] = []
    // A pressureless pointer has no entry. The first reading survives repeated deliveries.
    private var pressures: [Int: Double] = [:]
    private var initial: InkPoint?
    private var smooth: InkPoint?
    private var recentPoints: [InkPoint] = []
    private var lastTime: Double?
    private var traveled = 0.0
    private var pastStartup = false
    private var startupCount = 0

    init(base: Double = 2.079, zoom: Double = 1, pencil: Bool = true) {
        precondition(base > 0 && zoom > 0)
        self.base = base
        self.zoom = zoom
        self.pencil = pencil
    }

    mutating func input(id: Int, point: InkPoint, time: Double, force: Double, maximumForce: Double) {
        if maximumForce > 0 && pressures[id] == nil { pressures[id] = force }
        if let pressure = pressures[id], pressure < 1e-5 { return }
        guard samples.last?.id != id else { return }
        var displacement = 1.0
        if let last = points.last, let lastTime, time > lastTime {
            displacement = (last - point).length
            if !pastStartup {
                traveled += displacement
                if traveled * zoom > 2 * base {
                    pastStartup = true
                    startupCount = points.count
                }
            }
        }
        lastTime = time
        if let last = points.last, abs(last.x - point.x) < 0.5 / zoom,
           abs(last.y - point.y) < 0.5 / zoom { return }

        let sample = Sample(id: id, travel: displacement)
        var p = point
        if !pastStartup {
            p = (initial ?? p) * 0.5 + p * 0.5
            initial = p
        }
        let decay = 0.95 * sqrt(Double(Float(0.177)))
        let oldWeight = pencil ? decay * decay : decay
        p = (smooth ?? p) * oldWeight + p * (1 - oldWeight)
        smooth = p

        // The last vertex is provisional. Replace it, revise the smoothed tail,
        // then append the current precise location as the next provisional endpoint.
        if points.isEmpty {
            points.append(p)
            samples.append(sample)
            recentPoints = Array(repeating: p, count: 6)
        } else {
            points[points.count - 1] = p
            samples[samples.count - 1] = sample
        }
        recentPoints.append(p)
        if recentPoints.count > 7 { recentPoints.removeFirst() }
        let tailWeights = [[-2,3,6,14], [-2,3,6,7,7],
                           [-2,3,6,7,6,1], [-2,3,6,7,6,3,-2]]
        for (offset, weights) in tailWeights.enumerated() {
            let index = points.count - 1 - offset
            guard index > 0 else { break }
            var sum = InkPoint(0, 0)
            for (p, weight) in zip(recentPoints.suffix(weights.count), weights) {
                sum = sum + p * Double(weight)
            }
            points[index] = InkPoint(sum.x / 21, sum.y / 21)
        }
        points.append(point)
        samples.append(sample)
    }

    mutating func correct(id: Int, force: Double) {
        if pressures[id] != nil { pressures[id] = force }
    }

    private static func pressureMultiplier(_ force: Double) -> Double {
        let fullPressure = Double(Float(1.2))
        let fraction = min(1, max(0, force / fullPressure))
        return 0.5 + (fullPressure - 0.5) * fraction
    }

    // The fountain nib measures travel between delivered samples, in view points.
    private static func speedMultiplier(_ travel: Double) -> Double {
        if travel < 3 { return 1.2 + (1 - 1.2) * (travel / 3) }
        if travel <= 8 { return 1 }
        return 1 - 0.5 * min(1, (travel - 8) / 12)
    }

    private var trimCount: Int {
        var count = 0
        for sample in samples.dropFirst(4).reversed() {
            guard let pressure = pressures[sample.id], pressure < 1e-5 else { break }
            count += 1
        }
        return max(0, count - 1)
    }

    private func vertices() -> [InkVertex] {
        var travelAverage = MovingAverage(period: 3)
        var radiusAverage = MovingAverage(period: 7)
        var radii = Array(repeating: 0.0, count: points.count)
        for (i, sample) in samples.enumerated() {
            let pressure = pressures[sample.id].map(Self.pressureMultiplier) ?? 1
            let travel = travelAverage.append(sample.travel) * zoom
            let width = pressure * Self.speedMultiplier(travel)
            let radius = radiusAverage.append(width * base, weight: i < startupCount ? 1 : Double(Float(0.3)))
            radii[i] = max(radii[i], radius)
            for j in points.indices.dropFirst(i + 1) {
                let fraction = (points[j] - points[i]).length / (4 * radius)
                guard fraction < 1 else { break }
                let t = 1 - fraction
                let easing = t < 0.5 ? t * (t * (4 * t)) : 1 - 0.5 * pow(2 - 2 * t, 3)
                radii[j] = max(radii[j], radius * easing)
            }
            for j in (0..<i).reversed() {
                let d = points[j] - points[i]
                let inside = radius * radius - (d.x * d.x + d.y * d.y)
                guard inside > 0 else { break }
                radii[j] = max(radii[j], sqrt(inside))
            }
        }
        return zip(points, radii).map { InkVertex(point: $0.0, radius: $0.1) }
    }

    /// Use the precise current sample at each delivery and a stable event identity.
    /// On lift, deliver the final event, then request the finished path.
    /// For an ordinary UIKit canvas supply its actual display scale.
    func path(finishing: Bool, displayScale: Double) -> CGPath {
        precondition(displayScale > 0)
        let visible = Array(vertices().dropLast(trimCount))
        let rendered = finishing ? Self.resample(visible, zoom: zoom, scale: displayScale) : visible
        return outlinePath(rendered)
    }

    private static func resample(_ vertices: [InkVertex], zoom: Double, scale: Double) -> [InkVertex] {
        guard vertices.count > 8 else { return vertices }
        let threshold = 0.5 / zoom / scale
        var result = [vertices[0]]
        var distance = 0.0
        for index in 1..<(vertices.count - 1) {
            distance += (vertices[index].point - vertices[index - 1].point).length
            if distance > threshold {
                result.append(vertices[index])
                distance = 0
            }
        }
        result.append(vertices[vertices.count - 1])
        return result
    }
}

struct InkPoint {
    let x: Double
    let y: Double

    init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    var lengthSquared: Double { x * x + y * y }
    var length: Double { sqrt(lengthSquared) }
    var unit: Self { length == 0 ? Self(0, 0) : self * (1 / length) }

    static func + (lhs: Self, rhs: Self) -> Self { Self(lhs.x + rhs.x, lhs.y + rhs.y) }
    static func - (lhs: Self, rhs: Self) -> Self { Self(lhs.x - rhs.x, lhs.y - rhs.y) }
    static func * (lhs: Self, rhs: Double) -> Self { Self(lhs.x * rhs, lhs.y * rhs) }
}

private struct InkVertex {
    let point: InkPoint
    let radius: Double

    func addDisk(to path: CGMutablePath) {
        path.addEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius))
    }
}

private struct MovingAverage {
    let period: Int
    private var values: [Double] = []
    private var index = 0

    init(period: Int) { self.period = period }

    mutating func append(_ value: Double, weight: Double = 1) -> Double {
        if values.count < period {
            values.append(value)
        } else {
            values[index] = value
        }
        index = (index + 1) % period
        return (1 - weight) * value + weight * values.reduce(0, +) / Double(values.count)
    }
}

// One cross section of the variable-width stroke and the tangents along its two edges.
private struct OutlineSection {
    let direction: InkPoint
    let outer: InkPoint
    let inner: InkPoint
    var outerTangent = InkPoint(0, 0)
    var innerTangent = InkPoint(0, 0)
    var roundJoin = false

    func crosses(_ other: Self) -> Bool {
        let u = other.outer - other.inner
        let v = outer - inner
        let denominator = v.y * u.x - v.x * u.y
        guard abs(denominator) >= 0.0001 else { return false }
        let t = (v.y * (inner.x - other.inner.x) - v.x * (inner.y - other.inner.y)) / denominator
        let p = other.inner + u * t
        return (p - other.inner).lengthSquared <= (other.inner - other.outer).lengthSquared
            && (p - other.outer).lengthSquared <= (other.inner - other.outer).lengthSquared
            && (p - inner).lengthSquared <= (inner - outer).lengthSquared
            && (p - outer).lengthSquared <= (inner - outer).lengthSquared
    }
}

private func outlinePath(_ vertices: [InkVertex]) -> CGPath {
    let path = CGMutablePath()
    guard vertices.count >= 2 else { return path }
    let last = vertices.count - 1
    var sections = vertices.enumerated().map { index, vertex in
        let before = vertices[max(0, index - 1)].point
        let after = vertices[min(last, index + 1)].point
        let direction = (after - before).unit
        let offset = InkPoint(direction.y, -direction.x) * vertex.radius
        return OutlineSection(direction: direction, outer: vertex.point + offset, inner: vertex.point - offset)
    }
    for i in 0..<last {
        let a = sections[i], b = sections[i + 1]
        let turn = atan2(b.direction.y * a.direction.x - b.direction.x * a.direction.y,
                         b.direction.x * a.direction.x + b.direction.y * a.direction.y)
        let sharp = abs(turn) > 0.7853981633975
        if sharp || b.crosses(a) || vertices.count == 2 {
            sections[i].roundJoin = true
            sections[i + 1].roundJoin = true
        }
    }
    for i in sections.indices {
        if sections[i].roundJoin {
            sections[i].outerTangent = sections[i].direction
            sections[i].innerTangent = sections[i].direction
        } else if i > 0 {
            let previous = sections[i - 1], next = sections[min(i + 1, last)]
            sections[i].outerTangent = (next.outer - previous.outer).unit
            sections[i].innerTangent = (next.inner - previous.inner).unit
        }
    }

    path.move(to: sections[0].outer.cgPoint)
    for i in 0..<last {
        let a = sections[i], b = sections[i + 1]
        let length = (b.outer - a.outer).length / 3
        path.addCurve(to: b.outer.cgPoint,
                      control1: (a.outer + a.outerTangent * length).cgPoint,
                      control2: (b.outer - b.outerTangent * length).cgPoint)
    }
    path.addLine(to: sections[last].inner.cgPoint)
    for i in (0..<last).reversed() {
        let a = sections[i], b = sections[i + 1]
        let length = (b.inner - a.inner).length / 3
        path.addCurve(to: a.inner.cgPoint,
                      control1: (b.inner - b.innerTangent * length).cgPoint,
                      control2: (a.inner + a.innerTangent * length).cgPoint)
    }
    path.addLine(to: sections[0].outer.cgPoint)
    for i in 1..<last where sections[i].roundJoin && sections[i + 1].roundJoin {
        vertices[i + 1].addDisk(to: path)
        vertices[i].addDisk(to: path)
    }
    vertices[last].addDisk(to: path)
    vertices[0].addDisk(to: path)
    return path
}
