// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Syllivra",
    // The supported minimum; keep it equal to LSMinimumSystemVersion in Info.plist.
    platforms: [.macOS("26.0")],
    products: [.executable(name: "Syllivra", targets: ["Syllivra"])],
    dependencies: [
        // Nemotron is a genuinely streaming RNN-T on CoreML/ANE.
        // Only the Diarizer trait (LS-EEND speaker identification): the
        // default traits also link the NeMo text-normalisation engine (a
        // prebuilt Rust staticlib) and the TTS backends with their G2P
        // resource bundle, none of which captions use. Traits need tools 6.2.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.6",
                 traits: ["Diarizer"]),
        // MADLAD-400-3B-MT (T5 seq2seq) runs on MLX through the vendored
        // Vendor/MADLADKit; its downloader is repository-owned too.
        // The repository-owned MADLAD tokenizer uses its Tokenizers product.
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.3"),
        // MLX, for the MADLAD runtime and to bound its buffer pool: MLX caches
        // freed GPU buffers and its default ceiling is a fraction of physical
        // RAM, which on a 16 GB Mac means MADLAD's gigabytes are never returned
        // to the system.
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.31.6"),
        // In-app updates. Without this a shipped build can never be fixed after
        // the fact — a bad bug would live forever on every Mac that has it.
        .package(url: "https://github.com/sparkle-project/Sparkle",
                 exact: "2.9.5"),
    ],
    targets: [
        .executableTarget(
            name: "Syllivra",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                "MADLADKit",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/Syllivra",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                // Keep test-only hooks available to local debug builds; release
                // builds pass no test-hook flags.
                .define("SYLLIVRA_TEST_HOOKS", .when(configuration: .debug)),
            ],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .target(name: "MADLADKit",
                dependencies: [.product(name: "MLX", package: "mlx-swift"),
                               .product(name: "MLXNN", package: "mlx-swift"),
                               .product(name: "MLXFast", package: "mlx-swift"),
                               .product(name: "Tokenizers", package: "swift-transformers")],
                path: "Vendor/MADLADKit", exclude: ["README.md", "LICENSE"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        // Covers the pure logic only — the model registry and the per-engine
        // language mapping. Both are places where a wrong answer is silent:
        // a bad removal path deletes the wrong directory, and a bad language
        // code produces no translation and no error.
        .testTarget(
            name: "SyllivraTests",
            dependencies: ["Syllivra", "MADLADKit"],
            path: "Tests/SyllivraTests",
            swiftSettings: [.swiftLanguageMode(.v5), .define("SYLLIVRA_TEST_HOOKS")],
            // Sparkle is a dynamic framework living in the build products
            // directory, three levels up from the xctest binary. Without this
            // rpath the whole test bundle fails to dlopen — and SIP strips
            // DYLD_FRAMEWORK_PATH from the test runner, so an env var cannot
            // stand in for it.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../.."])]
        ),
    ]
)
