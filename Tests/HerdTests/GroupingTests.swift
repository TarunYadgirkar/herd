import Foundation
import Testing
@testable import Herd

@Suite struct BundleDetectionTests {
    @Test func findsOutermostBundleForNestedHelpers() {
        let path = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        #expect(AppGrouper.outermostBundle(path) == "/Applications/Google Chrome.app")
    }

    @Test func handlesBareBundlePathAndLooseBinaries() {
        #expect(AppGrouper.outermostBundle("/Applications/Safari.app") == "/Applications/Safari.app")
        #expect(AppGrouper.outermostBundle("/usr/bin/top") == nil)
        #expect(AppGrouper.outermostBundle("") == nil)
    }
}

@Suite struct XcodeToolTests {
    private static let developer = "/Applications/Xcode.app/Contents/Developer"
    private static let python = "\(developer)/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"

    private func process(_ pid: pid_t, responsible: pid_t, path: String, arguments: [String] = []) -> ProcessSample {
        ProcessSample(
            id: "\(pid)", pid: pid, ppid: 1, responsiblePid: responsible, uid: getuid(), name: (path as NSString).lastPathComponent,
            path: path, arguments: arguments, startTime: nil, cpuPercent: 0, memoryBytes: 1, energyWatts: 0, diskReadBps: 0,
            diskWriteBps: 0, netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
        )
    }

    private func groupIDs(_ samples: [ProcessSample]) -> [pid_t: String] {
        let groups = AppGrouper().group(samples, regularAppPids: [])
        return Dictionary(uniqueKeysWithValues: groups.flatMap { group in group.pids.map { ($0, group.id) } })
    }

    @Test func applesPythonIsNotPartOfXcode() {
        #expect(AppGrouper.outermostBundle(Self.python)?.hasSuffix("/Python3.framework/Versions/3.9/Resources/Python.app") == true)
        #expect(groupIDs([process(10, responsible: 10, path: Self.python, arguments: ["python3", "/tmp/job.py"])])[10] == "runtime:Python")
    }

    @Test func developerToolsNobodyClaimsAreNotXcode() {
        let ids = groupIDs([
            process(20, responsible: 20, path: "\(Self.developer)/usr/bin/git"),
            process(21, responsible: 21, path: "\(Self.developer)/Applications/Simulator.app/Contents/MacOS/Simulator"),
            process(22, responsible: 21, path: "\(Self.developer)/usr/bin/git"),
        ])
        #expect(ids[20] == "proc:git")
        #expect(ids[21]?.hasPrefix("bundle:") == true)
        #expect(ids[22] == ids[21])
    }
}

@Suite struct RetitleTests {
    @Test func followsACommandLineThatChanges() throws {
        let grouper = AppGrouper()
        let titles = [["node", "/opt/homebrew/bin/npx"], ["npm", ""], ["npm exec @playwright/mcp@latest", ""]].map { arguments in
            let sample = ProcessSample(
                id: "10", pid: 10, ppid: 1, responsiblePid: 10, uid: getuid(), name: "node", path: "/usr/local/bin/node", arguments: arguments,
                startTime: nil, cpuPercent: 0, memoryBytes: 1, energyWatts: 0, diskReadBps: 0, diskWriteBps: 0, netInBps: 0, netOutBps: 0,
                gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
            )
            return grouper.group([sample], regularAppPids: []).first?.processes.first?.title
        }
        #expect(titles == ["npx", "npm", "@playwright/mcp"])
    }
}

@Suite struct RuntimeDetectionTests {
    @Test func detectsInterpretersByExecutableName() {
        #expect(Runtime.detect(executableName: "python3.12") == .python)
        #expect(Runtime.detect(executableName: "Python") == .python)
        #expect(Runtime.detect(executableName: "node") == .node)
        #expect(Runtime.detect(executableName: "java") == .java)
        #expect(Runtime.detect(executableName: "pythonic-tool") == nil)
        #expect(Runtime.detect(executableName: "Google Chrome") == nil)
    }
}

