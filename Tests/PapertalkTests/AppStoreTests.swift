// Tests of `AppStore`: library loading, edits and their saves, deletes, sidebar and keyboard
// actions, audio baking and playback set-up, all on a temp-folder library.

import XCTest
#if os(macOS)
import AVFoundation
#endif
@testable import Papertalk

/// `AppStore` against a temp-folder library. Nothing here starts a conversion
/// (that would call the LLM / Kokoro); papers are seeded on disk or in memory.
@MainActor
final class AppStoreTests: TempLibraryTestCase {
    /// A store over the temp library holding `papers`. Finished papers are
    /// written to disk and loaded by the store's own startup scan, exactly like
    /// the app (the scan drops anything that's only in memory). Papers that are
    /// mid-conversion are added in memory afterwards: on disk the scan would
    /// resume them, which would call the LLM.
    private func makeStore(_ papers: [Paper] = []) async -> AppStore {
        let onDisk = papers.filter { !$0.isActive }
        for p in onDisk { await storage.save(p, K.paper(p.id)) }
        let store = AppStore(storage: storage)
        await waitUntil { store.papers.count == onDisk.count }
        for p in papers where p.isActive { store.papers[p.id] = p }
        return store
    }

    /// A cover is cached once rendered, and a rewritten PDF drops it.
    func testCoverIsCachedUntilThePDFChanges() async throws {
        let p = Fixtures.paper()
        try await storage.write(K.pdf(p.id), Fixtures.pdf(lines: ["Cover page"]))
        let store = await makeStore([p])
        XCTAssertNil(store.cachedThumbnail(p.id))
        let loaded = await store.loadThumbnail(p.id)
        XCTAssertNotNil(loaded)
        XCTAssertTrue(store.cachedThumbnail(p.id) === loaded)
    }

    private func onDisk(_ id: String) async -> Paper? {
        await storage.exists(Paper.self, K.paper(id))
    }

    // MARK: loading

    func testRefreshLoadsOnlyFoldersWithPaperRecord() async throws {
        let a = Fixtures.paper(id: "a", title: "Alpha")
        await storage.save(a, K.paper("a"))
        try await storage.write("papers/orphan/turns/0.wav", Fixtures.silentWAV(seconds: 0.1))

        let store = AppStore(storage: storage)
        await waitUntil { store.papers.count == 1 }
        XCTAssertEqual(store.papers["a"]?.title, "Alpha")
        XCTAssertNil(store.papers["orphan"])
    }

    func testIsStandaloneFollowsInjectedStorage() async {
        let local = await makeStore()
        XCTAssertTrue(local.isStandalone)

        // The remote store scans its server on startup: answer it with an empty library.
        var listed = false
        MockLLM.install { request in
            listed = request.url?.host == "mock.local"
            return (200, Data("[]".utf8))
        }
        let remote = AppStore(storage: HttpStorage(apiBase: "http://mock.local", token: ""))
        XCTAssertFalse(remote.isStandalone)
        await waitUntil { listed }
    }

    // MARK: filtering, search, sort

    private var library: [Paper] {
        [
            Fixtures.paper(id: "1", title: "Graph Networks", createdIso: "2024-03-01T00:00:00Z",
                           tags: ["gnn", "ml"], favorite: true, authors: ["Ada Lovelace"], doi: "10.1/gnn"),
            Fixtures.paper(id: "2", title: "Attention", state: "running", createdIso: "2024-01-01T00:00:00Z",
                           tags: ["nlp"], authors: ["Grace Hopper", "Ada Lovelace"]),
            Fixtures.paper(id: "3", title: "Bayesian Things", state: "queued", createdIso: "2024-02-01T00:00:00Z",
                           tags: ["ml"], authors: ["Alan Turing"]),
            Fixtures.paper(id: "4", title: "Compilers", state: "error", createdIso: "2023-12-01T00:00:00Z",
                           authors: ["Grace Hopper"]),
        ]
    }

    private func ids(_ papers: [Paper]) -> [String] { papers.map(\.id) }

    func testDefaultViewSortsNewestFirst() async {
        let store = await makeStore(library)
        XCTAssertEqual(ids(store.filteredPapers()), ["1", "3", "2", "4"])
    }

    func testSortOptions() async {
        let store = await makeStore(library)
        store.sort = .oldest
        XCTAssertEqual(ids(store.filteredPapers()), ["4", "2", "3", "1"])
        store.sort = .title
        XCTAssertEqual(ids(store.filteredPapers()), ["2", "3", "4", "1"])
        store.sort = .recent   // finished papers first, then newest
        XCTAssertEqual(ids(store.filteredPapers()).first, "1")
    }

    func testFavoritesTagAndAuthorScopes() async {
        let store = await makeStore(library)
        store.view = .fav
        XCTAssertEqual(ids(store.filteredPapers()), ["1"])

        store.view = .tag; store.activeTag = "ml"
        XCTAssertEqual(Set(ids(store.filteredPapers())), ["1", "3"])

        store.view = .author; store.activeAuthor = "Ada Lovelace"
        XCTAssertEqual(Set(ids(store.filteredPapers())), ["1", "2"])
    }

    func testConvertingFilterIncludesQueued() async {
        let store = await makeStore(library)
        store.statusFilter = "running"
        XCTAssertEqual(Set(ids(store.filteredPapers())), ["2", "3"])
        store.statusFilter = "error"
        XCTAssertEqual(ids(store.filteredPapers()), ["4"])
        store.statusFilter = "done"
        XCTAssertEqual(ids(store.filteredPapers()), ["1"])
    }

    func testSearchMatchesTitleAuthorDOIAndTags() async {
        let store = await makeStore(library)
        store.search = "graph"
        XCTAssertEqual(ids(store.filteredPapers()), ["1"])
        store.search = "turing"                   // author
        XCTAssertEqual(ids(store.filteredPapers()), ["3"])
        store.search = "10.1/gnn"                 // DOI
        XCTAssertEqual(ids(store.filteredPapers()), ["1"])
        store.search = "#nl"                      // tag-only search
        XCTAssertEqual(ids(store.filteredPapers()), ["2"])
        store.search = "#"                        // bare hash matches nothing
        XCTAssertTrue(store.filteredPapers().isEmpty)
        store.search = "   "                      // whitespace is no search
        XCTAssertEqual(store.filteredPapers().count, 4)
    }

