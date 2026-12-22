import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "ModrinthService")

// MARK: - API models

struct ModrinthGalleryImage: Codable, Sendable, Hashable {
    let url: String
    let featured: Bool?
    let title: String?
}

struct ModrinthSearchResult: Codable, Sendable {
    let hits: [ModrinthProject]
    let totalHits: Int
    let limit: Int
    let offset: Int

    enum CodingKeys: String, CodingKey {
        case hits
        case totalHits = "total_hits"
        case limit, offset
    }
}

struct ModrinthProject: Codable, Identifiable, Sendable, Hashable {
    let projectId: String
    let slug: String
    let title: String
    let description: String
    let categories: [String]
    let clientSide: String?
    let serverSide: String?
    let projectType: String
    let downloads: Int
    let iconUrl: String?
    let dateCreated: String?
    let dateModified: String?
    let latestVersion: String?
    let versions: [String]
    let follows: Int
    let author: String?

    var javaAddress: String?
    var bedrockAddress: String?
    var gallery: [String]?
    var featuredGallery: String?

    var id: String { projectId }

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case slug, title, description, categories
        case clientSide = "client_side"
        case serverSide = "server_side"
        case projectType = "project_type"
        case downloads
        case iconUrl = "icon_url"
        case dateCreated = "date_created"
        case dateModified = "date_modified"
        case latestVersion = "latest_version"
        case versions, follows, author
        case javaAddress = "java_address"
        case bedrockAddress = "bedrock_address"
        case gallery
        case featuredGallery = "featured_gallery"
    }

    var formattedDownloads: String {
        if downloads >= 1_000_000 {
            return String(format: "%.1fM", Double(downloads) / 1_000_000)
        } else if downloads >= 1_000 {
            return String(format: "%.1fK", Double(downloads) / 1_000)
        }
        return "\(downloads)"
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(projectId)
    }

    static func == (lhs: ModrinthProject, rhs: ModrinthProject) -> Bool {
        lhs.projectId == rhs.projectId
    }
}

/// GET /v2/project/{id}
struct ModrinthProjectDetail: Codable, Sendable {
    let id: String
    let slug: String
    let title: String
    let description: String
    let body: String?
    let categories: [String]
    let clientSide: String?
    let serverSide: String?
    let projectType: String?
    let downloads: Int
    let iconUrl: String?
    let sourceUrl: String?
    let issuesUrl: String?
    let wikiUrl: String?
    let discordUrl: String?
    let donationUrls: [DonationLink]?
    let license: ModrinthLicense?
    let versions: [String]
    let followers: Int?
    let javaAddress: String?
    let bedrockAddress: String?
    let gallery: [ModrinthGalleryImage]?
    let featuredGallery: String?

    enum CodingKeys: String, CodingKey {
        case id, slug, title, description, body, categories
        case clientSide = "client_side"
        case serverSide = "server_side"
        case projectType = "project_type"
        case downloads
        case iconUrl = "icon_url"
        case sourceUrl = "source_url"
        case issuesUrl = "issues_url"
        case wikiUrl = "wiki_url"
        case discordUrl = "discord_url"
        case donationUrls = "donation_urls"
        case license, versions, followers
        case javaAddress = "java_address"
        case bedrockAddress = "bedrock_address"
        case gallery
        case featuredGallery = "featured_gallery"
    }
}

struct DonationLink: Codable, Sendable, Identifiable {
    let id: String
    let platform: String
    let url: String
}

struct ModrinthLicense: Codable, Sendable {
    let id: String?
    let name: String?
    let url: String?
}

struct ModrinthVersion: Codable, Identifiable, Sendable {
    let id: String
    let projectId: String
    let name: String
    let versionNumber: String
    let gameVersions: [String]
    let loaders: [String]
    let files: [ModrinthFile]
    let dependencies: [ModrinthDependency]?
    let datePublished: String
    /// "release", "beta" or "alpha"
    var versionType: String? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case projectId = "project_id"
        case name
        case versionNumber = "version_number"
        case gameVersions = "game_versions"
        case loaders, files, dependencies
        case datePublished = "date_published"
        case versionType = "version_type"
    }
}

struct ModrinthDependency: Codable, Sendable {
    let versionId: String?
    let projectId: String?
    var fileName: String? = nil
    let dependencyType: String

    enum CodingKeys: String, CodingKey {
        case versionId = "version_id"
        case projectId = "project_id"
        case fileName = "file_name"
        case dependencyType = "dependency_type"
    }
}

struct ModrinthFile: Codable, Sendable {
    let hashes: ModrinthHashes
    let url: String
    let filename: String
    let primary: Bool
    let size: Int

    var expected: ModFileInstaller.Expected {
        ModFileInstaller.Expected(sha1: hashes.sha1, sha512: hashes.sha512, size: size)
    }
}

