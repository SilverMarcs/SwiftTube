import SwiftUI

struct SectionContainer<Content: View, Header: View>: View {
    @ViewBuilder var content: () -> Content
    @ViewBuilder var header: () -> Header

    var body: some View {
        #if os(tvOS)
        Section {
            content()
        } header: {
            header()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
        #else
        VStack(alignment: .leading) {
            header()
                .font(.title3.bold())
                .scenePadding(.horizontal)
            content()
        }
        #endif
    }
}

struct ShelfTitle<Destination: Hashable>: View {
    let title: String
    let destination: Destination?

    var body: some View {
        #if os(tvOS)
        Text(title)
        #else
        if let destination {
            NavigationLink(value: destination) {
                HStack {
                    Text(title)
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        } else {
            Text(title)
        }
        #endif
    }
}
