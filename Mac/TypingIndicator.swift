import MFlowCore
import SwiftUI

struct TypingIndicator: View {
    let people: [MMUser]

    var body: some View {
        if !people.isEmpty {
            HStack(spacing: 3) {
                ForEach(people) { person in
                    #if os(macOS)
                    Text(verbatim: person.displayName).authorLink(person.id)
                    #else
                    Text(verbatim: person.displayName)
                    #endif
                    if person.id != people.last?.id { Text(",") }
                }
                Text("typing…").fixedSize()
            }
            .font(.caption).lineLimit(1).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 2)
            .background(.regularMaterial, in: Capsule())
            // Float above the composer or unread pill without moving the transcript.
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 0, maxHeight: 0, alignment: .bottomTrailing)
        }
    }
}
