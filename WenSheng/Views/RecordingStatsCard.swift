import SwiftUI

/// 首页统计卡片：支持「一年 / 每月 / 每天」三种统计口径，配备 GitHub 风格绿色活跃热力图与互动明细。
struct RecordingStatsCard: View {
    enum Granularity: String, CaseIterable, Identifiable {
        case year = "一年"
        case month = "每月"
        case day = "每天"

        var id: String { rawValue }
    }

    let recordings: [RecordingItem]

    @AppStorage("home_stats_expanded") private var isExpanded = true
    @State private var granularity: Granularity = .year
    @State private var monthOffset = 0
    @State private var dayOffset = 0
    @State private var yearOffset = 0
    @State private var selectedYearDayKey: String?
    @State private var selectedMonthDay: Int?
    @State private var selectedHour: Int?

    private static let calendar: Calendar = {
        var cal = Calendar.current
        cal.firstWeekday = 2 // 周一为一周起始
        return cal
    }()

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let dayLabelFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM月dd日"
        return f
    }()

    private static let monthLabelFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy年MM月"
        return f
    }()

    // MARK: - 统计聚合数据

    private struct DayBucket {
        var count: Int = 0
        var duration: TimeInterval = 0
    }

    private var dayBuckets: [String: DayBucket] {
        var map: [String: DayBucket] = [:]
        for item in recordings {
            let key = Self.dayKeyFormatter.string(from: item.createdAt)
            var b = map[key] ?? DayBucket()
            b.count += 1
            b.duration += item.duration
            map[key] = b
        }
        return map
    }

    private func level(count: Int, duration: TimeInterval, maxScore: Double) -> Int {
        guard count > 0 else { return 0 }
        let score = max(duration / 60.0, Double(count) * 1.5)
        let norm = max(maxScore, 10.0)
        let ratio = score / norm
        if ratio >= 0.72 { return 4 }
        if ratio >= 0.42 { return 3 }
        if ratio >= 0.16 { return 2 }
        return 1
    }

    private func heatColor(for level: Int) -> Color {
        switch level {
        case 1: return Color(red: 0.61, green: 0.91, blue: 0.66)
        case 2: return Color(red: 0.25, green: 0.77, blue: 0.39)
        case 3: return Color(red: 0.19, green: 0.63, blue: 0.31)
        case 4: return Color(red: 0.13, green: 0.43, blue: 0.22)
        default: return Color.secondary.opacity(0.14)
        }
    }

    // MARK: - Body

    var body: some View {
        let todayCount = recordings.filter { Self.calendar.isDateInToday($0.createdAt) }.count
        let totalDuration = recordings.reduce(0) { $0 + $1.duration }

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chart.bar.xaxis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(red: 0.19, green: 0.63, blue: 0.31))
                        Text("录制统计")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("· \(recordings.count) 条 · \(formatTime(totalDuration))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                if !isExpanded {
                    Text("今日 \(todayCount) 条")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color(red: 0.25, green: 0.77, blue: 0.39).opacity(0.16), in: Capsule())
                        .foregroundStyle(Color(red: 0.13, green: 0.43, blue: 0.22))
                }
            }

            if isExpanded {
                Picker("统计粒度", selection: $granularity) {
                    ForEach(Granularity.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                switch granularity {
                case .year:
                    yearlySection
                case .month:
                    monthlySection
                case .day:
                    dailySection
                }

                transcriptionTimingSummary
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private var transcriptionTimingSummary: some View {
        let timedItems = recordings.filter { $0.transcriptionDurationSeconds > 0 }
        if !timedItems.isEmpty {
            let audioSum = timedItems.reduce(0.0) { $0 + $1.duration }
            let costSum = timedItems.reduce(0.0) { $0 + $1.transcriptionDurationSeconds }
            let speed = costSum > 0.1 ? audioSum / costSum : 0
            HStack(spacing: 6) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                Text("转写耗时：\(timedItems.count) 条共耗时 \(formatTime(costSum))")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                if speed >= 1 {
                    Text(String(format: "%.1fx 倍速", speed))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - 一年统计（52周 × 7天热力图）

    private var yearlySection: some View {
        let cal = Self.calendar
        let anchorEnd = cal.date(byAdding: .year, value: yearOffset, to: cal.startOfDay(for: Date())) ?? cal.startOfDay(for: Date())
        let endWeekStart = cal.dateInterval(of: .weekOfYear, for: anchorEnd)?.start ?? anchorEnd
        let startGrid = cal.date(byAdding: .weekOfYear, value: -51, to: endWeekStart) ?? endWeekStart
        let endGrid = cal.date(byAdding: .day, value: 6, to: endWeekStart) ?? anchorEnd

        let yearItems = recordings.filter {
            $0.createdAt >= startGrid && $0.createdAt <= (cal.date(byAdding: .day, value: 1, to: endGrid) ?? endGrid)
        }
        let buckets = dayBuckets
        let activeDays = Set(yearItems.map { Self.dayKeyFormatter.string(from: $0.createdAt) }).count
        let totalDur = yearItems.reduce(0) { $0 + $1.duration }
        let maxDayScore = yearItems.reduce(into: [String: Double]()) { dict, item in
            let k = Self.dayKeyFormatter.string(from: item.createdAt)
            dict[k, default: 0] += max(item.duration / 60.0, 1.5)
        }.values.max() ?? 30.0

        let titleText = yearOffset == 0
            ? "近一年（52 周）"
            : "\(cal.component(.year, from: endGrid))年（截至\(Self.dayLabelFormatter.string(from: endGrid))）"

        return VStack(alignment: .leading, spacing: 10) {
            periodHeader(
                title: titleText,
                canGoNext: yearOffset < 0,
                onPrev: {
                    yearOffset -= 1
                    selectedYearDayKey = nil
                },
                onNext: {
                    yearOffset = min(0, yearOffset + 1)
                    selectedYearDayKey = nil
                }
            )

            kpiRow(count: yearItems.count, duration: totalDur, extraLabel: "活跃天数", extraValue: "\(activeDays) 天")

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 3) {
                            ForEach(0..<52, id: \.self) { week in
                                VStack(spacing: 3) {
                                    ForEach(0..<7, id: \.self) { dayOfWeek in
                                        let dayOffsetFromStart = week * 7 + dayOfWeek
                                        let cellDate = cal.date(byAdding: .day, value: dayOffsetFromStart, to: startGrid) ?? startGrid
                                        let key = Self.dayKeyFormatter.string(from: cellDate)
                                        let bucket = buckets[key] ?? DayBucket()
                                        let isFuture = cellDate > cal.startOfDay(for: Date())
                                        let lvl = isFuture ? 0 : level(count: bucket.count, duration: bucket.duration, maxScore: maxDayScore)
                                        let isSelected = selectedYearDayKey == key

                                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                            .fill(heatColor(for: lvl))
                                            .frame(width: 10, height: 10)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                                    .stroke(Color.primary.opacity(isSelected ? 0.75 : 0.04), lineWidth: isSelected ? 1.2 : 0.5)
                                            )
                                            .opacity(isFuture ? 0.35 : 1.0)
                                            .onTapGesture {
                                                selectedYearDayKey = (selectedYearDayKey == key) ? nil : key
                                            }
                                    }
                                }
                                .id(week == 51 ? "year_heat_end" : "w_\(week)")
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .onAppear {
                    proxy.scrollTo("year_heat_end", anchor: .trailing)
                }
                .onChange(of: yearOffset) { _, _ in
                    proxy.scrollTo("year_heat_end", anchor: .trailing)
                }
            }

            heatmapFooter(
                selectedDetail: selectedYearDayKey.map { key in
                    let b = buckets[key] ?? DayBucket()
                    return "\(key)：\(b.count) 条 · \(formatTime(b.duration))"
                }
            )
        }
    }

    // MARK: - 每月统计（月度热力日历 + 12个月对比）

    private var monthlySection: some View {
        let cal = Self.calendar
        let targetMonth = cal.date(byAdding: .month, value: monthOffset, to: Date()) ?? Date()
        let monthInterval = cal.dateInterval(of: .month, for: targetMonth)
        let monthStart = monthInterval?.start ?? cal.startOfDay(for: targetMonth)
        let dayCount = cal.range(of: .day, in: .month, for: monthStart)?.count ?? 30
        let firstWeekday = (cal.component(.weekday, from: monthStart) + 5) % 7 // Mon=0 ... Sun=6
        let yearNum = cal.component(.year, from: monthStart)
        let currentMonthNum = cal.component(.month, from: monthStart)

        let monthItems = recordings.filter { cal.isDate($0.createdAt, equalTo: monthStart, toGranularity: .month) }
        var dayMap: [Int: DayBucket] = [:]
        for item in monthItems {
            let d = cal.component(.day, from: item.createdAt)
            var b = dayMap[d] ?? DayBucket()
            b.count += 1
            b.duration += item.duration
            dayMap[d] = b
        }
        let maxScore = dayMap.values.map { max($0.duration / 60.0, Double($0.count) * 1.5) }.max() ?? 20.0
        let totalDur = monthItems.reduce(0) { $0 + $1.duration }

        let yearAllItems = recordings.filter { cal.component(.year, from: $0.createdAt) == yearNum }
        var monthTotals: [Int: DayBucket] = [:]
        for item in yearAllItems {
            let m = cal.component(.month, from: item.createdAt)
            var b = monthTotals[m] ?? DayBucket()
            b.count += 1
            b.duration += item.duration
            monthTotals[m] = b
        }
        let maxMonthScore = monthTotals.values.map { max($0.duration / 60.0, Double($0.count) * 1.5) }.max() ?? 30.0

        let columns = Array(repeating: GridItem(.flexible(), spacing: 5), count: 7)

        return VStack(alignment: .leading, spacing: 10) {
            periodHeader(
                title: Self.monthLabelFormatter.string(from: monthStart),
                canGoNext: monthOffset < 0,
                onPrev: {
                    monthOffset -= 1
                    selectedMonthDay = nil
                },
                onNext: {
                    monthOffset = min(0, monthOffset + 1)
                    selectedMonthDay = nil
                }
            )

            kpiRow(count: monthItems.count, duration: totalDur, extraLabel: "活跃天数", extraValue: "\(dayMap.count) 天")

            // 星期抬头
            HStack(spacing: 5) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { label in
                    Text(label)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }

            LazyVGrid(columns: columns, spacing: 5) {
                ForEach((0..<firstWeekday).map { "pad_\($0)" }, id: \.self) { _ in
                    Color.clear.frame(height: 22)
                }
                ForEach((1...dayCount).map { $0 }, id: \.self) { day in
                    let bucket = dayMap[day] ?? DayBucket()
                    let lvl = level(count: bucket.count, duration: bucket.duration, maxScore: maxScore)
                    let isSelected = selectedMonthDay == day

                    ZStack {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(heatColor(for: lvl))
                        Text("\(day)")
                            .font(.system(size: 10, weight: bucket.count > 0 ? .semibold : .regular, design: .rounded).monospacedDigit())
                            .foregroundStyle(lvl >= 3 ? Color.white : (lvl > 0 ? Color.primary : Color.secondary))
                    }
                    .frame(height: 22)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(Color.primary.opacity(isSelected ? 0.8 : 0.05), lineWidth: isSelected ? 1.4 : 0.5)
                    )
                    .id("day_\(day)")
                    .onTapGesture {
                        selectedMonthDay = (selectedMonthDay == day) ? nil : day
                    }
                }
            }

            // 12个月总览条，可点选切换月份
            VStack(alignment: .leading, spacing: 4) {
                Text("\(String(yearNum)) 年各月分布（点按切换月份）")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    ForEach(1...12, id: \.self) { m in
                        let mb = monthTotals[m] ?? DayBucket()
                        let lvl = level(count: mb.count, duration: mb.duration, maxScore: maxMonthScore)
                        let isCurrent = m == currentMonthNum
                        Button {
                            monthOffset += (m - currentMonthNum)
                            selectedMonthDay = nil
                        } label: {
                            VStack(spacing: 2) {
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(heatColor(for: lvl))
                                    .frame(height: 14)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                                            .stroke(Color.accentColor, lineWidth: isCurrent ? 1.4 : 0)
                                    )
                                Text("\(m)")
                                    .font(.system(size: 9, weight: isCurrent ? .bold : .regular).monospacedDigit())
                                    .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            heatmapFooter(
                selectedDetail: selectedMonthDay.map { day in
                    let b = dayMap[day] ?? DayBucket()
                    return "\(currentMonthNum)月\(day)日：\(b.count) 条 · \(formatTime(b.duration))"
                }
            )
        }
    }

    // MARK: - 每天统计（24 小时热力分布）

    private var dailySection: some View {
        let cal = Self.calendar
        let targetDate = cal.date(byAdding: .day, value: dayOffset, to: cal.startOfDay(for: Date())) ?? cal.startOfDay(for: Date())
        let dayItems = recordings.filter { cal.isDate($0.createdAt, inSameDayAs: targetDate) }

        var hourMap: [Int: DayBucket] = [:]
        for item in dayItems {
            let h = cal.component(.hour, from: item.createdAt)
            var b = hourMap[h] ?? DayBucket()
            b.count += 1
            b.duration += item.duration
            hourMap[h] = b
        }
        let maxHourScore = hourMap.values.map { max($0.duration / 60.0, Double($0.count) * 1.5) }.max() ?? 15.0
        let totalDur = dayItems.reduce(0) { $0 + $1.duration }
        let peakHour = hourMap.max { ($0.value.duration, $0.value.count) < ($1.value.duration, $1.value.count) }

        let dateLabel: String
        if dayOffset == 0 {
            dateLabel = "今天 · \(Self.dayLabelFormatter.string(from: targetDate))"
        } else if dayOffset == -1 {
            dateLabel = "昨天 · \(Self.dayLabelFormatter.string(from: targetDate))"
        } else {
            dateLabel = Self.dayKeyFormatter.string(from: targetDate)
        }

        let hourColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 12)

        return VStack(alignment: .leading, spacing: 10) {
            periodHeader(
                title: dateLabel,
                canGoNext: dayOffset < 0,
                onPrev: {
                    dayOffset -= 1
                    selectedHour = nil
                },
                onNext: {
                    dayOffset = min(0, dayOffset + 1)
                    selectedHour = nil
                }
            )

            kpiRow(
                count: dayItems.count,
                duration: totalDur,
                extraLabel: "峰值时段",
                extraValue: peakHour.map { String(format: "%02d时", $0.key) } ?? "--"
            )

            LazyVGrid(columns: hourColumns, spacing: 5) {
                ForEach(0..<24, id: \.self) { hour in
                    let bucket = hourMap[hour] ?? DayBucket()
                    let lvl = level(count: bucket.count, duration: bucket.duration, maxScore: maxHourScore)
                    let isSelected = selectedHour == hour

                    VStack(spacing: 2) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(heatColor(for: lvl))
                            .frame(height: 22)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .stroke(Color.primary.opacity(isSelected ? 0.8 : 0.05), lineWidth: isSelected ? 1.4 : 0.5)
                            )
                        Text(String(format: "%02d", hour))
                            .font(.system(size: 8.5, design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .onTapGesture {
                        selectedHour = (selectedHour == hour) ? nil : hour
                    }
                }
            }

            heatmapFooter(
                selectedDetail: selectedHour.map { h in
                    let b = hourMap[h] ?? DayBucket()
                    return String(format: "%02d:00–%02d:59：%d 条 · %@", h, h, b.count, formatTime(b.duration))
                }
            )
        }
    }

    // MARK: - 复用小组件

    private func periodHeader(title: String, canGoNext: Bool, onPrev: @escaping () -> Void, onNext: @escaping () -> Void) -> some View {
        HStack {
            Button(action: onPrev) {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .frame(width: 26, height: 26)
                    .background(Color(.tertiarySystemGroupedBackground), in: Circle())
            }
            .buttonStyle(.plain)

            Spacer()
            Text(title)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
            Spacer()

            Button(action: onNext) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .frame(width: 26, height: 26)
                    .background(Color(.tertiarySystemGroupedBackground), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canGoNext)
            .opacity(canGoNext ? 1.0 : 0.35)
        }
    }

    private func kpiRow(count: Int, duration: TimeInterval, extraLabel: String, extraValue: String) -> some View {
        HStack(spacing: 8) {
            kpiCell(title: "录音数", value: "\(count) 条")
            kpiCell(title: "总时长", value: formatTime(duration))
            kpiCell(title: extraLabel, value: extraValue)
        }
    }

    private func kpiCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func heatmapFooter(selectedDetail: String?) -> some View {
        HStack(spacing: 6) {
            if let detail = selectedDetail {
                Text(detail)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } else {
                Text("点按方块查看明细")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            HStack(spacing: 3) {
                Text("较少的")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                ForEach(0...4, id: \.self) { lvl in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(heatColor(for: lvl))
                        .frame(width: 9, height: 9)
                }
                Text("更多的")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
