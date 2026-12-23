import SwiftUI

/// Advanced Books filters. Changes apply live; Done just closes.
struct AdvancedFilterSheet: View {
    @ObservedObject var model: LibraryModel
    @Environment(\.dismiss) private var dismiss

    private var filter: Binding<AdvancedFilter> { $model.advancedFilter }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    section("Finished Year") {
                        if model.finishedYearCounts.isEmpty {
                            emptyNote("No finished books yet")
                        } else {
                            chips(model.finishedYearCounts.map { ("\($0.year)", $0.count) },
                                  isSelected: { model.advancedFilter.finishedYears.contains(Int($0) ?? -1) },
                                  toggle: { toggleYear(Int($0) ?? -1) })
                        }
                    }
                    section("My Rating") {
                        chips([("3★+", nil), ("4★+", nil), ("4.5★+", nil), ("5★", nil), ("Unrated", nil)],
                              isSelected: ratingSelected, toggle: toggleRating)
                    }
                    section("Pages") {
                        chips(AdvancedFilter.PageRange.allCases.map { ($0.label, nil) },
                              isSelected: { label in
                                  AdvancedFilter.PageRange.allCases.first { $0.label == label }
                                      .map { model.advancedFilter.pageRanges.contains($0) } ?? false
                              },
                              toggle: { label in
                                  guard let range = AdvancedFilter.PageRange.allCases
                                      .first(where: { $0.label == label }) else { return }
                                  toggle(range, in: filter.pageRanges)
                              })
                    }
                    section("Format") {
                        chips([("EPUB", nil), ("PDF", nil), ("Physical", nil), ("None", nil)],
                              isSelected: { model.advancedFilter.formats.contains(format(for: $0)) },
                              toggle: { toggle(format(for: $0), in: filter.formats) })
                    }
                    section("Community Rating") {
                        chips([("3.5+", nil), ("4.0+", nil), ("4.5+", nil)],
                              isSelected: { model.advancedFilter.minCommunityRating == Double($0.dropLast()) },
                              toggle: { label in
                                  let value = Double(label.dropLast())
                                  model.advancedFilter.minCommunityRating =
                                      model.advancedFilter.minCommunityRating == value ? nil : value
                              })
                    }
                    section("Tags") {
                        if model.tagCounts.isEmpty {
                            emptyNote("No tags yet")
                        } else {
                            chips(model.tagCounts.map { ($0.tag, $0.count) },
                                  isSelected: { model.advancedFilter.tags.contains($0) },
                                  toggle: { toggle($0, in: filter.tags) })
                        }
                    }
                }
                .padding(16)
            }
            .background(AppPalette.background)
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear All") { model.advancedFilter = AdvancedFilter() }
                        .disabled(!model.advancedFilter.isActive)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }

    // MARK: - Pieces

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .tracking(0.3)
            content()
        }
    }

    private func emptyNote(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary)
    }

    private func chips(_ items: [(label: String, count: Int?)],
                       isSelected: @escaping (String) -> Bool,
                       toggle: @escaping (String) -> Void) -> some View {
        DetailsFlowLayout(spacing: 8) {
            ForEach(items, id: \.label) { item in
                let selected = isSelected(item.label)
                Button { toggle(item.label) } label: {
                    HStack(spacing: 5) {
                        Text(item.label)
                        if let count = item.count {
                            Text("\(count)")
                                .foregroundStyle(selected ? AppPalette.onAccent.opacity(0.8) : .secondary)
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(selected ? AppPalette.onAccent : AppPalette.text)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background(selected ? AppPalette.accent : AppPalette.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(selected ? Color.clear : AppPalette.border))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
    }

    // MARK: - Toggles

    private func toggle<T: Hashable>(_ value: T, in binding: Binding<Set<T>>) {
        if binding.wrappedValue.contains(value) {
            binding.wrappedValue.remove(value)
        } else {
            binding.wrappedValue.insert(value)
        }
    }

    private func toggleYear(_ year: Int) { toggle(year, in: filter.finishedYears) }

    private func format(for label: String) -> BookFormat {
        switch label {
        case "EPUB": .epub
        case "PDF": .pdf
        case "Physical": .physical
        default: .none
        }
    }

    private func ratingSelected(_ label: String) -> Bool {
        if label == "Unrated" { return model.advancedFilter.unratedOnly }
        return model.advancedFilter.minRatingQuarterStars == quarterStars(for: label)
    }

    private func toggleRating(_ label: String) {
        if label == "Unrated" {
            model.advancedFilter.unratedOnly.toggle()
            if model.advancedFilter.unratedOnly {
                model.advancedFilter.minRatingQuarterStars = nil
            }
        } else {
            let value = quarterStars(for: label)
            model.advancedFilter.minRatingQuarterStars =
                model.advancedFilter.minRatingQuarterStars == value ? nil : value
            if model.advancedFilter.minRatingQuarterStars != nil {
                model.advancedFilter.unratedOnly = false
            }
        }
    }

    private func quarterStars(for label: String) -> Int {
        switch label {
        case "3★+": 12
        case "4★+": 16
        case "5★": 20
        default: 18
        }
    }
}
