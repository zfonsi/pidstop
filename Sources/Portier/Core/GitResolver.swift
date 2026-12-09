import Foundation

/// Finds the git checkout (main repo or linked worktree) a directory belongs to — by reading `.git` directly, no `git` binary needed.
final class GitResolver {
    struct Location: Hashable {
        let root: String        // checkout root (the worktree folder)
        let gitDir: String      // where HEAD lives
        let mainRoot: String    // main repository folder
        let isWorktree: Bool
    }

    private var cache: [String: (location: Location?, at: Date)] = [:]
    private let fm = FileManager.default

    func location(for path: String) -> Location? {
        if let hit = cache[path], Date().timeIntervalSince(hit.at) < 30 { return hit.location }
        let loc = resolve(path)
        cache[path] = (loc, Date())
        return loc
    }

    func branch(of loc: Location) -> String? {
        guard let head = try? String(contentsOfFile: loc.gitDir + "/HEAD", encoding: .utf8) else { return nil }
        let line = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("ref:") {
            let ref = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
            return ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        }
        return line.isEmpty ? nil : String(line.prefix(7)) // detached HEAD
    }

    /// Nearest folder with a project marker, for non-git directories.
    func projectRoot(for path: String) -> String {
        let markers = ["package.json", "pyproject.toml", "Cargo.toml", "go.mod", "Gemfile", "composer.json", "deno.json", "Package.swift"]
        var dir = path
        var best = path
        while dir.count > 1, dir != Classifier.home {
            if markers.contains(where: { fm.fileExists(atPath: dir + "/" + $0) }) { best = dir }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return best
    }

    private func resolve(_ path: String) -> Location? {
        var dir = (path as NSString).standardizingPath
        while !dir.isEmpty && dir != "/" {
            let dotGit = dir + "/.git"
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                if isDir.boolValue {
                    return Location(root: dir, gitDir: dotGit, mainRoot: dir, isWorktree: false)
                }
                return resolveGitFile(dotGit, checkoutRoot: dir)
            }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// `.git` is a file in linked worktrees and submodules: "gitdir: /repo/.git/worktrees/name".
    private func resolveGitFile(_ file: String, checkoutRoot: String) -> Location? {
        guard let content = try? String(contentsOfFile: file, encoding: .utf8),
              let line = content.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        var gitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !gitDir.hasPrefix("/") { gitDir = checkoutRoot + "/" + gitDir }
        gitDir = (gitDir as NSString).standardizingPath

        guard let common = try? String(contentsOfFile: gitDir + "/commondir", encoding: .utf8) else {
            // Submodule: treat as its own repo.
            return Location(root: checkoutRoot, gitDir: gitDir, mainRoot: checkoutRoot, isWorktree: false)
        }
        var commonDir = common.trimmingCharacters(in: .whitespacesAndNewlines)
        if !commonDir.hasPrefix("/") { commonDir = gitDir + "/" + commonDir }
        commonDir = (commonDir as NSString).standardizingPath
        let mainRoot = commonDir.hasSuffix("/.git") ? (commonDir as NSString).deletingLastPathComponent : commonDir
        return Location(root: checkoutRoot, gitDir: gitDir, mainRoot: mainRoot, isWorktree: true)
    }
}
