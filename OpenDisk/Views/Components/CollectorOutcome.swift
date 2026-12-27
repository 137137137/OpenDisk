import SwiftUI

struct CollectorOutcome: View {
    let result: Collector.Result

    private var processed: String? {
        guard result.processedCount > 0 else { return nil }
        let amount = ByteFormatter.formatFileSize(result.processedBytes)
        return result.disposal == .trash
            ? String(localized: "Moved \(amount) to the Trash")
            : String(localized: "Deleted \(amount)")
    }

    private var failure: String? {
        guard !result.failures.isEmpty else { return nil }
        return String(localized: "\(result.failures.count) couldn't be removed")
    }

    var announcement: String {
        [processed, failure].compactMap { $0 }.joined(separator: ". ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(result.failures.isEmpty ? Color.green : Color.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let processed { Text(processed) }
                if let failure { Text(failure).fontWeight(.medium) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}
