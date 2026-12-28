// tinyhex macOS host: hold-to-talk key, microphone, TinyASR worker, paste, menu bar icon.
// Every event is one byte in a pipe. Blood watches the read end and owns all decisions.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <Carbon/Carbon.h>
#import <objc/runtime.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include "tinyasr.h"

enum { EV_DOWN = 'd', EV_UP = 'u', EV_CANCEL = 'c', EV_OPEN = 'o', EV_QUIT = 'q', EV_READY = 'r', EV_FAILED = 'f', EV_RESULT = 't',
       EV_KEY = 'k', EV_FILE = 'p', EV_FILE_DONE = 'x', EV_HOVER = 'h', EV_LEAVE = 'l', EV_ACCESS = 'a' };
enum { RATE = 16000, TAIL_MS = 150 };

static int g_pipe[2] = {-1, -1};

static void emit(char ev) {
    if (g_pipe[1] >= 0) (void)!write(g_pipe[1], &ev, 1);
}

uint64_t th_next(void) {
    unsigned char b = 0;
    return read(g_pipe[0], &b, 1) == 1 ? b : 0;
}

static uint64_t copy_out(const char *s, size_t n, uint8_t *out, size_t cap) {
    if (n <= cap && n > 0) memcpy(out, s, n);
    return n;
}

static NSString *text_of(const uint8_t *s, size_t n) {
    return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding];
}

// ---- Recordings and the ASR worker -------------------------------------------------------------

// One hold of the key. Audio is appended while the worker already decodes it, so on release only the tail is left.
@interface Rec : NSObject {
@public
    NSMutableData *pcm;
    BOOL done, cancelled;
}
@end
@implementation Rec
@end

@interface Result : NSObject {
@public
    NSData *en, *ru; // nil when a file could not be read
    NSString *name;  // files only
}
@end
@implementation Result
@end

static NSCondition *g_cond; // guards every Rec and the arrays below
static NSMutableArray<Rec *> *g_jobs;
static NSMutableArray<NSString *> *g_files;
static NSMutableArray<Result *> *g_results[2]; // 0 dictation, 1 files
static tinyasr_models *g_model;
static _Atomic float g_progress; // of the file being read, 0 to 1
static char g_error[256];

static void drain(tinyasr_file *f, NSMutableData *out) {
    const char *s;
    while ((s = tinyasr_file_next(f))) {
        [out appendBytes:s length:strlen(s)];
        [out appendBytes:"\n" length:1];
    }
}

static AudioStreamBasicDescription pcm_format(void) {
    return (AudioStreamBasicDescription){
        .mSampleRate = RATE, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 1, .mBitsPerChannel = 32,
    };
}

static Result *decode(const tinyasr_models *m, Rec *rec) {
    // TinyASR hears one language per pass, so both run over the same audio; merge.blood joins them.
    tinyasr_file *f[2] = {tinyasr_file_new(m, "en", 0, NULL, 0), tinyasr_file_new(m, "ru", 0, NULL, 0)};
    NSMutableData *out[2] = {[NSMutableData data], [NSMutableData data]};
    size_t used = 0;
    bool done = false, cancelled = false;
    while (!done && !cancelled) {
        @autoreleasepool {
            [g_cond lock];
            while (!rec->done && !rec->cancelled && rec->pcm.length - used < RATE / 2 * sizeof(float)) [g_cond wait];
            done = rec->done;
            cancelled = rec->cancelled;
            NSData *chunk = [rec->pcm subdataWithRange:NSMakeRange(used, rec->pcm.length - used)];
            used = rec->pcm.length;
            [g_cond unlock];
            if (cancelled) break;
            for (int i = 0; i < 2; i++) {
                tinyasr_file_push(f[i], chunk.bytes, chunk.length / sizeof(float));
                if (done) tinyasr_file_finish(f[i]);
                drain(f[i], out[i]);
            }
        }
    }
    for (int i = 0; i < 2; i++) tinyasr_file_free(f[i]);
    if (cancelled) return nil;
    Result *r = [Result new];
    r->en = out[0];
    r->ru = out[1];
    return r;
}

