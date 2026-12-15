import SwiftUI

struct ContentView: View {
    @State private var model = TipModel()

    var body: some View {
        Form {
            Stepper("Bill: $\(Int(model.bill))", value: $model.bill, in: 0...1000, step: 5)
            Stepper("Tip: \(model.tipPercent)%", value: $model.tipPercent, in: 0...30)
            Stepper("People: \(model.people)", value: $model.people, in: 1...12)
            Text(String(format: "Each pays $%.2f", model.perPerson)).font(.title2)
        }
        .onAppear { model.bill = 100 }
    }
}
