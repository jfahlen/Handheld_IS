import Foundation

/// WGS84 UTM forward/inverse via the Krüger series (sub-millimetre accuracy within a zone).
nonisolated enum UTM {
    private static let a = 6378137.0, f = 1 / 298.257223563, k0 = 0.9996
    private static let n = f / (2 - f)
    private static let A = a / (1 + n) * (1 + n * n / 4 + pow(n, 4) / 64)
    private static let alpha = [n / 2 - 2 * n * n / 3 + 5 * pow(n, 3) / 16 + 41 * pow(n, 4) / 180,
                                13 * n * n / 48 - 3 * pow(n, 3) / 5 + 557 * pow(n, 4) / 1440,
                                61 * pow(n, 3) / 240 - 103 * pow(n, 4) / 140,
                                49561 * pow(n, 4) / 161280]
    private static let beta = [n / 2 - 2 * n * n / 3 + 37 * pow(n, 3) / 96 - pow(n, 4) / 360,
                               n * n / 48 + pow(n, 3) / 15 - 437 * pow(n, 4) / 1440,
                               17 * pow(n, 3) / 480 - 37 * pow(n, 4) / 840,
                               4397 * pow(n, 4) / 161280]
    private static let delta = [2 * n - 2 * n * n / 3 - 2 * pow(n, 3) + 116 * pow(n, 4) / 45,
                                7 * n * n / 3 - 8 * pow(n, 3) / 5 - 227 * pow(n, 4) / 45,
                                56 * pow(n, 3) / 15 - 136 * pow(n, 4) / 35,
                                4279 * pow(n, 4) / 630]

    static func zone(lon: Double) -> Int { min(max(Int(floor((lon + 180) / 6)) + 1, 1), 60) }
    private static func centralMeridian(_ zone: Int) -> Double { Double(zone) * 6 - 183 }

    static func forward(lat: Double, lon: Double, zone: Int, south: Bool) -> (e: Double, n: Double) {
        let phi = lat * .pi / 180, lam = (lon - centralMeridian(zone)) * .pi / 180
        let c = 2 * n.squareRoot() / (1 + n)
        let t = sinh(atanh(sin(phi)) - c * atanh(c * sin(phi)))
        let xi1 = atan2(t, cos(lam)), eta1 = atanh(sin(lam) / (1 + t * t).squareRoot())
        var xi = xi1, eta = eta1
        for j in 1...4 {
            let k = 2 * Double(j)
            xi += alpha[j - 1] * sin(k * xi1) * cosh(k * eta1)
            eta += alpha[j - 1] * cos(k * xi1) * sinh(k * eta1)
        }
        return (500_000 + k0 * A * eta, (south ? 10_000_000 : 0) + k0 * A * xi)
    }

    static func inverse(e: Double, n north: Double, zone: Int, south: Bool) -> (lat: Double, lon: Double) {
        let xi = (north - (south ? 10_000_000 : 0)) / (k0 * A), eta = (e - 500_000) / (k0 * A)
        var xi1 = xi, eta1 = eta
        for j in 1...4 {
            let k = 2 * Double(j)
            xi1 -= beta[j - 1] * sin(k * xi) * cosh(k * eta)
            eta1 -= beta[j - 1] * cos(k * xi) * sinh(k * eta)
        }
        let chi = asin(sin(xi1) / cosh(eta1))
        var phi = chi
        for j in 1...4 { phi += delta[j - 1] * sin(2 * Double(j) * chi) }
        let lam = atan2(sinh(eta1), cos(xi1))
        return (phi * 180 / .pi, centralMeridian(zone) + lam * 180 / .pi)
    }
}
