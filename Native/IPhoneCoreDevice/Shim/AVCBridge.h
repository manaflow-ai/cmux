// A tiny Objective-C bridge to AVConference's AVCMediaStreamNegotiator, reached only through the Objective-C runtime
// (NSClassFromString + objc_msgSend) so the shim links nothing from the private framework at build time and binds at
// load like the rest. The negotiator runs entirely in our process with no entitlement (CoreDevice itself does the
// same in-process step before it hands the socket to avconferenced); we use it to produce the SDP-like offer the
// phone needs to start its screen encoder, then read the RTP ourselves. All data is plain CFData/CFDictionary.
#ifndef IU_AVC_BRIDGE_H
#define IU_AVC_BRIDGE_H
#include <CoreFoundation/CoreFoundation.h>

// Creates an AVCMediaStreamNegotiator for the given mode (5 = mirrored screen) with the options dictionary
// (AVCMediaStreamNegotiatorAccessNetworkType, AVCMediaStreamNegotiatorTransportProtocolType). Returns a retained
// handle or NULL if the class or initializer is missing.
void *iu_avc_negotiator_create(long mode, CFDictionaryRef options);

// Generates the negotiator offer and returns it as retained CFData (the caller releases it), or NULL on failure.
CFDataRef iu_avc_negotiator_offer(void *negotiator);

// Applies the phone's answer to the negotiator so it can finalize local config. Returns 1 on success.
int iu_avc_negotiator_set_answer(void *negotiator, CFDataRef answer);

void iu_avc_negotiator_release(void *negotiator);

#endif
