import Foundation
import Testing
@testable import MusicCore

struct TagNameTests {
    @Test func convertsWhitespaceAndHyphensWithoutCollapsingThem() {
        #expect(Tag.normalizedName(" Quiet-work\tmusic\n ") == "_Quiet_work_music__")
        #expect(Tag.normalizedName("already_valid_123") == "already_valid_123")
    }

    @Test func removesPunctuationSymbolsAndWholeEmojiCharacters() {
        #expect(Tag.normalizedName("#Focus!@/$%&*()+={}[]:;,?.\\|\"'") == "Focus")
        #expect(Tag.normalizedName("a🎵b👨‍👩‍👧‍👦c3️⃣4⃣5️") == "abc")
        #expect(Tag.normalizedName("🎶#?!") == "")
    }

    @Test func preservesUnicodeLettersNumbersAndAccents() {
        let normalized = Tag.normalizedName("café Cafe\u{301} 한국어 ١٢٣")
        #expect(normalized == "café_Café_한국어_١٢٣")
        #expect(Tag.normalizedName(normalized) == normalized)
    }

    @Test func createAndRenameNormalizeBeforeCaseInsensitiveDeduplication() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TagNameTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("library.sqlite"))

        let tag = try await store.createTag(name: "#Quiet-work!")
        #expect(tag.name == "Quiet_work")
        let duplicate = try await store.createTag(name: "QUIET WORK")
        #expect(duplicate == tag)

        try await store.renameTag(id: tag.id, name: "Calm music🎵")
        let renamed = try await store.createTag(name: "CALM-MUSIC")
        #expect(renamed.id == tag.id)
        #expect(renamed.name == "Calm_music")
        #expect(try await store.tags() == [renamed])
    }

    @Test func invalidNamesCannotCreateOrEraseTags() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TagNameTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("library.sqlite"))

        await #expect(throws: LibraryError.self) {
            _ = try await store.createTag(name: "#🎵!")
        }
        #expect(try await store.tags().isEmpty)

        let tag = try await store.createTag(name: "Focus")
        await #expect(throws: LibraryError.self) {
            try await store.renameTag(id: tag.id, name: "🎵#?!")
        }
        #expect(try await store.tags() == [tag])
    }

    @Test func renameRejectsNormalizedDuplicatesButAllowsCaseOnlyChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TagNameTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let first = try await store.createTag(name: "Quiet_work")
        let second = try await store.createTag(name: "Focus")

        do {
            try await store.renameTag(id: second.id, name: "QUIET-WORK!")
            Issue.record("Renaming to an existing normalized name should fail")
        } catch let error as LibraryError {
            #expect(error.message == "A tag with this name already exists.")
        }
        #expect(try await store.tags() == [first, second])

        try await store.renameTag(id: first.id, name: "quiet work")
        #expect(try await store.tags() == [Tag(id: first.id, name: "quiet_work"), second])
    }

    @Test func renameRejectsDeletedTagsWithoutChangingOtherTags() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TagNameTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let survivor = try await store.createTag(name: "Keep")
        let deleted = try await store.createTag(name: "Delete")
        try await store.deleteTag(id: deleted.id)

        do {
            try await store.renameTag(id: deleted.id, name: "Renamed")
            Issue.record("Renaming a deleted tag should fail")
        } catch let error as LibraryError {
            #expect(error.message == "This tag no longer exists.")
        }
        #expect(try await store.tags() == [survivor])
    }
}
