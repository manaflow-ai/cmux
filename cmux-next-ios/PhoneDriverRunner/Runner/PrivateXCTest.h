// XCTest's private event synthesis, active-app lookup and quiescence switches, wrapped so the Swift side calls
// plain functions. Everything here is looked up at run time: a missing selector returns NO / nil and the Swift
// side falls back to the public API (slower) or answers "unsupported", never crashes the runner.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// One touch path step: press at `offset` seconds, then moves, then lift.
@interface PDTouchStep : NSObject
@property (nonatomic) CGPoint point;
@property (nonatomic) double offset;
/// 0 press down, 1 move, 2 lift up.
@property (nonatomic) NSInteger phase;
+ (instancetype)down:(CGPoint)p at:(double)t;
+ (instancetype)move:(CGPoint)p at:(double)t;
+ (instancetype)up:(CGPoint)p at:(double)t;
@end

@interface PDPrivate : NSObject
/// Whether the private synthesizer is present (else callers use XCUICoordinate).
+ (BOOL)canSynthesize;
/// The display synthesized events go to (-1: XCTest's default).
+ (void)setDisplayID:(long long)displayID;
/// Synthesizes one or more simultaneous touch paths (each an array of PDTouchStep) and waits for delivery.
/// `orientation` is a UIInterfaceOrientation raw value (1 portrait).
+ (BOOL)synthesizeTouchPaths:(NSArray<NSArray<PDTouchStep *> *> *)paths orientation:(NSInteger)orientation error:(NSError **)error;
/// Types text into whatever has keyboard focus.
+ (BOOL)typeText:(NSString *)text charactersPerSecond:(NSUInteger)speed error:(NSError **)error;
/// Presses one key (an XCUIKeyboardKey string or a character) with XCUIKeyModifierFlags, `count` times.
+ (BOOL)typeKey:(NSString *)key modifiers:(NSUInteger)modifiers count:(NSUInteger)count error:(NSError **)error;
/// The side (lock) button.
+ (BOOL)pressLock;
/// Process ids of the apps in front (the first is the one with focus), or empty.
+ (NSArray<NSNumber *> *)activeApplicationPIDs;
/// The bundle id of a running app's pid, or nil.
+ (nullable NSString *)bundleIDForPID:(pid_t)pid;
/// Class names and counts along the active-app lookup, for diagnosing a new iOS.
+ (NSDictionary<NSString *, id> *)diagnostics;
/// Turns off XCTest's wait-for-idle-and-animations before snapshots and events on `application` (an XCUIApplication).
+ (void)disableQuiescence:(id)application;
/// Makes every XCTest wait-for-idle a no-op in this runner (the agent decides when to look; XCTest's idle waits
/// cost seconds on busy screens). Returns how many waits it turned off.
+ (NSInteger)disableQuiescenceEverywhere;
@end

NS_ASSUME_NONNULL_END
