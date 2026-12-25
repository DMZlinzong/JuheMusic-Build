import Foundation

// MARK: - 纪念日模型

public struct Anniversary: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var kind: String          // 生日 / 纪念日 / 其他
    public var isLunar: Bool         // true=农历，false=公历
    public var month: Int
    public var day: Int
    public var startYear: Int        // 0 = 不填（不算岁数/年数）
    public var remindOffsets: [Int]  // 提前几天提醒，如 [3, 1]；空 = 不提醒
    public var note: String

    public init(id: UUID = UUID(), name: String, kind: String = "生日",
                isLunar: Bool = true, month: Int, day: Int,
                startYear: Int = 0, remindOffsets: [Int] = [3, 1], note: String = "") {
        self.id = id; self.name = name; self.kind = kind
        self.isLunar = isLunar; self.month = month; self.day = day
        self.startYear = startYear; self.remindOffsets = remindOffsets; self.note = note
    }

    public var dateDescription: String {
        if isLunar {
            return "农历\(Lunar.monthName(month))\(Lunar.dayName(day))"
        }
        return "公历\(month)月\(day)日"
    }

    /// 从 from（含当天）起下一次发生的公历日期（当天 0 点）
    public func nextOccurrence(from: Date = Date()) -> Date {
        let cal = Calendar.current
        let today = cal.startOfDay(for: from)
        if isLunar {
            // 逐日扫描未来 800 天，农历月日对上即命中（闰月不算）
            for offset in 0..<800 {
                guard let d = cal.date(byAdding: .day, value: offset, to: today) else { break }
                let c = Lunar.components(of: d)
                if c.isLeapMonth { continue }
                if c.month == month && c.day == day { return d }
                // 农历三十但该月只有廿九：月末那天算
                if day == 30 && c.month == month && c.day == 29,
                   let next = cal.date(byAdding: .day, value: 1, to: d),
                   Lunar.components(of: next).month != month {
                    return d
                }
            }
            return today
        } else {
            for yearOffset in 0...2 {
                let year = cal.component(.year, from: today) + yearOffset
                var comps = DateComponents()
                comps.year = year; comps.month = month
                comps.day = min(day, Anniversary.daysInMonth(year: year, month: month))
                if let d = cal.date(from: comps), d >= today { return cal.startOfDay(for: d) }
            }
            return today
        }
    }

    public func daysUntil(from: Date = Date()) -> Int {
        let cal = Calendar.current
        let a = cal.startOfDay(for: from)
        let b = nextOccurrence(from: from)
        return cal.dateComponents([.day], from: a, to: b).day ?? 0
    }

    public func occurs(on date: Date) -> Bool {
        let cal = Calendar.current
        let d = cal.startOfDay(for: date)
        if isLunar {
            let c = Lunar.components(of: d)
            if c.isLeapMonth { return false }
            if c.month == month && c.day == day { return true }
            if day == 30 && c.month == month && c.day == 29,
               let next = cal.date(byAdding: .day, value: 1, to: d),
               Lunar.components(of: next).month != month { return true }
            return false
        }
        let c = cal.dateComponents([.year, .month, .day], from: d)
        guard c.month == month, let y = c.year else { return false }
        return c.day == min(day, Anniversary.daysInMonth(year: y, month: month))
    }

    /// 下一次是第几年/几岁（没填起始年返回 nil）
    public func ordinalYear(from: Date = Date()) -> Int? {
        guard startYear > 0 else { return nil }
        let y = Calendar.current.component(.year, from: nextOccurrence(from: from))
        let n = y - startYear
        return n >= 0 ? n : nil
    }

    public static func daysInMonth(year: Int, month: Int) -> Int {
        var comps = DateComponents(); comps.year = year; comps.month = month; comps.day = 1
        guard let d = Calendar.current.date(from: comps),
              let r = Calendar.current.range(of: .day, in: .month, for: d) else { return 30 }
        return r.count
    }
}

// MARK: - 存储（App 与小组件共享 App Group，拿不到时各自兜底）

public enum AnniversaryStore {
    public static let groupID = "group.com.example.lunarcalendar.ios"
    private static let key = "anniversaries.v1"

    public static var presets: [Anniversary] {
        [
            Anniversary(name: "家人一生日", month: 12, day: 25),
            Anniversary(name: "家人二生日", month: 7, day: 14),
            Anniversary(name: "家人三生日", month: 3, day: 12)
        ]
    }

    private static var sharedDefaults: UserDefaults? { UserDefaults(suiteName: groupID) }

    public static func load() -> [Anniversary] {
        for defaults in [sharedDefaults, UserDefaults.standard] {
            if let data = defaults?.data(forKey: key),
               let list = try? JSONDecoder().decode([Anniversary].self, from: data) {
                return list
            }
        }
        return presets
    }

    public static func save(_ list: [Anniversary]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        sharedDefaults?.set(data, forKey: key)
        UserDefaults.standard.set(data, forKey: key)
    }

