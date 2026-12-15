import Observation

/// Splits a whole-dollar total between people; the first few take the remainder, a dollar each.
func split(_ total: Int, _ people: Int) -> [Int] {
    guard people > 0 else { return [] }
    let base = total / people, extra = total % people
    return (0..<people).map { base + ($0 < extra ? 1 : 0) }
}

@Observable final class TipModel {
    var bill = 0.0
    var tipPercent = 15
    var people = 2

    var perPerson: Double { people > 0 ? bill * (1 + Double(tipPercent) / 100) / Double(people) : 0 }
}
