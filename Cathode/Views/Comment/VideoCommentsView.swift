import SwiftUI

struct VideoCommentsView: View {
    let video: Video

    @State private var hasLoaded = false
    @State private var comments: [Comment] = []
    @State private var commentsVideoID: String?
    @State private var nextPageToken: String?
    @State private var isLoadingMore = false
    @State private var loadError: String?

    var body: some View {
        Section("Comments") {
            if let loadError {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Couldn't load comments")
                        .font(.headline)
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Try Again") { Task { await loadComments() } }
                }
            } else if hasLoaded {
                ForEach(comments) { comment in
                    CommentRowView(comment: comment)
                        .onAppear {
                            if comment.id == comments.last?.id { Task { await loadMore() } }
                        }
                }
                if nextPageToken != nil {
                    UniversalProgressView()
                }
            } else {
                UniversalProgressView()
            }
        }
        .task(id: video.id) {
            if commentsVideoID != video.id {
                comments = []
                commentsVideoID = video.id
            }
            guard comments.isEmpty else { return }
            await loadComments()
        }
    }

    private func loadComments() async {
        hasLoaded = false
        loadError = nil
        nextPageToken = nil
        do {
            let page = try await InnerTubeAPI.shared.fetchComments(videoId: video.id)
            guard !Task.isCancelled else { return }
            comments = page.comments
            nextPageToken = page.nextPageToken
            hasLoaded = true
        } catch is CancellationError {
            // View was removed before fetch finished — leave state alone.
        } catch let urlError as URLError where urlError.code == .cancelled {
            // URLSession cancellation from SwiftUI tearing down the task.
        } catch {
            print("Error in VideoCommentsView: \(error.localizedDescription)")
            loadError = error.localizedDescription
            hasLoaded = true
        }
    }

    private func loadMore() async {
        guard let token = nextPageToken, !isLoadingMore, let videoID = commentsVideoID else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await InnerTubeAPI.shared.fetchMoreComments(continuationToken: token)
            // The video can change while this page loads; its comments belong to the old one.
            guard commentsVideoID == videoID else { return }
            comments.append(contentsOf: page.comments)
            nextPageToken = page.nextPageToken
        } catch is CancellationError {
        } catch let urlError as URLError where urlError.code == .cancelled {
        } catch {
            print("VideoCommentsView loadMore: \(error.localizedDescription)")
        }
    }
}
