// tinyhex macOS host: hold-to-talk key, microphone, TinyASR worker, paste, menu bar icon.
// Every event is one byte in a pipe. Blood watches the read end and owns all decisions.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include "tinyasr.h"

enum { EV_DOWN = 'd', EV_UP = 'u', EV_CANCEL = 'c', EV_OPEN = 'o', EV_QUIT = 'q', EV_READY = 'r', EV_FAILED = 'f', EV_RESULT = 't' };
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
    NSData *en, *ru;
    uint64_t ms;
}
@end
@implementation Result
@end

static NSCondition *g_cond; // guards every Rec, g_jobs and g_results
static NSMutableArray<Rec *> *g_jobs;
static NSMutableArray<Result *> *g_results;
static char g_error[256];

static void drain(tinyasr_file *f, NSMutableData *out) {
    const char *s;
    while ((s = tinyasr_file_next(f))) {
        [out appendBytes:s length:strlen(s)];
        [out appendBytes:"\n" length:1];
    }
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
    r->ms = used / sizeof(float) * 1000 / RATE;
    return r;
}

static void *worker(void *arg) {
    NSArray<NSString *> *paths = CFBridgingRelease(arg);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    tinyasr_models *m = tinyasr_load_file(paths[0].fileSystemRepresentation, paths[1].fileSystemRepresentation, g_error, sizeof g_error);
    if (!m) {
        emit(EV_FAILED);
        return NULL;
    }
    int cores = 0;
    size_t n = sizeof cores;
    if (sysctlbyname("hw.perflevel0.physicalcpu", &cores, &n, NULL, 0) != 0 || cores < 1) cores = 2;
    tinyasr_set_threads(m, (uint32_t)MIN(cores, 4));
    emit(EV_READY);
    for (;;) {
        @autoreleasepool {
            [g_cond lock];
            while (g_jobs.count == 0) [g_cond wait];
            Rec *rec = g_jobs[0];
            [g_jobs removeObjectAtIndex:0];
            [g_cond unlock];
            Result *r = decode(m, rec);
            if (!r) continue;
            [g_cond lock];
            [g_results addObject:r];
            [g_cond unlock];
            emit(EV_RESULT);
        }
    }
}

// Results come out in the order they were spoken. lang: 0 English pass, 1 Russian pass.
uint64_t th_result(uint64_t lang, uint8_t *out, size_t cap) {
    [g_cond lock];
    Result *r = g_results.firstObject;
    NSData *d = r ? (lang ? r->ru : r->en) : nil;
    uint64_t n = copy_out(d.bytes, d.length, out, cap);
    [g_cond unlock];
    return n;
}

// Drops the first result and returns its length in milliseconds.
uint64_t th_result_pop(void) {
    [g_cond lock];
    Result *r = g_results.firstObject;
    uint64_t ms = r ? r->ms : 0;
    if (r) [g_results removeObjectAtIndex:0];
    [g_cond unlock];
    return ms;
}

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

// Feeds a raw 16 kHz mono f32 file instead of the microphone (tests).
uint64_t th_feed_file(const uint8_t *path, size_t n) {
    NSData *d = [NSData dataWithContentsOfFile:text_of(path, n)];
    if (!d) return 0;
    Rec *rec = [Rec new];
    rec->pcm = [d mutableCopy];
    rec->done = YES;
    push_job(rec);
    return 1;
}

// ---- Microphone --------------------------------------------------------------------------------

static dispatch_queue_t g_audio; // owns g_queue and g_rec
static AudioQueueRef g_queue;
static Rec *g_rec;

