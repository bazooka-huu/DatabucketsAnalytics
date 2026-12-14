/// Sorted queue index. Normal append, newest selection, and oldest removal are O(1).
/// Older retries use binary search; occasional middle insertions move bounded storage.
struct OrderedIDs {
    private var values: [UInt64] = []
    private var head = 0

    init(_ ids: [UInt64] = []) { values = ids.sorted() }

    func newest(excluding protected: Set<UInt64>) -> UInt64? {
        values[head...].reversed().first { !protected.contains($0) }
    }

    func oldest(before limit: UInt64, excluding protected: Set<UInt64>) -> UInt64? {
        for id in values[head...] {
            if id >= limit { break }
            if !protected.contains(id) { return id }
        }
        return nil
    }

    mutating func insert(_ id: UInt64) {
        let index = position(id)
        if index == values.count || values[index] != id { values.insert(id, at: index) }
    }

    mutating func remove(_ id: UInt64) {
        let index = position(id)
        guard index < values.count, values[index] == id else { return }
        if index == head {
            head += 1
            if head >= 1024 && head >= values.count / 2 {
                values.removeFirst(head)
                head = 0
            }
        } else { values.remove(at: index) }
    }

    private func position(_ id: UInt64) -> Int {
        if values.last.map({ $0 < id }) ?? true { return values.count }
        var low = head, high = values.count
        while low < high {
            let middle = low + (high - low) / 2
            if values[middle] < id { low = middle + 1 }
            else { high = middle }
        }
        return low
    }
}
