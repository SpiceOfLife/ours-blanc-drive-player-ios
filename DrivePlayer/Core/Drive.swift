import Foundation

struct DriveFile: Decodable {
    let id: String
    let name: String
    let mimeType: String?
    let size: String?
    let parents: [String]?
    let modifiedTime: String?
}

/// Thin Google Drive v3 client.
enum Drive {
    static let folderMime = "application/vnd.google-apps.folder"

    static func mediaURL(_ id: String) -> URL {
        URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?alt=media")!
    }

    /// Lists every file matching `q`, page by page.
    static func listAll(q: String, fields: String, page: ([DriveFile]) async -> Void) async throws {
        var token: String?
        repeat {
            var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            var items: [URLQueryItem] = [
                .init(name: "q", value: q), .init(name: "pageSize", value: "1000"),
                .init(name: "fields", value: "nextPageToken,files(\(fields))"),
                .init(name: "spaces", value: "drive"),
                .init(name: "includeItemsFromAllDrives", value: "true"),
                .init(name: "supportsAllDrives", value: "true"),
            ]
            if let token { items.append(.init(name: "pageToken", value: token)) }
            c.queryItems = items
            let data = try await get(c.url!)
            struct Page: Decodable { let nextPageToken: String?; let files: [DriveFile] }
            let p = try JSONDecoder().decode(Page.self, from: data)
            await page(p.files)
            token = p.nextPageToken
        } while token != nil
    }

    /// Direct sub-folders of `parent` ("root" = My Drive), sorted by name.
    static func childFolders(_ parent: String) async throws -> [DriveFile] {
        var out: [DriveFile] = []
        try await listAll(q: "'\(parent)' in parents and mimeType = '\(folderMime)' and trashed = false", fields: "id,name,parents") { out += $0 }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Bytes `from...to` (inclusive) of a file.
    static func range(_ id: String, from: Int, to: Int) async throws -> Data {
        try await get(mediaURL(id), headers: ["Range": "bytes=\(from)-\(to)"])
    }

    static func get(_ url: URL, headers: [String: String] = [:], retry: Bool = true) async throws -> Data {
        var r = URLRequest(url: url)
        r.setValue("Bearer \(try await Auth.shared.token())", forHTTPHeaderField: "Authorization")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 && retry {
            await Auth.shared.invalidate()
            return try await get(url, headers: headers, retry: false)
        }
        if code == 429 || code >= 500, retry {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return try await get(url, headers: headers, retry: false)
        }
        guard (200..<300).contains(code) else {
            throw NSError(domain: "Drive", code: code, userInfo: [NSLocalizedDescriptionKey: "Drive error \(code)"])
        }
        return data
    }
}
