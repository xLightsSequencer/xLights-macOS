/***************************************************************
 * This source files comes from the xLights project
 * https://www.xlights.org
 * https://github.com/xLightsSequencer/xLights
 * See the github commit history for a record of contributing
 * developers.
 * Copyright claimed based on commit dates recorded in Github
 * License: https://github.com/xLightsSequencer/xLights/blob/master/License.txt
 **************************************************************/

// AVFoundation + VideoToolbox + CoreImage + Accelerate decode that
// backs `src-core/media/AVFoundationVideoReader.cpp`. All Apple SDK
// dependencies are isolated here so src-core stays
// Apple-framework-free.
//
// Concurrency design: VideoEffect's "Per Model" render style on a group
// causes one VideoReader per child model. Before this layer, each
// reader held its own AVAssetReader + VTDecompressionSession for the
// lifetime of the effect — a group of 50 models meant 50 decoder
// sessions held simultaneously, which exhausts macOS's VideoToolbox
// session budget and stalls the render. We collapse that here:
//   * One `SharedDecoder` per resolved file path, refcounted across
//     all `VideoReaderHandle` clients that reference the same file.
//   * SharedDecoder owns a small pool of "lanes" (AVAssetReader +
//     optional VTDecompressionSession). Default 2 per file; LRU-evicted
//     when all lanes are positioned far from a new request.
//   * SharedDecoder maintains a small LRU cache of decoded frames at
//     native resolution (BGRA CVPixelBuffer). PerModel siblings at the
//     same timeline frame all want the same source frame — first
//     client decodes, the rest hit cache.
//   * VideoReaderHandle is now a thin per-client shell: it holds the
//     scale-target size, per-client output buffer, and a per-client
//     scaler (VTPixelTransferSession or CIContext). The handle pulls a
//     native-resolution frame from SharedDecoder and scales/converts
//     it into the requested output format. Scaling is done outside the
//     SharedDecoder mutex so per-client work runs in parallel.

#include "AVFoundationVideoBridge.h"

#include <TargetConditionals.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreImage/CoreImage.h>
#import <Accelerate/Accelerate.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <climits>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <thread>
#include <chrono>
#include <memory>
#include <mutex>
#include <queue>
#include <shared_mutex>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>
#include <sys/stat.h>

#if defined(__ARM_NEON) || defined(__ARM_NEON__)
#include <arm_neon.h>
#define XL_HAS_NEON 1
#else
#define XL_HAS_NEON 0
#endif

#include <log.h>

namespace {

// Mirror of FFmpeg's videotoolbox hwaccel init probe. Some H.264 streams
// (notably High@L1.0 with B-frames at very small resolutions) pass
// AVAssetReader's setup but cause its internal HW decoder to silently
// wedge mid-stream. This probe asks VideoToolbox if it can hardware-decode
// the format description; if not, we route the file through a manual
// VTDecompressionSession with HW disabled.
bool probeHardwareDecoderSupport(AVAssetTrack* track) {
    if (!track) return false;
    NSArray* formatDescs = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    formatDescs = track.formatDescriptions;
#pragma clang diagnostic pop
    if (formatDescs.count == 0) return true;

    CMVideoFormatDescriptionRef formatDesc = (__bridge CMVideoFormatDescriptionRef)formatDescs[0];

    NSDictionary* spec = @{
        (NSString*)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: @YES
    };
    NSDictionary* dstAttrs = @{
        (NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };

    VTDecompressionSessionRef session = nullptr;
    OSStatus status = VTDecompressionSessionCreate(
        kCFAllocatorDefault,
        formatDesc,
        (__bridge CFDictionaryRef)spec,
        (__bridge CFDictionaryRef)dstAttrs,
        nullptr,
        &session);

    if (session) {
        VTDecompressionSessionInvalidate(session);
        CFRelease(session);
    }
    return status == noErr;
}

// AVFoundation's QuickTime decoder accepts rawvideo MOV with codec_tag='raw '
// but only decodes it when the row stride is a multiple of 8 bytes. For rgb24
// (3 bpp) that means width must be a multiple of 8. Otherwise AVAssetReader
// silently produces zero samples (no error). Detect this so the caller can
// route around AVFoundation — on desktop the FFmpeg fallback in
// VideoReader.cpp handles rawvideo natively; on iPad the caller will surface
// "video unreadable" which is honest about the platform constraint.
bool isRawvideoUnalignedStride(AVAssetTrack* track) {
    if (!track) return false;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray* formatDescs = track.formatDescriptions;
#pragma clang diagnostic pop
    if (formatDescs.count == 0) return false;
    CMVideoFormatDescriptionRef fd = (__bridge CMVideoFormatDescriptionRef)formatDescs[0];
    FourCharCode codec = CMFormatDescriptionGetMediaSubType((CMFormatDescriptionRef)fd);
    constexpr FourCharCode kRawTag = ('r' << 24) | ('a' << 16) | ('w' << 8) | ' ';
    if (codec != kRawTag) return false;
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fd);
    return (dims.width * 3) % 8 != 0;
}

// Rawvideo support: rather than route through AVFoundation's QuickTime
// decoder or VTDecompressionSession (neither of which reliably handle
// `raw `-style codecs), we treat AVAssetReader as a pure demuxer
// (outputSettings = nil) and convert the sample bytes to BGRA ourselves.
// Works for any stride and on iPad (no FFmpeg fallback there).
enum class RawPixelLayout {
    None,
    RGB24,   // FFmpeg pix_fmt rgb24 → MOV FourCC 'raw ', depth=24
    BGR24,   // FFmpeg pix_fmt bgr24 → MOV FourCC '24BG'
    RGBA,    // FFmpeg pix_fmt rgba  → MOV FourCC 'RGBA'
    BGRA,    // FFmpeg pix_fmt bgra  → MOV FourCC 'BGRA'
    ARGB,    // FFmpeg pix_fmt argb  → MOV FourCC 'raw ', depth=32
    ABGR,    // FFmpeg pix_fmt abgr  → MOV FourCC 'ABGR'
};

const char* rawPixelLayoutName(RawPixelLayout l) {
    switch (l) {
    case RawPixelLayout::RGB24: return "RGB24";
    case RawPixelLayout::BGR24: return "BGR24";
    case RawPixelLayout::RGBA:  return "RGBA";
    case RawPixelLayout::BGRA:  return "BGRA";
    case RawPixelLayout::ARGB:  return "ARGB";
    case RawPixelLayout::ABGR:  return "ABGR";
    case RawPixelLayout::None:  return "none";
    }
    return "?";
}

int rawPixelBytesPerPixel(RawPixelLayout l) {
    switch (l) {
    case RawPixelLayout::RGB24:
    case RawPixelLayout::BGR24:
        return 3;
    case RawPixelLayout::RGBA:
    case RawPixelLayout::BGRA:
    case RawPixelLayout::ARGB:
    case RawPixelLayout::ABGR:
        return 4;
    case RawPixelLayout::None:
        return 0;
    }
    return 0;
}

// Media subtypes are usually printable FourCCs ('avc1', 'raw '), but
// uncompressed tracks come back as small kCVPixelFormatType_* integers
// (24-bit RGB is 0x18) whose bytes are control characters in a log line.
static std::string fourCCName(FourCharCode code) {
    char tag[4] = { (char)((code >> 24) & 0xff), (char)((code >> 16) & 0xff),
                    (char)((code >> 8) & 0xff),  (char)(code & 0xff) };
    for (char c : tag) {
        if ((unsigned char)c < 0x20 || (unsigned char)c > 0x7e) {
            return fmt::format("0x{:08x}", (uint32_t)code);
        }
    }
    return std::string(tag, 4);
}

RawPixelLayout detectRawPixelLayout(AVAssetTrack* track) {
    if (!track) return RawPixelLayout::None;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray* formatDescs = track.formatDescriptions;
#pragma clang diagnostic pop
    if (formatDescs.count == 0) return RawPixelLayout::None;
    CMVideoFormatDescriptionRef fd = (__bridge CMVideoFormatDescriptionRef)formatDescs[0];
    FourCharCode codec = CMFormatDescriptionGetMediaSubType((CMFormatDescriptionRef)fd);

    // AVFoundation normalizes MOV rawvideo codec tags to CoreVideo
    // pixel-format types: 'raw '+depth=24 surfaces as
    // kCVPixelFormatType_24RGB (0x00000018), 'raw '+depth=32 as
    // kCVPixelFormatType_32ARGB (0x00000020). The other layouts come
    // through with FourCC-valued kCVPixelFormatType_* constants
    // ('24BG', 'BGRA', 'RGBA', 'ABGR'), so the same switch handles both.
    switch (codec) {
    case kCVPixelFormatType_24RGB:  return RawPixelLayout::RGB24;
    case kCVPixelFormatType_24BGR:  return RawPixelLayout::BGR24;
    case kCVPixelFormatType_32RGBA: return RawPixelLayout::RGBA;
    case kCVPixelFormatType_32BGRA: return RawPixelLayout::BGRA;
    case kCVPixelFormatType_32ARGB: return RawPixelLayout::ARGB;
    case kCVPixelFormatType_32ABGR: return RawPixelLayout::ABGR;
    default:
        break;
    }
    
    // fallback if avfoudation decides to return the proper fourcc
    auto fcc = [](char a, char b, char c, char d) -> FourCharCode {
        return ((FourCharCode)(unsigned char)a << 24) |
               ((FourCharCode)(unsigned char)b << 16) |
               ((FourCharCode)(unsigned char)c << 8)  |
               ((FourCharCode)(unsigned char)d);
    };
    spdlog::info("AVFoundationVideoBridge: track codec FourCC = '{}' (0x{:08x})", fourCCName(codec), codec);

    if (codec == fcc('2','4','B','G')) return RawPixelLayout::BGR24;
    if (codec == fcc('R','G','B','A')) return RawPixelLayout::RGBA;
    if (codec == fcc('B','G','R','A')) return RawPixelLayout::BGRA;
    if (codec == fcc('A','B','G','R')) return RawPixelLayout::ABGR;
    if (codec == fcc('r','a','w',' ')) {
        int depth = 0;
        CFNumberRef depthRef = (CFNumberRef)CMFormatDescriptionGetExtension(
            (CMFormatDescriptionRef)fd, kCMFormatDescriptionExtension_Depth);
        if (depthRef) CFNumberGetValue(depthRef, kCFNumberIntType, &depth);
        return (depth == 32) ? RawPixelLayout::ARGB : RawPixelLayout::RGB24;
    }
    return RawPixelLayout::None;
}

// Convert one frame from any supported rawvideo layout into BGRA.
// Source and destination strides are independent; both must be at least
// width * bytesPerPixel and width * 4 respectively.
void convertRawFrameToBGRA(RawPixelLayout layout,
                           const uint8_t* src, size_t srcStride,
                           uint8_t* dst, size_t dstStride,
                           int w, int h) {
    switch (layout) {
    case RawPixelLayout::RGB24:
        for (int y = 0; y < h; y++) {
            const uint8_t* s = src + y * srcStride;
            uint8_t* d = dst + y * dstStride;
            for (int x = 0; x < w; x++) {
                d[0] = s[2]; d[1] = s[1]; d[2] = s[0]; d[3] = 255;
                s += 3; d += 4;
            }
        }
        break;
    case RawPixelLayout::BGR24:
        for (int y = 0; y < h; y++) {
            const uint8_t* s = src + y * srcStride;
            uint8_t* d = dst + y * dstStride;
            for (int x = 0; x < w; x++) {
                d[0] = s[0]; d[1] = s[1]; d[2] = s[2]; d[3] = 255;
                s += 3; d += 4;
            }
        }
        break;
    case RawPixelLayout::RGBA: {
        vImage_Buffer s = { (void*)src, (vImagePixelCount)h, (vImagePixelCount)w, srcStride };
        vImage_Buffer d = { dst, (vImagePixelCount)h, (vImagePixelCount)w, dstStride };
        const uint8_t map[4] = { 2, 1, 0, 3 };
        vImagePermuteChannels_ARGB8888(&s, &d, map, kvImageNoFlags);
        break;
    }
    case RawPixelLayout::BGRA:
        if (srcStride == dstStride) {
            memcpy(dst, src, (size_t)dstStride * h);
        } else {
            for (int y = 0; y < h; y++) {
                memcpy(dst + y * dstStride, src + y * srcStride, (size_t)w * 4);
            }
        }
        break;
    case RawPixelLayout::ARGB: {
        vImage_Buffer s = { (void*)src, (vImagePixelCount)h, (vImagePixelCount)w, srcStride };
        vImage_Buffer d = { dst, (vImagePixelCount)h, (vImagePixelCount)w, dstStride };
        const uint8_t map[4] = { 3, 2, 1, 0 };
        vImagePermuteChannels_ARGB8888(&s, &d, map, kvImageNoFlags);
        break;
    }
    case RawPixelLayout::ABGR: {
        vImage_Buffer s = { (void*)src, (vImagePixelCount)h, (vImagePixelCount)w, srcStride };
        vImage_Buffer d = { dst, (vImagePixelCount)h, (vImagePixelCount)w, dstStride };
        const uint8_t map[4] = { 1, 2, 3, 0 };
        vImagePermuteChannels_ARGB8888(&s, &d, map, kvImageNoFlags);
        break;
    }
    case RawPixelLayout::None:
        break;
    }
}

} // namespace

namespace AppleAVFoundationVideoBridge {

namespace {

// Lane budget per file. Legacy AVAssetReader decoders use only the first
// TWO (the gate-proven configuration — see selectLane); generator-mode
// chains may use all four, one per concurrent playback corridor — a
// corridor without a chain keeps stealing, and every steal re-decodes a
// GOP prefix. Chains are cheap (a cursor + VT session, no AVAssetReader).
constexpr int kLanesPerFile = 4;
constexpr int kLegacyLanesPerFile = 2;

// Native-resolution frame cache capacity per file. With a single video
// being shared by PerModel siblings, the cache typically holds
// (current frame + read-ahead) — a few frames is plenty. Bigger caches
// just trade memory for tolerance to wider playhead spread.
constexpr int kCacheCapacity = 64;

// Frame counts are resolution-blind: 64 frames is 506MB of 1080p but 2GB of
// 4K, and a show can hold one decoder per referenced path at once. Both
// caches are therefore also bounded in bytes, measured from the decoded
// buffer itself so a decode-scaled file is charged its real size. Purely an
// eviction policy — it cannot change decoded output.
//
// The floors are load-bearing, not defensive. A private cache smaller than
// one read-ahead batch round-robins over its own entries as it stashes them,
// so it never serves a hit and every frame falls through to the shared
// decoder mutex; measured at 4 slots against kReadAheadFrames=8 that turned
// an 88s render into >18 minutes. Keep both floors above the read-ahead
// window — a very large frame then still costs floor x frame, and shrinking
// the frame (decode-scale) is the lever that helps there, not a smaller cache.
constexpr int kMinCacheFrames = 24;
constexpr int64_t kDefaultCacheBudgetMB = 512;
constexpr int64_t kDefaultPrivCacheBudgetMB = 96;

// Scaled-output cache budget per file (see insertScaled). Sized in bytes for
// the same reason as the two above: an entry is one consumer's finished frame,
// which ranges from a few KB on a small model to megabytes on a whole-house
// buffer, so any fixed entry count is either useless or unbounded. A scaled
// entry is far cheaper than the native frame it replaces — an 800x286 RGB
// output is 686KB against 13MB for the 2400x1350 decode behind it — so a small
// budget covers a whole clip and turns every later effect that reuses that clip
// at the same output size into a hit that skips both decode and scale.
constexpr int64_t kDefaultScaledCacheBudgetMB = 128;
constexpr size_t kMinScaledCacheEntries = 48;

// 0 disables the budget (frame-count behaviour only).
int64_t budgetBytesFromEnv(const char* var, int64_t defaultMB) {
    const char* e = getenv(var);
    const int64_t mb = e != nullptr ? (int64_t)strtol(e, nullptr, 10) : defaultMB;
    return mb > 0 ? mb * 1024 * 1024 : 0;
}
int64_t sharedCacheBudgetBytes() {
    static const int64_t v = budgetBytesFromEnv("XL_VIDEO_CACHE_MB", kDefaultCacheBudgetMB);
    return v;
}
int64_t privCacheBudgetBytes() {
    static const int64_t v = budgetBytesFromEnv("XL_VIDEO_HANDLE_CACHE_MB", kDefaultPrivCacheBudgetMB);
    return v;
}
int64_t scaledCacheBudgetBytes() {
    static const int64_t v = budgetBytesFromEnv("XL_VIDEO_SCALED_CACHE_MB", kDefaultScaledCacheBudgetMB);
    return v;
}
// Smallest native frame worth applying that fallback to — roughly 720p. Below
// this the whole cache for a file is tens of MB, so there is nothing to buy
// with the headroom it spends.
constexpr int64_t kDecodeScaleMinFrameBytes = 2 * 1024 * 1024;

// Largest reduction the media engine may perform unaided when the AA headroom
// would otherwise clamp the decode to native (see the decode-scale block).
// <= 1 disables that fallback, restoring decode-at-native there.
double maxVTReduction() {
    static const double v = [] {
        const char* e = getenv("XL_VIDEO_MAX_VT_FACTOR");
        return e != nullptr ? atof(e) : 2.0;
    }();
    return v;
}

// Frames of `frameBytes` a budget allows, floored at `floorFrames` and never
// above `maxFrames`. An unset budget leaves the count-based cap in charge.
int framesForBudget(int64_t budgetBytes, int64_t frameBytes, int floorFrames, int maxFrames) {
    if (budgetBytes <= 0 || frameBytes <= 0) {
        return maxFrames;
    }
    const int64_t n = budgetBytes / frameBytes;
    return (int)std::clamp<int64_t>(n, floorFrames, maxFrames);
}

// After serving the requested frame we opportunistically decode K more
// frames so the next forward request becomes a cache hit rather than
// triggering a fresh `copyNextSampleBuffer` cycle. With per-handle private
// caches in front of the shared cache, this also defines how many frames
// each consumer can pre-load on a single SharedDecoder mutex acquisition;
// bigger value = more work per acquisition but fewer acquisitions overall.
constexpr int kReadAheadFrames = 8;

// Compressed samples fetched per generator request, capped by size so that
// all-intra and raw files don't hold dozens of large frames per chain.
constexpr int64_t kMaxSampleBatch = 32;
constexpr int64_t kSampleBatchBytes = 4 * 1024 * 1024;
// For compressed files whose track doesn't report its data size.
constexpr int64_t kUnknownSizeSampleBatch = 4;

// Unreadable stretches in a row that a chain skips before it gives up, so a
// truncated file ends quickly.
constexpr int kMaxUnreadableRuns = 8;

// AVAssetReader is forward-only. If a new request is more than this far
// ahead of an active lane, recreating the reader at the target is
// cheaper than decoding-and-discarding everything in between. Matches
// the legacy GetNextFrame threshold.
constexpr int kForwardSkipMS = 1000;

// Match the legacy max-B-frame-delay assumption: VT can hold up to this
// many out-of-order frames before we can pop the next in PTS order.
constexpr int kMaxBFrameDelay = 2;

// Internal decoder interface that VideoReaderHandle calls through. Two
// concrete implementations:
//   * SharedDecoder — multi-lane AVAssetReader pipeline used by the render
//     threads. One instance per file, shared across N consumers, with
//     read-ahead caching to keep mutex contention low.
//   * AVPlayerDecoder — AVPlayer + AVPlayerItemVideoOutput used by the
//     main-thread preview panel. Uses one VTDecompressionSession (vs the
//     SharedDecoder's two lanes) so it doesn't eat extra hardware decode
//     slots that the render path needs. Pays a per-frame seek cost but
//     stays well within the "live playback" perf budget the preview
//     window needs.
class IDecoder {
public:
    // Read-ahead frames returned alongside an obtainFrame result. The
    // VideoReaderHandle stashes these in its private (lock-free) cache so
    // forward-stepping callers don't reacquire the SharedDecoder mutex on
    // every frame. AVPlayerDecoder always returns an empty vector — it
    // serves a single consumer and doesn't pre-decode.
    struct ReadAheadFrame {
        int64_t ptsMs;
        CVPixelBufferRef pixelBuffer; // retained
    };

    virtual ~IDecoder() = default;
    virtual bool isValid() const = 0;
    // Rawvideo direct-demux file (see IsFrameIndependent in the header).
    virtual bool isRawDemux() const { return false; }
    // Manual software VTDecompressionSession path — its lanes still open
    // mid-stream (compressed-sample discard can't establish decoder state),
    // so multi-position access isn't byte-deterministic; excluded from
    // frame-parallel via IsFrameIndependent.
    virtual bool isSWDecode() const { return false; }
    virtual int getNativeWidth() const = 0;
    virtual int getNativeHeight() const = 0;
    virtual double getLengthMS() const = 0;
    virtual long getFrameCount() const = 0;
    virtual int getFrameMS() const = 0;
    virtual float getNominalFrameRate() const = 0;
    virtual const std::string& getFilename() const = 0;

    // The pts (ms) of the frame that serves targetMS under the
    // round-to-nearest rule, when the decoder has an authoritative
    // sample-table index; the last frame's for any target after it.
    // -2 = no index (caller uses heuristics).
    virtual int idealFramePts(int /*targetMS*/) const { return -2; }

    // Returns the frame at or just before timestampMS as a retained
    // CVPixelBufferRef at native resolution. Caller owns the retain and
    // must CVBufferRelease when done. Writes the frame's actual ptsMs and
    // the file's firstFramePos (-1 until known) on success. Sets outAtEnd
    // when no more frames are available. `consumer` is the calling
    // client's identity (treated as opaque pointer); SharedDecoder uses it
    // to track per-consumer playback positions for cache-eviction
    // accounting. AVPlayerDecoder ignores it. Pass nullptr if there's no
    // stable consumer identity.
    virtual CVPixelBufferRef obtainFrame(int timestampMS, int gracetimeMS,
                                          int& outPtsMs, int& outFirstFramePos,
                                          bool& outAtEnd, void* consumer, uint64_t group,
                                          std::vector<ReadAheadFrame>& outReadAhead) = 0;

    // Scaled-output cache (SharedDecoder only): converted per-consumer-format
    // frames keyed by (dims, format, algorithm, ideal pts). Serves the
    // repeated-frame hits the per-handle double buffer catches serially but
    // frame-parallel clones cannot (consecutive repeats land on different
    // clones). Byte-safe: entries are the exact deterministic pipeline output.
    virtual bool lookupScaled(int /*w*/, int /*h*/, int /*fmt*/, int /*alg*/, int /*idealPts*/,
                              void* /*dst*/, size_t /*dstBytes*/) { return false; }
    virtual void insertScaled(int /*w*/, int /*h*/, int /*fmt*/, int /*alg*/, int /*idealPts*/,
                              const void* /*src*/, size_t /*bytes*/) {}

    // Remove a consumer from the position-tracking map. Called from
    // VideoReaderHandle destructor so we don't keep "ghost" consumers
    // pinning cache regions after they're gone. AVPlayerDecoder ignores.
    virtual void forgetConsumer(void* consumer) = 0;
};

class SharedDecoder : public IDecoder {
public:
    SharedDecoder() = default;
    SharedDecoder(const SharedDecoder&) = delete;
    SharedDecoder& operator=(const SharedDecoder&) = delete;
    ~SharedDecoder() override;

    bool open(const std::string& filename, const std::string& key, int maxDecodeW, int maxDecodeH);
    // Stand-in for a file VideoToolbox already rejected: invalid, never opened.
    void markRejected(const std::string& fname) { filename = fname; openFailed = true; }
    bool wasRejectedByVideoToolbox() const { return rejectedByVideoToolbox; }

    bool isValid() const override { return valid && !openFailed; }
    // Only the legacy reader path is access-pattern dependent; generator raw
    // frames are a pure function of (file, pts).
    bool isRawDemux() const override { return useRawDecode && !useGenerator; }
    bool isSWDecode() const override { return useSoftwareDecode; }

    int getNativeWidth() const override { return nativeWidth; }
    int getNativeHeight() const override { return nativeHeight; }
    double getLengthMS() const override { return lengthMS; }
    long getFrameCount() const override { return frames; }
    int getFrameMS() const override { return frameMS; }
    float getNominalFrameRate() const override { return nominalFrameRate; }
    const std::string& getFilename() const override { return filename; }

    CVPixelBufferRef obtainFrame(int timestampMS, int gracetimeMS,
                                  int& outPtsMs, int& outFirstFramePos,
                                  bool& outAtEnd, void* consumer, uint64_t group,
                                  std::vector<ReadAheadFrame>& outReadAhead) override;

    // Concurrent-slow-path variant for generator-mode decoders: decode runs
    // with the mutex RELEASED (lane owned via Lane::busy), so cache hits and
    // other chains proceed during a miss's decode.
    CVPixelBufferRef obtainFrameGenerator(int timestampMS, int gracetimeMS,
                                          int& outPtsMs, int& outFirstFramePos,
                                          bool& outAtEnd, void* consumer, uint64_t group,
                                          std::vector<ReadAheadFrame>& outReadAhead);

    bool lookupScaled(int w, int h, int fmt, int alg, int idealPts,
                      void* dst, size_t dstBytes) override;
    void insertScaled(int w, int h, int fmt, int alg, int idealPts,
                      const void* src, size_t bytes) override;

    void forgetConsumer(void* consumer) override;

private:
    struct Lane {
        AVAssetReader* reader = nil;
        AVAssetReaderTrackOutput* trackOutput = nil;
        VTDecompressionSessionRef vtSession = nullptr;
        CMVideoFormatDescriptionRef cachedFormatDesc = nullptr;

        struct DecodedEntry {
            CVImageBufferRef image; // retained
            int64_t ptsMs;
            bool operator<(const DecodedEntry& o) const { return ptsMs > o.ptsMs; }
        };
        std::priority_queue<DecodedEntry, std::vector<DecodedEntry>> ptsQueue;
        std::mutex queueMutex;

        // Rawvideo only: the first not-discarded sample from openAt's
        // demux-forward positioning (see openAt). decodeNextRaw consumes it
        // before pulling from the reader.
        CMSampleBufferRef pendingSample = nullptr;

        // Canonical-origin generator chain (SharedDecoder::useGenerator):
        // compressed samples come from AVSampleBufferGenerator via this
        // cursor (decode order) and are decoded through OUR vtSession. The
        // chain starts at a container sync sample chosen by computeOrigin,
        // making every emitted frame's bytes a pure function of (file, pts)
        // — independent of access pattern (see decodeNextGenerator).
        AVSampleCursor* cursor = nil;
        // Copy pool for VT session outputs. Decoded surfaces are copied
        // INSIDE vtOutputCallback — the only window where the buffer is
        // guaranteed untouched — because decoder pools have been observed to
        // rewrite surfaces that external code still holds CVBufferRetains on
        // (isolated wrong frames under async pipelining; the same "leftover
        // blotches" class the AVAssetReader path needs alwaysCopies=YES for).
        CVPixelBufferPoolRef outCopyPool = nullptr;
        int outCopyW = 0;
        int outCopyH = 0;

