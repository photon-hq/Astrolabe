import SwiftSyntaxMacrosGenericTestSupport
import Testing

struct ReadOnlyMacroTests {
    @Test func readOnlyPublishesTheReturnTypeWithoutARecoveryRecord() {
        assertExpansion(
            """
            @Resource(.readOnly)
            struct Packages {
                func read() throws -> [String] { [] }
            }
            """,
            expandedSource: """
            struct Packages {
                func read() throws -> [String] { [] }

                public typealias Observation = [String]

                public func satisfied() async throws -> Satisfaction {
                    let load: () async throws -> Observation = self.read
                    await Status<Observation>().publish(try await load())
                    return .satisfied
                }
            }

            extension Packages: Resource {
            }
            """
        )
    }

    @Test func readsRequireAnInstanceMethodWithAResult() {
        for method in ["static func read() -> Int { 0 }", "func read() {}", "func read(_ key: String) -> Int { 0 }"] {
            assertExpansion(
                """
                @Resource(.readOnly)
                struct Input {
                    \(method)
                }
                """,
                expandedSource: """
                struct Input {
                    \(method)
                }

                extension Input: Resource {
                }
                """,
                diagnostics: [
                    DiagnosticSpec(
                        message: "`@Resource(.readOnly)` requires an instance `read()` returning the observed value, not `satisfied()`",
                        line: 2, column: 1
                    )
                ]
            )
        }
    }

    @Test func aReaderCannotSupplyAWritingMethod() {
        for method in ["rollout", "remove"] {
            assertExpansion(
                """
                @Resource(.readOnly)
                struct Input {
                    func read() -> Bool { false }
                    func \(method)() {}
                }
                """,
                expandedSource: """
                struct Input {
                    func read() -> Bool { false }
                    func \(method)() {}
                }

                extension Input: Resource {
                }
                """,
                diagnostics: [
                    DiagnosticSpec(
                        message: "`@Resource(.readOnly)` cannot roll out or remove a resource",
                        line: 4, column: 10
                    )
                ]
            )
        }
    }

    @Test func readsDoNotHaveASecondObservationChannel() {
        assertExpansion(
            """
            @Resource(.readOnly)
            struct Input {
                @Status var status: Bool?
                func read() -> Bool { true }
            }
            """,
            expandedSource: """
            struct Input {
                @Status var status: Bool?
                func read() -> Bool { true }
            }

            extension Input: Resource {
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "`@Resource(.readOnly)` publishes the return value of `read()`; omit `@Status`",
                    line: 3, column: 5
                )
            ]
        )
    }
}
