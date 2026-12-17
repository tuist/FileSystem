import Foundation

/// The result of a custom matcher for searching directory components
public struct MatchResult {
    /// When true, the url will be added to the output
    var matches: Bool
    /// When true, the descendents of a directory will be skipped entirely
    ///
    /// This has no effect if the url is not a directory.
    var skipDescendents: Bool
}

/// Recursively search the contents of a directory, filtering by the provided patterns
///
/// Searching is done asynchronously, with each subdirectory searched in parallel. Results are emitted as they are found.
///
/// The results are returned as they are matched and do not have a consistent order to them. If you need the results sorted, wait
/// for the entire search to complete and then sort the results.
///
/// - Parameters:
///   - baseURL: The directory to search, defaults to the current working directory.
///   - include: When provided, only includes results that match these patterns.
///   - exclude: When provided, ignore results that match these patterns. Like `include`, the patterns are matched against paths
/// relative to `baseURL`. If a directory matches an exclude pattern, none of its descendents will be matched; that includes
/// the directory an include pattern starts from (its constant prefix) and the ancestors of that directory.
///   - keys: An array of keys that identify the properties that you want pre-fetched for each returned url. The values for these
/// keys are cached in the corresponding URL objects. You may specify nil for this parameter. For a list of keys you can specify,
/// see [Common File System Resource
/// Keys](https://developer.apple.com/documentation/corefoundation/cfurl/common_file_system_resource_keys).
///   - skipHiddenFiles: When true, hidden files will not be returned.
/// - Returns: An async collection of urls.
@available(macOS 13.0, iOS 16.0, tvOS 16.0, watchOS 9.0, *)
// swiftlint:disable:next function_body_length
public func search(
    // swiftformat:disable unusedArguments
    directory baseURL: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
    include: [Pattern] = [],
    exclude: [Pattern] = [],
    includingPropertiesForKeys keys: [URLResourceKey] = [],
    skipHiddenFiles: Bool = true
) -> AsyncThrowingStream<URL, any Error> {
    AsyncThrowingStream(bufferingPolicy: .unbounded) { continuation in
        let task = Task {
            do {
                for searchRoot in searchRoots(for: include, in: baseURL) {
                    let (baseURL, searchRootPrefix) = (searchRoot.url, searchRoot.prefix)

                    // The walk below never matches the search root or its ancestors, so they are checked here.
                    guard !isExcluded(searchRootPrefix: searchRootPrefix, byAnyOf: exclude) else { continue }

                    if searchRoot.patterns.contains(where: \.sections.isEmpty) {
                        if FileManager.default
                            .fileExists(atPath: baseURL.absoluteString.removingPercentEncoding ?? baseURL.absoluteString)
                        {
                            continuation.yield(baseURL)
                        }
                    }
                    let patterns = searchRoot.patterns.filter { !$0.sections.isEmpty }
                    if patterns.isEmpty { continue }

                    let path = baseURL.absoluteString.removingPercentEncoding ?? baseURL.absoluteString
                    let symbolicLinkDestination = URL.with(filePath: path).resolvingSymlinksInPath()
                    var isDirectory: ObjCBool = false

                    let symbolicLinkDestinationPath: String = symbolicLinkDestination
                        .path()
                        .removingPercentEncoding ?? symbolicLinkDestination.path()

                    guard FileManager.default.fileExists(
                        atPath: symbolicLinkDestinationPath,
                        isDirectory: &isDirectory
                    ),
                        isDirectory.boolValue
                    else { continue }

                    // Patterns without `**` can't match paths with more components than they have, so the walk stops there.
                    let maximumDepths = patterns.map(\.maximumDepth)
                    let maximumDepth = maximumDepths.contains(nil) ? nil : maximumDepths.compactMap { $0 }.max()

                    try await search(
                        directory: baseURL,
                        symbolicLinkDestination: symbolicLinkDestination,
                        matching: { _, relativePath in
                            // Excludes are checked before includes so that an excluded directory is pruned even
                            // though it doesn't match the include pattern itself (e.g. `**/*.swift`).
                            if !exclude.isEmpty {
                                let pathRelativeToBase = searchRootPrefix + relativePath
                                if exclude.contains(where: { $0.match(pathRelativeToBase) }) {
                                    return .init(matches: false, skipDescendents: true)
                                }
                            }

                            let isAtMaximumDepth = maximumDepth.map { relativePath.depth >= $0 } ?? false
                            if patterns.contains(where: { $0.match(relativePath) }) {
                                return .init(matches: true, skipDescendents: isAtMaximumDepth)
                            }
                            return .init(
                                matches: false,
                                skipDescendents: isAtMaximumDepth || patterns.allSatisfy(\.skipsDescendentsOfUnmatchedPaths)
                            )
                        },
                        includingPropertiesForKeys: keys,
                        skipHiddenFiles: skipHiddenFiles,
                        relativePath: "",
                        continuation: continuation
                    )
                }

                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }

        continuation.onTermination = { _ in
            task.cancel()
        }
    }
}

private struct SearchRoot {
    /// The directory the search starts from.
    let url: URL
    /// The include patterns relative to `url`. They are matched in a single walk of `url`.
    var patterns: [Pattern]
    /// The path of `url` relative to the caller's base directory, with a trailing slash when non-empty.
    let prefix: String
}

/// Groups the include patterns by the directory their search starts from, so that each directory is walked once
/// however many patterns (for example, from an expanded `{h,hpp,…}` brace) start from it.
private func searchRoots(for include: [Pattern], in baseURL: URL) -> [SearchRoot] {
    var searchRoots: [SearchRoot] = []
    var indexByPrefix: [String: Int] = [:]
    for pattern in include {
        let searchRoot = searchRoot(for: pattern, in: baseURL)
        if let index = indexByPrefix[searchRoot.prefix] {
            searchRoots[index].patterns.append(contentsOf: searchRoot.patterns)
        } else {
            indexByPrefix[searchRoot.prefix] = searchRoots.count
            searchRoots.append(searchRoot)
        }
    }
    return searchRoots
}

/// Folds the constant prefix of an include pattern into the directory the search starts from.
///
/// The prefix is kept so exclude patterns can be matched against paths relative to the caller's base directory,
/// like the include patterns are.
private func searchRoot(for include: Pattern, in baseURL: URL) -> SearchRoot {
    guard case let .constant(constant) = include.sections.first else {
        return SearchRoot(url: baseURL, patterns: [include], prefix: "")
    }
    let remainingSections = Array(include.sections.dropFirst())
    if constant.hasSuffix("/") {
        return SearchRoot(
            url: baseURL.appendingPath(constant.dropLast()),
            patterns: [Pattern(sections: remainingSections, options: include.options)],
            prefix: constant
        )
    } else if include.sections.count > 1, case .componentWildcard = include.sections[1] {
        let components = constant.components(separatedBy: "/")
        return SearchRoot(
            url: baseURL.appendingPath(components.dropLast().joined(separator: "/")),
            patterns: [Pattern(
                sections: [.constant(components.last ?? "")] + remainingSections,
                options: include.options
            )],
            prefix: components.dropLast().map { $0 + "/" }.joined()
        )
    } else {
        return SearchRoot(
            url: baseURL.appendingPath(constant),
            patterns: [Pattern(sections: remainingSections, options: include.options)],
            prefix: constant + "/"
        )
    }
}

// The search reads these through key paths, which `redundantFileprivate` doesn't count as uses.
// swiftformat:disable redundantFileprivate
extension Pattern {
    /// Whether the descendents of a directory that doesn't match the pattern can't match it either.
    ///
    /// For patterns like `**/*.swift`, parent folders won't be matched but their descendents can be.
    fileprivate var skipsDescendentsOfUnmatchedPaths: Bool {
        !sections.enumerated().contains(where: { index, element in
            switch element {
            case .pathWildcard:
                return true
            case .componentWildcard:
                if index == sections.endIndex - 1 {
                    return false
                } else if index == sections.endIndex - 2 {
                    if case let .constant(constant) = sections.last {
                        return constant.contains("/")
                    } else {
                        return true
                    }
                } else {
                    return true
                }
            default:
                return false
            }
        })
    }

    /// The largest number of path components a path matching the pattern can have, or `nil` when it has no limit.
    ///
    /// Only patterns made of constants, single characters, and component wildcards have one: each component wildcard
    /// matches within a single path component, so the components are the pattern's separators plus one.
    fileprivate var maximumDepth: Int? {
        guard let pathSeparator = options.pathSeparator, !options.matchLeadingDirectories else { return nil }
        var depth = 1
        for section in sections {
            switch section {
            case let .constant(constant):
                depth += constant.filter { $0 == pathSeparator }.count
            case .componentWildcard, .singleCharacter:
                continue
            case .pathWildcard, .oneOf, .patternList:
                return nil
            }
        }
        return depth
    }
}

// swiftformat:enable redundantFileprivate

extension String {
    /// The number of components of a relative path without a trailing slash.
    fileprivate var depth: Int {
        utf8.reduce(1) { $1 == UInt8(ascii: "/") ? $0 + 1 : $0 }
    }
}

/// Resolves whether a directory entry is a directory to descend into and, for symbolic links, where it points to.
private func directoryDestination(of url: URL) throws -> (isDirectory: Bool, symbolicLinkDestination: URL?) {
    let resourceValues = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    if resourceValues.isDirectory == true {
        return (true, nil)
    } else if resourceValues.isSymbolicLink == true {
        let symbolicLinkDestination = url.resolvingSymlinksInPath()
        let resourceValues = try symbolicLinkDestination.resourceValues(forKeys: [.isDirectoryKey])
        return (resourceValues.isDirectory == true, symbolicLinkDestination)
    } else {
        return (false, nil)
    }
}

/// Whether the search root (`searchRootPrefix`, relative to the base directory with a trailing slash) or one of its
/// ancestors matches an exclude pattern.
private func isExcluded(searchRootPrefix: String, byAnyOf exclude: [Pattern]) -> Bool {
    guard !exclude.isEmpty, !searchRootPrefix.isEmpty else { return false }
    var path = ""
    for component in searchRootPrefix.split(separator: "/") {
        path += path.isEmpty ? String(component) : "/" + component
        if exclude.contains(where: { $0.match(path) }) { return true }
    }
    return false
}

@available(macOS 13.0, iOS 16.0, tvOS 16.0, watchOS 9.0, *)
private func search(
    directory: URL,
    symbolicLinkDestination: URL?,
    matching: @escaping @Sendable (_ url: URL, _ relativePath: String) throws -> MatchResult,
    includingPropertiesForKeys keys: [URLResourceKey],
    skipHiddenFiles: Bool,
    relativePath relativeDirectoryPath: String,
    continuation: AsyncThrowingStream<URL, any Error>.Continuation
) async throws {
    var options: FileManager.DirectoryEnumerationOptions = [
        .producesRelativePathURLs,
    ]
    if skipHiddenFiles {
        options.insert(.skipsHiddenFiles)
    }
    let contents = try FileManager.default.contentsOfDirectory(
        at: symbolicLinkDestination ?? directory,
        includingPropertiesForKeys: keys + [.isDirectoryKey, .isSymbolicLinkKey],
        options: options
    )

    try await withThrowingTaskGroup(of: Void.self) { group in
        for url in contents {
            let relativePath = relativeDirectoryPath + url.lastPathComponent

            let matchResult = try matching(url, relativePath)

            let foundPath = directory.appendingPath(url.lastPathComponent)

            if matchResult.matches {
                continuation.yield(foundPath)
            }

            guard !matchResult.skipDescendents else { continue }

            let (isDirectory, symbolicLinkDestination) = try directoryDestination(of: url)
            if isDirectory {
                // This check prevents infinite loops when a symbolic link
                // points to an ancestor directory of the current path.
                if let symbolicLinkDestination, symbolicLinkDestination.isAncestorOf(directory) { continue }
                group.addTask {
                    try await search(
                        directory: foundPath,
                        symbolicLinkDestination: symbolicLinkDestination,
                        matching: matching,
                        includingPropertiesForKeys: keys,
                        skipHiddenFiles: skipHiddenFiles,
                        relativePath: relativePath + "/",
                        continuation: continuation
                    )
                }
            }
        }

        try await group.waitForAll()
    }
}

extension URL {
    fileprivate func isAncestorOf(_ maybeChild: URL) -> Bool {
        let maybeChildFileURL = maybeChild.isFileURL ? maybeChild : .with(filePath: maybeChild.path)
        let maybeAncestorFileURL = isFileURL ? self : .with(filePath: path)

        do {
            let maybeChildResourceValues = try maybeChildFileURL.standardizedFileURL.resolvingSymlinksInPath()
                .resourceValues(forKeys: [.canonicalPathKey])
            let maybeAncestorResourceValues = try maybeAncestorFileURL.standardizedFileURL.resolvingSymlinksInPath()
                .resourceValues(forKeys: [.canonicalPathKey])

            if let canonicalChildPath = maybeChildResourceValues.canonicalPath,
               let canonicalAncestorPath = maybeAncestorResourceValues.canonicalPath
            {
                return canonicalChildPath.hasPrefix(canonicalAncestorPath)
            }
            return false
        } catch {
            return false
        }
    }
}

extension URL {
    public static func with(filePath: String) -> URL {
        #if os(Linux)
            return URL(fileURLWithPath: filePath)
        #else
            return URL(filePath: filePath)
        #endif
    }

    public func appendingPath(_ path: any StringProtocol) -> URL {
        #if os(Linux)
            return path
                .split(separator: "/")
                .reduce(self) { $0.appendingPathComponent(String($1)) }
        #else
            return appending(path: path)
        #endif
    }
}
