import SwiftUI

struct SeeAllCard: View {
    var title: LocalizedStringKey = "See All"
    var radius: CGFloat = 12

    var body: some View {
        VStack {
            Image(systemName: "arrow.right.circle")
                .font(.largeTitle)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background.secondary, in: .rect(cornerRadius: radius))
    }
}

/// A short preview of a larger collection. Only the final card opens the grid.
struct ShelfPreview<Item: Identifiable, Route: Hashable, Card: View>: View {
    let items: [Item]
    let destination: Route
    let label: LocalizedStringKey
    let size: CGSize
    let radius: CGFloat
    var hasMore = false
    @ViewBuilder var card: (Item) -> Card

    var body: some View {
        let limit = 6
        HorizontalShelf(spacing: 12) {
            ForEach(items.prefix(limit)) { item in
                card(item).frame(width: size.width)
            }
            if items.count > limit || hasMore {
                NavigationLink(value: destination) {
                    SeeAllCard(title: "See More", radius: radius)
                        .frame(width: size.width, height: size.height)
                }
                .adaptiveCardButtonStyle()
                .accessibilityLabel(label)
            }
        }
    }
}
