// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GuitarTabExtractor",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "吉他谱视频提取器", targets: ["GuitarTabExtractor"])],
    targets: [
        .executableTarget(name: "GuitarTabExtractor"),
        .executableTarget(name: "ScoreFixtureGenerator", path: "tests/tools", exclude: ["verify_second_round.py", "export_real_capture_strips.swift", "real_capture_probe.swift", "real_score_ocr.swift"])
    ]
)
