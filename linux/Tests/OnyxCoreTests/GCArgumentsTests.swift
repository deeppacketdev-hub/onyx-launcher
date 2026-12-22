import XCTest
@testable import OnyxCore

/// The JVM refuses to start with two collectors, so a GC flag from the user has to replace our `-XX:+UseG1GC`.
final class GCArgumentsTests: XCTestCase {

    func testDefaultIsG1WithTuning() {
        let args = LaunchController.garbageCollectorArguments(userJvmArguments: ["-Dfoo=bar", "-Xmx6G"])
        XCTAssertEqual(args.first, "-XX:+UseG1GC")
        XCTAssertTrue(args.contains("-XX:G1HeapRegionSize=16m"))
        XCTAssertTrue(args.contains("-XX:MaxGCPauseMillis=50"))
    }

    func testUserCollectorReplacesOnyxG1() {
        for flag in ["-XX:+UseZGC", "-XX:+UseShenandoahGC", "-XX:+UseParallelGC", "-XX:+UseSerialGC",
                     "-XX:+UseEpsilonGC", "-XX:+UseConcMarkSweepGC", "-XX:+UseG1GC", " -XX:+UseZGC ",
                     "-XX:+UseZGC\n", "-Xconcgc", "-Xincgc"] {
            let args = LaunchController.garbageCollectorArguments(userJvmArguments: ["-Xmx4G", flag])
            XCTAssertEqual(args, ["-XX:+UnlockExperimentalVMOptions"], flag)
        }
    }

    func testFlagsThatDoNotSelectACollectorKeepG1() {
        for flag in ["-XX:-UseG1GC", "-XX:+UseAdaptiveSizePolicyWithSystemGC", "-XX:+UseGCOverheadLimit",
                     "-XX:+ZGenerational", "-XX:+UseStringDeduplication"] {
            let args = LaunchController.garbageCollectorArguments(userJvmArguments: [flag])
            XCTAssertEqual(args.first, "-XX:+UseG1GC", flag)
        }
    }

    func testOnlyOneCollectorInTheFullArgumentList() {
        let user = ["-XX:+UseZGC", "-XX:+ZGenerational"]
        let full = LaunchController.garbageCollectorArguments(userJvmArguments: user) + user
        let selectors = full.filter { $0.hasPrefix("-XX:+Use") && $0.hasSuffix("GC") }
        XCTAssertEqual(selectors, ["-XX:+UseZGC"])
    }
}
