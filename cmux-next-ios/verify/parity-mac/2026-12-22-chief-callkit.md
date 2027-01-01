# Chief calls in the phone's own call system (CallKit), and Chief calling you

- Section: Chief
- Mac sends: nothing new (its `notify` of a question or permission can ring the phone, PROTOCOL.md "Ringing the phone")
- Phone: Call on Chief's info page, Settings > Chief Calls (Calls from Chief), Siri and the Action Button
- State: partial
- Notes: iPhone only (CallKit). Behind `features.chiefCalls`, DEV builds only. Ringing a suspended app needs a build signed for push and `VOIP_PUSH_ENABLED`; neither is on. A Simulator can't host a system call: ringing, the Lock Screen and the Dynamic Island need an iPhone.
