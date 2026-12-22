import Foundation

/// A destination is an authorized upload target, scoped to one OAuth account.
public struct OAuthDropDestination: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let endpoint: String
    public let maxBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case id, name, endpoint
        case maxBytes = "max_bytes"
    }

    public init(id: String, name: String, endpoint: String, maxBytes: Int64? = nil) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.maxBytes = maxBytes
    }

    static func inbox(_ endpoint: String, maxBytes: Int64? = nil) -> Self {
        Self(id: "inbox", name: "Inbox", endpoint: endpoint, maxBytes: maxBytes)
    }
}

public struct OSAccountSnapshot: Codable, Equatable, Sendable {
    public let userName: String
    public let userEmail: String
    public let workspaceName: String
    public let userID: String?
    public let workspaceID: String?
    public let destinations: [OAuthDropDestination]
    public let defaultDestinationID: String

    public var dropsEndpoint: String {
        destinations.first { $0.id == defaultDestinationID }?.endpoint ?? ""
    }

    public init(
        userName: String, userEmail: String, workspaceName: String,
        dropsEndpoint: String, userID: String? = nil, workspaceID: String? = nil
    ) {
        self.init(
            userName: userName, userEmail: userEmail, workspaceName: workspaceName,
            destinations: [.inbox(dropsEndpoint)], defaultDestinationID: "inbox",
            userID: userID, workspaceID: workspaceID
        )
    }

    public init(
        userName: String, userEmail: String, workspaceName: String,
        destinations: [OAuthDropDestination], defaultDestinationID: String,
        userID: String? = nil, workspaceID: String? = nil
    ) {
        self.userName = userName
        self.userEmail = userEmail
        self.workspaceName = workspaceName
        self.destinations = destinations
        self.defaultDestinationID = defaultDestinationID
        self.userID = userID
        self.workspaceID = workspaceID
    }

    /// A legacy Inbox grant remains Inbox-only even if a newer server
    /// accidentally includes extra destinations in a refresh response.
    func authorized(for scope: OAuthDropScope) throws -> OSAccountSnapshot {
        guard scope == .inbox else { return self }
        guard let inbox = destinations.first(where: { $0.id == "inbox" }) else {
            throw OAuthClientError.missingDropPermission
        }
        return OSAccountSnapshot(
            userName: userName, userEmail: userEmail, workspaceName: workspaceName,
            destinations: [inbox], defaultDestinationID: inbox.id, userID: userID, workspaceID: workspaceID
        )
    }

    func isValid(for base: URL) -> Bool {
        var ids = Set<String>()
        var endpoints = Set<String>()
        var names = Set<String>()
        guard (1...32).contains(destinations.count) else { return false }
        for destination in destinations {
            let id = destination.id
            guard (1...64).contains(id.utf8.count),
                  id.utf8.allSatisfy({ byte in
                      (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95].contains(byte)
                  }), ids.insert(id).inserted,
                  DropDestination.validName(destination.name), names.insert(destination.name.lowercased()).inserted,
                  destination.maxBytes.map({ $0 > 0 }) ?? true,
                  destination.endpoint.utf8.count <= 2048,
                  let url = OAuthClient.validateSameOriginEndpoint(destination.endpoint, baseURL: base),
                  url.absoluteString == destination.endpoint,
                  url.query == nil,
                  endpoints.insert(url.standardized.path.isEmpty ? "/" : url.standardized.path).inserted else { return false }
        }
        return ids.contains(defaultDestinationID)
    }
}

extension OAuthClient {
    private struct Profile: Decodable {
        struct Identifier: Decodable {
            let value: String?
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let number = try? container.decode(Int64.self) { value = String(number) }
                else if let string = try? container.decode(String.self), !string.isEmpty { value = string }
                else { value = nil }
            }
        }
        struct User: Decodable {
            let id: Identifier?
            let name: String?
            let email: String?
        }
        struct Workspace: Decodable {
            let id: Identifier?
            let name: String?
        }
        struct Drops: Decodable {
            let endpoint: String?
            let maxBytes: Int64?
            let destinations: [OAuthDropDestination]?
            let defaultID: String?

            enum CodingKeys: String, CodingKey {
                case endpoint, destinations
                case maxBytes = "max_bytes"
                case defaultID = "default_destination_id"
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                endpoint = try fields.decodeIfPresent(String.self, forKey: .endpoint)
                maxBytes = try fields.decodeIfPresent(Int64.self, forKey: .maxBytes)
                defaultID = try fields.decodeIfPresent(String.self, forKey: .defaultID)
                // An explicit null or malformed list must never fall back to Inbox.
                destinations = fields.contains(.destinations)
                    ? try fields.decode([OAuthDropDestination].self, forKey: .destinations)
                    : nil
            }
        }
        let user: User?
        let workspace: Workspace?
        let drops: Drops?
    }

    static func decodeAccount(_ data: Data, baseURL: URL) throws -> OSAccountSnapshot {
        let profile: Profile
        do {
            profile = try JSONDecoder().decode(Profile.self, from: data)
        } catch {
            // An HTML error page or truncated response says nothing about grants.
            guard (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil else {
                throw OAuthClientError.accountFetchFailed("Invalid JSON from /api/me. Try again.")
            }
            throw OAuthClientError.invalidDestinations
        }
        guard let drops = profile.drops else { throw OAuthClientError.missingDropPermission }
        let destinations: [OAuthDropDestination]
        if let list = drops.destinations {
            destinations = list
        } else if let endpoint = drops.endpoint {
            destinations = [.inbox(endpoint, maxBytes: drops.maxBytes)]
        } else {
            throw OAuthClientError.missingDropPermission
        }
        guard let first = destinations.first else { throw OAuthClientError.missingDropPermission }
        let snapshot = OSAccountSnapshot(
            userName: profile.user?.name ?? "", userEmail: profile.user?.email ?? "",
            workspaceName: profile.workspace?.name ?? (baseURL.host ?? "Laravel OS"),
            destinations: destinations, defaultDestinationID: drops.defaultID ?? first.id,
            userID: profile.user?.id?.value, workspaceID: profile.workspace?.id?.value
        )
        guard snapshot.isValid(for: baseURL),
              drops.endpoint == nil || destinations.contains(where: { $0.id == "inbox" && $0.endpoint == drops.endpoint }) else {
            throw OAuthClientError.invalidDestinations
        }
        return snapshot
    }
}
