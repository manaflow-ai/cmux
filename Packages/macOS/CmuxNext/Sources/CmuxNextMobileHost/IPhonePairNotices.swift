public import CmuxNextCompat
public import UserNotifications

extension IPhonePairNotices {
    /// The banner category; Review brings cmux to the front.
    public static func notificationCategory() -> UNNotificationCategory {
        notificationCategory(reviewTitle: IPhoneHostStrings.noticeReview)
    }
}
