# Shared-data consent for included models, asked in the app's own dialog

- Section: Creation
- Mac sends: page `cloud.inference.consent {title, lines, agree, decline, value}`; the app draws its own dialog, centered in the chat pane, and answers `{answer, ticket?}`. The ticket is reserved on the person's own click of Agree and is good for one `session/set_config_option {configId: cloud_inference, value: agree | agree:team}`
- Phone: none yet; the phone has no Cloud model picker and no included-model row, so nothing there asks for this agreement
- State: missing
- Notes: Phone follow-up: when the phone gets the Cloud model picker, the same agreement in a system alert (decline as the cancel button, Agree only by a tap), recorded with the account's own sign-in so it works with no Mac. An agreement made on the Mac already applies to the account, whichever device starts the chat.
