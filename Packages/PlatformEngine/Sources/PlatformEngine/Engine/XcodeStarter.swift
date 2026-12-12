import Foundation
import PlatformKit

/// A new SwiftUI app for a repository with nothing to check yet: an Xcode project (macOS, iOS, or one target for
/// both), a test target with one Swift Testing test, and a shared scheme that runs it, so `CommandDetector` finds a
/// build and a test check at once and the first plan has something to verify against. Folders Xcode keeps in sync
/// with the disk (`PBXFileSystemSynchronizedRootGroup`), so a file an agent adds to `<Name>/` is part of the app
/// without touching the project file.
public enum XcodeStarter {
    /// The app's name from a folder's: letters and digits, each word capitalised ("habit-tracker" → "HabitTracker").
    public static func appName(from folder: String) -> String {
        let words = folder.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
        var name = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        if name.first?.isNumber ?? true { name = "App" + name }
        return String(name.prefix(40))
    }

    /// Files to write, by path inside the repository.
    public static func files(name: String, platforms: Set<XcodeProject.Platform>) -> [String: String] {
        let both = platforms.count > 1
        let mac = platforms.contains(.macOS)
        let tests = name + "Tests"
        var files: [String: String] = [
            "\(name).xcodeproj/project.pbxproj": project(name: name, platforms: platforms),
            "\(name).xcodeproj/xcshareddata/xcschemes/\(name).xcscheme": scheme(name: name),
            "\(name)/\(name)App.swift": """
                import SwiftUI

                @main
                struct \(name)App: App {
                    var body: some Scene {
                        WindowGroup {
                            ContentView()
                        }
                    }
                }

                """,
            "\(name)/ContentView.swift": """
                import SwiftUI

                struct ContentView: View {
                    var body: some View {
                        VStack(spacing: 12) {
                            Image(systemName: "sparkles")
                                .imageScale(.large)
                                .foregroundStyle(.tint)
                            Text("\(name)")
                                .font(.title2.weight(.semibold))
                        }
                        .padding()\(mac ? (both ? "\n            #if os(macOS)\n            .frame(minWidth: 480, minHeight: 320)\n            #endif" : "\n            .frame(minWidth: 480, minHeight: 320)") : "")
                    }
                }

                #Preview {
                    ContentView()
                }

                """,
            "\(name)/Assets.xcassets/Contents.json": assetsInfo,
            "\(name)/Assets.xcassets/AccentColor.colorset/Contents.json": """
                {
                  "colors" : [
                    {
                      "idiom" : "universal"
                    }
                  ],
                  "info" : {
                    "author" : "xcode",
                    "version" : 1
                  }
                }

                """,
            "\(name)/Assets.xcassets/AppIcon.appiconset/Contents.json": appIcon(platforms),
            "\(tests)/\(tests).swift": """
                import Testing
                @testable import \(name)

                @MainActor
                struct \(tests) {
                    @Test func contentViewBuilds() {
                        _ = ContentView().body
                    }
                }

                """,
            ".gitignore": "xcuserdata/\n*.xcuserstate\nDerivedData/\n.build/\nbuild/\n.DS_Store\n",
        ]
        let what = both ? "A SwiftUI app for macOS and iOS" : mac ? "A SwiftUI app for macOS" : "A SwiftUI app for iOS"
        files["README.md"] = "# \(name)\n\n\(what). Open `\(name).xcodeproj` in Xcode.\n"
        return files
    }

    /// Writes the starter into a repository and returns the paths it wrote. Never replaces a file: a README that is
    /// already there stays, a `.gitignore` only gains the lines it lacks, and any other file in the way stops it
    /// before anything is written.
    @discardableResult
    public static func write(root: URL, name: String, platforms: Set<XcodeProject.Platform>) throws -> [String] {
        let fm = FileManager.default
        let all = files(name: name, platforms: platforms)
        let keep: Set<String> = ["README.md", ".gitignore"]
        if let clash = all.keys.sorted().first(where: { !keep.contains($0) && fm.fileExists(atPath: root.appendingPathComponent($0).path) })
            ?? (fm.fileExists(atPath: root.appendingPathComponent(name).path) ? name : nil) {
            throw EngineError("\(clash) is already in the repository, so Platform didn't start a new app there.")
        }
        var written: [String] = []
        for (path, text) in all.sorted(by: { $0.key < $1.key }) {
            let url = root.appendingPathComponent(path)
            var content = text
            if fm.fileExists(atPath: url.path) {
                guard path == ".gitignore", let existing = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let have = Set(existing.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
                let missing = text.split(separator: "\n").map(String.init).filter { !have.contains($0) }
                guard !missing.isEmpty else { continue }
                content = existing + (existing.hasSuffix("\n") || existing.isEmpty ? "" : "\n") + missing.joined(separator: "\n") + "\n"
            }
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url, options: .atomic)
            written.append(path)
        }
        return written
    }

