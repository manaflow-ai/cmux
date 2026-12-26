// First in the Cloud chat page's document (scripts/cloudPage.mjs): lets the client that holds the
// frame give it the host the Mac app is for it (src/mac/CloudChat.tsx), before any page code runs.
window.frameElement.cmuxFrame(window);
