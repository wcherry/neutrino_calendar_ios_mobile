import SwiftUI

/// A month grid with a dot under each day that has events, and the selected day's events below,
/// as the iPhone's Calendar shows a month. Tap a day to select it; swipe the grid sideways for
/// the next or previous month.
struct MonthView: View {
    @EnvironmentObject var events: EventsService
    @AppStorage(LayoutDensity.storageKey) private var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var calendar: Calendar { events.calendar }

    var body: some View {
        VStack(spacing: 0) {
            grid
                .padding(.horizontal, 8)
                .padding(.bottom, compact ? 4 : 8)
                .contentShape(Rectangle())
                .gesture(swipe)
            Divider()
            dayList
        }
    }

    // MARK: - Grid

    private var grid: some View {
        let days = CalendarGrid.monthDays(events.focus, calendar: calendar)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
        return VStack(spacing: 2) {
            LazyVGrid(columns: columns, spacing: 0) {
                ForEach(Array(CalendarGrid.weekdaySymbols(calendar: calendar).enumerated()), id: \.offset) { _, symbol in
                    Text(symbol)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
            }
            LazyVGrid(columns: columns, spacing: compact ? 2 : 6) {
                ForEach(days, id: \.self) { day in
                    MonthDayCell(day: day,
                                 inMonth: calendar.isDate(day, equalTo: events.focus, toGranularity: .month),
                                 isToday: day == events.today,
                                 isSelected: day == events.focus,
                                 dots: dots(for: day),
                                 compact: compact)
                        .onTapGesture { events.select(day) }
                        .accessibilityAction { events.select(day) }
                }
            }
        }
    }

    /// A dot per event or task, in its colour, up to three. Days of the neighbouring months get
    /// none, since only this month is loaded.
    private func dots(for day: Date) -> [MonthDot] {
        guard calendar.isDate(day, equalTo: events.focus, toGranularity: .month) else { return [] }
        let rules = events.rules
        return events.occurrences(on: day).prefix(3).map {
            MonthDot(color: EventStyle.color(of: $0, rules: rules), availability: $0.availability)
        }
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 30)
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    events.move(.month, by: value.translation.width < 0 ? 1 : -1)
                }
            }
    }

    // MARK: - Selected day

    @ViewBuilder
    private var dayList: some View {
        let occurrences = events.occurrences(on: events.focus)
        List {
            if let error = events.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Section {
                if occurrences.isEmpty {
                    Text(events.hasLoaded(events.month) ? "No Events" : "Loading…")
                        .foregroundStyle(.secondary)
                }
                ForEach(occurrences) { occurrence in
                    NavigationLink(value: occurrence) {
                        EventRowView(occurrence: occurrence)
                    }
                    .listRowBackground(EventStyle.rowBackground(occurrence))
                    .densityRow()
                }
            } header: {
                DayHeader(day: events.focus)
            }
        }
        .listStyle(.insetGrouped)
        .densityList()
        .refreshable { await events.refreshFromProviders(for: .month) }
    }
}

// MARK: - MonthDayCell

/// One event's dot on a month day.
struct MonthDot {
    let color: Color
    let availability: EventAvailability
}

/// One day of the month grid: its number, circled when it is today or selected, and dots for
/// its events.
struct MonthDayCell: View {
    let day: Date
    let inMonth: Bool
    let isToday: Bool
    let isSelected: Bool
    /// One per event shown, up to three, in its colour.
    let dots: [MonthDot]
    let compact: Bool

    @ScaledMetric(relativeTo: .callout) private var scale: CGFloat = 1

    /// Grows with the text, as far as seven of them fit across a phone.
    private var circle: CGFloat { compact ? min(28 * scale, 34) : min(32 * scale, 46) }

    var body: some View {
        VStack(spacing: 3) {
            Text(day.formatted(.dateTime.day()))
                // Two digits stop fitting before the largest text size, and were cut to "…".
                .lineLimit(1)
                .minimumScaleFactor(0.3)
                .font(.callout.weight(isToday || isSelected ? .semibold : .regular))
                .foregroundStyle(numberColor)
                .frame(width: circle, height: circle)
                .background {
                    if isSelected {
                        Circle().fill(isToday ? Color.accentColor : Color.primary)
                    }
                }
            HStack(spacing: 3) {
                ForEach(Array(dots.enumerated()), id: \.offset) { _, dot in
                    AvailabilityDot(availability: dot.availability, color: dot.color).frame(width: 5, height: 5)
                }
            }
            .frame(height: 5)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// Selected wins over today, as it does on the iPhone: the number is white on its circle.
    private var numberColor: Color {
        if isSelected { return Color(.systemBackground) }
        if isToday { return .accentColor }
        return inMonth ? .primary : .primary.opacity(0.6)
    }

    private var accessibilityText: String {
        var parts = [day.formatted(date: .complete, time: .omitted)]
        if isToday { parts.append("Today") }
        let count = dots.count
        if count > 0 { parts.append(count == 3 ? "3 or more events" : "\(count) event\(count == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }
}
