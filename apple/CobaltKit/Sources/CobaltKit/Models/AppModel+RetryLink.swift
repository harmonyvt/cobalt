import Foundation

/// Outcome of re-downloading a media item's original source URL and safely replacing the old copy.
public struct RetryLinkResult: Sendable, Equatable {
    public var newPostID: String
    public var replacedOld: Bool
    public var session: StudioSession

    public init(newPostID: String, replacedOld: Bool, session: StudioSession) {
        self.newPostID = newPostID
        self.replacedOld = replacedOld
        self.session = session
    }
}

extension AppModel {
    /// Original HTTP(S) link that can be re-downloaded through the server's studio pipeline.
    public func retryableLink(for item: MediaItem) -> URL? {
        guard capabilities.studio else { return nil }
        guard let url = item.link ?? item.post?.link else { return nil }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        guard let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Re-downloads `item`'s original source URL and safely replaces the existing copy only after the
    /// replacement is confirmed `.ready` and present in `library`.
    ///
    /// Safety guarantees:
    /// - On any create, polling, timeout, or cancellation error, the existing item is left completely untouched.
    /// - Preserves `customTitle`, public visibility, hidden status, loaded `ShareSet` membership, and offline keep.
    /// - Only deletes the old item once `newPost` is verified in `library` and `newPost.id != item.post?.id`.
    @discardableResult
    public func retryAndReplaceLink(
        _ item: MediaItem,
        engine: String? = nil,
        onStep: (@MainActor (SaveStep?) -> Void)? = nil
    ) async throws -> RetryLinkResult {
        guard capabilities.studio else { throw PipelineFailure.unsupported }
        guard let link = retryableLink(for: item) else { throw PipelineFailure.noLink }

        // Snapshot metadata from the existing item before touching anything.
        let oldPost = item.post
        let oldPostID = oldPost?.id
        let oldFileIDs = Set(oldPost?.files.map(\.id) ?? [])
        let wasHidden = isHiddenPost(item)
        let wasPublic = !wasHidden && (
            oldPost?.visibility == .public
            || oldPost?.files.contains(where: \.isPublic) == true
            || item.face.isPublic
        )
        let customTitle = item.customTitle.flatMap { $0.isEmpty ? nil : $0 }
        let wasKeptOffline = item.local?.renditions.contains(where: { $0.keep || $0.isOffline }) == true

        var options = StudioCreateOptions(
            makePublic: wasPublic ? true : nil,
            queue: true,
            title: customTitle
        )
        if let engine, !engine.isEmpty {
            options.engine = engine
        }

        // 1. Create the replacement studio session FIRST.
        let client = ctx.client
        let created: StudioCreated
        do {
            created = try await client.createStudio(url: link, options: options)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw retryFailure(from: error)
        }
        onStep?(created.queued ? .queued : .fetching)

        // 2. Poll until `.ready`, retrying transient errors (up to 5 times) with PollPacer.
        let timeoutSeconds = max(600, ctx.capabilities.limits.lineWait)
        let deadline = ctx.clock.now().addingTimeInterval(timeoutSeconds)
        var pacer = PollPacer()
        let readySession: StudioSession
        while true {
            try Task.checkCancellation()
            if ctx.clock.now() >= deadline {
                throw PipelineFailure.server(code: "error.studio.save_lost")
            }
            try await pacer.beforePoll(clock: ctx.clock)
            let session: StudioSession
            do {
                session = try await retryTransient {
                    try await client.session(created.id, wait: 25)
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw retryFailure(from: error)
            }
            pacer.observe(session, clock: ctx.clock)
            switch session.status {
            case .ready:
                readySession = session
            case .error:
                throw mapFailure(
                    code: session.errorCode ?? "error.studio.unknown",
                    during: .saving,
                    limits: ctx.capabilities.limits
                )
            case .saving:
                onStep?(session.step)
                continue
            }
            break
        }

        // 3. Confirm the replacement post is present in `library` before modifying or deleting anything.
        let newPost = await locateReplacementPost(createdID: created.id, session: readySession)
        guard let newPost else {
            return RetryLinkResult(newPostID: created.id, replacedOld: false, session: readySession)
        }

        // 4. Preserve loaded ShareSet references (best-effort, non-fatal).
        if !oldFileIDs.isEmpty, !wasHidden {
            let newMedia = mediaItem(for: newPost)
            let primaryPublicFileID = ShareSetRule.fileID(for: newMedia)
                ?? newPost.files.first(where: \.isPublic)?.id
                ?? readySession.itemID
                ?? newPost.files.first?.id
            let primaryAnyFileID = ShareSetRule.privateFileID(for: newMedia)
                ?? readySession.itemID
                ?? newPost.files.first?.id

            for shareSet in shareSets.sets {
                let currentIDs = shareSet.items.map(\.id)
                guard currentIDs.contains(where: { oldFileIDs.contains($0) }) else { continue }
                guard let replacementID = shareSet.isPrivate ? primaryAnyFileID : primaryPublicFileID else { continue }
                var updatedIDs: [String] = []
                var insertedReplacement = false
                for fileID in currentIDs {
                    if oldFileIDs.contains(fileID) {
                        if !insertedReplacement && !updatedIDs.contains(replacementID) {
                            updatedIDs.append(replacementID)
                            insertedReplacement = true
                        }
                    } else if !updatedIDs.contains(fileID) {
                        updatedIDs.append(fileID)
                    }
                }
                if updatedIDs != currentIDs, updatedIDs.count >= ShareSetRule.minimum {
                    _ = try? await shareSets.update(shareSet.id, items: updatedIDs, title: .keep, expect: currentIDs)
                }
            }
        }

        // 5. Preserve hidden status on the replacement post.
        if wasHidden, !newPost.hidden {
            await library.setStatus(.hidden, posts: [newPost])
        }

        // 6. Safely delete the old post / local media only now that `newPost` is confirmed and distinct.
        var replacedOld = false
        if let oldPostID {
            if newPost.id != oldPostID, let outcome = try? await deleteEverything(item) {
                replacedOld = (outcome == .done)
            }
        } else if let local = item.local {
            replacedOld = await store.removeMedia(local.id)
        }

        // 7. Keep the replacement offline when the old item was kept locally or keep-on-device is enabled.
        if wasKeptOffline || settings.keepVideosOnDevice {
            let currentPost = library.post(id: newPost.id) ?? library.hiddenPost(id: newPost.id) ?? newPost
            let replacementItem = mediaItem(for: currentPost)
            #if os(macOS)
            if savePull.status.available && settings.keepVideosOnDevice {
                await savePull.check()
            } else if store.canKeep {
                keepOffline(replacementItem)
            }
            #else
            if store.canKeep {
                keepOffline(replacementItem)
            }
            #endif
        }

        return RetryLinkResult(newPostID: newPost.id, replacedOld: replacedOld, session: readySession)
    }

    // MARK: - Helpers

    private func locateReplacementPost(createdID: String, session: StudioSession) async -> LibraryPost? {
        func match(in posts: [LibraryPost]) -> LibraryPost? {
            posts.first { post in
                post.session?.id == createdID
                    || post.id == createdID
                    || (session.itemID != nil && post.files.contains { $0.id == session.itemID })
            }
        }

        await library.refresh()
        if let found = match(in: library.posts) ?? match(in: library.hiddenPosts) {
            return found
        }

        if await library.locate(postID: createdID),
           let found = match(in: library.posts) ?? match(in: library.hiddenPosts) {
            return found
        }

        if let itemID = session.itemID,
           await library.locate(postID: itemID),
           let found = match(in: library.posts) ?? match(in: library.hiddenPosts) {
            return found
        }

        return nil
    }

    private func retryTransient<T: Sendable>(_ op: @Sendable () async throws -> T) async throws -> T {
        var attempts = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await op()
            } catch let error as CobaltError {
                if Pipeline.isTransient(error), attempts < 5 {
                    attempts += 1
                    try await ctx.clock.sleep(seconds: 1)
                    continue
                }
                throw error
            }
        }
    }

    private func retryFailure(from error: Error) -> Error {
        if let mapped = pipelineFailure(from: error, during: .saving, limits: ctx.capabilities.limits) {
            if mapped == .keyInvalid { markKeyInvalid() }
            return mapped
        }
        return CancellationError()
    }
}
