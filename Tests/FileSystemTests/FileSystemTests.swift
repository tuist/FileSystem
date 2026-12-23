import Path
import XCTest
@testable import FileSystem

private struct TestError: Error, Equatable {}

// FileSystem tests are currently skipped on Windows due to hanging issues with async file operations.
// The Windows build passes, so the library is usable. Tests can be enabled gradually as issues are resolved.
#if !os(Windows)
    final class FileSystemTests: XCTestCase, @unchecked Sendable {
        var subject: FileSystem!

        override func setUp() async throws {
            try await super.setUp()
            subject = FileSystem()
        }

        override func tearDown() async throws {
            subject = nil
            try await super.tearDown()
        }

        func test_createTemporaryDirectory_returnsAValidDirectory() async throws {
            // Given
            let temporaryDirectory = try await subject.makeTemporaryDirectory(prefix: "FileSystem")

            // When
            let exists = try await subject.exists(temporaryDirectory)
            XCTAssertTrue(exists)
            let firstExists = try await subject.exists(temporaryDirectory, isDirectory: true)
            XCTAssertTrue(firstExists)
            let secondExists = try await subject.exists(temporaryDirectory, isDirectory: false)
            XCTAssertFalse(secondExists)
        }

        func test_runInTemporaryDirectory_removesTheDirectoryAfterSuccessfulCompletion() async throws {
            // Given/When
            let temporaryDirectory = try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                try await subject.touch(temporaryDirectory.appending(component: "test"))
                return temporaryDirectory
            }

            // Then
            let exists = try await subject.exists(temporaryDirectory)
            XCTAssertFalse(exists)
        }

        func test_runInTemporaryDirectory_rethrowsErrors() async throws {
            // Given/When
            var caughtError: Error?
            do {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { _ in
                    throw TestError()
                }
            } catch {
                caughtError = error
            }

            // Then
            XCTAssertEqual(caughtError as? TestError, TestError())
        }

        func test_currentWorkingDirectory() async throws {
            // When
            let got = try await subject.currentWorkingDirectory()

            // Then
            let isDirectory = try await subject.exists(got, isDirectory: true)
            XCTAssertTrue(isDirectory)
        }

        func test_move_when_fromFileExistsAndToPathsParentDirectoryExists() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let fromFilePath = temporaryDirectory.appending(component: "from")
                try await subject.touch(fromFilePath)
                let toFilePath = temporaryDirectory.appending(component: "to")

                // When
                try await subject.move(from: fromFilePath, to: toFilePath)

                // Then
                let exists = try await subject.exists(toFilePath)
                XCTAssertTrue(exists)
            }
        }

        func test_move_throwsAMoveNotFoundError_when_fromFileDoesntExist() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let fromFilePath = temporaryDirectory.appending(component: "from")
                let toFilePath = temporaryDirectory.appending(component: "to")

                // When
                var _error: FileSystemError?
                do {
                    try await subject.move(from: fromFilePath, to: toFilePath)
                } catch {
                    _error = error as? FileSystemError
                }

                // Then
                XCTAssertEqual(_error, FileSystemError.moveNotFound(from: fromFilePath, to: toFilePath))
            }
        }

        func test_makeDirectory_createsTheDirectory() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directoryPath = temporaryDirectory.appending(component: "to")

                // When
                try await subject.makeDirectory(at: directoryPath)

                // Then
                let exists = try await subject.exists(directoryPath)
                XCTAssertTrue(exists)
            }
        }

        func test_makeDirectory_createsTheParentDirectories() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directoryPath = temporaryDirectory.appending(component: "first").appending(component: "second")

                // When
                try await subject.makeDirectory(at: directoryPath)

                // Then
                let exists = try await subject.exists(directoryPath)
                XCTAssertTrue(exists)
            }
        }

        func test_makeDirectory_throwsAnError_when_parentDirectoryDoesntExist() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directoryPath = temporaryDirectory.appending(component: "first").appending(component: "second")

                // When
                var _error: FileSystemError?
                do {
                    try await subject.makeDirectory(at: directoryPath, options: [])
                } catch {
                    _error = error as? FileSystemError
                }

                // Then
                XCTAssertEqual(_error, FileSystemError.makeDirectoryAbsentParent(directoryPath))
            }
        }

        func test_makeDirectory_concurrentCreationOfTheSameDirectory() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given — pin the mkdir -p contract: parallel creation of the same target is race-safe.
                let directoryPath = temporaryDirectory.appending(components: "parent", "shared", "target")

                // When — many tasks race to create the exact same directory
                var errors: [Error] = []
                await withTaskGroup(of: Error?.self) { group in
                    for _ in 0 ..< 50 {
                        group.addTask {
                            do {
                                try await self.subject.makeDirectory(
                                    at: directoryPath,
                                    options: [.createTargetParentDirectories]
                                )
                                return nil
                            } catch {
                                return error
                            }
                        }
                    }
                    for await error in group {
                        if let error { errors.append(error) }
                    }
                }

                // Then — none of them should have failed
                XCTAssertTrue(errors.isEmpty, "Concurrent makeDirectory failed: \(errors)")
                let exists = try await subject.exists(directoryPath, isDirectory: true)
                XCTAssertTrue(exists)
            }
        }

        func test_makeDirectory_concurrentCreationOfSharedIntermediateDirectories() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                // Multiple paths sharing the same intermediate directories
                let moduleNames = (0 ..< 20).map { "Module\($0)" }

                // When — create directories concurrently, all sharing the same intermediates
                var errors: [Error] = []
                await withTaskGroup(of: Error?.self) { group in
                    for moduleName in moduleNames {
                        group.addTask {
                            do {
                                let path = temporaryDirectory.appending(
                                    components: "parent", "shared", moduleName
                                )
                                try await self.subject.makeDirectory(at: path)
                                return nil
                            } catch {
                                return error
                            }
                        }
                    }
                    for await error in group {
                        if let error { errors.append(error) }
                    }
                }

                // Then — all directories should have been created without errors
                XCTAssertTrue(errors.isEmpty, "Concurrent makeDirectory failed: \(errors)")
                for moduleName in moduleNames {
                    let path = temporaryDirectory.appending(
                        components: "parent", "shared", moduleName
                    )
                    let exists = try await self.subject.exists(path, isDirectory: true)
                    XCTAssertTrue(exists, "Directory should exist at \(path)")
                }
            }
        }

        func test_writeTextFile_and_readTextFile_returnsTheContent() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let filePath = temporaryDirectory.appending(component: "file")
                try await subject.writeText("test", at: filePath)

                // When
                let got = try await subject.readTextFile(at: filePath)

                // Then
                XCTAssertEqual(got, "test")
            }
        }

        func test_writeText_isRaceFreeUnderConcurrency() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let filePath = temporaryDirectory.appending(component: "concurrent-text")

                // When — many tasks race to write the same path with both option sets
                var errors: [Error] = []
                await withTaskGroup(of: Error?.self) { group in
                    for index in 0 ..< 50 {
                        group.addTask {
                            do {
                                let options: Set<WriteTextOptions> = index.isMultiple(of: 2) ? [.overwrite] : []
                                try await self.subject.writeText("hello", at: filePath, options: options)
                                return nil
                            } catch {
                                return error
                            }
                        }
                    }
                    for await error in group {
                        if let error { errors.append(error) }
                    }
                }

                // Then — none of them should have failed; final content is intact
                XCTAssertTrue(errors.isEmpty, "Concurrent writeText failed: \(errors)")
                let content = try await subject.readTextFile(at: filePath)
                XCTAssertEqual(content, "hello")
            }
        }

        func test_writeAsJSON_isRaceFreeUnderConcurrency() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                struct Payload: Codable, Equatable { let value: String }
                let filePath = temporaryDirectory.appending(component: "concurrent.json")
                let payload = Payload(value: "hello")

                // When
                var errors: [Error] = []
                await withTaskGroup(of: Error?.self) { group in
                    for index in 0 ..< 50 {
                        group.addTask {
                            do {
                                let options: Set<WriteJSONOptions> = index.isMultiple(of: 2) ? [.overwrite] : []
                                try await self.subject.writeAsJSON(
                                    payload,
                                    at: filePath,
                                    encoder: JSONEncoder(),
                                    options: options
                                )
                                return nil
                            } catch {
                                return error
                            }
                        }
                    }
                    for await error in group {
                        if let error { errors.append(error) }
                    }
                }

                // Then
                XCTAssertTrue(errors.isEmpty, "Concurrent writeAsJSON failed: \(errors)")
                let decoded: Payload = try await subject.readJSONFile(at: filePath)
                XCTAssertEqual(decoded, payload)
            }
        }

        func test_writeTextFile_and_readTextFile_returnsTheContent_when_whenOverwritingFile() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let filePath = temporaryDirectory.appending(component: "file")
                try await subject.writeText("test", at: filePath, options: Set([.overwrite]))
                try await subject.writeText("test", at: filePath, options: Set([.overwrite]))

                // When
                let got = try await subject.readTextFile(at: filePath)

                // Then
                XCTAssertEqual(got, "test")
            }
        }

        func test_writeAsJSON_and_readJSONFile_returnsTheContent() async throws {
            struct CodableStruct: Codable, Equatable { let name: String }

            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let item = CodableStruct(name: "tuist")
                let filePath = temporaryDirectory.appending(component: "file")
                try await subject.writeAsJSON(item, at: filePath)

                // When
                let got: CodableStruct = try await subject.readJSONFile(at: filePath)

                // Then
                XCTAssertEqual(got, item)
            }
        }

        func test_writeAsJSON_and_readJSONFile_returnsTheContent_when_whenOverwritingFile() async throws {
            struct CodableStruct: Codable, Equatable { let name: String }

            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let item = CodableStruct(name: "tuist")
                let filePath = temporaryDirectory.appending(component: "file")
                try await subject.writeAsJSON(item, at: filePath, options: Set([.overwrite]))
                try await subject.writeAsJSON(item, at: filePath, options: Set([.overwrite]))

                // When
                let got: CodableStruct = try await subject.readJSONFile(at: filePath)

                // Then
                XCTAssertEqual(got, item)
            }
        }

        func test_writeAsPlist_and_readPlistFile_returnsTheContent() async throws {
            struct CodableStruct: Codable, Equatable { let name: String }

            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let item = CodableStruct(name: "tuist")
                let filePath = temporaryDirectory.appending(component: "file")
                try await subject.writeAsPlist(item, at: filePath)

                // When
                let got: CodableStruct = try await subject.readPlistFile(at: filePath)

                // Then
                XCTAssertEqual(got, item)
            }
        }

        func test_writeAsPlist_and_readPlistFile_returnsTheContent_when_overridingFile() async throws {
            struct CodableStruct: Codable, Equatable { let name: String }

            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let item = CodableStruct(name: "tuist")
                let filePath = temporaryDirectory.appending(component: "file")
                try await subject.writeAsPlist(item, at: filePath, options: Set([.overwrite]))
                try await subject.writeAsPlist(item, at: filePath, options: Set([.overwrite]))

                // When
                let got: CodableStruct = try await subject.readPlistFile(at: filePath)

                // Then
                XCTAssertEqual(got, item)
            }
        }

        func test_fileSizeInBytes_returnsTheFileSize_when_itExists() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let path = temporaryDirectory.appending(component: "file")
                try await subject.writeText("tuist", at: path)

                // When
                let size = try await subject.fileSizeInBytes(at: path)

                // Then
                XCTAssertEqual(size, 5)
            }
        }

        func test_fileSizeInBytes_returnsNil_when_theFileDoesntExist() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let path = temporaryDirectory.appending(component: "file")

                // When
                let size = try await subject.fileSizeInBytes(at: path)

                // Then
                XCTAssertNil(size)
            }
        }

        func test_fileMetadata_when_fileAbsent() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let path = temporaryDirectory.appending(component: "file")

                // When
                let modificationDate = try await subject.fileMetadata(at: path)

                // Then
                XCTAssertNil(modificationDate)
            }
        }

        func test_fileMetadata_when_filePresent() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let path = temporaryDirectory.appending(component: "file")
                try await subject.touch(path)

                // When
                let metadata = try await subject.fileMetadata(at: path)

                // Then
                XCTAssertNotNil(metadata?.lastModificationDate)
            }
        }

        func test_setFileTimes_modificationDate() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let path = temporaryDirectory.appending(component: "file")
                try await subject.touch(path)
                let pastDate = Date(timeIntervalSince1970: 1_000_000)

                // When
                try await subject.setFileTimes(of: path, lastAccessDate: nil, lastModificationDate: pastDate)

                // Then
                let metadata = try await subject.fileMetadata(at: path)
                XCTAssertEqual(
                    metadata?.lastModificationDate.timeIntervalSince1970 ?? 0,
                    pastDate.timeIntervalSince1970,
                    accuracy: 1.0
                )
            }
        }

        func test_replace_replaces_when_replacingPathIsADirectory_and_targetDirectoryIsAbsent() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let replacedPath = temporaryDirectory.appending(component: "replaced")
                let replacingPath = temporaryDirectory.appending(component: "replacing")
                try await subject.makeDirectory(at: replacingPath)
                let replacingFilePath = replacingPath.appending(component: "file")
                try await subject.touch(replacingFilePath)

                // When
                try await subject.replace(replacedPath, with: replacingPath)

                // Then
                let exists = try await subject.exists(replacedPath.appending(component: "file"))
                XCTAssertTrue(exists)
            }
        }

        func test_replace_replaces_when_replacingPathIsADirectory_and_targetDirectoryIsPresent() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let replacedPath = temporaryDirectory.appending(component: "replaced")
                let replacingPath = temporaryDirectory.appending(component: "replacing")
                try await subject.makeDirectory(at: replacedPath)
                try await subject.makeDirectory(at: replacingPath)
                let replacingFilePath = replacingPath.appending(component: "file")
                try await subject.touch(replacingFilePath)

                // When
                try await subject.replace(replacedPath, with: replacingPath)

                // Then
                let exists = try await subject.exists(replacedPath.appending(component: "file"))
                XCTAssertTrue(exists)
            }
        }

        func test_replace_replaces_when_replacedDirectoryIsNonEmpty() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let replacedPath = temporaryDirectory.appending(component: "replaced")
                let replacingPath = temporaryDirectory.appending(component: "replacing")
                try await subject.makeDirectory(at: replacedPath)
                try await subject.touch(replacedPath.appending(component: "stale"))
                try await subject.makeDirectory(at: replacingPath)
                try await subject.touch(replacingPath.appending(component: "fresh"))

                // When
                try await subject.replace(replacedPath, with: replacingPath)

                // Then
                let freshExists = try await subject.exists(replacedPath.appending(component: "fresh"))
                let staleExists = try await subject.exists(replacedPath.appending(component: "stale"))
                XCTAssertTrue(freshExists)
                XCTAssertFalse(staleExists)
            }
        }

        func test_replace_replaces_when_replacingPathDoesntExist() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let replacedPath = temporaryDirectory.appending(component: "replaced")
                let replacingPath = temporaryDirectory.appending(component: "replacing")
                try await subject.makeDirectory(at: replacedPath)
                try await subject.makeDirectory(at: replacingPath)
                let replacingFilePath = replacingPath.appending(component: "file")
                let replacedFilePath = replacedPath.appending(component: "file")

                // When
                var _error: FileSystemError?
                do {
                    try await subject.replace(replacedFilePath, with: replacingFilePath)
                } catch {
                    _error = error as? FileSystemError
                }

                // Then
                XCTAssertEqual(
                    _error,
                    FileSystemError.replacingItemAbsent(replacingPath: replacingFilePath, replacedPath: replacedFilePath)
                )
            }
        }

        func test_replace_createsTheReplacedPathParentDirectoryIfAbsent() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let replacedPath = temporaryDirectory.appending(component: "replaced")
                let replacingPath = temporaryDirectory.appending(component: "replacing")
                try await subject.makeDirectory(at: replacingPath)
                let replacingFilePath = replacingPath.appending(component: "file")
                let replacedFilePath = replacedPath.appending(component: "file")
                try await subject.touch(replacingFilePath)

                // When
                try await subject.replace(replacedFilePath, with: replacingFilePath)

                // Then
                let exists = try await subject.exists(replacedFilePath)
                XCTAssertTrue(exists)
            }
        }

        func test_copy_copiesASourceItemToATargetPath() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let fromPath = temporaryDirectory.appending(component: "from")
                let toPath = temporaryDirectory.appending(component: "to")
                try await subject.touch(fromPath)

                // When
                try await subject.copy(fromPath, to: toPath)

                // Then
                let exists = try await subject.exists(toPath)
                XCTAssertTrue(exists)
            }
        }

        func test_copy_createsTargetParentDirectoriesIfNeeded() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let fromPath = temporaryDirectory.appending(component: "from")
                let toPath = temporaryDirectory.appending(components: ["directory", "to"])
                try await subject.touch(fromPath)

                // When
                try await subject.copy(fromPath, to: toPath)

                // Then
                let exists = try await subject.exists(toPath)
                XCTAssertTrue(exists)
            }
        }

        func test_copy_errorsIfTheSourceItemDoesntExist() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let fromPath = temporaryDirectory.appending(component: "from")
                let toPath = temporaryDirectory.appending(component: "to")

                // When
                var _error: FileSystemError?
                do {
                    try await subject.copy(fromPath, to: toPath)
                } catch {
                    _error = error as? FileSystemError
                }

                // Then
                XCTAssertEqual(_error, FileSystemError.copiedItemAbsent(copiedPath: fromPath, intoPath: toPath))
            }
        }

        func test_locateTraversingUp_whenAnItemIsFound() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let fileToLookUp = temporaryDirectory.appending(component: "FileSystem.swift")
                try await self.subject.touch(fileToLookUp)
                let veryNestedDirectory = temporaryDirectory.appending(components: ["first", "second", "third"])

                // When
                let got = try await subject.locateTraversingUp(
                    from: veryNestedDirectory,
                    relativePath: try RelativePath(validating: "FileSystem.swift")
                )

                // Then
                XCTAssertEqual(got, fileToLookUp)
            }
        }

        func test_locateTraversingUp_whenAnItemIsNotFound() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let veryNestedDirectory = temporaryDirectory.appending(components: ["first", "second", "third"])

                // When
                let got = try await subject.locateTraversingUp(
                    from: veryNestedDirectory,
                    relativePath: try RelativePath(validating: "FileSystem.swift")
                )

                // Then
                XCTAssertNil(got)
            }
        }

        // Symbolic link tests are skipped on Windows because symlinks require elevated permissions
        #if !os(Windows)
            func test_createSymbolicLink() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let filePath = temporaryDirectory.appending(component: "file")
                    let symbolicLinkPath = temporaryDirectory.appending(component: "symbolic")
                    try await subject.touch(filePath)

                    // When
                    try await subject.createSymbolicLink(from: symbolicLinkPath, to: filePath)
                    let got = try await subject.resolveSymbolicLink(symbolicLinkPath)

                    // Then
                    XCTAssertEqual(got, filePath)
                }
            }

            func test_createSymbolicLink_whenTheSymbolicLinkDoesntExist() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let filePath = temporaryDirectory.appending(component: "file")
                    let symbolicLinkPath = temporaryDirectory.appending(component: "symbolic")
                    try await subject.touch(filePath)

                    // When
                    var _error: FileSystemError?
                    do {
                        _ = try await subject.resolveSymbolicLink(symbolicLinkPath)
                    } catch {
                        _error = error as? FileSystemError
                    }

                    // Then
                    XCTAssertEqual(_error, FileSystemError.absentSymbolicLink(symbolicLinkPath))
                }
            }

            func test_resolveSymbolicLink_whenTheDestinationIsRelative() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let symbolicPath = temporaryDirectory.appending(component: "symbolic")
                    let destinationPath = temporaryDirectory.appending(component: "destination")
                    try await subject.touch(destinationPath)
                    try await subject.createSymbolicLink(from: symbolicPath, to: RelativePath(validating: "destination"))

                    // When
                    let got = try await subject.resolveSymbolicLink(symbolicPath)

                    // Then
                    XCTAssertEqual(got, destinationPath)
                }
            }

            func test_resolveSymbolicLink_whenThePathIsNotASymbolicLink() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let directoryPath = temporaryDirectory.appending(component: "symbolic")
                    try await subject.makeDirectory(at: directoryPath)

                    // When
                    let got = try await subject.resolveSymbolicLink(directoryPath)

                    // Then
                    XCTAssertEqual(got, directoryPath)
                }
            }
        #endif

        #if !os(Windows)
            func test_zipping() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let filePath = temporaryDirectory.appending(component: "file")
                    let zipPath = temporaryDirectory.appending(component: "file.zip")
                    let unzippedPath = temporaryDirectory.appending(component: "unzipped")
                    try await subject.makeDirectory(at: unzippedPath)
                    try await subject.touch(filePath)

                    // When
                    try await subject.zipFileOrDirectoryContent(at: filePath, to: zipPath)
                    try await subject.unzip(zipPath, to: unzippedPath)

                    // Then
                    let exists = try await subject.exists(unzippedPath.appending(component: "file"))
                    XCTAssertTrue(exists)
                }
            }

            func test_zipping_withoutACompressionMethod_storesTheContent() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let directoryPath = temporaryDirectory.appending(component: "directory")
                    let zipPath = temporaryDirectory.appending(component: "directory.zip")
                    try await subject.makeDirectory(at: directoryPath)
                    let content = String(repeating: "compressible content ", count: 20000)
                    try await subject.writeText(content, at: directoryPath.appending(component: "file"))

                    // When
                    try await subject.zipFileOrDirectoryContent(at: directoryPath, to: zipPath)

                    // Then
                    let zipSize = try await subject.fileMetadata(at: zipPath)?.size ?? 0
                    XCTAssertGreaterThan(zipSize, Int64(content.utf8.count))
                }
            }

            func test_zipping_withDeflate_roundTripsDirectoriesSymlinksAndPermissions() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let bundlePath = temporaryDirectory.appending(component: "App.app")
                    let zipPath = temporaryDirectory.appending(component: "App.zip")
                    let unzippedPath = temporaryDirectory.appending(component: "unzipped")
                    try await subject.makeDirectory(at: bundlePath.appending(component: "Frameworks"))
                    try await subject.makeDirectory(at: unzippedPath)
                    let content = String(repeating: "executable payload ", count: 5000)
                    try await subject.writeText(content, at: bundlePath.appending(component: "App"))
                    try FileManager.default.setAttributes(
                        [.posixPermissions: 0o755],
                        ofItemAtPath: bundlePath.appending(component: "App").pathString
                    )
                    try await subject.touch(bundlePath.appending(component: "Empty"))
                    try await subject.writeText("ü", at: bundlePath.appending(component: "Ünïcödé.txt"))
                    try FileManager.default.createSymbolicLink(
                        atPath: bundlePath.appending(component: "Current").pathString,
                        withDestinationPath: "Frameworks"
                    )

                    // When
                    try await subject.zipFileOrDirectoryContent(at: bundlePath, to: zipPath, compressionMethod: .deflate)
                    try await subject.unzip(zipPath, to: unzippedPath)

                    // Then
                    let unzippedContent = try await subject.readTextFile(at: unzippedPath.appending(component: "App"))
                    XCTAssertEqual(unzippedContent, content)
                    let unicodeContent = try await subject.readTextFile(at: unzippedPath.appending(component: "Ünïcödé.txt"))
                    XCTAssertEqual(unicodeContent, "ü")
                    let emptyExists = try await subject.exists(unzippedPath.appending(component: "Empty"))
                    XCTAssertTrue(emptyExists)
                    let frameworksExists = try await subject.exists(
                        unzippedPath.appending(component: "Frameworks"),
                        isDirectory: true
                    )
                    XCTAssertTrue(frameworksExists)
                    let permissions = try FileManager.default
                        .attributesOfItem(atPath: unzippedPath.appending(component: "App").pathString)[.posixPermissions]
                        as? NSNumber
                    XCTAssertEqual(permissions?.uint16Value, 0o755)
                    let linkPath = unzippedPath.appending(component: "Current").pathString
                    let linkType = try FileManager.default.attributesOfItem(atPath: linkPath)[.type] as? FileAttributeType
                    XCTAssertEqual(linkType, .typeSymbolicLink)
                    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: linkPath), "Frameworks")
                }
            }

            func test_zipping_withDeflate_zipsASingleFile() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let filePath = temporaryDirectory.appending(component: "file.txt")
                    let zipPath = temporaryDirectory.appending(component: "file.zip")
                    let unzippedPath = temporaryDirectory.appending(component: "unzipped")
                    try await subject.makeDirectory(at: unzippedPath)
                    let content = String(repeating: "single file payload ", count: 5000)
                    try await subject.writeText(content, at: filePath)

                    // When
                    try await subject.zipFileOrDirectoryContent(at: filePath, to: zipPath, compressionMethod: .deflate)
                    try await subject.unzip(zipPath, to: unzippedPath)

                    // Then
                    let unzippedContent = try await subject.readTextFile(at: unzippedPath.appending(component: "file.txt"))
                    XCTAssertEqual(unzippedContent, content)
                }
            }

            func test_zipping_withDeflate_compressesTheContent() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let directoryPath = temporaryDirectory.appending(component: "directory")
                    let zipPath = temporaryDirectory.appending(component: "directory.zip")
                    let unzippedPath = temporaryDirectory.appending(component: "unzipped")
                    try await subject.makeDirectory(at: directoryPath)
                    try await subject.makeDirectory(at: unzippedPath)
                    let content = String(repeating: "compressible content ", count: 20000)
                    try await subject.writeText(content, at: directoryPath.appending(component: "file"))

                    // When
                    try await subject.zipFileOrDirectoryContent(at: directoryPath, to: zipPath, compressionMethod: .deflate)
                    try await subject.unzip(zipPath, to: unzippedPath)

                    // Then
                    let zipSize = try await subject.fileMetadata(at: zipPath)?.size ?? 0
                    XCTAssertLessThan(zipSize, Int64(content.utf8.count) / 2)
                    let unzippedContent = try await subject.readTextFile(at: unzippedPath.appending(component: "file"))
                    XCTAssertEqual(unzippedContent, content)
                }
            }
        #endif

        func test_glob_component_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let firstDirectory = temporaryDirectory.appending(component: "first")
                let firstSourceFile = firstDirectory.appending(component: "first.swift")

                try await subject.makeDirectory(at: firstDirectory)
                try await subject.touch(firstSourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["first/*.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [firstSourceFile])
            }
        }

        func test_glob_nested_component_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let firstSourceFile = temporaryDirectory.appending(component: "first.swift")

                try await subject.touch(firstSourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["*.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [firstSourceFile])
            }
        }

        // The following behavior works correctly only on Apple environments due to discrepancies in the `Foundation`
        // implementation.
        #if !os(Linux)
            func test_glob_when_recursive_glob_with_file_being_in_the_base_directory() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let temporaryDirectory = try AbsolutePath(validating: temporaryDirectory.pathString.replacingOccurrences(
                        of: "/private",
                        with: ""
                    ))
                    let firstSourceFile = temporaryDirectory.appending(component: "first.swift")

                    try await subject.touch(firstSourceFile)

                    // When
                    let got = try await subject.glob(
                        directory: temporaryDirectory,
                        include: ["*.swift"]
                    )
                    .collect()
                    .sorted()

                    // Then
                    XCTAssertEqual(got, [firstSourceFile])
                }
            }
        #endif

        func test_glob_with_nested_directories() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let topFile = temporaryDirectory.appending(component: "top.swift")
                let firstDirectory = temporaryDirectory.appending(component: "first")
                let firstSourceFile = firstDirectory.appending(component: "first.swift")
                let secondDirectory = firstDirectory.appending(component: "second")
                let secondSourceFile = firstDirectory.appending(component: "second.swift")

                try await subject.touch(topFile)
                try await subject.makeDirectory(at: secondDirectory)
                try await subject.touch(firstSourceFile)
                try await subject.touch(secondSourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**/*.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [firstSourceFile, secondSourceFile, topFile])
            }
        }

        func test_glob_with_file_in_a_nested_directory_with_a_component_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let firstDirectory = temporaryDirectory.appending(component: "first")
                let firstSourceFile = firstDirectory.appending(component: "first.swift")

                try await subject.makeDirectory(at: firstDirectory)
                try await subject.touch(firstSourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["*/*.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [firstSourceFile])
            }
        }

        func test_glob_with_file_and_only_a_directory_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let firstSourceFile = temporaryDirectory.appending(component: "first.swift")
                try await subject.touch(firstSourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [firstSourceFile])
            }
        }

        func test_glob_with_file_with_a_space_and_only_a_directory_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let sourceFile = temporaryDirectory.appending(component: "first plus.swift")
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_file_with_a_special_character_and_only_a_directory_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let sourceFile = temporaryDirectory.appending(component: "firstµplus.swift")
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_hash_character_in_directory_name() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given: A directory with a # character in its name (common in Azure AD usernames)
                let directory = temporaryDirectory.appending(component: "user#EXT#@domain")
                try await subject.makeDirectory(at: directory)
                let sourceFile = directory.appending(component: "file.swift")
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: directory,
                    include: ["**"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_path_wildcard_and_a_constant_file_name() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directory = temporaryDirectory.appending(component: "first")
                let sourceFile = directory.appending(component: "first.swift")

                try await subject.makeDirectory(at: directory)
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**/first.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_file_in_a_directory_with_a_space() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directory = temporaryDirectory.appending(component: "directory with a space")
                let sourceFile = directory.appending(component: "first.swift")
                try await subject.makeDirectory(at: directory)
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: directory,
                    include: ["*.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_file_extension_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directory = temporaryDirectory.appending(component: "directory")
                let sourceFile = directory.appending(component: "first.swift")
                try await subject.makeDirectory(at: directory)
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: directory,
                    include: ["first.*"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_hidden_file_and_extension_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directory = temporaryDirectory.appending(component: "directory")
                let sourceFile = directory.appending(component: ".hidden.swift")
                try await subject.makeDirectory(at: directory)
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: directory,
                    include: [".*.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_constant_file() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directory = temporaryDirectory.appending(component: "directory")
                let sourceFile = directory.appending(component: "first.swift")
                try await subject.makeDirectory(at: directory)
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: directory,
                    include: ["first.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_path_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directory = temporaryDirectory.appending(component: "directory")
                let sourceFile = directory.appending(component: "first.swift")
                try await subject.makeDirectory(at: directory)
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: directory,
                    include: ["**/first.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [sourceFile])
            }
        }

        func test_glob_with_nested_files_and_only_a_directory_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let firstDirectory = temporaryDirectory.appending(component: "first")
                let secondDirectory = firstDirectory.appending(component: "second")
                let sourceFile = firstDirectory.appending(component: "file.swift")
                try await subject.makeDirectory(at: secondDirectory)
                try await subject.touch(sourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [firstDirectory, sourceFile, secondDirectory])
            }
        }

        func test_glob_with_nested_files_and_only_a_directory_wildcard_when_ds_store_is_present() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let firstDirectory = temporaryDirectory.appending(component: "first")
                let secondDirectory = firstDirectory.appending(component: "second")
                let sourceFile = firstDirectory.appending(component: "file.swift")
                try await subject.makeDirectory(at: secondDirectory)
                try await subject.touch(sourceFile)
                try await subject.touch(firstDirectory.appending(component: ".DS_Store"))
                try await subject.touch(secondDirectory.appending(component: ".DS_Store"))

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [firstDirectory, sourceFile, secondDirectory])
            }
        }

        func test_glob_with_nested_files_and_only_a_directory_wildcard_when_git_keep_is_present() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let firstDirectory = temporaryDirectory.appending(component: "first")
                let secondDirectory = firstDirectory.appending(component: "second")
                let sourceFile = firstDirectory.appending(component: "file.swift")
                try await subject.makeDirectory(at: secondDirectory)
                try await subject.touch(sourceFile)
                try await subject.touch(firstDirectory.appending(component: ".gitkeep"))
                try await subject.touch(secondDirectory.appending(component: ".gitkeep"))

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [firstDirectory, sourceFile, secondDirectory])
            }
        }

        // Glob tests involving symlinks are skipped on Windows because symlinks require elevated permissions
        #if !os(Windows)
            func test_glob_with_symlink_and_only_a_directory_wildcard() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let firstDirectory = temporaryDirectory.appending(component: "first")
                    let symlink = firstDirectory.appending(component: "symlink")
                    let secondDirectory = temporaryDirectory.appending(component: "second")
                    let sourceFile = secondDirectory.appending(component: "file.swift")
                    let symlinkSourceFilePath = symlink.appending(component: "file.swift")
                    try await subject.makeDirectory(at: firstDirectory)
                    try await subject.makeDirectory(at: secondDirectory)
                    try await subject.touch(sourceFile)
                    try await subject.createSymbolicLink(from: symlink, to: secondDirectory)

                    // When
                    let got = try await subject.glob(
                        directory: firstDirectory,
                        include: ["**/*.swift"]
                    )
                    .collect()
                    .sorted()

                    // Then
                    XCTAssertEqual(got, [symlinkSourceFilePath])
                }
            }

            func test_glob_with_symlink_as_base_url() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let symlink = temporaryDirectory.appending(component: "symlink")
                    let firstDirectory = temporaryDirectory.appending(component: "first")
                    let sourceFile = firstDirectory.appending(component: "file.swift")
                    let symlinkSourceFilePath = symlink.appending(component: "file.swift")
                    try await subject.makeDirectory(at: firstDirectory)
                    try await subject.touch(sourceFile)
                    try await subject.createSymbolicLink(from: symlink, to: firstDirectory)

                    // When
                    let got = try await subject.glob(
                        directory: symlink,
                        include: ["*.swift"]
                    )
                    .collect()
                    .sorted()

                    // Then
                    XCTAssertEqual(got, [symlinkSourceFilePath])
                }
            }

            func test_glob_with_relative_symlink() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let frameworkDir = temporaryDirectory.appending(component: "Framework")
                    let sourceDir = frameworkDir.appending(component: "Source")
                    let spmResourcesDir = sourceDir.appending(component: "SwiftPackageResources")
                    let modelSymLinkPath = spmResourcesDir.appending(component: "MyModel.xcdatamodeld")

                    let actualResourcesDir = frameworkDir.appending(component: "Resources")
                    let actualModelPath = actualResourcesDir.appending(component: "MyModel.xcdatamodeld")
                    let versionPath = actualModelPath.appending(component: "MyModel_0.xcdatamodel")

                    try await subject.makeDirectory(at: spmResourcesDir)
                    try await subject.makeDirectory(at: actualResourcesDir)
                    try await subject.makeDirectory(at: actualModelPath)
                    try await subject.touch(versionPath)

                    let relativeActualModelPath = try RelativePath(validating: "../../Resources/MyModel.xcdatamodeld")
                    try await subject.createSymbolicLink(from: modelSymLinkPath, to: relativeActualModelPath)

                    // When
                    let got = try await subject.glob(
                        directory: modelSymLinkPath,
                        include: ["*.xcdatamodel"]
                    )
                    .collect()
                    .sorted()

                    // Then
                    XCTAssertEqual(got.count, 1)
                    XCTAssertEqual(got.map(\.basename), [versionPath.basename])
                }
            }

            func test_glob_with_relative_directory_symlink() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let frameworkDir = temporaryDirectory.appending(component: "MyFramework")
                    let testsDir = temporaryDirectory.appending(component: "Tests")
                    let customSQLiteDir = testsDir.appending(component: "CustomSQLite")

                    let myStructPath = frameworkDir.appending(component: "MyStruct.swift")

                    try await subject.makeDirectory(at: frameworkDir)
                    try await subject.makeDirectory(at: customSQLiteDir)
                    try await subject.touch(myStructPath)

                    let rootDirSymLinkPath = customSQLiteDir.appending(component: "MyFramework")
                    let relativeRootDirPath = try RelativePath(validating: "../..")
                    try await subject.createSymbolicLink(from: rootDirSymLinkPath, to: relativeRootDirPath)

                    // When
                    let got = try await subject.glob(
                        directory: temporaryDirectory,
                        include: ["**/*.swift"]
                    )
                    .collect()
                    .sorted()

                    // Then
                    XCTAssertEqual(got.count, 1)
                    XCTAssertEqual(got.map(\.basename), [myStructPath.basename])
                }
            }

            func test_glob_reports_every_symlink_to_the_same_directory_deterministically() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given: a directory reachable directly and through several links in sibling directories, so the
                    // concurrent walk reaches it in a different order on every run.
                    let targetDirectory = temporaryDirectory.appending(component: "target")
                    let sourceFile = targetDirectory.appending(components: "nested", "file.swift")
                    try await subject.makeDirectory(at: sourceFile.parentDirectory)
                    try await subject.touch(sourceFile)
                    var expected = [sourceFile]
                    for index in 0 ..< 5 {
                        let link = temporaryDirectory.appending(components: "links\(index)", "link")
                        try await subject.makeDirectory(at: link.parentDirectory)
                        try await subject.createSymbolicLink(from: link, to: targetDirectory)
                        expected.append(link.appending(components: "nested", "file.swift"))
                    }

                    // When
                    var results: Set<[AbsolutePath]> = []
                    for _ in 0 ..< 20 {
                        try await results.insert(
                            subject.glob(directory: temporaryDirectory, include: ["**/*.swift"]).collect().sorted()
                        )
                    }

                    // Then
                    XCTAssertEqual(results, [expected.sorted()])
                }
            }

            func test_glob_matches_a_pattern_naming_one_of_several_symlinks_to_the_same_directory() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let sharedDirectory = temporaryDirectory.appending(component: "shared")
                    try await subject.makeDirectory(at: sharedDirectory)
                    try await subject.touch(sharedDirectory.appending(component: "Header.h"))
                    let publicLink = temporaryDirectory.appending(components: "Headers", "Public", "Module")
                    let privateLink = temporaryDirectory.appending(components: "Headers", "Private", "Module")
                    try await subject.makeDirectory(at: publicLink.parentDirectory)
                    try await subject.makeDirectory(at: privateLink.parentDirectory)
                    try await subject.createSymbolicLink(from: publicLink, to: sharedDirectory)
                    try await subject.createSymbolicLink(from: privateLink, to: sharedDirectory)

                    // When
                    let got = try await subject.glob(
                        directory: temporaryDirectory,
                        include: ["**/Private/Module/*.h"]
                    )
                    .collect()

                    // Then
                    XCTAssertEqual(got, [privateLink.appending(component: "Header.h")])
                }
            }

            func test_glob_with_exclude_does_not_descend_into_an_excluded_directory() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let sourceFile = temporaryDirectory.appending(components: "Sources", "file.swift")
                    let derivedDirectory = temporaryDirectory.appending(components: "Derived", "FrameworkSearchPaths")
                    let derivedFile = derivedDirectory.appending(component: "derived.swift")
                    let otherDerivedFile = temporaryDirectory.appending(components: "Derived", "other.swift")
                    let linkedDirectory = temporaryDirectory.appending(component: "linked")
                    let linkedFile = linkedDirectory.appending(component: "linked.swift")
                    try await subject.makeDirectory(at: sourceFile.parentDirectory)
                    try await subject.makeDirectory(at: derivedDirectory)
                    try await subject.makeDirectory(at: linkedDirectory)
                    try await subject.touch(sourceFile)
                    try await subject.touch(derivedFile)
                    try await subject.touch(otherDerivedFile)
                    try await subject.touch(linkedFile)
                    try await subject.createSymbolicLink(
                        from: derivedDirectory.appending(component: "link"),
                        to: linkedDirectory
                    )

                    // When
                    let got = try await subject.glob(
                        directory: temporaryDirectory,
                        include: ["**/*.swift"],
                        exclude: ["**/Derived/FrameworkSearchPaths"]
                    )
                    .collect()
                    .sorted()

                    // Then
                    XCTAssertEqual(got, [otherDerivedFile, sourceFile, linkedFile].sorted())
                }
            }
        #endif

        func test_glob_with_exclude_relative_to_the_base_directory_when_the_include_has_a_constant_prefix() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let projectFile = temporaryDirectory.appending(components: "Projects", "App", "Project.swift")
                let derivedProjectFile = temporaryDirectory.appending(
                    components: "Projects", "App", "Derived", "FrameworkSearchPaths", "Project.swift"
                )
                try await subject.makeDirectory(at: projectFile.parentDirectory)
                try await subject.makeDirectory(at: derivedProjectFile.parentDirectory)
                try await subject.touch(projectFile)
                try await subject.touch(derivedProjectFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["Projects/**/Project.swift"],
                    exclude: ["Projects/*/Derived/FrameworkSearchPaths"]
                )
                .collect()

                // Then
                XCTAssertEqual(got, [projectFile])
            }
        }

        func test_glob_with_exclude_matching_the_include_search_root_or_one_of_its_ancestors() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let derivedFile = temporaryDirectory.appending(components: "Derived", "Sources", "file.swift")
                try await subject.makeDirectory(at: derivedFile.parentDirectory)
                try await subject.touch(derivedFile)

                // When
                let gotRoot = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["Derived/**/*.swift"],
                    exclude: ["Derived"]
                )
                .collect()
                let gotAncestor = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["Derived/Sources/**/*.swift"],
                    exclude: ["**/Derived"]
                )
                .collect()

                // Then
                XCTAssertEqual(gotRoot, [])
                XCTAssertEqual(gotAncestor, [])
            }
        }

        func test_glob_with_exclude_matching_a_constant_include() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let generatedFile = temporaryDirectory.appending(components: "Sources", "Generated.swift")
                let dsStore = temporaryDirectory.appending(components: "Sources", ".DS_Store")
                try await subject.makeDirectory(at: generatedFile.parentDirectory)
                try await subject.touch(generatedFile)
                try await subject.touch(dsStore)

                // When
                let gotGenerated = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["Sources/Generated.swift"],
                    exclude: ["**/Generated.swift"]
                )
                .collect()
                let gotDSStore = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["Sources/.DS_Store"]
                )
                .collect()

                // Then
                XCTAssertEqual(gotGenerated, [])
                XCTAssertEqual(gotDSStore, [])
            }
        }

        func test_glob_with_double_directory_wildcard() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let firstDirectory = temporaryDirectory.appending(component: "first")
                let firstSourceFile = firstDirectory.appending(component: "first.swift")
                let secondDirectory = firstDirectory.appending(component: "second")
                let secondSourceFile = secondDirectory.appending(component: "second.swift")
                let thirdDirectory = secondDirectory.appending(component: "third")
                let thirdSourceFile = thirdDirectory.appending(component: "third.swift")
                let fourthDirectory = thirdDirectory.appending(component: "fourth")
                let fourthSourceFile = fourthDirectory.appending(component: "fourth.swift")

                try await subject.makeDirectory(at: fourthDirectory)
                try await subject.touch(firstSourceFile)
                try await subject.touch(secondSourceFile)
                try await subject.touch(thirdSourceFile)
                try await subject.touch(fourthSourceFile)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["first/**/third/**/*.swift"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [fourthSourceFile, thirdSourceFile])
            }
        }

        func test_glob_with_extension_group() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let swiftSourceFile = temporaryDirectory.appending(component: "file.swift")
                let cppSourceFile = temporaryDirectory.appending(component: "file.cpp")
                let jsSourceFile = temporaryDirectory.appending(component: "file.js")
                try await subject.touch(swiftSourceFile)
                try await subject.touch(cppSourceFile)
                try await subject.touch(jsSourceFile)

                // When
                let got = try await subject.glob(directory: temporaryDirectory, include: ["*.{swift,cpp}"])
                    .collect()
                    .sorted()

                // Then
                XCTAssertEqual(
                    got,
                    [
                        cppSourceFile,
                        swiftSourceFile,
                    ]
                )
            }
        }

        func test_glob_returns_a_path_matching_several_include_patterns_once() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let topLevelHeader = temporaryDirectory.appending(component: "top.h")
                let nestedHeader = temporaryDirectory.appending(components: "nested", "nested.hpp")
                try await subject.makeDirectory(at: nestedHeader.parentDirectory)
                try await subject.touch(topLevelHeader)
                try await subject.touch(nestedHeader)

                // When
                let got = try await subject.glob(
                    directory: temporaryDirectory,
                    include: ["**/*.{h,hpp}", "*.h"]
                )
                .collect()
                .sorted()

                // Then
                XCTAssertEqual(got, [nestedHeader, topLevelHeader])
            }
        }

        #if !os(Windows)
            func test_glob_without_path_wildcards_does_not_descend_below_the_depth_the_pattern_can_match() async throws {
                try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                    // Given
                    let framework = temporaryDirectory.appending(components: "ios-arm64", "Framework.framework")
                    let nestedFramework = framework.appending(components: "Frameworks", "Nested.framework")
                    let unreadableHeaders = framework.appending(components: "Headers", "Unreadable")
                    try await subject.makeDirectory(at: nestedFramework)
                    try await subject.makeDirectory(at: unreadableHeaders)
                    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableHeaders.pathString)
                    defer {
                        try? FileManager.default.setAttributes(
                            [.posixPermissions: 0o755],
                            ofItemAtPath: unreadableHeaders.pathString
                        )
                    }

                    // When
                    let got = try await subject.glob(directory: temporaryDirectory, include: ["*/*.framework"])
                        .collect()

                    // Then
                    XCTAssertEqual(got, [framework])
                }
            }
        #endif

        func test_remove_file() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let file = temporaryDirectory.appending(component: "test")
                try await subject.touch(file)

                // When
                try await subject.remove(file)

                // Then
                let exists = try await subject.exists(file)
                XCTAssertFalse(exists)
            }
        }

        func test_remove_non_existing_file() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let file = temporaryDirectory.appending(component: "test")

                // When / Then
                try await subject.remove(file)
            }
        }

        func test_remove_directory_with_files() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let directory = temporaryDirectory.appending(component: "directory")
                let nestedDirectory = directory.appending(component: "nested")
                let file = nestedDirectory.appending(component: "test")
                try await subject.makeDirectory(at: nestedDirectory)
                try await subject.touch(file)

                // When
                try await subject.remove(directory)

                // Then
                let directoryExists = try await subject.exists(directory)
                let nestedDirectoryExists = try await subject.exists(nestedDirectory)
                let fileExists = try await subject.exists(file)
                XCTAssertFalse(directoryExists)
                XCTAssertFalse(nestedDirectoryExists)
                XCTAssertFalse(fileExists)
            }
        }

        func test_get_contents_of_directory() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let file1 = temporaryDirectory.appending(component: "readme.md")
                let file2 = temporaryDirectory.appending(component: "foo")
                let nestedDirectory = temporaryDirectory.appending(component: "nested")
                let nestedFile = nestedDirectory.appending(component: "test")
                try await subject.touch(file1)
                try await subject.touch(file2)
                try await subject.makeDirectory(at: nestedDirectory)
                try await subject.touch(nestedFile)

                // When
                let contents = try await subject.contentsOfDirectory(temporaryDirectory)

                // Then
                let fileNames = contents.map(\.basename)
                XCTAssertEqual(fileNames.sorted(), ["foo", "nested", "readme.md"])
            }
        }

        func test_touch_createsFileVisibleToFoundation() async throws {
            try await subject.runInTemporaryDirectory(prefix: "FileSystem") { temporaryDirectory in
                // Given
                let filePath = temporaryDirectory.appending(component: "test.log")

                // When
                try await subject.touch(filePath)

                // Then: The file should be immediately visible to Foundation APIs
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: filePath.pathString),
                    "File created by touch should be visible to FileManager.fileExists"
                )

                // And: Foundation's FileHandle should be able to open it for writing
                XCTAssertNoThrow(
                    try FileHandle(forWritingTo: URL(fileURLWithPath: filePath.pathString)),
                    "File created by touch should be openable by Foundation's FileHandle"
                )
            }
        }
    }
#endif
