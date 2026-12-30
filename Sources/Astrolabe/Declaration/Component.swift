/// A piece of a declaration.
///
/// Mirrors SwiftUI's `View`: a component only has a `body`, and the engine walks bodies until it
/// reaches resources. `body` is evaluated on the main actor with one immutable state snapshot.
///
/// ```swift
/// struct DevFiles: Component {
///     @Environment(\.stagingFiles) var files
///
///     var body: some Component {
///         StateFile()
///         if files.isReady, let values = files.status {
///             for (name, contents) in values.sorted(by: { $0.key < $1.key }) {
///                 StagingFile(path: "/tmp/astrolabe-staging/\(name)", contents: contents)
///             }
///         }
///     }
/// }
/// ```
///
/// Do not perform I/O or read recovery records in `body`.
@MainActor
public protocol Component {
    associatedtype Body: Component
    @ComponentBuilder var body: Body { get }
}

/// Primitive components have `Body == Never`. The engine destructures them directly.
extension Component where Body == Never {
    public var body: Never { fatalError("\(type(of: self)) has no body") }
}

extension Never: Component {
    public typealias Body = Never
}
