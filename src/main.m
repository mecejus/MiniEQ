// MiniEQ: system-wide EQ that lives in the menu bar. No windows, no audio driver.
//
//   apps -> process tap (mutes the original) -> AVAudioUnitEQ -> real output device
//
// The EQ is configured exactly as eqMac 1.9.2 configures its Basic/Advanced equalizer:
// AVAudioUnitEQ, parametric bands, bandwidth 1.0 octave, no limiter.

#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <Cocoa/Cocoa.h>
#import <ServiceManagement/ServiceManagement.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#import <stdatomic.h>

static const AVAudioFrameCount kMaxFrames = 8192;
static const NSTimeInterval kIdleStopDelay = 5; // let the audio hardware (and the Mac) sleep

// MARK: - Realtime state (only changed while IO is stopped)

static AVAudioEngineManualRenderingBlock gRender;
static float gIn[2][8192], gOut[2][8192];
static AudioBufferList *gInList, *gOutList;
static atomic_bool gHeardAudio;
static bool gPlay; // false: only listen, the original sound is still playing by itself

// The latest samples, for the live display. A torn read only affects one frame of the drawing.
enum { kRing = 16384 };
static float gRing[kRing];
static _Atomic uint32_t gRingAt;
static double gRingRate = 48000;

static inline void setListFrames(AudioBufferList *l, UInt32 frames) {
    for (UInt32 i = 0; i < 2; i++) l->mBuffers[i].mDataByteSize = frames * sizeof(float);
}

static OSStatus ioProc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                       const AudioTimeStamp *inTime, AudioBufferList *out, const AudioTimeStamp *outTime, void *ctx) {
    for (UInt32 b = 0; b < out->mNumberBuffers; b++)
        if (out->mBuffers[b].mData) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    if (!in->mNumberBuffers || !out->mNumberBuffers) return noErr;

    // The tap is always the last input stream of the aggregate device.
    const AudioBuffer *tap = &in->mBuffers[in->mNumberBuffers - 1];
    UInt32 ch = tap->mNumberChannels;
    if (!tap->mData || !ch) return noErr;
    UInt32 frames = tap->mDataByteSize / (ch * sizeof(float));
    if (!frames || frames > kMaxFrames) return noErr;

    const float *src = tap->mData;
    float peak = 0;
    for (UInt32 f = 0; f < frames; f++) {
        gIn[0][f] = src[f * ch];
        gIn[1][f] = src[f * ch + (ch > 1 ? 1 : 0)];
        peak = fmaxf(peak, fabsf(gIn[0][f]) + fabsf(gIn[1][f]));
    }
    if (peak > 0) atomic_store_explicit(&gHeardAudio, true, memory_order_relaxed);

    if (gPlay) {
        setListFrames(gInList, frames);
        setListFrames(gOutList, frames);
        OSStatus err = noErr;
        if (gRender(frames, gOutList, &err) != AVAudioEngineManualRenderingStatusSuccess) return noErr;
    }
    float (*shown)[8192] = gPlay ? gOut : gIn;
    uint32_t at = atomic_load_explicit(&gRingAt, memory_order_relaxed);
    for (UInt32 f = 0; f < frames; f++) gRing[(at + f) % kRing] = 0.5f * (shown[0][f] + shown[1][f]);
    atomic_store_explicit(&gRingAt, at + frames, memory_order_release);
    if (!gPlay) return noErr;

    // Write to the first two output channels, however the device lays them out.
    UInt32 total = 0, channel = 0;
    for (UInt32 b = 0; b < out->mNumberBuffers; b++) total += out->mBuffers[b].mNumberChannels;
    for (UInt32 b = 0; b < out->mNumberBuffers && channel < 2; b++) {
        AudioBuffer *buf = &out->mBuffers[b];
        UInt32 n = buf->mNumberChannels;
        if (!buf->mData || !n) continue;
        UInt32 count = MIN(frames, buf->mDataByteSize / (n * (UInt32)sizeof(float)));
        float *dst = buf->mData;
        for (UInt32 c = 0; c < n && channel < 2; c++, channel++)
            for (UInt32 f = 0; f < count; f++)
                dst[f * n + c] = total == 1 ? 0.5f * (gOut[0][f] + gOut[1][f]) : gOut[channel][f];
    }
    return noErr;
}

// MARK: - Core Audio helpers

