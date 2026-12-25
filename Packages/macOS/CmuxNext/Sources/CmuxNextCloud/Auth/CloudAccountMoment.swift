internal import CmuxNextCompat

/// Who is signed in, and how many sign-outs came before: a sign-out followed by a sign-in of the same person is a
/// change here, though the account reads the same before and after.
package struct CloudAccountMoment: Equatable, Sendable {
    /// ``CloudAuth/accountKey``: the person and the team, nil signed out.
    package var account: String?
    /// The sign-outs that finished so far.
    package var signOuts: Int

    package init(account: String?, signOuts: Int) {
        self.account = account
        self.signOuts = signOuts
    }

    /// Runs `ended` for every end of a sign-in and `began` for every sign-in or switch, one at a time and in order.
    ///
    /// The stream gives the latest value only. While `began` waited on a slow step, a sign-out and a sign-in of the
    /// same person left the same account, so `ended` never ran: the install stayed "signing out", and Cloud stayed
    /// signed out until the app started again (cmux#82252). The count keeps that sign-out.
    ///
    /// - Parameters:
    ///   - moment: Read on the main actor; what it reads is observed.
    ///   - began: Someone is signed in; true when the account changed with no sign-out between.
    ///   - ended: Nobody is signed in, or the sign-in before this one ended.
    @MainActor
    package static func follow(_ moment: @escaping @MainActor @Sendable () -> CloudAccountMoment,
                               began: @MainActor (_ switched: Bool) async -> Void,
                               ended: @MainActor () async -> Void) async {
        var last: CloudAccountMoment?
        for await now in ObservationStream({ CloudAccountMoment(account: moment().account, signOuts: 0) }) {
            let before = last
            last = now
            let missedSignOut = before?.account != nil && before?.signOuts != now.signOuts
            if now.account == nil {
                if before == nil || before?.account != nil { await ended() }
                continue
            }
            if missedSignOut { await ended() }
            await began(!missedSignOut && before?.account != nil && before?.account != now.account)
        }
    }
}
