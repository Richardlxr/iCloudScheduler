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

    func overwriteIndex(_ entries: [ExistingEntry], title: String = "项目评审会") -> Int? {
        ConflictFilter.overwriteIndex(entries, title: title, interval: meeting, allDay: false)
    }
    check("overwrite picks the identical title over a merely similar one") {
        try overwriteIndex([timed("项目评审", "2030-10-01T14:00:00", "2030-10-01T15:00:00"),
                            timed("项目评审会", "2030-10-01T14:10:00", "2030-10-01T15:10:00")]) == 1
    }
    check("overwrite prefers the closest start among equal titles") {
        try overwriteIndex([timed("项目评审会", "2030-10-01T14:12:00", "2030-10-01T15:00:00"),
                            timed("项目评审会", "2030-10-01T14:03:00", "2030-10-01T15:00:00")]) == 1
    }
    check("overwrite never touches invitations, series or read-only entries") {
        var invited = try timed("项目评审会", "2030-10-01T14:00:00", "2030-10-01T15:00:00"); invited.editable = false
        let readOnly = try timed("项目评审会", "2030-10-01T14:00:00", "2030-10-01T15:00:00", .readOnly)
        return overwriteIndex([invited, readOnly]) == nil
    }
    check("overwrite ignores unrelated entries and distant starts") {
        try overwriteIndex([timed("客户电话", "2030-10-01T14:00:00", "2030-10-01T15:00:00"),
                            timed("项目评审会", "2030-10-01T15:00:00", "2030-10-01T16:00:00")]) == nil
    }

    let existing = CalendarMatch(id: "e1", title: "项目评审会", startLocal: "2030-10-01T14:00:00", endLocal: "2030-10-01T15:00:00",
                                 allDay: false, timeZone: zone, calendarName: "工作", partOfSeries: false)
    var overwriting = Draft(event: ExtractedEvent(title: "项目评审会", startLocal: "2030-10-01T14:00:00",
                                                  endLocal: "2030-10-01T15:00:00", timeZone: zone), calendarID: "test")
    overwriting.overwriteTarget = existing
    let before = Date(timeIntervalSince1970: 1893456000)
    check("overwrite is visible in review notes") {
        DraftValidator.reviewNotes(overwriting, now: before).contains { $0.contains("将直接覆盖") && $0.contains("项目评审会") }
    }
    check("silent overwrite may proceed automatically, confirmed overwrite may not") {
        DraftValidator.canAddAutomatically([overwriting], questions: [], now: before)
            && !DraftValidator.canAddAutomatically([overwriting], questions: [], now: before, allowOverwrite: false)
    }
    check("a deliberate second addition, a reminder or a series never overwrites") {
        var again = overwriting; again.duplicateReason = "近期记录里已经有同名、同一时间的安排。"
        var task = overwriting; task.toReminders = true
        var series = overwriting; series.event.repeatRule = "weekly"
        return again.overwrites == nil && task.overwrites == nil && series.overwrites == nil && overwriting.overwrites == existing
    }
    check("overwrite preference defaults to silent and survives relaunch") {
        var preferences = AppPreferences()
        guard !preferences.confirmBeforeOverwriting else { return false }
        preferences.confirmBeforeOverwriting = true
        return try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(preferences)).confirmBeforeOverwriting
    }
    check("drafts and snapshots stored before overwrite support still decode") {
        let plain = Draft(event: overwriting.event, calendarID: "test")
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as! [String: Any]
        old.removeValue(forKey: "overwriteTarget")
        let restored = try JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: old))
        let snapshot = try JSONDecoder().decode(EventSnapshot.self, from: Data(#"{"title":"a","startLocal":"2030-10-01","endLocal":"2030-10-01","allDay":true,"timeZone":"Asia/Shanghai","location":"","notes":"","calendarID":"c","partOfSeries":false}"#.utf8))
        return restored.overwriteTarget == nil && snapshot.alarms == nil && snapshot.availability == nil
    }
}