    /// 按下一次发生排序
    public static func sorted(_ list: [Anniversary], from: Date = Date()) -> [Anniversary] {
        list.sorted { $0.nextOccurrence(from: from) < $1.nextOccurrence(from: from) }
    }
}

// MARK: - 农历

public enum Lunar {
    public struct Parts {
        public var yearCycle: Int  // 1...60，干支序
        public var month: Int
        public var day: Int
        public var isLeapMonth: Bool
    }

    public static func components(of date: Date) -> Parts {
        var cal = Calendar(identifier: .chinese)
        cal.timeZone = Calendar.current.timeZone
        let c = cal.dateComponents([.year, .month, .day, .isLeapMonth], from: date)
        return Parts(yearCycle: c.year ?? 1, month: c.month ?? 1,
                     day: c.day ?? 1, isLeapMonth: c.isLeapMonth ?? false)
    }

    private static let monthNames = ["正月","二月","三月","四月","五月","六月",
                                     "七月","八月","九月","十月","冬月","腊月"]
    private static let dayNames = ["初一","初二","初三","初四","初五","初六","初七","初八","初九","初十",
                                   "十一","十二","十三","十四","十五","十六","十七","十八","十九","二十",
                                   "廿一","廿二","廿三","廿四","廿五","廿六","廿七","廿八","廿九","三十"]
    private static let stems = ["甲","乙","丙","丁","戊","己","庚","辛","壬","癸"]
    private static let branches = ["子","丑","寅","卯","辰","巳","午","未","申","酉","戌","亥"]

    public static func monthName(_ m: Int) -> String {
        (1...12).contains(m) ? monthNames[m - 1] : "\(m)月"
    }
    public static func dayName(_ d: Int) -> String {
        (1...30).contains(d) ? dayNames[d - 1] : "\(d)日"
    }

    /// 干支年，如「乙巳年」；生肖「蛇」
    public static func ganzhiYear(of date: Date) -> (ganzhi: String, zodiac: String) {
        let idx = ((components(of: date).yearCycle - 1) % 60 + 60) % 60
        let zodiac = ["鼠","牛","虎","兔","龙","蛇","马","羊","猴","鸡","狗","猪"][idx % 12]
        return (stems[idx % 10] + branches[idx % 12] + "年", zodiac)
    }

    /// 完整农历，如「乙巳年冬月初六」
    public static func fullText(of date: Date) -> String {
        let c = components(of: date)
        let leap = c.isLeapMonth ? "闰" : ""
        return "\(ganzhiYear(of: date).ganzhi)\(leap)\(monthName(c.month))\(dayName(c.day))"
    }

    /// 短农历，如「冬月初六」；初一时显示月份「腊月」
    public static func shortText(of date: Date) -> String {
        let c = components(of: date)
        let leap = c.isLeapMonth ? "闰" : ""
        if c.day == 1 { return leap + monthName(c.month) }
        return leap + monthName(c.month) + dayName(c.day)
    }

    /// 日历格子小字：初一显示月份，其余显示日名
    public static func cellText(of date: Date) -> String {
        let c = components(of: date)
        if c.day == 1 { return (c.isLeapMonth ? "闰" : "") + monthName(c.month) }
        return dayName(c.day)
    }

    /// 节日（农历优先，其次公历）
    public static func festival(of date: Date) -> String? {
        let c = components(of: date)
        if !c.isLeapMonth {
            switch (c.month, c.day) {
            case (1, 1): return "春节"
            case (1, 15): return "元宵节"
            case (2, 2): return "龙抬头"
            case (5, 5): return "端午节"
            case (7, 7): return "七夕"
            case (7, 15): return "中元节"
            case (8, 15): return "中秋节"
            case (9, 9): return "重阳节"
            case (12, 8): return "腊八节"
            case (12, 23): return "小年"
            case (12, 30): return "除夕"
            default: break
            }
            // 腊月廿九且次日正月初一 = 除夕
            if c.month == 12 && c.day == 29,
               let next = Calendar.current.date(byAdding: .day, value: 1, to: date) {
                let n = components(of: next)
                if n.month == 1 && n.day == 1 { return "除夕" }
            }
        }
        let g = Calendar.current.dateComponents([.month, .day], from: date)
        switch (g.month ?? 0, g.day ?? 0) {
        case (1, 1): return "元旦"
        case (2, 14): return "情人节"
        case (3, 8): return "妇女节"
        case (5, 1): return "劳动节"
        case (6, 1): return "儿童节"
        case (10, 1): return "国庆节"
        case (12, 25): return "圣诞节"
        default: return nil
        }
    }
}

// MARK: - 日期文案

public enum DateText {
    public static func weekday(_ date: Date) -> String {
        let names = ["星期日","星期一","星期二","星期三","星期四","星期五","星期六"]
        return names[Calendar.current.component(.weekday, from: date) - 1]
    }
    public static func gregorian(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(c.year ?? 0)年\(c.month ?? 0)月\(c.day ?? 0)日"
    }
    public static func countdown(_ days: Int) -> String {
        switch days {
        case 0: return "就是今天"
        case 1: return "明天"
        default: return "还有 \(days) 天"
        }
    }
}