struct ModrinthHashes: Codable, Sendable {
    let sha1: String?
    let sha512: String?
}

extension ModrinthProject {
    /// Dependencies are fetched as full details. This turns one into the type that search returns.
    init(detail: ModrinthProjectDetail) {
        self.init(
            projectId: detail.id,
            slug: detail.slug,
            title: detail.title,
            description: detail.description,
            categories: detail.categories,
            clientSide: detail.clientSide,
            serverSide: detail.serverSide,
            projectType: detail.projectType ?? "mod",
            downloads: detail.downloads,
            iconUrl: detail.iconUrl,
            dateCreated: nil,
            dateModified: nil,
            latestVersion: nil,
            versions: detail.versions,
            follows: detail.followers ?? 0,
            author: nil
        )
    }
}

enum ModrinthSortIndex: String, CaseIterable, Identifiable {
    case relevance
    case downloads
    case follows
    case newest
    case updated

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .relevance: return "Relevance"
        case .downloads: return "Downloads"
        case .follows: return "Popularity"
        case .newest: return "Newest"
        case .updated: return "Recently Updated"
        }
    }
}

// MARK: - Service

@MainActor
@Observable
final class ModrinthService {
    var searchResults: [ModrinthProject] = []
    var isSearching = false
    var isLoadingMore = false
    var hasMoreResults = true
    var currentOffset = 0
    var lastQuery = ""
    var lastGameVersion: String?
    var lastLoader: ModLoaderType?
    var lastProjectType: ModrinthProjectType = .mod
    var lastSortBy: ModrinthSortIndex = .relevance
    var lastCategoryTag: String? = nil
    var lastCategoryTags: [String]? = nil
    var lastCustomFacets: [[String]]? = nil

    /// Versions of `projectVersionsProjectId` for the last requested target, best first.
    var projectVersions: [ModrinthVersion] = []
    var projectVersionsProjectId: String?
    var isLoadingVersions = false
    var projectDetail: ModrinthProjectDetail?
    var isLoadingDetail = false
    var error: String?

    nonisolated static let baseURL = "https://api.modrinth.com/v2"

    /// Every new request bumps its counter, so a late answer to an older one is dropped.
    private var searchGeneration = 0
    private var detailGeneration = 0
    private var versionsGeneration = 0

    /// The game version filters every type: a resource pack for 26.3 is no use in a 26.1 instance.
    /// The loader only matters for mods, modpacks and servers. Quilt also matches Fabric projects.
    static func searchFacets(
        projectType: ModrinthProjectType,
        gameVersion: String?,
        loader: ModLoaderType?,
        categoryTag: String?,
        categoryTags: [String]?
    ) -> [[String]] {
        var facets: [[String]] = [["project_type:\(projectType.rawValue)"]]
        if let tag = categoryTag {
            facets.append(["categories:\(tag)"])
        }
        for tag in categoryTags ?? [] {
            facets.append(["categories:\(tag)"])
        }
        if let version = gameVersion, !version.isEmpty {
            facets.append(["versions:\(version)"])
        }
        if let loader, projectType == .mod || projectType == .modpack || projectType == .server {
            facets.append(ModCompatibility.acceptedLoaderNames(for: loader).sorted().map { "categories:\($0)" })
        }
        return facets
    }

    func search(
        query: String,
        gameVersion: String? = nil,
        loader: ModLoaderType? = nil,
        projectType: ModrinthProjectType = .mod,
        sortBy: ModrinthSortIndex = .relevance,
        limit: Int = 40,
        isLoadMore: Bool = false,
        categoryTag: String? = nil,
        categoryTags: [String]? = nil,
        customFacets: [[String]]? = nil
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

        // loadMore() repeats the search with these
        lastQuery = query
        lastGameVersion = gameVersion
        lastLoader = loader
        lastProjectType = projectType
        lastSortBy = sortBy
        lastCategoryTag = categoryTag
        lastCategoryTags = categoryTags
        lastCustomFacets = customFacets

        do {
            let facets = customFacets ?? Self.searchFacets(
                projectType: projectType,
                gameVersion: gameVersion,
                loader: loader,
                categoryTag: categoryTag,
                categoryTags: categoryTags
            )
            let facetsJSON = try JSONSerialization.data(withJSONObject: facets)
            let facetsString = String(data: facetsJSON, encoding: .utf8) ?? "[]"

            guard var components = URLComponents(string: "\(Self.baseURL)/search") else { throw URLError(.badURL) }
            components.queryItems = [
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "facets", value: facetsString),
                URLQueryItem(name: "limit", value: "\(limit)"),
                URLQueryItem(name: "offset", value: "\(currentOffset)"),
                URLQueryItem(name: "index", value: sortBy.rawValue)
            ]
            guard let url = components.url else { throw URLError(.badURL) }

            var request = URLRequest(url: url)
            request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
            let result = try await ModHTTP.json(ModrinthSearchResult.self, for: request)

            // A newer search has started, its results win
            guard generation == searchGeneration else { return }

            if isLoadMore {
                // Pages can overlap, so skip projects that are already in the list
                let existingIDs = Set(searchResults.map { $0.projectId })
                searchResults.append(contentsOf: result.hits.filter { !existingIDs.contains($0.projectId) })
            } else {
                searchResults = result.hits
            }
            currentOffset += result.hits.count
            hasMoreResults = !result.hits.isEmpty && currentOffset < result.totalHits
        } catch {
            guard generation == searchGeneration else { return }
            self.error = "Search failed: \(error.localizedDescription)"
            hasMoreResults = false
            logger.error("Search failed: \(error.localizedDescription)")
        }

