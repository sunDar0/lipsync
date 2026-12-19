// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Lipsync",
    platforms: [.macOS(.v26)],
    dependencies: [
        // 목소리를 구분하는 모델을 맥 안에서 돌린다. 시험한 판으로 고정한다.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "7c22cc6131a618302283e6c13f92e7d66e432ddc", traits: ["Diarizer"]),
        // 처음 설정에서 로그인 명령을 돌려 보이는 터미널 화면.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", revision: "020dfc4d514a93984201dc42895dc89646169dfd")
    ],
    targets: [
        .executableTarget(name: "Lipsync", dependencies: [.product(name: "FluidAudio", package: "FluidAudio"), .product(name: "SwiftTerm", package: "SwiftTerm")],
                          swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
