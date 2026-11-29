import LidGlowCore
import SwiftUI

/// A calm banner for an available update and its progress. Shown in the main window and the
/// menu bar popover; empty when there is nothing to say.
struct UpdateBanner: View {
  @ObservedObject var model: AppModel
  var compact = false

  var body: some View {
    if let manifest = model.updateStatus.manifest {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.lidAmber)
          Text("LidGlow \(manifest.version) is available")
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
        }
        content(manifest)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(compact ? 12 : 14)
      .background(Color.lidAmber.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
      .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.lidAmber.opacity(0.25)))
      .accessibilityElement(children: .contain)
    }
  }

  @ViewBuilder
  private func content(_ manifest: UpdateManifest) -> some View {
    switch model.updateStatus {
    case .available:
      notes(manifest)
      HStack(spacing: 8) {
        Button("Install and Relaunch", action: model.installUpdate)
          .buttonStyle(AmberBannerButtonStyle())
        Button("Later", action: model.postponeUpdate).buttonStyle(.link)
        Button("Skip This Version", action: model.skipUpdate).buttonStyle(.link)
      }
      .font(.system(size: 11))
    case .downloading(_, let fraction):
      ProgressView(value: fraction) { Text("Downloading… \(Int(fraction * 100))%") }
        .font(.system(size: 11)).foregroundStyle(Color.lidMuted)
    case .verifying:
      ProgressView { Text("Verifying the download…") }.controlSize(.small)
        .font(.system(size: 11)).foregroundStyle(Color.lidMuted)
    case .preparing:
      ProgressView { Text("Preparing the update…") }.controlSize(.small)
        .font(.system(size: 11)).foregroundStyle(Color.lidMuted)
    case .installing:
      ProgressView { Text("Restarting LidGlow…") }.controlSize(.small)
        .font(.system(size: 11)).foregroundStyle(Color.lidMuted)
    case .manualInstall(_, let reason):
      Text("\(reason) Download the new version and replace LidGlow yourself.")
        .font(.system(size: 11)).foregroundStyle(Color.lidMuted)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 8) {
        Button("Open Download Page", action: model.openDownloadPage)
          .buttonStyle(AmberBannerButtonStyle())
        Button("Later", action: model.postponeUpdate).buttonStyle(.link)
      }
      .font(.system(size: 11))
    case .failed(_, let message):
      Text(message)
        .font(.system(size: 11)).foregroundStyle(Color.lidMuted)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 8) {
        Button("Try Again", action: model.installUpdate)
          .buttonStyle(AmberBannerButtonStyle())
        Button("Open Download Page", action: model.openDownloadPage).buttonStyle(.link)
        Button("Later", action: model.postponeUpdate).buttonStyle(.link)
      }
      .font(.system(size: 11))
    case .idle:
      EmptyView()
    }
  }

  @ViewBuilder
  private func notes(_ manifest: UpdateManifest) -> some View {
    let shown = Array(manifest.notes.prefix(compact ? 3 : 6))
    if !shown.isEmpty {
      VStack(alignment: .leading, spacing: 3) {
        ForEach(Array(shown.enumerated()), id: \.offset) { _, note in
          Text("• \(note)").font(.system(size: 11)).foregroundStyle(Color.lidMuted)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }
}

private struct AmberBannerButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 11, weight: .semibold))
      .foregroundStyle(Color.black.opacity(0.85))
      .padding(.horizontal, 11)
      .padding(.vertical, 6)
      .background(Color.lidAmber.opacity(configuration.isPressed ? 0.7 : 1), in: Capsule())
  }
}

/// "Check for updates automatically", the manual check, and its last result.
struct UpdatePreferences: View {
  @ObservedObject var model: AppModel

  var body: some View {
    HStack(spacing: 15) {
      Toggle("Check for updates automatically", isOn: $model.autoCheckUpdates)
        .toggleStyle(.checkbox)
        .font(.system(size: 10))
        .disabled(!model.canCheckForUpdates)
      Button(model.isCheckingForUpdates ? "Checking…" : "Check for Updates…") {
        model.checkForUpdates()
      }
      .buttonStyle(.link)
      .font(.system(size: 10))
      .disabled(!model.canCheckForUpdates || model.isCheckingForUpdates || model.updateStatus.isWorking)
      if let message = model.updateMessage {
        Text(message).font(.system(size: 10)).lineLimit(2)
      }
      Spacer()
    }
  }
}

/// Three ways to reach Het. LidGlow sends nothing: the browser opens with a draft to review.
struct FeedbackView: View {
  @ObservedObject var model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Send Feedback").font(.system(size: 20, weight: .semibold, design: .rounded))
        Text("Nothing is sent automatically. Your browser opens with a draft you can review and edit before you submit it.")
          .font(.system(size: 11)).foregroundStyle(Color.lidMuted)
          .fixedSize(horizontal: false, vertical: true)
      }
      choice(
        "Report a problem", "exclamationmark.bubble",
        "A GitHub issue with your LidGlow version, macOS version and Mac model filled in.",
        .problem)
      choice(
        "Suggest an idea", "lightbulb",
        "A GitHub issue for something you would like LidGlow to do.", .idea)
      choice(
        "Contact Het", "envelope", "Opens the contact page on Het Patel's website.", .contact)
    }
    .padding(26)
    .frame(width: 400)
    .background(Color.lidCanvas)
    .tint(.lidAmber)
  }

  private func choice(_ title: String, _ symbol: String, _ detail: String, _ kind: FeedbackKind)
    -> some View
  {
    Button { model.openFeedback(kind) } label: {
      HStack(spacing: 12) {
        Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(Color.lidAmber)
          .frame(width: 24)
        VStack(alignment: .leading, spacing: 3) {
          Text(title).font(.system(size: 13, weight: .medium))
          Text(detail).font(.system(size: 10)).foregroundStyle(Color.lidMuted)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
        Image(systemName: "arrow.up.right").font(.system(size: 10)).foregroundStyle(Color.lidMuted)
      }
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
      .contentShape(RoundedRectangle(cornerRadius: 9))
    }
    .buttonStyle(.plain)
  }
}
