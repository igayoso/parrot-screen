import Foundation
import CoreGraphics

/// Parrot Screen: the screen recorder's pure rules (the capture itself needs a
/// running, permitted app — try a real call).
extension ProfileTest {
    static func testScreenRecorder() {
        typealias R = ScreenRecorder
        check("screen: an app matches itself", R.matches(callID: "us.zoom.xos", appID: "us.zoom.xos"))
        check("screen: a browser helper matches its browser",
              R.matches(callID: "com.google.Chrome.helper", appID: "com.google.Chrome"))
        check("screen: a shared prefix that isn't a helper doesn't match",
              !R.matches(callID: "com.google.ChromeCanary", appID: "com.google.Chrome"))
        check("screen: empty ids never match", !R.matches(callID: "", appID: "us.zoom.xos"))

        let retina = R.pixelSize(points: CGSize(width: 1512, height: 982), scale: 2)
        check("screen: Retina capped at 1920 wide, aspect kept",
              retina.width == 1920 && abs(Double(retina.height) - 1920 * 982 / 1512) <= 2)
        check("screen: sizes are even", retina.width % 2 == 0 && retina.height % 2 == 0)
        let small = R.pixelSize(points: CGSize(width: 1280, height: 801), scale: 1)
        check("screen: small displays keep their size (rounded to even)", small.width == 1280 && small.height == 800)
        let zero = R.pixelSize(points: .zero, scale: 2)
        check("screen: a zero-size display doesn't crash", zero.width == 2 && zero.height == 2)

        check("screen: ~1 Mbit/s at 1080p", R.bitRate(width: 1920, height: 1080) == 1_036_800)
        check("screen: bit rate has a floor", R.bitRate(width: 2, height: 2) == 300_000)

        check("screen: scope defaults to the call app",
              R.Scope(rawValue: "") == nil && R.Scope.callApp.rawValue == "callApp")
    }
}
