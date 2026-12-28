import SwiftUI
import SwiftMediaViewer

/// Reads the current video from `VideoManager`: AVKit keeps this tab's hosting
/// controller across video switches, so a captured video would go stale.
struct PlayerCommentsTab: View {
    @Environment(VideoManager.self) private var videoManager
    @State private var hasLoaded = false
    @State private var topComments: [Comment] = []
    @State private var presentedComment: Comment?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 35) {
                ForEach(topComments) { comment in
                    Button {
                        presentedComment = comment
                    } label: {
                        CommentCardContent(comment: comment)
                    }
                    .buttonStyle(.card)
                }
            }
        }
        .scrollClipDisabled()
        .overlay {
            if !hasLoaded {
                UniversalProgressView()
            } else if topComments.isEmpty {
                Text("No comments available.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(item: $presentedComment) { comment in
            CommentDetailSheet(comment: comment)
        }
        .task(id: videoManager.currentVideo?.id) {
            topComments = []
            presentedComment = nil
            hasLoaded = false
            guard let videoID = videoManager.currentVideo?.id else { return }
            do {
                let page = try await InnerTubeAPI.shared.fetchComments(videoId: videoID)
                guard !Task.isCancelled else { return }
                topComments = Array(page.comments.prefix(25))
            } catch {
                guard !Task.isCancelled else { return }
                print("PlayerCommentsTab: \(error.localizedDescription)")
            }
            hasLoaded = true
        }
    }
}

private struct CommentCardContent: View {
    let comment: Comment

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                CachedAsyncImage(url: comment.authorAvatarURL, targetSize: 60)
                    .frame(width: 44, height: 44)
                    .clipShape(.circle)

                Text(comment.author)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            }

            Text(comment.text)
                .font(.subheadline)
                .lineLimit(5)
                .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 480, height: 240, alignment: .top)
    }
}

private struct CommentDetailSheet: View {
    let comment: Comment

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 14) {
                    CachedAsyncImage(url: comment.authorAvatarURL, targetSize: 100)
                        .frame(width: 50, height: 50)
                        .clipShape(.circle)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(comment.author)
                            .font(.headline)
                        Text(comment.shortPublishedTime)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !comment.likeCount.isEmpty, comment.likeCount != "0" {
                        Label(comment.likeCount, systemImage: "heart")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(comment.text)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(30)
        }
        .frame(width: 900, height: 600)
    }
}
