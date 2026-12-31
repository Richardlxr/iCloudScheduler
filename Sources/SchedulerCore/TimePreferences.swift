import Foundation

/// Stable categories shared by the local resolver, the settings editor and correction history.
public enum TimeSlot: String, CaseIterable, Codable, Sendable {
    case earlyMorning, morning, noon, afternoon, evening, lunch, dinner, groupMeeting

    public var label: String {
        switch self {
        case .earlyMorning: "早上"
        case .morning: "上午"
        case .noon: "中午"
        case .afternoon: "下午"
        case .evening: "晚上"
        case .lunch: "午餐"
        case .dinner: "晚餐"
        case .groupMeeting: "组会"
        }
    }

    public var defaultMinute: Int {
        switch self {
        case .earlyMorning: 7 * 60
        case .morning: 9 * 60
        case .noon, .lunch: 12 * 60
        case .afternoon, .groupMeeting: 15 * 60
        case .dinner: 18 * 60 + 30
        case .evening: 20 * 60
        }
    }

    public var range: ClosedRange<Int> {
        switch self {
        case .earlyMorning: 240...659
        case .morning: 300...719
        case .noon, .lunch: 660...839
        case .afternoon: 720...1139
        case .evening, .dinner: 1020...1439
        case .groupMeeting: 0...1439
        }
    }

    public static func slot(for part: DayPart) -> TimeSlot {
        switch part {
        case .earlyMorning: .earlyMorning
        case .morning: .morning
        case .noon: .noon
        case .afternoon: .afternoon
        case .evening: .evening
        }
    }
}

public struct TimePreferences: Codable, Equatable, Sendable {
    struct Observation: Codable, Equatable, Sendable {
        var operationID: UUID
        var minute: Int
    }

    public var learningEnabled = false
    // Optional so pre-existing local profiles keep their clock overrides and observations.
    private var dayPartReminders: Bool?
    public var useDayPartReminders: Bool {
        get { dayPartReminders ?? true }
        set { dayPartReminders = newValue }
    }
    private var overrides: [String: Int] = [:]
    private var samples: [String: [Observation]] = [:]
    public init() {}

    public func override(for slot: TimeSlot) -> Int? {
        guard let value = overrides[slot.rawValue], slot.range.contains(value) else { return nil }
        return value
    }

    public func learned(for slot: TimeSlot) -> Int? {
        guard learningEnabled, let values = samples[slot.rawValue], values.count == 3,
              let value = values.first?.minute, slot.range.contains(value),
              Set(values.map(\.operationID)).count == 3, values.allSatisfy({ $0.minute == value }) else { return nil }
        return value
    }

    public func minutes(for slot: TimeSlot) -> Int {
        override(for: slot) ?? learned(for: slot) ?? slot.defaultMinute
    }

    public mutating func set(_ minute: Int?, for slot: TimeSlot) {
        if let minute, !slot.range.contains(minute) { return }
        overrides[slot.rawValue] = minute
    }

    public mutating func forget(_ slot: TimeSlot) { samples.removeValue(forKey: slot.rawValue) }
    public mutating func forgetAll() { samples.removeAll() }
    public func sampleCount(for slot: TimeSlot) -> Int { samples[slot.rawValue]?.count ?? 0 }

    public mutating func removeObservation(id: UUID) {
        for key in Array(samples.keys) {
            samples[key]?.removeAll { $0.operationID == id }
        }
    }

    /// Count a correction at most once per operation. No event text or place is stored.
    public mutating func observe(slot: TimeSlot, minute: Int, id: UUID) {
        guard learningEnabled, slot.range.contains(minute), override(for: slot) == nil else { return }
        removeObservation(id: id)
        var evidence = samples[slot.rawValue] ?? []
        evidence.append(Observation(operationID: id, minute: minute))
        samples[slot.rawValue] = Array(evidence.suffix(3))
    }

    func slot(for event: ExtractedEvent, part: DayPart?) -> TimeSlot? {
        let text = event.title + " " + event.source
        let general = part.map(TimeSlot.slot)
        var scene: TimeSlot?
        if event.isDeadline != true && !event.isTask {
            if ["晚饭", "晚餐"].contains(where: text.contains) { scene = .dinner }
            else if ["午饭", "午餐"].contains(where: text.contains) { scene = .lunch }
            else if ["吃饭", "聚餐"].contains(where: text.contains) {
                if part == .noon { scene = .lunch }
                else if part == nil || part == .evening { scene = .dinner }
            } else if text.contains("组会") { scene = .groupMeeting }
        }
        guard let scene else { return general }
        if let general {
            guard general.range.contains(minutes(for: scene)) else { return general }
            if override(for: scene) == nil && override(for: general) != nil { return general }
            if override(for: scene) == nil && learned(for: scene) == nil && learned(for: general) != nil { return general }
        }
        return scene
    }

    func explanation(_ slot: TimeSlot) -> String {
        if override(for: slot) != nil { return "按你设置的\(slot.label)时间" }
        if learned(for: slot) != nil { return "按你最近三次调整的\(slot.label)时间" }
        return "按常用的\(slot.label)时段"
    }

    public static func clock(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}
