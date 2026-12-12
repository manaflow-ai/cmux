# CmuxConversation host integration

> This package lives in feat-cmux-next (`Packages/iOS/`), the only copy since
> 2026-11-11. Change it here; the old upstream branch is frozen.


`ConversationPresentationOptions.header` accepts a `ConversationHeaderPresentation`.
The transcript's top and bottom scroll edges are UIKit's own on iOS 26+: the floating
avatar/name header and the composer are `UIScrollEdgeElementContainerInteraction`
containers, and the transcript's safe area reaches the header's bottom, so the soft
edge covers the whole header with or without a conversation background. Nothing
draws a wash, mask or material by hand (`scripts/cmux-next/check-native-scroll-edges.py`);
before iOS 26 the transcript simply stops under the header.
`transcriptTopSpacing` optionally controls the resting gap beneath the header; Chief
keeps the default spacing.
Header controls, safe areas and keyboard layout remain owned by the package.

`onHeaderInfo` replaces the name/avatar details action. `onHeaderAction` receives
the trailing control as a popover anchor, only in the normal state; edit, reply
and selection still close first. Accessibility labels come from the presentation
options. Hosts do not need to inspect private header subviews or replace button
handlers. cmux NEXT's Chief uses these hooks through its path dependency.

`headerActionMenu` turns that trailing control into a page menu: a tap opens
the menu in the normal state (reply, edit and select still close through
their X), and `onHeaderAction` is not called. Unset, the control is the plain
button above.

## Reply with Selection and text size

`onReplyWithSelection` adds "Reply with Selection" to the edit menu of a
bubble's selected text (the long-press menu's Select). It ends the selection
and hands the host a `ConversationSelectionReply`: the message id and the
selected words, trimmed. `markdownQuote` writes them as the Mac's quote
("> " before each line, then an empty line). A host usually answers with
`beginReply(toMessageID:prefix:)`, which opens that message's reply as the
long-press Reply does and puts the quote at the start of the composer, before
anything already typed. Unset, the menu is the system's alone.

`textSize` (a `ConversationTextSize`, one per Dynamic Type category) draws
the conversation at that size instead of the person's own: the controller's
traits carry it and every row re-measures as for a Dynamic Type change. The
theme's fonts follow the conversation in front; one under a sheet or a push
re-measures when it is in front again.
`stepped(by:)` and `percent(of:)` give a host Zoom In, Zoom Out and Actual
Size. nil, the default, follows the system.

## Chat Colors

`bubbleColors` (a `ConversationBubbleColors`: my bubbles' fill and text,
theirs) draws this conversation's bubbles in the colours a person picked for
it, as the Mac's Chat Colors… does. A fill without a text colour gets white or
black text, whichever reads on it; a chosen fill drops Messages' blue gradient
(mine) or the background-tinted grey (theirs). The colours follow the
conversation in front, like `textSize`. nil, the default, keeps Messages'
colours. `sentSwatches` and `receivedSwatches` are the Mac's swatches.
