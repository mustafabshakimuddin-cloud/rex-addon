import Foundation
import Testing
@testable import Reel

/// The lists the app ships (built by tools/make_content_blocklist.py), read from the app bundle.
struct BundledBlocklistTests {
    @Test func shipsWithTheApp() throws {
        let list = try #require(ContentBlocklist.bundled())
        #expect(list.hentai.count > 1000)
        #expect(list.nsfw.count > 1000)
        #expect(list.hentai.isDisjoint(with: list.nsfw))
        // Redo of Healer, Interspecies Reviewers, Belladonna of Sadness: NSFW, not hentai.
        for id in [113425, 110270, 3220] {
            #expect(!list.hentai.contains("anilist:\(id)"))
            #expect(list.nsfw.contains("anilist:\(id)"))
        }
        for key in ["anilist:154587", "anilist:21", "anilist:16498", "anilist:113415", "tt0388629", "tt2560140"] {
            #expect(!list.hentai.contains(key) && !list.nsfw.contains(key), "\(key)")
        }
    }
}