static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s, AudioObjectPropertyScope scope) {
    return (AudioObjectPropertyAddress){s, scope, kAudioObjectPropertyElementMain};
}
static UInt32 getU32(AudioObjectID o, AudioObjectPropertySelector s) {
    AudioObjectPropertyAddress a = addr(s, kAudioObjectPropertyScopeGlobal);
    UInt32 v = 0, size = sizeof v;
    return AudioObjectGetPropertyData(o, &a, 0, NULL, &size, &v) ? 0 : v;
}
static double getRate(AudioObjectID o) {
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
    Float64 v = 0; UInt32 size = sizeof v;
    return AudioObjectGetPropertyData(o, &a, 0, NULL, &size, &v) ? 0 : v;
}
static NSString *getString(AudioObjectID o, AudioObjectPropertySelector s) {
    AudioObjectPropertyAddress a = addr(s, kAudioObjectPropertyScopeGlobal);
    CFStringRef v = NULL; UInt32 size = sizeof v;
    return AudioObjectGetPropertyData(o, &a, 0, NULL, &size, &v) ? nil : CFBridgingRelease(v);
}
static NSArray<NSNumber *> *getObjects(AudioObjectID o, AudioObjectPropertySelector s) {
    AudioObjectPropertyAddress a = addr(s, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(o, &a, 0, NULL, &size) || !size) return @[];
    NSMutableData *d = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(o, &a, 0, NULL, &size, d.mutableBytes)) return @[];
    NSMutableArray *r = [NSMutableArray array];
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID); i++) [r addObject:@(((AudioObjectID *)d.bytes)[i])];
    return r;
}
static AudioObjectID ownProcessObject(void) {
    AudioObjectPropertyAddress a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal);
    pid_t pid = getpid();
    AudioObjectID v = kAudioObjectUnknown; UInt32 size = sizeof v;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof pid, &pid, &size, &v);
    return v;
}

// MARK: - MiniEQ

@interface MiniEQ : NSObject
@property NSDictionary *config;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL watching; // keep listening for the live display even when the EQ is off
- (void)start;
- (void)stopIO;
- (void)applyGains; // after changing config: update the running EQ without a gap
@end

@implementation MiniEQ {
    AVAudioEngine *_engine;
    AVAudioUnitEQ *_eqUnit;
    AudioObjectID _tap, _aggregate, _output;
    AudioDeviceIOProcID _proc;
    BOOL _muting, _retryPending;
    NSMutableDictionary<NSNumber *, id> *_processListeners;
    NSUInteger _idleToken;
}

- (void)start {
    _processListeners = [NSMutableDictionary dictionary];
    __weak MiniEQ *weak = self;
    AudioObjectPropertyAddress a = addr(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal);
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, dispatch_get_main_queue(),
                                        ^(UInt32 n, const AudioObjectPropertyAddress *p) { [weak restart]; });
    a = addr(kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal);
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, dispatch_get_main_queue(),
                                        ^(UInt32 n, const AudioObjectPropertyAddress *p) { [weak watchProcesses]; });
    // Once real audio has come through the tap we know we have permission, so it is safe to mute the
    // original. Until then the original keeps playing, so a missing permission never means silence.
    NSTimer *heard = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
        if (!atomic_load(&gHeardAudio)) return;
        [t invalidate];
        NSLog(@"Receiving system audio");
        [weak restart];
    }];
    [NSRunLoop.mainRunLoop addTimer:heard forMode:NSRunLoopCommonModes]; // also while the menu is open
    [self watchProcesses];
}

// Run only while some app is playing, otherwise we would keep the audio hardware and the Mac awake.
- (void)watchProcesses {
    NSArray *current = getObjects(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList);
    // IsRunningOutput can be read but never sends notifications (macOS 27.2), so listen to IsRunning instead.
    AudioObjectPropertyAddress a = addr(kAudioProcessPropertyIsRunning, kAudioObjectPropertyScopeGlobal);
    __weak MiniEQ *weak = self;
    for (NSNumber *p in _processListeners.allKeys)
        if (![current containsObject:p]) [_processListeners removeObjectForKey:p];
    for (NSNumber *p in current) {
        if (_processListeners[p]) continue;
        AudioObjectPropertyListenerBlock block = ^(UInt32 n, const AudioObjectPropertyAddress *x) { [weak update]; };
        if (AudioObjectAddPropertyListenerBlock(p.unsignedIntValue, &a, dispatch_get_main_queue(), block) == noErr)
            _processListeners[p] = block;
    }
    [self update];
}

- (BOOL)anyonePlaying {
    AudioObjectID own = ownProcessObject();
    for (NSNumber *p in getObjects(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList))
        if (p.unsignedIntValue != own && getU32(p.unsignedIntValue, kAudioProcessPropertyIsRunningOutput)) return YES;
    return NO;
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    [self restart];
}

- (void)setWatching:(BOOL)watching {
    _watching = watching;
    if (!self.enabled) [self restart];
}

- (void)update {
    NSUInteger token = ++_idleToken;
    if (!self.enabled && !self.watching) return;
    if ([self anyonePlaying]) {
        if (!_proc) [self startIO];
    } else if (_proc) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kIdleStopDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (token == self->_idleToken && ![self anyonePlaying]) [self stopIO];
        });
    }
}

- (void)restart {
    [self stopIO];
    [self update];
}

- (void)retryLater:(NSString *)why status:(OSStatus)s {
    NSLog(@"%@ (error %d), retrying in 3 s", why, (int)s);
    [self stopIO];
    if (_retryPending) return;
    _retryPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        self->_retryPending = NO;
        [self update];
    });
}