        // Compressed-sample batch from one generator request: each request
        // is a synchronous Mach IPC to mediaserverd, so fetching per-sample
        // dominated decode wall (and wedged under contention). Samples are
        // split out locally for VT.
        CMSampleBufferRef genBatch = nullptr;
        CFIndex genBatchCount = 0;
        CFIndex genBatchNext = 0;
        int64_t genSinglesLeft = 0; // a batch failed; read this many one at a time
        void releaseGenBatch();
        int64_t decodeIdx = 0;    // next decode-order sample to feed
        size_t nextPtsIdx = 0;    // next ptsIndex position expected to emit
        int originPts = 0;        // chain origin pts; earlier outputs discarded
        int fedSinceEmit = 0;     // lost-frame guard
        int unreadableRuns = 0;   // skips since the last readable sample
        std::unordered_set<int> lostPts; // skipped frames, never to be emitted
        // Frames VideoToolbox refused as bad data (reported asynchronously
        // through vtOutputCallback on the generator path).
        std::atomic<int> vtBadDataErrors{0};

        // Concurrent generator chains only: owned by a consumer currently
        // decoding OUTSIDE the SharedDecoder mutex. Set/cleared under the
        // mutex; a busy lane is invisible to selectLane and its fields
        // belong to the owner until released. busyFrom/ToMS is the pts span
        // the owner's decode will populate — consumers whose target falls
        // inside it wait for the owner's inserts instead of claiming
        // another lane.
        bool busy = false;
        int busyFromMS = 0;
        int busyToMS = 0;
        // Corridor that owns this chain (generator mode). A corridor keeps
        // its chain across requests; other corridors never steal a chain
        // whose owner is alive unless no other lane exists — every steal
        // that repositions re-decodes a GOP prefix.
        uint64_t ownerGroup = 0;

        bool demuxAtEnd = false;
        bool active = false;
        // Opened mid-file on the AVAssetReader path: the first frame out is the one
        // on screen there, with that time in place of its own.
        bool firstIsRelabelled = false;
        int curPos = -1000;
        int64_t lastUsedTick = 0;

        ~Lane() { close(); }

        void close();
        bool openAt(SharedDecoder* dec, int timestampMS);

        // Returns retained CVPixelBufferRef + ptsMs of the next frame in
        // pts order. Returns nullptr when no more frames (sets
        // demuxAtEnd or leaves it false on transient failures).
        CVPixelBufferRef decodeNext(SharedDecoder* dec, int& outPtsMs);

    private:
        CVPixelBufferRef decodeNextHW(SharedDecoder* dec, int& outPtsMs);
        CVPixelBufferRef decodeNextSW(SharedDecoder* dec, int& outPtsMs);
        CVPixelBufferRef decodeNextRaw(SharedDecoder* dec, int& outPtsMs);

        bool openAtGenerator(SharedDecoder* dec, int timestampMS);
        CVPixelBufferRef decodeNextGenerator(SharedDecoder* dec, int& outPtsMs);
        // Feed one compressed sample from the cursor through vtSession.
        // Advances cursor/decodeIdx. False = no more samples / hard failure.
        bool feedGeneratorSample(SharedDecoder* dec);
        // Move past an unreadable sample to the next sync sample. False when
        // there is none, or too many stretches in a row were unreadable.
        bool skipUnreadableSample(SharedDecoder* dec);

        bool ensureVTSession(CMVideoFormatDescriptionRef formatDesc, bool allowHW, SharedDecoder* dec);

        static void vtOutputCallback(void* refCon, void* sourceFrameRefCon,
                                     OSStatus status, VTDecodeInfoFlags infoFlags,
                                     CVImageBufferRef imageBuffer,
                                     CMTime pts, CMTime duration);

        int queueSize() {
            std::lock_guard<std::mutex> lk(queueMutex);
            return (int)ptsQueue.size();
        }
    };

    // Picks (and marks recently-used) a lane for targetMS.
    // outOpenAtMS = -1 when the lane is positioned and ready; otherwise the
    // caller must call lane->openAt(this, outOpenAtMS) itself, OUTSIDE the
    // decoder mutex (a HW/raw reopen decode-discards the prefix from 0).
    Lane* selectLane(int targetMS, int gracetimeMS, int& outOpenAtMS);

    // Cache lookup: return retained pixel buffer (and its pts) for the
    // frame whose [pts, pts+frameMS) interval contains targetMS, or
    // nullptr on miss. Read-only — safe to call under a shared lock.
    // The pts (ms, presentation order) of the frame that serves targetMS
    // under the round-to-nearest rule, from the sample-table index.
    // -2 = no index available (caller falls back to heuristics).
    // The last frame serves every target after it: callers have already turned
    // away anything past the clip's length, and the file's audio can outlast
    // its video.
    int idealFramePts(int targetMS) const override {
        const int lo = targetMS - frameMS / 2;
        if (emitIndex.empty()) {
            const int last = noIndexLastPts.load(std::memory_order_relaxed);
            return last >= 0 && lo > last ? last : -2;
        }
        auto it = std::lower_bound(emitIndex.begin(), emitIndex.end(), lo);
        if (firstCutMs > 0 && it == emitIndex.begin() && targetMS > *it && lo > *it - firstCutMs && it + 1 != emitIndex.end()) {
            ++it; // by its real start the next frame is nearer
        }
        return std::min(it == emitIndex.end() ? emitIndex.back() : *it, lastServablePts.load(std::memory_order_relaxed));
    }

    // Where a retry for targetMS opens: before the frame ahead of the last one when
    // the last is wanted, so there is one to serve if the last never decodes.
    int retryOpenMS(int targetMS) const {
        int openMS = targetMS - frameMS;
        if (emitIndex.size() >= 2 && targetMS == emitIndex.back()) {
            openMS = std::min(openMS, emitIndex[emitIndex.size() - 2] - 1);
        }
        return std::max(0, openMS);
    }

    // The file's last frame never decoded but the one ahead of it, lastPts, did.
    bool onlyLastFrameLost(int idealPts, int lastPts) const {
        return emitIndex.size() >= 2 && idealPts == emitIndex.back() && lastPts == emitIndex[emitIndex.size() - 2];
    }

    // Serve that one from now on instead of decoding to the end again for each
    // request. Any earlier lastPts may be a decoder failure rather than the
    // file's: findLastFrame settles that.
    CVPixelBufferRef serveLastDecoded(int targetMS, int idealPts, int lastPts, int& outPts) {
        if (!onlyLastFrameLost(idealPts, lastPts)) {
            return nullptr;
        }
        // Another lane may have decoded it meanwhile.
        if (CVPixelBufferRef hit = cacheLookup(targetMS, outPts)) {
            return hit;
        }
        spdlog::warn("AVFoundationVideoBridge: the last frame of {} does not decode, showing the one at {}ms", filename, lastPts);
        lastServablePts.store(lastPts, std::memory_order_relaxed);
        return cacheLookup(targetMS, outPts);
    }

    // Decodes the end of the file to learn which frame is really the last one:
    // several may be damaged, and without a sample-table index the end is not
    // known at all. Done once per file. Two passes have to stop on the same frame,
    // so a decoder failure can't shorten a clip. Returns it retained, or nullptr.
    CVPixelBufferRef findLastFrame(Lane* lane, int targetMS, int& outPts);
    // Remembers what findLastFrame found (and takes its reference), then serves
    // targetMS. The caller holds the mutex.
    CVPixelBufferRef serveFoundLastFrame(int targetMS, int foundPts, CVPixelBufferRef found,
                                         const std::vector<int64_t>& sortedAnchors, int& outPts);

    CVPixelBufferRef cacheLookup(int targetMS, int& outPtsMs) const;

    // Insert into cache, retaining. Evicts farthest-from-anchors when at
    // capacity. `sortedAnchors` is the precomputed set of "positions
    // worth keeping frames near" — every active consumer's tracked
    // position plus other lanes' curPos — **sorted and deduplicated**
    // so the per-entry nearest-anchor lookup is a binary search. The
    // current insert's own ptsMs is added implicitly so freshly
    // inserted frames stay clustered.
    void cacheInsert(int64_t ptsMs, CVPixelBufferRef pixelBuffer,
                     const std::vector<int64_t>& sortedAnchors);

    // Distance from x to the nearest value in a sorted, unique anchor
    // vector. Returns INT64_MAX for empty input.
    static int64_t nearestAnchorDist(const std::vector<int64_t>& sortedAnchors,
                                     int64_t x);

    // Walk cache forward from afterPtsMs, appending up to kReadAheadFrames
    // entries (retained) to out in pts order. Stops at the first gap
    // larger than 2 * frameMS or when entries get farther ahead than
    // 2 * kReadAheadFrames * frameMS — both bounds prevent stashing
    // far-future frames in the consumer's small private cache where they
    // would just consume slots without being requested soon.
    // Read-only — safe to call under a shared lock.
    void populateReadAheadFromCache(int64_t afterPtsMs,
                                    std::vector<ReadAheadFrame>& out) const;

    // shared_mutex so multiple consumers can run the cache-hit fast path
    // (cacheLookup + populateReadAheadFromCache) concurrently. The legacy
    // reader paths do decode + insert + lane mutation under a unique lock;
    // generator-mode chains decode OUTSIDE it (obtainFrameGenerator) —
    // canonical origins make their bytes access-pattern independent, so
    // only the cache/bookkeeping needs the lock.
    mutable std::shared_mutex mutex;

    // Signalled on generator-path cacheInserts and lane release. Consumers
    // that miss the cache while every lane is busy wait here; most wake
    // straight into a cache hit produced by the decoding owner.
    std::condition_variable_any cacheCv;

    // Serializes AVSampleBufferGenerator requests (demux only — decode is
    // per-lane); its thread-safety across concurrent requests is not
    // documented, and sample fetch is cheap relative to decode.
    std::mutex generatorMutex;
    // Decode indexes that stayed unreadable after a retry: not worth another
    // wait or another log line. Guarded by generatorMutex.
    std::unordered_set<int64_t> unreadableIdxs;
    std::atomic<bool> batchFailureLogged{false};
    // A batch didn't hold the samples the index says it should: never batch
    // this file again.
    std::atomic<bool> batchesUnusable{false};

    AVAsset* asset = nil;
    AVAssetTrack* videoTrack = nil;

    std::string filename;
    std::string registryKey; // see fileKey
    bool valid = false;
    bool openFailed = false;
    // Set when VideoToolbox itself rejects the stream (as opposed to a reader
    // that failed to start), which is a property of the file, not of load.
    bool rejectedByVideoToolbox = false;
    bool useSoftwareDecode = false;
    bool useRawDecode = false;
    RawPixelLayout rawLayout = RawPixelLayout::None;
    int rawBytesPerPixel = 0;

    // Pool of BGRA destination buffers for the rawvideo decode path.
    // Created once per SharedDecoder at known dimensions; reused across
    // frames so we don't pay CVPixelBufferCreate cost per frame.
    // No IOSurface backing: the buffer is read on the CPU by the
    // scaler/consumer; IOSurface allocation is ~24us/frame on macOS
    // for these small frame sizes.
    CVPixelBufferPoolRef rawBgraPool = nullptr;

    // Pooled BGRA copy of one raw frame in any supported layout. Callers
    // cache returned frames long-term, so the source bytes are never
    // handed back directly. Returns +1 or nullptr.
    CVPixelBufferRef makeRawBGRA(const uint8_t* src, size_t srcStride, int w, int h) {
        CVPixelBufferRef bgra = nullptr;
        if (rawBgraPool) {
            CVReturn pr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, rawBgraPool, &bgra);
            if (pr != kCVReturnSuccess) {
                spdlog::warn("AVFoundationVideoBridge: rawvideo pool exhausted ({}); falling back to direct create",
                             (int)pr);
                bgra = nullptr;
            }
        }
        if (!bgra) {
            // No IOSurface: downstream reads on the CPU.
            CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                              kCVPixelFormatType_32BGRA,
                                              nullptr, &bgra);
            if (r != kCVReturnSuccess || !bgra) {
                spdlog::error("AVFoundationVideoBridge: CVPixelBufferCreate (raw) failed: {}", (int)r);
                return nullptr;
            }
        }
        CVPixelBufferLockBaseAddress(bgra, 0);
        convertRawFrameToBGRA(rawLayout, src, srcStride,
                              (uint8_t*)CVPixelBufferGetBaseAddress(bgra),
                              CVPixelBufferGetBytesPerRow(bgra), w, h);
        CVPixelBufferUnlockBaseAddress(bgra, 0);
        return bgra;
    }

    // Generator path for rawvideo: the sample's block buffer IS the frame
    // (packed rows at the coded size), so it converts straight to BGRA
    // with no decoder involved. Rows are len/height wide so any per-row
    // padding a muxer added is skipped.
    CVPixelBufferRef rawSampleToBGRA(CMSampleBufferRef sb) {
        CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
        auto fmt = (CMVideoFormatDescriptionRef)CMSampleBufferGetFormatDescription(sb);
        if (!bb || !fmt) {
            return nullptr;
        }
        const CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmt);
        const int w = dims.width;
        const int h = dims.height;
        const size_t len = CMBlockBufferGetDataLength(bb);
        if (w <= 0 || h <= 0 || rawBytesPerPixel <= 0 ||
            len < (size_t)w * (size_t)rawBytesPerPixel * (size_t)h) {
            return nullptr;
        }
        const size_t stride = len / (size_t)h;
        size_t got = 0;
        char* p = nullptr;
        std::vector<uint8_t> tmp;
        if (CMBlockBufferGetDataPointer(bb, 0, nullptr, &got, &p) != kCMBlockBufferNoErr || !p || got < len) {
            tmp.resize(len);
            if (CMBlockBufferCopyDataBytes(bb, 0, len, tmp.data()) != kCMBlockBufferNoErr) {
                return nullptr;
            }
            p = (char*)tmp.data();
        }
        return makeRawBGRA((const uint8_t*)p, stride, w, h);
    }

    int nativeWidth = 0;
    int nativeHeight = 0;
    double lengthMS = 0;
    long frames = 0;
    int frameMS = 50;
    float nominalFrameRate = 0;
    int firstFramePos = -1;

    // Decode-time scaling target (VideoDecodeSizeRegistry): the size VideoToolbox
    // is asked to emit frames at, <= native. 0 = decode at native (no scaling).
    int decodeWidth = 0;
    int decodeHeight = 0;

    std::array<Lane, kLanesPerFile> lanes;
    int64_t laneTick = 0;

    // "Asset pin" reader. Without at least one live AVAssetReader against
    // the AVAsset, CoreMedia tears down the asset's internal state and
    // the next AVAssetReader init crashes (observed empirically; see the
    // comments in open() and selectLane). The pin reader is a separate
    // AVAssetReader created at construction with outputSettings=nil — it
    // never decompresses anything (no VTDecompressionSession allocated,
    // no HW decode budget consumed), it just exists to keep the asset's
    // CoreMedia state alive across lane recreate transients. With the pin
    // reader in place, every Lane in `lanes` is fully recreatable — no
    // "anchor lane 0" special case needed.
    AVAssetReader* pinReader = nil;

    struct CacheEntry {
        CVPixelBufferRef pixelBuffer = nullptr; // retained
    };
    // Sorted, deduped presentation timestamps (ms) of every sample in the
    // track, from AVSampleCursor at open().  Immutable afterwards, so it is
    // readable without the mutex. MEDIA timeline (see mediaToEmitPts).
    std::vector<int> ptsIndex;
    // The same samples on the MOVIE timeline — what callers request and what
    // both decode paths emit. Frame selection (idealFramePts) must run here:
    // with the common B-frame priming edit the media grid sits two frames
    // later, so selecting in the media domain skipped the first two frames
    // and chased samples past the last emittable one at the end (three
    // GOP re-decodes per request before giving up).
    std::vector<int> emitIndex;
    std::atomic<int> lastServablePts{ INT_MAX };
    std::atomic<int> noIndexLastPts{ -1 }; // the last frame of a file without an index, once known
    std::atomic<bool> lastFrameSought{ false };

    // Canonical-origin generator mode (compressed files with sample
    // cursors): samples are fetched at random access via
    // AVSampleBufferGenerator and decoded through our own
    // VTDecompressionSession, with every chain anchored at a container sync
    // sample chosen by computeOrigin so decoded bytes are a pure function of
    // (file, pts) whatever the access pattern. All immutable after open().
    bool useGenerator = false;
    AVSampleBufferGenerator* sampleGenerator = nil;
    std::vector<int> decodeOrderPts;         // per-sample pts (ms), decode order
    std::vector<CMTime> decodeOrderTimes;    // the same pts, exact
    std::vector<CMTime> decodeOrderDts;      // per-sample decode timestamps
    int64_t sampleBatchMax = 1;              // samples to ask for per request
    std::vector<int64_t> syncDecodeIdxs;     // decode indexes of full-sync samples
    std::unordered_map<int, int64_t> ptsToDecodeIdx;
    // Cursor pts live on the track's MEDIA timeline; AVAssetReader emits
    // MOVIE-timeline pts (edit-list mapped) — two frames apart on files
    // with the common B-frame priming edit. ptsIndex/decodeOrderPts stay in
    // the media domain for chain bookkeeping (origins, decode order);
    // generator-emitted labels are converted through this map so cache keys
    // and served pts match the reader's byte-for-byte, and frame selection
    // runs on emitIndex.
    std::unordered_map<int, int> mediaToEmitPts;
    int genEmitShiftMs = 0; // scalar emit-minus-media shift (single segment)
    // A first frame the edit list cuts partway through is emitted at the start of
    // the edit: how long before that it really starts, and its media time.
    int firstCutMs = 0;
    int firstCutMediaMs = 0;
    int emitPtsFor(int mediaPts) const {
        auto it = mediaToEmitPts.find(mediaPts);
        return it != mediaToEmitPts.end() ? it->second : mediaPts;
    }

    // The canonical chain origin for serving targetPts: the LAST full-sync
    // sample at decode index <= target's AND pts <= targetPts (the pts
    // condition routes open-GOP leading pictures to the previous sync, where
    // their references live). Chains may start at ANY sync at-or-before the
    // canonical origin and still produce identical bytes for targetPts —
    // sync samples reset/recover decoder state — which is what makes both
    // chain reuse and positioning slack legal.
    bool computeOrigin(int targetPts, int64_t& outDecodeIdx, int& outOriginPts,
                       size_t& outPresIdx) const {
        auto dit = ptsToDecodeIdx.find(targetPts);
        if (dit == ptsToDecodeIdx.end()) {
            return false;
        }
        auto sit = std::upper_bound(syncDecodeIdxs.begin(), syncDecodeIdxs.end(), dit->second);
        while (sit != syncDecodeIdxs.begin()) {
            --sit;
            const int sPts = decodeOrderPts[(size_t)*sit];
            if (sPts <= targetPts) {
                outDecodeIdx = *sit;
                outOriginPts = sPts;
                outPresIdx = (size_t)(std::lower_bound(ptsIndex.begin(), ptsIndex.end(), sPts) - ptsIndex.begin());
                return true;
            }
        }
        outDecodeIdx = 0;
        outOriginPts = ptsIndex.front();
        outPresIdx = 0;
        return true;
    }

    // Scaled-output cache (see IDecoder::lookupScaled). Own mutex — entries
    // are small (model-sized) and ops are short memcpys; keeping it off the
    // decoder mutex avoids interacting with the decode paths.
    struct ScaledKey {
        int w, h, fmt, alg, pts;
        bool operator<(const ScaledKey& o) const {
            if (w != o.w) return w < o.w;
            if (h != o.h) return h < o.h;
            if (fmt != o.fmt) return fmt < o.fmt;
            if (alg != o.alg) return alg < o.alg;
            return pts < o.pts;
        }
    };
    std::mutex scaledCacheMutex;
    std::map<ScaledKey, std::vector<uint8_t>> scaledCache;
    std::deque<ScaledKey> scaledCacheOrder;
    int64_t scaledCacheBytes = 0;

    // Keyed on pts (milliseconds). Ordered map so cacheLookup is an
    // upper_bound walk and populateReadAheadFromCache iterates forward
    // from a single binary-search seek — both O(log n) regardless of
    // capacity. Eviction is still O(n × anchors), unaffected by the
    // container choice.
    std::map<int64_t, CacheEntry> cache;

    // Map of active consumers (VideoReaderHandle*) to their most-recently
    // requested timestamp. The cache eviction policy uses these positions
    // to keep cached frames near every active consumer's playhead, not
    // just near the two lanes. Without this, when N>=3 consumers diverge
    // in playback speed, the cache thrashes as LRU evicts one consumer's
    // active frames in favor of read-ahead for another.
    std::unordered_map<void*, int64_t> consumerPositions;
};

// AVPlayer-backed IDecoder for the main-thread preview path. Uses one
// hardware decode session (vs the SharedDecoder's two lanes) so the
// preview window doesn't compete with the render path for VT budget.
// Seek-per-frame is enough — the preview is display-rate bound, not
// throughput bound, and per-frame seek (~12ms on HD H.264) leaves plenty
// of headroom inside the ~33ms 30fps tick.
class AVPlayerDecoder : public IDecoder {
public:
    AVPlayerDecoder() = default;
    AVPlayerDecoder(const AVPlayerDecoder&) = delete;
    AVPlayerDecoder& operator=(const AVPlayerDecoder&) = delete;

    ~AVPlayerDecoder() override {
        if (cachedFrame) {
            CVBufferRelease(cachedFrame);
            cachedFrame = nullptr;
        }
        if (videoOutput && playerItem) {
            [playerItem removeOutput:videoOutput];
        }
        // ARC releases player / playerItem / videoOutput / asset.
    }

    bool open(const std::string& fname);

    bool isValid() const override { return valid; }
    int getNativeWidth() const override { return nativeWidth; }
    int getNativeHeight() const override { return nativeHeight; }
    double getLengthMS() const override { return lengthMS; }
    long getFrameCount() const override { return frames; }
    int getFrameMS() const override { return frameMS; }
    float getNominalFrameRate() const override { return nominalFrameRate; }
    const std::string& getFilename() const override { return filename; }

    CVPixelBufferRef obtainFrame(int timestampMS, int gracetimeMS,
                                  int& outPtsMs, int& outFirstFramePos,
                                  bool& outAtEnd, void* consumer, uint64_t group,
                                  std::vector<ReadAheadFrame>& outReadAhead) override;

    // Single-consumer path; nothing to forget.
    void forgetConsumer(void* /*consumer*/) override {}

private:
    std::string filename;
    bool valid = false;

    int nativeWidth = 0;
    int nativeHeight = 0;
    double lengthMS = 0;
    long frames = 0;
    int frameMS = 50;
    float nominalFrameRate = 0;

    AVURLAsset* asset = nil;
    AVPlayer* player = nil;
    AVPlayerItem* playerItem = nil;
    AVPlayerItemVideoOutput* videoOutput = nil;
    // When the video starts, if later than the file: the output has nothing
    // before then, and a render shows the first frame.
    CMTime videoStart = kCMTimeZero;

    // Most recent timestamp we issued a seek for. Lets us skip redundant
    // seekToTime: calls when the caller asks for the same frame twice.
    int lastSeekMS = -1;

    // Last frame we successfully returned. Used as a fallback to keep
    // the preview window from blanking while a seek is in flight — the
    // panel ticks on a timer, and a single tick of slightly-stale image
    // is much friendlier than a single tick of black.
    CVPixelBufferRef cachedFrame = nullptr;
    int cachedFrameMS = -1;
};

// What the tables below are keyed on: the path and which version of the file is
// there. A video exported again under the same name is another file to them.
std::string fileKey(const std::string& filename) {
    struct stat st;
    if (stat(filename.c_str(), &st) != 0) {
        return filename;
    }
    return filename + '\n' + std::to_string(st.st_ino) + '.' + std::to_string(st.st_size) + '.' +
           std::to_string(st.st_mtimespec.tv_sec) + '.' + std::to_string(st.st_mtimespec.tv_nsec);
}

// Global fileKey → SharedDecoder weak registry. Refcounted via shared_ptr
// held by every VideoReaderHandle that uses the file; the last release
// drops the decoder and its lanes/sessions.
std::mutex g_decodersMutex;
std::unordered_map<std::string, std::weak_ptr<SharedDecoder>> g_decoders;

// Files that have opened successfully at least once this session (also
// guarded by g_decodersMutex). A failed re-open of such a file is treated as
// transient and retried in CreateReader: silently switching a known-good file
// to the FFmpeg fallback mid-session changes the scaler and therefore the
// rendered bytes, breaking render determinism.
std::unordered_set<std::string> g_everValidFiles;

// Per-file cache of VERIFIED-IDR sync decode indexes (guarded by
// g_decodersMutex). Container stss "sync" samples can be non-IDR I-frames in
// open-GOP encodes; H.264/HEVC multi-ref lets later frames reference ACROSS
// those, so decoding from one yields slightly different pixels than the
// continuous chain. Only true IDRs guarantee canonical bytes, and NAL-type
// verification costs one generator fetch per sync sample — worth caching
// across the decoder churn of effect boundaries.
std::mutex g_idrSyncCacheMutex;
std::unordered_map<std::string, std::vector<int64_t>> g_idrSyncCache;

// VideoToolbox reports undecodable data with the legacy codecBadDataErr
// (-8969), e.g. lossless H.264 High 4:4:4 under 64px; its own
// kVTVideoDecoderBadDataErr (-12909) means the same thing.
bool IsVTBadDataStatus(OSStatus status) {
    return status == -8969 || status == kVTVideoDecoderBadDataErr;
}

// Files VideoToolbox rejected this session (also guarded by g_decodersMutex).
// Without this every reader on such a file - one per model per Video effect -
// re-runs the whole open + first-frame probe only to fail the same way before
// falling back to FFmpeg. Only VideoToolbox rejections are recorded; a reader
// that failed to start can be transient, and is left to re-probe.
std::unordered_set<std::string> g_vtRejectedFiles;

bool fileEverValid(const std::string& f) {
    std::lock_guard<std::mutex> lk(g_decodersMutex);
    return g_everValidFiles.count(fileKey(f)) > 0;
}

void noteFileValid(const std::string& f) {
    std::lock_guard<std::mutex> lk(g_decodersMutex);
    g_everValidFiles.insert(fileKey(f));
}

// Factory for an IDecoder. On the main thread (the SequenceVideoPanel
// preview case) returns an AVPlayer-backed decoder, which holds only one
// VTDecompressionSession; the SharedDecoder pool stays untouched. On a
// background thread (render workers) returns a SharedDecoder, sharing one
// per file across consumers via the global registry.
std::shared_ptr<IDecoder> acquireDecoder(const std::string& filename, int maxDecodeW, int maxDecodeH) {
    if ([NSThread isMainThread]) {
        // Dedicated AVPlayerDecoder — never registered in g_decoders, so
        // its lifetime is tied to the single VideoReaderHandle that owns
        // it. This was previously a dedicated SharedDecoder which still
        // burned two HW decode lanes; the AVPlayer path burns one.
        auto sp = std::make_shared<AVPlayerDecoder>();
        sp->open(filename);
        return sp;
    }
    const std::string key = fileKey(filename);
    std::lock_guard<std::mutex> lk(g_decodersMutex);
    auto it = g_decoders.find(key);
    if (it != g_decoders.end()) {
        if (auto sp = it->second.lock()) {
            return sp;
        }
        g_decoders.erase(it);
    }
    auto sp = std::shared_ptr<SharedDecoder>(new SharedDecoder());
    if (g_vtRejectedFiles.count(key) != 0) {
        sp->markRejected(filename);
        return sp;
    }
    if (!sp->open(filename, key, maxDecodeW, maxDecodeH)) {
        // Other failures aren't cached - let the next attempt re-probe in
        // case the file becomes readable.
        if (sp->wasRejectedByVideoToolbox() && g_everValidFiles.count(key) == 0) {
            spdlog::info("AVFoundationVideoBridge: VideoToolbox cannot decode {}; skipping AVFoundation for it for the rest of the session", filename);
            g_vtRejectedFiles.insert(key);
        }
        return sp;
    }
    g_decoders[key] = sp;
    return sp;
}

