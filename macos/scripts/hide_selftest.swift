#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@main
enum HideSelfTestMain {
    static func main() {
        let hideFailed = HideSelfTest.run()
        let mapFailed = LocationSelfTest.run()
        if hideFailed != 0 || mapFailed != 0 {
            exit(1)
        }
        exit(0)
    }
}
