import StoreKit
import SwiftUI

@MainActor
enum TipStore {
    private static let bundleID = Bundle.main.bundleIdentifier ?? ""
    static let small = bundleID + ".smalltip"
    static let generous = bundleID + ".generoustip"
    static let ids = [small, generous]
    static let tippedKey = "hasLeftTip"

    private static let shownKey = "hasSeenTipSheet"

    static var canPrompt: Bool {
        !UserDefaults.standard.bool(forKey: shownKey) && !UserDefaults.standard.bool(forKey: tippedKey)
    }

    static func markShown() {
        UserDefaults.standard.set(true, forKey: shownKey)
    }

    static func products() async -> [Product] {
        let available = (try? await Product.products(for: ids)) ?? []
        return ids.compactMap { id in available.first { $0.id == id && $0.type == .consumable } }
    }

    // Pending purchases can be approved while the app is closed.
    private static let listener = Task {
        for await result in StoreKit.Transaction.updates {
            await finish(result)
        }
    }

    static func start() {
        _ = listener
    }

    @discardableResult
    static func finish(_ result: VerificationResult<StoreKit.Transaction>) async -> Bool {
        guard case .verified(let transaction) = result,
              ids.contains(transaction.productID) else { return false }
        if transaction.revocationDate == nil {
            UserDefaults.standard.set(true, forKey: tippedKey)
        }
        await transaction.finish()
        return transaction.revocationDate == nil
    }
}

struct SupportButton: View {
    let appName: String
    @State private var showingSupport = false

    var body: some View {
        Button { showingSupport = true } label: {
            Label {
                Text("Support \(appName)")
            } icon: {
                Image(systemName: "heart").foregroundStyle(.pink)
            }
        }
        .sheet(isPresented: $showingSupport) {
            SupportView(appName: appName)
        }
    }
}

extension View {
    func tipPrompt(appName: String, isPresented: Binding<Bool>) -> some View {
        modifier(TipPrompt(appName: appName, requested: isPresented))
    }
}

private struct TipPrompt: ViewModifier {
    let appName: String
    @Binding var requested: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var offer: Offer?

    private struct Offer: Identifiable {
        let id = UUID()
        let products: [Product]
    }

    func body(content: Content) -> some View {
        content
            .task(id: requested) {
                guard requested else { return }
                guard TipStore.canPrompt, scenePhase == .active else {
                    requested = false
                    return
                }
                // Keep the prompt eligible offline and while products are awaiting review.
                let products = await TipStore.products()
                guard !Task.isCancelled, requested else { return }
                guard !products.isEmpty, TipStore.canPrompt, scenePhase == .active else {
                    requested = false
                    return
                }
                offer = Offer(products: products)
            }
            .sheet(item: $offer, onDismiss: { requested = false }) { offer in
                SupportView(appName: appName, products: offer.products)
            }
    }
}

struct SupportView: View {
    let appName: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.purchase) private var purchase
    @AppStorage(TipStore.tippedKey) private var tipped = false
    @State private var products: [Product]?
    @State private var buying = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: tipped ? "heart.fill" : "heart")
                            .font(.system(size: 38))
                            .foregroundStyle(.pink)
                            .frame(width: 84, height: 84)
                            .background(.pink.opacity(0.15), in: Circle())
                            .symbolEffect(.bounce, value: tipped)
                            .accessibilityHidden(true)
                        Text(tipped ? "Thank you!" : "Support \(appName)")
                            .font(.title2.bold())
                        Text(tipped
                             ? "Your tip helps me keep working on \(appName)."
                             : "I build \(appName) on my own. If you enjoy it, you can leave a one-time tip. Every feature is available either way.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }

                Section("Leave a Tip") {
                    if let products {
                        ForEach(products, id: \.id) { product in
                            row(product)
                        }
                        if products.isEmpty {
                            Text("Tips are currently unavailable.")
                            Button("Try Again") { Task { await load() } }
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
                #if os(tvOS)
                Button("Close") { dismiss() }
                #endif
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 440, minHeight: 480)
            #endif
            .navigationTitle("Support")
            #if !os(tvOS)
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
            #endif
        }
        #if os(iOS)
        .presentationDetents([.height(554), .large])
        .presentationDragIndicator(.hidden)
        #endif
        .onAppear { TipStore.markShown() }
        .task {
            if products == nil { await load() }
        }
    }

    init(appName: String, products: [Product]? = nil) {
        self.appName = appName
        _products = State(initialValue: products)
    }

    private func row(_ product: Product) -> some View {
        let tint: Color = product.id == TipStore.small ? .brown : .orange
        return HStack(spacing: 12) {
            Image(systemName: "cup.and.saucer.fill")
                .font(.system(size: 22))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .background(tint.opacity(0.15), in: .rect(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(product.displayName).font(.headline)
                Text(product.description).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(product.displayPrice) {
                Task { await buy(product) }
            }
            .font(.callout.weight(.semibold))
            .buttonStyle(.borderedProminent)
            #if !os(tvOS)
            .buttonBorderShape(.capsule)
            #endif
            .fixedSize()
            .accessibilityLabel("\(product.displayName), \(product.displayPrice)")
            .disabled(buying)
        }
    }

    private func load() async {
        products = nil
        products = await TipStore.products()
    }

    private func buy(_ product: Product) async {
        guard !buying else { return }
        buying = true
        defer { buying = false }
        message = nil
        do {
            switch try await purchase(product) {
            case .success(let result):
                if !(await TipStore.finish(result)) {
                    message = "The App Store couldn’t verify this tip."
                }
            case .pending:
                message = "Your tip is pending approval."
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch {
            message = "The purchase couldn’t be completed. Please try again."
        }
    }
}
