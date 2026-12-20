# Send Feedback composer (email, message, up to 10 images, posted to cmux.com's feedback route)

- Section: Settings root
- Mac sends: none to the daemon; the Mac app posts `multipart/form-data` to `https://cmux.com/api/feedback` (`web/app/api/feedback/route.ts`), as cmux Classic did
- Phone: Settings root has an inline chat-style composer that posts email, message, app version and build to the same route. It grows to six lines, handles keyboard Return conventions, and shows sending, sent and error states.
- State: supported
- Notes: The iPhone composer accepts up to ten images or videos totaling 4 MiB. An inline warning explains rejected selections. Earlier attachments stay in the draft and a valid message remains sendable. It uses the signed-in account email when available and asks for a reply email when it is missing. Apple HIG references checked: [Text fields](https://developer.apple.com/design/human-interface-guidelines/text-fields) and [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons).