void SharedDecoder::forgetConsumer(void* consumer) {
    if (!consumer) return;
    std::unique_lock<std::shared_mutex> lk(mutex);
    consumerPositions.erase(consumer);
}


SharedDecoder::~SharedDecoder() {
    // The whole teardown runs under g_decodersMutex — the same lock
    // acquireDecoder holds while opening. Cancelling this instance's
    // AVAssetReaders concurrently with a new SharedDecoder opening the SAME
    // file races inside MediaToolbox's per-URL FigAsset state and makes the
    // new reader's first copyNextSampleBuffer fail (observed as intermittent
    // "no decodable frames" → FFmpeg fallback when effects churn decoders).
    // Lanes are closed explicitly here (not left to member destruction, which
    // would run after the body — outside the lock).
    std::lock_guard<std::mutex> lk(g_decodersMutex);

    for (auto& lane : lanes) {
        lane.close();
    }

    for (auto& [_, e] : cache) {
        if (e.pixelBuffer) {
            CVBufferRelease(e.pixelBuffer);
            e.pixelBuffer = nullptr;
        }
    }
    cache.clear();

    if (rawBgraPool) {
        CVPixelBufferPoolRelease(rawBgraPool);
        rawBgraPool = nullptr;
    }

    if (pinReader) {
        [pinReader cancelReading];
        pinReader = nil;
    }

    videoTrack = nil;
    asset = nil;

    // Remove ourselves from the registry. The weak_ptr would expire
    // naturally on the next lookup but cleaning up keeps the table
    // small for long-running sessions.
    auto it = g_decoders.find(registryKey);
    if (it != g_decoders.end() && it->second.expired()) {
        g_decoders.erase(it);
    }
}

// When AVAssetReader emits the frames of a track with these edits, in ms: each
// part's frames at their times in it, the one a part starts partway through at
// the part's start.
std::vector<int> emitTimesOfSegments(NSArray<AVAssetTrackSegment*>* segments, std::vector<CMTime> times) {
    const auto before = [](CMTime a, CMTime b) { return CMTimeCompare(a, b) < 0; };
    std::sort(times.begin(), times.end(), before);
    std::vector<int> emit;
    for (AVAssetTrackSegment* seg in segments) {
        if (seg.empty) {
            continue;
        }
        const CMTimeMapping tm = seg.timeMapping;
        const CMTime end = CMTimeRangeGetEnd(tm.source);
        auto it = std::upper_bound(times.begin(), times.end(), tm.source.start, before);
        if (it != times.begin()) {
            --it;
        }
        for (; it != times.end() && (before(*it, end) || !before(tm.source.start, *it)); ++it) {
            const CMTime t = before(tm.source.start, *it) ? CMTimeMapTimeFromRangeToRange(*it, tm.source, tm.target) : tm.target.start;
            emit.push_back((int)(CMTimeGetSeconds(t) * 1000.0));
        }
    }
    std::sort(emit.begin(), emit.end());
    emit.erase(std::unique(emit.begin(), emit.end()), emit.end());
    return emit;
}

bool SharedDecoder::open(const std::string& fname, const std::string& key, int maxDecodeW, int maxDecodeH) {
    filename = fname;
    registryKey = key;

    @autoreleasepool {
        NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:fname.c_str()]];
        AVURLAsset* urlAsset = [AVURLAsset URLAssetWithURL:url options:nil];
        asset = urlAsset;
        if (!asset) {
            spdlog::error("AVFoundationVideoBridge: Failed to create AVAsset for {}", fname);
            openFailed = true;
            return false;
        }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSArray<AVAssetTrack*>* tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
#pragma clang diagnostic pop
        if (tracks.count == 0) {
            spdlog::error("AVFoundationVideoBridge: No video tracks in {}", fname);
            openFailed = true;
            return false;
        }
        videoTrack = tracks[0];

        rawLayout = detectRawPixelLayout(videoTrack);
        if (rawLayout != RawPixelLayout::None) {
            useRawDecode = true;
            rawBytesPerPixel = rawPixelBytesPerPixel(rawLayout);
            spdlog::info("AVFoundationVideoBridge: rawvideo ({}) for {}; using direct demux + manual BGRA conversion",
                         rawPixelLayoutName(rawLayout), fname);
        } else if (isRawvideoUnalignedStride(videoTrack)) {
            // Defensive: detectRawPixelLayout already covers 'raw ' codec,
            // so this branch should be unreachable. Kept as a backstop in
            // case a future codec tag escapes the detector.
            spdlog::info("AVFoundationVideoBridge: rawvideo MOV with unaligned row stride for {}; "
                         "AVFoundation cannot decode — invalidating reader (desktop will fall back to FFmpeg)",
                         fname);
            openFailed = true;
            rejectedByVideoToolbox = true;
            return false;
        } else {
            useSoftwareDecode = !probeHardwareDecoderSupport(videoTrack);
            if (useSoftwareDecode) {
                spdlog::info("AVFoundationVideoBridge: HW decode unsupported for {}; using software VTDecompressionSession path", fname);
            }
        }

        // "Native" means the size the decoder can actually produce, so it must
        // be the CODED size with at most the preferred transform's 90-degree
        // swap applied. Running naturalSize through the whole transform also
        // picks up its SCALE, and a file may carry an absurd one: a display
        // matrix that encodes the pixel aspect ratio as a scale (seen in the
        // wild as scale(853, -9217) on a 640x480 clip) yields a "native" size
        // of 545920x4424160. Everything downstream is sized off native — the
        // decode-scale target below is a fraction OF it — so a bogus value
        // there asks VideoToolbox to decode far ABOVE the source, and every
        // cached frame pays it (46MB/frame instead of 1.2MB on that clip, tens
        // of GB across the frame caches of a video-heavy show).
        CGSize naturalSize = videoTrack.naturalSize;
        CGAffineTransform transform = videoTrack.preferredTransform;
        const int codedW = (int)fabs(naturalSize.width);
        const int codedH = (int)fabs(naturalSize.height);
        // |b| > |a| is the +-90 degree case; anything else keeps the axes.
        const bool swapsAxes = fabs(transform.b) > fabs(transform.a);
        nativeWidth = swapsAxes ? codedH : codedW;
        nativeHeight = swapsAxes ? codedW : codedH;

        if (nativeWidth == 0 || nativeHeight == 0) {
            spdlog::error("AVFoundationVideoBridge: Invalid video dimensions for {}", fname);
            openFailed = true;
            return false;
        }

        // Decode-time scaling: when the render pre-pass passes a max render size
        // for this file (maxDecodeW/H, looked up src-core side and handed down via
        // CreateReader), decode at a uniform downscale of native covering that size
        // (x an AA headroom) instead of native — the media-engine scaler does it
        // during decode, shrinking every cached frame and the per-consumer scale.
        // Never upscales; 0 means decode native. Only the VT-session lanes
        // (generator / software) honour dstAttrs, so the raw-demux path stays
        // native (it converts bytes by hand and can't ask VT to scale).
        decodeWidth = nativeWidth;
        decodeHeight = nativeHeight;
        if (maxDecodeW > 0 && maxDecodeH > 0 && !useRawDecode) {
            // AA headroom: VideoToolbox's decode-time downscale decimates (aliases
            // at large factors), so decode at headroom x the needed size and let
            // the per-consumer vImage do the final area-averaged step. Higher =
            // closer to native quality, less memory saved (GreatestShow vs native:
            // h1/2/3/4 -> RSS 4.3/5.8/8.4/10.6GB, >4-diff pixels 158M/37M/4.3M/0.7M).
            // Default: desktop 3 (favour quality), iPad 2 (favour memory — it's
            // more constrained). XL_VIDEO_DECODE_HEADROOM overrides.
            static const double headroom = [] {
                const char* e = getenv("XL_VIDEO_DECODE_HEADROOM");
                if (e) {
                    const double h = atof(e);
                    return h >= 1.0 ? h : 1.0;
                }
#if TARGET_OS_IPHONE
                return 2.0;
#else
                return 3.0;
#endif
            }();
            // Uniform downscale of NATIVE (preserve the video's aspect), sized so
            // both axes still cover the needed render size. Scaling each axis
            // independently to the buffer's aspect (maxDecodeW/H) would squash the
            // frame anisotropically, which only cancels out downstream when
            // Maintain Aspect Ratio is off; a single scale factor composes with the
            // per-consumer stretch correctly either way.
            const double sNeed = std::max((double)maxDecodeW / (double)nativeWidth,
                                          (double)maxDecodeH / (double)nativeHeight);
            double s = std::min(1.0, sNeed * headroom);
            // A single large consumer (a whole-house group, say) multiplied by the
            // headroom can overshoot native, and then the file decodes full-size
            // however small every other consumer is — the headroom buys nothing
            // because it was clamped away. In exactly that regime the largest
            // consumer is by definition already near native, so the reduction VT
            // must do on its own is mild; take the smallest scale that still
            // covers the need and keeps VT's own step within kMaxVTReduction.
            // Every smaller consumer keeps area-averaging down from that. Files
            // whose headroom already fits below native are untouched.
            // Only where the frames are actually big enough to be worth it.
            // The fallback trades some of the largest consumer's anti-alias
            // headroom for memory, so on a small source it is a pure loss: a
            // 384x216 clip is 331KB a frame and its whole cache is tens of MB,
            // yet halving it still throws away real detail (measured maxD 88
            // on one such model). Below the threshold, keep native.
            const int64_t nativeFrameBytes = (int64_t)nativeWidth * nativeHeight * 4;
            if (s >= 1.0 && maxVTReduction() > 1.0 &&
                nativeFrameBytes >= kDecodeScaleMinFrameBytes) {
                s = std::min(1.0, std::max(sNeed, 1.0 / maxVTReduction()));
            }
            const int tw = ((int)(nativeWidth * s + 0.5)) & ~1;
            const int th = ((int)(nativeHeight * s + 0.5)) & ~1;
            if (tw >= 2 && th >= 2 && (tw < nativeWidth || th < nativeHeight)) {
                decodeWidth = tw;
                decodeHeight = th;
            }
            if (decodeWidth != nativeWidth || decodeHeight != nativeHeight) {
                spdlog::info("AVFoundationVideoBridge: decode-scale {}x{} -> {}x{} (render max {}x{}) for {}",
                             nativeWidth, nativeHeight, decodeWidth, decodeHeight, maxDecodeW, maxDecodeH, fname);
            }
        }
        // Independent of how decodeWidth/Height were derived: decoding above
        // the source can only invent pixels, and it multiplies the size of
        // every frame held in the decoder's cache and each consumer's private
        // one. Whatever the metadata claims, the target is capped at the source.
        if (decodeWidth > nativeWidth || decodeHeight > nativeHeight) {
            spdlog::warn("AVFoundationVideoBridge: decode target {}x{} exceeds source {}x{}; clamping for {}",
                         decodeWidth, decodeHeight, nativeWidth, nativeHeight, fname);
            decodeWidth = std::min(decodeWidth, nativeWidth);
            decodeHeight = std::min(decodeHeight, nativeHeight);
        }

        CMTime duration = asset.duration;
        lengthMS = CMTimeGetSeconds(duration) * 1000.0;

        nominalFrameRate = videoTrack.nominalFrameRate;
        if (nominalFrameRate > 0) {
            frames = (long)((lengthMS / 1000.0) * nominalFrameRate);
            frameMS = (int)(1000.0 / nominalFrameRate);
        } else {
            CMTime minFrameDuration = videoTrack.minFrameDuration;
            if (CMTIME_IS_VALID(minFrameDuration) && CMTimeGetSeconds(minFrameDuration) > 0) {
                double fps = 1.0 / CMTimeGetSeconds(minFrameDuration);
                frames = (long)((lengthMS / 1000.0) * fps);
                frameMS = (int)(CMTimeGetSeconds(minFrameDuration) * 1000.0);
            } else {
                frames = (long)(lengthMS / 50.0);
                frameMS = 50;
            }
        }

        if (lengthMS <= 0 || frames <= 0) {
            spdlog::warn("AVFoundationVideoBridge: Could not determine video length for {}", fname);
            openFailed = true;
            return false;
        }

        // Build the authoritative pts index by walking the sample table
        // (no decoding).  With it, "the frame that serves timestamp T" is a
        // pure function of the file — every cache/fast path can verify its
        // candidate instead of guessing from a rounded average frame
        // duration, which made the served frame depend on cache history on
        // streams with irregular pts spacing (e.g. 60fps = 16/17ms).
        // Media→movie edit mapping for generator emit labels (identity when
        // the track has no edit list). An empty segment only delays the video:
        // it holds no samples and the one after it carries the shift. Several
        // segments with samples, or one played at another speed, are rare: those
        // files keep the reader path, with an index of the times it gives their
        // frames (see emitTimesOfSegments).
        bool multiSegmentEdit = false;
        CMTime editDelta = kCMTimeZero;
        int delayMs = 0;
        int shownEndMs = INT_MAX;
        int firstShownMs = 0;
        {
            NSArray<AVAssetTrackSegment*>* segs = videoTrack.segments;
            AVAssetTrackSegment* filled = nil;
            for (AVAssetTrackSegment* seg in segs) {
                if (seg.empty) {
                    continue;
                }
                multiSegmentEdit = filled != nil;
                filled = seg;
                if (multiSegmentEdit) {
                    break;
                }
            }
            if (filled != nil && !multiSegmentEdit) {
                CMTimeMapping tm = filled.timeMapping;
                if (std::abs(CMTimeGetSeconds(tm.source.duration) - CMTimeGetSeconds(tm.target.duration)) > 0.002) {
                    multiSegmentEdit = true;
                } else if (CMTIME_IS_VALID(tm.source.start) && CMTIME_IS_VALID(tm.target.start)) {
                    editDelta = CMTimeSubtract(tm.target.start, tm.source.start);
                    delayMs = (int)(CMTimeGetSeconds(tm.target.start) * 1000.0);
                    shownEndMs = (int)(CMTimeGetSeconds(CMTimeRangeGetEnd(tm.target)) * 1000.0);
                }
            }
        }

        // XL_VIDEO_NO_SAMPLE_CURSORS=1 reads any file as one without cursors.
        const char* noCursors = getenv("XL_VIDEO_NO_SAMPLE_CURSORS");
        if ((noCursors == nullptr || *noCursors == '0') && [videoTrack canProvideSampleCursors]) {
            @autoreleasepool {
                auto sw = std::chrono::steady_clock::now();
                AVSampleCursor* cur = [videoTrack makeSampleCursorAtFirstSampleInDecodeOrder];
                long safety = 20000000;
                while (cur != nil && safety-- > 0) {
                    CMTime pts = cur.presentationTimeStamp;
                    if (CMTIME_IS_VALID(pts)) {
                        const int ptsMs = (int)(CMTimeGetSeconds(pts) * 1000.0);
                        ptsIndex.push_back(ptsMs);
                        if (cur.currentSampleSyncInfo.sampleIsFullSync) {
                            syncDecodeIdxs.push_back((int64_t)decodeOrderPts.size());
                        }
                        ptsToDecodeIdx.emplace(ptsMs, (int64_t)decodeOrderPts.size());
                        decodeOrderPts.push_back(ptsMs);
                        decodeOrderTimes.push_back(pts);
                        decodeOrderDts.push_back(cur.decodeTimeStamp);
                        // Same rational CMTime math AVFoundation applies, so
                        // the truncation matches the reader's exactly.
                        const int emitMs = (int)(CMTimeGetSeconds(CMTimeAdd(pts, editDelta)) * 1000.0);
                        mediaToEmitPts.emplace(ptsMs, emitMs);
                        emitIndex.push_back(emitMs);
                        if (decodeOrderPts.size() == 1) {
                            genEmitShiftMs = emitMs - ptsMs;
                        }
                    }
                    if ([cur stepInDecodeOrderByCount:1] != 1) {
                        break;
                    }
                }
                std::sort(ptsIndex.begin(), ptsIndex.end());
                ptsIndex.erase(std::unique(ptsIndex.begin(), ptsIndex.end()), ptsIndex.end());
                std::sort(emitIndex.begin(), emitIndex.end());
                emitIndex.erase(std::unique(emitIndex.begin(), emitIndex.end()), emitIndex.end());
                if (multiSegmentEdit && useRawDecode) {
                    // decodeNextRaw goes by the samples' own times.
                } else if (multiSegmentEdit) {
                    emitIndex = emitTimesOfSegments(videoTrack.segments, decodeOrderTimes);
                    firstShownMs = emitIndex.empty() ? 0 : emitIndex.front();
                    // The compressed samples of the parts overlap in time, so the
                    // reader has to do the decoding.
                    useSoftwareDecode = false;
                } else if (!emitIndex.empty()) {
                    auto shown = std::upper_bound(emitIndex.begin(), emitIndex.end(), delayMs + 1);
                    if (shown != emitIndex.begin()) {
                        --shown;
                    }
                    if (*shown < delayMs) {
                        // Cut partway through: on screen from the start of the edit,
                        // with a time before it. AVAssetReader gives it the start.
                        for (auto& [mediaMs, emitMs] : mediaToEmitPts) {
                            if (emitMs == *shown) {
                                emitMs = delayMs;
                                firstCutMediaMs = mediaMs;
                            }
                        }
                        firstCutMs = delayMs - *shown;
                        *shown = delayMs;
                    }
                    firstShownMs = *shown;
                    // The ones before it are trimmed off, and never shown, and so
                    // are those from the end of the edit on.
                    emitIndex.erase(emitIndex.begin(), shown);
                    emitIndex.erase(std::lower_bound(emitIndex.begin() + 1, emitIndex.end(), shownEndMs), emitIndex.end());
                }
                auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - sw).count();
                spdlog::info("AVFoundationVideoBridge: pts index for {}: {} frames in {}ms", fname, ptsIndex.size(), (long)ms);
            }
        } else {
            spdlog::info("AVFoundationVideoBridge: no sample cursors for {}; using heuristic frame selection", fname);
        }

        // Canonical-origin generator decode (see the member block above).
        // Rawvideo goes through it too: its samples convert straight to
        // BGRA (rawSampleToBGRA) with no decoder, every sample is a sync so
        // access is random, and no AVAssetReader ever touches the file —
        // cancelling a raw-track reader with prefetched samples leaks its
        // vended IOSurfaces (macOS 26.7, FB24690290), and once the process
        // hits the 16384-surface cap every reader completes with zero samples.
        // XL_VIDEO_GENERATOR=0 falls back to the AVAssetReader lanes for A/B.
        static const bool genEnabled = []() {
            const char* e = getenv("XL_VIDEO_GENERATOR");
            return e == nullptr || *e != '0';
        }();
        if (genEnabled && !multiSegmentEdit && !ptsIndex.empty() &&
            !decodeOrderPts.empty() && !syncDecodeIdxs.empty()) {
            if (@available(macOS 13.0, iOS 16.0, *)) {
                sampleGenerator = [[AVSampleBufferGenerator alloc] initWithAsset:asset timebase:NULL];
                useGenerator = (sampleGenerator != nil);
                const int64_t totalBytes = videoTrack.totalSampleDataLength;
                if (totalBytes > 0) {
                    const int64_t avgBytes = std::max<int64_t>(1, totalBytes / (int64_t)decodeOrderPts.size());
                    sampleBatchMax = std::clamp<int64_t>(kSampleBatchBytes / avgBytes, 1, kMaxSampleBatch);
                } else {
                    sampleBatchMax = useRawDecode ? 1 : kUnknownSizeSampleBatch;
                }
            }
        }
        // Keep only VERIFIED-IDR syncs as chain origins (see g_idrSyncCache):
        // non-IDR stss entries in open-GOP encodes are not safe entry points.
        // An empty verified set is fine — computeOrigin then anchors every
        // chain at decode index 0 (always correct, repositioning just costs
        // the prefix).
        //
        // That hazard is specific to the NAL codecs: it needs open-GOP plus
        // multi-ref prediction across a non-IDR I-frame. Anything else here is
        // all-intra (MJPEG, ProRes) or otherwise has no cross-sync references,
        // so a container sync IS a canonical entry point. Verification cannot
        // see that — it only ever sets isIDR inside the H.264/HEVC branch — so
        // it reduced every such file to the single origin at index 0, and each
        // reposition then re-decoded the whole prefix from the start of the
        // file. On 1920x1080 MJPEG that was slow enough to hold decode chains
        // for tens of seconds, time other consumers out, and (because a
        // timeout reported end-of-stream) wrap looping effects early — the
        // same sequence rendered differently run to run.
        FourCharCode videoSubType = 0;
        for (id fd in videoTrack.formatDescriptions) {
            videoSubType = CMFormatDescriptionGetMediaSubType((__bridge CMFormatDescriptionRef)fd);
            break;
        }
        const bool nalCodec = (videoSubType == kCMVideoCodecType_H264 ||
                               videoSubType == kCMVideoCodecType_HEVC);
        const std::string subTypeName = fourCCName(videoSubType);
        if (useGenerator && !syncDecodeIdxs.empty() && !nalCodec) {
            spdlog::info("AVFoundationVideoBridge: non-NAL codec '{}' for {}; all {} container syncs "
                         "are chain origins", subTypeName, fname, syncDecodeIdxs.size());
        } else if (useGenerator && !syncDecodeIdxs.empty()) {
            bool cached = false;
            {
                std::lock_guard<std::mutex> clk(g_idrSyncCacheMutex);
                auto cit = g_idrSyncCache.find(registryKey);
                if (cit != g_idrSyncCache.end()) {
                    syncDecodeIdxs = cit->second;
                    cached = true;
                }
            }
            if (!cached) {
                std::vector<int64_t> verified;
                if (@available(macOS 13.0, iOS 16.0, *)) {
                    @autoreleasepool {
                        AVSampleCursor* vc = [videoTrack makeSampleCursorAtFirstSampleInDecodeOrder];
                        int64_t pos = 0;
                        for (int64_t sIdx : syncDecodeIdxs) {
                            if (vc == nil) break;
                            if (sIdx == 0) {
                                verified.push_back(sIdx); // stream start is always safe
                                continue;
                            }
                            if (sIdx > pos) {
                                if ([vc stepInDecodeOrderByCount:(sIdx - pos)] != (sIdx - pos)) {
                                    break;
                                }
                                pos = sIdx;
                            }
                            AVSampleBufferRequest* req = [[AVSampleBufferRequest alloc] initWithStartCursor:vc];
                            req.preferredMinSampleCount = 1;
                            req.maxSampleCount = 1;
                            NSError* err = nil;
                            CMSampleBufferRef sb = [sampleGenerator createSampleBufferForRequest:req error:&err];
                            if (!sb) continue;
                            bool isIDR = false;
                            CMVideoFormatDescriptionRef fmt =
                                (CMVideoFormatDescriptionRef)CMSampleBufferGetFormatDescription(sb);
                            CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                            if (fmt && bb) {
                                const FourCharCode sub = CMFormatDescriptionGetMediaSubType((CMFormatDescriptionRef)fmt);
                                const bool h264 = (sub == kCMVideoCodecType_H264);
                                const bool hevc = (sub == kCMVideoCodecType_HEVC);
                                int nalLen = 4;
                                if (h264) {
                                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, NULL, &nalLen);
                                } else if (hevc) {
                                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, NULL, NULL, NULL, &nalLen);
                                }
                                if (h264 || hevc) {
                                    const size_t total = CMBlockBufferGetDataLength(bb);
                                    size_t off = 0;
                                    uint8_t hdr[8];
                                    for (int guard = 0; guard < 256 && off + nalLen + 1 <= total; ++guard) {
                                        if (CMBlockBufferCopyDataBytes(bb, off, (size_t)nalLen + 1, hdr) != kCMBlockBufferNoErr) {
                                            break;
                                        }
                                        uint64_t len = 0;
                                        for (int b = 0; b < nalLen; ++b) {
                                            len = (len << 8) | hdr[b];
                                        }
                                        const uint8_t nalHdr = hdr[nalLen];
                                        const int type = h264 ? (nalHdr & 0x1F) : ((nalHdr >> 1) & 0x3F);
                                        if ((h264 && type == 5) || (hevc && (type == 19 || type == 20))) {
                                            isIDR = true;
                                            break;
                                        }
                                        off += (size_t)nalLen + len;
                                    }
                                }
                            }
                            CFRelease(sb);
                            if (isIDR) {
                                verified.push_back(sIdx);
                            }
                        }
                    }
                }
                {
                    std::lock_guard<std::mutex> clk(g_idrSyncCacheMutex);
                    g_idrSyncCache[registryKey] = verified;
                }
                if (verified.size() != syncDecodeIdxs.size()) {
                    spdlog::info("AVFoundationVideoBridge: {} of {} container syncs are true IDRs in {}",
                                 verified.size(), syncDecodeIdxs.size(), fname);
                }
                syncDecodeIdxs = verified;
            }
        }

        if (useGenerator) {
            spdlog::info("AVFoundationVideoBridge: canonical-origin generator decode for {} ({} samples, {} IDR origins)",
                         fname, decodeOrderPts.size(), syncDecodeIdxs.size());
        }

        // For rawvideo we own the BGRA buffer; build a no-IOSurface pool
        // so per-frame allocation is just a refcount bump for buffers that
        // have already cycled out of the cache. IOSurface backing would
        // add ~24us per frame on these small frame sizes for no benefit —
        // downstream reads on the CPU via vImage/Lock+BaseAddress.
        //
        // Minimum buffer count: pool keeps released buffers around for
        // recycling, but only up to this floor. The pool grows past this
        // floor on demand and shrinks back to the floor when entries are
        // released — so picking the floor is purely a memory/recycling
        // tradeoff. kReadAheadFrames * 2 covers the steady-state
        // read-ahead batch + the previously-emitted frame still held by a
        // consumer; higher floors held ~kCacheCapacity * frame-bytes
        // (~512 MB for a 1080p rawvideo file with no benefit, since the
        // shared cache + per-handle caches hold their own retains and
        // don't return buffers to the pool until they roll over).
        if (useRawDecode) {
            NSDictionary* pbAttrs = @{
                (NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                (NSString*)kCVPixelBufferWidthKey: @(nativeWidth),
                (NSString*)kCVPixelBufferHeightKey: @(nativeHeight),
            };
            NSDictionary* poolAttrs = @{
                (NSString*)kCVPixelBufferPoolMinimumBufferCountKey: @(kReadAheadFrames * 2),
            };
            CVReturn pr = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                   (__bridge CFDictionaryRef)poolAttrs,
                                                   (__bridge CFDictionaryRef)pbAttrs,
                                                   &rawBgraPool);
            if (pr != kCVReturnSuccess) {
                spdlog::warn("AVFoundationVideoBridge: rawvideo BGRA pool create failed ({}); will fall back to CVPixelBufferCreate per frame",
                             (int)pr);
                rawBgraPool = nullptr;
            }
        }

        valid = true;

        spdlog::info("AVFoundationVideoBridge: Loaded {}", fname);
        spdlog::info("      Length MS: {}", lengthMS);
        spdlog::info("      Source size: {}x{}", nativeWidth, nativeHeight);
        spdlog::info("      Frames: {} @ {}fps", frames, nominalFrameRate);
        spdlog::info("      Frame ms: {}", frameMS);

        // Asset pin: AVAssetReader retains AVAsset's internal CoreMedia
        // (FigAsset) state for its lifetime; without at least one live
        // reader the asset's state gets invalidated and the next
        // AVAssetReader init crashes in objc_retain on the stale internal
        // pointer (observed empirically). Open a dedicated pin reader
        // with outputSettings=nil — it allocates no VTDecompressionSession
        // (so it costs zero HW decode budget) and we never call
        // copyNextSampleBuffer on it. Its sole job is to be alive for the
        // SharedDecoder's lifetime so every Lane in `lanes` is free to
        // close-and-reopen for backward seeks.
        //
        // Generator-mode rawvideo never creates an AVAssetReader, so it
        // needs no pin (and a raw-track reader is exactly what leaks).
        const bool rawGenerator = useRawDecode && useGenerator;
        NSError* pinErr = nil;
        AVAssetReader* pin = rawGenerator ? nil : [[AVAssetReader alloc] initWithAsset:asset error:&pinErr];
        if (rawGenerator) {
            // no pin
        } else if (pin) {
            AVAssetReaderTrackOutput* pinOut =
                [[AVAssetReaderTrackOutput alloc] initWithTrack:videoTrack outputSettings:nil];
            if ([pin canAddOutput:pinOut]) {
                [pin addOutput:pinOut];
                // A 1ms range is enough to keep the reader in
                // AVAssetReaderStatusReading; we never consume samples
                // from it. A zero-length range would push the reader to
                // Completed which may release the internal state we're
                // trying to pin.
                pin.timeRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(1, 1000));
                if ([pin startReading]) {
                    pinReader = pin;
                } else {
                    spdlog::warn("AVFoundationVideoBridge: pin reader startReading failed for {}: {}; "
                                 "lane 0 will retain anchor role",
                                 fname,
                                 pin.error ? [[pin.error localizedDescription] UTF8String] : "unknown");
                }
            } else {
                spdlog::warn("AVFoundationVideoBridge: pin reader canAddOutput=NO for {}; "
                             "lane 0 will retain anchor role", fname);
            }
        } else {
            spdlog::warn("AVFoundationVideoBridge: pin reader alloc failed for {}: {}; "
                         "lane 0 will retain anchor role",
                         fname,
                         pinErr ? [[pinErr localizedDescription] UTF8String] : "unknown");
        }

        // Eagerly open lane 0 at timestamp 0 so the first GetNextFrame
        // doesn't pay the AVAssetReader-init cost on the hot path. Even
        // with the pin reader handling asset pinning, having a warm lane
        // is a worthwhile latency win. If the pin reader failed above,
        // lane 0 also takes on the anchor role (selectLane falls back to
        // the old "never recreate lane 0" rule when pinReader is nil).
        if (!lanes[0].openAt(this, 0)) {
            spdlog::error("AVFoundationVideoBridge: Failed to open initial AVAssetReader for {}", fname);
            openFailed = true;
            valid = false;
            if (pinReader) {
                [pinReader cancelReading];
                pinReader = nil;
            }
            return false;
        }

        // Validate that AVFoundation can actually *decode* this stream by
        // pulling the first frame now, while we can still report failure to
        // the caller. A reader can open and startReading cleanly yet fail at
        // decode time — e.g. lossless H.264 carrying the High 4:4:4 profile
        // at <64px, which VideoToolbox rejects per frame. open() returning
        // false makes IsValid() false, so the desktop VideoReader falls back
        // to FFmpeg (which decodes these correctly) instead of grinding
        // through the whole stream once per frame.
        int probePts = 0;
        CVPixelBufferRef probe = nullptr;
        // decodeNext consumes at least one source sample per call and every
        // path sets demuxAtEnd once the stream is exhausted (or, for the SW
        // path, once it gives up); the bound is pure paranoia against a
        // decoder that returns transient nulls forever.
        //
        // The outer retry covers a transient MediaToolbox failure mode: a
        // freshly-started AVAssetReader can go straight to Failed/Completed
        // under load (heavy decoder churn on the render pool), which is not a
        // property of the file. Re-opening the lane recovers; without the
        // retry the whole file gets misclassified as undecodable and silently
        // switches to the FFmpeg reader — a different scaler, so the rendered
        // bytes for the same sequence then vary run to run.
        for (int attempt = 0; attempt < 3 && !probe && !rejectedByVideoToolbox; ++attempt) {
            if (attempt > 0) {
                std::this_thread::sleep_for(std::chrono::milliseconds(20 * attempt));
                if (!lanes[0].openAt(this, 0)) {
                    continue;
                }
            }
            for (int probeSafety = 1024; probeSafety > 0 && !probe && !lanes[0].demuxAtEnd; --probeSafety) {
                probe = lanes[0].decodeNext(this, probePts);
            }
            // The whole stream went through VideoToolbox and it rejected the
            // frames as bad data: a property of the file, not worth retrying.
            if (!probe && lanes[0].demuxAtEnd && lanes[0].vtBadDataErrors.load() > 0) {
                rejectedByVideoToolbox = true;
            }
        }
        if (!probe) {
            spdlog::warn("AVFoundationVideoBridge: no decodable frames for {}; "
                         "invalidating reader so the caller can fall back to FFmpeg",
                         fname);
            openFailed = true;
            valid = false;
            lanes[0].close();
            if (pinReader) {
                [pinReader cancelReading];
                pinReader = nil;
            }
            return false;
        }
        // Keep the probe frame: stash it in the shared cache so the first
        // GetNextFrame is a hit, and leave lane 0 advanced (warm) for the
        // forward reads that follow.
        lanes[0].curPos = probePts;
        if (firstFramePos < 0) {
            // Not the time of a frame trimmed off the start: a negative one would
            // read as not known yet, and the next frame decoded would replace it.
            firstFramePos = std::max(probePts, firstShownMs);
        }
        cacheInsert(probePts, probe, {});
        CVBufferRelease(probe);
    }

    return true;
}

