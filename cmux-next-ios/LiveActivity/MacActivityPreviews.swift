import CmuxMobileSurfaces
import SwiftUI
import WidgetKit

// Every MacActivityFixture state in every place the activity draws: the Lock Screen and the
// Dynamic Island's compact, expanded and minimal views. The integrator's screenshot tour draws
// the same fixtures in the app.

#Preview("Lock Screen", as: .content, using: MacActivityFixture.attributes) {
    MacActivityWidget()
} contentStates: {
    MacActivityFixture.working.state()
    MacActivityFixture.workingMany.state()
    MacActivityFixture.chiefTask.state()
    MacActivityFixture.permission.state()
    MacActivityFixture.question.state()
    MacActivityFixture.questionNoOptions.state()
    MacActivityFixture.severalWaiting.state()
    MacActivityFixture.done.state()
    MacActivityFixture.failed.state()
    MacActivityFixture.previewsOff.state()
    MacActivityFixture.fromService.state()
}

#Preview("Island compact", as: .dynamicIsland(.compact), using: MacActivityFixture.attributes) {
    MacActivityWidget()
} contentStates: {
    MacActivityFixture.working.state()
    MacActivityFixture.workingMany.state()
    MacActivityFixture.chiefTask.state()
    MacActivityFixture.permission.state()
    MacActivityFixture.question.state()
    MacActivityFixture.questionNoOptions.state()
    MacActivityFixture.severalWaiting.state()
    MacActivityFixture.done.state()
    MacActivityFixture.failed.state()
    MacActivityFixture.previewsOff.state()
    MacActivityFixture.fromService.state()
}

#Preview("Island expanded", as: .dynamicIsland(.expanded), using: MacActivityFixture.attributes) {
    MacActivityWidget()
} contentStates: {
    MacActivityFixture.working.state()
    MacActivityFixture.workingMany.state()
    MacActivityFixture.chiefTask.state()
    MacActivityFixture.permission.state()
    MacActivityFixture.question.state()
    MacActivityFixture.questionNoOptions.state()
    MacActivityFixture.severalWaiting.state()
    MacActivityFixture.done.state()
    MacActivityFixture.failed.state()
    MacActivityFixture.previewsOff.state()
    MacActivityFixture.fromService.state()
}

#Preview("Island minimal", as: .dynamicIsland(.minimal), using: MacActivityFixture.attributes) {
    MacActivityWidget()
} contentStates: {
    MacActivityFixture.working.state()
    MacActivityFixture.workingMany.state()
    MacActivityFixture.chiefTask.state()
    MacActivityFixture.permission.state()
    MacActivityFixture.question.state()
    MacActivityFixture.questionNoOptions.state()
    MacActivityFixture.severalWaiting.state()
    MacActivityFixture.done.state()
    MacActivityFixture.failed.state()
    MacActivityFixture.previewsOff.state()
    MacActivityFixture.fromService.state()
}
