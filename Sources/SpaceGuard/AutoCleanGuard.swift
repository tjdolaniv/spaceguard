import Foundation

/// Tools whose caches must not be pulled out from under them.
enum DevTool: String, Codable, Sendable, CaseIterable {
    case xcode, simulator, gradle, maven, node, jsPackages, pip, uv, cargo, go, homebrew, cocoapods, carthage, jetbrains, flutter

    /// Executable or script names, lowercase, without script extensions.
    private static let names: [DevTool: Set<String>] = [
        .xcode: ["xcode", "xcodebuild", "xcbbuildservice", "swbbuildservice", "swift", "swiftc", "swift-build", "swift-test",
                 "swift-run", "swift-package", "swift-frontend", "swift-driver", "sourcekit-lsp", "sourcekitservice",
                 "clang", "clang++", "clangd", "ibtool", "actool", "xctest"],
        .simulator: ["simulator", "simctl"],
        .gradle: ["gradle", "gradlew", "studio", "idea"],
        .maven: ["mvn", "mvnw", "mvnd", "idea"],
        .node: ["node", "bun", "deno"],
        .jsPackages: ["npm", "npm-cli", "npx", "npx-cli", "yarn", "yarnpkg", "pnpm", "pnpx", "bun", "bunx", "corepack"],
        .pip: ["pip", "pipx", "virtualenv", "tox", "nox"],
        .uv: ["uv", "uvx"],
        .cargo: ["cargo", "rustc", "rust-analyzer", "sccache"],
        .go: ["go", "gopls", "dlv"],
        .homebrew: ["brew"],
        .cocoapods: ["pod"],
        .carthage: ["carthage"],
        .jetbrains: ["idea", "pycharm", "webstorm", "goland", "clion", "rider", "phpstorm", "rubymine", "datagrip", "rustrover",
                     "dataspell", "fleet", "studio"],
        .flutter: ["flutter", "flutter_tools", "dart", "dartaotruntime"],
    ]

    /// JVM tools run as plain "java", so look at the whole command line.
    private static let fragments: [(DevTool, String)] = [
        (.gradle, "org.gradle."), (.gradle, "gradle-wrapper"), (.gradle, "gradle-launcher"), (.maven, "org.codehaus.plexus.classworlds"),
        (.maven, "org.apache.maven"),
    ]

    /// Which tools the given `ps` output shows. `commands` are full command lines, `executables` just the program paths
    /// (kept separate because those may contain spaces). Matches loosely: a false alarm only postpones a clean.
    static func running(executables: [String], commands: [String]) -> Set<DevTool> {
        var seen = Set(executables.map(normalize))
        var tools = Set<DevTool>()
        for line in commands {
            // "node /opt/homebrew/bin/npm install", "python3 -m pip install"
            for word in line.split(separator: " ").filter({ !$0.hasPrefix("-") }).prefix(4) { seen.insert(normalize(String(word))) }
            for (tool, fragment) in fragments where line.contains(fragment) { tools.insert(tool) }
        }
        for (tool, names) in names where !names.isDisjoint(with: seen) { tools.insert(tool) }
        return tools
    }

    /// nil when the process list can't be read, so callers can hold off.
    static func running() -> Set<DevTool>? {
        func list(_ column: String) -> [String]? {
            let r = Shell.run("/bin/ps", ["-axww", "-o", column + "="], timeout: 10)
            let lines = r.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            return r.ok && !lines.isEmpty ? lines : nil
        }
        guard let executables = list("comm"), let commands = list("args") else { return nil }
        return running(executables: executables, commands: commands)
    }

    /// "/usr/local/lib/npm-cli.js" → "npm-cli", "pip3.12" → "pip"
    private static func normalize(_ program: String) -> String {
        var name = program.lastPathComponent.lowercased()
        while name.hasSuffix(":") { name.removeLast() }
        for ext in [".js", ".cjs", ".mjs", ".sh", ".rb", ".py", ".snapshot"] where name.hasSuffix(ext) { name.removeLast(ext.count) }
        if name.hasPrefix("pip"), name.dropFirst(3).allSatisfy({ $0.isNumber || $0 == "." }) { return "pip" }
        return name
    }
}

