package import FoundationModels

/// Pre-scans a `Transcript` to compute the intersection of emitted tool call IDs
/// and corresponding tool output IDs so orphaned calls or outputs are never replayed.
package struct ToolPairing: Sendable, Equatable {
    package let pairedIDs: Set<String>

    package init(transcript: Transcript) {
        var callIDs: Set<String> = []
        var outputIDs: Set<String> = []
        for entry in transcript {
            switch entry {
            case .toolCalls(let calls):
                for call in calls {
                    callIDs.insert(call.id)
                }
            case .toolOutput(let output):
                outputIDs.insert(output.id)
            case .instructions, .prompt, .response, .reasoning:
                break
            #if canImport(FoundationModels, _version: 2.1.14)
            case .data:
                break
            #endif
            @unknown default:
                break
            }
        }
        self.pairedIDs = callIDs.intersection(outputIDs)
    }

    package func isPaired(callID: String) -> Bool {
        pairedIDs.contains(callID)
    }
}