@Suite struct ScriptLabelTests {
    private let home = NSHomeDirectory()

    @Test func labelsScriptByFileNameAndAbbreviatedFolder() {
        let label = ScriptLabel.make(runtime: .python, arguments: ["python3", "train.py", "--epochs", "3"], workingDirectory: "\(home)/ml")
        #expect(label == ScriptLabel(title: "train.py", location: "~/ml"))
    }

    @Test func resolvesRelativeScriptAgainstWorkingDirectory() {
        let label = ScriptLabel.make(runtime: .python, arguments: ["python3", "scripts/run.py"], workingDirectory: "\(home)/proj")
        #expect(label == ScriptLabel(title: "run.py", location: "~/proj/scripts"))
    }

    @Test func labelsModulesInlineCodeAndRepl() {
        #expect(ScriptLabel.make(runtime: .python, arguments: ["python3", "-m", "http.server"], workingDirectory: nil).title == "-m http.server")
        #expect(ScriptLabel.make(runtime: .node, arguments: ["node", "-e", "1+1"], workingDirectory: nil).title == "inline code")
        #expect(ScriptLabel.make(runtime: .node, arguments: ["node"], workingDirectory: nil).title == "interactive")
    }

    @Test func leavesAScriptsOwnFlagsAlone() {
        let title = { (runtime: Runtime, arguments: [String]) in ScriptLabel.make(runtime: runtime, arguments: arguments, workingDirectory: nil).title }
        #expect(title(.node, ["node", "/x/node_modules/.bin/rollup", "-c", "-w"]) == "rollup")
        #expect(title(.python, ["python3", "/x/bin/celery", "-A", "app", "worker", "-c", "4"]) == "celery")
        #expect(title(.python, ["python3", "train.py", "-c", "config.yaml"]) == "train.py")
        #expect(title(.python, ["python3", "/x/bin/pytest", "-m", "slow"]) == "pytest")
        #expect(title(.ruby, ["ruby", "bin/rails", "server", "-e", "production"]) == "rails")
        #expect(title(.node, ["node", "build.js", "--eval"]) == "build.js")
        #expect(title(.java, ["java", "-cp", "lib/*", "com.example.Main", "-jar", "x.jar"]) == "Main")
        #expect(title(.python, ["python3", "-W", "ignore", "-m", "pytest", "-m", "slow"]) == "-m pytest")
        #expect(title(.node, ["node", "--conditions", "node", "worker.js"]) == "worker.js")
        #expect(title(.python, ["python3", "-u", "-c", "import x", "-m", "y"]) == "inline code")
    }

    @Test func looksPastTheValueOfAnOption() {
        let title = { (runtime: Runtime, arguments: [String]) in ScriptLabel.make(runtime: runtime, arguments: arguments, workingDirectory: nil).title }
        for option in ["--add-opens", "--add-exports", "--add-reads", "--add-modules", "--limit-modules", "--patch-module", "--module-path", "-p", "--class-path"] {
            #expect(title(.java, ["java", option, "java.base/java.lang=ALL-UNNAMED", "-jar", "/opt/app.jar"]) == "app.jar")
        }
        #expect(title(.java, ["java", "--module-path", "mods", "-m", "com.app/com.app.Main"]) == "-m com.app/com.app.Main")
        for option in ["--input-type", "--env-file", "--env-file-if-exists", "-C", "--disable-warning"] {
            #expect(title(.node, ["node", option, "value", "-e", "1+1"]) == "inline code")
        }
        #expect(title(.ruby, ["ruby", "-I", "lib", "-e", "1"]) == "inline code")
        #expect(title(.ruby, ["ruby", "-C", "app", "-e", "1"]) == "inline code")
        #expect(title(.perl, ["perl", "-I", "lib", "-e", "1"]) == "inline code")
        // Python's -I and Perl's -C take no value.
        #expect(title(.python, ["python3", "-I", "train.py", "-c", "config.yaml"]) == "train.py")
        #expect(title(.perl, ["perl", "-C", "report.pl", "-e"]) == "report.pl")
    }

