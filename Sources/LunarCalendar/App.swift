import SwiftUI
import WidgetKit
import UserNotifications
#if canImport(LunarCore)
import LunarCore
#endif

@main
struct LunarCalendarApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

let accentRed = Color(red: 0.82, green: 0.16, blue: 0.16)

struct ContentView: View {
    @State private var anniversaries: [Anniversary] = AnniversaryStore.load()

    var body: some View {
        TabView {
            CalendarTab(anniversaries: anniversaries)
                .tabItem { Label("日历", systemImage: "calendar") }
            AnniversaryTab(anniversaries: $anniversaries)
                .tabItem { Label("纪念日", systemImage: "gift") }
        }
        .tint(accentRed)
        .onAppear { ReminderScheduler.reschedule(anniversaries) }
    }
}

// MARK: - 日历页

struct CalendarTab: View {
    let anniversaries: [Anniversary]
    @State private var displayedMonth = Date()
    @State private var selected = Calendar.current.startOfDay(for: Date())

    private var cal: Calendar { Calendar.current }

    private var monthStart: Date {
        cal.date(from: cal.dateComponents([.year, .month], from: displayedMonth)) ?? displayedMonth
    }
    /// 周一为首列的 42 格
    private var cells: [Date] {
        let weekday = cal.component(.weekday, from: monthStart) // 1=周日
        let lead = (weekday + 5) % 7
        let first = cal.date(byAdding: .day, value: -lead, to: monthStart) ?? monthStart
        return (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: first) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    header
                    weekdayRow
                    grid
                    detailCard
                    upcomingCard
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
            .navigationTitle("农历日历")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var header: some View {
        HStack {
            Button { shiftMonth(-1) } label: { Image(systemName: "chevron.left") }
            Spacer()
            VStack(spacing: 2) {
                Text("\(cal.component(.year, from: displayedMonth))年\(cal.component(.month, from: displayedMonth))月")
                    .font(.title2.bold())
                Text("\(Lunar.ganzhiYear(of: displayedMonth).ganzhi) · \(Lunar.ganzhiYear(of: displayedMonth).zodiac)年")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { shiftMonth(1) } label: { Image(systemName: "chevron.right") }
            Button("今天") {
                displayedMonth = Date()
                selected = cal.startOfDay(for: Date())
            }
            .font(.subheadline.bold())
            .padding(.leading, 8)
        }
        .padding(.top, 8)
    }

    private var weekdayRow: some View {
        HStack(spacing: 0) {
            ForEach(["一","二","三","四","五","六","日"], id: \.self) { w in
                Text(w)
                    .font(.caption.bold())
                    .foregroundStyle((w == "六" || w == "日") ? accentRed : .secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var grid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 7), spacing: 2) {
            ForEach(cells, id: \.self) { date in
                cell(date)
            }
        }
        .gesture(DragGesture(minimumDistance: 40).onEnded { v in
            if v.translation.width < -40 { shiftMonth(1) }
            if v.translation.width > 40 { shiftMonth(-1) }
        })
    }

    private func cell(_ date: Date) -> some View {
        let inMonth = cal.component(.month, from: date) == cal.component(.month, from: displayedMonth)
        let isToday = cal.isDateInToday(date)
        let isSelected = cal.isDate(date, inSameDayAs: selected)
        let festival = Lunar.festival(of: date)
        let hasAnniversary = anniversaries.contains { $0.occurs(on: date) }
        let weekend = [1, 7].contains(cal.component(.weekday, from: date))
        return VStack(spacing: 1) {
            Text("\(cal.component(.day, from: date))")
                .font(.body.weight(isToday ? .bold : .regular))
                .foregroundStyle(isToday ? .white : (weekend ? accentRed : .primary))
                .frame(width: 34, height: 34)
                .background(isToday ? accentRed : Color.clear)
                .clipShape(Circle())
                .overlay(Circle().stroke(isSelected && !isToday ? accentRed : .clear, lineWidth: 1.5))
            Text(festival ?? Lunar.cellText(of: date))
                .font(.system(size: 10))
                .foregroundStyle(festival != nil ? accentRed : .secondary)
                .lineLimit(1)
            Circle()
                .fill(hasAnniversary ? accentRed : Color.clear)
                .frame(width: 5, height: 5)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
        .opacity(inMonth ? 1 : 0.35)
        .contentShape(Rectangle())
        .onTapGesture {
            selected = cal.startOfDay(for: date)
            if !inMonth { displayedMonth = date }
        }
    }

    private var detailCard: some View {
        let todays = anniversaries.filter { $0.occurs(on: selected) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(DateText.gregorian(selected)).font(.headline)
                Text(DateText.weekday(selected)).foregroundStyle(.secondary)
                if cal.isDateInToday(selected) {
                    Text("今天").font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(accentRed).clipShape(Capsule())
                }
                Spacer()
            }
            Text("农历 \(Lunar.fullText(of: selected))（\(Lunar.ganzhiYear(of: selected).zodiac)年）")
                .font(.subheadline)
            if let f = Lunar.festival(of: selected) {
                Text(f).font(.subheadline.bold()).foregroundStyle(accentRed)
            }
            ForEach(todays) { a in
                Label("\(a.name) · \(a.kind)", systemImage: "gift.fill")
                    .font(.subheadline).foregroundStyle(accentRed)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var upcomingCard: some View {
        let upcoming = AnniversaryStore.sorted(anniversaries).prefix(3)
        return VStack(alignment: .leading, spacing: 10) {
            Text("最近的纪念日").font(.headline)
            if upcoming.isEmpty {
                Text("还没有纪念日，去「纪念日」页添加吧。").foregroundStyle(.secondary)
            }
            ForEach(Array(upcoming)) { a in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(a.name).font(.body.weight(.medium))
                        Text("\(a.dateDescription) · \(DateText.gregorian(a.nextOccurrence()))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(DateText.countdown(a.daysUntil()))
                        .font(.subheadline.bold()).foregroundStyle(accentRed)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func shiftMonth(_ delta: Int) {
        if let d = cal.date(byAdding: .month, value: delta, to: displayedMonth) {
            displayedMonth = d
        }
    }
}

// MARK: - 纪念日页

struct AnniversaryTab: View {
    @Binding var anniversaries: [Anniversary]
    @State private var editing: Anniversary?
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(AnniversaryStore.sorted(anniversaries)) { a in
                        Button { editing = a } label: { row(a) }
                            .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        let sorted = AnniversaryStore.sorted(anniversaries)
                        let ids = offsets.map { sorted[$0].id }
                        anniversaries.removeAll { ids.contains($0.id) }
                        persist()
                    }
                } footer: {
                    Text("桌面小组件：长按桌面空白处 → 编辑 → 添加小组件 → 找「农历纪念日」，有小、中、大三种。\n版本 v1")
                }
            }
            .navigationTitle("纪念日")
            .toolbar {
                Button { adding = true } label: { Image(systemName: "plus") }
            }
            .sheet(isPresented: $adding) {
                AnniversaryEditor(item: Anniversary(name: "", month: 1, day: 1)) { save($0) }
            }
            .sheet(item: $editing) { item in
                AnniversaryEditor(item: item) { save($0) }
            }
        }
    }

    private func row(_ a: Anniversary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: a.kind == "生日" ? "birthday.cake.fill" : "heart.fill")
                .foregroundStyle(accentRed)
                .frame(width: 36, height: 36)
                .background(accentRed.opacity(0.12))
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(a.name).font(.body.weight(.medium))
                Text("\(a.dateDescription) · 下次 \(DateText.gregorian(a.nextOccurrence()))")
                    .font(.caption).foregroundStyle(.secondary)
                if let n = a.ordinalYear(), n > 0 {
                    Text(a.kind == "生日" ? "\(n) 岁生日" : "第 \(n) 年")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(a.daysUntil() == 0 ? "今天" : "\(a.daysUntil())")
                    .font(.title3.bold()).foregroundStyle(accentRed)
                Text(a.daysUntil() == 0 ? "" : "天后")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func save(_ item: Anniversary) {
        if let idx = anniversaries.firstIndex(where: { $0.id == item.id }) {
            anniversaries[idx] = item
        } else {
            anniversaries.append(item)
        }
        persist()
    }

    private func persist() {
        AnniversaryStore.save(anniversaries)
        WidgetCenter.shared.reloadAllTimelines()
        ReminderScheduler.reschedule(anniversaries, requestPermission: true)
    }
}

// MARK: - 编辑页

struct AnniversaryEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var item: Anniversary
    @State private var hasStartYear: Bool
    @State private var remindChoice: Int  // 0不提醒 1当天 2提前1天 3提前3天 4提前3天和1天
    let onSave: (Anniversary) -> Void

    init(item: Anniversary, onSave: @escaping (Anniversary) -> Void) {
        _item = State(initialValue: item)
        _hasStartYear = State(initialValue: item.startYear > 0)
        let choice: Int
        switch item.remindOffsets.sorted() {
        case []: choice = 0
        case [0]: choice = 1
        case [1]: choice = 2
        case [3]: choice = 3
        case [1, 3]: choice = 4
        default: choice = 4
        }
        _remindChoice = State(initialValue: choice)
        self.onSave = onSave
    }

    private var maxDay: Int {
        item.isLunar ? 30 : Anniversary.daysInMonth(year: 2024, month: item.month)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") {
                    TextField("比如：妈妈生日", text: $item.name)
                    Picker("类型", selection: $item.kind) {
                        Text("生日").tag("生日")
                        Text("纪念日").tag("纪念日")
                        Text("其他").tag("其他")
                    }
                }
                Section("日期") {
                    Picker("历法", selection: $item.isLunar) {
                        Text("农历").tag(true)
                        Text("公历").tag(false)
                    }
                    .pickerStyle(.segmented)
                    Picker("月份", selection: $item.month) {
                        ForEach(1...12, id: \.self) { m in
                            Text(item.isLunar ? Lunar.monthName(m) : "\(m)月").tag(m)
                        }
                    }
                    Picker("日子", selection: $item.day) {
                        ForEach(1...maxDay, id: \.self) { d in
                            Text(item.isLunar ? Lunar.dayName(d) : "\(d)日").tag(d)
                        }
                    }
                    Text("下次：\(DateText.gregorian(previewNext))（\(DateText.countdown(previewDays))）")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("起始年份（算岁数/年数，可不填）") {
                    Toggle("填写起始年份", isOn: $hasStartYear)
                    if hasStartYear {
                        Picker("年份", selection: startYearBinding) {
                            ForEach((1930...Calendar.current.component(.year, from: Date())).reversed(), id: \.self) {
                                Text("\($0)年").tag($0)
                            }
                        }
                    }
                }
                Section("提醒（当天上午 9 点）") {
                    Picker("提醒", selection: $remindChoice) {
                        Text("不提醒").tag(0)
                        Text("当天").tag(1)
                        Text("提前 1 天").tag(2)
                        Text("提前 3 天").tag(3)
                        Text("提前 3 天和 1 天").tag(4)
                    }
                }
                Section("备注") {
                    TextField("可不填", text: $item.note)
                }
            }
            .navigationTitle(item.name.isEmpty ? "添加纪念日" : "编辑纪念日")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var out = item
                        out.day = min(out.day, maxDay)
                        if !hasStartYear { out.startYear = 0 }
                        out.remindOffsets = [[], [0], [1], [3], [3, 1]][remindChoice]
                        onSave(out)
                        dismiss()
                    }
                    .disabled(item.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onChange(of: item.month) { _ in item.day = min(item.day, maxDay) }
            .onChange(of: item.isLunar) { _ in item.day = min(item.day, maxDay) }
        }
    }

    private var startYearBinding: Binding<Int> {
        Binding(get: { item.startYear > 0 ? item.startYear : Calendar.current.component(.year, from: Date()) },
                set: { item.startYear = $0 })
    }
    private var previewNext: Date { item.nextOccurrence() }
    private var previewDays: Int { item.daysUntil() }
}

// MARK: - 本地提醒

enum ReminderScheduler {
    static func reschedule(_ list: [Anniversary], requestPermission: Bool = false) {
        let center = UNUserNotificationCenter.current()
        let wanted = list.filter { !$0.remindOffsets.isEmpty }
        guard !wanted.isEmpty else {
            center.removeAllPendingNotificationRequests()
            return
        }
        let schedule = {
            center.removeAllPendingNotificationRequests()
            let cal = Calendar.current
            for a in wanted {
                let next = a.nextOccurrence()
                for offset in a.remindOffsets {
                    guard let fireDay = cal.date(byAdding: .day, value: -offset, to: next) else { continue }
                    var comps = cal.dateComponents([.year, .month, .day], from: fireDay)
                    comps.hour = 9; comps.minute = 0
                    guard let fireDate = cal.date(from: comps), fireDate > Date() else { continue }
                    let content = UNMutableNotificationContent()
                    content.title = a.name
                    content.body = offset == 0
                        ? "今天是\(a.name)（\(a.dateDescription)）"
                        : "\(a.name)还有 \(offset) 天（\(a.dateDescription) · \(DateText.gregorian(next))）"
                    content.sound = .default
                    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                    let req = UNNotificationRequest(
                        identifier: "anniv-\(a.id.uuidString)-\(offset)",
                        content: content, trigger: trigger)
                    center.add(req)
                }
            }
        }
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                schedule()
            case .notDetermined where requestPermission:
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    if granted { schedule() }
                }
            default:
                break
            }
        }
    }
}