// Reads anything CoreAudio opens, video sound tracks included, a few seconds at a time.
static Result *decode_file(const tinyasr_models *m, NSString *path) {
    Result *r = [Result new];
    r->name = path.lastPathComponent;
    ExtAudioFileRef in = NULL;
    if (ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], &in) != noErr) return r;
    AudioStreamBasicDescription src = {0}, fmt = pcm_format();
    UInt32 n = sizeof src;
    SInt64 frames = 0;
    ExtAudioFileGetProperty(in, kExtAudioFileProperty_FileDataFormat, &n, &src);
    n = sizeof frames;
    ExtAudioFileGetProperty(in, kExtAudioFileProperty_FileLengthFrames, &n, &frames);
    OSStatus st = ExtAudioFileSetProperty(in, kExtAudioFileProperty_ClientDataFormat, sizeof fmt, &fmt);
    double total = src.mSampleRate > 0 ? frames / src.mSampleRate * RATE : 0, done = 0;
    tinyasr_file *f[2] = {tinyasr_file_new(m, "en", 0, NULL, 0), tinyasr_file_new(m, "ru", 0, NULL, 0)};
    NSMutableData *out[2] = {[NSMutableData data], [NSMutableData data]};
    NSMutableData *buf = [NSMutableData dataWithLength:RATE * 5 * sizeof(float)];
    while (st == noErr) {
        @autoreleasepool {
            AudioBufferList abl = {.mNumberBuffers = 1, .mBuffers[0] = {1, (UInt32)buf.length, buf.mutableBytes}};
            UInt32 got = RATE * 5;
            st = ExtAudioFileRead(in, &got, &abl);
            if (st != noErr || got == 0) break;
            done += got;
            for (int i = 0; i < 2; i++) {
                tinyasr_file_push(f[i], buf.bytes, got);
                drain(f[i], out[i]);
            }
            atomic_store(&g_progress, total > 0 ? (float)MIN(done / total, 1.0) : 0.0f);
        }
    }
    for (int i = 0; i < 2; i++) {
        tinyasr_file_finish(f[i]);
        drain(f[i], out[i]);
        tinyasr_file_free(f[i]);
    }
    ExtAudioFileDispose(in);
    // A damaged end still leaves the text before it.
    if (st == noErr || done > 0) {
        r->en = out[0];
        r->ru = out[1];
    }
    return r;
}

static void push_result(int kind, Result *r) {
    [g_cond lock];
    [g_results[kind] addObject:r];
    [g_cond unlock];
    emit(kind ? EV_FILE_DONE : EV_RESULT);
}

// Files have their own thread, so a long one never delays dictation. The model is shared and read-only.
static void *file_worker(void *arg) {
    (void)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    for (;;) {
        @autoreleasepool {
            [g_cond lock];
            while (g_files.count == 0) [g_cond wait];
            NSString *path = g_files[0];
            [g_files removeObjectAtIndex:0];
            [g_cond unlock];
            atomic_store(&g_progress, 0.0f);
            push_result(1, decode_file(g_model, path));
        }
    }
}

static void *worker(void *arg) {
    NSArray<NSString *> *paths = CFBridgingRelease(arg);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    g_model = tinyasr_load_file(paths[0].fileSystemRepresentation, paths[1].fileSystemRepresentation, g_error, sizeof g_error);
    if (!g_model) {
        emit(EV_FAILED);
        return NULL;
    }
    int cores = 0;
    size_t n = sizeof cores;
    if (sysctlbyname("hw.perflevel0.physicalcpu", &cores, &n, NULL, 0) != 0 || cores < 1) cores = 2;
    tinyasr_set_threads(g_model, (uint32_t)MIN(cores, 4));
    pthread_t files;
    if (pthread_create(&files, NULL, file_worker, NULL) == 0) pthread_detach(files);
    emit(EV_READY);
    for (;;) {
        @autoreleasepool {
            [g_cond lock];
            while (g_jobs.count == 0) [g_cond wait];
            Rec *rec = g_jobs[0];
            [g_jobs removeObjectAtIndex:0];
            [g_cond unlock];
            Result *r = decode(g_model, rec);
            if (r) push_result(0, r);
        }
    }
}

// The oldest result of a kind (0 dictation, 1 file). part: 0 English pass, 1 Russian pass, 2 file name.
uint64_t th_result(uint64_t kind, uint64_t part, uint8_t *out, size_t cap) {
    [g_cond lock];
    Result *r = g_results[kind & 1].firstObject;
    NSData *d = !r ? nil : part == 0 ? r->en : part == 1 ? r->ru : [r->name dataUsingEncoding:NSUTF8StringEncoding];
    uint64_t n = copy_out(d.bytes, d.length, out, cap);
    [g_cond unlock];
    return n;
}

