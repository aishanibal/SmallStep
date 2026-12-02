import SwiftUI

/// Shown once on this phone, before sign-in.
struct ConsentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScreenScroll {
            VStack(alignment: .leading, spacing: 12) {
                Text("Before you start").font(.ssTitle).foregroundStyle(Color.ssText).accessibilityAddTraits(.isHeader)
                Text("SmallStep saves the activities you add, the ideas you pick, and whether you did them.").ssBodyText()
                Text("To suggest ideas, your activity names and free time are sent to an AI service. Calendar event names never leave your phone.")
                    .ssBodyText()
                Text("You can skip any idea and stop using the app at any time.").ssBodyText()
            }

            Button("I agree") { Task { await model.acceptConsent() } }
                .buttonStyle(PrimaryButtonStyle())
        }
        .fadeIn()
    }
}