- (void)stopIO {
    if (_proc) {
        AudioDeviceStop(_aggregate, _proc);
        AudioDeviceDestroyIOProcID(_aggregate, _proc);
        NSLog(@"Stopped");
    }
    if (_aggregate) AudioHardwareDestroyAggregateDevice(_aggregate);
    if (_tap) AudioHardwareDestroyProcessTap(_tap);
    if (_output) [self watchRate:NO];
    _proc = NULL; _aggregate = _tap = _output = 0;
    [_engine stop];
    _engine = nil; _eqUnit = nil; gRender = nil;
}

- (void)applyGains {
    NSArray<NSDictionary *> *bands = self.config[@"bands"];
    _eqUnit.globalGain = [self.config[@"globalGain"] floatValue];
    for (NSUInteger i = 0; i < _eqUnit.bands.count && i < bands.count; i++) _eqUnit.bands[i].gain = [bands[i][@"gain"] floatValue];
}

static OSStatus rateChanged(AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a, void *ctx) {
    MiniEQ *me = (__bridge MiniEQ *)ctx;
    dispatch_async(dispatch_get_main_queue(), ^{ [me restart]; });
    return noErr;
}
- (void)watchRate:(BOOL)on {
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
    if (on) AudioObjectAddPropertyListener(_output, &a, rateChanged, (__bridge void *)self);
    else AudioObjectRemovePropertyListener(_output, &a, rateChanged, (__bridge void *)self);
}

- (AVAudioUnitEQ *)makeEQ {
    NSArray<NSDictionary *> *bands = self.config[@"bands"];
    AVAudioUnitEQ *eq = [[AVAudioUnitEQ alloc] initWithNumberOfBands:bands.count];
    eq.globalGain = [self.config[@"globalGain"] floatValue];
    [bands enumerateObjectsUsingBlock:^(NSDictionary *b, NSUInteger i, BOOL *stop) {
        AVAudioUnitEQFilterParameters *p = eq.bands[i];
        p.filterType = AVAudioUnitEQFilterTypeParametric;
        p.bandwidth = b[@"bandwidth"] ? [b[@"bandwidth"] floatValue] : 1.0f;
        p.frequency = [b[@"frequency"] floatValue];
        p.gain = [b[@"gain"] floatValue];
        p.bypass = NO;
    }];
    return eq;
}

- (BOOL)makeEngineAtRate:(double)rate {
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    _engine = [AVAudioEngine new];
    NSError *err;
    if (![_engine enableManualRenderingMode:AVAudioEngineManualRenderingModeRealtime format:fmt
                          maximumFrameCount:kMaxFrames error:&err]) { NSLog(@"%@", err); return NO; }
    [_engine.inputNode setManualRenderingInputPCMFormat:fmt inputBlock:^const AudioBufferList *(AVAudioFrameCount n) {
        return gInList;
    }];
    AVAudioUnitEQ *eq = _eqUnit = [self makeEQ];
    [_engine attachNode:eq];
    [_engine connect:_engine.inputNode to:eq format:fmt];
    [_engine connect:eq to:_engine.outputNode format:fmt];
    if (![_engine startAndReturnError:&err]) { NSLog(@"%@", err); return NO; }
    gRender = _engine.manualRenderingBlock;
    return YES;
}

- (void)startIO {
    AudioObjectID output = getU32(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice);
    if (self.config[@"device"]) // optional: pin to one device UID instead of following the default output
        for (NSNumber *d in getObjects(kAudioObjectSystemObject, kAudioHardwarePropertyDevices))
            if ([getString(d.unsignedIntValue, kAudioDevicePropertyDeviceUID) isEqual:self.config[@"device"]]) output = d.unsignedIntValue;
    if (!output) return;
    NSString *uid = getString(output, kAudioDevicePropertyDeviceUID), *name = getString(output, kAudioObjectPropertyName);
    if ([getString(output, kAudioObjectPropertyManufacturer) containsString:@"Bitgapp"]) {
        NSLog(@"eqMac is active, staying out of the way until it quits");
        return;
    }
    AudioObjectID own = ownProcessObject();
    if (!own) { [self retryLater:@"Own audio process not registered yet" status:0]; return; } // would feed back
    _output = output;
    [self watchRate:YES];
    gPlay = _muting = self.enabled && atomic_load(&gHeardAudio);

    CATapDescription *desc = [[CATapDescription alloc] initExcludingProcesses:@[@(own)] andDeviceUID:uid withStream:0];
    desc.name = @"MiniEQ";
    desc.privateTap = YES;
    desc.muteBehavior = _muting ? CATapMutedWhenTapped : CATapUnmuted;
    OSStatus s = AudioHardwareCreateProcessTap(desc, &_tap);
    if (s) { [self retryLater:@"Could not create the audio tap" status:s]; return; }

    NSDictionary *agg = @{
        @kAudioAggregateDeviceNameKey: @"MiniEQ",
        @kAudioAggregateDeviceUIDKey: [@"MiniEQ-" stringByAppendingString:NSUUID.UUID.UUIDString],
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceMainSubDeviceKey: uid,
        @kAudioAggregateDeviceSubDeviceListKey: @[@{@kAudioSubDeviceUIDKey: uid}],
        @kAudioAggregateDeviceTapListKey: @[@{@kAudioSubTapUIDKey: desc.UUID.UUIDString, @kAudioSubTapDriftCompensationKey: @YES}],
    };
    s = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg, &_aggregate);
    if (s) { [self retryLater:@"Could not create the aggregate device" status:s]; return; }

    double rate = getRate(_aggregate) ?: getRate(output);
    gRingRate = rate;
    if (![self makeEngineAtRate:rate]) { [self retryLater:@"Could not start the EQ" status:0]; return; }
    s = AudioDeviceCreateIOProcID(_aggregate, ioProc, NULL, &_proc);
    if (!s) { [self ignoreMicrophones]; s = AudioDeviceStart(_aggregate, _proc); }
    if (s) { [self retryLater:@"Could not start audio" status:s]; return; }
    NSLog(@"Running on %@ at %.0f Hz%@", name, rate, _muting ? @"" : self.enabled ? @" (waiting for system audio)" : @" (display only)");
}