    @Test func skipsFlagsThatTakeValues() {
        let label = ScriptLabel.make(runtime: .node, arguments: ["node", "--require", "ts-node/register", "server.ts"], workingDirectory: nil)
        #expect(label.title == "server.ts")
    }

    @Test func namesNodePackagesIncludingScopedAndShims() {
        let scoped = ScriptLabel.make(runtime: .node, arguments: ["node", "\(home)/app/node_modules/@biomejs/biome/bin/biome"], workingDirectory: nil)
        #expect(scoped == ScriptLabel(title: "@biomejs/biome", location: "~/app"))
        let shim = ScriptLabel.make(runtime: .node, arguments: ["node", "\(home)/app/node_modules/.bin/vite"], workingDirectory: nil)
        #expect(shim == ScriptLabel(title: "vite", location: "~/app"))
        let npx = ScriptLabel.make(runtime: .node, arguments: ["node", "\(home)/.npm/_npx/abc/node_modules/typescript/bin/tsc"], workingDirectory: nil)
        #expect(npx == ScriptLabel(title: "typescript", location: "npx"))
    }

    @Test func usesRenamedArgvFromNpx() {
        let label = ScriptLabel.make(runtime: .node, arguments: ["npm exec @playwright/mcp@latest", "", ""], workingDirectory: nil)
        #expect(label.title == "@playwright/mcp")
    }

    @Test func namesNpxByItsPackageBeforeItRenamesItself() {
        let title = { (arguments: [String]) in ScriptLabel.make(runtime: .node, arguments: arguments, workingDirectory: nil).title }
        #expect(title(["node", "/opt/homebrew/bin/npx", "-y", "@playwright/mcp@latest"]) == "@playwright/mcp")
        #expect(title(["node", "/x/lib/node_modules/npm/bin/npx-cli.js", "@playwright/mcp@latest", "--browser", "chrome"]) == "@playwright/mcp")
        #expect(title(["node", "/opt/homebrew/bin/npx"]) == "npx")
        #expect(title(["npm", "", "", ""]) == "npm")
    }

    @Test func neverNamesNpxByAnOptionsValueOrAnAddress() {
        let title = { (arguments: [String]) in
            ScriptLabel.make(runtime: .node, arguments: ["node", "/opt/homebrew/bin/npx"] + arguments, workingDirectory: nil).title
        }
        #expect(title(["--registry", "https://user:tok3n@npm.example.com/", "pkg"]) == "npx")
        #expect(title(["-y", "-c", "server --token abc"]) == "npx")
        #expect(title(["git+https://user:tok3n@example.com/pkg.git"]) == "npx")
    }

    @Test func labelsJavaByJarOrClassName() {
        #expect(ScriptLabel.make(runtime: .java, arguments: ["java", "-jar", "/opt/tools/app.jar"], workingDirectory: nil) == ScriptLabel(title: "app.jar", location: "/opt/tools"))
        #expect(ScriptLabel.make(runtime: .java, arguments: ["java", "-cp", "lib/*", "com.example.Main"], workingDirectory: nil).title == "Main")
    }
}

@Suite struct VirtualMachineGroupingTests {
    private static let vmPath = "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"
    private let home = "/Users/someone"

    private func vm(pid: pid_t, responsible: pid_t) -> ProcessSample {
        ProcessSample(
            id: "\(pid)", pid: pid, ppid: 1, responsiblePid: responsible, uid: getuid(), name: "com.apple.Virtualization.VirtualMachine",
            path: Self.vmPath, arguments: [], startTime: nil, cpuPercent: 5, memoryBytes: 8_000_000_000, energyWatts: 0, diskReadBps: 0,
            diskWriteBps: 0, netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 4, isApproximate: false, isSuspended: false
        )
    }