void SharedDecoder::Lane::close() {
    if (vtSession) {
        VTDecompressionSessionInvalidate(vtSession);
        CFRelease(vtSession);
        vtSession = nullptr;
    }
    if (cachedFormatDesc) {
        CFRelease(cachedFormatDesc);
        cachedFormatDesc = nullptr;
    }
    {
        std::lock_guard<std::mutex> lk(queueMutex);
        while (!ptsQueue.empty()) {
            CVBufferRelease(ptsQueue.top().image);
            ptsQueue.pop();
        }
    }
    if (pendingSample) {
        CFRelease(pendingSample);
        pendingSample = nullptr;
    }
    releaseGenBatch();
    genSinglesLeft = 0;
    if (outCopyPool) {
        CVPixelBufferPoolRelease(outCopyPool);
        outCopyPool = nullptr;
    }
    outCopyW = 0;
    outCopyH = 0;
    if (reader) {
        [reader cancelReading];
        reader = nil;
    }
    trackOutput = nil;
    cursor = nil;
    decodeIdx = 0;
    nextPtsIdx = 0;
    originPts = 0;
    fedSinceEmit = 0;
    unreadableRuns = 0;
    lostPts.clear();
    demuxAtEnd = false;
    active = false;
    firstIsRelabelled = false;
    curPos = -1000;
}

bool SharedDecoder::Lane::openAt(SharedDecoder* dec, int timestampMS) {
    if (dec->useGenerator) {
        return openAtGenerator(dec, timestampMS);
    }
    close();

    // [AVAssetReader addOutput:] starts internal KVO observers that
    // autorelease NSStrings via -[NSString initWithFormat:]. Drain those
    // locally instead of letting them pile up on the render thread's
    // job-scoped pool, which only flushes when the whole render finishes.
    @autoreleasepool {
        // Pin the SharedDecoder's asset / video track into local strong
        // references for the duration of this call. The members are
        // already __strong on the SharedDecoder, but capturing them
        // locally (a) keeps them alive across the AVAssetReader init
        // path even if something elsewhere were to clear the member,
        // and (b) crashes here at the load — with a clean stack — if
        // the underlying object is already dangling.
        AVAsset* localAsset = dec->asset;
        AVAssetTrack* localTrack = dec->videoTrack;
        if (!localAsset || !localTrack) {
            spdlog::error("AVFoundationVideoBridge: openAt called with asset={} track={} for {}",
                         fmt::ptr((__bridge void*)localAsset), fmt::ptr((__bridge void*)localTrack), dec->filename);
            return false;
        }

        NSError* error = nil;
        reader = [[AVAssetReader alloc] initWithAsset:localAsset error:&error];
        if (!reader || error) {
            spdlog::error("AVFoundationVideoBridge: Failed to create AVAssetReader: {}",
                         error ? [[error localizedDescription] UTF8String] : "unknown error");
            reader = nil;
            return false;
        }

        // HW path: ask AVAssetReader to deliver decoded BGRA pixel
        // buffers at the track's native resolution. SW path and raw
        // path: nil outputSettings makes AVAssetReader a pure demuxer;
        // SW runs its own VTDecompressionSession, raw converts the
        // bytes to BGRA directly.
        NSDictionary* outputSettings = nil;
        if (!dec->useSoftwareDecode && !dec->useRawDecode) {
            NSMutableDictionary* os = [@{
                (NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)
            } mutableCopy];
            // Decode-time scaling on the HW (AVAssetReader) path, matching what the
            // SW/generator lanes do via the VT session dstAttrs — deliver frames at
            // the pre-pass render size. If AVFoundation ever ignored these the
            // frames just come back native (correct, only no memory win).
            if (dec->decodeWidth > 0 && dec->decodeHeight > 0 &&
                (dec->decodeWidth < dec->nativeWidth || dec->decodeHeight < dec->nativeHeight)) {
                os[(NSString*)kCVPixelBufferWidthKey] = @(dec->decodeWidth);
                os[(NSString*)kCVPixelBufferHeightKey] = @(dec->decodeHeight);
            }
            outputSettings = os;
        }
        trackOutput = [[AVAssetReaderTrackOutput alloc] initWithTrack:localTrack
                                                       outputSettings:outputSettings];
        // Caching pixel buffers across render cycles means each one
        // outlives the CMSampleBuffer that originally referenced it.
        // With `alwaysCopiesSampleData = NO`, AVAssetReader hands us a
        // thin wrapper around a buffer-pool IOSurface; even with our
        // CVBufferRetain, the pool can decode a later frame back into
        // that surface — producing the "leftover blotches" artifact
        // (2026-07-20: an explicit post-vend copy with `= NO` was tried
        // and still diverged — the vended buffer can be rewritten in the
        // window between vend and copy — so AVFoundation's own copy it is).
        //
        // Exception: the rawvideo decode path immediately converts the
        // sample bytes into its own pooled BGRA CVPixelBuffer (see
        // decodeNextRaw) and releases the source sample before the next
        // copyNextSampleBuffer call — so the pool-reuse hazard doesn't
        // apply and the per-frame copy is wasted work (~30us/frame on
        // these small frames). Skip the copy in that case.
        trackOutput.alwaysCopiesSampleData = dec->useRawDecode ? NO : YES;

        if (![reader canAddOutput:trackOutput]) {
            spdlog::error("AVFoundationVideoBridge: Cannot add track output to reader");
            reader = nil;
            trackOutput = nil;
            return false;
        }
        [reader addOutput:trackOutput];

        // Rawvideo MOVs (typically FFmpeg-written) pack many samples into a
        // few giant chunks, and AVAssetReader cannot start a timeRange
        // mid-chunk: startReading succeeds but the reader completes with ZERO
        // samples. Serial playback never noticed (one consumer decodes
        // forward from 0), but any mid-file lane (re)open — backward seeks,
        // multiple consumers at different positions — silently produced "no
        // frame". For raw files, always read from 0 and demux-discard forward
        // to the target below; discarding is cheap (no decode, just chunk
        // reads).
        //
        // (A from-0 restart for the HW path was tried 2026-07-20 to make
        // every decoded byte continuous-from-0 — mid-stream-seek content was
        // observed to vary — but decode-discarding whole prefixes under
        // concurrent readers wedged MediaToolbox outright; reverted. HW
        // mid-stream starts are deterministic under the big obtainFrame
        // lock, which is why that lock stays — see obtainFrame.)
        const bool restartFromZero = dec->useRawDecode && timestampMS > 0;
        CMTime startTime = restartFromZero ? kCMTimeZero
                                           : CMTimeMakeWithSeconds(timestampMS / 1000.0, 600);
        CMTime duration = dec->asset.duration;
        CMTime rangeEnd = CMTimeSubtract(duration, startTime);
        if (CMTimeCompare(rangeEnd, kCMTimeZero) <= 0) {
            rangeEnd = kCMTimeZero;
        }
        reader.timeRange = CMTimeRangeMake(startTime, rangeEnd);

        if (![reader startReading]) {
            spdlog::error("AVFoundationVideoBridge: Failed to start reading: {}",
                         reader.error ? [[reader.error localizedDescription] UTF8String] : "unknown");
            reader = nil;
            trackOutput = nil;
            return false;
        }

        if (restartFromZero) {
            // Discard samples up to the target (demuxed for raw; decoded for
            // HW); keep the first sample the next decodeNext should serve
            // (there is no push-back on AVAssetReaderTrackOutput, so it is
            // stashed on the lane).
            int nilWhileReading = 0;
            for (int discardSafety = 20000000; discardSafety > 0; --discardSafety) {
                CMSampleBufferRef sample = nullptr;
                @try {
                    sample = [trackOutput copyNextSampleBuffer];
                } @catch (NSException* exception) {
                    spdlog::error("AVFoundationVideoBridge: Exception in positioning demux: {} - {}",
                                 [[exception name] UTF8String], [[exception reason] UTF8String]);
                    break;
                }
                if (!sample) {
                    // Bounded: a wedged reader can return nil-while-Reading
                    // forever; ~5s of retries is far beyond any real
                    // demuxer hiccup and a truncated positioning just makes
                    // the caller's decode loop fail into its own retry.
                    if (reader.status == AVAssetReaderStatusReading && ++nilWhileReading < 10000) {
                        std::this_thread::sleep_for(std::chrono::microseconds(500));
                        continue;
                    }
                    break; // past the end, or wedged
                }
                nilWhileReading = 0;
                if (!CMSampleBufferIsValid(sample) || !CMSampleBufferGetImageBuffer(sample)) {
                    CFRelease(sample);
                    continue;
                }
                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
                int ptsMs = CMTIME_IS_VALID(pts) ? (int)(CMTimeGetSeconds(pts) * 1000.0) : 0;
                if (ptsMs < timestampMS) {
                    CFRelease(sample);
                    continue;
                }
                pendingSample = sample; // consumed by the next decodeNextRaw
                break;
            }
        }

        demuxAtEnd = false;
        active = true;
        firstIsRelabelled = timestampMS > 0;
        // curPos isn't known until the first decoded frame's pts arrives;
        // store the seek target as a lower-bound placeholder so lane
        // selection treats this lane as "near targetMS" rather than at 0.
        curPos = timestampMS - 1;
        return true;
    }
}

bool SharedDecoder::Lane::openAtGenerator(SharedDecoder* dec, int timestampMS) {
    close();
    @autoreleasepool {
        const auto& pi = dec->ptsIndex;
        // Callers position in the emit (movie) domain; the index is media
        // domain.
        const bool cutFrame = dec->firstCutMs > 0 && dec->idealFramePts(timestampMS) == dec->emitIndex.front();
        const int mediaTarget = cutFrame ? dec->firstCutMediaMs : timestampMS - dec->genEmitShiftMs;
        auto it = std::lower_bound(pi.begin(), pi.end(), mediaTarget);
        if (it == pi.end()) {
            // Beyond the last frame: anchor at the last frame's origin so the
            // chain ends quickly and reports demuxAtEnd.
            it = pi.end() - 1;
        }
        int64_t oIdx = 0;
        int oPts = 0;
        size_t oPres = 0;
        if (!dec->computeOrigin(*it, oIdx, oPts, oPres)) {
            spdlog::error("AVFoundationVideoBridge: no origin for pts {} in {}", *it, dec->filename);
            return false;
        }
        cursor = [dec->videoTrack makeSampleCursorAtFirstSampleInDecodeOrder];
        if (cursor == nil) {
            spdlog::error("AVFoundationVideoBridge: cursor creation failed for {}", dec->filename);
            return false;
        }
        if (oIdx > 0 && [cursor stepInDecodeOrderByCount:oIdx] != oIdx) {
            spdlog::error("AVFoundationVideoBridge: cursor step to {} failed for {}", oIdx, dec->filename);
            cursor = nil;
            return false;
        }
        decodeIdx = oIdx;
        nextPtsIdx = oPres;
        originPts = oPts;
        fedSinceEmit = 0;
        demuxAtEnd = false;
        active = true;
        // curPos isn't known until the first emitted frame; store the seek
        // target as a lower-bound placeholder for lane selection.
        curPos = timestampMS - 1;
        return true;
    }
}

void SharedDecoder::Lane::releaseGenBatch() {
    if (genBatch) {
        CFRelease(genBatch);
        genBatch = nullptr;
    }
    genBatchCount = 0;
    genBatchNext = 0;
}

bool SharedDecoder::Lane::feedGeneratorSample(SharedDecoder* dec) {
    @autoreleasepool {
        if (genBatch == nullptr) {
            if (@available(macOS 13.0, iOS 16.0, *)) {
                AVSampleBufferRequest* req = [[AVSampleBufferRequest alloc] initWithStartCursor:cursor];
                // The default direction, None, ignores the counts and loads
                // one sample.
                req.direction = AVSampleBufferRequestDirectionForward;
                req.preferredMinSampleCount = 1;
                const bool single = genSinglesLeft > 0 || dec->batchesUnusable.load();
                req.maxSampleCount = single ? 1 : (NSInteger)dec->sampleBatchMax;
                NSError* err = nil;
                NSError* batchErr = nil;
                bool batchFailed = false;
                {
                    std::lock_guard<std::mutex> glk(dec->generatorMutex);
                    genBatch = [dec->sampleGenerator createSampleBufferForRequest:req error:&err];
                    if (!genBatch && req.maxSampleCount > 1) {
                        // One unreadable sample (a truncated file) fails the
                        // whole batch, including the good ones before it.
                        batchFailed = true;
                        batchErr = err;
                        req.maxSampleCount = 1;
                        err = nil;
                        genBatch = [dec->sampleGenerator createSampleBufferForRequest:req error:&err];
                    }
                }
                if (batchFailed) {
                    genSinglesLeft = dec->sampleBatchMax;
                    if (!dec->batchFailureLogged.exchange(true)) {
                        spdlog::warn("AVFoundationVideoBridge: sample batch failed at decode idx {} in {}: {}; reading single samples for a while",
                                     decodeIdx, dec->filename,
                                     batchErr ? [[batchErr localizedDescription] UTF8String] : "unknown");
                    }
                }
                if (!genBatch) {
                    // Skipping loses frames, so first give a passing read
                    // error (a network share) a moment to clear.
                    bool known = false;
                    {
                        std::lock_guard<std::mutex> glk(dec->generatorMutex);
                        known = dec->unreadableIdxs.count(decodeIdx) != 0;
                    }
                    if (!known && unreadableRuns == 0) {
                        std::this_thread::sleep_for(std::chrono::milliseconds(20));
                        std::lock_guard<std::mutex> glk(dec->generatorMutex);
                        req.maxSampleCount = 1;
                        err = nil;
                        genBatch = [dec->sampleGenerator createSampleBufferForRequest:req error:&err];
                    }
                    if (!genBatch) {
                        if (!known) {
                            spdlog::warn("AVFoundationVideoBridge: sample generator failed at decode idx {} in {}: {}",
                                         decodeIdx, dec->filename,
                                         err ? [[err localizedDescription] UTF8String] : "unknown");
                            std::lock_guard<std::mutex> glk(dec->generatorMutex);
                            dec->unreadableIdxs.insert(decodeIdx);
                        }
                        return skipUnreadableSample(dec);
                    }
                }
                unreadableRuns = 0;
                if (genSinglesLeft > 0) {
                    --genSinglesLeft;
                }
                genBatchCount = CMSampleBufferGetNumSamples(genBatch);
                if (genBatchCount <= 0) {
                    releaseGenBatch();
                    return false;
                }
            } else {
                return false;
            }
        }

        const CFIndex batchPos = genBatchNext;
        const CFIndex batchCount = genBatchCount;
        CMSampleBufferRef one = nullptr;
        OSStatus splitStatus = noErr;
        if (batchCount == 1) {
            one = (CMSampleBufferRef)CFRetain(genBatch);
        } else {
            splitStatus = CMSampleBufferCopySampleBufferForRange(kCFAllocatorDefault, genBatch,
                                                                 CFRangeMake(batchPos, 1), &one);
            if (splitStatus != noErr) {
                one = nullptr;
            }
        }
        if (++genBatchNext >= genBatchCount) {
            // An idle chain must not sit on megabytes of used samples.
            releaseGenBatch();
        }

        if (one && batchCount > 1) {
            // Batch integrity check: the split sample must be the decode-order
            // sample the cursor bookkeeping says it is. Its pts can't tell (see
            // below), its decode timestamp can.
            CMTime dts = CMSampleBufferGetDecodeTimeStamp(one);
            if (!CMTIME_IS_VALID(dts)) {
                dts = CMSampleBufferGetPresentationTimeStamp(one); // no reordering
            }
            CMTime expected = dec->decodeOrderDts[(size_t)decodeIdx];
            if (!CMTIME_IS_VALID(expected)) {
                expected = dec->decodeOrderTimes[(size_t)decodeIdx];
            }
            if (CMTimeCompare(dts, expected) != 0) {
                CFRelease(one);
                releaseGenBatch();
                if (!dec->batchesUnusable.exchange(true)) {
                    spdlog::warn("AVFoundationVideoBridge: batch sample dts {}ms != expected {}ms at idx {} (batch {}/{}) in {}; reading single samples",
                                 CMTimeGetSeconds(dts) * 1000.0, CMTimeGetSeconds(expected) * 1000.0, decodeIdx,
                                 (long)batchPos, (long)batchCount, dec->filename);
                }
                return true; // nothing consumed: the next pass reads this sample alone
            }

            // A multi-sample batch reports its pts in ascending order even when
            // B-frames put the samples in another, so take each one from the index.
            CMSampleTimingInfo timing = { kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid };
            CMSampleBufferGetSampleTimingInfo(one, 0, &timing);
            timing.presentationTimeStamp = dec->decodeOrderTimes[(size_t)decodeIdx];
            CMSampleBufferRef timed = nullptr;
            const OSStatus timingStatus =
                CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, one, 1, &timing, &timed);
            CFRelease(one);
            one = timed;
            if (timingStatus != noErr || !timed) {
                spdlog::warn("AVFoundationVideoBridge: sample retiming failed ({}) at idx {} in {}",
                             (int)timingStatus, decodeIdx, dec->filename);
                one = nullptr;
            }
        } else if (!one) {
            spdlog::warn("AVFoundationVideoBridge: sample split failed ({}) at idx {} in {}",
                         (int)splitStatus, decodeIdx, dec->filename);
        }

        if (one) {
            const CMTime onePts = CMSampleBufferGetPresentationTimeStamp(one);
            const int onePtsMs = CMTIME_IS_VALID(onePts) ? (int)(CMTimeGetSeconds(onePts) * 1000.0) : -1;
            if (onePtsMs != dec->decodeOrderPts[(size_t)decodeIdx]) {
                spdlog::warn("AVFoundationVideoBridge: sample pts {} != expected {} at idx {} in {}",
                             onePtsMs, dec->decodeOrderPts[(size_t)decodeIdx], decodeIdx, dec->filename);
            }
            if (dec->useRawDecode) {
                CVPixelBufferRef bgra = dec->rawSampleToBGRA(one);
                CFRelease(one);
                if (bgra) {
                    DecodedEntry entry;
                    entry.image = bgra;
                    entry.ptsMs = onePtsMs >= 0 ? onePtsMs : 0;
                    std::lock_guard<std::mutex> lk(queueMutex);
                    ptsQueue.push(entry);
                } else {
                    spdlog::warn("AVFoundationVideoBridge: raw sample at idx {} in {} has no usable frame data",
                                 decodeIdx, dec->filename);
                }
                [cursor stepInDecodeOrderByCount:1];
                ++decodeIdx;
                return true;
            }
            CMVideoFormatDescriptionRef fmt =
                (CMVideoFormatDescriptionRef)CMSampleBufferGetFormatDescription(one);
            if (!fmt || !ensureVTSession(fmt, /*allowHW=*/!dec->useSoftwareDecode, dec)) {
                CFRelease(one);
                spdlog::error("AVFoundationVideoBridge: VT session unavailable for generator decode of {}", dec->filename);
                return false;
            }
            VTDecodeInfoFlags info = 0;
            // Async lets VideoToolbox pipeline the decode the way AVAssetReader
            // does internally. Determinism is unaffected: emission is strictly
            // sequenced by the expected pts order, not by callback arrival.
            OSStatus st = VTDecompressionSessionDecodeFrame(
                vtSession, one, kVTDecodeFrame_EnableAsynchronousDecompression, nullptr, &info);
            CFRelease(one);
            if (st != noErr) {
                // Frame lost — the emit loop's lost-frame guard skips its pts.
                spdlog::warn("AVFoundationVideoBridge: generator decode failed ({}) at idx {} in {}",
                             (int)st, decodeIdx, dec->filename);
            }
        }
        [cursor stepInDecodeOrderByCount:1];
        ++decodeIdx;
        return true;
    }
}

bool SharedDecoder::Lane::skipUnreadableSample(SharedDecoder* dec) {
    if (++unreadableRuns > kMaxUnreadableRuns) {
        return false;
    }
    // Samples between here and the next sync may reference the lost one, and
    // reference-damaged frames must not reach the shared cache.
    const auto& syncs = dec->syncDecodeIdxs;
    auto it = std::upper_bound(syncs.begin(), syncs.end(), decodeIdx);
    if (it == syncs.end()) {
        return false;
    }
    const int64_t count = *it - decodeIdx;
    if ([cursor stepInDecodeOrderByCount:count] != count) {
        return false;
    }
    for (; decodeIdx < *it; ++decodeIdx) {
        lostPts.insert(dec->decodeOrderPts[(size_t)decodeIdx]);
    }
    return true;
}