// Drops the oldest result. Returns 0 if its file could not be read.
uint64_t th_result_pop(uint64_t kind) {
    [g_cond lock];
    NSMutableArray<Result *> *q = g_results[kind & 1];
    uint64_t ok = q.count && q[0]->en ? 1 : 0;
    if (q.count) [q removeObjectAtIndex:0];
    [g_cond unlock];
    return ok;
}

float th_progress(void) { return atomic_load(&g_progress); }

uint64_t th_error(uint8_t *out, size_t cap) { return copy_out(g_error, strlen(g_error), out, cap); }

static void push_job(Rec *rec) {
    [g_cond lock];
    [g_jobs addObject:rec];
    [g_cond broadcast];
    [g_cond unlock];
}

static void end_rec(Rec *rec, bool cancelled) {
    [g_cond lock];
    if (cancelled) rec->cancelled = YES; else rec->done = YES;
    [g_cond broadcast];
    [g_cond unlock];
}

// Queues an audio or video file.
void th_add_file(const uint8_t *path, size_t n) {
    [g_cond lock];
    [g_files addObject:text_of(path, n)];
    [g_cond broadcast];
    [g_cond unlock];
}

// ---- Microphone --------------------------------------------------------------------------------

static dispatch_queue_t g_audio; // owns g_queue and g_rec
static AudioQueueRef g_queue;
static Rec *g_rec;
static _Atomic float g_rms; // of the latest buffer

static void on_audio(void *user, AudioQueueRef q, AudioQueueBufferRef b, const AudioTimeStamp *t, UInt32 np, const AudioStreamPacketDescription *pd) {
    (void)t, (void)np, (void)pd;
    Rec *rec = (__bridge Rec *)user;
    const float *s = b->mAudioData;
    float sum = 0;
    UInt32 count = b->mAudioDataByteSize / sizeof(float);
    for (UInt32 i = 0; i < count; i++) sum += s[i] * s[i];
    if (count) atomic_store(&g_rms, sqrtf(sum / count));
    [g_cond lock];
    if (!rec->done && !rec->cancelled) [rec->pcm appendBytes:b->mAudioData length:b->mAudioDataByteSize];
    [g_cond broadcast];
    [g_cond unlock];
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static void close_mic(bool cancelled) {
    if (!g_rec) return;
    if (g_queue) {
        AudioQueueStop(g_queue, true);
        AudioQueueDispose(g_queue, true);
        g_queue = NULL;
    }
    end_rec(g_rec, cancelled);
    g_rec = nil;
}

// A new queue per recording always opens the current default input and leaves the microphone off in between.
void th_rec_start(void) {
    dispatch_async(g_audio, ^{
        close_mic(false);
        Rec *rec = [Rec new];
        rec->pcm = [NSMutableData dataWithCapacity:RATE * sizeof(float) * 30];
        g_rec = rec;
        atomic_store(&g_rms, 0.0f);
        push_job(rec);
        AudioStreamBasicDescription fmt = pcm_format();
        if (AudioQueueNewInput(&fmt, on_audio, (__bridge void *)rec, NULL, NULL, 0, &g_queue) != noErr) {
            g_queue = NULL;
            return;
        }
        for (int i = 0; i < 8; i++) {
            AudioQueueBufferRef b;
            if (AudioQueueAllocateBuffer(g_queue, RATE / 100 * sizeof(float), &b) == noErr) AudioQueueEnqueueBuffer(g_queue, b, 0, NULL);
        }
        AudioQueueStart(g_queue, NULL);
    });
}

void th_rec_stop(void) {
    dispatch_async(g_audio, ^{
        usleep(TAIL_MS * 1000); // people release the key on the last syllable
        close_mic(false);
    });
}

void th_rec_cancel(void) {
    dispatch_async(g_audio, ^{ close_mic(true); });
}

// Loudness of the microphone right now, as a linear RMS.
float th_level(void) { return atomic_load(&g_rms); }

// 0 not asked yet, 1 refused, 2 allowed
uint64_t th_mic_status(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
        case AVAuthorizationStatusAuthorized: return 2;
        case AVAuthorizationStatusNotDetermined: return 0;
        default: return 1;
    }
}

// ---- Hold-to-talk key --------------------------------------------------------------------------

