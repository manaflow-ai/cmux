# Videos in Chief (Home's composer: attach a video, its poster and length in the bubble, play it)

- Section: Chief
- Mac sends: daemon `conversation-attachment-upload {op: begin, mime_type: video/*, duration_ms, width, height, poster: {sha256, byte_count, mime_type}}`, the `original` and `poster` pieces, then `message.send` with an `attachment` part naming the poster; a received video reads `conversation-attachment-read {variant: poster}` with the page and its `original` when played
- Phone: Chief's Photos drawer, its full picker (drag up), New Message's picker and Files take videos; the card shows the length and a progress ring while the video is made ready (video and audio tracks only, location removed; one 720p copy over 100 MB, refused with Video Too Large when still over); the bubble draws the poster with a play disc and the length, a tap plays it full screen
- State: works
- Notes: verified in the simulator with seeded sample videos (`ChiefVideoUITests`, `ChiefVideoTests`, `ConversationVideoTests`); the Mac's Chief gives its turn the poster frame as an image and the video as a file (optchat-chief `images.rs`, `files.rs`), and its turn keeps cmux's `video_info` and `video_frames` to look at the rest of the frames, as an agent chat does. The Cloud Chief takes no files or videos yet: a video sent there fails visibly, as a file does