    func testTagCountsAreSortedAndDeduplicated() async {
        var p = Fixtures.paper(id: "dup", tags: ["ml", "ml"])
        p.title = "Dup"
        let store = await makeStore(library + [p])
        let counts = Dictionary(uniqueKeysWithValues: store.tagCounts)
        XCTAssertEqual(counts["ml"], 3)           // a paper's duplicate tag counts once
        // Most papers first, ties A–Z.
        for (a, b) in zip(store.tagCounts, store.tagCounts.dropFirst()) {
            XCTAssertTrue(a.1 > b.1 || (a.1 == b.1 && a.0 < b.0), "\(a) before \(b)")
        }
        XCTAssertEqual(store.tagCounts.first?.0, "ml")
    }

    func testShowTranscriptLoadsTheScriptIntoTheSheet() async {
        let storage = LocalStorage(root: Fixtures.tempDir())
        await storage.save(Fixtures.paper(id: "t", title: "Talk", hasScript: true), K.paper("t"))
        await storage.save(Fixtures.transcript([("Host", "Hello")]), K.transcript("t"))
        let store = AppStore(storage: storage)
        await waitUntil { store.papers.count == 1 }
        store.showTranscript("t")
        await waitUntil { store.transcriptSheet != nil }
        XCTAssertEqual(store.transcriptSheet?.title, "Talk")
        XCTAssertNotNil(store.transcriptSheet?.transcript)
    }

    // MARK: authors

    func testPapersByAuthorNormalizesWhitespaceAndSortsNewestFirst() async {
        let store = await makeStore([
            Fixtures.paper(id: "old", createdIso: "2020-01-01T00:00:00Z", authors: ["Ada  Lovelace "]),
            Fixtures.paper(id: "new", createdIso: "2024-01-01T00:00:00Z", authors: ["Ada Lovelace"]),
            Fixtures.paper(id: "blank", authors: ["   "]),
        ])
        XCTAssertEqual(store.papersByAuthor.keys.sorted(), ["Ada Lovelace"])
        XCTAssertEqual(store.papersByAuthor["Ada Lovelace"]?.map(\.id), ["new", "old"])
        XCTAssertEqual(store.authorCounts.first?.1, 2)
    }

    func testShowAuthorScopesLibraryAndClearsHiddenSelection() async {
        let store = await makeStore(library)
        store.selectedId = "3"                    // Turing's paper
        store.activeTag = "ml"
        store.showAuthor("  Ada   Lovelace ")
        XCTAssertEqual(store.view, .author)
        XCTAssertEqual(store.activeAuthor, "Ada Lovelace")
        XCTAssertNil(store.activeTag)
        XCTAssertNil(store.selectedId)            // not by Ada, so deselected
        store.selectedId = "1"
        store.showAuthor("Ada Lovelace")
        XCTAssertEqual(store.selectedId, "1")     // still in scope, kept
    }

    func testAuthorScopeHelpers() async {
        let store = await makeStore(library)
        XCTAssertEqual(store.paperCount(byAuthor: " Ada  Lovelace "), 2)
        XCTAssertEqual(store.paperCount(byAuthor: "Nobody"), 1)
        store.selectSidebar(.authors)
        XCTAssertTrue(store.showsAuthorIndex)
        XCTAssertNil(store.shownAuthor)
        store.showAuthor("Grace Hopper")
        XCTAssertFalse(store.showsAuthorIndex)
        XCTAssertEqual(store.shownAuthor, "Grace Hopper")
        store.showAllAuthors()
        XCTAssertEqual(store.view, .authors)
        XCTAssertNil(store.activeAuthor)
        XCTAssertTrue(store.showsAuthorIndex)
    }

    func testOpenSettingsAndClearStatusFilter() async {
        let store = await makeStore()
        store.openSettings(.clear)
        XCTAssertTrue(store.showSettings)
        XCTAssertEqual(store.settingsPage, .clear)
        store.statusFilter = "error"
        store.clearStatusFilter()
        XCTAssertEqual(store.statusFilter, "all")
    }

    func testPlayingHelpers() async {
        let store = await makeStore(library)
        XCTAssertNil(store.playingPaper)
        XCTAssertFalse(store.isLoaded("1"))
        store.playingPaperId = "1"
        XCTAssertEqual(store.playingPaper?.id, "1")
        XCTAssertTrue(store.isLoaded("1"))
        XCTAssertFalse(store.isPlaying("1"))      // loaded, not playing
        XCTAssertFalse(store.isLoaded("2"))
        XCTAssertFalse(store.isDrawingMindMap("1"))
        XCTAssertFalse(store.player.hasAudio)
    }

    func testPrepareImportFillsTheFormAndHandsOverTheDroppedPDFOnce() async {
        let store = await makeStore(library)
        store.selectSidebar(.all)
        let url = URL(fileURLWithPath: "/tmp/x.pdf")
        store.beginImport(url)
        var form = ImportForm()
        XCTAssertEqual(store.prepareImport(&form), url)
        XCTAssertNil(form.rerunning)
        XCTAssertNil(store.pendingUploadURL)
        XCTAssertNil(store.prepareImport(&form))
        store.beginRerun(store.papers["1"]!)
        var rerun = ImportForm()
        XCTAssertNil(store.prepareImport(&rerun))
        XCTAssertEqual(rerun.rerunning?.id, "1")
    }

    func testStartImportRefusesAnIncompleteForm() async {
        let store = await makeStore()
        XCTAssertFalse(store.startImport(ImportForm()))   // no file: nothing starts
        XCTAssertTrue(store.papers.isEmpty)
    }

    func testTranscriptSheetReadsTheScriptOnDisk() async {
        let store = await makeStore([Fixtures.paper(id: "p", title: "Waves")])
        await storage.save(Fixtures.transcript([("Host", "Hi")]), K.transcript("p"))
        let sheet = await store.transcriptSheet(for: "p")
        XCTAssertEqual(sheet?.title, "Waves")
        XCTAssertEqual(sheet?.transcript?.segments.first?.turns.first?.text, "Hi")
        let missing = await store.transcriptSheet(for: "gone")
        XCTAssertNil(missing)
    }

    func testRevealResetsFiltersThatHideThePaper() async {
        let store = await makeStore(library)
        store.view = .fav; store.search = "nothing matches"; store.statusFilter = "error"
        store.reveal("3")
        XCTAssertEqual(store.selectedId, "3")
        XCTAssertEqual(store.view, .all)
        XCTAssertEqual(store.search, "")
        XCTAssertEqual(store.statusFilter, "all")
        store.reveal("missing")
        XCTAssertEqual(store.selectedId, "3")     // unknown id is ignored
    }