// Headsets can expose a mic on the same device: switch off every input stream except the tap (the last one).
- (void)ignoreMicrophones {
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(_aggregate, &a, 0, NULL, &size) || !size) return;
    AudioHardwareIOProcStreamUsage *u = calloc(1, size);
    u->mIOProc = (void *)_proc;
    if (!AudioObjectGetPropertyData(_aggregate, &a, 0, NULL, &size, u) && u->mNumberStreams > 1) {
        for (UInt32 i = 0; i + 1 < u->mNumberStreams; i++) u->mStreamIsOn[i] = 0;
        AudioObjectSetPropertyData(_aggregate, &a, 0, NULL, size, u);
    }
    free(u);
}
@end

static AudioBufferList *makeList(float b[2][8192]) {
    AudioBufferList *l = calloc(1, sizeof(AudioBufferList) + sizeof(AudioBuffer));
    l->mNumberBuffers = 2;
    for (int i = 0; i < 2; i++) l->mBuffers[i] = (AudioBuffer){1, 8192 * sizeof(float), b[i]};
    return l;
}

// MARK: - Menu bar app

static NSString *supportFile(NSString *name) {
    return [[@"~/Library/Application Support/MiniEQ" stringByExpandingTildeInPath] stringByAppendingPathComponent:name];
}

static void saveJSON(id object, NSString *name) {
    NSError *err;
    NSData *d = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&err];
    if (![d writeToFile:supportFile(name) options:NSDataWritingAtomic error:&err]) NSLog(@"Could not save %@: %@", name, err);
}

static NSDictionary *loadConfig(NSString **problem) {
    NSString *path = supportFile(@"config.json");
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) { // first launch: start from the bundled settings
        [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                                withIntermediateDirectories:YES attributes:nil error:nil];
        [NSFileManager.defaultManager copyItemAtPath:[NSBundle.mainBundle pathForResource:@"config" ofType:@"json"] toPath:path error:nil];
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    NSError *err;
    NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&err] : nil;
    if ([cfg isKindOfClass:NSDictionary.class] && [cfg[@"bands"] isKindOfClass:NSArray.class] && [cfg[@"bands"] count]) return cfg;
    *problem = [NSString stringWithFormat:@"%@\n\n%@", path, err.localizedDescription ?: @"The file is missing or has no bands."];
    return nil;
}

static BOOL isDark(NSView *v) {
    return [v.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] == NSAppearanceNameDarkAqua;
}

// The EQ as one curve through a point per band. Drag a point up or down; double-click it to reset it to 0.
@interface CurveView : NSView
@property (nonatomic) NSArray<NSDictionary *> *bands;
@property BOOL dimmed;
@property (copy) void (^changed)(NSArray<NSDictionary *> *bands);
- (void)tick; // advance the live display by one frame
@end

enum { kPoints = 116, kFFTLog = 12, kFFT = 1 << kFFTLog };

@implementation CurveView {
    NSInteger _active; // the point under the mouse, or -1
    BOOL _dragging;
    float _levels[kPoints]; // live spectrum, 0...1 from left to right
    uint32_t _lastAt;
    int _still;
}
static const double kMaxGain = 24;
static const CGFloat kSide = 30, kTop = 30, kBottom = 30, kKnob = 7;

- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        _active = -1;
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited
            | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
    }
    return self;
}