// A key is a virtual key code plus required modifiers in bits 16-19. A lone modifier has none.
// A mouse button is its number (2 middle, 3 and 4 side buttons) with bit 20 set.
enum { MOUSE = 1 << 20, MOD_CMD = 1 << 16, MOD_OPT = 2 << 16, MOD_CTRL = 4 << 16, MOD_SHIFT = 8 << 16, KEY_ESC = 53 };
static _Atomic uint64_t g_key = 54;
static _Atomic bool g_capture;
static _Atomic uint64_t g_captured;
static CFMachPortRef g_tap;
static bool g_down;            // tap thread only
static uint64_t g_capture_mod; // tap thread only: the modifier pressed alone so far

// Device-dependent bit of a modifier key (IOLLEvent.h), so left and right differ. fn has only the generic one. 0: not a modifier.
static uint64_t mod_bit(uint64_t code) {
    switch (code) {
        case 55: return 0x08;
        case 54: return 0x10;
        case 58: return 0x20;
        case 61: return 0x40;
        case 56: return 0x02;
        case 60: return 0x04;
        case 59: return 0x01;
        case 62: return 0x2000;
        case 63: return kCGEventFlagMaskSecondaryFn;
        default: return 0;
    }
}

static uint64_t mods_of(uint64_t flags) {
    return (flags & kCGEventFlagMaskCommand ? MOD_CMD : 0) | (flags & kCGEventFlagMaskAlternate ? MOD_OPT : 0) |
           (flags & kCGEventFlagMaskControl ? MOD_CTRL : 0) | (flags & kCGEventFlagMaskShift ? MOD_SHIFT : 0);
}

static bool is_function_key(uint64_t code) {
    static const uint8_t f[] = {122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90};
    return memchr(f, (int)code, sizeof f) != NULL;
}

static void finish_capture(uint64_t key) {
    atomic_store(&g_captured, key);
    atomic_store(&g_capture, false);
    g_capture_mod = 0;
    emit(EV_KEY);
}

// Takes the next lone modifier, F-key or combination. A plain letter would make typing impossible, so it is ignored.
static CGEventRef capture_key(CGEventType type, uint64_t code, uint64_t flags, CGEventRef e) {
    if (type == kCGEventFlagsChanged) {
        uint64_t bit = mod_bit(code);
        if (flags & bit) {
            g_capture_mod = g_capture_mod ? UINT64_MAX : code; // two modifiers wait for a key
        } else {
            if (g_capture_mod == code) finish_capture(code);
            if (!mods_of(flags)) g_capture_mod = 0;
        }
        return e;
    }
    if (type == kCGEventKeyDown) {
        uint64_t mods = mods_of(flags);
        if (code == KEY_ESC) finish_capture(0);
        else if ((mods & ~(uint64_t)MOD_SHIFT) || is_function_key(code)) finish_capture(code | mods);
    }
    return NULL;
}

// Any button but left and right can be the key. Apps never see its clicks, so a side button does not also go "back".
static CGEventRef on_mouse(CGEventType type, CGEventRef e, uint64_t key) {
    uint64_t button = MOUSE | (uint64_t)CGEventGetIntegerValueField(e, kCGMouseEventButtonNumber);
    bool down = type == kCGEventOtherMouseDown;
    if (atomic_load(&g_capture)) {
        if (down) finish_capture(button);
        return NULL;
    }
    if (button != key) return e;
    if (down != g_down) {
        g_down = down;
        emit(down ? EV_DOWN : EV_UP);
    }
    return NULL;
}

