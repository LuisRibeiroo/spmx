import Foundation
import Testing
@testable import SPMXCore

@Suite("ShimDispatcher & ExecutableLocator")
struct ShimDispatcherTests {
    // MARK: - Test Doubles

    private final class MockProcessExecutor: ShimProcessExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var recordedRequests: [ShimExecutionRequest] = []
        private let handler: @Sendable (ShimExecutionRequest) throws -> Int32

        init(handler: @escaping @Sendable (ShimExecutionRequest) throws -> Int32 = { _ in 0 }) {
            self.handler = handler
        }

        var requests: [ShimExecutionRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recordedRequests
        }

        func execute(_ request: ShimExecutionRequest) throws -> Int32 {
            lock.lock()
            recordedRequests.append(request)
            lock.unlock()
            return try handler(request)
        }
    }

    private final class MockFlutterCommandRunner: FlutterCommandRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var recordedInvocations: [(executablePath: String, arguments: [String], workingDirectory: String, environment: [String: String])] = []
        private let handler: @Sendable (String, [String], String, [String: String]) throws -> CommandResult

        init(
            handler: @escaping @Sendable (String, [String], String, [String: String]) throws -> CommandResult = { _, _, _, _ in
                CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
        ) {
            self.handler = handler
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return recordedInvocations.count
        }

        func run(
            executablePath: String,
            arguments: [String],
            workingDirectory: String,
            environment: [String: String]
        ) throws -> CommandResult {
            lock.lock()
            recordedInvocations.append((executablePath, arguments, workingDirectory, environment))
            lock.unlock()
            return try handler(executablePath, arguments, workingDirectory, environment)
        }
    }

    private struct MockCacheProbe: CompilationCacheProbing, Sendable {
        let xcodeSupported: Bool
        let swiftCapability: SwiftBuildCacheCapability

        init(
            xcodeSupported: Bool = true,
            swiftCapability: SwiftBuildCacheCapability = .se0547
        ) {
            self.xcodeSupported = xcodeSupported
            self.swiftCapability = swiftCapability
        }

        init(xcodeSupported: Bool = true, swiftSupported: Bool) {
            self.xcodeSupported = xcodeSupported
            self.swiftCapability = swiftSupported ? .se0547 : .unsupported
        }

        func isXcodeCompilationCacheSupported(
            xcodebuildPath: String,
            environment: [String: String]
        ) -> Bool {
            xcodeSupported
        }

        func swiftBuildCacheCapability(
            swiftPath: String,
            environment: [String: String]
        ) -> SwiftBuildCacheCapability {
            swiftCapability
        }
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("spmx-shim-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func makeExecutableFile(at url: URL, contents: String = "#!/bin/sh\nexit 0\n") throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: url.path
        )
    }

    private func sampleToolchain() -> ToolchainFingerprint {
        ToolchainFingerprint(
            swiftVersion: "Apple Swift version 6.0 (swiftlang-6.0.0.9.10)",
            xcodeVersion: "Xcode 16.2\nBuild version 16C5032a"
        )
    }

    private func samplePackageResolved(
        identity: String = "swift-log",
        revision: String = "9cb486020ebf03c5b53df273802f4059445f2c4e",
        version: String = "1.6.2"
    ) -> String {
        """
        {
          "originHash" : "abcdef1234567890",
          "pins" : [
            {
              "identity" : "\(identity)",
              "kind" : "remoteSourceControl",
              "location" : "https://github.com/apple/\(identity).git",
              "state" : {
                "revision" : "\(revision)",
                "version" : "\(version)"
              }
            }
          ],
          "version" : 3
        }
        """
    }

    private func sampleWorkspaceStateJSON(
        identity: String = "swift-log",
        revision: String = "9cb486020ebf03c5b53df273802f4059445f2c4e",
        version: String = "1.6.2",
        subpath: String = "swift-log"
    ) -> String {
        """
        {
          "object" : {
            "artifacts" : [],
            "dependencies" : [
              {
                "basedOn" : null,
                "packageRef" : {
                  "identity" : "\(identity)",
                  "kind" : "remoteSourceControl",
                  "location" : "https://github.com/apple/\(identity).git",
                  "name" : "\(identity)"
                },
                "state" : {
                  "checkoutState" : {
                    "branch" : null,
                    "revision" : "\(revision)",
                    "version" : "\(version)"
                  },
                  "name" : "sourceControlCheckout"
                },
                "subpath" : "\(subpath)"
              }
            ],
            "prebuilts" : []
          },
          "version" : 6
        }
        """
    }

    private func seedCheckoutAndPopulateStore(
        store: GlobalStore,
        tempDir: URL,
        identity: String = "swift-log",
        revision: String = "9cb486020ebf03c5b53df273802f4059445f2c4e"
    ) throws {
        let seedCheckout = tempDir.appendingPathComponent("seed-checkout-\(identity)")
        try FileManager.default.createDirectory(at: seedCheckout, withIntermediateDirectories: true)
        try "// \(identity)\n".write(
            to: seedCheckout.appendingPathComponent("Package.swift"),
            atomically: true,
            encoding: .utf8
        )
        try store.storeCheckout(from: seedCheckout, identity: identity, revision: revision)
    }

    private func createSwiftPackage(
        at root: URL,
        withPackageResolved: Bool = true
    ) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "SampleApp",
            targets: [.executableTarget(name: "SampleApp")]
        )
        """.write(
            to: root.appendingPathComponent("Package.swift"),
            atomically: true,
            encoding: .utf8
        )
        if withPackageResolved {
            try samplePackageResolved().write(
                to: root.appendingPathComponent("Package.resolved"),
                atomically: true,
                encoding: .utf8
            )
        }
    }

    private func createXcodeProject(
        at root: URL,
        name: String = "SampleApp",
        withPackageResolved: Bool = true
    ) throws -> URL {
        let workspaceURL = root.appendingPathComponent("\(name).xcworkspace")
        let swiftpmDir = workspaceURL
            .appendingPathComponent("xcshareddata")
            .appendingPathComponent("swiftpm")
        try FileManager.default.createDirectory(at: swiftpmDir, withIntermediateDirectories: true)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <Workspace version="1.0">
           <FileRef location="group:\(name).xcodeproj"/>
        </Workspace>
        """.write(
            to: workspaceURL.appendingPathComponent("contents.xcworkspacedata"),
            atomically: true,
            encoding: .utf8
        )
        if withPackageResolved {
            try samplePackageResolved().write(
                to: swiftpmDir.appendingPathComponent("Package.resolved"),
                atomically: true,
                encoding: .utf8
            )
        }
        return workspaceURL
    }

    private func createFlutterProject(
        at root: URL,
        withGeneratedSPM: Bool = true,
        withPackageResolved: Bool = true
    ) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try """
        name: demo_app
        environment:
          sdk: ">=3.5.0 <4.0.0"
        dependencies:
          flutter:
            sdk: flutter
        """.write(
            to: root.appendingPathComponent("pubspec.yaml"),
            atomically: true,
            encoding: .utf8
        )

        let iosWorkspace = root.appendingPathComponent("ios/Runner.xcworkspace")
        let swiftpmDir = iosWorkspace.appendingPathComponent("xcshareddata/swiftpm")
        try FileManager.default.createDirectory(at: swiftpmDir, withIntermediateDirectories: true)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <Workspace version="1.0">
           <FileRef location="group:Runner.xcodeproj"/>
        </Workspace>
        """.write(
            to: iosWorkspace.appendingPathComponent("contents.xcworkspacedata"),
            atomically: true,
            encoding: .utf8
        )

        if withGeneratedSPM {
            let pkgDir = root.appendingPathComponent(
                "ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage"
            )
            try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
            try """
            // swift-tools-version: 5.9
            import PackageDescription
            let package = Package(
                name: "FlutterGeneratedPluginSwiftPackage",
                platforms: [.iOS("13.0")],
                products: [],
                dependencies: [],
                targets: [.target(name: "FlutterGeneratedPluginSwiftPackage")]
            )
            """.write(
                to: pkgDir.appendingPathComponent("Package.swift"),
                atomically: true,
                encoding: .utf8
            )
        }

        if withPackageResolved {
            try samplePackageResolved().write(
                to: swiftpmDir.appendingPathComponent("Package.resolved"),
                atomically: true,
                encoding: .utf8
            )
        }

        return iosWorkspace
    }

    // MARK: - Multicall Role Detection

    @Test("ShimRole detects multicall role from argv0")
    func multicallRoleDetection() {
        #expect(ShimRole.detect(argv0: "spmx") == .spmx)
        #expect(ShimRole.detect(argv0: "/Users/dev/.spmx/bin/spmx") == .spmx)
        #expect(ShimRole.detect(argv0: "flutter") == .flutter)
        #expect(ShimRole.detect(argv0: "/Users/dev/.spmx/shims/flutter") == .flutter)
        #expect(ShimRole.detect(argv0: "xcodebuild") == .xcodebuild)
        #expect(ShimRole.detect(argv0: "/Users/dev/.spmx/shims/xcodebuild") == .xcodebuild)
        #expect(ShimRole.detect(argv0: "swift") == .swift)
        #expect(ShimRole.detect(argv0: "/Users/dev/.spmx/shims/swift") == .swift)
        #expect(ShimRole.detect(argv0: "/tmp/unknown-tool") == .spmx)
        #expect(ShimRole.detect(argv0: "") == .spmx)
    }

    // MARK: - ExecutableLocator & Anti-Loop PATH Resolution

    @Test("ExecutableLocator filters shims and symlink loops while preserving puro/fvm/xcodebuild priority")
    func executableLocatorFiltersShimsAndLoops() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let defaultShimsDir = fakeHome.appendingPathComponent(".spmx/shims")
        let customShimsDir = tempDir.appendingPathComponent("custom-shims")
        let spmxBin = fakeHome.appendingPathComponent(".spmx/bin/spmx")
        let loopDir = tempDir.appendingPathComponent("loop-bin")
        let puroBin = tempDir.appendingPathComponent("puro/bin")
        let fvmBin = tempDir.appendingPathComponent("fvm/bin")
        let usrBin = tempDir.appendingPathComponent("usr/bin")

        try makeExecutableFile(at: spmxBin)
        try FileManager.default.createDirectory(at: defaultShimsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customShimsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: loopDir, withIntermediateDirectories: true)

        // Create shims in ~/.spmx/shims and custom SPMX_SHIMS_DIR pointing to spmx
        try FileManager.default.createSymbolicLink(
            at: defaultShimsDir.appendingPathComponent("flutter"),
            withDestinationURL: spmxBin
        )
        try FileManager.default.createSymbolicLink(
            at: customShimsDir.appendingPathComponent("xcodebuild"),
            withDestinationURL: spmxBin
        )
        // Create a symlink in an unrelated directory pointing to spmx (must be skipped to prevent infinite recursion)
        try FileManager.default.createSymbolicLink(
            at: loopDir.appendingPathComponent("swift"),
            withDestinationURL: spmxBin
        )
        // Create another symlink in loopDir pointing into ~/.spmx/shims
        try FileManager.default.createSymbolicLink(
            at: loopDir.appendingPathComponent("flutter"),
            withDestinationURL: defaultShimsDir.appendingPathComponent("flutter")
        )

        let puroFlutter = puroBin.appendingPathComponent("flutter")
        let fvmFlutter = fvmBin.appendingPathComponent("flutter")
        let realXcodebuild = usrBin.appendingPathComponent("xcodebuild")
        let realSwift = usrBin.appendingPathComponent("swift")

        try makeExecutableFile(at: puroFlutter)
        try makeExecutableFile(at: fvmFlutter)
        try makeExecutableFile(at: realXcodebuild)
        try makeExecutableFile(at: realSwift)

        let env: [String: String] = [
            "PATH": [
                defaultShimsDir.path,
                customShimsDir.path,
                loopDir.path,
                puroBin.path,
                fvmBin.path,
                usrBin.path
            ].joined(separator: ":"),
            ExecutableLocator.shimsDirectoryEnvironmentKey: customShimsDir.path
        ]

        let locator = ExecutableLocator(homeDirectory: fakeHome)

        #expect(try locator.resolveFlutter(environment: env) == puroFlutter.path)
        #expect(try locator.resolveXcodebuild(environment: env) == realXcodebuild.path)
        #expect(try locator.resolveSwift(environment: env) == realSwift.path)

        let sanitized = locator.sanitizedEnvironment(from: env)
        let sanitizedEntries = (sanitized["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(!sanitizedEntries.contains(defaultShimsDir.path))
        #expect(!sanitizedEntries.contains(customShimsDir.path))
        #expect(sanitizedEntries == [loopDir.path, puroBin.path, fvmBin.path, usrBin.path])
    }

    @Test("ExecutableLocator throws executableNotFound when only shim binaries exist")
    func executableLocatorThrowsWhenOnlyShimExists() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let shimsDir = fakeHome.appendingPathComponent(".spmx/shims")
        let spmxBin = fakeHome.appendingPathComponent(".spmx/bin/spmx")
        try makeExecutableFile(at: spmxBin)
        try FileManager.default.createDirectory(at: shimsDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: shimsDir.appendingPathComponent("flutter"),
            withDestinationURL: spmxBin
        )

        let locator = ExecutableLocator(homeDirectory: fakeHome)
        let env = ["PATH": shimsDir.path]

        #expect(throws: ExecutableLocatorError.executableNotFound(name: "flutter", searchedPaths: [])) {
            try locator.resolveFlutter(environment: env)
        }
    }

    // MARK: - CompilationCacheConfig

    @Test("CompilationCacheConfig resolves default directory, overrides, and version support")
    func compilationCacheConfigBehavior() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let home = tempDir.appendingPathComponent("home")
        let defaultConfig = CompilationCacheConfig.resolve(environment: [:], homeDirectory: home)
        #expect(defaultConfig.isEnabled == true)
        #expect(defaultConfig.cacheDirectory.path == home.appendingPathComponent(".spmx/compilation-cache").path)

        let customDir = tempDir.appendingPathComponent("custom-cas")
        let disabledConfig = CompilationCacheConfig.resolve(
            environment: [
                CompilationCacheConfig.directoryEnvironmentKey: customDir.path,
                CompilationCacheConfig.disableEnvironmentKey: "1"
            ],
            homeDirectory: home
        )
        #expect(disabledConfig.isEnabled == false)
        #expect(disabledConfig.cacheDirectory.path == customDir.path)

        #expect(CompilationCacheConfig.isXcodeSupported(versionOutput: "Xcode 16.0\nBuild version 16A242d"))
        #expect(CompilationCacheConfig.isXcodeSupported(versionOutput: "Xcode 16.2\nBuild version 16C5032a"))
        #expect(!CompilationCacheConfig.isXcodeSupported(versionOutput: "Xcode 15.4\nBuild version 15F31d"))
        #expect(CompilationCacheConfig.isSwiftSupported(versionOutput: "Apple Swift version 6.0 (swiftlang-6.0.0.9.10)"))
        #expect(CompilationCacheConfig.isSwiftSupported(versionOutput: "Swift version 6.1-dev"))
        #expect(!CompilationCacheConfig.isSwiftSupported(versionOutput: "Apple Swift version 5.10 (swiftlang-5.10.0.13)"))
    }

    // MARK: - Global Bypass (SPMX_DISABLE=1)

    @Test("SPMX_DISABLE=1 bypasses hydration, harvest, and flag injection across all shims")
    func globalDisableBypass() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let shimsDir = fakeHome.appendingPathComponent(".spmx/shims")
        let binDir = tempDir.appendingPathComponent("bin")
        let projectDir = tempDir.appendingPathComponent("swift-pkg")
        let storeDir = tempDir.appendingPathComponent("store")

        try createSwiftPackage(at: projectDir)
        let realSwift = binDir.appendingPathComponent("swift")
        let realXcodebuild = binDir.appendingPathComponent("xcodebuild")
        let realFlutter = binDir.appendingPathComponent("flutter")
        try makeExecutableFile(at: realSwift)
        try makeExecutableFile(at: realXcodebuild)
        try makeExecutableFile(at: realFlutter)

        let executor = MockProcessExecutor { _ in 42 }
        let store = GlobalStore(rootURL: storeDir)
        let dispatcher = ShimDispatcher(
            store: store,
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftSupported: true),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        let env: [String: String] = [
            "PATH": "\(shimsDir.path):\(binDir.path)",
            ExecutableLocator.disableEnvironmentKey: "1"
        ]

        let swiftOutcome = try dispatcher.dispatch(
            argv0: shimsDir.appendingPathComponent("swift").path,
            arguments: ["build"],
            workingDirectory: projectDir.path,
            environment: env
        )

        #expect(swiftOutcome.role == .swift)
        #expect(swiftOutcome.bypassed == true)
        #expect(swiftOutcome.exitCode == 42)
        #expect(swiftOutcome.didHydrate == false)
        #expect(swiftOutcome.didHarvest == false)
        #expect(swiftOutcome.injectedCompilationCache == false)
        #expect(swiftOutcome.forwardedArguments == ["build"])
        #expect(swiftOutcome.executedExecutablePath == realSwift.path)
        #expect(executor.requests.last?.canReplaceProcess == true)
        #expect(executor.requests.last?.environment["PATH"] == binDir.path)

        let xcodeOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: ["-scheme", "App", "build"],
            workingDirectory: projectDir.path,
            environment: env
        )
        #expect(xcodeOutcome.bypassed == true)
        #expect(xcodeOutcome.injectedCompilationCache == false)
        #expect(xcodeOutcome.forwardedArguments == ["-scheme", "App", "build"])
        #expect(xcodeOutcome.executedExecutablePath == realXcodebuild.path)

        let flutterOutcome = try dispatcher.dispatch(
            argv0: "flutter",
            arguments: ["build", "ios"],
            workingDirectory: projectDir.path,
            environment: env
        )
        #expect(flutterOutcome.bypassed == true)
        #expect(flutterOutcome.executedExecutablePath == realFlutter.path)
        #expect(executor.requests.last?.environment[ExecutableLocator.flutterShimActiveEnvironmentKey] == nil)
    }

    // MARK: - Flutter Shim

    @Test("Flutter shim delegates irrelevant commands directly without hydration or harvest")
    func flutterShimPassthroughCommands() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        let realFlutter = binDir.appendingPathComponent("flutter")
        try makeExecutableFile(at: realFlutter)

        let projectDir = tempDir.appendingPathComponent("flutter-app")
        _ = try createFlutterProject(at: projectDir)

        let executor = MockProcessExecutor { _ in 0 }
        let flutterRunner = MockFlutterCommandRunner()
        let dispatcher = ShimDispatcher(
            store: GlobalStore(rootURL: tempDir.appendingPathComponent("store")),
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: flutterRunner,
            homeDirectory: fakeHome
        )

        let env = ["PATH": binDir.path]
        let passthroughArgSets: [[String]] = [
            ["--version"],
            ["doctor", "-v"],
            ["analyze"],
            ["build", "apk", "--release"],
            ["test", "--platform", "chrome"],
            ["build", "ios", "--no-spmx"]
        ]

        for args in passthroughArgSets {
            let outcome = try dispatcher.dispatch(
                argv0: "flutter",
                arguments: args,
                workingDirectory: projectDir.path,
                environment: env
            )
            #expect(outcome.role == .flutter)
            #expect(outcome.didHydrate == false)
            #expect(outcome.didHarvest == false)
            #expect(outcome.bypassed == false)
            #expect(executor.requests.last?.canReplaceProcess == true)
            #expect(executor.requests.last?.environment[ExecutableLocator.flutterShimActiveEnvironmentKey] == nil)
            #expect(!(outcome.forwardedArguments.contains("--no-spmx")))
        }

        #expect(flutterRunner.count == 0)
    }

    @Test("Flutter shim sets SPMX_FLUTTER_SHIM_ACTIVE=1, hydrates before, and harvests after Apple build/run")
    func flutterShimHydratesAndHarvestsAppleBuild() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        let realFlutter = binDir.appendingPathComponent("flutter")
        try makeExecutableFile(at: realFlutter)

        let store = GlobalStore(rootURL: tempDir.appendingPathComponent("store"))
        try seedCheckoutAndPopulateStore(store: store, tempDir: tempDir)

        let projectDir = tempDir.appendingPathComponent("flutter-app")
        let iosWorkspace = try createFlutterProject(at: projectDir)

        let expectedSourcePackages = DerivedDataPathCalculator.derivedDataURL(
            forContainerPath: iosWorkspace.path
        ).appendingPathComponent("SourcePackages")
        defer { try? FileManager.default.removeItem(at: expectedSourcePackages.deletingLastPathComponent()) }

        let shimsDir = fakeHome.appendingPathComponent(".spmx/shims")
        try FileManager.default.createDirectory(at: shimsDir, withIntermediateDirectories: true)

        let executor = MockProcessExecutor { request in
            // Verify hydration materialized the checkout before flutter ran
            let hydratedCheckout = expectedSourcePackages.appendingPathComponent("checkouts/swift-log/Package.swift")
            #expect(FileManager.default.fileExists(atPath: hydratedCheckout.path))
            #expect(request.environment[ExecutableLocator.flutterShimActiveEnvironmentKey] == "1")
            // Shims directory must remain on PATH so child xcodebuild receives COMPILATION_CACHE_* flags.
            let pathEntries = (request.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            #expect(pathEntries.contains(shimsDir.path))
            #expect(request.canReplaceProcess == false)

            // Simulate flutter/xcodebuild producing a new package checkout + workspace-state.json during build
            let newCheckout = expectedSourcePackages.appendingPathComponent("checkouts/swift-numerics")
            try FileManager.default.createDirectory(at: newCheckout, withIntermediateDirectories: true)
            try "// swift-numerics\n".write(
                to: newCheckout.appendingPathComponent("Package.swift"),
                atomically: true,
                encoding: .utf8
            )
            let wsState = """
            {
              "object" : {
                "artifacts" : [],
                "dependencies" : [
                  {
                    "basedOn" : null,
                    "packageRef" : {
                      "identity" : "swift-numerics",
                      "kind" : "remoteSourceControl",
                      "location" : "https://github.com/apple/swift-numerics.git",
                      "name" : "swift-numerics"
                    },
                    "state" : {
                      "checkoutState" : {
                        "branch" : null,
                        "revision" : "0a5bc04095a675662cf24757cc0640aa2204253b",
                        "version" : "1.0.2"
                      },
                      "name" : "sourceControlCheckout"
                    },
                    "subpath" : "swift-numerics"
                  }
                ],
                "prebuilts" : []
              },
              "version" : 6
            }
            """
            try wsState.write(
                to: expectedSourcePackages.appendingPathComponent("workspace-state.json"),
                atomically: true,
                encoding: .utf8
            )
            return 0
        }

        let dispatcher = ShimDispatcher(
            store: store,
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        let outcome = try dispatcher.dispatch(
            argv0: "flutter",
            arguments: ["build", "ios", "--no-codesign"],
            workingDirectory: projectDir.path,
            environment: ["PATH": "\(shimsDir.path):\(binDir.path)"]
        )

        #expect(outcome.role == .flutter)
        #expect(outcome.exitCode == 0)
        #expect(outcome.didHydrate == true)
        #expect(outcome.didHarvest == true)
        #expect(outcome.forwardedArguments == ["build", "ios", "--no-codesign"])
        #expect(store.hasCheckout(
            identity: "swift-numerics",
            revision: "0a5bc04095a675662cf24757cc0640aa2204253b"
        ))

        // Nested child `flutter` invocation sees SPMX_FLUTTER_SHIM_ACTIVE=1 and passes straight to realFlutter.
        let nestedExecutor = MockProcessExecutor { _ in 0 }
        let nestedDispatcher = ShimDispatcher(
            store: store,
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: nestedExecutor,
            cacheProbe: MockCacheProbe(),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )
        let nestedOutcome = try nestedDispatcher.dispatch(
            argv0: "flutter",
            arguments: ["build", "ios", "--no-codesign"],
            workingDirectory: projectDir.path,
            environment: [
                "PATH": "\(shimsDir.path):\(binDir.path)",
                ExecutableLocator.flutterShimActiveEnvironmentKey: "1"
            ]
        )
        #expect(nestedOutcome.bypassed == true)
        #expect(nestedOutcome.didHydrate == false)
        #expect(nestedOutcome.didHarvest == false)
        #expect(nestedOutcome.executedExecutablePath == realFlutter.path)
        #expect(nestedExecutor.requests.last?.canReplaceProcess == true)
        let nestedPathEntries = (nestedExecutor.requests.last?.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(nestedPathEntries.contains(shimsDir.path))
    }

    @Test("Shims skip SourcePackages/checkouts subprojects and do not register /var/folders temp paths")
    func shimsSkipCheckoutSubprojectsAndTempRegistration() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        let realXcodebuild = binDir.appendingPathComponent("xcodebuild")
        let realSwift = binDir.appendingPathComponent("swift")
        try makeExecutableFile(at: realXcodebuild)
        try makeExecutableFile(at: realSwift)

        let store = GlobalStore(rootURL: tempDir.appendingPathComponent("store"))
        try seedCheckoutAndPopulateStore(store: store, tempDir: tempDir)

        // 1. Subproject inside DerivedData/App/SourcePackages/checkouts/some-pkg must be skipped completely
        let checkoutPkgDir = tempDir.appendingPathComponent("DerivedData/App/SourcePackages/checkouts/some-pkg")
        try createSwiftPackage(at: checkoutPkgDir)

        let executor = MockProcessExecutor { _ in 0 }
        let dispatcher = ShimDispatcher(
            store: store,
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftSupported: true),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        let swiftCheckoutOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["package", "resolve"],
            workingDirectory: checkoutPkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(swiftCheckoutOutcome.didHydrate == false)
        #expect(swiftCheckoutOutcome.didHarvest == false)
        #expect(executor.requests.last?.canReplaceProcess == true)

        // 2. Normal project located under /var/folders/... temp directory hydrates/harvests but does not pollute index.json
        let workspaceDir = tempDir.appendingPathComponent("temp-xcode-app")
        let workspaceURL = try createXcodeProject(at: workspaceDir)
        let ddDir = tempDir.appendingPathComponent("temp-dd")

        let tempOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-workspace", workspaceURL.path,
                "-scheme", "SampleApp",
                "-derivedDataPath", ddDir.path,
                "build"
            ],
            workingDirectory: workspaceDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(tempOutcome.didHydrate == true)
        #expect(try store.readIndex().projects.isEmpty)
    }

    // MARK: - Xcodebuild Shim

    @Test("Xcodebuild shim parses flags, injects COMPILATION_CACHE_*, and harvests on success")
    func xcodebuildShimHydratesInjectsCacheAndHarvests() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        let realXcodebuild = binDir.appendingPathComponent("xcodebuild")
        try makeExecutableFile(at: realXcodebuild)

        let store = GlobalStore(rootURL: tempDir.appendingPathComponent("store"))
        try seedCheckoutAndPopulateStore(store: store, tempDir: tempDir)

        let projectDir = tempDir.appendingPathComponent("xcode-app")
        let workspaceURL = try createXcodeProject(at: projectDir)
        let derivedDataDir = tempDir.appendingPathComponent("dd")
        let expectedSourcePackages = derivedDataDir.appendingPathComponent("SourcePackages")

        let executor = MockProcessExecutor { request in
            let hydratedFile = expectedSourcePackages.appendingPathComponent("checkouts/swift-log/Package.swift")
            #expect(FileManager.default.fileExists(atPath: hydratedFile.path))

            let wsState = sampleWorkspaceStateJSON()
            try wsState.write(
                to: expectedSourcePackages.appendingPathComponent("workspace-state.json"),
                atomically: true,
                encoding: .utf8
            )
            return 0
        }

        let dispatcher = ShimDispatcher(
            store: store,
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftSupported: true),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        let outcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-workspace", workspaceURL.path,
                "-scheme", "SampleApp",
                "-derivedDataPath", derivedDataDir.path,
                "build"
            ],
            workingDirectory: projectDir.path,
            environment: ["PATH": binDir.path]
        )

        let expectedCachePath = fakeHome.appendingPathComponent(".spmx/compilation-cache").path
        #expect(outcome.role == .xcodebuild)
        #expect(outcome.exitCode == 0)
        #expect(outcome.didHydrate == true)
        #expect(outcome.didHarvest == true)
        #expect(outcome.injectedCompilationCache == true)
        #expect(outcome.forwardedArguments.contains("COMPILATION_CACHE_ENABLE_CACHING=YES"))
        #expect(outcome.forwardedArguments.contains("COMPILATION_CACHE_ENABLE_PLUGIN_CACHING=YES"))
        #expect(outcome.forwardedArguments.contains("COMPILATION_CACHE_CAS_PATH=\(expectedCachePath)"))
    }

    @Test("Xcodebuild shim skips redundant hydration when SPMX_FLUTTER_SHIM_ACTIVE=1 or -clonedSourcePackagesDirPath is set")
    func xcodebuildShimSkipsRedundantHydration() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        try makeExecutableFile(at: binDir.appendingPathComponent("xcodebuild"))

        let store = GlobalStore(rootURL: tempDir.appendingPathComponent("store"))
        try seedCheckoutAndPopulateStore(store: store, tempDir: tempDir)

        let projectDir = tempDir.appendingPathComponent("xcode-app")
        let workspaceURL = try createXcodeProject(at: projectDir)
        let derivedDataDir = tempDir.appendingPathComponent("dd")
        let customClonedDir = tempDir.appendingPathComponent("custom-cloned")

        let executor = MockProcessExecutor { _ in 0 }
        let dispatcher = ShimDispatcher(
            store: store,
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftSupported: true),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        // 1. SPMX_FLUTTER_SHIM_ACTIVE=1 skips hydration but injects compilation cache
        let flutterActiveOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-workspace", workspaceURL.path,
                "-scheme", "Runner",
                "-derivedDataPath", derivedDataDir.path,
                "build"
            ],
            workingDirectory: projectDir.path,
            environment: [
                "PATH": binDir.path,
                ExecutableLocator.flutterShimActiveEnvironmentKey: "1"
            ]
        )
        #expect(flutterActiveOutcome.didHydrate == false)
        #expect(flutterActiveOutcome.injectedCompilationCache == true)
        #expect(!FileManager.default.fileExists(atPath: derivedDataDir.appendingPathComponent("SourcePackages").path))

        // 2. -clonedSourcePackagesDirPath skips hydration
        let clonedOverrideOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-workspace", workspaceURL.path,
                "-scheme", "SampleApp",
                "-clonedSourcePackagesDirPath", customClonedDir.path,
                "archive"
            ],
            workingDirectory: projectDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(clonedOverrideOutcome.didHydrate == false)
        #expect(clonedOverrideOutcome.injectedCompilationCache == true)
    }

    @Test("Xcodebuild shim respects SPMX_NO_COMPILE_CACHE=1, explicit COMPILATION_CACHE_*, and preserves non-zero exit codes")
    func xcodebuildShimCacheBypassAndExitCodePreservation() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        try makeExecutableFile(at: binDir.appendingPathComponent("xcodebuild"))

        let projectDir = tempDir.appendingPathComponent("xcode-app")
        let workspaceURL = try createXcodeProject(at: projectDir)
        let derivedDataDir = tempDir.appendingPathComponent("dd")

        let executor = MockProcessExecutor { _ in 65 }
        let dispatcher = ShimDispatcher(
            store: GlobalStore(rootURL: tempDir.appendingPathComponent("store")),
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftSupported: true),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        // SPMX_NO_COMPILE_CACHE=1 disables injection and non-zero exit code 65 skips harvest & is preserved
        let noCacheOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-workspace", workspaceURL.path,
                "-scheme", "SampleApp",
                "-derivedDataPath", derivedDataDir.path,
                "test"
            ],
            workingDirectory: projectDir.path,
            environment: [
                "PATH": binDir.path,
                CompilationCacheConfig.disableEnvironmentKey: "1"
            ]
        )
        #expect(noCacheOutcome.exitCode == 65)
        #expect(noCacheOutcome.injectedCompilationCache == false)
        #expect(noCacheOutcome.didHarvest == false)
        #expect(!noCacheOutcome.forwardedArguments.contains(where: { $0.hasPrefix("COMPILATION_CACHE_") }))

        // Explicit user COMPILATION_CACHE_* arg suppresses duplicate injection
        let explicitCacheOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-workspace", workspaceURL.path,
                "-scheme", "SampleApp",
                "-derivedDataPath", derivedDataDir.path,
                "COMPILATION_CACHE_ENABLE_CACHING=NO",
                "build"
            ],
            workingDirectory: projectDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(explicitCacheOutcome.injectedCompilationCache == false)
        #expect(explicitCacheOutcome.forwardedArguments.filter { $0.hasPrefix("COMPILATION_CACHE_") } == [
            "COMPILATION_CACHE_ENABLE_CACHING=NO"
        ])

        // SPMX_COMPILATION_CACHE_SIZE_LIMIT normalizes GB/MB and decimals for xcodebuild, and SPMX_COMPILE_CACHE_METRICS=1 injects remarks
        let sizedOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-workspace", workspaceURL.path,
                "-scheme", "SampleApp",
                "-derivedDataPath", derivedDataDir.path,
                "build"
            ],
            workingDirectory: projectDir.path,
            environment: [
                "PATH": binDir.path,
                CompilationCacheConfig.sizeLimitEnvironmentKey: "2GB",
                CompilationCacheConfig.metricsEnvironmentKey: "1"
            ]
        )
        #expect(sizedOutcome.injectedCompilationCache == true)
        #expect(sizedOutcome.forwardedArguments.contains("COMPILATION_CACHE_LIMIT_SIZE=2G"))
        #expect(sizedOutcome.forwardedArguments.contains("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES"))

        #expect(CompilationCacheConfig.normalizeSizeLimitForXcodebuild("500MB") == "500M")
        #expect(CompilationCacheConfig.normalizeSizeLimitForXcodebuild("1.5G") == "1500000000")
        #expect(CompilationCacheConfig.normalizeSizeLimitForXcodebuild("2GiB") == "2147483648")
        #expect(CompilationCacheConfig.normalizeSizeLimitForXcodebuild("0") == "0")
        #expect(CompilationCacheConfig.normalizeSizeLimitForXcodebuild("bad") == nil)

        // Explicit COMPILATION_CACHE_LIMIT_SIZE suppresses duplicate injection
        let explicitLimitOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-workspace", workspaceURL.path,
                "-scheme", "SampleApp",
                "-derivedDataPath", derivedDataDir.path,
                "COMPILATION_CACHE_LIMIT_SIZE=4G",
                "build"
            ],
            workingDirectory: projectDir.path,
            environment: [
                "PATH": binDir.path,
                CompilationCacheConfig.sizeLimitEnvironmentKey: "2G"
            ]
        )
        #expect(explicitLimitOutcome.injectedCompilationCache == false)
        #expect(explicitLimitOutcome.forwardedArguments.filter { $0.hasPrefix("COMPILATION_CACHE_") } == [
            "COMPILATION_CACHE_LIMIT_SIZE=4G"
        ])
    }

    // MARK: - Swift Shim

    @Test("Swift shim passes through non-build commands and directories without Package.swift")
    func swiftShimPassthrough() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        let realSwift = binDir.appendingPathComponent("swift")
        try makeExecutableFile(at: realSwift)

        let emptyDir = tempDir.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

        let pkgDir = tempDir.appendingPathComponent("pkg")
        try createSwiftPackage(at: pkgDir)

        let executor = MockProcessExecutor { _ in 0 }
        let dispatcher = ShimDispatcher(
            store: GlobalStore(rootURL: tempDir.appendingPathComponent("store")),
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftSupported: true),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        let versionOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["--version"],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(versionOutcome.didHydrate == false)
        #expect(versionOutcome.didHarvest == false)
        #expect(versionOutcome.injectedCompilationCache == false)
        #expect(executor.requests.last?.canReplaceProcess == true)

        let noManifestOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["build"],
            workingDirectory: emptyDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(noManifestOutcome.didHydrate == false)
        #expect(noManifestOutcome.didHarvest == false)
        #expect(noManifestOutcome.injectedCompilationCache == false)
        #expect(executor.requests.last?.canReplaceProcess == true)
    }

    @Test("Swift shim intercepts swift build/run/package resolve, injects SE-0547 flags, and harvests")
    func swiftShimInterceptsAndInjectsBuildCache() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        try makeExecutableFile(at: binDir.appendingPathComponent("swift"))

        let store = GlobalStore(rootURL: tempDir.appendingPathComponent("store"))
        try seedCheckoutAndPopulateStore(store: store, tempDir: tempDir)

        let pkgDir = tempDir.appendingPathComponent("swift-pkg")
        try createSwiftPackage(at: pkgDir)
        let dotBuildDir = pkgDir.appendingPathComponent(".build")
        let expectedCachePath = fakeHome.appendingPathComponent(".spmx/compilation-cache").path

        let executor = MockProcessExecutor { _ in
            let hydratedFile = dotBuildDir.appendingPathComponent("checkouts/swift-log/Package.swift")
            #expect(FileManager.default.fileExists(atPath: hydratedFile.path))

            try sampleWorkspaceStateJSON().write(
                to: dotBuildDir.appendingPathComponent("workspace-state.json"),
                atomically: true,
                encoding: .utf8
            )
            return 0
        }

        let dispatcher = ShimDispatcher(
            store: store,
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftCapability: .se0547),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        // 1. `swift build` injects `--enable-build-caching --build-cache-path <cas>`, hydrates, and harvests
        let buildOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["build", "-c", "release"],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(buildOutcome.didHydrate == true)
        #expect(buildOutcome.didHarvest == true)
        #expect(buildOutcome.injectedCompilationCache == true)
        #expect(buildOutcome.forwardedArguments == [
            "build",
            "--enable-build-caching",
            "--build-cache-path", expectedCachePath,
            "-c", "release"
        ])

        // 2. `swift test` injects `--enable-build-caching --build-cache-path <cas>`
        let testOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["test"],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(testOutcome.injectedCompilationCache == true)
        #expect(testOutcome.forwardedArguments == [
            "test",
            "--enable-build-caching",
            "--build-cache-path", expectedCachePath
        ])

        // 3. `swift run SampleApp --help` inserts SE-0547 flags before target name & doesn't mistake `--help` for swift help
        let runOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["run", "SampleApp", "--help"],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(runOutcome.didHydrate == true)
        #expect(runOutcome.injectedCompilationCache == true)
        #expect(runOutcome.forwardedArguments == [
            "run",
            "--enable-build-caching",
            "--build-cache-path", expectedCachePath,
            "SampleApp", "--help"
        ])

        // 4. `swift package resolve` hydrates/harvests without injecting build-cache flags
        let resolveOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["package", "resolve"],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(resolveOutcome.didHydrate == true)
        #expect(resolveOutcome.didHarvest == true)
        #expect(resolveOutcome.injectedCompilationCache == false)
        #expect(resolveOutcome.forwardedArguments == ["package", "resolve"])

        // 5. Explicit `--build-cache-path` suppresses duplicate path injection while keeping `--enable-build-caching`
        let customCAS = tempDir.appendingPathComponent("custom-cas").path
        let explicitPathOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["build", "--build-cache-path", customCAS],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(explicitPathOutcome.injectedCompilationCache == true)
        #expect(explicitPathOutcome.forwardedArguments == [
            "build", "--enable-build-caching", "--build-cache-path", customCAS
        ])

        // 6. `SPMX_COMPILATION_CACHE_SIZE_LIMIT` forwards `--build-cache-size-limit`
        let sizedOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["build"],
            workingDirectory: pkgDir.path,
            environment: [
                "PATH": binDir.path,
                CompilationCacheConfig.sizeLimitEnvironmentKey: "15G"
            ]
        )
        #expect(sizedOutcome.injectedCompilationCache == true)
        #expect(sizedOutcome.forwardedArguments == [
            "build",
            "--enable-build-caching",
            "--build-cache-path", expectedCachePath,
            "--build-cache-size-limit", "15G"
        ])

        // 7. `SPMX_NO_COMPILE_CACHE=1` passes `--disable-build-caching` on SE-0547
        let noCacheOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["test"],
            workingDirectory: pkgDir.path,
            environment: [
                "PATH": binDir.path,
                CompilationCacheConfig.disableEnvironmentKey: "1"
            ]
        )
        #expect(noCacheOutcome.injectedCompilationCache == false)
        #expect(noCacheOutcome.forwardedArguments == ["test", "--disable-build-caching"])

        // 8. Explicit `--disable-build-caching` passes through untouched
        let explicitDisableOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["build", "--disable-build-caching"],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(explicitDisableOutcome.injectedCompilationCache == false)
        #expect(explicitDisableOutcome.forwardedArguments == ["build", "--disable-build-caching"])

        // 9. Unlinked project bypasses hydration/harvest and injects `--disable-build-caching` on SE-0547
        _ = try store.excludeProject(at: pkgDir.path)
        let unlinkedOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["build"],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(unlinkedOutcome.bypassed == true)
        #expect(unlinkedOutcome.didHydrate == false)
        #expect(unlinkedOutcome.didHarvest == false)
        #expect(unlinkedOutcome.injectedCompilationCache == false)
        #expect(unlinkedOutcome.forwardedArguments == ["build", "--disable-build-caching"])
    }

    @Test("SwiftShimParser handles SE-0547 flags without confusing positional arguments")
    func swiftShimParserSE0547Flags() {
        let withPathValue = SwiftShimParser.parse(arguments: [
            "--build-cache-path", "/tmp/my-cas",
            "build",
            "--enable-build-caching"
        ])
        #expect(withPathValue.subcommand == .build)
        #expect(withPathValue.subcommandArgumentIndex == 2)
        #expect(withPathValue.hasExplicitBuildCachePath == true)
        #expect(withPathValue.hasExplicitBuildCacheFlag == true)
        #expect(withPathValue.hasExplicitBuildCacheDisableFlag == false)

        let withEqualsAndSize = SwiftShimParser.parse(arguments: [
            "run",
            "--build-cache-path=/tmp/eq-cas",
            "--build-cache-size-limit", "10G",
            "--disable-build-caching",
            "MyTarget",
            "--help"
        ])
        #expect(withEqualsAndSize.subcommand == .run)
        #expect(withEqualsAndSize.subcommandArgumentIndex == 0)
        #expect(withEqualsAndSize.hasExplicitBuildCachePath == true)
        #expect(withEqualsAndSize.hasExplicitBuildCacheSizeLimit == true)
        #expect(withEqualsAndSize.hasExplicitBuildCacheFlag == true)
        #expect(withEqualsAndSize.hasExplicitBuildCacheDisableFlag == true)
        #expect(withEqualsAndSize.hasHelpOrVersionFlag == false)
    }

    @Test("Swift shim on Swift < 6.5 (unsupported) injects no build-cache flags")
    func swiftShimUnsupportedPreSE0547() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        try makeExecutableFile(at: binDir.appendingPathComponent("swift"))

        let store = GlobalStore(rootURL: tempDir.appendingPathComponent("store"))
        let pkgDir = tempDir.appendingPathComponent("swift-pkg")
        try createSwiftPackage(at: pkgDir)

        let executor = MockProcessExecutor { _ in 0 }
        let dispatcher = ShimDispatcher(
            store: store,
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftCapability: .unsupported),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )

        let outcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["build", "-c", "debug"],
            workingDirectory: pkgDir.path,
            environment: ["PATH": binDir.path]
        )
        #expect(outcome.injectedCompilationCache == false)
        #expect(outcome.forwardedArguments == ["build", "-c", "debug"])

        let disabledEnvOutcome = try dispatcher.dispatch(
            argv0: "swift",
            arguments: ["build"],
            workingDirectory: pkgDir.path,
            environment: [
                "PATH": binDir.path,
                CompilationCacheConfig.disableEnvironmentKey: "1"
            ]
        )
        #expect(disabledEnvOutcome.injectedCompilationCache == false)
        #expect(disabledEnvOutcome.forwardedArguments == ["build"])
    }

    @Test("DefaultCompilationCacheProbe caches probe results on disk, invalidates on binary change, and falls back silently")
    func compilationCacheProbeDiskCachingAndInvalidation() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let swiftBin = tempDir.appendingPathComponent("bin/swift")
        let xcodeBin = tempDir.appendingPathComponent("bin/xcodebuild")
        try makeExecutableFile(at: swiftBin, contents: "#!/bin/sh\necho swift-6.5\n")
        try makeExecutableFile(at: xcodeBin, contents: "#!/bin/sh\necho xcode-16\n")

        let cacheFile = tempDir.appendingPathComponent(".spmx/probe-cache.json")

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            private var se0547 = true

            func nextCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }

            func setSE0547(_ enabled: Bool) {
                lock.lock()
                se0547 = enabled
                lock.unlock()
            }

            var isSE0547: Bool {
                lock.lock()
                defer { lock.unlock() }
                return se0547
            }

            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let counter = Counter()
        let probe = DefaultCompilationCacheProbe(cacheFileURL: cacheFile) { executable, args, _ in
            _ = counter.nextCount()
            if executable == xcodeBin.path && args == ["-version"] {
                return CommandResult(exitCode: 0, stdout: "Xcode 16.2\nBuild version 16C5032a\n")
            }
            if executable == swiftBin.path && args == ["--version"] {
                return CommandResult(exitCode: 0, stdout: "Apple Swift version 6.5 (swiftlang-6.5.0)\n")
            }
            if executable == swiftBin.path && args == ["build", "--help"] {
                let flag = counter.isSE0547 ? "--enable-build-caching" : "--package-path"
                return CommandResult(exitCode: 0, stdout: "OPTIONS:\n  \(flag)\n")
            }
            return CommandResult(exitCode: 1, stdout: "")
        }

        // 1. Cold probes invoke runner (2 calls for swift, 1 for xcodebuild)
        #expect(probe.swiftBuildCacheCapability(swiftPath: swiftBin.path, environment: [:]) == .se0547)
        #expect(probe.isXcodeCompilationCacheSupported(xcodebuildPath: xcodeBin.path, environment: [:]) == true)
        #expect(counter.count == 3)
        #expect(FileManager.default.fileExists(atPath: cacheFile.path))

        // 2. Warm probes hit disk cache without invoking runner
        #expect(probe.swiftBuildCacheCapability(swiftPath: swiftBin.path, environment: [:]) == .se0547)
        #expect(probe.isXcodeCompilationCacheSupported(xcodebuildPath: xcodeBin.path, environment: [:]) == true)
        #expect(counter.count == 3)

        // 3. Modifying the executable invalidates the probe cache
        counter.setSE0547(false)
        try makeExecutableFile(at: swiftBin, contents: "#!/bin/sh\necho upgraded-swift-6.4-without-cache\n")
        #expect(probe.swiftBuildCacheCapability(swiftPath: swiftBin.path, environment: [:]) == .unsupported)
        #expect(counter.count == 5)

        // 4. Corrupted probe cache falls back silently to live probe
        try Data("not-valid-json".utf8).write(to: cacheFile)
        counter.setSE0547(true)
        #expect(probe.swiftBuildCacheCapability(swiftPath: swiftBin.path, environment: [:]) == .se0547)
        #expect(counter.count == 7)
    }

    @Test("CompilationCacheMetricsCollector summarizes CAS remarks and filters them in summary mode")
    func compilationCacheMetricsCollectorAndSummaryMode() throws {
        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            var stdout = Data()
            var stderr = Data()
            func appendStdout(_ d: Data) { lock.lock(); stdout.append(d); lock.unlock() }
            func appendStderr(_ d: Data) { lock.lock(); stderr.append(d); lock.unlock() }
        }

        let summaryBox = DataBox()
        let summaryCollector = CompilationCacheMetricsCollector(
            mode: .summary,
            stdoutWriter: { summaryBox.appendStdout($0) },
            stderrWriter: { summaryBox.appendStderr($0) }
        )
        summaryCollector.consumeStdout(Data("/path/A.swift:1:1: note: cache found for key 0x1\nwarning: keep this warning\n".utf8))
        summaryCollector.consumeStderr(Data("note: replay cache hit\nnote: using CAS output cached\nnote: cache miss for key 0x2\n".utf8))
        let summary = summaryCollector.finish()

        #expect(summary.keyHits == 1)
        #expect(summary.replayHits == 1)
        #expect(summary.outputCached == 1)
        #expect(summary.totalHits == 3)
        #expect(summary.misses == 1)

        let outText = String(decoding: summaryBox.stdout, as: UTF8.self)
        let errText = String(decoding: summaryBox.stderr, as: UTF8.self)
        #expect(outText == "warning: keep this warning\n")
        #expect(!errText.contains("note: replay cache hit"))
        #expect(errText.contains("note: spmx CompilationCacheMetrics: 3 hits (1 key, 1 replay, 1 CAS output), 1 misses"))

        // Remarks mode keeps raw CAS notes AND appends summary line.
        let remarksBox = DataBox()
        let remarksCollector = CompilationCacheMetricsCollector(
            mode: .remarks,
            stdoutWriter: { remarksBox.appendStdout($0) },
            stderrWriter: { remarksBox.appendStderr($0) }
        )
        remarksCollector.consumeStdout(Data("note: cache found for key 0xabc\n".utf8))
        _ = remarksCollector.finish()
        #expect(String(decoding: remarksBox.stdout, as: UTF8.self) == "note: cache found for key 0xabc\n")
        #expect(String(decoding: remarksBox.stderr, as: UTF8.self).contains("note: spmx CompilationCacheMetrics: 1 hits"))

        // Config + Flutter implicit xcodebuild parsing + dispatcher propagation.
        let summaryConfig = CompilationCacheConfig.resolve(environment: [CompilationCacheConfig.metricsEnvironmentKey: "summary"])
        #expect(summaryConfig.metricsMode == .summary)
        #expect(summaryConfig.emitDiagnosticRemarks == true)
        #expect(summaryConfig.xcodebuildArguments.contains("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES"))

        let flutterXcodeArgs = [
            "-clonedSourcePackagesDirPath", "/tmp/build/ios/swift_packages",
            "-skipPackagePluginValidation",
            "-skipPackageSignatureValidation",
            "-configuration", "Release-Alpha",
            "-quiet",
            "-workspace", "/tmp/ios/Runner.xcworkspace",
            "-scheme", "Alpha",
            "BUILD_DIR=/tmp/build/ios",
            "-sdk", "iphoneos",
            "-destination", "generic/platform=iOS",
            "-arch", "arm64",
            "-resultBundlePath", "/tmp/temporary_result_bundle.xcresult",
            "-resultBundleVersion", "3",
            "CODE_SIGNING_ALLOWED=NO"
        ]
        let parsed = XcodebuildShimParser.parse(arguments: flutterXcodeArgs)
        #expect(parsed.actions.isEmpty)
        #expect(parsed.isImplicitBuild == true)
        #expect(parsed.shouldInjectCompilationCache == true)
        #expect(parsed.clonedSourcePackagesDirPath == "/tmp/build/ios/swift_packages")

        // Verify Xcode 27.2 capitalized & lowercase diagnostic remarks are both counted, while warnings/errors stay untouched.
        let xcode27Box = DataBox()
        let xcode27Collector = CompilationCacheMetricsCollector(
            mode: .summary,
            stdoutWriter: { xcode27Box.appendStdout($0) },
            stderrWriter: { xcode27Box.appendStderr($0) }
        )
        let xcode27Sample = [
            "Local cache found for key 0x111",
            "Replay cache hit",
            "Using CAS output cached",
            "Local cache miss for key 0x222",
            "Replay cache miss",
            "note: cache miss",
            "warning: file cache miss reference kept"
        ].joined(separator: "\n") + "\n"
        xcode27Collector.consumeStdout(Data(xcode27Sample.utf8))
        let xcode27Summary = xcode27Collector.finish()
        #expect(xcode27Summary.keyHits == 1)
        #expect(xcode27Summary.replayHits == 1)
        #expect(xcode27Summary.outputCached == 1)
        #expect(xcode27Summary.totalHits == 3)
        #expect(xcode27Summary.misses == 3)
        #expect(String(decoding: xcode27Box.stdout, as: UTF8.self) == "warning: file cache miss reference kept\n")
        #expect(String(decoding: xcode27Box.stderr, as: UTF8.self).contains("note: spmx CompilationCacheMetrics: 3 hits (1 key, 1 replay, 1 CAS output), 3 misses"))

        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fakeHome = tempDir.appendingPathComponent("home")
        let binDir = tempDir.appendingPathComponent("bin")
        try makeExecutableFile(at: binDir.appendingPathComponent("xcodebuild"))
        let projectDir = tempDir.appendingPathComponent("xcode-app")
        let workspaceURL = try createXcodeProject(at: projectDir)

        let executor = MockProcessExecutor { _ in 0 }
        let dispatcher = ShimDispatcher(
            store: GlobalStore(rootURL: tempDir.appendingPathComponent("store")),
            executableLocator: ExecutableLocator(homeDirectory: fakeHome),
            processExecutor: executor,
            cacheProbe: MockCacheProbe(xcodeSupported: true, swiftSupported: true),
            toolchainProvider: { sampleToolchain() },
            flutterCommandRunner: MockFlutterCommandRunner(),
            homeDirectory: fakeHome
        )
        let dispatchOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: ["-workspace", workspaceURL.path, "-scheme", "SampleApp", "build"],
            workingDirectory: projectDir.path,
            environment: [
                "PATH": binDir.path,
                CompilationCacheConfig.metricsEnvironmentKey: "summary"
            ]
        )
        #expect(dispatchOutcome.injectedCompilationCache == true)
        #expect(executor.requests.last?.metricsMode == .summary)
        #expect(executor.requests.last?.canReplaceProcess == false)

        // Regression test: Flutter's exact implicit xcodebuild flags including `-resultBundleVersion 3` must inject CAS.
        let flutterDispatchOutcome = try dispatcher.dispatch(
            argv0: "xcodebuild",
            arguments: [
                "-clonedSourcePackagesDirPath", tempDir.appendingPathComponent("swift_packages").path,
                "-configuration", "Release-Alpha",
                "-quiet",
                "-workspace", workspaceURL.path,
                "-scheme", "Alpha",
                "-resultBundlePath", tempDir.appendingPathComponent("bundle.xcresult").path,
                "-resultBundleVersion", "3",
                "CODE_SIGNING_ALLOWED=NO"
            ],
            workingDirectory: projectDir.path,
            environment: [
                "PATH": binDir.path,
                ExecutableLocator.flutterShimActiveEnvironmentKey: "1"
            ]
        )
        #expect(flutterDispatchOutcome.injectedCompilationCache == true)
        #expect(flutterDispatchOutcome.didHydrate == false)
        #expect(flutterDispatchOutcome.forwardedArguments.contains("COMPILATION_CACHE_ENABLE_CACHING=YES"))
    }
}
