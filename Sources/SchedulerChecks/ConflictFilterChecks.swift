import Foundation
import SchedulerCore

func runConflictFilterChecks() {
    func at(_ text: String, allDay: Bool = false) throws -> Date { try Temporal.parse(text, timeZone: zone, allDay: allDay) }
    func timed(_ title: String, _ start: String, _ end: String, _ source: ExistingEntry.Source = .normal) throws -> ExistingEntry {
        ExistingEntry(title: title, start: try at(start), end: try at(end), allDay: false, source: source)
    }
    func day(_ title: String, _ start: String, _ end: String, _ source: ExistingEntry.Source = .normal) throws -> ExistingEntry {
        ExistingEntry(title: title, start: try at(start, allDay: true), end: try at(end, allDay: true), allDay: true, source: source)
    }
    let meeting = try! DateInterval(start: at("2030-10-01T14:00:00"), end: at("2030-10-01T15:00:00"))
    func blocking(_ entries: [ExistingEntry], title: String = "项目评审会", interval: DateInterval = meeting, allDay: Bool = false) -> [String] {
        ConflictFilter.blocking(entries, title: title, interval: interval, allDay: allDay)
    }

    check("subscribed holiday calendar entry is not a conflict") {
        try blocking([day("国庆节", "2030-10-01", "2030-10-02", .subscription)]).isEmpty
    }
    check("birthday calendar entry is not a conflict") {
        try blocking([day("妈妈", "2030-10-01", "2030-10-02", .birthday)]).isEmpty
    }
    check("read-only all-day annotation is not a conflict") {
        try blocking([day("Some Observance", "2030-10-01", "2030-10-02", .readOnly)]).isEmpty
    }
    check("self-made all-day holiday reminder is not a conflict") {
        try blocking([day("国庆放假", "2030-10-01", "2030-10-08"), day("调休上班", "2030-10-01", "2030-10-02"),
                      day("结婚纪念日", "2030-10-01", "2030-10-02")]).isEmpty
    }
    check("self-made all-day commitment still conflicts") {
        try blocking([day("出差上海", "2030-10-01", "2030-10-03")]) == ["出差上海"]
    }
    check("timed entry in a read-only calendar still conflicts") {
        try blocking([timed("部门例会", "2030-10-01T14:30:00", "2030-10-01T15:30:00", .readOnly)]) == ["部门例会"]
    }
    check("timed holiday-named entry still conflicts") {
        try blocking([timed("中秋节聚餐", "2030-10-01T14:30:00", "2030-10-01T16:00:00")]) == ["中秋节聚餐"]
    }
    check("same title at the same time is a duplicate, not a conflict") {
        try blocking([timed("项目评审会", "2030-10-01T14:00:00", "2030-10-01T15:00:00")]).isEmpty
    }
    check("near-identical title within fifteen minutes is a duplicate") {
        try blocking([timed("项目评审", "2030-10-01T14:10:00", "2030-10-01T15:30:00"),
                      timed("项目 评审会（线上）", "2030-10-01T13:50:00", "2030-10-01T15:00:00")]).isEmpty
    }
    check("same title but clearly different start still conflicts") {
        try blocking([timed("项目评审会", "2030-10-01T14:30:00", "2030-10-01T15:30:00")]) == ["项目评审会"]
    }
    check("different event at the same time still conflicts") {
        try blocking([timed("和导师开会", "2030-10-01T14:00:00", "2030-10-01T15:00:00")]) == ["和导师开会"]
    }
    check("one-character overlap does not count as the same title") {
        try blocking([timed("会", "2030-10-01T14:00:00", "2030-10-01T15:00:00")], title: "开会讨论预算") == ["会"]
    }
    check("all-day entry recorded earlier absorbs a timed duplicate on that day") {
        try blocking([day("交开题报告", "2030-10-01", "2030-10-02")], title: "交开题报告").isEmpty
    }
    check("all-day duplicate of an all-day draft is not a conflict") {
        let whole = try DateInterval(start: at("2030-10-01", allDay: true), end: at("2030-10-02", allDay: true))
        return try blocking([day("去杭州玩", "2030-10-01", "2030-10-02")], title: "去杭州玩", interval: whole, allDay: true).isEmpty
    }
    check("filtering keeps real conflicts in order alongside skipped ones") {
        try blocking([day("国庆节", "2030-10-01", "2030-10-02", .subscription),
                      timed("项目评审会", "2030-10-01T14:00:00", "2030-10-01T15:00:00"),
                      timed("客户电话", "2030-10-01T14:30:00", "2030-10-01T15:00:00"),
                      timed("", "2030-10-01T14:45:00", "2030-10-01T15:15:00")]) == ["客户电话", "已有日程"]
    }
}