static void on_audio(void *user, AudioQueueRef q, AudioQueueBufferRef b, const AudioTimeStamp *t, UInt32 np, const AudioStreamPacketDescription *pd) {
    (void)t, (void)np, (void)pd;
    Rec *rec = (__bridge Rec *)user;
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
        push_job(rec);
        AudioStreamBasicDescription fmt = {
            .mSampleRate = RATE, .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 1, .mBitsPerChannel = 32,
        };
        if (AudioQueueNewInput(&fmt, on_audio, (__bridge void *)rec, NULL, NULL, 0, &g_queue) != noErr) {
            g_queue = NULL;
            return;
        }
        for (int i = 0; i < 6; i++) {
            AudioQueueBufferRef b;
            if (AudioQueueAllocateBuffer(g_queue, RATE / 50 * sizeof(float), &b) == noErr) AudioQueueEnqueueBuffer(g_queue, b, 0, NULL);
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

// 0 not asked yet, 1 refused, 2 allowed
uint64_t th_mic_status(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
        case AVAuthorizationStatusAuthorized: return 2;
        case AVAuthorizationStatusNotDetermined: return 0;
        default: return 1;
    }
}

// ---- Hold-to-talk key --------------------------------------------------------------------------

static _Atomic uint64_t g_key = 54;
static CFMachPortRef g_tap;
static bool g_down; // tap thread only

// Device-dependent bit of each supported modifier (IOLLEvent.h); fn has only the generic one.
static uint64_t key_bit(uint64_t code) {
    switch (code) {
        case 54: return 0x10;
        case 61: return 0x40;
        default: return kCGEventFlagMaskSecondaryFn;
    }
}

static uint64_t key_mask(uint64_t code) {
    switch (code) {
        case 54: return kCGEventFlagMaskCommand;
        case 61: return kCGEventFlagMaskAlternate;
        default: return kCGEventFlagMaskSecondaryFn;
    }
}

static CGEventRef on_key(CGEventTapProxy p, CGEventType type, CGEventRef e, void *user) {
    (void)p, (void)user;
    uint64_t key = atomic_load(&g_key);
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(g_tap, true);
        // The release may have been missed while the tap was off.
        if (g_down && !(CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) & key_mask(key))) {
            g_down = false;
            emit(EV_UP);
        }
        return e;
    }
    uint64_t flags = CGEventGetFlags(e);
    if (type == kCGEventFlagsChanged && (uint64_t)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode) == key) {
        bool down = (flags & key_bit(key)) != 0;
        uint64_t others = (kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate | kCGEventFlagMaskControl | kCGEventFlagMaskShift) & ~key_mask(key);
        if (down && !g_down && !(flags & others)) {
            g_down = true;
            emit(EV_DOWN);
        } else if (!down && g_down) {
            g_down = false;
            emit(EV_UP);
        }
    } else if (g_down) {
        // Another key makes it a normal shortcut such as Cmd+C, not dictation.
        g_down = false;
        emit(EV_CANCEL);
    }
    return e;
}

static void *key_thread(void *arg) {
    (void)arg;
    // An active tap needs only Accessibility, which pasting needs anyway; a listen-only one would add Input Monitoring.
    while (!AXIsProcessTrusted()) usleep(500000);
    CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventKeyDown);
    while (!(g_tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, on_key, NULL))) usleep(500000);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(NULL, g_tap, 0), kCFRunLoopCommonModes);
    CFRunLoopRun();
    return NULL;
}

void th_set_key(uint64_t code) { atomic_store(&g_key, code); }

uint64_t th_trusted(void) { return AXIsProcessTrusted() ? 1 : 0; }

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

@interface Menu : NSObject
@end
@implementation Menu
- (void)open:(id)s { (void)s; [NSApp activateIgnoringOtherApps:YES]; emit(EV_OPEN); }
- (void)quit:(id)s { (void)s; emit(EV_QUIT); }
@end

static NSStatusItem *g_item;
static Menu *g_menu;

// 0 idle, 1 recording, 2 transcribing
void th_status(uint64_t mode) {
    if (!g_item) return;
    NSString *name = mode == 1 ? @"mic.fill" : mode == 2 ? @"ellipsis" : @"mic";
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:@"tinyhex"];
    if (mode == 1) {
        img = [img imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[NSColor.systemRedColor]]];
    } else {
        img.template = YES;
    }
    g_item.button.image = img;
}

// Call once the window exists: the UI package makes the app a Dock app when it opens the first one.
void th_menu_bar(void) {
    if (g_item) return;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp activateIgnoringOtherApps:YES];
    g_menu = [Menu new];
    g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *m = [NSMenu new];
    [m addItemWithTitle:@"History" action:@selector(open:) keyEquivalent:@""].target = g_menu;
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Quit tinyhex" action:@selector(quit:) keyEquivalent:@""].target = g_menu;
    g_item.menu = m;
    th_status(0);
    // Closing the window only hides it, so logging out needs its own exit. History is on disk already.
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceWillPowerOffNotification object:nil queue:nil
                                                            usingBlock:^(NSNotification *n) { (void)n; _exit(0); }];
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
    g_results = [NSMutableArray array];
    g_audio = dispatch_queue_create("tinyhex.audio", DISPATCH_QUEUE_SERIAL);
    pthread_t t;
    if (pthread_create(&t, NULL, worker, (void *)CFBridgingRetain(@[text_of(asr, asr_n), text_of(vad, vad_n)])) != 0) return -1;
    pthread_detach(t);
    if (interactive) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) { (void)ok; }];
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});
        if (pthread_create(&t, NULL, key_thread, NULL) == 0) pthread_detach(t);
    }
    return g_pipe[0];
}

// Blocks until an event is ready (command-line mode).
uint64_t th_wait(void) {
    fcntl(g_pipe[0], F_SETFL, 0);
    return th_next();
}