    @Test func resolvesOwnerFromOpenDiskImages() {
        let inBundle = ["\(home)/Library/Application Support/Claude/vm_bundles/claudevm.bundle/rootfs.img", "/Applications/Claude.app/Contents/Resources/smol-bin.arm64.img"]
        #expect(VirtualMachineOwner.resolve(openFiles: inBundle, home: home) == .bundle("/Applications/Claude.app"))
        let inSupport = ["\(home)/.cache/x", "\(home)/Library/Application Support/Docker/vms/0/data/Docker.raw"]
        #expect(VirtualMachineOwner.resolve(openFiles: inSupport, home: home) == .folder("Docker"))
        #expect(VirtualMachineOwner.resolve(openFiles: ["\(home)/.antigravity/extensions/lib"], home: home) == .folder("Antigravity"))
        #expect(VirtualMachineOwner.resolve(openFiles: ["/System/Library/CoreServices/SystemVersion.bundle/x"], home: home) == nil)
    }

    @Test func filesLeftoverVirtualMachineUnderItsAppNotMacOS() throws {
        let grouper = AppGrouper(openFiles: { _ in ["/Applications/Claude.app/Contents/Resources/smol-bin.arm64.img"] })
        let group = try #require(grouper.group([vm(pid: 900, responsible: 12345)], regularAppPids: []).first)
        #expect(group.kind == .background)
        #expect(group.bundlePath == "/Applications/Claude.app")
        #expect(group.processes.first?.title == "Virtual machine")
        #expect(group.processes.first?.subtitle == "Its app has quit")
    }

    @Test func namesVirtualMachineByFolderWhenNoAppHoldsIt() throws {
        let grouper = AppGrouper(openFiles: { _ in ["\(NSHomeDirectory())/.antigravity/extensions/lib"] })
        let group = try #require(grouper.group([vm(pid: 901, responsible: 901)], regularAppPids: []).first)
        #expect(group.name == "Virtual machine (Antigravity)")
        #expect(group.kind == .background)
        #expect(group.processes.first?.subtitle == nil)
    }
}

@Suite struct RuntimeLauncherLabelTests {
    private func process(pid: pid_t, responsible: pid_t, path: String, arguments: [String] = []) -> ProcessSample {
        ProcessSample(
            id: "\(pid)", pid: pid, ppid: 1, responsiblePid: responsible, uid: getuid(), name: (path as NSString).lastPathComponent,
            path: path, arguments: arguments, startTime: nil, cpuPercent: 0, memoryBytes: 1, energyWatts: 0, diskReadBps: 0,
            diskWriteBps: 0, netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
        )
    }

    private func makeApp(_ name: String, in folder: URL) throws -> String {
        let contents = folder.appending(path: "\(name).app/Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.launcher"], format: .xml, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"))
        return folder.appending(path: "\(name).app").path
    }

    @Test func namesSharedRuntimeGroupTheSameWhicheverLauncherComesFirst() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "herd-launchers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let alpha = try makeApp("Alpha", in: folder)
        let beta = try makeApp("Beta", in: folder)
        let samples = [
            process(pid: 10, responsible: 10, path: "\(alpha)/Contents/MacOS/Alpha"),
            process(pid: 20, responsible: 20, path: "\(beta)/Contents/MacOS/Beta"),
            process(pid: 11, responsible: 10, path: "/usr/local/bin/node", arguments: ["node", "a.js"]),
            process(pid: 21, responsible: 20, path: "/usr/local/bin/node", arguments: ["node", "b.js"]),
        ]
        let names = try [samples, Array(samples.reversed())].map { order in
            let groups = AppGrouper().group(order, regularAppPids: [])
            return try #require(groups.first { $0.runtime == .node }).name
        }
        #expect(names == ["Node.js (via Alpha)", "Node.js (via Alpha)"])
    }
}

@Suite struct OpenFileTests {
    @Test func listsFilesThisProcessHoldsOpen() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "herd-open-\(UUID().uuidString).img")
        FileManager.default.createFile(atPath: url.path, contents: Data([1]))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: url) }
        let open = ProcessIntrospection.openFilePaths(getpid())
        #expect(open.contains { $0.hasSuffix(url.lastPathComponent) })
    }
}
