import SwiftUI

struct ProjectNodeInstallationView: View {
    let preflight: PreflightResult?
    let state: ProjectNodeInstallationState?
    let disabled: Bool
    let onUseCompatible: () -> Void
    let onInstall: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let requirement = preflight?.missingNodeRequirement
        if requirement != nil || state != nil {
            VStack(alignment: .leading, spacing: 6) {
                if state?.isRunning == true {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Installing Node.js…").font(.caption)
                        Spacer(minLength: 0)
                        Button("Cancel", action: onCancel).controlSize(.small)
                    }
                } else if let requirement {
                    Text("Node.js \(requirement.selector) from \(requirement.source.lastPathComponent) is missing.")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack { actions(for: requirement) }.fixedSize()
                        VStack(alignment: .leading, spacing: 6) { actions(for: requirement) }
                    }
                    .controlSize(.small)
                    .disabled(disabled)
                    if preflight?.compatibleNodeVersion != nil {
                        Text("This profile remembers your choice. Change it in Requirements & Services.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let state, !state.isRunning {
                    Text(state.message)
                        .font(.caption)
                        .foregroundStyle(messageColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder private func actions(for requirement: ProjectNodeRequirement) -> some View {
        if let version = preflight?.compatibleNodeVersion {
            Button(action: onUseCompatible) {
                Label("Use Installed Node.js \(version.description)", systemImage: "checkmark.circle")
            }
            .help("Allow compatible Node.js versions for this profile and check its requirements again.")
        }
        Button(action: onInstall) {
            Label("Install Node.js \(requirement.selector)", systemImage: "arrow.down.circle")
        }
        .help("Downloads a matching Node.js version using fnm or nvm, then checks this project's requirements.")
    }

    private var messageColor: Color {
        switch state {
        case .failed: return .red
        case .succeeded: return .green
        default: return .secondary
        }
    }
}