CVPixelBufferRef SharedDecoder::Lane::decodeNextGenerator(SharedDecoder* dec, int& outPtsMs) {
    if (cursor == nil && !demuxAtEnd) {
        return nullptr;
    }
    const auto& pi = dec->ptsIndex;
    const int64_t totalSamples = (int64_t)dec->decodeOrderPts.size();
    // Bounded: each pass either emits, feeds one sample, or skips one lost
    // pts. 4096 passes is far past any real GOP + reorder depth.
    for (int guard = 0; guard < 4096; ++guard) {
        while (nextPtsIdx < pi.size() && lostPts.erase(pi[nextPtsIdx]) != 0) {
            ++nextPtsIdx;
        }

        // 1. Emit the next presentation-order frame if it has decoded.
        {
            std::lock_guard<std::mutex> lk(queueMutex);
            while (!ptsQueue.empty() && ptsQueue.top().ptsMs < originPts) {
                // Leading pictures decoded before the chain origin's pts —
                // never servable from this chain (computeOrigin routed any
                // consumer that wants them to an earlier origin); with a
                // non-IDR sync origin they may be reference-damaged, so they
                // must not reach the shared cache.
                CVBufferRelease(ptsQueue.top().image);
                ptsQueue.pop();
            }
            if (!ptsQueue.empty() && nextPtsIdx < pi.size()) {
                const int64_t top = ptsQueue.top().ptsMs;
                if (top == (int64_t)pi[nextPtsIdx]) {
                    CVPixelBufferRef img = (CVPixelBufferRef)ptsQueue.top().image;
                    outPtsMs = dec->emitPtsFor((int)top);
                    ptsQueue.pop();
                    ++nextPtsIdx;
                    fedSinceEmit = 0;
                    return img; // retain from vtOutputCallback passes to caller
                }
                if (top > (int64_t)pi[nextPtsIdx] && fedSinceEmit > 64) {
                    // The expected frame's decode failed and can never emit.
                    spdlog::warn("AVFoundationVideoBridge: skipping lost frame pts {} in {}",
                                 pi[nextPtsIdx], dec->filename);
                    ++nextPtsIdx;
                    continue;
                }
            }
        }

        // 2. Stream exhausted: flush reorder state and drain what remains.
        if (decodeIdx >= totalSamples) {
            if (vtSession) {
                VTDecompressionSessionFinishDelayedFrames(vtSession);
                VTDecompressionSessionWaitForAsynchronousFrames(vtSession);
            }
            std::lock_guard<std::mutex> lk(queueMutex);
            while (!ptsQueue.empty()) {
                const int64_t top = ptsQueue.top().ptsMs;
                if (top < originPts || nextPtsIdx >= pi.size() || top < (int64_t)pi[nextPtsIdx]) {
                    CVBufferRelease(ptsQueue.top().image);
                    ptsQueue.pop();
                    continue;
                }
                if (top > (int64_t)pi[nextPtsIdx]) {
                    ++nextPtsIdx; // expected frame lost at end of stream
                    continue;
                }
                CVPixelBufferRef img = (CVPixelBufferRef)ptsQueue.top().image;
                outPtsMs = dec->emitPtsFor((int)top);
                ptsQueue.pop();
                ++nextPtsIdx;
                return img;
            }
            demuxAtEnd = true;
            return nullptr;
        }

        // 3. Feed the next compressed sample. Bound the async pipeline: if
        // plenty of outputs are queued but the expected frame still isn't
        // among them, drain the decoder before feeding more.
        if (queueSize() >= 32 && vtSession) {
            VTDecompressionSessionWaitForAsynchronousFrames(vtSession);
        }
        if (!feedGeneratorSample(dec)) {
            decodeIdx = totalSamples; // force the drain path next pass
            continue;
        }
        ++fedSinceEmit;
    }
    spdlog::error("AVFoundationVideoBridge: generator decode made no progress in {}", dec->filename);
    return nullptr;
}

void SharedDecoder::Lane::vtOutputCallback(void* refCon, void* /*sourceFrameRefCon*/,
                                            OSStatus status, VTDecodeInfoFlags /*infoFlags*/,
                                            CVImageBufferRef imageBuffer,
                                            CMTime pts, CMTime /*duration*/) {
    Lane* self = static_cast<Lane*>(refCon);
    if (IsVTBadDataStatus(status)) {
        self->vtBadDataErrors++;
    }
    if (status != noErr || imageBuffer == nullptr) return;

    // Copy the decoded surface NOW (see outCopyPool). The callback body is
    // the only interval where the decoder guarantees the surface's pixels.
    CVImageBufferRef owned = nullptr;
    const int w = (int)CVPixelBufferGetWidth(imageBuffer);
    const int h = (int)CVPixelBufferGetHeight(imageBuffer);
    if (CVPixelBufferGetPixelFormatType(imageBuffer) == kCVPixelFormatType_32BGRA) {
        if (self->outCopyPool && (self->outCopyW != w || self->outCopyH != h)) {
            CVPixelBufferPoolRelease(self->outCopyPool);
            self->outCopyPool = nullptr;
        }
        if (!self->outCopyPool) {
            NSDictionary* pbAttrs = @{
                (NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                (NSString*)kCVPixelBufferWidthKey: @(w),
                (NSString*)kCVPixelBufferHeightKey: @(h),
            };
            NSDictionary* poolAttrs = @{
                (NSString*)kCVPixelBufferPoolMinimumBufferCountKey: @(kReadAheadFrames * 2),
            };
            if (CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                        (__bridge CFDictionaryRef)poolAttrs,
                                        (__bridge CFDictionaryRef)pbAttrs,
                                        &self->outCopyPool) == kCVReturnSuccess) {
                self->outCopyW = w;
                self->outCopyH = h;
            } else {
                self->outCopyPool = nullptr;
            }
        }
        CVPixelBufferRef dst = nullptr;
        if (self->outCopyPool) {
            if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, self->outCopyPool, &dst) != kCVReturnSuccess) {
                dst = nullptr;
            }
        }
        if (!dst) {
            if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                    nullptr, &dst) != kCVReturnSuccess) {
                dst = nullptr;
            }
        }
        if (dst) {
            CVPixelBufferLockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
            CVPixelBufferLockBaseAddress(dst, 0);
            const uint8_t* sp = (const uint8_t*)CVPixelBufferGetBaseAddress(imageBuffer);
            uint8_t* dp = (uint8_t*)CVPixelBufferGetBaseAddress(dst);
            const size_t ss = CVPixelBufferGetBytesPerRow(imageBuffer);
            const size_t ds = CVPixelBufferGetBytesPerRow(dst);
            if (ss == ds) {
                memcpy(dp, sp, ds * (size_t)h);
            } else {
                const size_t row = (size_t)w * 4;
                for (int y = 0; y < h; y++) {
                    memcpy(dp + (size_t)y * ds, sp + (size_t)y * ss, row);
                }
            }
            CVPixelBufferUnlockBaseAddress(dst, 0);
            CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
            owned = dst; // +1 from create
        }
    }
    if (!owned) {
        owned = (CVImageBufferRef)CVBufferRetain(imageBuffer);
    }

    DecodedEntry entry;
    entry.image = owned;
    entry.ptsMs = CMTIME_IS_VALID(pts) ? (int64_t)(CMTimeGetSeconds(pts) * 1000.0) : 0;
    std::lock_guard<std::mutex> lk(self->queueMutex);
    self->ptsQueue.push(entry);
}