static CGEventRef on_key(CGEventTapProxy p, CGEventType type, CGEventRef e, void *user) {
    (void)p, (void)user;
    uint64_t key = atomic_load(&g_key), key_code = key & 0xFFFF, bit = mod_bit(key_code);
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(g_tap, true);
        // The release may have been missed while the tap was off.
        bool held = key & MOUSE ? CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, (CGMouseButton)key_code)
                                : CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, (CGKeyCode)key_code);
        if (g_down && !held) {
            g_down = false;
            emit(EV_UP);
        }
        return e;
    }
    uint64_t flags = CGEventGetFlags(e), code = (uint64_t)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode);
    if (type == kCGEventOtherMouseDown || type == kCGEventOtherMouseUp) return on_mouse(type, e, key);
    if (atomic_load(&g_capture)) return capture_key(type, code, flags, e);
    if (key & MOUSE) return e;
    if (code == key_code) {
        bool down = bit ? (flags & bit) != 0 : type == kCGEventKeyDown;
        if (!bit && !g_down && (!down || mods_of(flags) != (key & ~0xFFFFuLL))) return e;
        if (down && !g_down) {
            // A modifier pressed after another one is the start of a shortcut.
            uint64_t alone = mods_of(flags) & (mods_of(flags) - 1);
            if (bit && (alone || (key_code == 63 && mods_of(flags)))) return e;
            g_down = true;
            emit(EV_DOWN);
        } else if (!down && g_down) {
            g_down = false;
            emit(EV_UP);
        }
        return bit ? e : NULL; // apps must not see the letter, its repeats or its release
    }
    if (g_down && bit && type != kCGEventKeyUp) {
        // Another key makes a lone modifier a normal shortcut such as Cmd+C, not dictation.
        g_down = false;
        emit(EV_CANCEL);
    }
    return e;
}

void th_capture(uint64_t on) { atomic_store(&g_capture, on != 0); }

// The key chosen in the last capture, 0 if cancelled.
uint64_t th_captured(void) { return atomic_load(&g_captured); }

uint64_t th_key_name(uint64_t key, uint8_t *out, size_t cap) {
    static NSDictionary<NSNumber *, NSString *> *names;
    if (!names) {
        names = @{@54: @"Right ⌘", @55: @"Left ⌘", @58: @"Left ⌥", @61: @"Right ⌥", @59: @"Left ⌃", @62: @"Right ⌃", @56: @"Left ⇧",
                  @60: @"Right ⇧", @63: @"fn", @49: @"Space", @36: @"↩", @48: @"⇥", @51: @"⌫", @117: @"⌦", @123: @"←", @124: @"→",
                  @125: @"↓", @126: @"↑", @115: @"Home", @119: @"End", @116: @"Page Up", @121: @"Page Down", @122: @"F1", @120: @"F2",
                  @99: @"F3", @118: @"F4", @96: @"F5", @97: @"F6", @98: @"F7", @100: @"F8", @101: @"F9", @109: @"F10", @103: @"F11",
                  @111: @"F12", @105: @"F13", @107: @"F14", @113: @"F15", @106: @"F16", @64: @"F17", @79: @"F18", @80: @"F19", @90: @"F20"};
    }
    uint64_t code = key & 0xFFFF;
    NSString *name = key & MOUSE ? (code == 2 ? @"Middle Mouse" : [NSString stringWithFormat:@"Mouse %llu", code + 1]) : names[@(code)];
    if (!name) {
        TISInputSourceRef src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        CFDataRef layout = src ? TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
        UInt32 dead = 0;
        UniChar ch[4];
        UniCharCount n = 0;
        if (layout) {
            UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(layout), (UInt16)code, kUCKeyActionDisplay, 0, LMGetKbdType(),
                           kUCKeyTranslateNoDeadKeysMask, &dead, 4, &n, ch);
        }
        name = n ? [NSString stringWithCharacters:ch length:n].uppercaseString : [NSString stringWithFormat:@"Key %llu", code];
        if (src) CFRelease(src);
    }
    NSString *full = [NSString stringWithFormat:@"%@%@%@%@%@", key & MOD_CTRL ? @"⌃" : @"", key & MOD_OPT ? @"⌥" : @"",
                                                key & MOD_SHIFT ? @"⇧" : @"", key & MOD_CMD ? @"⌘" : @"", name];
    return copy_out(full.UTF8String, strlen(full.UTF8String), out, cap);
}

static void *key_thread(void *arg) {
    (void)arg;
    // An active tap needs only Accessibility, which pasting needs anyway; a listen-only one would add Input Monitoring.
    while (!AXIsProcessTrusted()) usleep(500000);
    CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
                       CGEventMaskBit(kCGEventOtherMouseDown) | CGEventMaskBit(kCGEventOtherMouseUp);
    while (!(g_tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, on_key, NULL))) usleep(500000);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(NULL, g_tap, 0), kCFRunLoopCommonModes);
    CFRunLoopRun();
    return NULL;
}

void th_set_key(uint64_t code) { atomic_store(&g_key, code); }

uint64_t th_trusted(void) { return AXIsProcessTrusted() ? 1 : 0; }

