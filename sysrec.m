/*
 * sysrec.m — record “what’s playing on the speakers” on modern macOS using Core Audio taps
 *
 * Build:
 *   make
 *
 * Run:
 *   ./sysrec              (writes /tmp/system.wav)
 *   kill -TERM <pid>      (clean shutdown + drain)
 *
 * Notes:
 * - Uses CATapDescription + AudioHardwareCreateProcessTap, then creates an Aggregate Device
 *   with kAudioAggregateDeviceTapListKey pointing at the tap UUID.  [oai_citation:1‡Gist](https://gist.github.com/sudara/34f00efad69a7e8ceafa078ea0f76f6f)
 * - IOProc is RT-safe: no locks, no malloc, no syscalls/logging in callback.
 * - Output WAV is PCM16 interleaved.
 *
 * Privacy/TCC:
 * - System audio capture via taps requires user authorization. For a CLI, you may need to
 *   codesign and/or run from an app bundle with NSAudioCaptureUsageDescription.
 */

#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioHardwareTapping.h>
#include <CoreAudio/CATapDescription.h>
#include <AudioToolbox/AudioToolbox.h>
#include <Foundation/Foundation.h>
#include <os/log.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <math.h>
#include <time.h>
#include <stdarg.h>



#define OUT_PATH             "/tmp/system.wav"
#define RB_SIZE              (1024u * 1024u * 16u)   /* 16MB ring buffer */
#define WRITE_CHUNK          (64u * 1024u)           /* 64KB disk chunks */
#define IDLE_USEC            1000u

#define STATS_INTERVAL_SEC   5u
#define DRAIN_TIMEOUT_SEC    3u

#define OUT_BITS             16   /* PCM16 */


// Loggin daemon/launchd friendly

static os_log_t g_log;

static void log_init(void) {
    g_log = os_log_create("sysrec", "main");
}

static void log_infof(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char buf[768];
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    os_log_info(g_log, "%{public}s", buf);
}

static int debug_enabled(void) {
    static int cached = -1;
    if (cached != -1) return cached;
    cached = (getenv("SYSREC_DEBUG") != NULL) ? 1 : 0;
    return cached;
}

static void debugf(const char *fmt, ...) {
    if (!debug_enabled()) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    fflush(stderr);
}



static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}



typedef struct {
    atomic_uint_fast64_t bytes_in_from_ca;
    atomic_uint_fast64_t bytes_enqueued;
    atomic_uint_fast64_t bytes_dropped;
    atomic_uint_fast64_t bytes_written;

    atomic_uint_fast64_t rb_occ_last;
    atomic_uint_fast64_t rb_occ_min;
    atomic_uint_fast64_t rb_occ_max;
} stats_t;

static stats_t g_stats;
static atomic_bool g_seen_nonzero;

static void stats_init(void) {
    atomic_store(&g_stats.bytes_in_from_ca, 0);
    atomic_store(&g_stats.bytes_enqueued,   0);
    atomic_store(&g_stats.bytes_dropped,    0);
    atomic_store(&g_stats.bytes_written,    0);

    atomic_store(&g_stats.rb_occ_last, 0);
    atomic_store(&g_stats.rb_occ_min, (uint64_t)RB_SIZE);
    atomic_store(&g_stats.rb_occ_max, 0);

    atomic_store(&g_seen_nonzero, false);
}

static inline void stats_occ_sample(uint64_t occ) {
    atomic_store_explicit(&g_stats.rb_occ_last, occ, memory_order_relaxed);

    uint64_t cur_min = atomic_load_explicit(&g_stats.rb_occ_min, memory_order_relaxed);
    while (occ < cur_min &&
           !atomic_compare_exchange_weak_explicit(&g_stats.rb_occ_min, &cur_min, occ,
                                                 memory_order_relaxed, memory_order_relaxed)) {}

    uint64_t cur_max = atomic_load_explicit(&g_stats.rb_occ_max, memory_order_relaxed);
    while (occ > cur_max &&
           !atomic_compare_exchange_weak_explicit(&g_stats.rb_occ_max, &cur_max, occ,
                                                 memory_order_relaxed, memory_order_relaxed)) {}

}

