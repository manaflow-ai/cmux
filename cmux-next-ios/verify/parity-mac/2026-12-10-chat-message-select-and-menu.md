# Chat message text selection and the message menu (an agent's reply selects text; the person's message has Copy, Select Text, Edit and Resend, Share)

- Section: Agent chat
- Mac sends: nothing (local): every message's text selects with a drag; a right-click on a message row, or its More button, opens the message menu (Copy as Plain Text, Edit and Resend, ...)
- Phone: a hold on an agent's reply selects the word with handles and the edit menu (Copy, Look Up, Share); math selects whole (Copy, Share); a hold on the person's own message opens its menu under its time (Copy, Select Text, Edit and Resend, Share, Bookmark, Read Aloud), and Select Text selects it in place. The reply's own actions are its action row (copy, share, retry, More)
- State: works
- Notes: Touch has one gesture for both, so the phone splits it by sender, as ChatGPT's iPhone app does; the Mac keeps drag and right-click. Verified on the simulator (`ChatMessageHoldUITests`, iOS 26.5 and 27.2). Bubbles drawn by SwiftUI (accessibility text sizes, a message with attachments or a reply's quote) open Select Text in a sheet.