- (CGFloat)yForGain:(double)g {
    CGFloat h = self.bounds.size.height - kTop - kBottom;
    return kBottom + h * (MAX(-kMaxGain, MIN(kMaxGain, g)) + kMaxGain) / (2 * kMaxGain);
}
- (double)gainForY:(CGFloat)y {
    CGFloat h = self.bounds.size.height - kTop - kBottom;
    double g = (y - kBottom) / h * 2 * kMaxGain - kMaxGain;
    return round(MAX(-kMaxGain, MIN(kMaxGain, g)) * 10) / 10;
}
- (NSPoint)point:(NSInteger)i {
    CGFloat step = (self.bounds.size.width - 2 * kSide) / MAX(1, (NSInteger)self.bands.count - 1);
    return NSMakePoint(kSide + step * i, [self yForGain:[self.bands[i][@"gain"] doubleValue]]);
}
- (NSInteger)bandAt:(NSPoint)p { // each point owns the whole column around it
    CGFloat step = (self.bounds.size.width - 2 * kSide) / MAX(1, (NSInteger)self.bands.count - 1);
    return MAX(0, MIN((NSInteger)self.bands.count - 1, (NSInteger)lround((p.x - kSide) / step)));
}

// Smooth curve through every point that never overshoots them (monotone cubic interpolation).
- (NSBezierPath *)curve {
    NSInteger n = self.bands.count;
    CGFloat *d = calloc(n + 1, sizeof *d), *m = calloc(n + 1, sizeof *m);
    for (NSInteger i = 0; i + 1 < n; i++) d[i] = ([self point:i + 1].y - [self point:i].y) / ([self point:i + 1].x - [self point:i].x);
    for (NSInteger i = 1; i + 1 < n; i++) m[i] = d[i - 1] * d[i] <= 0 ? 0 : 2 * d[i - 1] * d[i] / (d[i - 1] + d[i]);
    NSBezierPath *p = [NSBezierPath bezierPath];
    NSPoint first = [self point:0], last = [self point:n - 1];
    [p moveToPoint:NSMakePoint(0, first.y)];
    [p lineToPoint:first];
    for (NSInteger i = 0; i + 1 < n; i++) {
        NSPoint a = [self point:i], b = [self point:i + 1];
        CGFloat t = (b.x - a.x) / 3;
        [p curveToPoint:b controlPoint1:NSMakePoint(a.x + t, a.y + m[i] * t) controlPoint2:NSMakePoint(b.x - t, b.y - m[i + 1] * t)];
    }
    [p lineToPoint:NSMakePoint(self.bounds.size.width, last.y)];
    free(d); free(m);
    return p;
}

// MARK: Live spectrum

- (double)frequencyAt:(CGFloat)x {
    double lo = [self.bands.firstObject[@"frequency"] doubleValue], hi = [self.bands.lastObject[@"frequency"] doubleValue];
    return lo * pow(hi / lo, (x - kSide) / (self.bounds.size.width - 2 * kSide));
}

- (void)tick {
    static FFTSetup setup;
    static float window[kFFT];
    if (!setup) {
        setup = vDSP_create_fftsetup(kFFTLog, kFFTRadix2);
        vDSP_hann_window(window, kFFT, vDSP_HANN_DENORM);
    }
    uint32_t at = atomic_load_explicit(&gRingAt, memory_order_acquire);
    _still = at == _lastAt ? _still + 1 : 0;
    _lastAt = at;

    float amp[kFFT / 2] = {0};
    if (_still < 6) { // otherwise nothing is playing: let the wave sink
        float x[kFFT], re[kFFT / 2], im[kFFT / 2];
        for (int i = 0; i < kFFT; i++) x[i] = gRing[(at - kFFT + i) % kRing] * window[i];
        DSPSplitComplex z = {re, im};
        vDSP_ctoz((DSPComplex *)x, 2, &z, 1, kFFT / 2);
        vDSP_fft_zrip(setup, &z, 1, kFFTLog, kFFTDirection_Forward);
        im[0] = 0;
        vDSP_zvabs(&z, 1, amp, 1, kFFT / 2);
    }
    float target[kPoints], highest = 0;
    CGFloat dx = self.bounds.size.width / (kPoints - 1);
    for (int p = 0; p < kPoints; p++) {
        double f = [self frequencyAt:p * dx], perBin = gRingRate / kFFT;
        double lo = [self frequencyAt:(p - 0.5) * dx] / perBin, hi = [self frequencyAt:(p + 0.5) * dx] / perBin;
        float a = 0;
        if (hi < kFFT / 2 - 1) {
            int b = (int)(f / perBin);
            a = amp[b] + (amp[b + 1] - amp[b]) * (float)(f / perBin - b);
            for (b = (int)ceil(lo); b <= hi; b++) a = MAX(a, amp[b]);
        }
        // -75...-10 dB fills the height. +3 dB per octave, because music naturally falls off towards the treble.
        double db = 20 * log10(a / (kFFT / 2) + 1e-9) + 3 * log2(f / 1000);
        target[p] = MAX(0, MIN(1, (db + 75) / 65));
    }
    for (int pass = 0; pass < 2; pass++) { // soften
        float prev = target[0];
        for (int p = 1; p + 1 < kPoints; p++) {
            float here = target[p];
            target[p] = 0.25f * prev + 0.5f * here + 0.25f * target[p + 1];
            prev = here;
        }
    }
    BOOL wasVisible = NO;
    for (int p = 0; p < kPoints; p++) { // rise fast, fall slowly
        wasVisible |= _levels[p] > 0;
        _levels[p] += (target[p] - _levels[p]) * (target[p] > _levels[p] ? 0.45f : 0.12f);
        if (_levels[p] < 0.002f) _levels[p] = 0;
        highest = MAX(highest, _levels[p]);
    }
    if (highest > 0 || wasVisible) self.needsDisplay = YES;
}