// Ring Buffer. SPSC, lock-freem 2-phase memcpy
typedef struct {
    uint8_t *buf;
    atomic_size_t w;
    atomic_size_t r;
} ringbuf_t;

static ringbuf_t rb;

static int rb_init(void) {
    rb.buf = (uint8_t *)malloc(RB_SIZE);
    if (!rb.buf) return -1;
    atomic_store(&rb.w, 0);
    atomic_store(&rb.r, 0);
    return 0;
}

static inline size_t rb_available(void) {
    size_t w = atomic_load_explicit(&rb.w, memory_order_acquire);
    size_t r = atomic_load_explicit(&rb.r, memory_order_acquire);
    return (w + RB_SIZE - r) % RB_SIZE;
}

static inline size_t rb_space(void) {
    return RB_SIZE - rb_available() - 1; /* leave 1 byte empty */
}

static inline void rb_write_bytes(const uint8_t *src, size_t len) {
    size_t w = atomic_load_explicit(&rb.w, memory_order_relaxed);

    size_t first = RB_SIZE - w;
    if (first > len) first = len;

    memcpy(&rb.buf[w], src, first);
    if (first < len) {
        memcpy(&rb.buf[0], src + first, len - first);
        w = len - first;
    } else {
        w = (w + first) % RB_SIZE;
    }

    atomic_store_explicit(&rb.w, w, memory_order_release);
}

static inline size_t rb_read_bytes(uint8_t *dst, size_t maxlen) {
    size_t r = atomic_load_explicit(&rb.r, memory_order_relaxed);
    size_t w = atomic_load_explicit(&rb.w, memory_order_acquire);

    size_t avail = (w + RB_SIZE - r) % RB_SIZE;
    if (avail == 0) return 0;

    size_t n = (avail < maxlen) ? avail : maxlen;

    size_t first = RB_SIZE - r;
    if (first > n) first = n;

    memcpy(dst, &rb.buf[r], first);
    if (first < n) {
        memcpy(dst + first, &rb.buf[0], n - first);
        r = n - first;
    } else {
        r = (r + first) % RB_SIZE;
    }

    atomic_store_explicit(&rb.r, r, memory_order_release);
    return n;
}

static inline void rb_discard_all(void) {
    size_t w = atomic_load_explicit(&rb.w, memory_order_relaxed);
    atomic_store_explicit(&rb.r, w, memory_order_relaxed);
}



typedef struct {
    FILE *f;
    uint32_t bytes;
    uint32_t sample_rate;
    uint16_t channels;
    uint16_t bits;
} wav_t;

static wav_t wav;

static int wav_open(const char *path, uint32_t sample_rate, uint16_t channels, uint16_t bits) {
    wav.f = fopen(path, "wb");
    if (!wav.f) return -1;

    wav.bytes = 0;
    wav.sample_rate = sample_rate;
    wav.channels = channels;
    wav.bits = bits;

    uint32_t byte_rate   = wav.sample_rate * wav.channels * (wav.bits / 8);
    uint16_t block_align = wav.channels * (wav.bits / 8);

    fwrite("RIFF", 1, 4, wav.f);
    uint32_t riff_size_placeholder = 36;
    fwrite(&riff_size_placeholder, 4, 1, wav.f);

    fwrite("WAVE", 1, 4, wav.f);
    fwrite("fmt ", 1, 4, wav.f);

    uint32_t subchunk1 = 16;
    uint16_t audio_fmt = 1; /* PCM */
    fwrite(&subchunk1, 4, 1, wav.f);
    fwrite(&audio_fmt, 2, 1, wav.f);
    fwrite(&wav.channels, 2, 1, wav.f);
    fwrite(&wav.sample_rate, 4, 1, wav.f);
    fwrite(&byte_rate, 4, 1, wav.f);
    fwrite(&block_align, 2, 1, wav.f);
    fwrite(&wav.bits, 2, 1, wav.f);

    fwrite("data", 1, 4, wav.f);
    uint32_t data_size_placeholder = 0;
    fwrite(&data_size_placeholder, 4, 1, wav.f);

    fflush(wav.f);
    return 0;
}

