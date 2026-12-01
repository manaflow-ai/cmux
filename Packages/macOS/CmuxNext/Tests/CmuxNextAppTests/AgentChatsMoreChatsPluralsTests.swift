@testable import CmuxNextAgentLanes
import Foundation
import Testing

    @Test(arguments: [(1, "1 more chat. Type to search."), (2, "2 more chats. Type to search."),
                      (2_999, "2,999 more chats. Type to search.")])

    /// Russian has its own one, few and many forms.
    @Test(arguments: [(1, "Ещё 1 чат. Начните вводить для поиска."), (3, "Ещё 3 чата. Начните вводить для поиска."),
                      (5, "Ещё 5 чатов. Начните вводить для поиска.")])
}
