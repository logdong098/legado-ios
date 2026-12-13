import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

final class LocalBookImportFile: @unchecked Sendable {
    let url: URL
    private let hasSecurityScope: Bool

    init(url: URL) {
        self.url = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }
}

enum AppBookChapterRepository {
    static func live() -> any BookChapterRepository {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        guard let database = try? LegadoDatabase(url: base.appendingPathComponent("legado.sqlite3")) else {
            return FileBookChapterRepository.live()
        }
        return SQLiteBookChapterRepository(
            database: database,
            legacyDirectory: base.appendingPathComponent("Chapters", isDirectory: true)
        )
    }
}

@MainActor
final class BookLibraryModel: ObservableObject {
    @Published private(set) var books: [Book] = []
    @Published private(set) var groups: [BookGroup] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var updateMessage: String?
    @Published private(set) var isCheckingUpdates = false

    private let repository: any BookRepository
    private let localDirectory: URL
    let localFiles: LocalFileService
    private let localService: LocalBookService
    private let updateCoordinator: BookUpdateCoordinator
    private let chapterRepository: any BookChapterRepository
    private let groupRepository: any BookGroupRepository
    private let pendingProgressKey = "pendingBookReadingProgress"
    private var pendingProgress: [String: BookProgress]
    private var bookSaveTask: Task<Bool, Never>?
    private var bookSaveGeneration = 0
    private var persistedBooks: [Book] = []

    init(
        repository: any BookRepository,
        localDirectory: URL? = nil,
        updateCoordinator: BookUpdateCoordinator = .init(),
        chapterRepository: any BookChapterRepository = FileBookChapterRepository.live(),
        groupRepository: any BookGroupRepository = InMemoryBookGroupRepository()
    ) {
        self.repository = repository
        let resolvedDirectory = LocalFileService.canonicalFileURL(
            localDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("LegadoLocalBooks")
        )
        self.localDirectory = resolvedDirectory
        localFiles = LocalFileService(directory: resolvedDirectory)
        localService = LocalBookService.live(localDirectory: resolvedDirectory)
        self.updateCoordinator = updateCoordinator
        self.chapterRepository = chapterRepository
        self.groupRepository = groupRepository
        pendingProgress = (UserDefaults.standard.data(forKey: pendingProgressKey)
            .flatMap { try? JSONDecoder().decode([String: BookProgress].self, from: $0) }) ?? [:]
    }

    static func live() -> BookLibraryModel {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        let legacyBooks = base.appendingPathComponent("books.json")
        guard let database = try? LegadoDatabase(url: base.appendingPathComponent("legado.sqlite3")) else {
            return BookLibraryModel(
                repository: FileBookRepository(fileURL: legacyBooks),
                localDirectory: base.appendingPathComponent("LocalBooks", isDirectory: true),
                groupRepository: FileBookGroupRepository(fileURL: base.appendingPathComponent("book-groups.json"))
            )
        }
        let chapters = SQLiteBookChapterRepository(
            database: database,
            legacyDirectory: base.appendingPathComponent("Chapters", isDirectory: true)
        )
        return BookLibraryModel(
            repository: SQLiteBookRepository(database: database, legacyFileURL: legacyBooks),
            localDirectory: base.appendingPathComponent("LocalBooks", isDirectory: true),
            updateCoordinator: BookUpdateCoordinator(repository: chapters),
            chapterRepository: chapters,
            groupRepository: SQLiteBookGroupRepository(
                database: database,
                legacyFileURL: base.appendingPathComponent("book-groups.json")
            )
        )
    }

    static func demo(books: [Book]) -> BookLibraryModel {
        BookLibraryModel(repository: InMemoryBookRepository(books: books))
    }

