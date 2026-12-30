import SwiftSyntaxMacrosGenericTestSupport
import Testing

struct StatusMacroTests {
    @Test func aStatusInfersTheValueNotTheOptional() {
        assertExpansion(
            """
            @Resource
            struct Service {
                @Status var status: Sample?
            }
            """,
            expandedSource: """
            struct Service {
                @Status var status: Sample?

                @section("__DATA_CONST,__astrolabe_res") @used
                public nonisolated static let __resourceRecord: __ResourceRecord = (
                    0x6173_7472,
                    { out in
                        out.initializeMemory(as: (any Resource.Type).self, to: Service.self)
                    }
                )

                public typealias Observation = Sample
            }

            extension Service: Resource, WritableResource {
            }
            """
        )
    }

    @Test func multipleObservationsAreRejected() {
        assertExpansion(
            """
            @Resource
            struct Service {
                @Status var first: Int?
                @Status var second: Bool?
            }
            """,
            expandedSource: """
            struct Service {
                @Status var first: Int?
                @Status var second: Bool?
            }

            extension Service: Resource, WritableResource {
            }
            """,
            diagnostics: [DiagnosticSpec(message: "a resource can publish only one `@Status` value", line: 4, column: 5)]
        )
    }

    @Test func theObservationMustBeAnOptionalInstanceProperty() {
        assertExpansion(
            """
            @Resource
            struct Service {
                @Status var status: Int
            }
            """,
            expandedSource: """
            struct Service {
                @Status var status: Int
            }

            extension Service: Resource, WritableResource {
            }
            """,
            diagnostics: [DiagnosticSpec(message: "declare the observation as `@Status var status: Value?`", line: 3, column: 5)]
        )
    }

    @Test func customEqualityMustBeVisibleToTheProtocolWitness() {
        assertExpansion(
            """
            @Resource
            struct Service {
                static func == (lhs: Service, rhs: Service) -> Bool { true }
            }
            """,
            expandedSource: """
            struct Service {
                static func == (lhs: Service, rhs: Service) -> Bool { true }

                @section("__DATA_CONST,__astrolabe_res") @used
                public nonisolated static let __resourceRecord: __ResourceRecord = (
                    0x6173_7472,
                    { out in
                        out.initializeMemory(as: (any Resource.Type).self, to: Service.self)
                    }
                )
            }

            extension Service: Resource, WritableResource {
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "declare `Equatable` explicitly so the controller uses your custom `==`",
                    line: 3, column: 5, severity: .warning
                )
            ]
        )
    }
}