static void wav_finalize_and_close(void) {
    if (!wav.f) return;

    fseek(wav.f, 4, SEEK_SET);
    uint32_t riff_size = 36 + wav.bytes;
    fwrite(&riff_size, 4, 1, wav.f);

    fseek(wav.f, 40, SEEK_SET);
    fwrite(&wav.bytes, 4, 1, wav.f);

    fflush(wav.f);
    fclose(wav.f);
    wav.f = NULL;
}

// Input format - from tap
typedef struct {
    AudioStreamBasicDescription asbd;
    atomic_uint sample_rate;
    atomic_uint channels;
} input_format_t;

static input_format_t g_infmt;


static atomic_bool running = true;

static void handle_stop_signal(int sig) {
    (void)sig;
    atomic_store_explicit(&running, false, memory_order_release);
}



static inline int16_t float_to_s16(float x) {
    if (x > 1.0f)  x = 1.0f;
    if (x < -1.0f) x = -1.0f;
    int v = (int)lrintf(x * 32767.0f);
    if (v > 32767)  v = 32767;
    if (v < -32768) v = -32768;
    return (int16_t)v;
}

static int get_tap_format(AudioObjectID tap, AudioStreamBasicDescription *out_asbd) {
    UInt32 sz = (UInt32)sizeof(*out_asbd);
    AudioObjectPropertyAddress addr = {
        .mSelector = kAudioTapPropertyFormat,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };
    OSStatus st = AudioObjectGetPropertyData(tap, &addr, 0, NULL, &sz, out_asbd);
    return (st == noErr) ? 0 : -1;
}

static CFStringRef copy_tap_uid(AudioObjectID tap) {
    CFStringRef uid = NULL;
    UInt32 sz = (UInt32)sizeof(uid);
    AudioObjectPropertyAddress addr = {
        .mSelector = kAudioTapPropertyUID,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };
    OSStatus st = AudioObjectGetPropertyData(tap, &addr, 0, NULL, &sz, &uid);
    return (st == noErr) ? uid : NULL; /* caller releases */
}


//   Core Audio Tap and  Aggregate Device creation


#define CHK(call) do { OSStatus _s = (call); if (_s != noErr) { err = _s; goto cleanup; } } while (0)