    func load() async {
        do {
            async let storedBooks = repository.load()
            async let storedGroups = groupRepository.load()
            books = try await storedBooks
            persistedBooks = books
            groups = try await storedGroups
            if groups.isEmpty {
                groups = [.init(groupId: BookGroup.idAll, groupName: "全部", order: 0)]
                try await persistGroups()
            }
            await reconcileLocalBooks()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func localBook(for fileURL: URL) -> Book? {
        books.first { $0.origin == "local" && matchesLocalBookURL($0.bookUrl, fileURL) }
    }

    func missingLocalBooks(availableFiles: [LocalFileEntry]) -> [Book] {
        books.filter { book in
            guard book.origin == "local" else { return false }
            return !availableFiles.contains { matchesLocalBookURL(book.bookUrl, $0.url) }
        }
    }

    func reconcileLocalBooks() async {
        guard let entries = try? await localFiles.list(), !entries.isEmpty else { return }
        var changed = false
        var updated: [Book] = []
        var migrations: [(oldURL: String, newURL: String)] = []

        for var book in books {
            guard book.origin == "local" else {
                updated.append(book)
                continue
            }
            let targetURL = relocatedLocalURL(for: book, entries: entries)
            if let targetURL, targetURL.absoluteString != book.bookUrl {
                let oldURL = book.bookUrl
                book.bookUrl = targetURL.absoluteString
                if book.originName.isEmpty { book.originName = targetURL.lastPathComponent }
                migrations.append((oldURL, book.bookUrl))
                changed = true
            }
            if let existingIndex = updated.firstIndex(where: { $0.bookUrl == book.bookUrl }) {
                updated[existingIndex] = mergeDuplicateLocalBook(updated[existingIndex], with: book)
                changed = true
            } else {
                updated.append(book)
            }
        }

        guard changed else { return }
        guard await persist(updated) else { return }

        var pendingChanged = false
        let multiVoiceStore = MultiVoiceStore()
        for (oldURL, newURL) in migrations where oldURL != newURL {
            if let oldProgress = pendingProgress.removeValue(forKey: oldURL) {
                if let existing = pendingProgress[newURL] {
                    if oldProgress.durChapterTime > existing.durChapterTime {
                        pendingProgress[newURL] = oldProgress
                    }
                } else {
                    pendingProgress[newURL] = oldProgress
                }
                pendingChanged = true
            }
            multiVoiceStore.migrateCast(from: oldURL, to: newURL)
            try? await chapterRepository.remove(bookURL: oldURL)
        }
        if pendingChanged { persistPendingProgress() }
    }

    private func relocatedLocalURL(for book: Book, entries: [LocalFileEntry]) -> URL? {
        if entries.contains(where: { $0.url.absoluteString == book.bookUrl }) { return nil }
        if let parsed = URL(string: book.bookUrl), parsed.isFileURL {
            if let sameFile = entries.first(where: { LocalFileService.fileURLsMatch($0.url, parsed) }) {
                return sameFile.url
            }
            if FileManager.default.fileExists(atPath: parsed.path) {
                return nil
            }
        } else if book.bookUrl.hasPrefix("/") {
            let parsed = URL(fileURLWithPath: book.bookUrl)
            if let sameFile = entries.first(where: { LocalFileService.fileURLsMatch($0.url, parsed) }) {
                return sameFile.url
            }
            if FileManager.default.fileExists(atPath: parsed.path) {
                return nil
            }
        }
        return LocalFileService.locateManagedFile(for: book, in: entries)
    }

    private func mergeDuplicateLocalBook(_ existing: Book, with incoming: Book) -> Book {
        let incomingIsNewer: Bool
        if incoming.durChapterTime != existing.durChapterTime {
            incomingIsNewer = incoming.durChapterTime > existing.durChapterTime
        } else if incoming.durChapterIndex != existing.durChapterIndex {
            incomingIsNewer = incoming.durChapterIndex > existing.durChapterIndex
        } else {
            incomingIsNewer = incoming.durChapterPos > existing.durChapterPos
        }
        var merged = incomingIsNewer ? incoming : existing
        let other = incomingIsNewer ? existing : incoming
        merged.group = existing.group | incoming.group
        if merged.tocUrl.isEmpty { merged.tocUrl = other.tocUrl }
        if merged.charset == nil { merged.charset = other.charset }
        if merged.intro == nil { merged.intro = other.intro }
        if merged.wordCount == nil { merged.wordCount = other.wordCount }
        if merged.readConfig == nil { merged.readConfig = other.readConfig }
        if merged.totalChapterNum == 0 { merged.totalChapterNum = other.totalChapterNum }
        if merged.originName.isEmpty { merged.originName = other.originName }
        return merged
    }

    private func matchesLocalBookURL(_ bookURL: String, _ fileURL: URL) -> Bool {
        if bookURL == fileURL.absoluteString { return true }
        if let parsed = URL(string: bookURL), parsed.isFileURL {
            return LocalFileService.fileURLsMatch(parsed, fileURL)
        }
        if bookURL.hasPrefix("/") {
            return LocalFileService.fileURLsMatch(URL(fileURLWithPath: bookURL), fileURL)
        }
        return false
    }

    func contains(_ book: Book) -> Bool {
        books.contains { $0.bookUrl == book.bookUrl }
    }

    func addOrUpdate(_ book: Book) async {
        var book = book
        if let existing = books.first(where: { $0.bookUrl == book.bookUrl }),
           existing.durChapterTime > book.durChapterTime {
            applyProgress(BookProgress(book: existing), to: &book)
        }
        if let pending = pendingProgress.removeValue(forKey: book.bookUrl) {
            if pending.durChapterTime > book.durChapterTime {
                applyProgress(pending, to: &book)
            }
            persistPendingProgress()
        }
        var updated = books
        if let index = updated.firstIndex(where: { $0.bookUrl == book.bookUrl }) {
            updated[index] = book
        } else {
            updated.append(book)
        }
        await persist(updated)
    }

    func replace(oldBookURL: String, with book: Book) async {
        guard books.contains(where: { $0.bookUrl == oldBookURL }) else {
            await addOrUpdate(book)
            return
        }
        var updated = books.filter { $0.bookUrl == oldBookURL || $0.bookUrl != book.bookUrl }
        guard let index = updated.firstIndex(where: { $0.bookUrl == oldBookURL }) else { return }
        updated[index] = book
        await persist(updated)
        if oldBookURL != book.bookUrl, books.contains(where: { $0.bookUrl == book.bookUrl }) {
            try? await chapterRepository.remove(bookURL: oldBookURL)
        }
    }

    func updateProgress(for book: Book, chapter: BookChapter, position: Int = 0) async {
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl }) else {
            var reading = book
            reading.durChapterIndex = chapter.index
            reading.durChapterTitle = chapter.title
            reading.durChapterPos = max(position, 0)
            reading.durChapterTime = Int64(Date().timeIntervalSince1970 * 1_000)
            pendingProgress[book.bookUrl] = BookProgress(book: reading)
            persistPendingProgress()
            return
        }
        var updated = books
        updated[index].durChapterIndex = chapter.index
        updated[index].durChapterTitle = chapter.title
        updated[index].durChapterPos = max(position, 0)
        updated[index].durChapterTime = Int64(Date().timeIntervalSince1970 * 1_000)
        updated[index].lastCheckCount = 0
        updated[index].totalChapterNum = max(updated[index].totalChapterNum, chapter.index + 1)
        await persist(updated)
    }