// Tells Blood only when a permission changes: every event redraws the windows.
static void watch_access(void) {
    static dispatch_source_t timer;
    static uint64_t last = UINT64_MAX;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(timer, ^{
        uint64_t now = th_trusted() << 8 | th_mic_status();
        if (now != last) emit(EV_ACCESS);
        last = now;
    });
    dispatch_resume(timer);
}

void th_open_settings(uint64_t mic) {
    NSString *pane = mic ? @"Privacy_Microphone" : @"Privacy_Accessibility";
    NSString *url = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:pane];
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}

// ---- Clipboard and paste -----------------------------------------------------------------------

void th_copy(const uint8_t *s, size_t n) {
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:text_of(s, n) forType:NSPasteboardTypeString];
}

static NSArray<NSPasteboardItem *> *saved_items(NSPasteboard *pb) {
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger total = 0;
    for (NSPasteboardItem *it in pb.pasteboardItems) {
        NSPasteboardItem *copy = [NSPasteboardItem new];
        for (NSPasteboardType t in it.types) {
            if ([t containsString:@"promise"]) return nil;
            NSData *d = [it dataForType:t];
            total += d.length;
            if (total > 16u << 20) return nil;
            if (d) [copy setData:d forType:t];
        }
        [out addObject:copy];
    }
    return out;
}

// Pastes into the focused app and then puts the old clipboard back. Without Accessibility the text stays on the clipboard.
uint64_t th_paste(const uint8_t *s, size_t n) {
    if (!AXIsProcessTrusted()) {
        th_copy(s, n);
        return 0;
    }
    // A second paste within the delay must restore the user's clipboard, not our previous text.
    static NSArray<NSPasteboardItem *> *saved;
    static NSInteger ours = -1;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    if (pb.changeCount != ours) saved = saved_items(pb);
    [pb clearContents];
    NSPasteboardItem *item = [NSPasteboardItem new];
    [item setString:text_of(s, n) forType:NSPasteboardTypeString];
    [item setString:@"" forType:@"org.nspasteboard.TransientType"];
    [pb writeObjects:@[item]];
    NSInteger mine = ours = pb.changeCount;
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(src, 9, down);
        CGEventSetFlags(e, kCGEventFlagMaskCommand);
        // Below the session tap, so our own Cmd+V never reaches on_key.
        CGEventPost(kCGAnnotatedSessionEventTap, e);
        CFRelease(e);
    }
    CFRelease(src);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 700 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (pb.changeCount != mine) return;
        ours = -1;
        if (saved.count) {
            [pb clearContents];
            [pb writeObjects:saved];
        }
        saved = nil;
    });
    return 1;
}

// ---- Menu bar icon and app ---------------------------------------------------------------------

static void add_files(NSArray<NSURL *> *files) {
    for (NSURL *u in files) {
        const char *p = u.path.UTF8String;
        emit(EV_FILE);
        th_add_file((const uint8_t *)p, strlen(p));
    }
}

// Shows the system file dialog; the chosen files take the same path as dropped ones.
void th_pick_files(void) {
    // Deferred: the caller is inside the UI package's event handling.
    dispatch_async(dispatch_get_main_queue(), ^{
        static NSOpenPanel *open;
        [NSApp activateIgnoringOtherApps:YES];
        if (open) { [open makeKeyAndOrderFront:nil]; return; }
        open = [NSOpenPanel openPanel];
        open.allowsMultipleSelection = YES;
        open.message = @"Choose audio or video files to transcribe";
        open.prompt = @"Transcribe";
        NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObject:UTTypeAudiovisualContent];
        for (NSString *ext in @[@"ogg", @"oga", @"opus"]) { // not always declared as audio
            UTType *t = [UTType typeWithFilenameExtension:ext];
            if (t) [types addObject:t];
        }
        open.allowedContentTypes = types;
        [open beginWithCompletionHandler:^(NSModalResponse r) {
            if (r == NSModalResponseOK) add_files(open.URLs);
            open = nil;
        }];
    });
}

static bool at_login(void) { return SMAppService.mainAppService.status == SMAppServiceStatusEnabled; }