bool SharedDecoder::Lane::ensureVTSession(CMVideoFormatDescriptionRef formatDesc, bool allowHW, SharedDecoder* dec) {
    if (!formatDesc) return false;
    if (vtSession && cachedFormatDesc &&
        CMFormatDescriptionEqual((CMFormatDescriptionRef)cachedFormatDesc,
                                 (CMFormatDescriptionRef)formatDesc)) {
        return true;
    }

    if (vtSession) {
        VTDecompressionSessionInvalidate(vtSession);
        CFRelease(vtSession);
        vtSession = nullptr;
    }
    if (cachedFormatDesc) {
        CFRelease(cachedFormatDesc);
        cachedFormatDesc = nullptr;
    }
    cachedFormatDesc = (CMVideoFormatDescriptionRef)CFRetain(formatDesc);

    // allowHW: the generator path for ordinary files wants the same
    // hardware decoder AVAssetReader would use. The probe-detected
    // software-only files (and the legacy SW lane path) force it off.
    NSDictionary* spec = allowHW
        ? @{
              (NSString*)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @YES
          }
        : @{
              (NSString*)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @NO,
              (NSString*)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: @NO
          };
    NSMutableDictionary* dstAttrs = [@{
        (NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{}
    } mutableCopy];
    // Decode-time scaling (see SharedDecoder::open): ask VideoToolbox to emit
    // frames at the pre-pass max render size instead of native. VT scales during
    // decode via the media-engine scaler.
    if (dec != nullptr && dec->decodeWidth > 0 && dec->decodeHeight > 0 &&
        (dec->decodeWidth < dec->nativeWidth || dec->decodeHeight < dec->nativeHeight)) {
        dstAttrs[(NSString*)kCVPixelBufferWidthKey] = @(dec->decodeWidth);
        dstAttrs[(NSString*)kCVPixelBufferHeightKey] = @(dec->decodeHeight);
    }

    VTDecompressionOutputCallbackRecord cb = {
        .decompressionOutputCallback = &Lane::vtOutputCallback,
        .decompressionOutputRefCon = this
    };

    OSStatus status = VTDecompressionSessionCreate(
        kCFAllocatorDefault,
        cachedFormatDesc,
        (__bridge CFDictionaryRef)spec,
        (__bridge CFDictionaryRef)dstAttrs,
        &cb,
        &vtSession);

    if (status != noErr) {
        spdlog::error("AVFoundationVideoBridge: VTDecompressionSessionCreate (SW) failed: {}", (int)status);
        vtSession = nullptr;
        return false;
    }
    return true;
}

CVPixelBufferRef SharedDecoder::Lane::decodeNext(SharedDecoder* dec, int& outPtsMs) {
    if (dec->useGenerator) {
        return decodeNextGenerator(dec, outPtsMs);
    }
    if (!reader) {
        return nullptr;
    }
    if (dec->useRawDecode) {
        if (pendingSample) {
            // A stashed positioning sample is servable regardless of the
            // reader's current status (it may already be Completed when the
            // stash is the file's last sample).
            return decodeNextRaw(dec, outPtsMs);
        }
        AVAssetReaderStatus readerStatus = reader.status;
        if (readerStatus != AVAssetReaderStatusReading) {
            if (readerStatus == AVAssetReaderStatusFailed) {
                spdlog::error("AVFoundationVideoBridge: Reader failed (raw): {}",
                             reader.error ? [[reader.error localizedDescription] UTF8String] : "unknown");
            }
            demuxAtEnd = true;
            return nullptr;
        }
        return decodeNextRaw(dec, outPtsMs);
    }
    if (!dec->useSoftwareDecode) {
        AVAssetReaderStatus readerStatus = reader.status;
        if (readerStatus != AVAssetReaderStatusReading) {
            if (readerStatus == AVAssetReaderStatusFailed) {
                spdlog::error("AVFoundationVideoBridge: Reader failed: {}",
                             reader.error ? [[reader.error localizedDescription] UTF8String] : "unknown");
            }
            demuxAtEnd = true;
            return nullptr;
        }
        return decodeNextHW(dec, outPtsMs);
    }
    return decodeNextSW(dec, outPtsMs);
}

CVPixelBufferRef SharedDecoder::Lane::decodeNextHW(SharedDecoder* dec, int& outPtsMs) {
    @autoreleasepool {
        // Transient nils (demuxer starvation while the reader is still in
        // the reading state), invalid sample buffers and samples without an
        // image buffer all used to bubble up as "no frame for this
        // timestamp" — the video effect then silently skipped drawing that
        // frame at run-to-run-varying positions.  Consume/retry them here;
        // only a non-reading reader status is a real end.
        for (int attempts = 0; attempts < 200; attempts++) {
            CMSampleBufferRef sampleBuffer = nullptr;

            @try {
                sampleBuffer = [trackOutput copyNextSampleBuffer];
            } @catch (NSException* exception) {
                spdlog::error("AVFoundationVideoBridge: Exception in copyNextSampleBuffer: {} - {}",
                             [[exception name] UTF8String], [[exception reason] UTF8String]);
                demuxAtEnd = true;
                return nullptr;
            }

            if (!sampleBuffer) {
                if (reader.status != AVAssetReaderStatusReading) {
                    demuxAtEnd = true;
                    return nullptr;
                }
                std::this_thread::sleep_for(std::chrono::microseconds(500));
                continue;
            }

            if (!CMSampleBufferIsValid(sampleBuffer)) {
                spdlog::warn("AVFoundationVideoBridge: Invalid sample buffer received");
                CFRelease(sampleBuffer);
                continue;
            }

            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
            int ptsMs = CMTIME_IS_VALID(pts) ? (int)(CMTimeGetSeconds(pts) * 1000.0) : 0;

            CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
            if (!imageBuffer) {
                CFRelease(sampleBuffer);
                continue;
            }
            if (std::exchange(firstIsRelabelled, false) && !dec->emitIndex.empty() &&
                CMTimeCompare(pts, reader.timeRange.start) <= 0) {
                // Lanes open ahead of the frame they are for, so it isn't this one,
                // and the index may have another frame at that time.
                CFRelease(sampleBuffer);
                continue;
            }
            CVBufferRetain(imageBuffer);
            CFRelease(sampleBuffer);
            outPtsMs = ptsMs;
            return imageBuffer;
        }
        spdlog::warn("AVFoundationVideoBridge: no decodable sample after retries (status=reading)");
        return nullptr;
    }
}

CVPixelBufferRef SharedDecoder::Lane::decodeNextSW(SharedDecoder* dec, int& outPtsMs) {
    const int threshold = kMaxBFrameDelay + 1;

    // A stream the software VTDecompressionSession can't handle fails every
    // frame with -8969 (codecBadDataErr) — e.g. lossless H.264
    // carrying the High 4:4:4 profile at <64px, which VideoToolbox rejects.
    // Because the failed decodes never enqueue anything, queueSize() stays 0
    // and this loop would otherwise demux the *entire* file on a single call
    // (and do so again for every requested timestamp, turning a 20s render
    // into hours). Give up after a run of consecutive failures with nothing
    // decoded so the caller can treat the stream as undecodable.
    constexpr int kMaxConsecutiveDecodeFailures = 64;
    int consecutiveFailures = 0;

    while (!demuxAtEnd && queueSize() < threshold) {
        if (reader.status != AVAssetReaderStatusReading) {
            demuxAtEnd = true;
            break;
        }
        @autoreleasepool {
            CMSampleBufferRef sample = nullptr;
            @try {
                sample = [trackOutput copyNextSampleBuffer];
            } @catch (NSException* exception) {
                spdlog::error("AVFoundationVideoBridge: Exception in copyNextSampleBuffer (SW): {} - {}",
                             [[exception name] UTF8String], [[exception reason] UTF8String]);
                demuxAtEnd = true;
                return nullptr;
            }
            if (!sample) {
                demuxAtEnd = true;
                break;
            }

            CMVideoFormatDescriptionRef sampleFormat =
                (CMVideoFormatDescriptionRef)CMSampleBufferGetFormatDescription(sample);
            if (!sampleFormat) {
                spdlog::debug("AVFoundationVideoBridge: SW sample with no format description, skipping");
                CFRelease(sample);
                continue;
            }
            if (!ensureVTSession(sampleFormat, /*allowHW=*/false, dec)) {
                spdlog::error("AVFoundationVideoBridge: ensureVTSession failed (sample format desc {}); aborting SW lane",
                             (void*)sampleFormat);
                CFRelease(sample);
                demuxAtEnd = true;
                return nullptr;
            }

            VTDecodeFrameFlags flags = 0;
            VTDecodeInfoFlags info = 0;
            OSStatus status = VTDecompressionSessionDecodeFrame(vtSession, sample, flags, nullptr, &info);
            CFRelease(sample);
            if (status != noErr) {
                spdlog::warn("AVFoundationVideoBridge: VTDecompressionSessionDecodeFrame failed: {}", (int)status);
                if (++consecutiveFailures >= kMaxConsecutiveDecodeFailures && queueSize() == 0) {
                    spdlog::error("AVFoundationVideoBridge: {} consecutive software decode failures with no decoded output for {}; "
                                  "treating stream as undecodable by VideoToolbox",
                                  consecutiveFailures, dec->filename);
                    if (IsVTBadDataStatus(status)) {
                        dec->rejectedByVideoToolbox = true;
                    }
                    demuxAtEnd = true;
                    break;
                }
            } else {
                consecutiveFailures = 0;
            }
        }
    }

    // At end-of-stream, drain anything VT still has buffered for B-frame
    // reordering before declaring the queue authoritative.
    if (demuxAtEnd && vtSession && queueSize() < threshold) {
        VTDecompressionSessionFinishDelayedFrames(vtSession);
        VTDecompressionSessionWaitForAsynchronousFrames(vtSession);
    }

    DecodedEntry entry{};
    bool got = false;
    {
        std::lock_guard<std::mutex> lk(queueMutex);
        if (!ptsQueue.empty()) {
            entry = ptsQueue.top();
            ptsQueue.pop();
            got = true;
        }
    }
    if (!got) {
        return nullptr;
    }

    outPtsMs = (int)entry.ptsMs;
    if (dec->firstCutMs > 0 && outPtsMs == dec->emitIndex.front() - dec->firstCutMs) {
        outPtsMs = dec->emitIndex.front();
    }
    // Pass ownership of the retained CVImageBufferRef to caller.
    return entry.image;
}

CVPixelBufferRef SharedDecoder::Lane::decodeNextRaw(SharedDecoder* dec, int& outPtsMs) {
    @autoreleasepool {
        // Empty preface samples (image buffer == nil) show up occasionally on
        // lane open, and copyNextSampleBuffer can return nil transiently while
        // the reader is still in the reading state.  Both used to bubble up as
        // "no frame for this timestamp", making the video effect skip drawing
        // that frame at run-to-run-varying positions.  Consume prefaces and
        // retry transients here; only a non-reading status is a real end.
        CVImageBufferRef srcImage = nullptr;
        int ptsMs = 0;
        // Serve the sample openAt's positioning demux stashed before pulling
        // new ones from the reader.
        if (pendingSample) {
            CMTime pendingPts = CMSampleBufferGetPresentationTimeStamp(pendingSample);
            ptsMs = CMTIME_IS_VALID(pendingPts) ? (int)(CMTimeGetSeconds(pendingPts) * 1000.0) : 0;
            srcImage = CMSampleBufferGetImageBuffer(pendingSample);
            if (srcImage) {
                CVPixelBufferRetain(srcImage);
            }
            CFRelease(pendingSample);
            pendingSample = nullptr;
        }
        for (int attempts = 0; attempts < 200 && !srcImage; attempts++) {
            CMSampleBufferRef sample = nullptr;
            @try {
                sample = [trackOutput copyNextSampleBuffer];
            } @catch (NSException* exception) {
                spdlog::error("AVFoundationVideoBridge: Exception in copyNextSampleBuffer (raw): {} - {}",
                             [[exception name] UTF8String], [[exception reason] UTF8String]);
                demuxAtEnd = true;
                return nullptr;
            }
            if (!sample) {
                if (reader.status != AVAssetReaderStatusReading) {
                    demuxAtEnd = true;
                    return nullptr;
                }
                std::this_thread::sleep_for(std::chrono::microseconds(500));
                continue;
            }
            if (!CMSampleBufferIsValid(sample)) {
                CFRelease(sample);
                continue;
            }

            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
            ptsMs = CMTIME_IS_VALID(pts) ? (int)(CMTimeGetSeconds(pts) * 1000.0) : 0;

            // For uncompressed (rawvideo) tracks AVAssetReader hands us the
            // frame as a CVPixelBufferRef on the sample's image buffer, not
            // as a CMBlockBuffer.
            srcImage = CMSampleBufferGetImageBuffer(sample);
            if (srcImage) {
                CVPixelBufferRetain(srcImage);
            }
            CFRelease(sample);
        }
        if (!srcImage) {
            spdlog::warn("AVFoundationVideoBridge: no decodable raw sample after retries (status=reading)");
            return nullptr;
        }

        // Even when the source is already BGRA it must be COPIED into one of
        // our own pool buffers, never handed back directly: with
        // alwaysCopiesSampleData=NO the sample's pixel buffer aliases the
        // demuxer's internal read buffer, and callers retain returned frames
        // long-term (shared + per-handle caches) — a later lane close/reopen
        // (cancelReading) or buffer recycle rewrites those bytes in place.
        // The whole raw path's =NO optimization is justified by "decodeNextRaw
        // always copies"; keep that invariant true for every layout.
        const int w = (int)CVPixelBufferGetWidth(srcImage);
        const int h = (int)CVPixelBufferGetHeight(srcImage);

        CVPixelBufferLockBaseAddress(srcImage, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRef bgra = dec->makeRawBGRA((const uint8_t*)CVPixelBufferGetBaseAddress(srcImage),
                                                 CVPixelBufferGetBytesPerRow(srcImage), w, h);
        CVPixelBufferUnlockBaseAddress(srcImage, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(srcImage);
        if (!bgra) {
            return nullptr;
        }

        outPtsMs = ptsMs;
        return bgra;
    }
}

SharedDecoder::Lane* SharedDecoder::selectLane(int targetMS, int gracetimeMS, int& outOpenAtMS) {
    Lane* best = nullptr;
    int bestGap = INT_MAX;
    Lane* oldestActive = nullptr;
    int64_t oldestTick = INT64_MAX;
    Lane* firstInactive = nullptr;

    // With the asset pin reader (see open()) holding the AVAsset's
    // CoreMedia state alive, every lane is fully recreatable for LRU
    // eviction. If the pin reader couldn't be set up, lane 0 falls back
    // to its legacy anchor role: opened eagerly at construction so the
    // asset has at least one live AVAssetReader, never closed-and-
    // reopened (closing would risk invalidating the asset and crashing
    // the next AVAssetReader init).
    const bool laneZeroIsAnchor = (pinReader == nil) && !useGenerator;
    const size_t laneLimit = useGenerator ? lanes.size() : (size_t)kLegacyLanesPerFile;
    for (size_t i = 0; i < laneLimit; ++i) {
        auto& lane = lanes[i];
        if (lane.busy) {
            // A generator chain is decoding on it outside the mutex.
            continue;
        }
        if (!lane.active) {
            if (!firstInactive) firstInactive = &lane;
            continue;
        }
        // Generator chains must be STRICTLY behind the target: curPos is the
        // last pts EMITTED, so a chain at curPos == target has already
        // emitted the target frame and its next emission is one frame late —
        // if the cache entry was evicted, the crossed-rule would then serve
        // that later frame (observed as rare one-frame-late serves under
        // eviction pressure). The legacy reader path keeps <= (gate parity).
        const bool laneBehind = useGenerator ? (lane.curPos < targetMS)
                                             : (lane.curPos <= targetMS);
        if (!lane.demuxAtEnd && laneBehind) {
            int gap = targetMS - lane.curPos;
            // Raw lanes always catch up by decoding forward: their readers
            // restart from 0 (see openAt), so a recreate costs the whole
            // prefix while a forward catch-up costs only the gap. Compressed
            // lanes keep the legacy rule — past ~1s ahead, a fresh reader is
            // cheaper than decode-and-discard. This only gates BEST
            // eligibility — a too-far-behind lane must still fall through to
            // the LRU bookkeeping below, or it becomes invisible to recreate
            // and selectLane can report "no lane" with idle lanes sitting
            // right there (frames then silently drop).
            if (useRawDecode || gap <= kForwardSkipMS + gracetimeMS) {
                if (gap < bestGap) {
                    bestGap = gap;
                    best = &lane;
                }
            }
        }
        if ((!laneZeroIsAnchor || i != 0) && lane.lastUsedTick < oldestTick) {
            oldestTick = lane.lastUsedTick;
            oldestActive = &lane;
        }
    }

    if (best) {
        best->lastUsedTick = ++laneTick;
        outOpenAtMS = -1;
        return best;
    }

    Lane* lane = firstInactive ? firstInactive : oldestActive;
    if (!lane) {
        outOpenAtMS = -1;
        return nullptr;
    }

    // The (re)open is the CALLER's job, outside the decoder mutex: for
    // HW/raw readers openAt restarts from 0 and decode-discards the whole
    // prefix, which can take seconds — holding the lock through that
    // stalls every cache-hit consumer of the file.
    outOpenAtMS = std::max(0, targetMS - frameMS);
    lane->lastUsedTick = ++laneTick;
    return lane;
}

CVPixelBufferRef SharedDecoder::findLastFrame(Lane* lane, int targetMS, int& outPts) {
    const int endMS = emitIndex.empty() ? targetMS : emitIndex.back();
    for (int64_t backMS = 1000;; backMS *= 4) {
        const int openMS = (int)std::max<int64_t>(0, endMS - backMS);
        int firstPassPts = -1;
        for (int pass = 0; pass < 2; ++pass) {
            lane->close();
            if (!lane->openAt(this, openMS)) {
                return nullptr;
            }
            CVPixelBufferRef last = nullptr;
            int lastPts = -1;
            int pts = 0;
            while (CVPixelBufferRef pb = lane->decodeNext(this, pts)) {
                CVBufferRelease(last);
                last = pb;
                lastPts = pts;
            }
            if (last != nullptr && lane->demuxAtEnd && pass == 1 && lastPts == firstPassPts) {
                outPts = lastPts;
                return last;
            }
            CVBufferRelease(last);
            if (!lane->demuxAtEnd || pass == 1) {
                return nullptr;
            }
            if (lastPts < 0) {
                break; // nothing decodes from here on: open further back
            }
            firstPassPts = lastPts;
        }
        if (openMS == 0) {
            return nullptr;
        }
    }
}

CVPixelBufferRef SharedDecoder::serveFoundLastFrame(int targetMS, int foundPts, CVPixelBufferRef found,
                                                    const std::vector<int64_t>& sortedAnchors, int& outPts) {
    cacheInsert(foundPts, found, sortedAnchors);
    CVBufferRelease(found);
    if (emitIndex.empty()) {
        if (targetMS - frameMS / 2 > foundPts) {
            noIndexLastPts.store(foundPts, std::memory_order_relaxed);
        }
    } else if (foundPts < idealFramePts(targetMS)) {
        spdlog::warn("AVFoundationVideoBridge: the frames of {} after {}ms do not decode, showing that one", filename, foundPts);
        lastServablePts.store(foundPts, std::memory_order_relaxed);
    }
    return cacheLookup(targetMS, outPts);
}

CVPixelBufferRef SharedDecoder::cacheLookup(int targetMS, int& outPtsMs) const {
    // Same selection rule as the decode-forward loop (round to nearest):
    // the served frame is the first one with pts >= target - frameMS/2.
    // frameMS is a rounded average, so with slightly irregular source pts
    // more than one cached frame can sit inside the acceptance window —
    // only trust a hit we can prove is really the FIRST frame at or after
    // the threshold in the stream: its cached predecessor must sit below
    // the threshold and be plausibly consecutive (or the hit is the file's
    // first frame).  Anything else may have an uncached earlier candidate;
    // treat it as a miss so the decode path establishes the true answer.
    const int ideal = idealFramePts(targetMS);
    if (ideal >= 0) {
        // Exact: the index names the one frame that serves this target.
        auto hit = cache.find((int64_t)ideal);
        if (hit == cache.end() || !hit->second.pixelBuffer) return nullptr;
        outPtsMs = ideal;
        CVBufferRetain(hit->second.pixelBuffer);
        return hit->second.pixelBuffer;
    }

    // No index — heuristic fallback with a contiguity proof.
    const int64_t lo = (int64_t)targetMS - frameMS / 2;
    auto it = cache.lower_bound(lo);
    if (it == cache.end()) return nullptr;
    if (it->first >= lo + frameMS) return nullptr;
    if (!it->second.pixelBuffer) return nullptr;
    if (firstFramePos < 0 || it->first != firstFramePos) {
        if (it == cache.begin()) return nullptr;
        auto prev = std::prev(it);
        if (it->first - prev->first > ((int64_t)frameMS * 7) / 4) {
            return nullptr; // gap before the hit: not provably consecutive
        }
    }
    outPtsMs = (int)it->first;
    CVBufferRetain(it->second.pixelBuffer);
    return it->second.pixelBuffer;
}

int64_t SharedDecoder::nearestAnchorDist(const std::vector<int64_t>& sortedAnchors,
                                          int64_t x) {
    if (sortedAnchors.empty()) return INT64_MAX;
    auto it = std::lower_bound(sortedAnchors.begin(), sortedAnchors.end(), x);
    int64_t best = INT64_MAX;
    if (it != sortedAnchors.end()) {
        best = *it - x; // non-negative since *it >= x
    }
    if (it != sortedAnchors.begin()) {
        int64_t d = x - *(it - 1); // non-negative since *(it-1) < x
        if (d < best) best = d;
    }
    return best;
}

void SharedDecoder::cacheInsert(int64_t ptsMs, CVPixelBufferRef pixelBuffer,
                                 const std::vector<int64_t>& sortedAnchors) {
    // Dedupe — same pts replaces existing entry.
    auto existing = cache.find(ptsMs);
    if (existing != cache.end() && existing->second.pixelBuffer) {
        if (existing->second.pixelBuffer != pixelBuffer) {
            CVBufferRelease(existing->second.pixelBuffer);
            CVBufferRetain(pixelBuffer);
            existing->second.pixelBuffer = pixelBuffer;
        }
        return;
    }

    // Generator-mode capacity scales with the number of distinct consumer
    // corridors (positions > 4s apart), bounded by a byte budget — with two
    // rows streaming one 1080p file the fixed 64 sits exactly at the
    // eviction boundary and every evicted miss re-decodes a GOP. Legacy
    // reader decoders keep the fixed gate-proven capacity.
    // Charge the frame we actually cache, not the native dimensions: a
    // decode-scaled file holds much smaller buffers than nativeW*nativeH*4.
    const int64_t frameBytes = std::max<int64_t>(1, (int64_t)CVPixelBufferGetDataSize(pixelBuffer));
    const int byBudget = framesForBudget(sharedCacheBudgetBytes(), frameBytes,
                                         kMinCacheFrames, INT_MAX);
    int capacity = std::min(kCacheCapacity, byBudget);
    if (useGenerator && !sortedAnchors.empty()) {
        int corridors = 1;
        for (size_t i = 1; i < sortedAnchors.size(); ++i) {
            if (sortedAnchors[i] - sortedAnchors[i - 1] > 4000) {
                ++corridors;
            }
        }
        capacity = std::min(std::max(kCacheCapacity, corridors * 48), byBudget);
    }

    if ((int)cache.size() >= capacity) {
        // Pick the eviction victim: the entry whose pts is farthest from
        // every anchor (active consumers' tracked positions + other lanes'
        // curPos + this insert's own pts). With multiple consumers reading
        // the same file at different positions, pure LRU evicts still-
        // needed frames in one consumer's region to make room for read-
        // ahead in another's — even though re-decoding those evicted
        // frames is far more expensive than the few KB we'd keep. Anchor-
        // distance eviction protects the union of "near-active-position"
        // corridors instead.
        //
        // sortedAnchors is sorted+deduped by the caller, so per-entry
        // nearest-anchor lookup is a binary search (O(log A)) instead of
        // scanning all anchors. For PerModel siblings clustered at the
        // same pts, the dedupe collapses N consumers into ~1 anchor.
        auto victim = cache.end();
        int64_t bestMaxMinDist = INT64_MIN;
        for (auto it = cache.begin(); it != cache.end(); ++it) {
            int64_t minDist = std::abs(it->first - ptsMs);
            int64_t da = nearestAnchorDist(sortedAnchors, it->first);
            if (useGenerator) {
                // Frames recently PASSED by an anchor stay hot for trailing
                // sibling clones whose fast-path positions are stale; evicting
                // them forces a GOP re-decode.
                auto ub = std::lower_bound(sortedAnchors.begin(), sortedAnchors.end(), it->first);
                if (ub != sortedAnchors.end() && *ub - it->first <= 1500) {
                    da = 0;
                }
            }
            if (da < minDist) minDist = da;
            if (minDist > bestMaxMinDist) {
                bestMaxMinDist = minDist;
                victim = it;
            }
        }
        if (victim != cache.end()) {
            if (victim->second.pixelBuffer) {
                CVBufferRelease(victim->second.pixelBuffer);
            }
            cache.erase(victim);
        }
    }

    CacheEntry e;
    e.pixelBuffer = (CVPixelBufferRef)CVBufferRetain(pixelBuffer);
    cache.emplace(ptsMs, e);
}

bool SharedDecoder::lookupScaled(int w, int h, int fmt, int alg, int idealPts,
                                 void* dst, size_t dstBytes) {
    std::lock_guard<std::mutex> lk(scaledCacheMutex);
    auto it = scaledCache.find({w, h, fmt, alg, idealPts});
    if (it == scaledCache.end() || it->second.size() != dstBytes) {
        return false;
    }
    memcpy(dst, it->second.data(), dstBytes);
    return true;
}

void SharedDecoder::insertScaled(int w, int h, int fmt, int alg, int idealPts,
                                 const void* src, size_t bytes) {
    if (src == nullptr || bytes == 0) {
        return;
    }
    std::lock_guard<std::mutex> lk(scaledCacheMutex);
    ScaledKey k{w, h, fmt, alg, idealPts};
    if (scaledCache.find(k) != scaledCache.end()) {
        return; // first writer wins (identical bytes by construction)
    }
    const int64_t budget = scaledCacheBudgetBytes();
    while (!scaledCacheOrder.empty() &&
           scaledCacheOrder.size() >= kMinScaledCacheEntries &&
           (budget <= 0 || scaledCacheBytes + (int64_t)bytes > budget)) {
        auto victim = scaledCache.find(scaledCacheOrder.front());
        if (victim != scaledCache.end()) {
            scaledCacheBytes -= (int64_t)victim->second.size();
            scaledCache.erase(victim);
        }
        scaledCacheOrder.pop_front();
    }
    scaledCache[k].assign((const uint8_t*)src, (const uint8_t*)src + bytes);
    scaledCacheOrder.push_back(k);
    scaledCacheBytes += (int64_t)bytes;
}

void SharedDecoder::populateReadAheadFromCache(int64_t afterPtsMs,
                                                std::vector<ReadAheadFrame>& out) const {
    // Hard cap on how far ahead we will reach into the cache. Past this
    // the consumer's small private cache wastes slots on frames it will
    // not request soon — they would just rotate out before being read.
    const int64_t maxPts = afterPtsMs + (int64_t)kReadAheadFrames * frameMS * 2;
    // Stop at the first gap larger than ~2 frames. Past a gap the
    // consumer has to re-enter obtainFrame to fill it anyway, so cached
    // frames beyond the gap don't avoid mutex acquisitions; they would
    // just consume privCache slots.
    const int64_t maxGap = (int64_t)frameMS * 2;

    out.reserve(out.size() + kReadAheadFrames);
    int64_t prevPts = afterPtsMs;
    int n = 0;
    for (auto it = cache.upper_bound(afterPtsMs);
         it != cache.end() && n < kReadAheadFrames;
         ++it) {
        if (it->first > maxPts) break;
        if (it->first - prevPts > maxGap) break;
        if (!it->second.pixelBuffer) continue;
        CVBufferRetain(it->second.pixelBuffer);
        out.push_back({it->first, it->second.pixelBuffer});
        prevPts = it->first;
        ++n;
    }
}

CVPixelBufferRef SharedDecoder::obtainFrame(int timestampMS, int gracetimeMS,
                                             int& outPtsMs, int& outFirstFramePos,
                                             bool& outAtEnd, void* consumer, uint64_t group,
                                             std::vector<ReadAheadFrame>& outReadAhead) {
    outAtEnd = false;
    outPtsMs = 0;
    outReadAhead.clear();

    // Fast path: cache hit under a shared lock. cacheLookup and
    // populateReadAheadFromCache are read-only (lastAccessTick was dead
    // code; removed), so multiple PerModel siblings can run this path
    // concurrently without serializing on the SharedDecoder mutex.
    //
    // consumerPositions is intentionally NOT updated on the fast path —
    // doing so would require an exclusive lock and defeat the
    // concurrency win. The staleness is bounded by the read-ahead window
    // (~kReadAheadFrames frames) and the eviction policy is approximate
    // anyway. The next cache miss refreshes the anchor.
    {
        std::shared_lock<std::shared_mutex> lk(mutex);
        outFirstFramePos = firstFramePos;
        if (!valid || openFailed) {
            outAtEnd = true;
            return nullptr;
        }
        if (timestampMS > lengthMS) {
            outAtEnd = true;
            return nullptr;
        }
        int targetMS = timestampMS;
        if (firstFramePos >= 0 && targetMS < firstFramePos) {
            targetMS = firstFramePos;
        }
        if (CVPixelBufferRef hit = cacheLookup(targetMS, outPtsMs)) {
            populateReadAheadFromCache(outPtsMs, outReadAhead);
            return hit;
        }
    }

    // Generator-mode decoders take the concurrent slow path: canonical
    // origins make decoded bytes independent of access pattern, so decode
    // can run outside the lock.
    if (useGenerator) {
        return obtainFrameGenerator(timestampMS, gracetimeMS, outPtsMs, outFirstFramePos,
                                    outAtEnd, consumer, group, outReadAhead);
    }

    // Legacy reader paths (rawvideo, no-cursor, XL_VIDEO_GENERATOR=0):
    // cache miss requires decode + insert + lane mutation + consumer
    // bookkeeping, all under the unique lock — serializing every consumer of
    // the file behind a miss's decode. Releasing the lock during decode was
    // tried 2026-07-20 and reverted: concurrent AVAssetReaders seek
    // mid-stream with unstable content and wedge MediaToolbox (see
    // plans/render-perf/02). The big lock IS the correctness mechanism here.
    std::unique_lock<std::shared_mutex> lk(mutex);
    outFirstFramePos = firstFramePos;
    if (consumer) {
        // Initial pin — updated below on success to (last pts handed back
        // + frameMS), i.e. the next pts the consumer will request from
        // shared cache. Anchoring eviction on that, rather than on
        // timestampMS, protects the *next* frames the consumer will need
        // from the shared cache; the frames it just received already live
        // in its private cache and won't re-enter obtainFrame.
        consumerPositions[consumer] = timestampMS;
    }

    if (!valid || openFailed) {
        outAtEnd = true;
        return nullptr;
    }
    if (timestampMS > lengthMS) {
        outAtEnd = true;
        return nullptr;
    }

    int targetMS = timestampMS;
    if (firstFramePos >= 0 && targetMS < firstFramePos) {
        targetMS = firstFramePos;
    }

    // Re-check cache: another thread may have inserted the frame between
    // releasing the shared lock and acquiring the unique lock.
    if (CVPixelBufferRef hit = cacheLookup(targetMS, outPtsMs)) {
        outFirstFramePos = firstFramePos;
        populateReadAheadFromCache(outPtsMs, outReadAhead);
        if (consumer) {
            int64_t lastHeld = outReadAhead.empty()
                ? (int64_t)outPtsMs
                : outReadAhead.back().ptsMs;
            consumerPositions[consumer] = lastHeld + frameMS;
        }
        return hit;
    }

    // With a sample-table index, aim the lane at the exact frame that
    // serves the target: a reused forward lane must not already be past
    // it, or the decode-forward loop can only produce a later frame.
    const int idealPts = idealFramePts(targetMS);
    const int decodeTargetMS = (idealPts >= 0) ? idealPts : targetMS;

    int laneOpenAtMS = -1;
    Lane* lane = selectLane(decodeTargetMS, gracetimeMS, laneOpenAtMS);
    if (lane != nullptr && laneOpenAtMS >= 0) {
        if (!lane->openAt(this, laneOpenAtMS)) {
            lane = nullptr;
        }
    }
    if (lane == nullptr) {
        outAtEnd = true;
        if (getenv("XLDBG_VID") != nullptr) {
            fprintf(stderr, "VIDN reason=nolane f=%s t=%d\n", filename.c_str(), targetMS);
        }
        return nullptr;
    }

    // Precompute the static anchor set used by cacheInsert's eviction
    // policy. These don't change across the catch-up + read-ahead inserts
    // within a single obtainFrame: consumerPositions is updated only at
    // the very end, and other lanes' curPos is only advanced by their own
    // obtainFrame calls (which are serialized behind our mutex). The
    // active lane's moving curPos is added implicitly by cacheInsert via
    // the per-insert ptsMs anchor (lane->curPos == pts at each insert).
    //
    // Sort + dedupe so cacheInsert's per-entry nearest-anchor lookup is a
    // binary search. The PerModel render style spawns N siblings at the
    // same timeline position, all of whom register the same anchor pts
    // — dedupe collapses that to one entry, dropping cacheInsert's
    // inner loop from O(N) to O(log N) per cache entry.
    std::vector<int64_t> evAnchors;
    evAnchors.reserve(1 + consumerPositions.size());
    for (auto& l : lanes) {
        if (&l != lane && l.active && !l.demuxAtEnd) {
            evAnchors.push_back(l.curPos);
        }
    }
    for (auto& [_, pos] : consumerPositions) {
        evAnchors.push_back(pos);
    }
    std::sort(evAnchors.begin(), evAnchors.end());
    evAnchors.erase(std::unique(evAnchors.begin(), evAnchors.end()), evAnchors.end());

    // Decode forward until we cross the target frame boundary.
    CVPixelBufferRef result = nullptr;
    int resultPts = -1;

    // When the pts index PROVES a frame exists for this target, a lane/decode
    // failure is a transient MediaToolbox condition (a reader wedged by the
    // create/cancel churn of many consumers), NOT end of stream. Reporting it
    // as outAtEnd makes the Video effect draw a wrong blue/blank frame — and
    // on clone buffers latch AtEnd and recreate readers every frame, feeding
    // the very churn that wedged the reader. Retry on the SAME lane with a
    // fresh reader; only repeated failure falls through to the old behavior.
    const int maxAttempts = (idealPts >= 0) ? 3 : 1;
    int lastPts = -1;
    for (int attempt = 0; attempt < maxAttempts && result == nullptr; ++attempt) {
        if (attempt > 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(10 * attempt));
            lane->close();
            if (!lane->openAt(this, retryOpenMS(decodeTargetMS))) {
                continue;
            }
            outAtEnd = false;
            spdlog::warn("AVFoundationVideoBridge: transient decode failure at {}ms in {}; retry {}",
                         targetMS, filename, attempt);
        }

        // Bound the inner loop so a pathological file can't wedge the
        // decoder. The lane only advances by one source frame per decode;
        // 100k frames is well past any sane forward-decode distance.
        int safety = 100000;
        while (safety-- > 0) {
            int pts = 0;
            CVPixelBufferRef pb = lane->decodeNext(this, pts);
            if (!pb) {
                if (lane->demuxAtEnd) {
                    outAtEnd = true;
                }
                if (getenv("XLDBG_VID") != nullptr) {
                    fprintf(stderr, "VIDN reason=decode f=%s t=%d demux=%d lanePos=%d\n",
                            filename.c_str(), targetMS, lane->demuxAtEnd ? 1 : 0, (int)lane->curPos);
                }
                break;
            }
            lane->curPos = pts;
            lastPts = pts;
            if (firstFramePos < 0) {
                firstFramePos = pts;
            }
            cacheInsert(pts, pb, evAnchors);
            if ((idealPts >= 0) ? (pts >= idealPts) : (pts + (frameMS / 2) >= targetMS)) {
                // The lane has crossed the target and inserted every frame it
                // passed, so the pure-rule frame for this target is now in the
                // cache.  Serve THAT rather than whatever frame the lane happened
                // to stop on — the stop frame depends on where the shared lane
                // already was, which varies with cross-consumer history and made
                // the served frame differ run to run.
                int cachePts = 0;
                CVPixelBufferRef cached = cacheLookup(targetMS, cachePts);
                if (cached && cachePts != pts) {
                    CVBufferRelease(pb);
                    result = cached; // cacheLookup retained for us
                    resultPts = cachePts;
                } else {
                    if (cached) {
                        CVBufferRelease(cached);
                    }
                    result = pb; // hand off the retain to caller
                    resultPts = pts;
                }
                break;
            }
            CVBufferRelease(pb);
        }
    }

    if (!result && outAtEnd) {
        result = serveLastDecoded(targetMS, idealPts, lastPts, resultPts);
        if (!result && !onlyLastFrameLost(idealPts, lastPts) && !rejectedByVideoToolbox && !lastFrameSought.exchange(true)) {
            int foundPts = -1;
            if (CVPixelBufferRef found = findLastFrame(lane, targetMS, foundPts)) {
                result = serveFoundLastFrame(targetMS, foundPts, found, evAnchors, resultPts);
            }
        }
        outAtEnd = result == nullptr;
    }
    if (!result) {
        outFirstFramePos = firstFramePos;
        return nullptr;
    }

    // Read ahead so the next forward requests become cache hits. We also
    // hand each read-ahead frame back to the caller (retained) so it can
    // populate its own private lock-free cache; this is the primary
    // mechanism for keeping the SharedDecoder mutex from serializing
    // multiple consumers stepping through the same file.
    outReadAhead.reserve(kReadAheadFrames);
    for (int i = 0; i < kReadAheadFrames; ++i) {
        int aheadPts = 0;
        CVPixelBufferRef aheadPb = lane->decodeNext(this, aheadPts);
        if (!aheadPb) break;
        lane->curPos = aheadPts;
        // cacheInsert adds its own retain; the caller takes ownership of
        // the +1 retain `decodeNext` gave us.
        cacheInsert(aheadPts, aheadPb, evAnchors);
        outReadAhead.push_back({aheadPts, aheadPb});
    }

    if (consumer) {
        int64_t lastHeld = outReadAhead.empty()
            ? (int64_t)resultPts
            : outReadAhead.back().ptsMs;
        consumerPositions[consumer] = lastHeld + frameMS;
    }

    outPtsMs = resultPts;
    outFirstFramePos = firstFramePos;
    return result;
}

CVPixelBufferRef SharedDecoder::obtainFrameGenerator(int timestampMS, int gracetimeMS,
                                                     int& outPtsMs, int& outFirstFramePos,
                                                     bool& outAtEnd, void* consumer, uint64_t group,
                                                     std::vector<ReadAheadFrame>& outReadAhead) {
    std::unique_lock<std::shared_mutex> lk(mutex);
    outFirstFramePos = firstFramePos;
    if (consumer) {
        consumerPositions[consumer] = timestampMS;
    }

    Lane* lane = nullptr;
    int targetMS = timestampMS;
    int idealPts = -2;
    int decodeTargetMS = timestampMS;
    int laneOpenAtMS = -1;
    int waits = 0;
    for (;;) {
        if (!valid || openFailed) {
            outAtEnd = true;
            return nullptr;
        }
        if (timestampMS > lengthMS) {
            outAtEnd = true;
            return nullptr;
        }
        targetMS = timestampMS;
        if (firstFramePos >= 0 && targetMS < firstFramePos) {
            targetMS = firstFramePos;
        }

        // Re-check the cache every pass: another chain's decode (or its
        // read-ahead) may have landed our frame while we waited.
        if (CVPixelBufferRef hit = cacheLookup(targetMS, outPtsMs)) {
            outFirstFramePos = firstFramePos;
            populateReadAheadFromCache(outPtsMs, outReadAhead);
            if (consumer) {
                int64_t lastHeld = outReadAhead.empty()
                    ? (int64_t)outPtsMs
                    : outReadAhead.back().ptsMs;
                consumerPositions[consumer] = lastHeld + frameMS;
            }
            return hit;
        }

        idealPts = idealFramePts(targetMS);
        decodeTargetMS = (idealPts >= 0) ? idealPts : targetMS;

        // Corridor-owned chain resolution. A corridor (group) may hold up to
        // TWO chains: one is the steady forward producer, the second lets a
        // request beyond the producer's span leapfrog (decode pipelining).
        // Chains of OTHER live corridors are never stolen unless no
        // free/unowned lane exists (more corridors than lanes) — every steal
        // that repositions re-decodes a GOP prefix, which was the dominant
        // parallel cost.
        int groupLaneCount = 0;
        Lane* groupFree = nullptr;
        bool groupCover = false;
        if (group != 0) {
            for (auto& l : lanes) {
                if (l.ownerGroup != group) {
                    continue;
                }
                ++groupLaneCount;
                if (l.busy) {
                    if (decodeTargetMS >= l.busyFromMS && decodeTargetMS <= l.busyToMS + 1500) {
                        groupCover = true;
                    }
                } else if (groupFree == nullptr ||
                           (l.curPos < decodeTargetMS &&
                            (groupFree->curPos >= decodeTargetMS || l.curPos > groupFree->curPos))) {
                    groupFree = &l; // prefer the closest strictly-behind chain
                }
            }
        }
        bool covered = groupCover;
        if (!covered && waits < 100) {
            for (auto& l : lanes) {
                // Cross-corridor span check: a near-future requester waits for
                // the producing owner rather than duplicating its GOP work.
                if (l.busy && decodeTargetMS >= l.busyFromMS &&
                    decodeTargetMS <= l.busyToMS + 1500) {
                    covered = true;
                    break;
                }
            }
        }
        if (!covered) {
            if (groupFree != nullptr) {
                // Reuse one of our corridor's chains; reposition it only when
                // unusable (ahead of the target, dead, or far behind —
                // decoding forward a small gap beats a GOP restart).
                lane = groupFree;
                const bool reusable = lane->active && !lane->demuxAtEnd &&
                                      lane->curPos < decodeTargetMS &&
                                      decodeTargetMS - lane->curPos <= 4000;
                laneOpenAtMS = reusable ? -1 : std::max(0, decodeTargetMS - frameMS);
                lane->lastUsedTick = ++laneTick;
            } else if (group != 0 && groupLaneCount >= 2) {
                // Both of our chains are busy elsewhere; wait for a release
                // rather than hogging a third lane.
                covered = true;
            } else if (group != 0) {
                // Claim an additional chain for this corridor: prefer an
                // inactive or unowned lane so live corridors keep theirs.
                for (auto& l : lanes) {
                    if (!l.busy && (!l.active || l.ownerGroup == 0)) {
                        lane = &l;
                        break;
                    }
                }
                if (lane != nullptr) {
                    const bool reusable = lane->active && !lane->demuxAtEnd &&
                                          lane->curPos < decodeTargetMS &&
                                          decodeTargetMS - lane->curPos <= kForwardSkipMS + gracetimeMS;
                    laneOpenAtMS = reusable ? -1 : std::max(0, decodeTargetMS - frameMS);
                    lane->lastUsedTick = ++laneTick;
                } else {
                    lane = selectLane(decodeTargetMS, gracetimeMS, laneOpenAtMS);
                }
            } else {
                lane = selectLane(decodeTargetMS, gracetimeMS, laneOpenAtMS);
            }
            if (lane != nullptr) {
                lane->ownerGroup = group;
                lane->busy = true;
                lane->busyFromMS = (laneOpenAtMS >= 0) ? laneOpenAtMS
                                                       : std::min(lane->curPos, decodeTargetMS);
                lane->busyToMS = decodeTargetMS + kReadAheadFrames * frameMS;
                break;
            }
            bool anyBusy = false;
            for (auto& l : lanes) {
                anyBusy |= l.busy;
            }
            if (!anyBusy) {
                outAtEnd = true;
                if (getenv("XLDBG_VID") != nullptr) {
                    fprintf(stderr, "VIDN reason=nolane f=%s t=%d\n", filename.c_str(), targetMS);
                }
                return nullptr;
            }
        }
        ++waits;
        if (waits > 1500) {
            // Deliberately NOT outAtEnd: this is a transient resource stall,
            // not the end of the stream, and AtEnd is sticky and load-bearing
            // — the Loop duration treatments consult it to decide when to wrap.
            // Reporting end-of-stream here made a chain that merely took too
            // long restart a looping effect early, so every later frame of it
            // differed, and whether any given consumer stalled came down to
            // thread scheduling. The caller gets no frame for this request and
            // keeps its position instead.
            spdlog::error("AVFoundationVideoBridge: timed out waiting for a decode chain at {}ms in {}",
                          targetMS, filename);
            return nullptr;
        }
        cacheCv.wait_for(lk, std::chrono::milliseconds(20));
    }

    // Anchor set for cacheInsert eviction, captured at claim time (see the
    // legacy path's comment; approximate is fine).
    std::vector<int64_t> evAnchors;
    evAnchors.reserve(1 + consumerPositions.size());
    for (auto& l : lanes) {
        if (&l != lane && !l.busy && l.active && !l.demuxAtEnd) {
            evAnchors.push_back(l.curPos);
        }
    }
    for (auto& [_, pos] : consumerPositions) {
        evAnchors.push_back(pos);
    }
    std::sort(evAnchors.begin(), evAnchors.end());
    evAnchors.erase(std::unique(evAnchors.begin(), evAnchors.end()), evAnchors.end());

    // ---- Decode phase: mutex RELEASED; we own `lane` via busy. ----
    lk.unlock();

    if (laneOpenAtMS >= 0) {
        // Deferred (re)open from selectLane — chain repositioning decodes a
        // GOP prefix, far too long to hold the lock through. On failure fall
        // through: decodeNext on a closed chain returns null and the retry
        // below reopens.
        (void)lane->openAt(this, laneOpenAtMS);
    }

    CVPixelBufferRef result = nullptr;
    int resultPts = -1;
    bool sawDemuxEnd = false;
    int lastPts = -1;

    const int maxAttempts = 3;
    for (int attempt = 0; attempt < maxAttempts && result == nullptr; ++attempt) {
        if (attempt > 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(10 * attempt));
            lane->close();
            if (!lane->openAt(this, retryOpenMS(decodeTargetMS))) {
                continue;
            }
            sawDemuxEnd = false;
            spdlog::warn("AVFoundationVideoBridge: generator chain retry at {}ms in {}; attempt {}",
                         targetMS, filename, attempt);
        }

        int safety = 100000;
        while (safety-- > 0) {
            int pts = 0;
            CVPixelBufferRef pb = lane->decodeNext(this, pts);
            if (!pb) {
                if (lane->demuxAtEnd) {
                    sawDemuxEnd = true;
                }
                if (getenv("XLDBG_VID") != nullptr) {
                    fprintf(stderr, "VIDN reason=decode f=%s t=%d demux=%d lanePos=%d\n",
                            filename.c_str(), targetMS, lane->demuxAtEnd ? 1 : 0, (int)lane->curPos);
                }
                break;
            }
            const bool crossed = (idealPts >= 0) ? (pts >= idealPts)
                                                 : (pts + (frameMS / 2) >= targetMS);
            {
                std::unique_lock<std::shared_mutex> ilk(mutex);
                lane->curPos = pts;
                lastPts = pts;
                if (firstFramePos < 0) {
                    firstFramePos = pts;
                }
                cacheInsert(pts, pb, evAnchors);
                cacheCv.notify_all();
                if (crossed) {
                    // Serve the pure-rule frame from the cache (see the
                    // legacy path's comment).
                    int cachePts = 0;
                    CVPixelBufferRef cached = cacheLookup(targetMS, cachePts);
                    if (cached && cachePts != pts) {
                        CVBufferRelease(pb);
                        result = cached;
                        resultPts = cachePts;
                    } else {
                        if (cached) {
                            CVBufferRelease(cached);
                        }
                        result = pb;
                        resultPts = pts;
                    }
                    if (idealPts >= 0 && resultPts != idealPts && getenv("XLDBG_VID") != nullptr) {
                        fprintf(stderr,
                                "VIDG nonideal f=%s t=%d ideal=%d served=%d openAt=%d laneFrom=%d nextIdx=%zu\n",
                                filename.c_str(), targetMS, idealPts, resultPts,
                                laneOpenAtMS, lane->busyFromMS, lane->nextPtsIdx);
                    }
                }
            }
            if (crossed) {
                break;
            }
            CVBufferRelease(pb);
        }
    }

    if (result != nullptr) {
        outReadAhead.reserve(kReadAheadFrames);
        for (int i = 0; i < kReadAheadFrames; ++i) {
            int aheadPts = 0;
            CVPixelBufferRef aheadPb = lane->decodeNext(this, aheadPts);
            if (!aheadPb) break;
            std::unique_lock<std::shared_mutex> ilk(mutex);
            lane->curPos = aheadPts;
            cacheInsert(aheadPts, aheadPb, evAnchors);
            cacheCv.notify_all();
            outReadAhead.push_back({aheadPts, aheadPb});
        }
    }

    CVPixelBufferRef found = nullptr;
    int foundPts = -1;
    if (result == nullptr && sawDemuxEnd && !onlyLastFrameLost(idealPts, lastPts) && !rejectedByVideoToolbox && !lastFrameSought.exchange(true)) {
        found = findLastFrame(lane, targetMS, foundPts);
    }

    // ---- Epilogue: release the chain, publish bookkeeping. ----
    lk.lock();
    lane->busy = false;
    if (result == nullptr && sawDemuxEnd) {
        result = found != nullptr ? serveFoundLastFrame(targetMS, foundPts, found, evAnchors, resultPts)
                                  : serveLastDecoded(targetMS, idealPts, lastPts, resultPts);
        outAtEnd = result == nullptr;
    }
    if (result != nullptr && consumer) {
        int64_t lastHeld = outReadAhead.empty()
            ? (int64_t)resultPts
            : outReadAhead.back().ptsMs;
        consumerPositions[consumer] = lastHeld + frameMS;
    }
    outPtsMs = resultPts;
    outFirstFramePos = firstFramePos;
    cacheCv.notify_all();
    return result;
}

// ---- AVPlayerDecoder implementation -----------------------------------

bool AVPlayerDecoder::open(const std::string& fname) {
    filename = fname;

    @autoreleasepool {
        NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:fname.c_str()]];
        asset = [AVURLAsset URLAssetWithURL:url options:nil];
        if (!asset) {
            spdlog::error("AVPlayerDecoder: Failed to create AVAsset for {}", fname);
            return false;
        }

        // Wait synchronously for the AVAsset to load its tracks/duration.
        // The completion handler runs on a private dispatch queue, so the
        // semaphore wait is safe from the main thread (no deadlock).
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [asset loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration", @"playable"]
                             completionHandler:^{
            dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

        NSError* err = nil;
        if ([asset statusOfValueForKey:@"tracks" error:&err] != AVKeyValueStatusLoaded) {
            spdlog::error("AVPlayerDecoder: failed to load tracks for {}: {}", fname,
                          err ? [[err localizedDescription] UTF8String] : "unknown");
            return false;
        }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSArray<AVAssetTrack*>* tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
#pragma clang diagnostic pop
        if (tracks.count == 0) {
            spdlog::error("AVPlayerDecoder: No video tracks in {}", fname);
            return false;
        }
        AVAssetTrack* track = tracks[0];

        // Coded size, honouring only the transform's 90-degree swap — see the
        // same derivation in SharedDecoder::open for why the transform's scale
        // must not reach the buffer dimensions.
        CGSize naturalSize = track.naturalSize;
        CGAffineTransform transform = track.preferredTransform;
        const int codedW = (int)fabs(naturalSize.width);
        const int codedH = (int)fabs(naturalSize.height);
        const bool swapsAxes = fabs(transform.b) > fabs(transform.a);
        nativeWidth = swapsAxes ? codedH : codedW;
        nativeHeight = swapsAxes ? codedW : codedH;
        if (nativeWidth == 0 || nativeHeight == 0) {
            spdlog::error("AVPlayerDecoder: Invalid video dimensions for {}", fname);
            return false;
        }

        for (AVAssetTrackSegment* seg in track.segments) {
            if (!seg.empty) {
                if (CMTIME_IS_NUMERIC(seg.timeMapping.target.start)) {
                    videoStart = seg.timeMapping.target.start;
                }
                break;
            }
        }

        lengthMS = CMTimeGetSeconds(asset.duration) * 1000.0;
        nominalFrameRate = track.nominalFrameRate;
        if (nominalFrameRate > 0) {
            frames = (long)((lengthMS / 1000.0) * nominalFrameRate);
            frameMS = (int)(1000.0 / nominalFrameRate);
        } else {
            CMTime minFrameDuration = track.minFrameDuration;
            if (CMTIME_IS_VALID(minFrameDuration) && CMTimeGetSeconds(minFrameDuration) > 0) {
                double fps = 1.0 / CMTimeGetSeconds(minFrameDuration);
                frames = (long)((lengthMS / 1000.0) * fps);
                frameMS = (int)(CMTimeGetSeconds(minFrameDuration) * 1000.0);
            } else {
                frames = (long)(lengthMS / 50.0);
                frameMS = 50;
            }
        }
        if (lengthMS <= 0 || frames <= 0) {
            spdlog::warn("AVPlayerDecoder: Could not determine video length for {}", fname);
            return false;
        }

        // Stand up the player + output. We deliberately do NOT block here
        // waiting for AVPlayerItemStatusReadyToPlay: that status transition
        // is delivered via KVO on the main queue, and this open() is most
        // often called from the main thread (the SequenceVideoPanel use
        // case). Blocking the main thread on a KVO change posted to the
        // main queue would deadlock. Instead the first few obtainFrame()
        // calls may return our cached-frame fallback (nil initially) until
        // the player drains its setup; the panel's timer-driven UpdateVideo
        // will retry on the next tick.
        playerItem = [AVPlayerItem playerItemWithAsset:asset];
        videoOutput = [[AVPlayerItemVideoOutput alloc]
            initWithPixelBufferAttributes:@{
                (NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            }];
        // No AVPlayerLayer is hooked up; tell AVPlayer not to spin its
        // own rendering pipeline (which we'd never consume).
        videoOutput.suppressesPlayerRendering = YES;
        [playerItem addOutput:videoOutput];

        player = [AVPlayer playerWithPlayerItem:playerItem];
        player.automaticallyWaitsToMinimizeStalling = NO;
        player.rate = 0.0; // we drive frame production via explicit seeks

        valid = true;

        spdlog::info("AVPlayerDecoder: Loaded {}", fname);
        spdlog::info("      Length MS: {}", lengthMS);
        spdlog::info("      Source size: {}x{}", nativeWidth, nativeHeight);
        spdlog::info("      Frames: {} @ {}fps", frames, nominalFrameRate);
        spdlog::info("      Frame ms: {}", frameMS);
    }
    return true;
}

CVPixelBufferRef AVPlayerDecoder::obtainFrame(int timestampMS, int /*gracetimeMS*/,
                                               int& outPtsMs, int& outFirstFramePos,
                                               bool& outAtEnd, void* /*consumer*/, uint64_t /*group*/,
                                               std::vector<ReadAheadFrame>& outReadAhead) {
    outAtEnd = false;
    outFirstFramePos = 0;
    outPtsMs = 0;
    outReadAhead.clear();

    if (!valid || !player) {
        outAtEnd = true;
        return nullptr;
    }
    if (timestampMS > lengthMS) {
        outAtEnd = true;
        return nullptr;
    }

    CMTime target = CMTimeMaximum(CMTimeMakeWithSeconds(timestampMS / 1000.0, 600), videoStart);

    // Async seek, no completion handler — non-blocking, no main-queue
    // deadlock risk. AVPlayer coalesces back-to-back seeks; the latest
    // wins, so it's fine for the panel to issue them per UI tick.
    if (lastSeekMS != timestampMS) {
        [player seekToTime:target
            toleranceBefore:kCMTimeZero
             toleranceAfter:kCMTimeZero];
        lastSeekMS = timestampMS;
    }

    // Try to pull the freshly-decoded frame at the target time. The output
    // may return nil if the seek hasn't yet produced a frame for that pts
    // (item not yet Ready, or seek still in flight).
    CVPixelBufferRef pb = [videoOutput copyPixelBufferForItemTime:target itemTimeForDisplay:nil];

    if (pb) {
        // Stash as fallback for the next call's seek-in-flight window.
        if (cachedFrame) CVBufferRelease(cachedFrame);
        cachedFrame = (CVPixelBufferRef)CVBufferRetain(pb);
        cachedFrameMS = timestampMS;
        outPtsMs = timestampMS;
        return pb;
    }

    // No fresh frame yet — fall back to the most recent good one. The
    // preview shows a slightly-stale frame for one tick, then catches
    // up on the next call.
    if (cachedFrame) {
        outPtsMs = cachedFrameMS;
        return (CVPixelBufferRef)CVBufferRetain(cachedFrame);
    }

    return nullptr;
}

} // anonymous namespace inside AppleAVFoundationVideoBridge

// Per-client handle. Each VideoReader instance in src-core/ maps to one
// of these. Holds the per-client scale target (output width/height,
// alpha/bgr selection, scaling algorithm) plus a double-buffered output
// (current + previous frame, ready-to-consume in the requested pixel
// format) so adjacent same-frame requests don't re-scale. The actual
// source decode is delegated to a SharedDecoder shared across all
// handles for the same file.
struct VideoReaderHandle {
    std::shared_ptr<IDecoder> decoder;

    std::string filename;
    uint64_t streamGroup = 0; // corridor identity (SetStreamGroup)
    bool wantAlpha = false;
    bool bgr = false;
    bool wantsHWType = false;
    bool atEnd = false;
    bool failed = false;
    ScaleAlgorithm scaleAlgorithm = ScaleAlgorithm::Default;
    PixelFormat outputFormat = PixelFormat::RGB24;

    int width = 0;       // output width
    int height = 0;      // output height
    int nativeWidth = 0;
    int nativeHeight = 0;
    double lengthMS = 0;
    long frames = 0;
    int frameMS = 50;

    // The pts of the frame currently in `currentBuffer()`. -1000 means
    // "no decoded frame yet" so the first GetNextFrame always falls
    // through to the SharedDecoder.
    int curPos = -1000;
    int prevPos = -1000;
    int firstFramePos = -1;

    // Per-client double-buffered output frames in the requested pixel
    // format. Adjacent same-frame requests return without consulting
    // SharedDecoder at all.
    uint8_t* frameBuffer1 = nullptr;
    uint8_t* frameBuffer2 = nullptr;
    int frameBufferSize = 0;

    FrameView frameView1;
    FrameView frameView2;
    bool frame1IsCurrent = true;

    // Per-client scaler. The cached native-resolution frame goes
    // through this (or memcpy if no scaling needed) into scaledPixelBuffer,
    // then gets format-converted into the current frame buffer.
    VTPixelTransferSessionRef transferSession = nullptr;
    CIContext* ciContext = nil;
    CVPixelBufferRef scaledPixelBuffer = nullptr;

    // Reusable intermediate buffer for the 2-pass BGRA → RGB24/BGR24
    // permute-then-pack conversion in copyPixelBufferToFrame. Sized to
    // width*height*4; grown on demand and reused across frames so we
    // don't malloc/free a multi-MB buffer per decoded frame.
    uint8_t* rgbTmpBuf = nullptr;
    size_t rgbTmpCapacity = 0;

    // Per-client private look-ahead cache. Each obtainFrame call returns
    // the requested frame *and* up to kPerHandleReadAhead extra read-ahead
    // frames (decoded as a side effect on the shared lane). The extras
    // are deposited here so subsequent GetNextFrame calls for forward
    // timestamps hit the private cache without taking the SharedDecoder
    // mutex. This is the primary contention-reduction lever for the
    // multi-reader-per-file render scenario: when N consumers diverge in
    // playback speed, each one's near-future frames live in its own
    // cache and can't be evicted by the others.
    static constexpr int kPerHandleCacheSize = 16;
    struct PrivateCacheEntry {
        int64_t ptsMs = -1;
        CVPixelBufferRef pixelBuffer = nullptr; // retained
    };
    std::array<PrivateCacheEntry, kPerHandleCacheSize> privCache{};
    int privCacheNextSlot = 0; // round-robin replacement
    // Index of the last private-cache slot that satisfied a lookup. The
    // next GetNextFrame request usually hits the adjacent forward frame
    // — checking the previous-hit slot first turns the 16-entry linear
    // scan into a single compare in the steady-state forward case.
    // -1 means "no recent hit; scan from scratch."
    int privCacheLastHitIdx = -1;
    // Slots the byte budget allows for this file's frame size. Slots at or
    // above this are kept empty, so every lookup and the round-robin stash
    // stay inside it.
    int privCacheSlots = kPerHandleCacheSize;

    void setPrivCacheSlots(int n) {
        n = std::clamp(n, kReadAheadFrames, (int)kPerHandleCacheSize);
        if (n == privCacheSlots) {
            return;
        }
        for (int i = n; i < privCacheSlots; ++i) {
            if (privCache[i].pixelBuffer) {
                CVBufferRelease(privCache[i].pixelBuffer);
                privCache[i].pixelBuffer = nullptr;
            }
            privCache[i].ptsMs = -1;
        }
        privCacheSlots = n;
        if (privCacheNextSlot >= n) {
            privCacheNextSlot = 0;
        }
        if (privCacheLastHitIdx >= n) {
            privCacheLastHitIdx = -1;
        }
    }

    FrameView& currentFrame() { return frame1IsCurrent ? frameView1 : frameView2; }
    FrameView& prevFrame() { return frame1IsCurrent ? frameView2 : frameView1; }
    uint8_t* currentBuffer() { return frame1IsCurrent ? frameBuffer1 : frameBuffer2; }
    void swapFrames() { frame1IsCurrent = !frame1IsCurrent; }

    ~VideoReaderHandle() {
        // Forget this handle's tracked position before the shared_ptr
        // drops — otherwise an evict-anchor entry persists for a dead
        // consumer and skews future eviction decisions until the
        // SharedDecoder itself goes away.
        if (decoder) decoder->forgetConsumer(this);

        for (auto& e : privCache) {
            if (e.pixelBuffer) CVBufferRelease(e.pixelBuffer);
        }

        if (transferSession) {
            VTPixelTransferSessionInvalidate(transferSession);
            CFRelease(transferSession);
            transferSession = nullptr;
        }
        if (scaledPixelBuffer) {
            CVPixelBufferRelease(scaledPixelBuffer);
            scaledPixelBuffer = nullptr;
        }
        if (frameBuffer1) { free(frameBuffer1); frameBuffer1 = nullptr; }
        if (frameBuffer2) { free(frameBuffer2); frameBuffer2 = nullptr; }
        if (rgbTmpBuf) { free(rgbTmpBuf); rgbTmpBuf = nullptr; rgbTmpCapacity = 0; }
        ciContext = nil;
        // shared_ptr decrements the SharedDecoder refcount; last
        // release tears down the file's lanes and frame cache.
    }

    bool ensureTransferSession() {
        if (transferSession) return true;
        OSStatus status = VTPixelTransferSessionCreate(kCFAllocatorDefault, &transferSession);
        if (status != noErr) {
            spdlog::error("AVFoundationVideoBridge: VTPixelTransferSessionCreate failed: {}", (int)status);
            return false;
        }
        return true;
    }

    uint8_t* ensureRgbTmpBuf(size_t bytes) {
        if (rgbTmpCapacity < bytes) {
            free(rgbTmpBuf);
            rgbTmpBuf = (uint8_t*)malloc(bytes);
            rgbTmpCapacity = rgbTmpBuf ? bytes : 0;
        }
        return rgbTmpBuf;
    }

    bool ensureScaledPixelBuffer() {
        if (scaledPixelBuffer) {
            size_t w = CVPixelBufferGetWidth(scaledPixelBuffer);
            size_t h = CVPixelBufferGetHeight(scaledPixelBuffer);
            if ((int)w == width && (int)h == height) return true;
            CVPixelBufferRelease(scaledPixelBuffer);
            scaledPixelBuffer = nullptr;
        }

        NSDictionary* attrs = @{
            (NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        CVReturn ret = CVPixelBufferCreate(kCFAllocatorDefault,
                                           width, height,
                                           kCVPixelFormatType_32BGRA,
                                           (__bridge CFDictionaryRef)attrs,
                                           &scaledPixelBuffer);
        if (ret != kCVReturnSuccess) {
            // IOSurface-backed allocation can fail transiently (-6662) when
            // the process-wide surface namespace is under pressure. The
            // default scale path reads this buffer on the CPU, so a plain
            // buffer is fully functional — silently emitting an UNSCALED
            // frame (the caller's fallback) would change rendered bytes.
            ret = CVPixelBufferCreate(kCFAllocatorDefault,
                                      width, height,
                                      kCVPixelFormatType_32BGRA,
                                      nullptr, &scaledPixelBuffer);
        }
        if (ret != kCVReturnSuccess) {
            spdlog::error("AVFoundationVideoBridge: CVPixelBufferCreate failed: {}", (int)ret);
            scaledPixelBuffer = nullptr;
            return false;
        }
        return true;
    }

    // BGRA → target format conversion. Snaps uniformly-near-black pixels
    // (all three RGB channels <= 4) to exact (0,0,0) in the same pass.
    //
    // The snap is necessary because H.264 compression artifacts in dark
    // source regions show up as pixels like (2,0,2) — sum = 4, just one
    // over a typical TransparentBlack threshold of 3. FFmpeg's swscale
    // bicubic happens to clip those during scaling (bicubic overshoot
    // clamped to 0) but vImage's Lanczos preserves them. Without the
    // snap, those pixels render as faint visible blotches in areas the
    // user expects to be cleanly transparent — and create reveal halos
    // in "1 reveals 2" / "2 reveals 1" composite modes. We only snap
    // when *all three* channels are <= 4, which leaves intentionally-
    // dark single-channel content (e.g. RGB(0,0,10) dark blue) alone.
    //
    // NEON path: single fused pass — vld4q_u8 deinterleaves BGRA into
    // four channel registers, we apply the snap mask and (optionally)
    // swap R↔B in-register, then vst4q_u8 / vst3q_u8 writes the target
    // layout. This replaces the previous vImagePermute + vImageConvert
    // + separate snap (3 passes for the no-alpha case, 2 for alpha)
    // with one read + one write through memory.
    void copyPixelBufferToFrame(CVPixelBufferRef pixelBuffer) {
        CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

        uint8_t* src = (uint8_t*)CVPixelBufferGetBaseAddress(pixelBuffer);
        size_t srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer);
        size_t srcWidth = CVPixelBufferGetWidth(pixelBuffer);
        size_t srcHeight = CVPixelBufferGetHeight(pixelBuffer);

        uint8_t* dst = currentBuffer();
        int channels = wantAlpha ? 4 : 3;
        int dstStride = width * channels;

        int copyWidth = std::min((int)srcWidth, width);
        int copyHeight = std::min((int)srcHeight, height);

#if XL_HAS_NEON
        const uint8x16_t threshold = vdupq_n_u8(4);
        if (wantAlpha) {
            if (bgr) {
                // BGRA → BGRA + snap. Source layout matches destination,
                // so channel registers go back out in the same slots.
                for (int y = 0; y < copyHeight; y++) {
                    const uint8_t* srcRow = src + y * srcStride;
                    uint8_t* dstRow = dst + y * dstStride;
                    int x = 0;
                    for (; x + 16 <= copyWidth; x += 16) {
                        uint8x16x4_t p = vld4q_u8(srcRow + x * 4);
                        uint8x16_t mx = vmaxq_u8(vmaxq_u8(p.val[0], p.val[1]), p.val[2]);
                        uint8x16_t snap = vcleq_u8(mx, threshold);
                        p.val[0] = vbicq_u8(p.val[0], snap);
                        p.val[1] = vbicq_u8(p.val[1], snap);
                        p.val[2] = vbicq_u8(p.val[2], snap);
                        vst4q_u8(dstRow + x * 4, p);
                    }
                    for (; x < copyWidth; x++) {
                        const uint8_t* sp = srcRow + x * 4;
                        uint8_t* dp = dstRow + x * 4;
                        uint8_t b = sp[0], g = sp[1], r = sp[2];
                        if (b <= 4 && g <= 4 && r <= 4) b = g = r = 0;
                        dp[0] = b; dp[1] = g; dp[2] = r; dp[3] = sp[3];
                    }
                }
            } else {
                // BGRA → RGBA + snap. Swap channel registers 0 and 2.
                for (int y = 0; y < copyHeight; y++) {
                    const uint8_t* srcRow = src + y * srcStride;
                    uint8_t* dstRow = dst + y * dstStride;
                    int x = 0;
                    for (; x + 16 <= copyWidth; x += 16) {
                        uint8x16x4_t p = vld4q_u8(srcRow + x * 4);
                        uint8x16_t mx = vmaxq_u8(vmaxq_u8(p.val[0], p.val[1]), p.val[2]);
                        uint8x16_t snap = vcleq_u8(mx, threshold);
                        uint8x16x4_t out;
                        out.val[0] = vbicq_u8(p.val[2], snap); // R
                        out.val[1] = vbicq_u8(p.val[1], snap); // G
                        out.val[2] = vbicq_u8(p.val[0], snap); // B
                        out.val[3] = p.val[3];                  // A untouched
                        vst4q_u8(dstRow + x * 4, out);
                    }
                    for (; x < copyWidth; x++) {
                        const uint8_t* sp = srcRow + x * 4;
                        uint8_t* dp = dstRow + x * 4;
                        uint8_t b = sp[0], g = sp[1], r = sp[2];
                        if (b <= 4 && g <= 4 && r <= 4) b = g = r = 0;
                        dp[0] = r; dp[1] = g; dp[2] = b; dp[3] = sp[3];
                    }
                }
            }
        } else {
            if (bgr) {
                // BGRA → BGR24 + snap. vst3q_u8 drops alpha.
                for (int y = 0; y < copyHeight; y++) {
                    const uint8_t* srcRow = src + y * srcStride;
                    uint8_t* dstRow = dst + y * dstStride;
                    int x = 0;
                    for (; x + 16 <= copyWidth; x += 16) {
                        uint8x16x4_t p = vld4q_u8(srcRow + x * 4);
                        uint8x16_t mx = vmaxq_u8(vmaxq_u8(p.val[0], p.val[1]), p.val[2]);
                        uint8x16_t snap = vcleq_u8(mx, threshold);
                        uint8x16x3_t out;
                        out.val[0] = vbicq_u8(p.val[0], snap); // B
                        out.val[1] = vbicq_u8(p.val[1], snap); // G
                        out.val[2] = vbicq_u8(p.val[2], snap); // R
                        vst3q_u8(dstRow + x * 3, out);
                    }
                    for (; x < copyWidth; x++) {
                        const uint8_t* sp = srcRow + x * 4;
                        uint8_t* dp = dstRow + x * 3;
                        uint8_t b = sp[0], g = sp[1], r = sp[2];
                        if (b <= 4 && g <= 4 && r <= 4) b = g = r = 0;
                        dp[0] = b; dp[1] = g; dp[2] = r;
                    }
                }
            } else {
                // BGRA → RGB24 + snap. Swap channel registers 0 and 2.
                for (int y = 0; y < copyHeight; y++) {
                    const uint8_t* srcRow = src + y * srcStride;
                    uint8_t* dstRow = dst + y * dstStride;
                    int x = 0;
                    for (; x + 16 <= copyWidth; x += 16) {
                        uint8x16x4_t p = vld4q_u8(srcRow + x * 4);
                        uint8x16_t mx = vmaxq_u8(vmaxq_u8(p.val[0], p.val[1]), p.val[2]);
                        uint8x16_t snap = vcleq_u8(mx, threshold);
                        uint8x16x3_t out;
                        out.val[0] = vbicq_u8(p.val[2], snap); // R
                        out.val[1] = vbicq_u8(p.val[1], snap); // G
                        out.val[2] = vbicq_u8(p.val[0], snap); // B
                        vst3q_u8(dstRow + x * 3, out);
                    }
                    for (; x < copyWidth; x++) {
                        const uint8_t* sp = srcRow + x * 4;
                        uint8_t* dp = dstRow + x * 3;
                        uint8_t b = sp[0], g = sp[1], r = sp[2];
                        if (b <= 4 && g <= 4 && r <= 4) b = g = r = 0;
                        dp[0] = r; dp[1] = g; dp[2] = b;
                    }
                }
            }
        }
#else
        // Non-NEON path (Intel x86_64). We keep the two-pass vImage
        // approach + scalar snap as the fallback — there's no fused
        // SSE permute+gather equivalent of NEON's vld4q/vst3q, so the
        // intermediate XBGR/XRGB buffer is still the cleanest route.
        vImage_Buffer srcBuf = { src, (vImagePixelCount)copyHeight, (vImagePixelCount)copyWidth, srcStride };
        vImage_Buffer dstBuf = { dst, (vImagePixelCount)copyHeight, (vImagePixelCount)copyWidth, (size_t)dstStride };
        if (wantAlpha) {
            if (bgr) {
                for (int y = 0; y < copyHeight; y++) {
                    memcpy(dst + y * dstStride, src + y * srcStride, copyWidth * 4);
                }
            } else {
                const uint8_t permuteMap[4] = { 2, 1, 0, 3 };
                vImagePermuteChannels_ARGB8888(&srcBuf, &dstBuf, permuteMap, kvImageNoFlags);
            }
        } else {
            size_t tmpStride = copyWidth * 4;
            size_t tmpSize = tmpStride * copyHeight;
            uint8_t* tmpData = ensureRgbTmpBuf(tmpSize);
            vImage_Buffer tmpBuf = { tmpData, (vImagePixelCount)copyHeight, (vImagePixelCount)copyWidth, tmpStride };
            const uint8_t bgrMap[4] = { 3, 0, 1, 2 };  // BGRA → XBGR
            const uint8_t rgbMap[4] = { 3, 2, 1, 0 };  // BGRA → XRGB
            vImagePermuteChannels_ARGB8888(&srcBuf, &tmpBuf, bgr ? bgrMap : rgbMap, kvImageNoFlags);
            vImageConvert_ARGB8888toRGB888(&tmpBuf, &dstBuf, kvImageNoFlags);
        }
        for (int y = 0; y < copyHeight; y++) {
            uint8_t* row = dst + y * dstStride;
            for (int x = 0; x < copyWidth; x++) {
                uint8_t* px = row + x * channels;
                if (px[0] <= 4 && px[1] <= 4 && px[2] <= 4) {
                    px[0] = px[1] = px[2] = 0;
                }
            }
        }
#endif

        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

        FrameView& vf = currentFrame();
        vf.data = dst;
        vf.linesize = dstStride;
        vf.width = width;
        vf.height = height;
        vf.format = outputFormat;
    }

    bool ciFilterScale(CVImageBufferRef imageBuffer) {
        if (!ciContext) {
            ciContext = [[CIContext alloc] initWithOptions:@{
                (id)kCIContextUseSoftwareRenderer: @NO,
                (id)kCIContextOutputPremultiplied: @NO,
                (id)kCIContextHighQualityDownsample: @YES,
                (id)kCIContextCacheIntermediates: @NO,
                (id)kCIContextAllowLowPower: @YES,
            }];
            if (!ciContext) return false;
        }
        if (!ensureScaledPixelBuffer()) return false;

        @autoreleasepool {
            CIImage* image = [CIImage imageWithCVImageBuffer:imageBuffer];
            if (!image) return false;

            float w = (float)width / (float)CVPixelBufferGetWidth(imageBuffer);
            float h = (float)height / (float)CVPixelBufferGetHeight(imageBuffer);

            CIImage* scaled = nil;
            switch (scaleAlgorithm) {
            case ScaleAlgorithm::Bicubic: {
                CIFilter* f = [CIFilter filterWithName:@"CIBicubicScaleTransform"];
                [f setValue:@(h) forKey:@"inputScale"];
                [f setValue:@(w / h) forKey:@"inputAspectRatio"];
                [f setValue:@(0.0f) forKey:@"inputB"];
                [f setValue:@(0.75f) forKey:@"inputC"];
                [f setValue:image forKey:@"inputImage"];
                scaled = [f valueForKey:@"outputImage"];
                break;
            }
            case ScaleAlgorithm::Lanczos: {
                CIFilter* f = [CIFilter filterWithName:@"CILanczosScaleTransform"];
                [f setValue:@(h) forKey:@"inputScale"];
                [f setValue:@(w / h) forKey:@"inputAspectRatio"];
                [f setValue:image forKey:@"inputImage"];
                scaled = [f valueForKey:@"outputImage"];
                break;
            }
            case ScaleAlgorithm::Area:
                scaled = [image imageByApplyingTransform:CGAffineTransformMakeScale(w, h)
                                   highQualityDownsample:YES];
                break;
            case ScaleAlgorithm::Point:
                scaled = [image imageByApplyingTransform:CGAffineTransformMakeScale(w, h)
                                   highQualityDownsample:NO];
                break;
            default:
                break;
            }
            if (!scaled) return false;

            [ciContext render:scaled toCVPixelBuffer:scaledPixelBuffer];
        }

        copyPixelBufferToFrame(scaledPixelBuffer);
        return true;
    }

    // Scale via vImage's high-quality resampler. Stays in encoded
    // sRGB byte space (no gamma round-trip) which matches FFmpeg's
    // swscale behavior — the prior CIContext and VTPixelTransferSession
    // paths scaled in linear-light, brightening non-black source pixels
    // by ~10% and shifting near-black source values away from RGB=0.
    // For xLights's VideoEffect "TransparentBlack" rendering (which
    // treats R+G+B > threshold as opaque content) that brightening
    // turned near-transparent pixels into visible dark blotches.
    bool vImageScale(CVPixelBufferRef src) {
        if (!ensureScaledPixelBuffer()) return false;

        CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(scaledPixelBuffer, 0);

        vImage_Buffer srcBuf;
        srcBuf.data = CVPixelBufferGetBaseAddress(src);
        srcBuf.width = CVPixelBufferGetWidth(src);
        srcBuf.height = CVPixelBufferGetHeight(src);
        srcBuf.rowBytes = CVPixelBufferGetBytesPerRow(src);

        vImage_Buffer dstBuf;
        dstBuf.data = CVPixelBufferGetBaseAddress(scaledPixelBuffer);
        dstBuf.width = (vImagePixelCount)width;
        dstBuf.height = (vImagePixelCount)height;
        dstBuf.rowBytes = CVPixelBufferGetBytesPerRow(scaledPixelBuffer);

        vImage_Error err = vImageScale_ARGB8888(&srcBuf, &dstBuf, NULL,
                                                kvImageNoFlags);

        CVPixelBufferUnlockBaseAddress(scaledPixelBuffer, 0);
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);

        if (err != kvImageNoError) {
            spdlog::warn("AVFoundationVideoBridge: vImageScale_ARGB8888 failed: {}", (int)err);
            return false;
        }
        return true;
    }

    // Take a native-resolution BGRA CVPixelBufferRef from SharedDecoder,
    // scale + convert into the per-client current frame buffer. The
    // input pixel buffer is borrowed (caller retains ownership).
    void emitDecodedImage(CVImageBufferRef imageBuffer) {
        swapFrames();

        bool needsScale = ((int)CVPixelBufferGetWidth(imageBuffer) != width ||
                           (int)CVPixelBufferGetHeight(imageBuffer) != height);

        if (needsScale) {
            // Default path: vImage's encoded-space scaling, which
            // matches FFmpeg's swscale output byte-for-byte on flat
            // regions and avoids the linear-light brightening that
            // CIContext / VTPixelTransferSession introduce.
            if (scaleAlgorithm == ScaleAlgorithm::Default) {
                if (vImageScale(imageBuffer)) {
                    copyPixelBufferToFrame(scaledPixelBuffer);
                    return;
                }
            } else {
                // Non-Default algorithms (Bicubic/Lanczos/Area/Point)
                // go through Core Image so the user-selectable filter
                // names map onto their CIFilter counterparts.
                if (ciFilterScale(imageBuffer)) return;
            }

            // Fallback: VTPixelTransferSession. Keeps the user moving
            // (with slight near-black brightening) rather than dropping
            // to the unscaled-crop fallback below.
            if (ensureTransferSession() && ensureScaledPixelBuffer()) {
                OSStatus xferStatus = VTPixelTransferSessionTransferImage(transferSession,
                                                                          imageBuffer,
                                                                          scaledPixelBuffer);
                if (xferStatus == noErr) {
                    copyPixelBufferToFrame(scaledPixelBuffer);
                    return;
                } else {
                    spdlog::warn("AVFoundationVideoBridge: VTPixelTransferSession failed ({}), falling back to unscaled", (int)xferStatus);
                }
            }
        }

        copyPixelBufferToFrame(imageBuffer);
    }
};

VideoReaderHandle* CreateReader(const std::string& filename, int maxwidth, int maxheight,
                                 bool keepaspectratio, bool usenativeresolution,
                                 bool wantAlpha, bool bgr, bool wantsHWType,
                                 int maxDecodeW, int maxDecodeH) {
    auto* h = new VideoReaderHandle();
    h->filename = filename;
    h->wantAlpha = wantAlpha;
    h->bgr = bgr;
    h->wantsHWType = wantsHWType;

    if (wantAlpha) {
        h->outputFormat = bgr ? PixelFormat::BGRA : PixelFormat::RGBA;
    } else {
        h->outputFormat = bgr ? PixelFormat::BGR24 : PixelFormat::RGB24;
    }

    h->decoder = acquireDecoder(filename, maxDecodeW, maxDecodeH);
    if ((!h->decoder || !h->decoder->isValid()) && ![NSThread isMainThread] && fileEverValid(filename)) {
        for (int retry = 1; retry <= 5 && (!h->decoder || !h->decoder->isValid()); ++retry) {
            std::this_thread::sleep_for(std::chrono::milliseconds(25 * retry));
            spdlog::warn("AVFoundationVideoBridge: re-open of previously-good {} failed; retry {}", filename, retry);
            h->decoder = acquireDecoder(filename, maxDecodeW, maxDecodeH);
        }
    }
    if (!h->decoder || !h->decoder->isValid()) {
        h->failed = true;
        return h;
    }
    noteFileValid(filename);

    h->nativeWidth = h->decoder->getNativeWidth();
    h->nativeHeight = h->decoder->getNativeHeight();
    h->lengthMS = h->decoder->getLengthMS();
    h->frames = h->decoder->getFrameCount();
    h->frameMS = h->decoder->getFrameMS();

    if (usenativeresolution) {
        h->width = h->nativeWidth;
        h->height = h->nativeHeight;
    } else if (keepaspectratio) {
        float shrink = std::min((float)maxwidth / (float)h->nativeWidth,
                                (float)maxheight / (float)h->nativeHeight);
        h->width = (int)((float)h->nativeWidth * shrink);
        h->height = (int)((float)h->nativeHeight * shrink);
    } else {
        h->width = maxwidth;
        h->height = maxheight;
    }

    int channels = wantAlpha ? 4 : 3;
    // Sized in 64-bit and failed explicitly: a requested size whose byte count
    // does not fit frameBufferSize wraps negative, calloc rejects it, and every
    // later frame writes through null frame buffers. IsValid() gates GetNextFrame,
    // so failing here is what keeps that unreachable.
    long long bufBytes = (long long)h->width * (long long)h->height * channels;
    if (h->width <= 0 || h->height <= 0 || bufBytes > (long long)INT_MAX) {
        spdlog::error("AVFoundationVideoBridge: refusing a {}x{} reader for {} ({} bytes per frame buffer)",
                      h->width, h->height, filename, bufBytes);
        h->failed = true;
        return h;
    }
    h->frameBufferSize = (int)bufBytes;
    h->frameBuffer1 = (uint8_t*)calloc(1, h->frameBufferSize);
    h->frameBuffer2 = (uint8_t*)calloc(1, h->frameBufferSize);
    if (h->frameBuffer1 == nullptr || h->frameBuffer2 == nullptr) {
        spdlog::error("AVFoundationVideoBridge: could not allocate {}x{} frame buffers for {}",
                      h->width, h->height, filename);
        h->failed = true;
        return h;
    }

    int stride = h->width * channels;
    h->frameView1 = { h->frameBuffer1, stride, h->width, h->height, h->outputFormat };
    h->frameView2 = { h->frameBuffer2, stride, h->width, h->height, h->outputFormat };

    spdlog::info("AVFoundationVideoBridge: Reader created for {}", filename);
    spdlog::info("      Output size: {}x{}", h->width, h->height);
    if (wantAlpha) spdlog::info("      Alpha: TRUE");

    return h;
}

void DestroyReader(VideoReaderHandle* h) {
    delete h;
}

bool IsValid(VideoReaderHandle* h) { return h && h->decoder && h->decoder->isValid() && !h->failed; }
bool IsFrameIndependent(VideoReaderHandle* h) { return IsValid(h) && !h->decoder->isRawDemux() && !h->decoder->isSWDecode(); }
int GetLengthMS(VideoReaderHandle* h) { return h ? (int)h->lengthMS : 0; }
int GetWidth(VideoReaderHandle* h) { return h ? h->width : 0; }
int GetHeight(VideoReaderHandle* h) { return h ? h->height : 0; }
bool AtEnd(VideoReaderHandle* h) { return h ? h->atEnd : true; }
int GetPos(VideoReaderHandle* h) { return h ? h->curPos : 0; }
int GetPixelChannels(VideoReaderHandle* h) { return h && h->wantAlpha ? 4 : 3; }

void SetScaleAlgorithm(VideoReaderHandle* h, ScaleAlgorithm algorithm) {
    if (h) h->scaleAlgorithm = algorithm;
}

void SetStreamGroup(VideoReaderHandle* h, uint64_t group) {
    if (h) h->streamGroup = group;
}

bool Resize(VideoReaderHandle* h, int width, int height) {
    if (!h || !IsValid(h)) return false;
    if (width <= 0 || height <= 0) return false;
    if (h->width == width && h->height == height) return true;

    int channels = h->wantAlpha ? 4 : 3;
    long long newBytes = (long long)width * (long long)height * channels;
    if (newBytes > (long long)INT_MAX) {
        spdlog::error("AVFoundationVideoBridge: refusing a resize to {}x{} for {} ({} bytes per frame buffer)",
                      width, height, h->filename, newBytes);
        return false;
    }
    int newSize = (int)newBytes;

    // Allocate before releasing what is in use: a failed resize has to leave the
    // reader usable at its current size, not holding freed frame buffers.
    uint8_t* newBuffer1 = (uint8_t*)calloc(1, newSize);
    uint8_t* newBuffer2 = (uint8_t*)calloc(1, newSize);
    if (!newBuffer1 || !newBuffer2) {
        free(newBuffer1);
        free(newBuffer2);
        return false;
    }
    free(h->frameBuffer1);
    free(h->frameBuffer2);
    h->frameBuffer1 = newBuffer1;
    h->frameBuffer2 = newBuffer2;

    h->frameBufferSize = newSize;
    h->width = width;
    h->height = height;

    int stride = width * channels;
    h->frameView1 = { h->frameBuffer1, stride, width, height, h->outputFormat };
    h->frameView2 = { h->frameBuffer2, stride, width, height, h->outputFormat };

    // Per-client scaler sized to the old dimensions; lazily reallocate.
    if (h->scaledPixelBuffer) {
        CVPixelBufferRelease(h->scaledPixelBuffer);
        h->scaledPixelBuffer = nullptr;
    }

    // Force the next GetNextFrame() to re-pull from SharedDecoder rather
    // than returning a frame whose backing storage is freshly-allocated
    // zeroed buffers.
    h->curPos = -1000;
    h->prevPos = -1000;

    return true;
}

void Seek(VideoReaderHandle* h, int timestampMS, bool readFrame) {
    if (!h || !IsValid(h)) return;

    if (timestampMS >= h->lengthMS) {
        h->atEnd = true;
        return;
    }

    h->atEnd = false;
    // Invalidate per-client double buffer — caller will re-pull through
    // SharedDecoder. SharedDecoder lanes are managed lazily, so an
    // explicit "seek the underlying reader" is unnecessary here; the
    // next obtainFrame() with the new timestamp drives lane selection.
    h->curPos = -1000;
    h->prevPos = -1000;
    // Drop the private cache: a backward seek would otherwise return
    // a still-cached future frame from before the seek.
    for (auto& e : h->privCache) {
        if (e.pixelBuffer) { CVBufferRelease(e.pixelBuffer); e.pixelBuffer = nullptr; }
        e.ptsMs = -1;
    }
    h->privCacheNextSlot = 0;
    h->privCacheLastHitIdx = -1;

    if (readFrame) {
        (void)GetNextFrame(h, timestampMS, 0);
    }
}

// XLDBG_VID=1: log every frame handed to a caller — requested time, the
// frame's actual pts, and a hash of the exact bytes the caller will consume.
// Two runs' logs diff to "wrong frame for timestamp" vs "same frame, pixels
// differ" (decoder variance).
static bool xldbgVid() {
    static const bool v = (getenv("XLDBG_VID") != nullptr);
    return v;
}
static void xldbgVidLog(VideoReaderHandle* h, const char* src, int reqMS, int pts, const FrameView& fv) {
    uint64_t hash = 1469598103934665603ULL;
    const uint8_t* d = fv.data;
    size_t n = (size_t)fv.linesize * fv.height;
    for (size_t i = 0; i < n; i++) { hash ^= d[i]; hash *= 1099511628211ULL; }
    // Output dims identify the consumer config: many handles at different
    // sizes request the same (file, pts), so without them two runs' logs
    // cannot separate "a different set of consumers asked" from "the same
    // consumer got different pixels".
    fprintf(stderr, "VID hp=%p s=%s f=%s req=%d pts=%d out=%dx%d h=%016llx\n",
            (void*)h, src, h->decoder->getFilename().c_str(), reqMS, pts,
            fv.width, fv.height, (unsigned long long)hash);
}

const FrameView* GetNextFrame(VideoReaderHandle* h, int timestampMS, int gracetime) {
    if (!h || !IsValid(h) || h->frames == 0) {
        if (xldbgVid() && h) fprintf(stderr, "VID hp=%p s=nil-invalid f=? req=%d pts=-1 h=0\n", (void*)h, timestampMS);
        return nullptr;
    }

    if (timestampMS > h->lengthMS) {
        h->atEnd = true;
        if (xldbgVid()) fprintf(stderr, "VID hp=%p s=nil-pastend f=%s req=%d pts=-1 h=0\n", (void*)h, h->decoder->getFilename().c_str(), timestampMS);
        return nullptr;
    }

    int currenttime = h->curPos;
    int prevtime = h->prevPos;

    if (h->firstFramePos >= 0 && h->firstFramePos >= timestampMS) {
        timestampMS = h->firstFramePos;
    }

    // Every serve path must use the same frame-selection rule as the lane's
    // decode-forward loop (round to nearest: accept the first frame whose
    // midpoint is past the target, i.e. pts in [target - frameMS/2,
    // target + frameMS/2)).  The caches previously used the display-window
    // rule [pts, pts + frameMS), so a request in the latter half of a frame
    // returned THIS frame on a cache hit but the NEXT frame on a decode —
    // which path was hit depended on cross-run cache history, making video
    // renders differ run to run.
    const auto servesTarget = [frameMS = h->frameMS](int64_t ptsMs, int targetMS) {
        int64_t lo = (int64_t)targetMS - frameMS / 2;
        return ptsMs >= lo && ptsMs < lo + frameMS;
    };

    // Per-client double-buffer hit: avoid re-pulling and re-scaling for
    // adjacent same-frame requests.  When the decoder has a sample-table
    // index the check is exact; otherwise a hit is only served when it is
    // PROVABLY the stream's first frame at or past the threshold — its
    // known stream predecessor sits below the threshold.
    const int idealPts = h->decoder->idealFramePts(timestampMS);
    const int64_t loMS = (int64_t)timestampMS - h->frameMS / 2;
    if (idealPts >= 0) {
        if (currenttime == idealPts) {
            if (xldbgVid()) xldbgVidLog(h, "cur", timestampMS, currenttime, h->currentFrame());
            return &h->currentFrame();
        }
        if (prevtime == idealPts) {
            if (xldbgVid()) xldbgVidLog(h, "prev", timestampMS, prevtime, h->prevFrame());
            return &h->prevFrame();
        }
    } else if (idealPts == -2) {
        if (prevtime != -1000 && servesTarget(prevtime, timestampMS) &&
            currenttime != -1000 && !servesTarget(currenttime, timestampMS) &&
            (int64_t)prevtime >= loMS && h->firstFramePos >= 0 && prevtime == h->firstFramePos) {
            if (xldbgVid()) xldbgVidLog(h, "prev", timestampMS, prevtime, h->prevFrame());
            return &h->prevFrame();
        }
        if (currenttime != -1000 && servesTarget(currenttime, timestampMS) &&
            ((h->firstFramePos >= 0 && currenttime == h->firstFramePos) ||
             (prevtime != -1000 && (int64_t)prevtime < loMS &&
              currenttime - prevtime < (h->frameMS * 7) / 4))) {
            if (xldbgVid()) xldbgVidLog(h, "cur", timestampMS, currenttime, h->currentFrame());
            return &h->currentFrame();
        }
    }

    // Scaled-output cache: serves repeated/shared frames already converted
    // by ANOTHER handle with identical output config — the cross-clone
    // equivalent of the double-buffer repeat hit above (frame-parallel
    // clones cannot share their double buffers). Skips the native-frame
    // fetch AND the scale entirely.
    if (idealPts >= 0) {
        uint8_t* back = h->frame1IsCurrent ? h->frameBuffer2 : h->frameBuffer1;
        if (back != nullptr &&
            h->decoder->lookupScaled(h->width, h->height, (int)h->outputFormat,
                                     (int)h->scaleAlgorithm, idealPts, back,
                                     (size_t)h->frameBufferSize)) {
            h->swapFrames();
            h->prevPos = h->curPos;
            h->curPos = idealPts;
            if (xldbgVid()) xldbgVidLog(h, "scc", timestampMS, idealPts, h->currentFrame());
            return &h->currentFrame();
        }
    }

    // Per-handle private cache hit: serve the frame without taking the
    // SharedDecoder mutex at all. Populated by previous obtainFrame
    // calls' read-ahead. This is the contention-busting fast path for
    // multi-reader scenarios — when several VideoReaders pull from the
    // same file in parallel, each one ploughs through its own private
    // 16-frame buffer between mutex acquisitions, so the shared decoder
    // mutex serializes a 16x lower rate than per-call.
    //
    // Try the last-hit slot first. Steady-state forward playback
    // typically hits the same slot until the read-ahead batch rolls
    // over, so a single compare beats the 16-entry linear scan.
    // With a sample-table index, serve the exact frame if this handle holds
    // it.  Without one, serve the smallest matching pts only when it is
    // provably the stream's first frame at or past the threshold: either it
    // is the file's first frame, or its plausibly-consecutive predecessor is
    // also cached and sits below the threshold.
    int pts = 0;
    CVPixelBufferRef pb = nullptr;
    if (idealPts >= 0) {
        for (int i = 0; i < h->privCacheSlots; ++i) {
            auto& e = h->privCache[i];
            if (e.pixelBuffer && e.ptsMs == idealPts) {
                pts = idealPts;
                pb = (CVPixelBufferRef)CVBufferRetain(e.pixelBuffer);
                h->privCacheLastHitIdx = i;
                break;
            }
        }
    } else if (idealPts == -2) {
        int bestIdx = -1;
        int64_t bestPts = INT64_MAX;
        int64_t predPts = -1;
        for (int i = 0; i < h->privCacheSlots; ++i) {
            auto& e = h->privCache[i];
            if (!e.pixelBuffer) continue;
            if (servesTarget(e.ptsMs, timestampMS) && e.ptsMs < bestPts) {
                bestPts = e.ptsMs;
                bestIdx = i;
            }
        }
        if (bestIdx >= 0) {
            for (int i = 0; i < h->privCacheSlots; ++i) {
                auto& e = h->privCache[i];
                if (e.pixelBuffer && e.ptsMs < bestPts && e.ptsMs > predPts) {
                    predPts = e.ptsMs;
                }
            }
            bool proven = (h->firstFramePos >= 0 && bestPts == h->firstFramePos) ||
                          (predPts >= 0 && predPts < loMS &&
                           bestPts - predPts < ((int64_t)h->frameMS * 7) / 4);
            if (proven) {
                auto& e = h->privCache[bestIdx];
                pts = (int)e.ptsMs;
                pb = (CVPixelBufferRef)CVBufferRetain(e.pixelBuffer);
                h->privCacheLastHitIdx = bestIdx;
            }
        }
    }

    if (!pb) {
        int firstFramePos = h->firstFramePos;
        bool atEnd = false;
        std::vector<IDecoder::ReadAheadFrame> readAhead;
        pb = h->decoder->obtainFrame(timestampMS, gracetime, pts, firstFramePos,
                                      atEnd, h, h->streamGroup, readAhead);

        if (h->firstFramePos < 0 && firstFramePos >= 0) {
            h->firstFramePos = firstFramePos;
        }
        if (!pb) {
            // We took ownership of any returned read-ahead frames; release.
            for (auto& f : readAhead) if (f.pixelBuffer) CVBufferRelease(f.pixelBuffer);
            if (atEnd) h->atEnd = true;
            if (xldbgVid()) fprintf(stderr, "VID hp=%p s=nil-decode f=%s req=%d pts=-1 h=0\n", (void*)h, h->decoder->getFilename().c_str(), timestampMS);
            return nullptr;
        }

        // Size the private cache to this file's real frame bytes before
        // stashing — 16 slots is 127MB of 1080p and 506MB of 4K, per handle,
        // and a busy show holds dozens of handles at once.
        if (!readAhead.empty() && readAhead.front().pixelBuffer != nullptr) {
            h->setPrivCacheSlots(framesForBudget(
                privCacheBudgetBytes(),
                (int64_t)CVPixelBufferGetDataSize(readAhead.front().pixelBuffer),
                kReadAheadFrames, VideoReaderHandle::kPerHandleCacheSize));
        }

        // Stash the read-ahead frames in the private cache. Prefer to
        // overwrite an existing slot with the same pts (dedup); otherwise
        // round-robin. Without the dedup pass, overlapping read-ahead
        // batches from successive obtainFrame calls can end up with the
        // same pts cached in two slots, wasting capacity.
        for (auto& f : readAhead) {
            int targetSlot = -1;
            for (int i = 0; i < h->privCacheSlots; ++i) {
                if (h->privCache[i].pixelBuffer && h->privCache[i].ptsMs == f.ptsMs) {
                    targetSlot = i;
                    break;
                }
            }
            if (targetSlot < 0) {
                targetSlot = h->privCacheNextSlot;
                h->privCacheNextSlot = (h->privCacheNextSlot + 1) % h->privCacheSlots;
            }
            auto& slot = h->privCache[targetSlot];
            if (slot.pixelBuffer) CVBufferRelease(slot.pixelBuffer);
            slot.ptsMs = f.ptsMs;
            slot.pixelBuffer = f.pixelBuffer; // ownership transferred
        }
    }

    // Take the native-resolution frame and scale + convert it into the
    // per-client buffer. This runs outside the SharedDecoder mutex.
    h->prevPos = h->curPos;
    h->curPos = pts;
    h->emitDecodedImage(pb);
    CVBufferRelease(pb);

    if (idealPts >= 0) {
        h->decoder->insertScaled(h->width, h->height, (int)h->outputFormat,
                                 (int)h->scaleAlgorithm, idealPts,
                                 h->currentBuffer(), (size_t)h->frameBufferSize);
    }

    if (xldbgVid()) xldbgVidLog(h, "dec", timestampMS, pts, h->currentFrame());
    return &h->currentFrame();
}

long GetVideoLengthStatic(const std::string& filename) {
    @autoreleasepool {
        NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:filename.c_str()]];
        AVURLAsset* asset = [AVURLAsset URLAssetWithURL:url options:nil];
        if (!asset) return 0;

        // Accessing .duration triggers synchronous loading.
        CMTime duration = asset.duration;
        if (!CMTIME_IS_VALID(duration)) return 0;

        return (long)(CMTimeGetSeconds(duration) * 1000.0);
    }
}