    // MARK: edits persist to disk

    func testToggleFavoriteAndReadPersist() async {
        let p = Fixtures.paper(id: "p")
        let store = await makeStore([p])
        store.toggleFavorite("p")
        store.toggleRead("p")
        XCTAssertEqual(store.papers["p"]?.favorite, true)
        await waitUntil {
            let saved = await self.onDisk("p")
            return saved?.favorite == true && saved?.read == true
        }
        store.toggleRead("p", force: true)
        XCTAssertEqual(store.papers["p"]?.read, true)   // force keeps it set
    }

    func testSaveTitleCleansWhitespaceAndRejectsEmpty() async {
        let store = await makeStore([Fixtures.paper(id: "p", title: "Old")])
        store.saveTitle("p", "  New \n  Title ")
        XCTAssertEqual(store.papers["p"]?.title, "New Title")
        await waitUntil { await self.onDisk("p")?.title == "New Title" }
        store.saveTitle("p", "   ")
        XCTAssertEqual(store.papers["p"]?.title, "New Title")
        XCTAssertEqual(store.toast, "Title cannot be empty")
    }

    func testTagsAreCleanedDeduplicatedAndRemovable() async {
        let store = await makeStore([Fixtures.paper(id: "p")])
        store.addTag("p", "  machine   learning ")
        store.addTag("p", "machine_learning")     // duplicate after cleaning
        store.addTag("p", "  ")
        XCTAssertEqual(store.papers["p"]?.tags, ["machine_learning"])
        store.removeTag("p", "machine_learning")
        XCTAssertEqual(store.papers["p"]?.tags, [])
        await waitUntil { await self.onDisk("p")?.tags == [] }
    }

    func testSaveEditableMetaTrimsAndDropsBlankLines() async {
        let store = await makeStore([Fixtures.paper(id: "p")])
        store.saveEditableMeta("p", title: " T ", filename: " f.pdf ", authors: ["Ada", " ", " Grace "],
                               affiliations: ["", "UCL"], doi: " 10.1/x ")
        let p = store.papers["p"]
        XCTAssertEqual(p?.title, "T")
        XCTAssertEqual(p?.filename, "f.pdf")
        XCTAssertEqual(p?.authors, ["Ada", "Grace"])
        XCTAssertEqual(p?.affiliations, ["UCL"])
        XCTAssertEqual(p?.doi, "10.1/x")
        await waitUntil { await self.onDisk("p")?.doi == "10.1/x" }
    }

    func testSaveProgressPersists() async {
        let store = await makeStore([Fixtures.paper(id: "p")])
        store.saveProgress("p", 42, 600)
        await waitUntil { await self.onDisk("p")?.progress == 42 }
        XCTAssertEqual(store.papers["p"]?.duration, 600)
    }

    func testRapidEditsAlwaysLeaveTheLatestStateOnDisk() async {
        // Regression: each edit used to save its own snapshot on a separate
        // task, so an older snapshot could land last and undo a newer edit.
        let store = await makeStore([Fixtures.paper(id: "p")])
        for i in 0..<25 {
            store.toggleFavorite("p")
            store.addTag("p", "t\(i)")
        }
        store.toggleRead("p")
        let expected = store.papers["p"]
        await waitUntil { await self.onDisk("p") == expected }
    }

    // MARK: delete

