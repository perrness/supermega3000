import Darwin
import Foundation

enum RepositoryQuickOpen {
    static let foldersKey = "repositoryQuickOpenSearchFolders"

    static func folders(in defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: foldersKey)
            ?? [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("repos").path]
    }

    static func saveFolders(_ folders: [String], in defaults: UserDefaults = .standard) {
        defaults.set(folders, forKey: foldersKey)
    }

    struct Scan: Sendable {
        var repositories: [LocalRepository] = []
        var incomplete = false
    }

    static func discover(in folders: [String]) throws -> Scan {
        var scan = Scan()
        var parents: Set<String> = []
        var paths: Set<String> = []
        for folder in folders {
            try Task.checkCancellation()
            let parent: String
            let children: [String]
            do {
                parent = try physicalPath(folder)
                guard parents.insert(parent).inserted else { continue }
                children = try FileManager.default.contentsOfDirectory(atPath: parent)
            } catch {
                scan.incomplete = true
                continue
            }
            for name in children {
                try Task.checkCancellation()
                let path = parent == "/" ? "/" + name : parent + "/" + name
                do {
                    guard !path.contains(where: \.isNewline), let info = try fileInfo(path),
                        info.st_mode & S_IFMT == S_IFDIR,
                        let git = try fileInfo(path + "/.git"), git.st_mode & S_IFMT == S_IFDIR
                    else { continue }
                    let canonical = try physicalPath(path)
                    guard canonical == path, !paths.contains(canonical) else { continue }
                    let repository = try LocalRepository(path: canonical)
                    paths.insert(canonical)
                    scan.repositories.append(repository)
                } catch {
                    scan.incomplete = true
                }
            }
        }
        scan.repositories.sort {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }
        return scan
    }

    struct Index {
        private struct Entry {
            let repository: LocalRepository
            let name: String
            let path: String
        }

        private let entries: [Entry]

        init(recent: [LocalRepository], discovered: [LocalRepository]) {
            var paths: Set<String> = []
            entries = (recent + discovered).compactMap { repository in
                guard paths.insert(repository.path).inserted else { return nil }
                return Entry(
                    repository: repository, name: repository.name.lowercased(), path: repository.path.lowercased())
            }
        }

        func results(for query: String) -> [LocalRepository] {
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !query.isEmpty else { return entries.map(\.repository) }
            return entries.enumerated().compactMap { index, entry -> (Int, Int, Int, LocalRepository)? in
                if let (rank, gaps) = match(query, in: entry.name) {
                    return (rank, gaps, index, entry.repository)
                }
                if let (rank, gaps) = match(query, in: entry.path) {
                    return (rank + 4, gaps, index, entry.repository)
                }
                return nil
            }.sorted { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }.map { $0.3 }
        }
    }

    private static func match(_ query: String, in text: String) -> (rank: Int, gaps: Int)? {
        if query == text { return (0, 0) }
        if text.hasPrefix(query) { return (1, 0) }
        if text.contains(query) { return (2, 0) }
        // Restart at each possible first character to find the tightest subsequence.
        var fewest: Int?
        for start in text.indices where text[start] == query.first {
            var next = query.index(after: query.startIndex)
            var gaps = 0
            for character in text[text.index(after: start)...] {
                if character == query[next] {
                    next = query.index(after: next)
                    if next == query.endIndex {
                        fewest = min(fewest ?? gaps, gaps)
                        break
                    }
                } else {
                    gaps += 1
                    if let fewest, gaps >= fewest { break }
                }
            }
        }
        return fewest.map { (3, $0) }
    }
}