static OSStatus create_global_tap_and_aggregate(AudioObjectID *outTap,
                                                AudioObjectID *outAgg,
                                                AudioStreamBasicDescription *outTapASBD) {
    OSStatus err = noErr;
    AudioObjectID tap = kAudioObjectUnknown;
    AudioObjectID agg = kAudioObjectUnknown;

    CFMutableDictionaryRef tapEntry = NULL;
    CFArrayRef taps = NULL;
    CFMutableDictionaryRef props = NULL;
    CFNumberRef oneNum = NULL;

    @autoreleasepool {
        debugf("creating tap description...");
        NSArray<NSNumber*> *processes = @[]; /* empty list */
        /* “Stereo global tap excluding processes list” pattern used by common examples  [oai_citation:2‡Gist](https://gist.github.com/sudara/34f00efad69a7e8ceafa078ea0f76f6f) */
        CATapDescription *tapDesc = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:processes];
        if (!tapDesc) { err = -1; goto cleanup; }

        debugf("tap description created");

        [tapDesc setMuteBehavior:CATapUnmuted];
        [tapDesc setName:@"sysrec tap"];
        [tapDesc setPrivate:YES];
        [tapDesc setExclusive:YES];

        CHK(AudioHardwareCreateProcessTap(tapDesc, &tap)); /* Apple-documented entrypoint  [oai_citation:3‡Apple Developer](https://developer.apple.com/documentation/CoreAudio/capturing-system-audio-with-core-audio-taps?utm_source=chatgpt.com) */

        debugf("process tap created (id=%u)", (unsigned)tap);

        AudioStreamBasicDescription tapASBD;
        memset(&tapASBD, 0, sizeof(tapASBD));
        if (get_tap_format(tap, &tapASBD) != 0) { err = -2; goto cleanup; }

         debugf("tap format: sr=%.0f ch=%u flags=0x%08x bpf=%u bpp=%u",
             tapASBD.mSampleRate,
             (unsigned)tapASBD.mChannelsPerFrame,
             (unsigned)tapASBD.mFormatFlags,
             (unsigned)tapASBD.mBytesPerFrame,
             (unsigned)tapASBD.mBitsPerChannel);

        /* Unique aggregate UID to avoid “already exists” OSStatus seen in examples  [oai_citation:4‡Gist](https://gist.github.com/sudara/34f00efad69a7e8ceafa078ea0f76f6f) */
        NSString *uid = [NSString stringWithFormat:@"com.local.sysrec.agg.%d.%llu",
                         getpid(), (unsigned long long)now_ns()];

        CFStringRef tapUID = copy_tap_uid(tap);

        debugf("building aggregate device dictionary...");

        debugf("tap UID CFString: %s", tapUID ? [(__bridge NSString *)tapUID UTF8String] : "(null)");
        if (!tapUID) { err = -4; goto cleanup; }

        /*
           IMPORTANT: The kAudioAggregateDevice*Key and kAudioSubTap*Key values in AudioHardware.h
           are C-string macros (e.g. "name", "uid"), not CFString objects.
           We must wrap them with CFSTR(...) before using them as CFDictionary keys.
        */
        int32_t one = 1;
        oneNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &one);
        if (!oneNum) { err = -3; goto cleanup; }

        tapEntry = CFDictionaryCreateMutable(kCFAllocatorDefault,
                                             0,
                                             &kCFTypeDictionaryKeyCallBacks,
                                             &kCFTypeDictionaryValueCallBacks);
        if (!tapEntry) { err = -5; goto cleanup; }
        debugf("tap entry dict created");

        CFDictionarySetValue(tapEntry, CFSTR(kAudioSubTapUIDKey), tapUID);
        debugf("tap entry UID set");
        CFDictionarySetValue(tapEntry, CFSTR(kAudioSubTapDriftCompensationKey), oneNum);

        const void *tapEntries[1] = { tapEntry };
        taps = CFArrayCreate(kCFAllocatorDefault, tapEntries, 1, &kCFTypeArrayCallBacks);
        if (!taps) { err = -6; goto cleanup; }
        debugf("tap list array created");

        props = CFDictionaryCreateMutable(kCFAllocatorDefault,
                                          0,
                                          &kCFTypeDictionaryKeyCallBacks,
                                          &kCFTypeDictionaryValueCallBacks);
        if (!props) { err = -7; goto cleanup; }
        debugf("props dict created");

        CFDictionarySetValue(props, CFSTR(kAudioAggregateDeviceNameKey), CFSTR("sysrec aggregate"));
        CFDictionarySetValue(props, CFSTR(kAudioAggregateDeviceUIDKey), (__bridge CFStringRef)uid);
        CFDictionarySetValue(props, CFSTR(kAudioAggregateDeviceTapListKey), taps);
        CFDictionarySetValue(props, CFSTR(kAudioAggregateDeviceTapAutoStartKey), oneNum);
        CFDictionarySetValue(props, CFSTR(kAudioAggregateDeviceIsPrivateKey), oneNum);

        debugf("creating aggregate device...");

        CHK(AudioHardwareCreateAggregateDevice(props, &agg)); /* tap as input like a mic */

        debugf("aggregate device created (id=%u)", (unsigned)agg);

        if (tapUID) {
            CFRelease(tapUID);
            tapUID = NULL;
        }

        *outTap = tap;
        *outAgg = agg;
        *outTapASBD = tapASBD;
    }

cleanup:
    if (props) CFRelease(props);
    if (taps) CFRelease(taps);
    if (tapEntry) CFRelease(tapEntry);
    if (oneNum) CFRelease(oneNum);
    return err;
}

/*
   IOProc (RT-safe)
   Converts whatever the aggregate provides into PCM16 interleaved and enqueues.
*/

