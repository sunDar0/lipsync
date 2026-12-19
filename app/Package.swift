// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Moonwalk",
    platforms: [.macOS(.v26)],
    dependencies: [
        // 목소리를 구분하는 모델을 맥 안에서 돌린다. 시험한 판으로 고정한다.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "7c22cc6131a618302283e6c13f92e7d66e432ddc", traits: ["Diarizer"])
    ],
    targets: [
        .executableTarget(name: "Moonwalk", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
                          swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