    private func applyProgress(_ progress: BookProgress, to book: inout Book) {
        book.durChapterIndex = progress.durChapterIndex
        book.durChapterTitle = progress.durChapterTitle
        book.durChapterPos = progress.durChapterPos
        book.durChapterTime = progress.durChapterTime
    }

    private func persistPendingProgress() {
        if pendingProgress.isEmpty {
            UserDefaults.standard.removeObject(forKey: pendingProgressKey)
        } else if let data = try? JSONEncoder().encode(pendingProgress) {
            UserDefaults.standard.set(data, forKey: pendingProgressKey)
        }
    }

    func checkForUpdates(sources: [BookSource], onlyRead: Bool = false) async {
        guard !isCheckingUpdates else { return }
        isCheckingUpdates = true
        updateMessage = nil
        defer { isCheckingUpdates = false }

        let sourceByURL = Dictionary(uniqueKeysWithValues: sources.map { ($0.bookSourceUrl, $0) })
        let requestedBooks = books.filter { $0.canUpdate && $0.origin != "local" && (!onlyRead || $0.durChapterTime > 0) }
        var checked = 0
        var added = 0
        var failed = 0
        for requestedBook in requestedBooks {
            guard let source = sourceByURL[requestedBook.origin], source.enabled else {
                failed += 1
                continue
            }
            let report = await updateCoordinator.refresh(book: requestedBook, source: source)
            checked += 1
            if report.refreshed {
                // Network requests suspend this actor. Merge the new directory
                // into the current shelf, including any progress or edits made
                // while the request was running, and never resurrect removals.
                guard let index = books.firstIndex(where: {
                    $0.bookUrl == requestedBook.bookUrl && $0.origin == requestedBook.origin
                }) else { continue }
                var updated = books
                updated[index] = BookUpdateMerger().merge(
                    book: updated[index],
                    oldChapters: [],
                    newChapters: report.chapters,
                    now: report.book.lastCheckTime
                ).book
                added += report.addedChapterCount
                await persist(updated)
            } else {
                failed += 1
            }
        }

        if checked == 0 && failed == 0 {
            updateMessage = "书架里暂时没有可更新的网络书籍。"
        } else if failed > 0 {
            updateMessage = "已检查 \(checked) 本，发现 \(added) 个新章节；另有 \(failed) 本因书源不可用或解析失败未更新。"
        } else {
            updateMessage = added > 0 ? "更新完成，共发现 \(added) 个新章节。" : "更新完成，已是最新目录。"
        }
    }