    static let assetsInfo = """
        {
          "info" : {
            "author" : "xcode",
            "version" : 1
          }
        }

        """

    static func appIcon(_ platforms: Set<XcodeProject.Platform>) -> String {
        var images: [String] = []
        if platforms.contains(.iOS) {
            images.append(#"    {\#n      "idiom" : "universal",\#n      "platform" : "ios",\#n      "size" : "1024x1024"\#n    }"#)
        }
        if platforms.contains(.macOS) {
            for size in [16, 32, 128, 256, 512] {
                for scale in [1, 2] {
                    images.append(#"    {\#n      "idiom" : "mac",\#n      "scale" : "\#(scale)x",\#n      "size" : "\#(size)x\#(size)"\#n    }"#)
                }
            }
        }
        return "{\n  \"images\" : [\n" + images.joined(separator: ",\n") + "\n  ],\n  \"info\" : {\n    \"author\" : \"xcode\",\n    \"version\" : 1\n  }\n}\n"
    }

    // MARK: - The project

    /// Object IDs: fixed, so the same starter is the same file.
    private enum ID: String {
        case project = "5A0000000000000000000001", main = "5A0000000000000000000002", products = "5A0000000000000000000003"
        case app = "5A0000000000000000000010", appProduct = "5A0000000000000000000011", appGroup = "5A0000000000000000000012"
        case appSources = "5A0000000000000000000013", appFrameworks = "5A0000000000000000000014", appResources = "5A0000000000000000000015"
        case appList = "5A0000000000000000000016", appDebug = "5A0000000000000000000017", appRelease = "5A0000000000000000000018"
        case tests = "5A0000000000000000000020", testsProduct = "5A0000000000000000000021", testsGroup = "5A0000000000000000000022"
        case testsSources = "5A0000000000000000000023", testsFrameworks = "5A0000000000000000000024", testsResources = "5A0000000000000000000025"
        case testsList = "5A0000000000000000000026", testsDebug = "5A0000000000000000000027", testsRelease = "5A0000000000000000000028"
        case proxy = "5A0000000000000000000029", dependency = "5A000000000000000000002A"
        case projectList = "5A0000000000000000000030", projectDebug = "5A0000000000000000000031", projectRelease = "5A0000000000000000000032"
    }

    static let macOSTarget = "15.0", iOSTarget = "18.0"

    static func settings(_ values: [(String, String)]) -> String {
        values.sorted { $0.0 < $1.0 }.map { key, value in
            let needsQuotes = key.contains("[") || value.isEmpty || value.contains(where: { " $()\",=-+/@*".contains($0) }) && !value.hasPrefix("(")
            return "\t\t\t\t\(key.contains("[") ? "\"\(key)\"" : key) = \(needsQuotes ? "\"" + value.replacingOccurrences(of: "\"", with: "\\\"") + "\"" : value);"
        }.joined(separator: "\n")
    }

    static func project(name: String, platforms: Set<XcodeProject.Platform>) -> String {
        let mac = platforms.contains(.macOS), ios = platforms.contains(.iOS), both = mac && ios
        let identifier = "com.example." + name
        func list(_ items: [String]) -> String { "(\n" + items.map { "\t\t\t\t\t\($0)," }.joined(separator: "\n") + "\n\t\t\t\t)" }

        var platform: [(String, String)] = []
        if both {
            platform += [("SDKROOT", "auto"), ("SUPPORTED_PLATFORMS", "iphoneos iphonesimulator macosx"),
                         ("SUPPORTS_MACCATALYST", "NO"), ("TARGETED_DEVICE_FAMILY", "1,2")]
        } else {
            platform += [("SDKROOT", mac ? "macosx" : "iphoneos")]
            if ios { platform += [("TARGETED_DEVICE_FAMILY", "1,2")] }
        }
        if mac { platform.append(("MACOSX_DEPLOYMENT_TARGET", macOSTarget)) }
        if ios { platform.append(("IPHONEOS_DEPLOYMENT_TARGET", iOSTarget)) }

        let shared: [(String, String)] = [
            ("ALWAYS_SEARCH_USER_PATHS", "NO"), ("CLANG_ENABLE_MODULES", "YES"), ("CLANG_ENABLE_OBJC_ARC", "YES"),
            ("ENABLE_STRICT_OBJC_MSGSEND", "YES"), ("ENABLE_USER_SCRIPT_SANDBOXING", "YES"), ("GCC_C_LANGUAGE_STANDARD", "gnu17"),
            ("LOCALIZATION_PREFERS_STRING_CATALOGS", "YES"), ("SWIFT_EMIT_LOC_STRINGS", "YES"),
        ] + platform
        let projectDebug = shared + [
            ("COPY_PHASE_STRIP", "NO"), ("DEBUG_INFORMATION_FORMAT", "dwarf"), ("ENABLE_TESTABILITY", "YES"),
            ("GCC_OPTIMIZATION_LEVEL", "0"), ("ONLY_ACTIVE_ARCH", "YES"), ("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "DEBUG $(inherited)"),
            ("SWIFT_OPTIMIZATION_LEVEL", "-Onone"),
        ]
        let projectRelease = shared + [
            ("COPY_PHASE_STRIP", "NO"), ("DEBUG_INFORMATION_FORMAT", "dwarf-with-dsym"), ("ENABLE_NS_ASSERTIONS", "NO"),
            ("SWIFT_COMPILATION_MODE", "wholemodule"),
        ]

        var app: [(String, String)] = [
            ("ASSETCATALOG_COMPILER_APPICON_NAME", "AppIcon"), ("ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME", "AccentColor"),
            ("CODE_SIGN_STYLE", "Automatic"), ("CURRENT_PROJECT_VERSION", "1"), ("ENABLE_PREVIEWS", "YES"),
            ("GENERATE_INFOPLIST_FILE", "YES"), ("MARKETING_VERSION", "1.0"), ("PRODUCT_BUNDLE_IDENTIFIER", identifier),
            ("PRODUCT_NAME", "$(TARGET_NAME)"), ("SWIFT_APPROACHABLE_CONCURRENCY", "YES"), ("SWIFT_DEFAULT_ACTOR_ISOLATION", "MainActor"),
            ("SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY", "YES"), ("SWIFT_VERSION", "5.0"),
        ]
        let iosKeys: [(String, String)] = [
            ("INFOPLIST_KEY_UIApplicationSceneManifest_Generation", "YES"), ("INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents", "YES"),
            ("INFOPLIST_KEY_UILaunchScreen_Generation", "YES"),
            ("INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad", "UIInterfaceOrientationPortrait UIInterfaceOrientationPortraitUpsideDown UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight"),
            ("INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone", "UIInterfaceOrientationPortrait UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight"),
        ]
        if both {
            app += iosKeys.map { ($0.0 + "[sdk=iphoneos*]", $0.1) } + iosKeys.map { ($0.0 + "[sdk=iphonesimulator*]", $0.1) }
            app += [("LD_RUNPATH_SEARCH_PATHS", "@executable_path/Frameworks"), ("LD_RUNPATH_SEARCH_PATHS[sdk=macosx*]", "@executable_path/../Frameworks"),
                    ("ENABLE_APP_SANDBOX", "YES"), ("ENABLE_HARDENED_RUNTIME", "YES"), ("ENABLE_USER_SELECTED_FILES", "readonly")]
        } else if ios {
            app += iosKeys + [("LD_RUNPATH_SEARCH_PATHS", "@executable_path/Frameworks")]
        } else {
            app += [("COMBINE_HIDPI_IMAGES", "YES"), ("ENABLE_APP_SANDBOX", "YES"), ("ENABLE_HARDENED_RUNTIME", "YES"),
                    ("ENABLE_USER_SELECTED_FILES", "readonly"), ("LD_RUNPATH_SEARCH_PATHS", "@executable_path/../Frameworks")]
        }

        let iosHost = "$(BUILT_PRODUCTS_DIR)/\(name).app/\(name)", macHost = "$(BUILT_PRODUCTS_DIR)/\(name).app/Contents/MacOS/\(name)"
        var tests: [(String, String)] = [
            ("BUNDLE_LOADER", "$(TEST_HOST)"), ("CODE_SIGN_STYLE", "Automatic"), ("CURRENT_PROJECT_VERSION", "1"),
            ("GENERATE_INFOPLIST_FILE", "YES"), ("MARKETING_VERSION", "1.0"), ("PRODUCT_BUNDLE_IDENTIFIER", identifier + "Tests"),
            ("PRODUCT_NAME", "$(TARGET_NAME)"), ("SWIFT_APPROACHABLE_CONCURRENCY", "YES"), ("SWIFT_EMIT_LOC_STRINGS", "NO"),
            ("SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY", "YES"), ("SWIFT_VERSION", "5.0"),
        ]
        tests += both ? [("TEST_HOST", iosHost), ("TEST_HOST[sdk=macosx*]", macHost)] : [("TEST_HOST", mac ? macHost : iosHost)]

        func configuration(_ id: ID, _ name: String, _ values: [(String, String)]) -> String {
            """
            \t\t\(id.rawValue) /* \(name) */ = {
            \t\t\tisa = XCBuildConfiguration;
            \t\t\tbuildSettings = {
            \(settings(values))
            \t\t\t};
            \t\t\tname = \(name);
            \t\t};
            """
        }
        func phase(_ id: ID, _ isa: String) -> String {
            "\t\t\(id.rawValue) = {\n\t\t\tisa = \(isa);\n\t\t\tbuildActionMask = 2147483647;\n\t\t\tfiles = (\n\t\t\t);\n\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t};"
        }
        func configurationList(_ id: ID, _ what: String, _ debug: ID, _ release: ID) -> String {
            """
            \t\t\(id.rawValue) /* Build configuration list for \(what) */ = {
            \t\t\tisa = XCConfigurationList;
            \t\t\tbuildConfigurations = \(list([debug.rawValue + " /* Debug */", release.rawValue + " /* Release */"]));
            \t\t\tdefaultConfigurationIsVisible = 0;
            \t\t\tdefaultConfigurationName = Release;
            \t\t};
            """
        }
        func target(_ id: ID, _ targetName: String, list listID: ID, phases: [ID], dependencies: [ID], group: ID, product: ID, type: String) -> String {
            """
            \t\t\(id.rawValue) /* \(targetName) */ = {
            \t\t\tisa = PBXNativeTarget;
            \t\t\tbuildConfigurationList = \(listID.rawValue);
            \t\t\tbuildPhases = \(list(phases.map(\.rawValue)));
            \t\t\tbuildRules = (
            \t\t\t);
            \t\t\tdependencies = \(dependencies.isEmpty ? "(\n\t\t\t)" : list(dependencies.map(\.rawValue)));
            \t\t\tfileSystemSynchronizedGroups = \(list([group.rawValue + " /* \(targetName) */"]));
            \t\t\tname = \(targetName);
            \t\t\tpackageProductDependencies = (
            \t\t\t);
            \t\t\tproductName = \(targetName);
            \t\t\tproductReference = \(product.rawValue);
            \t\t\tproductType = "\(type)";
            \t\t};
            """
        }
        let testsName = name + "Tests"
        return """
        // !$*UTF8*$!
        {
        \tarchiveVersion = 1;
        \tclasses = {
        \t};
        \tobjectVersion = 77;
        \tobjects = {

        /* Begin PBXContainerItemProxy section */
        \t\t\(ID.proxy.rawValue) /* PBXContainerItemProxy */ = {
        \t\t\tisa = PBXContainerItemProxy;
        \t\t\tcontainerPortal = \(ID.project.rawValue) /* Project object */;
        \t\t\tproxyType = 1;
        \t\t\tremoteGlobalIDString = \(ID.app.rawValue);
        \t\t\tremoteInfo = \(name);
        \t\t};
        /* End PBXContainerItemProxy section */

        /* Begin PBXFileReference section */
        \t\t\(ID.appProduct.rawValue) /* \(name).app */ = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = \(name).app; sourceTree = BUILT_PRODUCTS_DIR; };
        \t\t\(ID.testsProduct.rawValue) /* \(testsName).xctest */ = {isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = \(testsName).xctest; sourceTree = BUILT_PRODUCTS_DIR; };
        /* End PBXFileReference section */

        /* Begin PBXFileSystemSynchronizedRootGroup section */
        \t\t\(ID.appGroup.rawValue) /* \(name) */ = {isa = PBXFileSystemSynchronizedRootGroup; path = \(name); sourceTree = "<group>"; };
        \t\t\(ID.testsGroup.rawValue) /* \(testsName) */ = {isa = PBXFileSystemSynchronizedRootGroup; path = \(testsName); sourceTree = "<group>"; };
        /* End PBXFileSystemSynchronizedRootGroup section */

        /* Begin PBXFrameworksBuildPhase section */
        \(phase(.appFrameworks, "PBXFrameworksBuildPhase"))
        \(phase(.testsFrameworks, "PBXFrameworksBuildPhase"))
        /* End PBXFrameworksBuildPhase section */

        /* Begin PBXGroup section */
        \t\t\(ID.main.rawValue) = {
        \t\t\tisa = PBXGroup;
        \t\t\tchildren = \(list([ID.appGroup.rawValue, ID.testsGroup.rawValue, ID.products.rawValue]));
        \t\t\tsourceTree = "<group>";
        \t\t};
        \t\t\(ID.products.rawValue) /* Products */ = {
        \t\t\tisa = PBXGroup;
        \t\t\tchildren = \(list([ID.appProduct.rawValue, ID.testsProduct.rawValue]));
        \t\t\tname = Products;
        \t\t\tsourceTree = "<group>";
        \t\t};
        /* End PBXGroup section */

        /* Begin PBXNativeTarget section */
        \(target(.app, name, list: .appList, phases: [.appSources, .appFrameworks, .appResources], dependencies: [], group: .appGroup,
                 product: .appProduct, type: "com.apple.product-type.application"))
        \(target(.tests, testsName, list: .testsList, phases: [.testsSources, .testsFrameworks, .testsResources], dependencies: [.dependency],
                 group: .testsGroup, product: .testsProduct, type: "com.apple.product-type.bundle.unit-test"))
        /* End PBXNativeTarget section */

        /* Begin PBXProject section */
        \t\t\(ID.project.rawValue) /* Project object */ = {
        \t\t\tisa = PBXProject;
        \t\t\tattributes = {
        \t\t\t\tBuildIndependentTargetsInParallel = 1;
        \t\t\t\tLastSwiftUpdateCheck = 2600;
        \t\t\t\tLastUpgradeCheck = 2600;
        \t\t\t\tTargetAttributes = {
        \t\t\t\t\t\(ID.app.rawValue) = {
        \t\t\t\t\t\tCreatedOnToolsVersion = 26.0;
        \t\t\t\t\t};
        \t\t\t\t\t\(ID.tests.rawValue) = {
        \t\t\t\t\t\tCreatedOnToolsVersion = 26.0;
        \t\t\t\t\t\tTestTargetID = \(ID.app.rawValue);
        \t\t\t\t\t};
        \t\t\t\t};
        \t\t\t};
        \t\t\tbuildConfigurationList = \(ID.projectList.rawValue);
        \t\t\tdevelopmentRegion = en;
        \t\t\thasScannedForEncodings = 0;
        \t\t\tknownRegions = (
        \t\t\t\ten,
        \t\t\t\tBase,
        \t\t\t);
        \t\t\tmainGroup = \(ID.main.rawValue);
        \t\t\tminimizedProjectReferenceProxies = 1;
        \t\t\tpreferredProjectObjectVersion = 77;
        \t\t\tproductRefGroup = \(ID.products.rawValue) /* Products */;
        \t\t\tprojectDirPath = "";
        \t\t\tprojectRoot = "";
        \t\t\ttargets = \(list([ID.app.rawValue + " /* \(name) */", ID.tests.rawValue + " /* \(testsName) */"]));
        \t\t};
        /* End PBXProject section */

        /* Begin PBXResourcesBuildPhase section */
        \(phase(.appResources, "PBXResourcesBuildPhase"))
        \(phase(.testsResources, "PBXResourcesBuildPhase"))
        /* End PBXResourcesBuildPhase section */

        /* Begin PBXSourcesBuildPhase section */
        \(phase(.appSources, "PBXSourcesBuildPhase"))
        \(phase(.testsSources, "PBXSourcesBuildPhase"))
        /* End PBXSourcesBuildPhase section */

        /* Begin PBXTargetDependency section */
        \t\t\(ID.dependency.rawValue) /* PBXTargetDependency */ = {
        \t\t\tisa = PBXTargetDependency;
        \t\t\ttarget = \(ID.app.rawValue) /* \(name) */;
        \t\t\ttargetProxy = \(ID.proxy.rawValue) /* PBXContainerItemProxy */;
        \t\t};
        /* End PBXTargetDependency section */

        /* Begin XCBuildConfiguration section */
        \(configuration(.projectDebug, "Debug", projectDebug))
        \(configuration(.projectRelease, "Release", projectRelease))
        \(configuration(.appDebug, "Debug", app))
        \(configuration(.appRelease, "Release", app))
        \(configuration(.testsDebug, "Debug", tests))
        \(configuration(.testsRelease, "Release", tests))
        /* End XCBuildConfiguration section */

        /* Begin XCConfigurationList section */
        \(configurationList(.projectList, "PBXProject \"\(name)\"", .projectDebug, .projectRelease))
        \(configurationList(.appList, "PBXNativeTarget \"\(name)\"", .appDebug, .appRelease))
        \(configurationList(.testsList, "PBXNativeTarget \"\(testsName)\"", .testsDebug, .testsRelease))
        /* End XCConfigurationList section */
        \t};
        \trootObject = \(ID.project.rawValue) /* Project object */;
        }

        """
    }

    static func scheme(name: String) -> String {
        func reference(_ id: ID, _ product: String, _ blueprint: String, indent: String) -> String {
            """
            \(indent)<BuildableReference
            \(indent)   BuildableIdentifier = "primary"
            \(indent)   BlueprintIdentifier = "\(id.rawValue)"
            \(indent)   BuildableName = "\(product)"
            \(indent)   BlueprintName = "\(blueprint)"
            \(indent)   ReferencedContainer = "container:\(name).xcodeproj">
            \(indent)</BuildableReference>
            """
        }
        let app = reference(.app, name + ".app", name, indent: "            ")
        let runnable = reference(.app, name + ".app", name, indent: "         ")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme
           LastUpgradeVersion = "2600"
           version = "1.7">
           <BuildAction
              parallelizeBuildables = "YES"
              buildImplicitDependencies = "YES"
              buildArchitectures = "Automatic">
              <BuildActionEntries>
                 <BuildActionEntry
                    buildForTesting = "YES"
                    buildForRunning = "YES"
                    buildForProfiling = "YES"
                    buildForArchiving = "YES"
                    buildForAnalyzing = "YES">
        \(app)
                 </BuildActionEntry>
              </BuildActionEntries>
           </BuildAction>
           <TestAction
              buildConfiguration = "Debug"
              selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
              selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
              shouldUseLaunchSchemeArgsEnv = "YES">
              <Testables>
                 <TestableReference
                    skipped = "NO"
                    parallelizable = "YES">
        \(reference(.tests, name + "Tests.xctest", name + "Tests", indent: "            "))
                 </TestableReference>
              </Testables>
           </TestAction>
           <LaunchAction
              buildConfiguration = "Debug"
              selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
              selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
              launchStyle = "0"
              useCustomWorkingDirectory = "NO"
              ignoresPersistentStateOnLaunch = "NO"
              debugDocumentVersioning = "YES"
              debugServiceExtension = "internal"
              allowLocationSimulation = "YES">
              <BuildableProductRunnable
                 runnableDebuggingMode = "0">
        \(runnable)
              </BuildableProductRunnable>
           </LaunchAction>
           <ProfileAction
              buildConfiguration = "Release"
              shouldUseLaunchSchemeArgsEnv = "YES"
              savedToolIdentifier = ""
              useCustomWorkingDirectory = "NO"
              debugDocumentVersioning = "YES">
              <BuildableProductRunnable
                 runnableDebuggingMode = "0">
        \(runnable)
              </BuildableProductRunnable>
           </ProfileAction>
           <AnalyzeAction
              buildConfiguration = "Debug">
           </AnalyzeAction>
           <ArchiveAction
              buildConfiguration = "Release"
              revealArchiveInOrganizer = "YES">
           </ArchiveAction>
        </Scheme>

        """
    }
}
