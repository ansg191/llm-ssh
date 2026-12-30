import Foundation
import SwiftUI

/// What the user can choose about a session: whatever the agent offers.
struct AgentOptionsView: View {
  let session: AgentSession
  @Environment(\.dismiss)
  private var dismiss

  private var lists: [AgentOption] { session.options.filter { $0.category == .mode } }

  private var rows: [AgentOption] { session.options.filter { $0.category != .mode } }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(lists) { option in
            SectionLabel(option.name).padding(.top, 8)
            list(option)
          }
          if !rows.isEmpty {
            SectionLabel("Model").padding(.top, 8)
            GroupedCard {
              ForEach(rows) { option in row(option) }
            }
          }
          if let usage = session.usage, usage.size > 0 {
            SectionLabel("Context").padding(.top, 8)
            context(usage)
          }
          Text("These come from \(session.agent.name), so other agents show different ones.")
            .font(.system(size: 13))
            .foregroundStyle(Theme.textMuted)
            .padding(.top, 4)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
      }
      .background(Theme.sheet)
      .navigationTitle(session.agent.name)
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
    .editorSheetStyle()
    .presentationDetents([.medium, .large])
  }

  /// Shows all choices, with what they mean.
  private func list(_ option: AgentOption) -> some View {
    GroupedCard {
      ForEach(option.choices, id: \.value) { choice in
        let isSelected = choice.value == option.value
        Button(
          action: { session.set(option, to: choice.value) },
          label: {
            HStack(spacing: 12) {
              VStack(alignment: .leading, spacing: 2) {
                Text(choice.name)
                  .font(.system(size: 15, weight: .medium))
                  .foregroundStyle(Theme.text)
                if let description = choice.description?.nonEmpty {
                  Text(description)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textMuted)
                    .multilineTextAlignment(.leading)
                }
              }
              Spacer(minLength: 0)
              if isSelected {
                Image(systemName: "checkmark")
                  .font(.system(size: 14, weight: .semibold))
                  .foregroundStyle(Theme.accent)
              }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
          }
        )
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
      }
    }
  }

  @ViewBuilder
  private func row(_ option: AgentOption) -> some View {
    if option.isToggle {
      Toggle(
        option.name,
        isOn: Binding(
          get: { option.value == "true" },
          set: { session.set(option, to: $0 ? "true" : "false") }
        )
      )
      .font(.system(size: 15))
      .foregroundStyle(Theme.text)
      .padding(.horizontal, 14)
      .frame(minHeight: 48)
    } else {
      Menu(
        content: { choices(of: option) },
        label: {
          HStack(spacing: 6) {
            Text(option.name)
              .font(.system(size: 15))
              .foregroundStyle(Theme.text)
            Spacer(minLength: 12)
            Text(option.valueName)
              .font(.system(size: 14))
              .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
              .font(.system(size: 11, weight: .semibold))
          }
          .foregroundStyle(Theme.accent)
          .padding(.horizontal, 14)
          .frame(minHeight: 48)
          .contentShape(Rectangle())
        }
      )
      .buttonStyle(.plain)
      .accessibilityLabel(option.name)
      .accessibilityValue(option.valueName)
    }
  }

  @ViewBuilder
  private func choices(of option: AgentOption) -> some View {
    let selection = Binding(get: { option.value }, set: { session.set(option, to: $0) })
    let groups = Self.groups(of: option.choices)
    if groups.count == 1 {
      Picker(option.name, selection: selection) { items(option.choices) }
    } else {
      ForEach(groups, id: \.name) { group in
        // A provider can have hundreds of models.
        Menu(group.name) {
          Picker(group.name, selection: selection) { items(group.choices) }
        }
      }
    }
  }

  private func items(_ choices: [AgentOption.Choice]) -> some View {
    ForEach(choices, id: \.value) { choice in Text(choice.name).tag(choice.value) }
  }

  /// Groups choices, in the agent's order.
  ///
  /// - Parameter choices: The choices of an option.
  /// - Returns: The groups with their names.
  private static func groups(
    of choices: [AgentOption.Choice]
  ) -> [(name: String, choices: [AgentOption.Choice])] {
    var groups: [(name: String, choices: [AgentOption.Choice])] = []
    for choice in choices {
      let name = choice.group ?? "Other"
      if let index = groups.firstIndex(where: { $0.name == name }) {
        groups[index].choices.append(choice)
      } else {
        groups.append((name, [choice]))
      }
    }
    return groups
  }

  private func context(_ usage: AgentUsage) -> some View {
    let share = min(1, Double(usage.used) / Double(usage.size))
    return VStack(spacing: 8) {
      HStack {
        Text("\(Self.short(usage.used)) of \(Self.short(usage.size)) tokens")
          .foregroundStyle(Theme.text)
        Spacer()
        Text(share, format: .percent.precision(.fractionLength(0)))
          .foregroundStyle(Theme.textMuted)
      }
      .font(.system(size: 14))
      GeometryReader { bar in
        ZStack(alignment: .leading) {
          Capsule().fill(Theme.surfaceRaised)
          Capsule().fill(Theme.accent).frame(width: bar.size.width * share)
        }
      }
      .frame(height: 5)
      .accessibilityHidden(true)
    }
    .padding(14)
    .card()
    .accessibilityElement(children: .combine)
  }

  private static func short(_ tokens: Int) -> String {
    tokens.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
  }
}
