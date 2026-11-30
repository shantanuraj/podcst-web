import Foundation
import Observation

@MainActor
protocol SessionAuthority: AnyObject {
    func authenticated(_ accountID: String) async throws -> Bool
}

struct SignInNotice: Equatable {
    let email: String
    let title = "Sign in again"
    var detail: String { "\(email) was signed out. Downloads and changes stay on this device." }
}

@MainActor
@Observable
public final class SessionStore: SessionAuthority {
    public private(set) var user: User?
    public private(set) var isLoading = true
    public private(set) var error: String?

    @ObservationIgnored var prepareAccountChange: ((String?) async throws -> Void)?
    @ObservationIgnored var suspendAccountWork: (() -> Void)?
    @ObservationIgnored var resumeAccountWork: ((String?) -> Void)?
    var deletionBlocked: ((String) -> Bool)?
    var accountWorkAllowed: Bool { !isLoading && (user.map { deletionBlocked?($0.id) != true } ?? true) }
    var signInRequired: Bool { user != nil && !api.hasSession }
    var verifiedAccountID: String? { api.hasSession ? confirmedAccountID : nil }
    var signInPrompt: SignInNotice? { signInRequired ? user.map { SignInNotice(email: $0.email) } : nil }
    var signInNotice: SignInNotice? {
        guard let user, !api.updateRequired, deletionBlocked?(user.id) != true else { return nil }
        return signInPrompt
    }
    private var confirmedAccountID: String?
    private var changingSession = false
    private var restoration: (id: UUID, task: Task<Void, Never>)?
    private let storageURL: URL
    private let api: APIClient

    public init(api: APIClient, storageURL: URL? = nil) {
        self.api = api
        self.storageURL = storageURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Podcst/session.json")
        if let data = try? Data(contentsOf: self.storageURL), let cached = try? JSONDecoder().decode(User.self, from: data) {
            user = cached
            api.restoreAccount(cached.id)
        }
    }

    func authenticated(_ accountID: String) async throws -> Bool {
        guard !changingSession, accountWorkAllowed else { throw CancellationError() }
        guard user?.id == accountID else { throw DurableStateFailure.suspended }
        guard api.hasSession else { return false }
        if confirmedAccountID == accountID { return true }
        let confirmed = try await api.sessionUser()
        guard !changingSession, accountWorkAllowed, user?.id == accountID else { throw CancellationError() }
        guard let confirmed else { return false }
        guard confirmed.id == accountID else { throw DurableStateFailure.suspended }
        confirmedAccountID = accountID
        return true
    }

    private func updateUser(_ value: User?) async throws {
        if user?.id != value?.id {
            try? FileManager.default.removeItem(at: storageURL)
            if let value { api.restoreAccount(value.id) }
            try await prepareAccountChange?(value?.id)
        }
        user = value
        confirmedAccountID = value?.id
        api.restoreAccount(value?.id)
        if let value, let data = try? JSONEncoder().encode(value) {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: storageURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var file = storageURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
        } else {
            try? FileManager.default.removeItem(at: storageURL)
        }
    }

    public func restore() async {
        guard !changingSession else { return }
        if let restoration { await restoration.task.value; return }
        guard !signInRequired else {
            isLoading = false
            resumeWork()
            return
        }
        let id = UUID()
        isLoading = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.restoration?.id == id { self.restoration = nil }
                if !self.changingSession { self.isLoading = false; self.resumeWork() }
            }
            do {
                let value = try await self.api.sessionUser()
                try Task.checkCancellation()
                if let value { try await self.updateUser(value) }
                self.error = nil
            } catch let failure {
                guard !Task.isCancelled else { return }
                self.error = failure.unauthenticated ? nil : failure.localizedDescription
            }
        }
        restoration = (id, task)
        await task.value
    }

    private func cancelRestoration() async {
        guard let restoration else { return }
        restoration.task.cancel()
        api.beginAuthentication()
        await restoration.task.value
        self.restoration = nil
    }

    private func resumeWork() {
        if let account = user?.id, deletionBlocked?(account) == true { suspendAccountWork?(); return }
        resumeAccountWork?(user?.id)
    }

    func serializeDeletion(_ operation: () async throws -> Void) async throws {
        guard !changingSession else { throw CancellationError() }
        changingSession = true
        defer { changingSession = false }
        await cancelRestoration()
        try await operation()
    }

    func resumeAfterDeletionCancellation(account: String) {
        if user?.id == account { resumeWork() }
    }

    func forgetDeletedAccount(_ account: String) async throws {
        guard user?.id == account else { return }
        try api.eraseCredentials(account: account)
        if FileManager.default.fileExists(atPath: storageURL.path) { try FileManager.default.removeItem(at: storageURL) }
        try await updateUser(nil)
        resumeWork()
    }

    public func sendCode(email: String) async {
        do {
            try await api.sendCode(email: email)
            error = nil
        } catch let failure {
            error = failure.localizedDescription
        }
    }

    public func signIn(email: String, code: String) async {
        await signIn { try await self.api.signIn(email: email, code: code) }
    }

    public func signInWithPasskey(email: String? = nil) async {
        await signIn { try await self.api.signInWithPasskey(email: email) }
    }

    private func signIn(_ authenticate: () async throws -> User) async {
        guard !changingSession else { return }
        suspendAccountWork?()
        changingSession = true
        isLoading = true
        defer { changingSession = false; isLoading = false; resumeWork() }
        await cancelRestoration()
        confirmedAccountID = nil
        do {
            try await updateUser(authenticate())
            error = nil
        } catch let failure {
            error = failure.localizedDescription
        }
    }

    public func registerPasskey() async {
        do {
            try await api.registerPasskey()
            if let value = try await api.sessionUser() { try await updateUser(value) }
            error = nil
        } catch let failure {
            error = failure.localizedDescription
        }
    }

    public func signOut() async {
        guard !changingSession else { return }
        suspendAccountWork?()
        changingSession = true
        isLoading = true
        defer { changingSession = false; isLoading = false; resumeWork() }
        await cancelRestoration()
        do {
            try await updateUser(nil)
            await api.signOut()
            error = nil
        } catch let failure {
            error = failure.localizedDescription
        }
    }
}