static OSStatus io_proc(AudioDeviceID inDevice,
                        const AudioTimeStamp *inNow,
                        const AudioBufferList *inInputData,
                        const AudioTimeStamp *inInputTime,
                        AudioBufferList *outOutputData,
                        const AudioTimeStamp *inOutputTime,
                        void *inClientData) {
    (void)inDevice; (void)inNow; (void)inInputTime; (void)outOutputData; (void)inOutputTime; (void)inClientData;

    if (!inInputData || inInputData->mNumberBuffers == 0) return noErr;

    /* RT-safe stats */
    for (UInt32 i = 0; i < inInputData->mNumberBuffers; i++) {
        atomic_fetch_add_explicit(&g_stats.bytes_in_from_ca,
                                  inInputData->mBuffers[i].mDataByteSize,
                                  memory_order_relaxed);
    }
    stats_occ_sample((uint64_t)rb_available());

    AudioStreamBasicDescription asbd = g_infmt.asbd;
    const uint32_t ch = atomic_load_explicit(&g_infmt.channels, memory_order_relaxed);

    const int is_float = (asbd.mFormatID == kAudioFormatLinearPCM) &&
                         (asbd.mFormatFlags & kAudioFormatFlagIsFloat);
    const int non_interleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved);

    /* bounded stack scratch */
    uint8_t scratch[4096];
    const size_t scratch_s16_samples = sizeof(scratch) / sizeof(int16_t);

    #define TRY_PUSH(ptr, nbytes) do {                                      \
        size_t _n = (nbytes);                                               \
        if (rb_space() >= _n) {                                             \
            rb_write_bytes((const uint8_t *)(ptr), _n);                     \
            atomic_fetch_add_explicit(&g_stats.bytes_enqueued, _n, memory_order_relaxed); \
        } else {                                                            \
            atomic_fetch_add_explicit(&g_stats.bytes_dropped, _n, memory_order_relaxed);  \
        }                                                                   \
    } while (0)

    /* Case A: Non-interleaved buffers (common) */
    if (non_interleaved && inInputData->mNumberBuffers > 1) {
        const UInt32 nb = inInputData->mNumberBuffers;
        const AudioBuffer *b0 = &inInputData->mBuffers[0];
        if (!b0->mData || b0->mDataByteSize == 0) return noErr;

        size_t frames = 0;
        if (is_float) {
            frames = b0->mDataByteSize / sizeof(float);
        } else {
            frames = b0->mDataByteSize / sizeof(int16_t);
        }

        size_t idx = 0;
        while (idx < frames) {
            size_t frames_chunk = scratch_s16_samples / (ch ? ch : 1);
            if (frames_chunk == 0) break;
            if (frames_chunk > (frames - idx)) frames_chunk = frames - idx;

            int16_t *out_s16 = (int16_t *)scratch;
            size_t out_samples = frames_chunk * (ch ? ch : 1);

            for (size_t f = 0; f < frames_chunk; f++) {
                for (uint32_t c = 0; c < ch; c++) {
                    int16_t v = 0;
                    if (c < nb) {
                        const AudioBuffer *bc = &inInputData->mBuffers[c];
                        if (is_float) {
                            const float *pc = (const float *)bc->mData;
                            v = float_to_s16(pc[idx + f]);
                        } else {
                            const int16_t *pc = (const int16_t *)bc->mData;
                            v = pc[idx + f];
                        }
                    }
                    out_s16[f * ch + c] = v;
                }
            }

            TRY_PUSH(out_s16, out_samples * sizeof(int16_t));
            idx += frames_chunk;
        }
        return noErr;
    }

    /* Case B: Interleaved single buffer */
    {
        const AudioBuffer *b = &inInputData->mBuffers[0];
        if (!b->mData || b->mDataByteSize == 0) return noErr;

        if (is_float) {
            const float *pf = (const float *)b->mData;
            size_t frames = b->mDataByteSize / (sizeof(float) * (ch ? ch : 1));
            size_t idx = 0;

            while (idx < frames) {
                size_t frames_chunk = scratch_s16_samples / (ch ? ch : 1);
                if (frames_chunk == 0) break;
                if (frames_chunk > (frames - idx)) frames_chunk = frames - idx;

                int16_t *out_s16 = (int16_t *)scratch;
                size_t samples = frames_chunk * (ch ? ch : 1);

                size_t base = idx * (ch ? ch : 1);
                for (size_t s = 0; s < samples; s++) {
                    float v = pf[base + s];
                    int16_t sv = float_to_s16(v);
                    out_s16[s] = sv;
                    if (sv != 0) {
                        atomic_store_explicit(&g_seen_nonzero, true, memory_order_relaxed);
                    }
                }

                TRY_PUSH(out_s16, samples * sizeof(int16_t));
                idx += frames_chunk;
            }
        } else {
            /* assume PCM16 interleaved already */
            const uint8_t *p = (const uint8_t *)b->mData;
            size_t left = b->mDataByteSize;

            while (left > 0) {
                size_t n = left;
                if (n > sizeof(scratch)) n = sizeof(scratch);
                memcpy(scratch, p, n);
                TRY_PUSH(scratch, n);
                p += n;
                left -= n;
            }
        }
    }

    return noErr;
}


