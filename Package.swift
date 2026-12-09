// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Syllivra",
    // The supported minimum; keep it equal to LSMinimumSystemVersion in Info.plist.
    platforms: [.macOS("26.0")],
    products: [.executable(name: "Syllivra", targets: ["Syllivra"])],
    dependencies: [
        // Nemotron is a genuinely streaming RNN-T on CoreML/ANE.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.15.5"),
        // MADLAD-400-3B-MT (T5 seq2seq) on MLX — the only Swift package that
        // compiles a dedicated translation model on this toolchain.
        // Pin the known-good revision. speech-swift still pins mlx-swift-lm to
        // its main branch transitively; the CI package-resolution check keeps
        // that drift visible until the upstream package publishes a release.
        .package(url: "https://github.com/soniqo/speech-swift",
                 revision: "37c99dd856cfacfe952b2e48ecdb3c9dedc77625"),
        // The repository-owned MADLAD tokenizer uses this existing transitive pin.
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.3"),
        // Already here transitively, under speech-swift. Declared explicitly so
        // the app can import MLX and bound its buffer pool: MLX caches freed GPU
        // buffers and its default ceiling is a fraction of physical RAM, which on
        // a 16 GB Mac means MADLAD's gigabytes are never returned to the system.
        // Pinned to the version speech-swift already resolves, so adding this
        // changes what we can call, not what gets built.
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
                // For HuggingFaceDownloader: fetching MADLAD's weights without
                // also loading 1.86 GB into memory, which fromPretrained does.
                .product(name: "AudioCommon", package: "speech-swift"),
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
                               .product(name: "AudioCommon", package: "speech-swift"),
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
