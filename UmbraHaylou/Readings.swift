import Foundation
import SQLite3

enum Metric: Int, CaseIterable {
    case bpm, steps, battery
    var label: String { ["BPM", "Passos", "Bateria (%)"][rawValue] }
}

struct Reading {
    let metric: Metric
    let value: Int
    let date: Date
}

// Usado também pelos atalhos, sem iniciar o Bluetooth.
final class Readings {
    static let shared = Readings()
    private var db: OpaquePointer?
    private static let insert = "INSERT INTO readings(kind,value,time) VALUES(?,?,?)"
    private static let latest = "SELECT kind,value,time FROM readings WHERE kind=? AND time BETWEEN ? AND ? ORDER BY time DESC,rowid DESC LIMIT 1"
    private static let history = "SELECT kind,value,time FROM readings ORDER BY time,rowid"

    init(file: URL? = nil) {
        do {
            let url = try file ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true).appendingPathComponent("saude.sqlite")
            guard sqlite3_open(url.path, &db) == SQLITE_OK else { return }
            sqlite3_busy_timeout(db, 3000)
            sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS readings(kind INTEGER NOT NULL,value INTEGER NOT NULL,time REAL NOT NULL); CREATE INDEX IF NOT EXISTS metric_time ON readings(kind,time)", nil, nil, nil)
        } catch { NSLog("Histórico: %@", error.localizedDescription) }
    }

    deinit { sqlite3_close(db) }

    func append(_ reading: Reading) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, Self.insert, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(reading.metric.rawValue))
        sqlite3_bind_int64(stmt, 2, Int64(reading.value))
        sqlite3_bind_double(stmt, 3, reading.date.timeIntervalSince1970)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func row(_ stmt: OpaquePointer?) -> Reading? {
        guard let metric = Metric(rawValue: Int(sqlite3_column_int(stmt, 0))) else { return nil }
        return Reading(metric: metric, value: Int(sqlite3_column_int64(stmt, 1)),
                       date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)))
    }

    func last(_ metric: Metric, since: Date = .distantPast, until: Date = .distantFuture) -> Reading? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, Self.latest, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(metric.rawValue))
        sqlite3_bind_double(stmt, 2, since.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 3, until.timeIntervalSince1970)
        return sqlite3_step(stmt) == SQLITE_ROW ? row(stmt) : nil
    }

    func average(at date: Date, calendar: Calendar = .current) -> Double? {
        var total = 0
        for offset in 1...7 {
            guard let end = calendar.date(byAdding: .day, value: -offset, to: date),
                  let sample = last(.steps, since: max(calendar.startOfDay(for: end),
                                   end.addingTimeInterval(-900)), until: end) else { return nil }
            total += sample.value
        }
        return Double(total) / 7
    }

    func export() throws -> URL {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, Self.history, -1, &stmt, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_finalize(stmt) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Saude-\(UUID()).csv")
        let formatter = ISO8601DateFormatter()
        var csv = "data_hora,medida,valor\r\n"
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            if let sample = row(stmt) {
                csv += "\(formatter.string(from: sample.date)),\(sample.metric.label),\(sample.value)\r\n"
            }
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
        try csv.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
