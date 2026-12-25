import SwiftUI
import WidgetKit
#if canImport(LunarCore)
import LunarCore
#endif

let widgetRed = Color(red: 0.82, green: 0.16, blue: 0.16)

struct DayEntry: TimelineEntry {
    let date: Date
    let anniversaries: [Anniversary]
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> DayEntry {
        DayEntry(date: Date(), anniversaries: AnniversaryStore.presets)
    }
    func getSnapshot(in context: Context, completion: @escaping (DayEntry) -> Void) {
        completion(DayEntry(date: Date(), anniversaries: AnniversaryStore.load()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<DayEntry>) -> Void) {
        let cal = Calendar.current
        let list = AnniversaryStore.load()
        var entries: [DayEntry] = [DayEntry(date: Date(), anniversaries: list)]
        // 未来 7 天每天 0 点刷新一次
        for offset in 1...7 {
            if let d = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: Date())) {
                entries.append(DayEntry(date: d, anniversaries: list))
            }
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

struct LunarWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: DayEntry

    private var upcoming: [Anniversary] {
        AnniversaryStore.sorted(entry.anniversaries, from: entry.date)
    }

    var body: some View {
        Group {
            switch family {
            case .systemSmall: small
            case .systemMedium: medium
            case .systemLarge: large
            case .accessoryRectangular: accessoryRectangular
            case .accessoryCircular: accessoryCircular
            case .accessoryInline: accessoryInline
            default: medium
            }
        }
        .widgetBackground()
    }

    // MARK: 小：今天 + 最近一个纪念日
    private var small: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("\(Calendar.current.component(.day, from: entry.date))")
                    .font(.system(size: 40, weight: .bold))
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(Calendar.current.component(.month, from: entry.date))月")
                        .font(.subheadline.bold())
                    Text(DateText.weekday(entry.date))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("农历 \(Lunar.shortText(of: entry.date))")
                .font(.subheadline).foregroundStyle(widgetRed)
            if let f = Lunar.festival(of: entry.date) {
                Text(f).font(.caption.bold()).foregroundStyle(widgetRed)
            }
            Spacer(minLength: 2)
            if let next = upcoming.first {
                Divider()
                HStack(spacing: 4) {
                    Image(systemName: "gift.fill").font(.caption).foregroundStyle(widgetRed)
                    Text(next.name).font(.caption.bold()).lineLimit(1)
                    Spacer()
                    Text(next.daysUntil(from: entry.date) == 0 ? "今天" : "\(next.daysUntil(from: entry.date))天后")
                        .font(.caption.bold()).foregroundStyle(widgetRed)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(12)
    }

    // MARK: 中：左今天，右接下来三个
    private var medium: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(Calendar.current.component(.month, from: entry.date))月\(Calendar.current.component(.day, from: entry.date))日")
                    .font(.title3.bold())
                Text(DateText.weekday(entry.date))
                    .font(.caption).foregroundStyle(.secondary)
                Text("农历 \(Lunar.shortText(of: entry.date))")
                    .font(.subheadline.bold()).foregroundStyle(widgetRed)
                Text("\(Lunar.ganzhiYear(of: entry.date).ganzhi) · \(Lunar.ganzhiYear(of: entry.date).zodiac)年")
                    .font(.caption2).foregroundStyle(.secondary)
                if let f = Lunar.festival(of: entry.date) {
                    Text(f).font(.caption.bold()).foregroundStyle(widgetRed)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if upcoming.isEmpty {
                    Text("暂无纪念日").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(Array(upcoming.prefix(3))) { a in
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(a.name).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text(a.dateDescription).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(a.daysUntil(from: entry.date) == 0 ? "今天" : "\(a.daysUntil(from: entry.date))天")
                            .font(.subheadline.bold()).foregroundStyle(widgetRed)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(14)
    }

    // MARK: 大：月历（带农历）+ 接下来两个
    private var large: some View {
        let cal = Calendar.current
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: entry.date)) ?? entry.date
        let lead = (cal.component(.weekday, from: monthStart) + 5) % 7
        let first = cal.date(byAdding: .day, value: -lead, to: monthStart) ?? monthStart
        let cells = (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: first) }
        return VStack(spacing: 6) {
            HStack {
                Text("\(cal.component(.year, from: entry.date))年\(cal.component(.month, from: entry.date))月")
                    .font(.headline)
                Spacer()
                Text("农历 \(Lunar.shortText(of: entry.date))")
                    .font(.subheadline.bold()).foregroundStyle(widgetRed)
            }
            HStack(spacing: 0) {
                ForEach(["一","二","三","四","五","六","日"], id: \.self) { w in
                    Text(w).font(.caption2.bold())
                        .foregroundStyle((w == "六" || w == "日") ? widgetRed : .secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: 7), spacing: 1) {
                ForEach(cells, id: \.self) { date in
                    let inMonth = cal.component(.month, from: date) == cal.component(.month, from: entry.date)
                    let isToday = cal.isDate(date, inSameDayAs: entry.date)
                    let hasAnniv = entry.anniversaries.contains { $0.occurs(on: date) }
                    VStack(spacing: 0) {
                        Text("\(cal.component(.day, from: date))")
                            .font(.system(size: 13, weight: isToday ? .bold : .regular))
                            .foregroundStyle(isToday ? .white : (hasAnniv ? widgetRed : .primary))
                            .frame(width: 24, height: 24)
                            .background(isToday ? widgetRed : Color.clear)
                            .clipShape(Circle())
                        Text(Lunar.festival(of: date) ?? Lunar.cellText(of: date))
                            .font(.system(size: 8))
                            .foregroundStyle(Lunar.festival(of: date) != nil ? widgetRed : .secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .opacity(inMonth ? 1 : 0.35)
                }
            }
            Divider()
            ForEach(Array(upcoming.prefix(2))) { a in
                HStack {
                    Image(systemName: "gift.fill").font(.caption).foregroundStyle(widgetRed)
                    Text(a.name).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(a.dateDescription).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(DateText.countdown(a.daysUntil(from: entry.date)))
                        .font(.subheadline.bold()).foregroundStyle(widgetRed)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(12)
    }

    // MARK: 锁屏
    private var accessoryRectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(Calendar.current.component(.month, from: entry.date))月\(Calendar.current.component(.day, from: entry.date))日 \(DateText.weekday(entry.date))")
                .font(.headline)
            Text("农历 \(Lunar.shortText(of: entry.date))")
                .font(.subheadline)
            if let next = upcoming.first {
                Text("\(next.name) \(DateText.countdown(next.daysUntil(from: entry.date)))")
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessoryCircular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Text("\(Calendar.current.component(.day, from: entry.date))")
                    .font(.title3.bold())
                Text(Lunar.cellText(of: entry.date)).font(.caption2)
            }
        }
    }

    private var accessoryInline: some View {
        Text("农历 \(Lunar.shortText(of: entry.date))")
    }
}

extension View {
    @ViewBuilder
    func widgetBackground() -> some View {
        if #available(iOS 17.0, *) {
            self.containerBackground(for: .widget) { Color(.systemBackground) }
        } else {
            self.background(Color(.systemBackground))
        }
    }
}

struct LunarCalendarWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "LunarCalendarWidget", provider: Provider()) { entry in
            LunarWidgetView(entry: entry)
        }
        .configurationDisplayName("农历纪念日")
        .description("农历日历和纪念日倒计时")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

@main
struct LunarWidgetBundle: WidgetBundle {
    var body: some Widget {
        LunarCalendarWidget()
    }
}

// xtool library product 链接 appex 时 @main 会被 dead-strip，
// 用 C 入口锚点 + Package linkerSettings -u 强制保留（同聚合音乐 v263 实证）。
@_cdecl("LunarWidgetEntry")
public func lunarWidgetEntry() -> Int32 {
    _ = LunarWidgetBundle.self
    return 1
}