        isSearching = false
        isLoadingMore = false
    }

    func loadMore() async {
        await search(
            query: lastQuery,
            gameVersion: lastGameVersion,
            loader: lastLoader,
            projectType: lastProjectType,
            sortBy: lastSortBy,
            isLoadMore: true,
            categoryTag: lastCategoryTag,
            categoryTags: lastCategoryTags,
            customFacets: lastCustomFacets
        )
    }

    func getProjectDetail(slugOrId: String) async {
        detailGeneration += 1
        let generation = detailGeneration
        isLoadingDetail = true
        do {
            let detail = try await fetchProject(slugOrId: slugOrId)
            if generation == detailGeneration { projectDetail = detail }
        } catch {
            logger.error("Project detail failed for \(slugOrId): \(error.localizedDescription)")
        }
        if generation == detailGeneration { isLoadingDetail = false }
    }

    /// Nil when the project does not exist.
    nonisolated func fetchProject(slugOrId: String) async throws -> ModrinthProjectDetail? {
        guard let encoded = slugOrId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(Self.baseURL)/project/\(encoded)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, http) = try await ModHTTP.data(for: request)
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw ModInstallError.badStatus(http.statusCode) }
        return try JSONDecoder().decode(ModrinthProjectDetail.self, from: data)
    }

    nonisolated func fetchProjects(ids: [String]) async throws -> [ModrinthProjectDetail] {
        let unique = Array(Set(ids)).sorted()
        guard !unique.isEmpty else { return [] }
        var result: [ModrinthProjectDetail] = []
        for start in stride(from: 0, to: unique.count, by: 80) {
            let chunk = Array(unique[start..<min(start + 80, unique.count)])
            let idsData = try JSONEncoder().encode(chunk)
            guard var components = URLComponents(string: "\(Self.baseURL)/projects") else { throw URLError(.badURL) }
            components.queryItems = [URLQueryItem(name: "ids", value: String(data: idsData, encoding: .utf8) ?? "[]")]
            guard let url = components.url else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
            result += try await ModHTTP.json([ModrinthProjectDetail].self, for: request)
        }
        return result
    }

    /// Fills `projectVersions`. The latest request wins.
    func getVersions(projectId: String, target: ModTarget) async {
        versionsGeneration += 1
        let generation = versionsGeneration
        isLoadingVersions = true
        error = nil
        projectVersions = []
        projectVersionsProjectId = nil

        do {
            let versions = try await compatibleVersions(projectId: projectId, target: target)
            guard generation == versionsGeneration else { return }
            projectVersions = versions
            projectVersionsProjectId = projectId
        } catch {
            guard generation == versionsGeneration else { return }
            logger.error("Versions failed for \(projectId): \(error.localizedDescription)")
            self.error = "Failed to load versions"
            projectVersionsProjectId = projectId
        }
        isLoadingVersions = false
    }

    /// Best version first. If its pinned dependencies don't fit `target`, the first version whose pins do goes on top,
    /// see `ModCompatibility.orderedForSelection`.
    nonisolated func compatibleVersions(projectId: String, target: ModTarget) async throws -> [ModrinthVersion] {
        let candidates = try await fetchVersions(projectId: projectId, target: target)
        guard candidates.count > 1 else { return candidates }
        let pinIds = ModCompatibility.pinnedRequiredVersionIds(of: Array(candidates.prefix(8)))
        var pinned: [String: ModrinthVersion] = [:]
        if !pinIds.isEmpty {
            do {
                for version in try await fetchVersions(ids: pinIds) { pinned[version.id] = version }
            } catch {
                logger.error("Pinned dependency lookup failed for \(projectId): \(error.localizedDescription)")
            }
        }
        return ModCompatibility.orderedForSelection(candidates, target: target, pinnedVersions: pinned)
    }

    /// Best version first, without the pin check. The API filters by version and loader already, but every
    /// answer is checked again here.
    nonisolated func fetchVersions(projectId: String, target: ModTarget) async throws -> [ModrinthVersion] {
        guard let encoded = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              var components = URLComponents(string: "\(Self.baseURL)/project/\(encoded)/version") else {
            throw URLError(.badURL)
        }
        var queryItems: [URLQueryItem] = []
        let gameVersions = try JSONSerialization.data(withJSONObject: [target.gameVersion])
        queryItems.append(URLQueryItem(name: "game_versions", value: String(data: gameVersions, encoding: .utf8)))
        if let loaders = ModCompatibility.modrinthLoaderQuery(for: target) {
            let data = try JSONSerialization.data(withJSONObject: loaders)
            queryItems.append(URLQueryItem(name: "loaders", value: String(data: data, encoding: .utf8)))
        }
        components.queryItems = queryItems
        guard let url = components.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, http) = try await ModHTTP.data(for: request)
        if http.statusCode == 404 { return [] }
        guard http.statusCode == 200 else { throw ModInstallError.badStatus(http.statusCode) }
        let versions = try JSONDecoder().decode([ModrinthVersion].self, from: data)
        return ModCompatibility.rankedModrinthVersions(versions, target: target)
    }

    /// GET /v2/versions?ids=[...]
    nonisolated func fetchVersions(ids: [String]) async throws -> [ModrinthVersion] {
        let unique = Array(Set(ids)).sorted()
        guard !unique.isEmpty else { return [] }
        var result: [ModrinthVersion] = []
        for start in stride(from: 0, to: unique.count, by: 80) {
            let chunk = Array(unique[start..<min(start + 80, unique.count)])
            let idsData = try JSONEncoder().encode(chunk)
            guard var components = URLComponents(string: "\(Self.baseURL)/versions") else { throw URLError(.badURL) }
            components.queryItems = [URLQueryItem(name: "ids", value: String(data: idsData, encoding: .utf8) ?? "[]")]
            guard let url = components.url else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
            result += try await ModHTTP.json([ModrinthVersion].self, for: request)
        }
        return result
    }

    /// A one-off search that leaves `searchResults` and the paging state alone.
    nonisolated func searchMods(query: String, target: ModTarget, limit: Int = 5) async throws -> [ModrinthProject] {
        let facets = await Self.searchFacets(projectType: .mod, gameVersion: target.gameVersion, loader: target.loader, categoryTag: nil, categoryTags: nil)
        let facetsJSON = try JSONSerialization.data(withJSONObject: facets)
        guard var components = URLComponents(string: "\(Self.baseURL)/search") else { throw URLError(.badURL) }
        components.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "facets", value: String(data: facetsJSON, encoding: .utf8) ?? "[]"),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "index", value: ModrinthSortIndex.relevance.rawValue)
        ]
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        return try await ModHTTP.json(ModrinthSearchResult.self, for: request).hits
    }

    // MARK: - Files

    /// POST /v2/version_files. Takes sha1 hashes and returns the versions by hash. Files Modrinth does not know
    /// are missing from the result.
    nonisolated func identifyByHashes(_ hashes: [String]) async throws -> [String: ModrinthVersion] {
        let unique = Array(Set(hashes.filter { !$0.isEmpty }))
        guard !unique.isEmpty, let url = URL(string: "\(Self.baseURL)/version_files") else { return [:] }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["hashes": unique, "algorithm": "sha1"] as [String: Any])
        return try await ModHTTP.json([String: ModrinthVersion].self, for: request)
    }

    /// Checks the file against its sha512 or sha1 and never leaves a partial one behind.
    nonisolated func downloadMod(file: ModrinthFile, to directory: URL) async throws -> URL {
        guard let url = URL(string: file.url) else { throw ModrinthError.invalidURL }
        return try await ModFileInstaller.install(from: url, fileName: file.filename, into: directory, expected: file.expected)
    }
}

enum ModrinthProjectType: String, CaseIterable, Identifiable {
    case mod
    case modpack
    case resourcepack
    case shader
    case datapack
    case server = "minecraft_java_server"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mod: return "Mods"
        case .modpack: return "Modpacks"
        case .resourcepack: return "Resource Packs"
        case .shader: return "Shaders"
        case .datapack: return "Data Packs"
        case .server: return "Servers"
        }
    }

    var icon: String {
        switch self {
        case .mod: return "puzzlepiece.fill"
        case .modpack: return "shippingbox.fill"
        case .resourcepack: return "paintbrush.fill"
        case .shader: return "sparkles"
        case .datapack: return "cpu"
        case .server: return "server.rack"
        }
    }
}

enum ModrinthError: LocalizedError {
    case invalidURL
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid download URL"
        case .downloadFailed(let name): return "Failed to download \(name)"
        }
    }
}
