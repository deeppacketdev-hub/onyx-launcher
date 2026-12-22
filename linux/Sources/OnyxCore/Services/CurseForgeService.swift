import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "CurseForgeService")

// MARK: - API models

struct CFSearchResponse: Codable, Sendable {
    let data: [CFMod]
    let pagination: CFPagination
}

struct CFFilesResponse: Codable, Sendable {
    let data: [CFFile]
    let pagination: CFPagination
}

struct CFPagination: Codable, Sendable {
    let index: Int
    let pageSize: Int
    let resultCount: Int
    let totalCount: Int
}

struct CFMod: Codable, Identifiable, Sendable, Hashable {
    let id: Int
    let gameId: Int
    let name: String
    let slug: String
    let links: CFLinks
    let summary: String
    let downloadCount: Int
    let logo: CFImage?
    let authors: [CFAuthor]
    let categories: [CFCategory]
    let classId: Int?
    /// The category the author picked as the main one. `categories` is often just every category of the class.
    var primaryCategoryId: Int? = nil
    /// False when the author forbids downloads through third-party apps.
    let allowModDistribution: Bool?

    enum CodingKeys: String, CodingKey {
        case id, gameId, name, slug, links, summary, downloadCount, logo, authors, categories, classId, primaryCategoryId, allowModDistribution
    }

    /// The API leaves the flag out for older projects, and those can be downloaded.
    var allowsThirdPartyDownload: Bool { allowModDistribution != false }
    
    var formattedDownloads: String {
        if downloadCount >= 1_000_000 {
            return String(format: "%.1fM", Double(downloadCount) / 1_000_000)
        } else if downloadCount >= 1_000 {
            return String(format: "%.1fK", Double(downloadCount) / 1_000)
        }
        return "\(downloadCount)"
    }
    
    var authorName: String? {
        authors.first?.name
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: CFMod, rhs: CFMod) -> Bool {
        lhs.id == rhs.id
    }
}

struct CFLinks: Codable, Sendable {
    let websiteUrl: String?
    let wikiUrl: String?
    let issuesUrl: String?
    let sourceUrl: String?
}

struct CFImage: Codable, Sendable {
    let thumbnailUrl: String?
    let url: String?

    enum CodingKeys: String, CodingKey {
        case thumbnailUrl, url
    }
}

struct CFAuthor: Codable, Sendable {
    let name: String
    let url: String?

    enum CodingKeys: String, CodingKey {
        case name, url
    }
}

struct CFCategory: Codable, Sendable {
    let id: Int
    let name: String
    let slug: String
    let url: String
    let iconUrl: String

    enum CodingKeys: String, CodingKey {
        case id, name, slug, url, iconUrl
    }
}

struct CFFile: Codable, Identifiable, Sendable {
    let id: Int
    let modId: Int
    let displayName: String
    let fileName: String
    let fileLength: Int
    let downloadUrl: String?
    let gameVersions: [String]
    let dependencies: [CFDependency]?
    let fileDate: String
    /// 1 release, 2 beta, 3 alpha
    var releaseType: Int? = nil
    var hashes: [CFFileHash]? = nil
    var isAvailable: Bool? = nil
    var isServerPack: Bool? = nil
    var fileFingerprint: Int64? = nil

    enum CodingKeys: String, CodingKey {
        case id, modId, displayName, fileName, fileLength, downloadUrl, gameVersions, dependencies, fileDate
        case releaseType, hashes, isAvailable, isServerPack, fileFingerprint
    }

    /// `gameVersions` also holds loader names, environments and Java versions. They are dropped here.
    var minecraftVersions: [String] {
        ModCompatibility.cfMinecraftVersions(of: gameVersions)
    }

    var loaders: [String] {
        gameVersions.filter { ModCompatibility.cfLoaderNames[$0.lowercased()] != nil }
    }

    var sha1: String? {
        hashes?.first(where: { $0.algo == 1 })?.value
    }

    var expected: ModFileInstaller.Expected {
        ModFileInstaller.Expected(sha1: sha1, sha512: nil, size: fileLength > 0 ? fileLength : nil)
    }
}

struct CFFileHash: Codable, Sendable {
    let value: String
    /// 1 sha1, 2 md5
    let algo: Int
}

struct CFDependency: Codable, Sendable {
    let modId: Int
    /// 1 embedded library, 2 optional, 3 required, 4 tool, 5 incompatible, 6 include
    let relationType: Int
}

private struct CFFingerprintResponse: Codable, Sendable {
    struct Match: Codable, Sendable {
        let id: Int
        let file: CFFile
    }
    struct Payload: Codable, Sendable {
        let exactMatches: [Match]
    }
    let data: Payload
}

