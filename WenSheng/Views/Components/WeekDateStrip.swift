import SwiftUI

/// 可复用的横向周历日期条（一～日 + 左右切周箭头 + 当天标识与内容指示点），用于「时间线」与「回顾」顶部。
struct WeekDateStrip: View {
    @Binding var selectedDate: Date
    var activeDayKeys: Set<String> = []

    private static let calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "zh_CN")
        cal.firstWeekday = 2 // 周一起始
        return cal
    }()

    private static let weekdayLabels = ["一", "二", "三", "四", "五", "六", "日"]

    private var weekDates: [Date] {
        let cal = Self.calendar
        let start = cal.dateInterval(of: .weekOfYear, for: selectedDate)?.start
            ?? cal.startOfDay(for: selectedDate)
        return (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                shiftWeek(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一周")

            HStack(spacing: 4) {
                ForEach(Array(weekDates.enumerated()), id: \.offset) { idx, date in
                    let isSelected = Self.calendar.isDate(date, inSameDayAs: selectedDate)
                    let isToday = Self.calendar.isDateInToday(date)
                    let hasData = activeDayKeys.contains(dayKeyString(for: date))
                    let dayNum = Self.calendar.component(.day, from: date)

                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedDate = date
                        }
                    } label: {
                        VStack(spacing: 3) {
                            Text(Self.weekdayLabels[idx])
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(
                                    isSelected
                                    ? AppTheme.inkForeground.opacity(0.75)
                                    : (isToday ? AppTheme.accent : Color.secondary)
                                )
                            Text("\(dayNum)日")
                                .font(.system(size: 13.5, weight: isSelected ? .bold : (isToday ? .semibold : .medium)).monospacedDigit())
                                .foregroundStyle(
                                    isSelected
                                    ? AppTheme.inkForeground
                                    : (isToday ? AppTheme.accent : Color.primary)
                                )
                            Circle()
                                .fill(
                                    hasData
                                    ? (isSelected ? AppTheme.inkForeground.opacity(0.85) : AppTheme.accent)
                                    : Color.clear
                                )
                                .frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isSelected ? AppTheme.ink : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                shiftWeek(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("下一周")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
        )
    }

    private func shiftWeek(by delta: Int) {
        if let target = Self.calendar.date(byAdding: .weekOfYear, value: delta, to: selectedDate) {
            withAnimation(.easeInOut(duration: 0.16)) {
                selectedDate = target
            }
        }
    }
}