    func remove(at offsets: IndexSet) async {
        var updated = books
        updated.remove(atOffsets: offsets)
        await persist(updated)
    }

    var visibleGroups: [BookGroup] {
        groups.filter(\.show).sorted {
            $0.order == $1.order ? $0.groupId < $1.groupId : $0.order < $1.order
        }
    }

    func books(in group: BookGroup) -> [Book] {
        switch group.groupId {
        case BookGroup.idAll: return books
        case BookGroup.idLocal: return books.filter { $0.origin == "local" }
        case BookGroup.idNetNone: return books.filter { $0.origin != "local" && $0.group == 0 }
        case BookGroup.idLocalNone: return books.filter { $0.origin == "local" && $0.group == 0 }
        default:
            return group.groupId > 0
                ? books.filter { ($0.group & group.groupId) != 0 }
                : books
        }
    }

    func createGroup(name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !groups.contains(where: { $0.groupName == name }) else { return }
        let highest = groups.map(\.groupId).filter { $0 > 0 }.max() ?? 0
        let nextID: Int64 = highest == 0 ? 1 : highest << 1
        groups.append(.init(groupId: nextID, groupName: name, order: groups.count))
        do { try await persistGroups() } catch { errorMessage = error.localizedDescription }
    }

    func renameGroup(_ group: BookGroup, name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        groups[index].groupName = name
        do { try await persistGroups() } catch { errorMessage = error.localizedDescription }
    }

    func setGroupVisible(_ group: BookGroup, visible: Bool) async {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        groups[index].show = visible
        do { try await persistGroups() } catch { errorMessage = error.localizedDescription }
    }

    func moveGroups(from offsets: IndexSet, to destination: Int) async {
        var editable = groups.filter { $0.groupId > 0 }.sorted { $0.order < $1.order }
        editable.move(fromOffsets: offsets, toOffset: destination)
        for (order, group) in editable.enumerated() {
            if let index = groups.firstIndex(where: { $0.id == group.id }) {
                groups[index].order = order + 1
            }
        }
        do { try await persistGroups() } catch { errorMessage = error.localizedDescription }
    }

    func deleteGroup(_ group: BookGroup) async {
        guard group.groupId > 0 else { return }
        groups.removeAll { $0.id == group.id }
        var updated = books
        for index in updated.indices { updated[index].group &= ~group.groupId }
        await persist(updated)
        do { try await persistGroups() } catch { errorMessage = error.localizedDescription }
    }

    func setBook(_ book: Book, in group: BookGroup, included: Bool) async {
        guard group.groupId > 0, let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        var updated = books
        if included { updated[index].group |= group.groupId }
        else { updated[index].group &= ~group.groupId }
        await persist(updated)
    }

    func setBook(_ book: Book, groupIDs: Set<Int64>) async {
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        let customMask = groups.reduce(Int64(0)) { value, group in
            group.groupId > 0 ? value | group.groupId : value
        }
        let selectedMask = groupIDs.reduce(Int64(0), |)
        var updated = books
        updated[index].group = (updated[index].group & ~customMask) | selectedMask
        await persist(updated)
    }

    func remove(bookURL: String) async {
        await persist(books.filter { $0.bookUrl != bookURL })
        try? await chapterRepository.remove(bookURL: bookURL)
    }

    func importLocalFiles(_ urls: [URL]) async {
        await importPickedLocalFiles(urls.map { LocalBookImportFile(url: $0) })
    }

