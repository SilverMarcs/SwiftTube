import Foundation

/// Where a list's first page stands, so an empty list can tell "still loading"
/// apart from "nothing here" and "the request failed".
enum ContentLoadState: Equatable {
    case loading
    case loaded
    case failed(String)
}