// Writer thread
static void *writer_thread(void *arg) {
    (void)arg;
    uint8_t *tmp = (uint8_t *)malloc(WRITE_CHUNK);
    if (!tmp) return NULL;

    while (atomic_load_explicit(&running, memory_order_acquire) || rb_available() > 0) {
        size_t n = rb_read_bytes(tmp, WRITE_CHUNK);
        if (n > 0) {
            fwrite(tmp, 1, n, wav.f);
            wav.bytes += (uint32_t)n;
            atomic_fetch_add_explicit(&g_stats.bytes_written, n, memory_order_relaxed);
        } else {
            usleep(IDLE_USEC);
        }
    }

    free(tmp);
    return NULL;
}


// Stats thread
static void print_stats_line(void) {
    uint64_t in_ca   = atomic_load(&g_stats.bytes_in_from_ca);
    uint64_t enq     = atomic_load(&g_stats.bytes_enqueued);
    uint64_t drop    = atomic_load(&g_stats.bytes_dropped);
    uint64_t written = atomic_load(&g_stats.bytes_written);

    uint64_t occ_last = atomic_load(&g_stats.rb_occ_last);
    uint64_t occ_min  = atomic_load(&g_stats.rb_occ_min);
    uint64_t occ_max  = atomic_load(&g_stats.rb_occ_max);

    uint32_t sr = atomic_load(&g_infmt.sample_rate);
    uint32_t ch = atomic_load(&g_infmt.channels);
    uint32_t bytes_per_sec = (sr && ch) ? (sr * ch * (OUT_BITS / 8)) : 1;

    int nonzero = atomic_load_explicit(&g_seen_nonzero, memory_order_relaxed) ? 1 : 0;

    double dropped_sec = (double)drop / (double)bytes_per_sec;
    double written_sec = (double)written / (double)bytes_per_sec;

    log_infof("stats: in_ca=%lluB enq=%lluB drop=%lluB (%.3fs) written=%lluB (%.3fs) nonzero=%s rb_occ(last/min/max)=%llu/%llu/%llu",
              (unsigned long long)in_ca,
              (unsigned long long)enq,
              (unsigned long long)drop, dropped_sec,
              (unsigned long long)written, written_sec,
              nonzero ? "yes" : "no",
              (unsigned long long)occ_last,
              (unsigned long long)occ_min,
              (unsigned long long)occ_max);

    /* os_log goes to Unified Logging; mirror to stderr when debugging in a terminal. */
    if (debug_enabled()) {
        fprintf(stderr,
                "stats: in_ca=%lluB enq=%lluB drop=%lluB (%.3fs) written=%lluB (%.3fs) nonzero=%s rb_occ(last/min/max)=%llu/%llu/%llu\n",
                (unsigned long long)in_ca,
                (unsigned long long)enq,
                (unsigned long long)drop, dropped_sec,
                (unsigned long long)written, written_sec,
                nonzero ? "yes" : "no",
                (unsigned long long)occ_last,
                (unsigned long long)occ_min,
                (unsigned long long)occ_max);
        fflush(stderr);
    }
}

static void *stats_thread(void *arg) {
    (void)arg;
    while (atomic_load_explicit(&running, memory_order_acquire)) {
        sleep(STATS_INTERVAL_SEC);
        print_stats_line();
    }
    print_stats_line();
    return NULL;
}