RawvideoProbe ProbeRawvideo(const std::string& filename, std::string& reason) {
    @autoreleasepool {
        if (@available(macOS 13.0, iOS 16.0, *)) {
            NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:filename.c_str()]];
            AVURLAsset* asset = [AVURLAsset URLAssetWithURL:url options:nil];
            if (!asset) {
                return RawvideoProbe::NotRaw;
            }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            NSArray<AVAssetTrack*>* tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
#pragma clang diagnostic pop
            if (tracks.count == 0) {
                return RawvideoProbe::NotRaw;
            }
            AVAssetTrack* track = tracks[0];
            const RawPixelLayout layout = detectRawPixelLayout(track);
            if (layout == RawPixelLayout::None) {
                return RawvideoProbe::NotRaw;
            }
            if (![track canProvideSampleCursors]) {
                reason = "Uncompressed video track does not provide sample cursors";
                return RawvideoProbe::Unreadable;
            }
            AVSampleCursor* cursor = [track makeSampleCursorAtFirstSampleInDecodeOrder];
            AVSampleBufferGenerator* generator = [[AVSampleBufferGenerator alloc] initWithAsset:asset timebase:NULL];
            if (cursor == nil || generator == nil) {
                reason = "Uncompressed video track could not be opened for reading";
                return RawvideoProbe::Unreadable;
            }
            AVSampleBufferRequest* req = [[AVSampleBufferRequest alloc] initWithStartCursor:cursor];
            req.preferredMinSampleCount = 1;
            req.maxSampleCount = 1;
            NSError* err = nil;
            CMSampleBufferRef sb = [generator createSampleBufferForRequest:req error:&err];
            if (!sb) {
                reason = std::string("Uncompressed video sample could not be read: ") +
                         (err ? [[err localizedDescription] UTF8String] : "unknown error");
                return RawvideoProbe::Unreadable;
            }
            bool ok = false;
            CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
            auto fmt = (CMVideoFormatDescriptionRef)CMSampleBufferGetFormatDescription(sb);
            if (bb && fmt) {
                const CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmt);
                const size_t len = CMBlockBufferGetDataLength(bb);
                ok = dims.width > 0 && dims.height > 0 &&
                     len >= (size_t)dims.width * (size_t)rawPixelBytesPerPixel(layout) * (size_t)dims.height;
            }
            CFRelease(sb);
            if (!ok) {
                reason = "Uncompressed video sample is smaller than one frame";
                return RawvideoProbe::Unreadable;
            }
            return RawvideoProbe::Readable;
        }
    }
    // Before macOS 13 raw tracks still go through AVAssetReader; let the
    // caller probe them that way.
    return RawvideoProbe::NotRaw;
}

} // namespace AppleAVFoundationVideoBridge