// Adds the installed app to the login items or removes it. Returns 1 if macOS agreed.
uint64_t th_set_login(uint64_t on) {
    NSError *err = nil;
    SMAppService *app = SMAppService.mainAppService;
    if (on) [app registerAndReturnError:&err]; else [app unregisterAndReturnError:&err];
    if (err) NSLog(@"login item: %@", err);
    // The user switched it off in System Settings before, so only they can switch it on.
    if (on && app.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
    return at_login() == (on != 0);
}

@interface Menu : NSObject <NSMenuDelegate>
@property(strong) NSMenuItem *login;
@end
@implementation Menu
- (void)pick:(id)s { [self open:s]; th_pick_files(); }
- (void)open:(id)s { (void)s; [NSApp activateIgnoringOtherApps:YES]; emit(EV_OPEN); }
- (void)toggleLogin:(id)s { (void)s; th_set_login(!at_login()); }
- (void)menuNeedsUpdate:(NSMenu *)m { (void)m; self.login.state = at_login() ? NSControlStateValueOn : NSControlStateValueOff; }
- (void)reopen:(NSAppleEventDescriptor *)e reply:(NSAppleEventDescriptor *)r { (void)r; [self open:e]; }
- (void)minimize:(NSButton *)b { [b.window performClose:nil]; }
- (void)quit:(id)s { (void)s; emit(EV_QUIT); }
@end

static NSStatusItem *g_item;
static Menu *g_menu;

// 0 idle, 1 recording, 2 transcribing
void th_status(uint64_t mode) {
    if (!g_item) return;
    NSImage *img = mode == 0 ? [NSImage imageNamed:@"menu"] : nil;
    img.size = NSMakeSize(18, 18);
    if (!img) { // busy, or run outside the app bundle
        NSString *name = mode == 1 ? @"mic.fill" : mode == 2 ? @"ellipsis" : @"mic";
        img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:@"tinyhex"];
        if (mode == 1) {
            img = [img imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[NSColor.systemRedColor]]];
        } else {
            img.template = YES;
        }
    }
    img.accessibilityDescription = @"tinyhex";
    g_item.button.image = img;
}

static NSArray<NSURL *> *dragged_files(id<NSDraggingInfo> info) {
    return [info.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
}

// AppKit hands a window's drags to its delegate, which belongs to the UI package and has no drop support of its own.
static void accept_drops(NSWindow *w) {
    id<NSWindowDelegate> d = w.delegate;
    if (!d) return;
    Class c = [(NSObject *)d class];
    NSDragOperation (^enter)(id, id<NSDraggingInfo>) = ^NSDragOperation(id me, id<NSDraggingInfo> info) {
        (void)me;
        if (dragged_files(info).count == 0) return NSDragOperationNone;
        emit(EV_HOVER);
        return NSDragOperationCopy;
    };
    void (^leave)(id, id<NSDraggingInfo>) = ^(id me, id<NSDraggingInfo> info) { (void)me, (void)info; emit(EV_LEAVE); };
    BOOL (^drop)(id, id<NSDraggingInfo>) = ^BOOL(id me, id<NSDraggingInfo> info) {
        (void)me;
        emit(EV_LEAVE);
        NSArray<NSURL *> *files = dragged_files(info);
        add_files(files);
        return files.count > 0;
    };
    class_addMethod(c, @selector(draggingEntered:), imp_implementationWithBlock(enter), "Q@:@");
    class_addMethod(c, @selector(draggingExited:), imp_implementationWithBlock(leave), "v@:@");
    class_addMethod(c, @selector(performDragOperation:), imp_implementationWithBlock(drop), "B@:@");
    w.delegate = nil; // AppKit reads what a delegate can do when it is set
    w.delegate = d;
    [w registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
}

// Gives the focus back to the app used before. Call when the window closes: AppKit would leave tinyhex active without a window.
void th_yield(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (!NSApp.active) return;
        for (NSWindow *w in NSApp.windows) {
            if (w.visible && w.canBecomeKeyWindow) return; // reopened, or the file dialog is up
        }
        [NSApp hide:nil];
        // A hidden app could not show the indicator.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (NSApp.hidden) [NSApp unhideWithoutActivation];
        });
    });
}