// MARK: - Service

@MainActor
@Observable
final class CurseForgeService {
    var searchResults: [CFMod] = []
    var isSearching = false
    var isLoadingMore = false
    var hasMoreResults = true
    var currentOffset = 0
    var error: String?

    /// Files of `modFilesModId` for the last requested target, best first.
    var modFiles: [CFFile] = []
    var modFilesModId: Int?
    var isLoadingFiles = false

    nonisolated static let baseURL = "https://api.curseforge.com/v1"
    nonisolated static let minecraftGameId = 432

    // loadMore() repeats the search with these
    private var lastQuery = ""
    private var lastGameVersion: String?
    private var lastLoader: ModLoaderType?
    private var lastClassId: Int = 6
    private var lastSortField: Int = 2
    private var lastCategoryId: Int? = nil
    private var lastPrimaryCategoryOnly = false
    private var searchGeneration = 0
    private var filesGeneration = 0

    /// Every API call needs the key header, so all requests are built here.
    nonisolated static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(ServiceKeys.curseForge, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    // MARK: - Search

    /// The sortField values used here: 1 featured, 2 popularity, 3 last updated, 6 total downloads.
    static func cfSortField(from modrinthSort: ModrinthSortIndex) -> Int {
        switch modrinthSort {
        case .relevance: return 1
        case .downloads: return 6
        case .follows:   return 2
        case .newest:    return 3  // by last update, not by release date
        case .updated:   return 3
        }
    }

    /// `isListed` can drop most of a page. A search asks for more pages until it has this many projects or hits
    /// the page limit.
    private static let minimumVisibleResults = 15
    private static let maximumPagesPerRequest = 4

    /// Hides projects whose author forbids third-party downloads. `primaryCategoryOnly` is for worlds: their authors
    /// tick every category, so the same Skyblock maps would top each of them.
    nonisolated static func isListed(_ mod: CFMod, categoryId: Int?, primaryCategoryOnly: Bool) -> Bool {
        guard mod.allowsThirdPartyDownload else { return false }
        guard primaryCategoryOnly, let categoryId else { return true }
        return mod.primaryCategoryId == categoryId
    }

    func search(
        query: String,
        gameVersion: String? = nil,
        loader: ModLoaderType? = nil,
        classId: Int = 6,
        limit: Int = 40,
        isLoadMore: Bool = false,
        sortField: Int = 2,
        categoryId: Int? = nil,
        primaryCategoryOnly: Bool = false
    ) async {
        if isLoadMore {
            guard hasMoreResults && !isLoadingMore && !isSearching else { return }
            isLoadingMore = true
        } else {
            searchGeneration += 1
            isSearching = true
            isLoadingMore = false
            currentOffset = 0
            searchResults = []
            hasMoreResults = true
        }
        let generation = searchGeneration

        error = nil
        lastQuery = query
        lastGameVersion = gameVersion
        lastLoader = loader
        lastClassId = classId
        lastSortField = sortField
        lastCategoryId = categoryId
        lastPrimaryCategoryOnly = primaryCategoryOnly

        // Collect here and publish at the end, in the same turn that clears `isLoadingMore`. A caller that loads the
        // next page when the offset changes would otherwise ask too early and be ignored.
        var listed: [CFMod] = []
        var offset = currentOffset
        var more = true
        var failure: Error?
        do {
            var pages = 0
            repeat {
                guard var components = URLComponents(string: "\(Self.baseURL)/mods/search") else { throw URLError(.badURL) }
                var queryItems = [
                    URLQueryItem(name: "gameId", value: "\(Self.minecraftGameId)"),
                    URLQueryItem(name: "classId", value: "\(classId)"),
                    URLQueryItem(name: "sortField", value: "\(sortField)"),
                    URLQueryItem(name: "sortOrder", value: "desc"),
                    URLQueryItem(name: "pageSize", value: "\(limit)"),
                    URLQueryItem(name: "index", value: "\(offset)")
                ]

                if !query.isEmpty {
                    queryItems.append(URLQueryItem(name: "searchFilter", value: query))
                }
                if let version = gameVersion {
                    queryItems.append(URLQueryItem(name: "gameVersion", value: version))
                }
                // Only mods and modpacks have a loader. Quilt runs Fabric mods, so search for those.
                if let loader = loader, classId == 6 || classId == 4471 {
                    let searchLoader: ModLoaderType = loader == .quilt ? .fabric : loader
                    queryItems.append(URLQueryItem(name: "modLoaderType", value: "\(ModCompatibility.cfLoaderId(for: searchLoader))"))
                }
                if let catId = categoryId {
                    queryItems.append(URLQueryItem(name: "categoryId", value: "\(catId)"))
                }
                components.queryItems = queryItems
                guard let url = components.url else { throw URLError(.badURL) }

                let result = try await ModHTTP.json(CFSearchResponse.self, for: Self.request(url))
                guard generation == searchGeneration else { return }

                listed += result.data.filter { Self.isListed($0, categoryId: categoryId, primaryCategoryOnly: primaryCategoryOnly) }
                offset += result.data.count
                pages += 1
                // CurseForge does not page past index + pageSize = 10000
                more = !result.data.isEmpty
                    && offset < result.pagination.totalCount
                    && offset + limit <= 10_000
            } while more && listed.count < Self.minimumVisibleResults && pages < Self.maximumPagesPerRequest
        } catch {
            guard generation == searchGeneration else { return }
            failure = error
        }

        // Pages that arrived before a failure still count
        if isLoadMore {
            let existing = Set(searchResults.map(\.id))
            searchResults.append(contentsOf: listed.filter { !existing.contains($0.id) })
        } else {
            searchResults = listed
        }
        currentOffset = offset
        if let failure {
            self.error = "Search failed: \(failure.localizedDescription)"
            hasMoreResults = false
            logger.error("Search failed: \(failure.localizedDescription)")
        } else {
            hasMoreResults = more
        }
        isSearching = false
        isLoadingMore = false
    }

    nonisolated func fetchModInfo(modId: Int) async throws -> CFMod {
        guard let url = URL(string: "\(Self.baseURL)/mods/\(modId)") else { throw URLError(.badURL) }
        struct CFModResponse: Codable { let data: CFMod }
        return try await ModHTTP.json(CFModResponse.self, for: Self.request(url)).data
    }

    nonisolated func fetchMods(modIds: [Int]) async throws -> [CFMod] {
        let unique = Array(Set(modIds)).sorted()
        guard !unique.isEmpty, let url = URL(string: "\(Self.baseURL)/mods") else { return [] }
        struct CFModsRequestBody: Codable { let modIds: [Int] }
        struct CFModsResponse: Codable { let data: [CFMod] }
        var result: [CFMod] = []
        for start in stride(from: 0, to: unique.count, by: 100) {
            var request = Self.request(url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(CFModsRequestBody(modIds: Array(unique[start..<min(start + 100, unique.count)])))
            result += try await ModHTTP.json(CFModsResponse.self, for: request).data
        }
        return result
    }

    /// A one-off lookup by exact `slug` or by text, most downloaded first. Leaves `searchResults` and the paging
    /// state alone.
    nonisolated func findMods(slug: String? = nil, query: String? = nil, target: ModTarget, limit: Int = 5) async throws -> [CFMod] {
        guard var components = URLComponents(string: "\(Self.baseURL)/mods/search") else { throw URLError(.badURL) }
        var queryItems = [
            URLQueryItem(name: "gameId", value: "\(Self.minecraftGameId)"),
            URLQueryItem(name: "classId", value: "6"),
            URLQueryItem(name: "sortField", value: "6"),
            URLQueryItem(name: "sortOrder", value: "desc"),
            URLQueryItem(name: "pageSize", value: "\(limit)"),
            URLQueryItem(name: "gameVersion", value: target.gameVersion)
        ]
        if let slug { queryItems.append(URLQueryItem(name: "slug", value: slug)) }
        if let query, !query.isEmpty { queryItems.append(URLQueryItem(name: "searchFilter", value: query)) }
        if let loader = target.loader {
            let searchLoader: ModLoaderType = loader == .quilt ? .fabric : loader
            queryItems.append(URLQueryItem(name: "modLoaderType", value: "\(ModCompatibility.cfLoaderId(for: searchLoader))"))
        }
        components.queryItems = queryItems
        guard let url = components.url else { throw URLError(.badURL) }
        return try await ModHTTP.json(CFSearchResponse.self, for: Self.request(url)).data
    }

    func loadMore() async {
        await search(
            query: lastQuery,
            gameVersion: lastGameVersion,
            loader: lastLoader,
            classId: lastClassId,
            isLoadMore: true,
            sortField: lastSortField,
            categoryId: lastCategoryId,
            primaryCategoryOnly: lastPrimaryCategoryOnly
        )
    }

    // MARK: - Files

    /// Fills `modFiles`. The latest request wins.
    func getFiles(modId: Int, target: ModTarget) async {
        filesGeneration += 1
        let generation = filesGeneration
        isLoadingFiles = true
        modFiles = []
        modFilesModId = nil
        do {
            let files = try await fetchFiles(modId: modId, target: target)
            guard generation == filesGeneration else { return }
            modFiles = files
        } catch {
            guard generation == filesGeneration else { return }
            logger.error("Files failed for \(modId): \(error.localizedDescription)")
        }
        modFilesModId = modId
        isLoadingFiles = false
    }

    /// Best file first. Every answer is checked again here, because `gameVersions` mixes Minecraft versions with
    /// loader and environment names.
    nonisolated func fetchFiles(modId: Int, target: ModTarget) async throws -> [CFFile] {
        guard var components = URLComponents(string: "\(Self.baseURL)/mods/\(modId)/files") else { throw URLError(.badURL) }
        var queryItems = [
            URLQueryItem(name: "pageSize", value: "50"),
            URLQueryItem(name: "gameVersion", value: target.gameVersion)
        ]
        if let loader = target.loader, target.kind == .mod, loader != .quilt {
            queryItems.append(URLQueryItem(name: "modLoaderType", value: "\(ModCompatibility.cfLoaderId(for: loader))"))
        }
        components.queryItems = queryItems
        guard let url = components.url else { throw URLError(.badURL) }
        let result = try await ModHTTP.json(CFFilesResponse.self, for: Self.request(url))
        return ModCompatibility.rankedCFFiles(result.data, target: target)
    }

    /// POST /mods/files, keyed by file id. One request per file would hit the rate limit on a big pack.
    nonisolated func fetchFiles(fileIds: [Int]) async throws -> [Int: CFFile] {
        let unique = Array(Set(fileIds))
        guard !unique.isEmpty, let url = URL(string: "\(Self.baseURL)/mods/files") else { return [:] }
        var result: [Int: CFFile] = [:]
        for start in stride(from: 0, to: unique.count, by: 100) {
            var request = Self.request(url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["fileIds": Array(unique[start..<min(start + 100, unique.count)])])
            for file in try await ModHTTP.json(CFFilesResponse.self, for: request).data {
                result[file.id] = file
            }
        }
        return result
    }

    nonisolated func fetchFile(modId: Int, fileId: Int) async throws -> CFFile {
        guard let url = URL(string: "\(Self.baseURL)/mods/\(modId)/files/\(fileId)") else { throw URLError(.badURL) }
        struct ResponseWrapper: Codable { let data: CFFile }
        return try await ModHTTP.json(ResponseWrapper.self, for: Self.request(url)).data
    }

    /// Takes MurmurHash2 fingerprints, see `ModCompatibility.curseForgeFingerprint`. Files CurseForge does not know
    /// are missing from the result.
    nonisolated func identifyByFingerprints(_ fingerprints: [UInt32]) async throws -> [UInt32: CFFile] {
        let unique = Array(Set(fingerprints))
        guard !unique.isEmpty, let url = URL(string: "\(Self.baseURL)/fingerprints/\(Self.minecraftGameId)") else { return [:] }
        var request = Self.request(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["fingerprints": unique.map { Int($0) }])
        let response = try await ModHTTP.json(CFFingerprintResponse.self, for: request)
        var result: [UInt32: CFFile] = [:]
        for match in response.data.exactMatches {
            if let fingerprint = match.file.fileFingerprint, let key = UInt32(exactly: fingerprint) {
                result[key] = match.file
            }
        }
        return result
    }

    // MARK: - Download

    /// The API hides `downloadUrl` for some files, but the CDN path follows from the file id and name.
    nonisolated static func downloadURL(for file: CFFile) -> URL? {
        if let urlStr = file.downloadUrl, let directUrl = URL(string: urlStr) {
            return directUrl
        }
        return ModCompatibility.curseForgeCDNURL(fileId: file.id, fileName: file.fileName)
    }

    /// Checks the file against CurseForge's sha1 and size and never leaves a partial one behind.
    nonisolated func downloadFile(file: CFFile, to directory: URL) async throws -> URL {
        guard let url = Self.downloadURL(for: file) else { throw CurseForgeError.distributionRestricted }
        return try await ModFileInstaller.install(from: url, fileName: file.fileName, into: directory, expected: file.expected)
    }

    /// Nil when no file supports exactly this version and loader.
    nonisolated func findCompatibleFile(modId: Int, target: ModTarget) async throws -> CFFile? {
        try await fetchFiles(modId: modId, target: target).first
    }
}

enum CurseForgeError: LocalizedError {
    case distributionRestricted
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .distributionRestricted: return "This mod does not allow 3rd party distribution"
        case .downloadFailed(let name): return "Failed to download \(name)"
        }
    }
}
