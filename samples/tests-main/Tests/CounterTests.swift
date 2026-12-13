import Testing

@Test func nextAddsOne() {
    #expect(Counter(start: 1).next() == 2)
}

@Test func nextFromZero() {
    #expect(Counter(start: 0).next() == 1)
}