// Call once the window exists: the UI package makes the app a Dock app when it opens the first one.
void th_menu_bar(void) {
    if (g_item) return;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    g_menu = [Menu new];
    for (NSWindow *w in NSApp.windows) {
        if (![w.title isEqualToString:@"tinyhex"]) continue;
        accept_drops(w);
        // Minimizing hides the window like closing does: the app lives in the menu bar, not in the Dock.
        NSButton *b = [w standardWindowButton:NSWindowMiniaturizeButton];
        b.target = g_menu;
        b.action = @selector(minimize:);
    }
    g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *m = [NSMenu new];
    [m addItemWithTitle:@"History" action:@selector(open:) keyEquivalent:@""].target = g_menu;
    [m addItemWithTitle:@"Transcribe File…" action:@selector(pick:) keyEquivalent:@""].target = g_menu;
    [m addItem:NSMenuItem.separatorItem];
    g_menu.login = [m addItemWithTitle:@"Open at Login" action:@selector(toggleLogin:) keyEquivalent:@""];
    g_menu.login.target = g_menu;
    m.delegate = g_menu;
    [m addItemWithTitle:@"Quit tinyhex" action:@selector(quit:) keyEquivalent:@""].target = g_menu;
    g_item.menu = m;
    th_status(0);
    // Opening the app again while it runs shows the window, like History in the menu.
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:g_menu andSelector:@selector(reopen:reply:)
                                                   forEventClass:kCoreEventClass andEventID:kAEReopenApplication];
    // Closing the window only hides it, so logging out needs its own exit. History is on disk already.
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceWillPowerOffNotification object:nil queue:nil
                                                            usingBlock:^(NSNotification *n) { (void)n; _exit(0); }];
}

// Top center of the screen under the pointer, below the menu bar, for an indicator window of w x h points.
void th_hud_origin(float w, float h, float *xy, size_t n) {
    if (n < 2) return;
    NSPoint p = NSEvent.mouseLocation;
    NSScreen *at = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens) {
        if (NSMouseInRect(p, s.frame, NO)) at = s;
    }
    NSRect f = at.visibleFrame;
    xy[0] = (float)(NSMidX(at.frame) - w / 2);
    xy[1] = (float)(NSMaxY(f) - h);
}

uint64_t th_resources(uint8_t *out, size_t cap) {
    const char *p = NSBundle.mainBundle.resourcePath.fileSystemRepresentation;
    return copy_out(p, strlen(p), out, cap);
}

uint64_t th_time_label(uint64_t ms, uint8_t *out, size_t cap) {
    static NSDateFormatter *f;
    if (!f) {
        f = [NSDateFormatter new];
        f.dateStyle = NSDateFormatterMediumStyle;
        f.timeStyle = NSDateFormatterShortStyle;
        f.doesRelativeDateFormatting = YES;
    }
    const char *s = [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:ms / 1000.0]].UTF8String;
    return copy_out(s, strlen(s), out, cap);
}

uint64_t th_now_ms(void) { return (uint64_t)(NSDate.date.timeIntervalSince1970 * 1000); }

// Loads the model on the worker thread. Returns the event pipe to watch, or -1.
int32_t th_start(const uint8_t *asr, size_t asr_n, const uint8_t *vad, size_t vad_n, uint64_t interactive) {
    if (pipe(g_pipe) != 0) return -1;
    fcntl(g_pipe[0], F_SETFL, O_NONBLOCK);
    g_cond = [NSCondition new];
    g_jobs = [NSMutableArray array];
    g_files = [NSMutableArray array];
    for (int i = 0; i < 2; i++) g_results[i] = [NSMutableArray array];
    g_audio = dispatch_queue_create("tinyhex.audio", DISPATCH_QUEUE_SERIAL);
    pthread_t t;
    if (pthread_create(&t, NULL, worker, (void *)CFBridgingRetain(@[text_of(asr, asr_n), text_of(vad, vad_n)])) != 0) return -1;
    pthread_detach(t);
    if (interactive) {
        // The window starts hidden and opens here, except when macOS starts the app at login and nothing needs the user.
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            (void)note;
            NSAppleEventDescriptor *e = NSAppleEventManager.sharedAppleEventManager.currentAppleEvent;
            bool login = [e paramDescriptorForKeyword:keyAEPropData].enumCodeValue == keyAELaunchedAsLogInItem;
            if (login && th_trusted() && th_mic_status() != 1) return;
            [NSApp activateIgnoringOtherApps:YES];
            emit(EV_OPEN);
        }];
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) { (void)ok; }];
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});
        watch_access();
        if (pthread_create(&t, NULL, key_thread, NULL) == 0) pthread_detach(t);
    }
    return g_pipe[0];
}

// Blocks until an event is ready (command-line mode).
uint64_t th_wait(void) {
    fcntl(g_pipe[0], F_SETFL, 0);
    return th_next();
}
