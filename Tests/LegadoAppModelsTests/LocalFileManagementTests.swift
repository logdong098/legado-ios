import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct LocalFileManagementTests {
    @Test func pickedTXTImportsButJSONFilesCannotBecomeLocalBooks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = [
            ("小说.TXT", "第一章 开始\n本地小说的正文"),
            ("书源.json", #"{"bookSourceName":"书源"}"#),
            ("大写书源.JSON", #"{"bookSourceName":"书源"}"#)
        ]
        let files = try inputs.map { name, text in
            let url = root.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return LocalBookImportFile(url: url)
        }
        let model = BookLibraryModel(repository: InMemoryBookRepository(),
                                     localDirectory: root.appendingPathComponent("managed"),
                                     chapterRepository: InMemoryBookChapterRepository())
        await model.load()

        await model.importPickedLocalFiles(files)

        let book = try #require(model.books.first)
        #expect(model.books.count == 1)
        #expect(book.origin == "local")
        #expect(book.originName == "小说.TXT")
        #expect(model.errorMessage?.contains("书源.json") == true)
        #expect(model.errorMessage?.contains("大写书源.JSON") == true)
        #expect(try await model.localFiles.list().count == 1)
        let imported = try #require(URL(string: book.bookUrl))
        #expect(try Data(contentsOf: imported) == Data(inputs[0].1.utf8))
    }

    private func fixture(fails: Bool = false) async throws -> (URL, Book, BookLibraryModel) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("原文件.txt")
        try "第一章 开始\n正文".write(to: file, atomically: true, encoding: .utf8)
        var book = Book(bookUrl: file.absoluteString, name: "原书名", origin: "local")
        book.originName = file.lastPathComponent
        book.durChapterIndex = 2
        book.durChapterTitle = "第三章"
        book.durChapterPos = 42
        book.group = 8
        let repository: any BookRepository = fails ? FileOperationFailingRepository(books: [book]) : InMemoryBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository, localDirectory: root, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        return (root, book, model)
    }

    @Test func renamingFileRetargetsShelfAndPreservesTitleAndReadingState() async throws {
        let (root, original, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await model.renameLocalFile(at: URL(string: original.bookUrl)!, to: "新文件")
        let book = try #require(model.books.first)
        #expect(book.bookUrl == root.appendingPathComponent("新文件.txt").absoluteString)
        #expect(book.originName == "新文件.txt")
        #expect(book.name == original.name)
        #expect(book.durChapterIndex == 2 && book.durChapterPos == 42 && book.group == 8)
        #expect(FileManager.default.fileExists(atPath: URL(string: book.bookUrl)!.path))
        #expect(!FileManager.default.fileExists(atPath: URL(string: original.bookUrl)!.path))
    }

    @Test func failedShelfSaveRestoresRenamedFileAndShelf() async throws {
        let (root, book, model) = try await fixture(fails: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: (any Error).self) { try await model.renameLocalFile(at: URL(string: book.bookUrl)!, to: "新文件") }
        #expect(model.books == [book])
        #expect(FileManager.default.fileExists(atPath: URL(string: book.bookUrl)!.path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("新文件.txt").path))
    }

    @Test func failedShelfSaveRestoresDeletedFileBytes() async throws {
        let (root, book, model) = try await fixture(fails: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = URL(string: book.bookUrl)!
        let data = try Data(contentsOf: file)
        await #expect(throws: (any Error).self) { try await model.deleteLocalFile(at: file) }
        #expect(model.books == [book])
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func deletingFileAlsoRemovesShelfReference() async throws {
        let (root, book, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = URL(string: book.bookUrl)!
        try await model.deleteLocalFile(at: file)
        #expect(model.books.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try await model.localFiles.list().isEmpty)
    }

    @Test func mixedImportKeepsSuccessfulFilesAndReportsUnsupportedOnes() async throws {
        let (root, original, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("原文件.txt")
        let unsupported = root.appendingPathComponent("unsupported.pdf")
        try Data("pdf".utf8).write(to: unsupported)
        await model.importLocalFiles([source, unsupported, source])
        #expect(model.books.count == 3)
        #expect(model.books.first == original)
        #expect(model.errorMessage?.contains("unsupported.pdf") == true)
        #expect(try await model.localFiles.list().count == 3)
    }

    @Test func missingFileFromOldContainerCanBeRemovedFromShelf() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let missing = root.appendingPathComponent("old-container/missing.txt")
        let book = Book(bookUrl: missing.absoluteString, name: "丢失的书", origin: "local")
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [book]), localDirectory: root.appendingPathComponent("current-container"))
        await model.load()
        try await model.deleteLocalFile(at: missing)
        #expect(model.books.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func existingFileOutsideLibraryCannotBeDeletedThroughShelf() async throws {
        let (root, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("原文件.txt")
        let bytes = try Data(contentsOf: external)
        let book = Book(bookUrl: external.absoluteString, name: "外部文件", origin: "local")
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [book]), localDirectory: root.appendingPathComponent("managed"))
        await model.load()
        await #expect(throws: LocalFileError.outsideLibrary) { try await model.deleteLocalFile(at: external) }
        #expect(model.books == [book])
        #expect(try Data(contentsOf: external) == bytes)
    }

    @Test func listedFileMatchesImportedBookAndSupportsRenameAndDelete() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("soushu2025_com@合欢宗 1_1735.txt")
        try "第一章 开始\n正文内容".write(to: source, atomically: true, encoding: .utf8)
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let model = BookLibraryModel(
            repository: InMemoryBookRepository(),
            localDirectory: managed,
            chapterRepository: InMemoryBookChapterRepository()
        )
        await model.load()
        await model.importLocalFiles([source])

        let listed = try await model.localFiles.list()
        let entry = try #require(listed.first)
        let book = try #require(model.books.first)
        #expect(entry.url.absoluteString == book.bookUrl)
        #expect(model.localBook(for: entry.url)?.bookUrl == book.bookUrl)
        #expect(model.missingLocalBooks(availableFiles: listed).isEmpty)

        try await model.renameLocalFile(at: entry.url, to: "合欢宗重命名")
        let renamedEntry = try #require(try await model.localFiles.list().first)
        #expect(model.localBook(for: renamedEntry.url)?.originName == "合欢宗重命名.txt")
        #expect(model.missingLocalBooks(availableFiles: [renamedEntry]).isEmpty)

        try await model.deleteLocalFile(at: renamedEntry.url)
        #expect(model.books.isEmpty)
        #expect(try await model.localFiles.list().isEmpty)
    }

    @Test func loadRelocatesLocalBookAfterSandboxContainerUUIDChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let currentDir = root.appendingPathComponent("NEW-UUID/Library/Application Support/Legado/LocalBooks", isDirectory: true)
        try FileManager.default.createDirectory(at: currentDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let filename = "soushu2025_com@刚上大学，系统说这里是合欢宗 1_1735.txt"
        let currentFile = currentDir.appendingPathComponent(filename)
        try "第一章 开始\n正文内容".write(to: currentFile, atomically: true, encoding: .utf8)

        let oldFile = root.appendingPathComponent("OLD-UUID/Library/Application Support/Legado/LocalBooks", isDirectory: true)
            .appendingPathComponent(filename)
        var oldBook = Book(bookUrl: oldFile.absoluteString, name: "合欢宗", origin: "local")
        oldBook.originName = filename
        oldBook.durChapterIndex = 128
        oldBook.durChapterTitle = "第一百二十九章"
        oldBook.durChapterPos = 456
        oldBook.durChapterTime = 1_700_000_000
        oldBook.group = 4

        let castStore = MultiVoiceStore()
        var cast = MultiVoiceBookCast()
        cast.roles["主角"] = .init(gender: .male, voice: "voice-1", isUserAssigned: true)
        castStore.saveCast(cast, bookKey: oldBook.bookUrl)
        defer {
            UserDefaults.standard.removeObject(forKey: "multiVoiceCast." + oldBook.bookUrl)
            UserDefaults.standard.removeObject(forKey: "multiVoiceCast." + LocalFileService.canonicalFileURL(currentFile).absoluteString)
        }

        let repository = InMemoryBookRepository(books: [oldBook])
        let model = BookLibraryModel(
            repository: repository,
            localDirectory: currentDir,
            chapterRepository: InMemoryBookChapterRepository()
        )
        await model.load()

        let expectedURL = LocalFileService.canonicalFileURL(currentFile).absoluteString
        let migrated = try #require(model.books.first)
        #expect(model.books.count == 1)
        #expect(migrated.bookUrl == expectedURL)
        #expect(migrated.name == "合欢宗")
        #expect(migrated.durChapterIndex == 128)
        #expect(migrated.durChapterPos == 456)
        #expect(migrated.group == 4)

        let listed = try await model.localFiles.list()
        #expect(model.localBook(for: try #require(listed.first).url)?.bookUrl == expectedURL)
        #expect(model.missingLocalBooks(availableFiles: listed).isEmpty)

        let persisted = await repository.load()
        #expect(persisted.first?.bookUrl == expectedURL)
        #expect(castStore.loadCast(bookKey: expectedURL).roles["主角"]?.voice == "voice-1")
    }

    @Test func loadMergesStaleAndReaddedDuplicateLocalBookKeepingProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let currentDir = root.appendingPathComponent("NEW-UUID/LocalBooks", isDirectory: true)
        try FileManager.default.createDirectory(at: currentDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let filename = "重复测试.txt"
        let currentFile = currentDir.appendingPathComponent(filename)
        try "第一章 开始\n正文内容".write(to: currentFile, atomically: true, encoding: .utf8)

        let oldFile = root.appendingPathComponent("OLD-UUID/LocalBooks").appendingPathComponent(filename)
        var oldBook = Book(bookUrl: oldFile.absoluteString, name: "旧书名", origin: "local")
        oldBook.originName = filename
        oldBook.durChapterIndex = 50
        oldBook.durChapterPos = 200
        oldBook.durChapterTime = 2_000
        oldBook.group = 2

        var freshBook = Book(bookUrl: LocalFileService.canonicalFileURL(currentFile).absoluteString, name: "重复测试", origin: "local")
        freshBook.originName = filename
        freshBook.durChapterIndex = 0
        freshBook.durChapterTime = 0
        freshBook.group = 4

        let model = BookLibraryModel(
            repository: InMemoryBookRepository(books: [oldBook, freshBook]),
            localDirectory: currentDir,
            chapterRepository: InMemoryBookChapterRepository()
        )
        await model.load()

        #expect(model.books.count == 1)
        let merged = try #require(model.books.first)
        #expect(merged.bookUrl == LocalFileService.canonicalFileURL(currentFile).absoluteString)
        #expect(merged.durChapterIndex == 50)
        #expect(merged.durChapterPos == 200)
        #expect(merged.group == 6)
    }

    @Test func privatePrefixBookURLCanonicalizesWithoutBecomingMissing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("前缀测试.txt")
        try "第一章 开始\n正文内容".write(to: file, atomically: true, encoding: .utf8)
        let privateURL = URL(fileURLWithPath: file.path.hasPrefix("/private/") ? file.path : "/private" + file.path)
        var book = Book(bookUrl: privateURL.absoluteString, name: "前缀测试", origin: "local")
        book.originName = "前缀测试.txt"

        let model = BookLibraryModel(
            repository: InMemoryBookRepository(books: [book]),
            localDirectory: root,
            chapterRepository: InMemoryBookChapterRepository()
        )
        await model.load()

        let listed = try await model.localFiles.list()
        let entry = try #require(listed.first)
        #expect(model.books.first?.bookUrl == entry.url.absoluteString)
        #expect(model.missingLocalBooks(availableFiles: listed).isEmpty)
    }
}

private actor FileOperationFailingRepository: BookRepository {
    let books: [Book]
    init(books: [Book]) { self.books = books }
    func load() -> [Book] { books }
    func save(_ books: [Book]) throws { throw CocoaError(.fileWriteOutOfSpace) }
}