- (NSBezierPath *)spectrum {
    CGFloat width = self.bounds.size.width, h = self.bounds.size.height - kTop - kBottom + 10, dx = width / (kPoints - 1);
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(0, kBottom + h * _levels[0])];
    for (int i = 1; i < kPoints; i++) { // curve from midpoint to midpoint, bending towards each point
        NSPoint a = NSMakePoint((i - 1) * dx, kBottom + h * _levels[i - 1]), b = NSMakePoint(i * dx, kBottom + h * _levels[i]);
        NSPoint mid = NSMakePoint((a.x + b.x) / 2, (a.y + b.y) / 2), from = p.currentPoint;
        [p curveToPoint:mid controlPoint1:NSMakePoint((from.x + 2 * a.x) / 3, (from.y + 2 * a.y) / 3)
            controlPoint2:NSMakePoint((mid.x + 2 * a.x) / 3, (mid.y + 2 * a.y) / 3)];
    }
    [p lineToPoint:NSMakePoint(width, kBottom + h * _levels[kPoints - 1])];
    return p;
}

static void drawText(NSString *text, NSPoint center, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSDictionary *a = @{NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:size weight:weight], NSForegroundColorAttributeName: color};
    NSSize s = [text sizeWithAttributes:a];
    [text drawAtPoint:NSMakePoint(center.x - s.width / 2, center.y - s.height / 2) withAttributes:a];
}

- (void)drawRect:(NSRect)dirty {
    CGFloat width = self.bounds.size.width, zero = [self yForGain:0];
    // White when on, gray when off (black instead of white on a light background, where white would be invisible).
    BOOL dark = isDark(self);
    NSColor *tint = self.dimmed ? [NSColor colorWithWhite:dark ? 0.45 : 0.65 alpha:1] : [NSColor colorWithWhite:dark ? 1 : 0.1 alpha:1];

    for (int g = -24; g <= 24; g += 12) { // grid
        [[NSColor.labelColor colorWithAlphaComponent:g ? 0.07 : 0.2] set];
        NSRectFillUsingOperation(NSMakeRect(0, round([self yForGain:g]), width, 1), NSCompositingOperationSourceOver);
    }

    NSBezierPath *wave = [self spectrum], *under = [wave copy];
    [under lineToPoint:NSMakePoint(width, kBottom)];
    [under lineToPoint:NSMakePoint(0, kBottom)];
    [under closePath];
    [[tint colorWithAlphaComponent:0.16] set];
    [under fill];
    [[tint colorWithAlphaComponent:0.35] set];
    [wave stroke];

    NSBezierPath *curve = [self curve], *fill = [curve copy]; // shade between the curve and 0 dB
    [fill lineToPoint:NSMakePoint(width, zero)];
    [fill lineToPoint:NSMakePoint(0, zero)];
    [fill closePath];
    [[tint colorWithAlphaComponent:0.08] set];
    [fill fill];
    curve.lineWidth = 2.5;
    [tint set];
    [curve stroke];

    for (NSInteger i = 0; i < (NSInteger)self.bands.count; i++) {
        NSPoint p = [self point:i];
        BOOL active = i == _active;
        double hz = [self.bands[i][@"frequency"] doubleValue], gain = [self.bands[i][@"gain"] doubleValue];
        drawText(hz >= 1000 ? [NSString stringWithFormat:@"%gk", hz / 1000] : [NSString stringWithFormat:@"%g", hz],
                 NSMakePoint(p.x, 12), 11, active ? NSFontWeightSemibold : NSFontWeightRegular,
                 active ? NSColor.labelColor : NSColor.secondaryLabelColor);
        CGFloat r = active ? kKnob + 2 : kKnob;
        NSBezierPath *knob = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(p.x - r, p.y - r, 2 * r, 2 * r)];
        [tint set];
        [knob fill];
        if (active)
            drawText(fabs(gain) < 0.05 ? @"0 dB" : [NSString stringWithFormat:@"%+.1f dB", gain],
                     NSMakePoint(p.x, p.y + 20), 11, NSFontWeightSemibold, NSColor.labelColor);
    }
}

- (void)setBand:(NSInteger)i gain:(double)g {
    NSMutableArray *bands = [self.bands mutableCopy];
    NSMutableDictionary *b = [bands[i] mutableCopy];
    b[@"gain"] = @(g);
    bands[i] = b;
    self.bands = bands;
    self.needsDisplay = YES;
    if (self.changed) self.changed(bands);
}

- (void)setActive:(NSInteger)i {
    if (i == _active) return;
    _active = i;
    self.needsDisplay = YES;
}
- (void)mouseMoved:(NSEvent *)e { if (!_dragging) [self setActive:[self bandAt:[self convertPoint:e.locationInWindow fromView:nil]]]; }
- (void)mouseEntered:(NSEvent *)e { [self mouseMoved:e]; }
- (void)mouseExited:(NSEvent *)e { if (!_dragging) [self setActive:-1]; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }

- (void)mouseDown:(NSEvent *)e {
    NSPoint at = [self convertPoint:e.locationInWindow fromView:nil];
    NSInteger band = [self bandAt:at];
    [self setActive:band];
    if (e.clickCount == 2) { [self setBand:band gain:0]; return; }
    // Grabbing a point keeps it where it is; clicking elsewhere in its column brings it to the mouse.
    CGFloat offset = [self point:band].y - at.y;
    if (fabs(offset) > kKnob + 5) {
        offset = 0;
        [self setBand:band gain:[self gainForY:at.y]];
    }
    _dragging = YES;
    while ((e = [self.window nextEventMatchingMask:NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp]).type == NSEventTypeLeftMouseDragged)
        [self setBand:band gain:[self gainForY:[self convertPoint:e.locationInWindow fromView:nil].y + offset]];
    _dragging = NO;
    at = [self convertPoint:e.locationInWindow fromView:nil];
    [self setActive:NSPointInRect(at, self.bounds) ? [self bandAt:at] : -1];
}
@end

// A small on/off switch in the same white and gray as the curve.
@interface Switch : NSView
@property (nonatomic) BOOL on;
@property (copy) void (^clicked)(void);
@end

@implementation Switch
- (void)setOn:(BOOL)on { _on = on; self.accessibilityValue = @(on); self.needsDisplay = YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseDown:(NSEvent *)e {}
- (void)mouseUp:(NSEvent *)e {
    if (NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.bounds)) self.clicked();
}
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityCheckBoxRole; }
- (NSString *)accessibilityLabel { return @"Equalizer"; }
- (BOOL)accessibilityPerformPress { self.clicked(); return YES; }
- (void)drawRect:(NSRect)dirty {
    BOOL dark = isDark(self);
    NSRect track = self.bounds;
    CGFloat r = track.size.height / 2, k = track.size.height - 4;
    [(self.on ? [NSColor colorWithWhite:dark ? 1 : 0.1 alpha:1] : [NSColor colorWithWhite:dark ? 0.35 : 0.75 alpha:1]) set];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:r yRadius:r] fill];
    [(self.on ? [NSColor colorWithWhite:dark ? 0.15 : 1 alpha:1] : [NSColor colorWithWhite:dark ? 0.7 : 1 alpha:1]) set];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(self.on ? track.size.width - k - 2 : 2, 2, k, k)] fill];
}
@end

// The app icon's three faders, simplified for the menu bar. A template image, so macOS picks black or white.
static NSImage *menuBarIcon(void) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        const double caps[] = {9.5, 4.5, 7.5};
        [NSColor.blackColor set];
        for (int i = 0; i < 3; i++) {
            double x = 3.5 + i * 5.5;
            NSRect cap = NSMakeRect(x - 2, caps[i], 4, 3.5), track = NSMakeRect(x - 0.5, 1, 1, 16);
            // A gap around the cap keeps it readable at this size
            NSRectFill(NSMakeRect(track.origin.x, track.origin.y, 1, NSMinY(cap) - 1 - track.origin.y));
            NSRectFill(NSMakeRect(track.origin.x, NSMaxY(cap) + 1, 1, NSMaxY(track) - NSMaxY(cap) - 1));
            [[NSBezierPath bezierPathWithRoundedRect:cap xRadius:1 yRadius:1] fill];
        }
        return YES;
    }];
    image.template = YES;
    image.accessibilityDescription = @"MiniEQ";
    return image;
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSPopoverDelegate>
@end

@implementation AppDelegate {
    MiniEQ *_eq;
    NSStatusItem *_item;
    NSPopover *_popover;
    NSDate *_closed;
    CurveView *_view;
    Switch *_switch;
    NSTimer *_frames;
    BOOL _unsaved;
}

// The whole interface: the curve, one line of small text and the switch.
- (NSView *)makePanel {
    const CGFloat width = 460, footer = 34;
    __weak AppDelegate *me = self;
    NSView *panel = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, width, 230 + footer)];
    _view = [[CurveView alloc] initWithFrame:NSMakeRect(0, footer, width, 230)];
    _view.bands = _eq.config[@"bands"];
    _view.dimmed = !_eq.enabled;
    _view.changed = ^(NSArray *bands) { [me useBands:bands]; };
    [panel addSubview:_view];

    BOOL login = SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
    NSTextField *text = [NSTextField labelWithString:login ? @"Opens at login  ·  ⌘Q to quit" : @"⌘Q to quit"];
    text.font = [NSFont systemFontOfSize:11];
    text.textColor = NSColor.tertiaryLabelColor;
    [text sizeToFit];
    text.frameOrigin = NSMakePoint(18, 12);
    [panel addSubview:text];

    _switch = [[Switch alloc] initWithFrame:NSMakeRect(width - 18 - 32, 10, 32, 18)];
    _switch.on = _eq.enabled;
    _switch.clicked = ^{ [me toggle]; };
    [panel addSubview:_switch];
    return panel;
}