int main(void) {
    log_init();
    stats_init();

    @autoreleasepool {
        NSString *usage = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSAudioCaptureUsageDescription"];
        if (!usage || usage.length == 0) {
            const char *msg = "warning: NSAudioCaptureUsageDescription not found in Info.plist; system audio tap capture may be denied and produce silence. Build/run via the provided .app bundle (make app) to get the permission prompt.";
            log_infof("%s", msg);
            fprintf(stderr, "%s\n", msg);
        }
    }

    /* signals for clean shutdown */
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_stop_signal;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT,  &sa, NULL);

    if (rb_init() != 0) {
        log_infof("fatal: ring buffer alloc failed");
        return 1;
    }

    AudioObjectID tap = kAudioObjectUnknown;
    AudioObjectID agg = kAudioObjectUnknown;
    AudioStreamBasicDescription tapASBD;
    memset(&tapASBD, 0, sizeof(tapASBD));

    OSStatus err = create_global_tap_and_aggregate(&tap, &agg, &tapASBD);
    if (err != noErr) {
        log_infof("fatal: failed to create tap+aggregate (OSStatus=%d)", (int)err);
        return 2;
    }

    /* cache input format */
    g_infmt.asbd = tapASBD;
    if (tapASBD.mSampleRate > 0.0) atomic_store(&g_infmt.sample_rate, (unsigned)tapASBD.mSampleRate);
    if (tapASBD.mChannelsPerFrame > 0) atomic_store(&g_infmt.channels, (unsigned)tapASBD.mChannelsPerFrame);

    uint32_t sr = atomic_load(&g_infmt.sample_rate);
    uint16_t ch = (uint16_t)atomic_load(&g_infmt.channels);

    if (wav_open(OUT_PATH, sr, ch, OUT_BITS) != 0) {
        log_infof("fatal: failed to open wav at %s", OUT_PATH);
        AudioHardwareDestroyAggregateDevice(agg);
        AudioHardwareDestroyProcessTap(tap);
        return 3;
    }

    pthread_t wt, stt;
    if (pthread_create(&wt, NULL, writer_thread, NULL) != 0) {
        log_infof("fatal: writer thread create failed");
        wav_finalize_and_close();
        AudioHardwareDestroyAggregateDevice(agg);
        AudioHardwareDestroyProcessTap(tap);
        return 4;
    }
    pthread_create(&stt, NULL, stats_thread, NULL);

    /* start IOProc on aggregate device */
    AudioDeviceIOProcID proc_id = NULL;
    OSStatus st = AudioDeviceCreateIOProcID(agg, io_proc, NULL, &proc_id);
    if (st != noErr || !proc_id) {
        log_infof("fatal: AudioDeviceCreateIOProcID failed (%d)", (int)st);
        atomic_store(&running, false);
        pthread_join(wt, NULL);
        pthread_join(stt, NULL);
        wav_finalize_and_close();
        AudioHardwareDestroyAggregateDevice(agg);
        AudioHardwareDestroyProcessTap(tap);
        return 5;
    }

    st = AudioDeviceStart(agg, proc_id);
    if (st != noErr) {
        log_infof("fatal: AudioDeviceStart failed (%d)", (int)st);
        AudioDeviceDestroyIOProcID(agg, proc_id);
        atomic_store(&running, false);
        pthread_join(wt, NULL);
        pthread_join(stt, NULL);
        wav_finalize_and_close();
        AudioHardwareDestroyAggregateDevice(agg);
        AudioHardwareDestroyProcessTap(tap);
        return 6;
    }

    log_infof("recording started: %s (sr=%u ch=%u)", OUT_PATH, sr, (unsigned)ch);

    while (atomic_load_explicit(&running, memory_order_acquire)) {
        sleep(1);
    }

    log_infof("shutdown requested: stopping device");
    AudioDeviceStop(agg, proc_id);
    AudioDeviceDestroyIOProcID(agg, proc_id);

    /* drain with timeout */
    uint64_t deadline = now_ns() + (uint64_t)DRAIN_TIMEOUT_SEC * 1000000000ull;
    while (rb_available() > 0 && now_ns() < deadline) {
        usleep(1000);
    }
    if (rb_available() > 0) {
        uint64_t left = rb_available();
        log_infof("drain timeout reached; discarding %llu bytes", (unsigned long long)left);
        rb_discard_all();
    } else {
        log_infof("drain complete");
    }

    pthread_join(wt, NULL);
    pthread_join(stt, NULL);

    wav_finalize_and_close();

    /* Cleanup tap/agg (async destroy is fine) */
    AudioHardwareDestroyAggregateDevice(agg);
    AudioHardwareDestroyProcessTap(tap);

    log_infof("shutdown complete");
    return 0;
}
