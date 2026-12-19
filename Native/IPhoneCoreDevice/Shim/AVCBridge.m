#import "AVCBridge.h"
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

// AVCMediaStreamNegotiator is an AVConference (Apple private framework) Objective-C class. We touch it only through
// the runtime, so the dylib declares no dependency on it; the host dlopens AVConference (or it is already resident)
// before this runs. initWithMode:options:error: and createOffer/setAnswer:withError: are the same calls CoreDevice's
// own MediaStreamAVC makes in-process (seen in the os_log trace of our own process).

void *iu_avc_negotiator_create(long mode, CFDictionaryRef options) {
    Class cls = NSClassFromString(@"AVCMediaStreamNegotiator");
    if (!cls) return NULL;
    SEL alloc = NSSelectorFromString(@"alloc");
    id (*allocMsg)(Class, SEL) = (void *)objc_msgSend;
    id obj = allocMsg(cls, alloc);
    if (!obj) return NULL;
    SEL initSel = NSSelectorFromString(@"initWithMode:options:error:");
    if (![obj respondsToSelector:initSel]) return NULL;
    NSError *error = nil;
    id (*initMsg)(id, SEL, long, id, NSError **) = (void *)objc_msgSend;
    id neg = initMsg(obj, initSel, mode, (__bridge id)options, &error);
    if (!neg) return NULL;
    return (void *)CFBridgingRetain(neg);
}

CFDataRef iu_avc_negotiator_offer(void *negotiator) {
    if (!negotiator) return NULL;
    id neg = (__bridge id)negotiator;
    SEL createSel = NSSelectorFromString(@"createOffer");
    if ([neg respondsToSelector:createSel]) {
        // createOffer returns a BOOL or the data depending on the build; call it to populate the offer, ignore return.
        void (*createMsg)(id, SEL) = (void *)objc_msgSend;
        createMsg(neg, createSel);
    }
    SEL offerSel = NSSelectorFromString(@"offer");
    if (![neg respondsToSelector:offerSel]) return NULL;
    id (*offerMsg)(id, SEL) = (void *)objc_msgSend;
    id offer = offerMsg(neg, offerSel);
    if (![offer isKindOfClass:[NSData class]]) return NULL;
    return (CFDataRef)CFBridgingRetain(offer);
}

int iu_avc_negotiator_set_answer(void *negotiator, CFDataRef answer) {
    if (!negotiator || !answer) return 0;
    id neg = (__bridge id)negotiator;
    SEL sel = NSSelectorFromString(@"setAnswer:withError:");
    if (![neg respondsToSelector:sel]) return 0;
    NSError *error = nil;
    BOOL (*msg)(id, SEL, id, NSError **) = (void *)objc_msgSend;
    BOOL ok = msg(neg, sel, (__bridge id)answer, &error);
    return ok ? 1 : 0;
}

void iu_avc_negotiator_release(void *negotiator) {
    if (negotiator) CFBridgingRelease(negotiator);
}