- (void)useBands:(NSArray *)bands {
    NSMutableDictionary *cfg = [_eq.config mutableCopy];
    cfg[@"bands"] = bands;
    _eq.config = cfg;
    [_eq applyGains];
    if (_unsaved) return;
    _unsaved = YES; // write at most twice a second while dragging
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ [self save]; });
}
- (void)save {
    if (_unsaved) saveJSON(_eq.config, @"config.json");
    _unsaved = NO;
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{@"enabled": @YES}];

    // Never visible, but this is what makes Cmd+Q work while the panel is open
    NSMenu *bar = [NSMenu new], *appMenu = [NSMenu new];
    [bar addItemWithTitle:@"" action:nil keyEquivalent:@""].submenu = appMenu;
    [appMenu addItemWithTitle:@"Quit MiniEQ" action:@selector(terminate:) keyEquivalent:@"q"];
    NSApp.mainMenu = bar;

    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _item.button.image = menuBarIcon();
    _item.button.target = self;
    _item.button.action = @selector(iconClicked);
    [_item.button sendActionOn:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown];
    _popover = [NSPopover new];
    _popover.behavior = NSPopoverBehaviorTransient;
    _popover.animates = NO;
    _popover.delegate = self;

    _eq = [MiniEQ new];
    [_eq start];
    [self setOn:[d boolForKey:@"enabled"]];

    if (![d boolForKey:@"loginItemSet"]) { // on by default, then it is the user's choice
        [d setBool:YES forKey:@"loginItemSet"];
        [self setLogin:YES];
    }
}

// The settings file is read every time the EQ is switched on.
- (void)setOn:(BOOL)on {
    NSString *problem;
    [self save];
    if (on && !(_eq.config = loadConfig(&problem))) {
        on = NO;
        [_popover close];
        NSAlert *a = [NSAlert new];
        a.messageText = @"MiniEQ can't read its settings";
        a.informativeText = problem;
        [NSApp activateIgnoringOtherApps:YES];
        [a runModal];
    }
    _eq.enabled = on;
    _switch.on = on;
    _view.dimmed = !on;
    _view.needsDisplay = YES;
    _item.button.appearsDisabled = !on;
    _item.button.toolTip = on ? @"MiniEQ is on" : @"MiniEQ is off";
    NSLog(@"Equalizer %@", on ? @"on" : @"off");
}

- (void)toggle {
    [self setOn:!_eq.enabled];
    [NSUserDefaults.standardUserDefaults setBool:_eq.enabled forKey:@"enabled"];
}

- (void)setLogin:(BOOL)on {
    NSError *err;
    SMAppService *s = SMAppService.mainAppService;
    if (!(on ? [s registerAndReturnError:&err] : [s unregisterAndReturnError:&err])) NSLog(@"Open at Login: %@", err);
}

// MARK: Panel

- (void)iconClicked {
    // Clicking the icon while the panel is open closes it first, so don't open it right back up
    if (_popover.shown || (_closed && -_closed.timeIntervalSinceNow < 0.2)) [_popover close];
    else [self showPanel];
}

- (void)showPanel {
    if (_popover.shown) return;
    if (!_eq.config) _eq.config = loadConfig(&(NSString *){nil}); // switched off since launch
    if (!_eq.config) { [self setOn:YES]; return; } // explains what is wrong
    NSViewController *c = [NSViewController new];
    c.view = [self makePanel];
    _popover.contentViewController = c;
    _popover.contentSize = c.view.frame.size;
    [NSApp activateIgnoringOtherApps:YES];
    [_popover showRelativeToRect:_item.button.bounds ofView:_item.button preferredEdge:NSRectEdgeMinY];
    [c.view.window makeKeyWindow];
}

// The live display only costs anything while the panel is open.
- (void)popoverDidShow:(NSNotification *)n {
    __weak AppDelegate *me = self;
    [_frames invalidate];
    _frames = [NSTimer timerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *t) { [me frame]; }];
    [NSRunLoop.mainRunLoop addTimer:_frames forMode:NSRunLoopCommonModes];
    _eq.watching = YES;
}
- (void)frame { [_view tick]; }
- (void)popoverDidClose:(NSNotification *)n {
    _closed = [NSDate date];
    [_frames invalidate];
    _frames = nil;
    _eq.watching = NO;
}

// Opening the app while it is already running shows the panel.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    dispatch_async(dispatch_get_main_queue(), ^{ [self showPanel]; });
    return NO;
}

- (void)applicationWillTerminate:(NSNotification *)n { [self save]; [_eq stopIO]; }
@end

int main(void) {
    @autoreleasepool {
        gInList = makeList(gIn);
        gOutList = makeList(gOut);
        NSApplication *app = NSApplication.sharedApplication;
        static AppDelegate *delegate;
        app.delegate = delegate = [AppDelegate new];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app run];
    }
}