    func importPickedLocalFiles(_ files: [LocalBookImportFile]) async {
        // Keep the picker grants alive through the review and asynchronous copy.
        defer { withExtendedLifetime(files) {} }
        var failures: [String] = []
        for file in files {
            let url = file.url
            do {
                let stored = try await localFiles.importFile(from: url)
                do {
                    try await addLocalFile(at: stored)
                } catch {
                    if let staged = try? await localFiles.stageRemoval(stored) {
                        try? await localFiles.finishRemoval(staged)
                    }
                    throw error
                }
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        errorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    func addLocalFile(at url: URL) async throws {
        let canonical = LocalFileService.canonicalFileURL(url)
        guard !books.contains(where: { $0.origin == "local" && matchesLocalBookURL($0.bookUrl, canonical) }) else { return }
        let report = try await Task.detached { [localService] in try localService.openTextFile(at: canonical) }.value
        guard !books.contains(where: { $0.origin == "local" && matchesLocalBookURL($0.bookUrl, canonical) }) else { return }
        guard await persist(books + [report.book]) else {
            throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
        }
    }

    func renameLocalFile(at url: URL, to name: String) async throws {
        let canonical = LocalFileService.canonicalFileURL(url)
        let target = try await localFiles.rename(canonical, to: name)
        guard target != canonical else { return }
        var updated = books
        var migratedOldURLs: [String] = []
        for index in updated.indices where updated[index].origin == "local" && matchesLocalBookURL(updated[index].bookUrl, canonical) {
            migratedOldURLs.append(updated[index].bookUrl)
            updated[index].bookUrl = target.absoluteString
            updated[index].originName = target.lastPathComponent
        }
        guard await persist(updated) else {
            _ = try await localFiles.rename(target, to: canonical.lastPathComponent)
            throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
        }
        let multiVoiceStore = MultiVoiceStore()
        var pendingChanged = false
        for oldURL in Set(migratedOldURLs + [url.absoluteString, canonical.absoluteString]) where oldURL != target.absoluteString {
            if let progress = pendingProgress.removeValue(forKey: oldURL) {
                pendingProgress[target.absoluteString] = progress
                pendingChanged = true
            }
            multiVoiceStore.migrateCast(from: oldURL, to: target.absoluteString)
            try? await chapterRepository.remove(bookURL: oldURL)
        }
        if pendingChanged { persistPendingProgress() }
    }

    func deleteLocalFile(at url: URL) async throws {
        let canonical = LocalFileService.canonicalFileURL(url)
        let matchingBookURLs = books
            .filter { $0.origin == "local" && matchesLocalBookURL($0.bookUrl, canonical) }
            .map(\.bookUrl)
        let staged: StagedLocalFile?
        if canonical.isFileURL,
           !matchingBookURLs.isEmpty,
           !FileManager.default.fileExists(atPath: canonical.path) {
            // Stale shelf paths can belong to a previous app container. Only
            // remove their metadata; existing files still require containment.
            staged = nil
        } else {
            staged = try await localFiles.stageRemoval(canonical)
        }
        guard await persist(books.filter { !($0.origin == "local" && matchesLocalBookURL($0.bookUrl, canonical)) && $0.bookUrl != url.absoluteString }) else {
            if let staged { try await localFiles.restore(staged) }
            throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
        }
        for key in Set(matchingBookURLs + [url.absoluteString, canonical.absoluteString]) {
            pendingProgress[key] = nil
            try? await chapterRepository.remove(bookURL: key)
        }
        persistPendingProgress()
        if let staged { try await localFiles.finishRemoval(staged) }
    }

    func clearError() { errorMessage = nil }

    func clearUpdateMessage() { updateMessage = nil }

    func reportError(_ error: Error) { errorMessage = error.localizedDescription }

    @discardableResult
    private func persist(_ updated: [Book]) async -> Bool {
        // Publish before suspending so the next mutation sees the latest
        // shelf. Serialize disk writes to keep their order identical to it.
        books = updated
        bookSaveGeneration &+= 1
        let generation = bookSaveGeneration
        let previousSave = bookSaveTask
        let save = Task { @MainActor [weak self, repository] in
            _ = await previousSave?.value
            do {
                try await repository.save(updated)
                self?.persistedBooks = updated
                if self?.bookSaveGeneration == generation { self?.errorMessage = nil }
                return true
            } catch {
                if let self, bookSaveGeneration == generation {
                    books = persistedBooks
                    errorMessage = error.localizedDescription
                }
                return false
            }
        }
        bookSaveTask = save
        let succeeded = await save.value
        if bookSaveGeneration == generation { bookSaveTask = nil }
        return succeeded
    }

    private func persistGroups() async throws {
        try await groupRepository.save(groups)
    }
}