/// The last look before auto-clean deletes something. The scan can be minutes old and doesn't list everything,
/// so this reads the disk itself. Whatever it can't read or understand is a reason to leave the folder alone.
enum AutoCleanGuard {
    /// Why `item` must be left alone right now, or nil if it may go.
    static func refusal(_ item: CleanItem, requiredAgeDays: Double?, running: Set<DevTool>?) -> String? {
        guard let rule = item.autoClean, case .remove(let paths) = item.action else { return "not on the auto-clean list" }
        guard let running else { return "couldn't tell which tools are running" }
        if let busy = rule.tools.intersection(running).map(\.rawValue).min() { return "\(busy) is running" }
        return contentRefusal(paths, rule: rule, requiredAgeDays: requiredAgeDays)
    }

    static func contentRefusal(_ paths: [String], rule: AutoCleanRule, requiredAgeDays: Double?) -> String? {
        let cutoff = requiredAgeDays.map { Int(Date().timeIntervalSince1970 - $0 * 86_400) }
        for path in paths where FS.exists(path) {
            if rule.optIn, let why = gitRefusal(path) { return why }
            if let why = treeRefusal(path, toolClones: rule.toolClones, cutoff: cutoff) { return why }
        }
        return nil
    }

    /// Build output is only disposable if git ignores all of it. Some projects commit theirs.
    private static func gitRefusal(_ path: String) -> String? {
        let parent = path.deletingLastPathComponent, name = "./" + path.lastPathComponent
        guard Shell.run(Git.exe, ["-C", parent, "check-ignore", "-q", "--", name], timeout: 20).ok else { return "not ignored by git" }
        let tracked = Shell.run(Git.exe, ["-C", parent, "ls-files", "--", name], timeout: 20)
        return tracked.ok && tracked.out.isEmpty ? nil : "holds files tracked by git"
    }

    /// Walks the tree for git repositories and worktrees, and for anything newer than `cutoff` (Unix time).
    private static func treeRefusal(_ root: String, toolClones: [String], cutoff: Int?) -> String? {
        guard FS.isDir(root) else { return "not a plain folder" }
        let clones = toolClones.map { root + "/" + $0 + "/" }
        var stack = [root]
        while let dir = stack.popLast() {
            guard let handle = opendir(dir) else { return "couldn't read all of it" }
            defer { closedir(handle) }
            while true {
                errno = 0
                guard let entry = readdir(handle) else {
                    if errno != 0 { return "couldn't read all of it" }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let path = dir + "/" + name
                if name == ".git", !isToolClone(path, root: root, clones: clones) { return "holds a git repository or worktree" }
                var isDir = entry.pointee.d_type == UInt8(DT_DIR)
                if cutoff != nil || entry.pointee.d_type == UInt8(DT_UNKNOWN) {
                    var st = stat()
                    guard lstat(path, &st) == 0 else { return "couldn't read all of it" }
                    isDir = (st.st_mode & S_IFMT) == S_IFDIR
                    if let cutoff, !isDir, mtime(st) > cutoff { return "used recently" }
                }
                if isDir { stack.append(path) }
            }
        }
        return nil
    }

    /// A clone the tool made for itself, or a submodule of one. Never a worktree of a repository living elsewhere.
    private static func isToolClone(_ dotGit: String, root: String, clones: [String]) -> Bool {
        guard clones.contains(where: dotGit.hasPrefix) else { return false }
        if FS.isDir(dotGit) { return true }
        guard let info = Git.info(root: dotGit.deletingLastPathComponent, dotGitIsFile: true) else { return false }
        return !info.isLinkedWorktree && info.gitDir.hasPrefix(root + "/")
    }

    private static func mtime(_ st: stat) -> Int {
        #if os(Linux)
        return st.st_mtim.tv_sec
        #else
        return st.st_mtimespec.tv_sec
        #endif
    }
}