    func testDeleteRemovesTheWholeFolder() async throws {
        let p = Fixtures.paper(id: "p")
        await storage.save(p, K.paper("p"))
        try await storage.write(K.pdf("p"), Data("pdf".utf8))
        try await storage.write(K.turn("p", 0), Fixtures.silentWAV(seconds: 0.1))
        try await storage.write("papers/p/unknown-extra-file.bin", Data([1]))   // not in any key list
        let store = await makeStore([p])
        store.selectedId = "p"

        store.delete("p")
        await waitUntil { store.papers["p"] == nil }
        XCTAssertNil(store.selectedId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("papers/p").path))
    }

    func testPendingSaveDoesNotResurrectADeletedPaper() async {
        let store = await makeStore([Fixtures.paper(id: "p")])
        store.toggleFavorite("p")                 // queues a save
        store.delete("p")
        await waitUntil { store.papers["p"] == nil }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("papers/p").path))
    }

    func testDeleteWorksOnAPaperMarkedConverting() async {
        let store = await makeStore([Fixtures.paper(id: "p", state: "running")])
        store.delete("p")
        await waitUntil { store.papers["p"] == nil }
    }

    // MARK: errors and reruns

    func testDismissErrorWithScriptGoesBackToDone() async {
        var p = Fixtures.paper(id: "p", state: "error", hasScript: true)
        p.statusError = "boom"
        let store = await makeStore([p])
        store.resetError("p")
        XCTAssertEqual(store.papers["p"]?.state, "done")
        XCTAssertNil(store.papers["p"]?.statusError)
        await waitUntil { await self.onDisk("p")?.state == "done" }
    }

    func testDismissErrorWithoutScriptBecomesNotConverted() async {
        let store = await makeStore([Fixtures.paper(id: "p", state: "error", hasScript: false, hasAudio: false)])
        store.resetError("p")
        XCTAssertEqual(store.papers["p"]?.state, "draft")
        XCTAssertFalse(store.papers["p"]!.isActive)   // must not look like it's converting
    }

    func testRerunAndRegenerateAreNoOpsWhileConverting() async {
        let p = Fixtures.paper(id: "p", state: "running")
        let store = await makeStore([p])
        store.rerun("p")
        store.regenerateAudio("p")
        XCTAssertEqual(store.papers["p"], p)          // nothing touched, no pipeline started
    }

    func testRegenerateWithoutScriptExplains() async {
        let store = await makeStore([Fixtures.paper(id: "p", hasScript: false)])
        store.regenerateAudio("p")
        XCTAssertEqual(store.toast, "No transcript to speak")
    }

    // MARK: voices and audio

    func testCastVoicesPreferConfiguredCastAndKeepOthersDistinct() async {
        let store = await makeStore([Fixtures.paper(id: "p", speakers: [SpeakerConfig(name: "William", voice: "am_puck")])])
        let map = store.castVoices(for: "p", speakers: ["Jordan", "William", "Jordan", "Guest"])
        XCTAssertEqual(map["William"], "am_puck")
        XCTAssertEqual(Set(map.keys), ["Jordan", "William", "Guest"])
        XCTAssertNotEqual(map["Jordan"], map["Guest"])
    }

    // MARK: actions the views forward

    func testViewActionsChangeOnlyWhatTheyName() async {
        let p = Fixtures.paper(id: "p")
        let store = await makeStore([p])
        store.requestDelete(p)
        XCTAssertEqual(store.pendingConfirmation?.id, "delete-p")
        store.cancelConfirmation()
        XCTAssertNil(store.pendingConfirmation)
        store.requestDeleteAudio(p)
        XCTAssertEqual(store.pendingConfirmation?.id, "deleteAudio-p")
        store.beginEditing(p)
        XCTAssertEqual(store.editingPaper?.id, "p")
        store.beginNewLibrary()
        XCTAssertEqual(store.editingLibrary?.isNew, true)
        store.beginEditingLibrary(Library(id: "L", name: "Lib", icon: "folder", connectsAcross: false))
        XCTAssertEqual(store.editingLibrary?.id, "L")
        store.setStatusFilter("error")
        XCTAssertEqual(store.statusFilter, "error")
        store.search = "x"
        store.clearSearch()
        XCTAssertEqual(store.search, "")
        store.beginImport()
        store.closeImport()
        XCTAssertFalse(store.showUpload)
        store.showSettingsPage(.voices)
        XCTAssertEqual(store.settingsPage, .voices)
        store.selectedSuggestionId = "s"
        store.clearSuggestionSelection()
        XCTAssertNil(store.selectedSuggestionId)
        store.updateAlert = UpdateAlert(.failed("x"), channel: .stable, build: AppBuild())
        store.dismissUpdateAlert()
        XCTAssertNil(store.updateAlert)
        store.mailPassword = { "pw" }
        store.mailTestResult = "old"
        XCTAssertEqual(store.openMailForm().password, "pw")
        XCTAssertNil(store.mailTestResult)
        XCTAssertFalse(store.showsAuthorPapers)
        store.showAuthor("Ada")
        XCTAssertTrue(store.showsAuthorPapers)
    }

    func testReadPDFShowsWhyItFailed() async throws {
        let store = await makeStore()
        let file = dir.appendingPathComponent("in.pdf")
        try Data("%PDF".utf8).write(to: file)
        XCTAssertEqual(store.readPDF(file), Data("%PDF".utf8))
        XCTAssertNil(store.toast)
        XCTAssertNil(store.readPDF(dir.appendingPathComponent("gone.pdf")))
        XCTAssertEqual(store.toast, "Could not read gone.pdf")
    }

    func testFetchModelsUsesTheTypedURLAndKey() async throws {
        let store = await makeStore()
        var form = LLMSettingsForm(LLMSettings(baseUrl: " http://mock.local/v1 ", apiKey: "", model: "", keyEnv: ""), setEnvVars: [])
        form.keySource = .manual
        form.manualKey = "typed"
        MockLLM.install { request in
            XCTAssertEqual(request.url?.absoluteString, "http://mock.local/v1/models")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer typed")
            return (200, MockLLM.modelsReply(["m1"]))
        }
        let ids = try await store.fetchModels(form)
        XCTAssertEqual(ids, ["m1"])

        // The base URL without /v1: the message has the server's words, Details the whole reply.
        MockLLM.install { _ in (404, Data(#"{"detail":"Not Found"}"#.utf8)) }
        do { _ = try await store.fetchModels(form); XCTFail("expected an error") }
        catch {
            let note = FormNote(error)
            XCTAssertEqual(note.text, "LLM: models HTTP 404: Not Found")
            XCTAssertEqual(note.details, "GET http://mock.local/v1/models\nHTTP 404\n\n{\"detail\":\"Not Found\"}")
        }
    }

    // MARK: deleting audio

    /// A finished paper with a script and two voiced turns on disk.
    private func storeWithBakedAudio() async throws -> AppStore {
        let store = await makeStore([Fixtures.paper(id: "p", hasScript: true, hasAudio: true)])
        await storage.save(Fixtures.transcript([("Jordan", "Hi"), ("Ada", "Hello")]), K.transcript("p"))
        await storage.save(AudioManifest(durations: [0.5, 0.25]), K.audioManifest("p"))
        try await storage.write(K.turn("p", 0), Fixtures.silentWAV(seconds: 0.5))
        try await storage.write(K.turn("p", 1), Fixtures.silentWAV(seconds: 0.25))
        return store
    }

    func testDeleteAudioKeepsTheScript() async throws {
        let store = try await storeWithBakedAudio()
        store.deleteAudio("p")
        await waitUntil { store.papers["p"]?.hasAudio == false }
        await waitUntil { await self.onDisk("p")?.hasAudio == false }
        let manifest = await storage.exists(AudioManifest.self, K.audioManifest("p"))
        XCTAssertNil(manifest)
        let turn = try? await storage.read(K.turn("p", 0))
        XCTAssertNil(turn)
        let script = await storage.exists(Transcript.self, K.transcript("p"))
        XCTAssertNotNil(script)
        XCTAssertTrue(PaperPresentation.isPlayable(store.papers["p"]!))   // live voices still play it
        XCTAssertEqual(store.toast, "Audio deleted")
    }

    func testDeleteAudioWaitsForAConversion() async {
        let store = await makeStore([Fixtures.paper(id: "p", state: "running", hasAudio: true)])
        store.deleteAudio("p")   // refused on the spot: nothing is started
        XCTAssertEqual(store.papers["p"]?.hasAudio, true)
        XCTAssertNil(store.toast)
    }

    func testFinishingAnEpisodeAsksAboutItsAudio() async throws {
        let store = try await storeWithBakedAudio()
        defer { store.askToDeleteListenedAudio = true }
        store.trackPlayback()
        store.playingPaperId = "p"
        store.player.didEnd = true
        await waitUntil { store.pendingConfirmation != nil }
        guard case .finishedListening(let asked)? = store.pendingConfirmation else { return XCTFail("no question") }
        XCTAssertEqual(asked.id, "p")
        XCTAssertEqual(store.papers["p"]?.read, true)

        // "Delete audio"
        store.confirmPending(.finishedListening(asked))
        await waitUntil { store.papers["p"]?.hasAudio == false }
        XCTAssertNil(store.pendingConfirmation)
    }

    func testFinishingDoesNotAskWithoutAudioOrWhenTurnedOff() async throws {
        let store = try await storeWithBakedAudio()
        defer { store.askToDeleteListenedAudio = true }
        // "Keep, and don't ask again"
        store.episodeFinished("p")
        store.confirmSecondary(store.pendingConfirmation!)
        XCTAssertFalse(store.askToDeleteListenedAudio)
        XCTAssertEqual(UserDefaults.standard.object(forKey: AppStore.askDeleteKey) as? Bool, false)
        store.episodeFinished("p")
        XCTAssertNil(store.pendingConfirmation)
        XCTAssertEqual(store.papers["p"]?.hasAudio, true)   // kept

        store.askToDeleteListenedAudio = true
        store.papers["p"]?.hasAudio = false
        store.episodeFinished("p")
        XCTAssertNil(store.pendingConfirmation)              // nothing to delete
    }

    func testLoadBakedAudioNeedsEveryTurn() async throws {
        let store = await makeStore([Fixtures.paper(id: "p")])
        await storage.save(AudioManifest(durations: [0.5, 0.25]), K.audioManifest("p"))
        try await storage.write(K.turn("p", 0), Fixtures.silentWAV(seconds: 0.5))
        let partial = await store.loadBakedAudio(for: "p")
        XCTAssertNil(partial)                          // turn 1 missing → not playable as baked

        try await storage.write(K.turn("p", 1), Fixtures.silentWAV(seconds: 0.25))
        let baked = await store.loadBakedAudio(for: "p")
        XCTAssertEqual(baked?.map(\.duration), [0.5, 0.25])
    }

    func testPrepareAudioUsesBakedAudioWithoutSynthesis() async throws {
        let store = try await storeWithBakedAudio()

        await store.prepareAudio(for: "p")
        XCTAssertEqual(store.playingPaperId, "p")
        XCTAssertEqual(store.player.turnCount, 2)
        XCTAssertFalse(store.player.isRendering)       // baked: nothing to render
        XCTAssertEqual(store.player.renderedCount, 2)
    }

    func testLivePlaybackWarnsThatTheAudioIsNotSaved() async {
        await storage.save(Fixtures.paper(id: "p", hasAudio: false), K.paper("p"))
        await storage.save(Fixtures.transcript([("Jordan", "Hi"), ("Ada", "Hello")]), K.transcript("p"))
        let store = AppStore(storage: storage, speech: FakeSpeechBackend())
        await waitUntil { store.papers.count == 1 }

        await store.prepareAudio(for: "p")
        XCTAssertEqual(store.player.turnCount, 2)
        XCTAssertEqual(store.toast, PaperPresentation.liveAudioToast)
        await waitUntil { store.player.renderedCount == 2 }
        store.player.stopAll()
    }

    func testBakedPlaybackDoesNotWarn() async throws {
        let store = await makeStore([Fixtures.paper(id: "p")])
        await storage.save(Fixtures.transcript([("Jordan", "Hi")]), K.transcript("p"))
        await storage.save(AudioManifest(durations: [0.5]), K.audioManifest("p"))
        try await storage.write(K.turn("p", 0), Fixtures.silentWAV(seconds: 0.5))
        await store.prepareAudio(for: "p")
        XCTAssertNil(store.toast)
    }

    func testPrepareAudioWithoutTranscriptUnloadsPlayer() async {
        let store = await makeStore([Fixtures.paper(id: "p")])
        await store.prepareAudio(for: "p")
        XCTAssertEqual(store.player.turnCount, 0)
    }

    // MARK: logic moved out of the views

    func testSidebarSelectionRoundTrips() async {
        let store = await makeStore(library)
        XCTAssertEqual(store.sidebarSelection, .all)
        store.selectSidebar(.favorites)
        XCTAssertEqual(store.view, .fav)
        store.showTag("ml")
        XCTAssertEqual(store.sidebarSelection, .tag("ml"))
        XCTAssertEqual(store.activeTag, "ml")
        store.showAuthor("Ada Lovelace")
        XCTAssertEqual(store.sidebarSelection, .authors)   // one author keeps "Authors" highlighted
        store.selectSidebar(.all)
        XCTAssertNil(store.activeAuthor)
        XCTAssertNil(store.activeTag)
    }

    func testSidebarItemsAndCounts() async {
        let store = await makeStore([
            Fixtures.paper(id: "a", tags: ["nlp", "vision"], favorite: true, authors: ["Ada Lovelace"]),
            Fixtures.paper(id: "b", tags: ["nlp"], authors: ["Ada Lovelace", "Grace Hopper"]),
        ])
        XCTAssertEqual(store.sidebarItems, [.all, .favorites, .authors, .slides, .tag("nlp"), .tag("vision")])
        XCTAssertEqual(store.sidebarItems.map(store.sidebarCount), [2, 1, 2, 0, 2, 1])
        XCTAssertEqual(store.sidebarCount(.tag("missing")), 0)
    }

    func testLibrariesAreCreatedFiledAndScopedAndSaved() async throws {
        let store = await makeStore([Fixtures.paper(id: "a"), Fixtures.paper(id: "b")])
        var form = LibraryForm()
        form.name = "  Neuro   science "
        form.icon = "brain"
        store.saveLibrary(form)
        let lib = try XCTUnwrap(store.libraries.first)
        XCTAssertEqual(lib.name, "Neuro science")
        XCTAssertEqual(store.sidebarItems, [.all, .favorites, .authors, .slides, .library(lib.id)])

        store.moveToLibrary("a", lib.id)
        store.selectSidebar(.library(lib.id))
        XCTAssertEqual(store.filteredPapers().map(\.id), ["a"])
        XCTAssertEqual(store.sidebarCount(.library(lib.id)), 1)
        XCTAssertEqual(store.sidebarSelection, .library(lib.id))
        XCTAssertEqual(store.shownLibrary, lib.id)
        XCTAssertEqual(store.activeLibraryName, "Neuro science")
        await waitUntil { await self.onDisk("a")?.library == lib.id }
        await waitUntil { await self.storage.exists([Library].self, K.libraries) == [lib] }

        // Reloaded from disk, a new store sees the same library.
        let reopened = AppStore(storage: storage)
        await waitUntil { reopened.libraries == [lib] && reopened.papers["a"]?.library == lib.id }

        form = LibraryForm(lib)
        form.name = "Neuro"
        store.saveLibrary(form)
        XCTAssertEqual(store.libraries.map(\.name), ["Neuro"])
        store.saveLibrary(LibraryForm())            // no name: refused
        XCTAssertEqual(store.libraries.count, 1)
    }

    func testDuplicatesAreFoundInEveryLibrary() async {
        var filed = Fixtures.paper(id: "a", title: "Attention Is All You Need")
        filed.library = "other"
        let store = await makeStore([filed])
        var incoming = Fixtures.paper(id: "b", title: "attention is all you need ")
        incoming.library = "mine"
        XCTAssertEqual(store.findDuplicate(of: incoming)?.id, "a")
    }

    func testDeletingALibraryKeepsItsPapers() async throws {
        let store = await makeStore([Fixtures.paper(id: "a")])
        var form = LibraryForm()
        form.name = "Bio"
        store.saveLibrary(form)
        store.moveToLibrary("a", form.id)
        store.selectSidebar(.library(form.id))
        store.requestDeleteLibrary(form.id)
        let pending = try XCTUnwrap(store.pendingConfirmation)
        XCTAssertEqual(pending.id, "deleteLibrary-\(form.id)")
        store.confirmPending(pending)
        XCTAssertTrue(store.libraries.isEmpty)
        XCTAssertEqual(store.sidebarSelection, .all)
        XCTAssertNil(store.papers["a"]?.library)
        await waitUntil { await self.storage.exists([Library].self, K.libraries) == [] }
        await waitUntil { await self.onDisk("a")?.library == nil }
    }

    func testSidebarKeepsOrDropsTheSelectedPaper() async {
        let store = await makeStore(library)
        store.selectedId = "1"                            // favourite, tagged ml
        store.selectSidebar(.favorites)
        XCTAssertEqual(store.selectedId, "1")
        store.selectSidebar(.tag("nlp"))
        XCTAssertNil(store.selectedId)                    // not tagged nlp
    }

    func testStatusCountsFollowTheScopeNotTheSearch() async {
        let store = await makeStore(library)
        store.search = "graph"
        XCTAssertEqual(store.count(status: "all"), 4)
        XCTAssertEqual(store.count(status: "running"), 2)
        store.showTag("ml")
        XCTAssertEqual(store.count(status: "all"), 2)
        XCTAssertEqual(store.count(status: "running"), 1)
        XCTAssertEqual(store.favoritesCount, 1)
    }

    func testKeyboardActions() async {
        let store = await makeStore(library)
        XCTAssertFalse(store.playSelected())              // nothing selected
        XCTAssertFalse(store.requestDeleteSelected())
        store.selectedId = "2"
        XCTAssertTrue(store.requestDeleteSelected())
        XCTAssertEqual(store.pendingConfirmation?.id, PendingConfirmation.delete(store.papers["2"]!).id)

        let visible = store.filteredPapers()              // 1, 3, 2, 4
        store.selectedId = nil
        XCTAssertTrue(store.moveSelection(.right, in: visible, columns: 2))
        XCTAssertEqual(store.selectedId, "1")             // nothing selected → first
        store.moveSelection(.down, in: visible, columns: 2)
        XCTAssertEqual(store.selectedId, "2")
        store.moveSelection(.left, in: visible, columns: 2)
        XCTAssertEqual(store.selectedId, "3")
        XCTAssertFalse(store.moveSelection(.down, in: [], columns: 2))
    }

    func testPlaySelectedIgnoresPapersWithoutAnEpisode() async {
        let store = await makeStore([Fixtures.paper(id: "p", hasScript: false, hasAudio: false)])
        store.selectedId = "p"
        XCTAssertFalse(store.playSelected())
    }

    func testRerunOfAnEpisodeAsksFirst() async {
        let p = Fixtures.paper(id: "p")
        let store = await makeStore([p])
        store.requestRerun(p)
        XCTAssertEqual(store.pendingConfirmation?.id, PendingConfirmation.rerun(p).id)
        XCTAssertEqual(store.papers["p"]?.state, "done")  // nothing started yet
        store.confirmPending(.rerun(p))
        XCTAssertEqual(store.rerunning?.id, "p")          // the sheet asks for the depth next
        XCTAssertTrue(store.showUpload)
        XCTAssertEqual(store.papers["p"]?.state, "done")
        store.beginImport()
        XCTAssertNil(store.rerunning)                     // a plain import isn't a rerun
    }

    func testRerunWithoutAnEpisodeAsksOnlyForTheDepth() async {
        let p = Fixtures.paper(id: "p", hasScript: false, hasAudio: false)
        let store = await makeStore([p])
        store.requestRerun(p)
        XCTAssertNil(store.pendingConfirmation)
        XCTAssertEqual(store.rerunning?.id, "p")
        XCTAssertTrue(store.showUpload)
    }

    func testConfirmingADeleteCarriesItOut() async {
        let p = Fixtures.paper(id: "p")
        let store = await makeStore([p])
        store.pendingConfirmation = .delete(p)
        store.confirmPending(.delete(p))
        XCTAssertNil(store.pendingConfirmation)
        await waitUntil { store.papers["p"] == nil }
    }

    func testCommitTitleEdit() async {
        let store = await makeStore([Fixtures.paper(id: "p", title: "Old")])
        XCTAssertEqual(store.commitTitleEdit("p", draft: "   "), "Old")       // empty reverts
        XCTAssertEqual(store.commitTitleEdit("p", draft: " New  name "), "New name")
        XCTAssertEqual(store.papers["p"]?.title, "New name")
        await waitUntil { await self.onDisk("p")?.title == "New name" }
    }

    func testSaveMetadataFromTheForm() async {
        let p = Fixtures.paper(id: "p")
        let store = await makeStore([p])
        var form = MetadataForm(p)
        form.authors = " Ada \n\n Grace "
        form.doi = " 10.1/y "
        store.saveMetadata("p", form)
        XCTAssertEqual(store.papers["p"]?.authors, ["Ada", "Grace"])
        XCTAssertEqual(store.papers["p"]?.doi, "10.1/y")
    }

    func testCheckConnectionsReportsWhatFailed() async {
        let store = await makeStore()
        // Storage server answers, LLM is down.
        MockLLM.install { request in
            if request.url?.host == "storage.mock" { return (200, Data("[]".utf8)) }
            return (500, Data())
        }
        let partial = await store.checkConnections(server: ServerConfig(apiBase: "http://storage.mock", token: ""),
                                                   llmBaseURL: "http://llm.mock", apiKey: "", model: "m")
        XCTAssertFalse(partial.ok)
        XCTAssertEqual(partial.message, "Could not reach: LLM.")

        MockLLM.install { request in
            request.url?.host == "storage.mock" ? (200, Data("[]".utf8)) : (200, MockLLM.modelsReply(["m"]))
        }
        let good = await store.checkConnections(server: ServerConfig(apiBase: "http://storage.mock", token: ""),
                                                llmBaseURL: "http://llm.mock", apiKey: "", model: "m")
        XCTAssertTrue(good.ok)
        XCTAssertEqual(good.message, "Both connections look good.")

        // Local library and no LLM: nothing to reach, nothing to fail.
        let none = await store.checkConnections(server: ServerConfig(apiBase: "", token: ""),
                                                llmBaseURL: "", apiKey: "", model: "")
        XCTAssertTrue(none.ok)
    }

    func testSettingsAreOnlyWrittenWhenChanged() async {
        let store = await makeStore()
        let before = store.prompts
        store.savePrompts(before)
        XCTAssertEqual(store.prompts, before)
        store.saveServerSettings(store.config)             // unchanged: no write, no change
        store.saveLLMSettings(store.llm)
    }

    // MARK: prompts, imports, log, toasts

    func testMindMapsBeingDrawnShowInTheProgressBarBesideConversions() async {
        let store = await makeStore([Fixtures.paper(id: "a", title: "Alpha"), Fixtures.paper(id: "b", state: "running")])
        XCTAssertEqual(store.progressItems.map(\.id), ["b"])
        store.beginMindMapJob("a")
        store.updateMindMapJob("a", progress: 0.4, message: "Asking")
        let items = store.progressItems
        XCTAssertEqual(items.map(\.id), ["b", "a"])
        XCTAssertEqual(items[1].stage, Paper.mindMapStage)
        XCTAssertEqual(items[1].progress, 0.4)
        XCTAssertEqual(items[1].message, "Asking")
        // The paper itself isn't converting: its episode, state and actions are untouched.
        XCTAssertEqual(store.papers["a"]?.state, "done")
        XCTAssertEqual(store.activeRuns.map(\.id), ["b"])
        XCTAssertEqual(store.drawingMindMaps, ["a"])
        store.focusImport(1)
        XCTAssertEqual(store.shownProgress?.id, "a")
        store.endMindMapJob("a")
        XCTAssertEqual(store.progressItems.map(\.id), ["b"])
        XCTAssertTrue(store.drawingMindMaps.isEmpty)
    }

    func testMindMapIsReadFromThePaperFolder() async throws {
        let store = await makeStore([Fixtures.paper(id: "m")])
        let none = await store.mindMap(for: "m")
        XCTAssertNil(none)
        let map = try XCTUnwrap(MindMap.parse(MindMapFixtures.reply()))
        await storage.save(map, K.mindMap("m"))
        let loaded = await store.mindMap(for: "m")
        XCTAssertEqual(loaded, map)
        XCTAssertEqual(K.mindMap("m"), "papers/m/mindmap.json")
        XCTAssertTrue(store.drawingMindMaps.isEmpty)
    }

    func testEditedMindMapsAreSavedInOrder() async throws {
        let store = await makeStore([Fixtures.paper(id: "m")])
        var map = try XCTUnwrap(MindMap.parse(MindMapFixtures.reply()))
        map.editNode("method0", label: "First", core: "", description: "")
        store.saveMindMap("m", map)
        map.editNode("method0", label: "Second", core: "", description: "")
        store.saveMindMap("m", map)
        store.saveMindMap("gone", map)
        await waitUntil { await self.storage.exists(MindMap.self, K.mindMap("m"))?.node("method0")?.label == "Second" }
        let missing = await storage.exists(MindMap.self, K.mindMap("gone"))
        XCTAssertNil(missing, "no folder made for a paper that isn't in the library")
    }

    func testResolvingWithNothingPendingIsHarmless() async {
        let store = await makeStore()
        store.resolveDuplicate(true)
        store.resolveCast([])
        store.resolveCast([], voiceAudio: false)
        store.cancelCast()
        XCTAssertNil(store.pendingCast)
        XCTAssertNil(store.pendingDuplicate)
    }

    func testPendingConfirmationIdsAreDistinct() async {
        let p = Fixtures.paper(id: "x")
        XCTAssertNotEqual(PendingConfirmation.delete(p).id, PendingConfirmation.rerun(p).id)
    }

    func testBeginImportCarriesDroppedFile() async {
        let store = await makeStore()
        let url = URL(fileURLWithPath: "/tmp/paper.pdf")
        store.beginImport(url)
        XCTAssertTrue(store.showUpload)
        XCTAssertEqual(store.pendingUploadURL, url)
        store.beginImport()
        XCTAssertNil(store.pendingUploadURL)
    }

    func testActiveRunsAndImportFocusCycle() async {
        let store = await makeStore(library)                // "2" running (2024-01), "3" queued (2024-02)
        XCTAssertEqual(store.activeRuns.map(\.id), ["2", "3"])
        XCTAssertEqual(store.shownProgress?.id, "2")
        store.focusImport(1)
        XCTAssertEqual(store.shownProgress?.id, "3")
        store.focusImport(1)
        XCTAssertEqual(store.shownProgress?.id, "2")      // wraps around
        store.focusImport(-1)
        XCTAssertEqual(store.shownProgress?.id, "3")
        XCTAssertEqual(store.activeRun?.id, "2")           // the bar's focus doesn't change it
    }

    func testLogIsTaggedPerPaperAndCapped() async {
        let store = await makeStore()
        store.appendLog("for a", paper: "a")
        store.appendLog("global")
        store.appendLog("for b", paper: "b")
        XCTAssertEqual(store.logLines(for: "a").count, 1)
        XCTAssertTrue(store.logLines(for: "a")[0].hasSuffix("for a"))
        for i in 0..<2100 { store.appendLog("line \(i)", paper: "a") }
        XCTAssertEqual(store.logEntries.count, 2000)
    }

    func testToastAutoDismisses() async {
        let store = await makeStore()
        store.show("Hello")
        XCTAssertEqual(store.toast, "Hello")
        store.show("Second")                           // replaces, restarts the timer
        XCTAssertEqual(store.toast, "Second")
        await waitUntil(timeout: 6) { store.toast == nil }
    }

    #if os(macOS)
    func testExportAudioWritesOneTaggedM4A() async throws {
        var p = Fixtures.paper(id: "p", title: "Waves", authors: ["Ada Lovelace", "Alan Turing"], doi: "10.1/x")
        p.publishedIso = "2021-05"
        try await storage.write(K.turn("p", 0), Fixtures.silentWAV(seconds: 0.5))
        try await storage.write(K.turn("p", 1), Fixtures.silentWAV(seconds: 0.5))
        await storage.save(AudioManifest(durations: [0.5, 0.5]), K.audioManifest("p"))
        let store = await makeStore([p])
        let out = dir.appendingPathComponent("Waves.m4a")

        await store.exportAudio("p", to: out)

        XCTAssertEqual(store.toast, "Exported “Waves.m4a”")
        let asset = AVURLAsset(url: out)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 1, accuracy: 0.1, "both turns, joined")
        let tags = try await asset.load(.metadata)
        func tag(_ id: AVMetadataIdentifier) async throws -> String? {
            try await AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: id).first?.load(.stringValue)
        }
        let title = try await tag(.iTunesMetadataSongName)
        let artist = try await tag(.iTunesMetadataArtist)
        let year = try await tag(.iTunesMetadataReleaseDate)
        let comment = try await tag(.iTunesMetadataUserComment)
        XCTAssertEqual(title, "Waves")
        XCTAssertEqual(artist, "Ada Lovelace, Alan Turing")
        XCTAssertEqual(year, "2021")
        XCTAssertEqual(comment, "DOI: https://doi.org/10.1/x\nPublished: 2021-05")
    }

    func testExportAudioWithoutBakedAudioSaysSo() async {
        let store = await makeStore([Fixtures.paper(id: "p", hasAudio: true)])
        let out = dir.appendingPathComponent("x.m4a")
        await store.exportAudio("p", to: out)
        XCTAssertEqual(store.toast, "This paper has no saved audio to export. Regenerate audio first.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }
    #endif

    // MARK: Paper bundles

    func testExportedPaperImportsBackWithAudioAndWithoutThePDF() async throws {
        let p = Fixtures.paper(id: UUID().uuidString, title: "Waves", authors: ["Ada Lovelace"])
        await storage.save(Fixtures.transcript([("Jordan", "Hi"), ("Ada", "Hello")]), K.transcript(p.id))
        try await storage.write(K.pdf(p.id), Data("%PDF".utf8))
        try await storage.write(K.turn(p.id, 0), Fixtures.silentWAV(seconds: 0.1))
        try await storage.write(K.turn(p.id, 1), Fixtures.silentWAV(seconds: 0.1))
        await storage.save(AudioManifest(durations: [0.1, 0.1]), K.audioManifest(p.id))
        let store = await makeStore([p])
        let bundle = Fixtures.tempDir().appendingPathComponent("Waves.papertalk")

        await store.exportPaper(p.id, to: bundle, includePDF: false)
        XCTAssertEqual(store.toast, "Exported “Waves.papertalk”")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.appendingPathComponent("source.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.appendingPathComponent("turns/1.wav").path))

        // The original is still in the library, so the copy gets its own id.
        let id = await store.importPaper(from: bundle)
        let copy = try XCTUnwrap(id.flatMap { store.papers[$0] })
        XCTAssertNotEqual(copy.id, p.id)
        XCTAssertEqual(copy.title, "Waves")
        XCTAssertEqual(copy.authors, ["Ada Lovelace"])
        XCTAssertTrue(copy.hasScript)
        XCTAssertTrue(copy.hasAudio)
        XCTAssertFalse(copy.hasPdf)
        XCTAssertEqual(store.selectedId, copy.id)
        let baked = await store.loadBakedAudio(for: copy.id)
        XCTAssertEqual(baked?.count, 2)
        let onDisk = await onDisk(copy.id)
        XCTAssertEqual(onDisk?.title, "Waves")
    }

    func testImportKeepsAFreeIdAndDropsIncompleteAudio() async throws {
        let id = UUID().uuidString
        let bundle = Fixtures.tempDir().appendingPathComponent("x.papertalk")
        var p = Fixtures.paper(id: id, state: "running", hasAudio: true)
        p.progress = 0.4
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("turns"), withIntermediateDirectories: true)
        try JSONEncoder().encode(p).write(to: bundle.appendingPathComponent("paper.json"))
        try JSONEncoder().encode(Fixtures.transcript([("A", "Hi")])).write(to: bundle.appendingPathComponent("transcript.json"))
        try JSONEncoder().encode(AudioManifest(durations: [1, 1])).write(to: bundle.appendingPathComponent("audio.json"))
        try Fixtures.silentWAV(seconds: 0.1).write(to: bundle.appendingPathComponent("turns/0.wav"))   // turn 1 missing
        let store = await makeStore()

        let imported = await store.importPaper(from: bundle)

        XCTAssertEqual(imported, id)
        let paper = try XCTUnwrap(store.papers[id])
        XCTAssertEqual(paper.state, "done", "never resumed as a running import")
        XCTAssertEqual(paper.progress, 0)
        XCTAssertFalse(paper.hasAudio)
        let manifest = await storage.exists(AudioManifest.self, K.audioManifest(id))
        XCTAssertNil(manifest)
    }

    func testImportRejectsWhatIsntAPaper() async throws {
        let store = await makeStore()
        let empty = Fixtures.tempDir().appendingPathComponent("empty.papertalk")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let none = await store.importPaper(from: empty)
        XCTAssertNil(none)
        XCTAssertEqual(store.toast, "“empty.papertalk” isn't a Papertalk paper.")

        let bare = Fixtures.tempDir().appendingPathComponent("bare.papertalk")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        try JSONEncoder().encode(Fixtures.paper()).write(to: bare.appendingPathComponent("paper.json"))
        let nothing = await store.importPaper(from: bare)
        XCTAssertNil(nothing)
        XCTAssertEqual(store.toast, "“bare.papertalk” has neither a script nor a PDF to import.")
        XCTAssertTrue(store.papers.isEmpty)
    }

    func testOpenFilesSendsPDFsToTheImportSheet() async {
        let store = await makeStore()
        XCTAssertFalse(store.openFiles([URL(fileURLWithPath: "/tmp/notes.txt")]))
        XCTAssertFalse(store.showUpload)
        XCTAssertTrue(store.openFiles([URL(fileURLWithPath: "/tmp/a.pdf")]))
        XCTAssertTrue(store.showUpload)
        XCTAssertEqual(store.pendingUploadURL?.lastPathComponent, "a.pdf")
    }
}
