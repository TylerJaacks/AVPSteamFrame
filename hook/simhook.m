// simhook: a library loaded into the visionOS Simulator's backboardd, the
// process that renders the simulated headset's view (see inject.sh).
//
//   Head tracking  Listens on a local UDP port for head poses and applies
//                  them to the simulator's simulated headset.
//   Stereo         Renders the left and right eye on alternate frames and
//                  publishes each pair, side by side, for simcast to stream.
//
// Configured through environment variables set by inject.sh:
//   SIMCAST_LOG         file to append log lines to
//   SIMCAST_POSE_PORT   UDP port to receive head poses on (default 8767)
//   SIMCAST_STEREO      set to enable stereo
//   SIMCAST_IPD         eye separation in millimetres (default 64)
//   SIMCAST_FRAMES      shared file for stereo pairs (default /tmp/simcast-frames.bin)
//   SIMCAST_FRAME_PORT  UDP port to announce pairs on (default 8768)
//
// Relies on private RealitySimulation and CompositorServices internals;
// verified on the visionOS 27.2 simulator. The injection approach follows
// zhuowei/VisionOSStereoScreenshots.
#import <CompositorServices/CompositorServices.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <arpa/inet.h>
#import <sys/mman.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <simd/simd.h>
#import <sys/socket.h>

// Layout of RSSimulatedHeadset's pose, confirmed by experiment on visionOS 27.2.
typedef struct {
    simd_float3 position;
    simd_quatf rotation;
} SimPose;

// Wire format: position xyz, rotation xyzw, as little-endian floats. The pose
// is relative to where the wearer was when head tracking was switched on.
typedef struct {
    float p[3];
    float q[4];
} PosePacket;

// MARK: Head tracking

static id gHeadset;
static PosePacket gLatestPacket;
static IMP gOriginalInit;

static void hlog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[[[NSString alloc] initWithFormat:format arguments:args] autorelease] stringByAppendingString:@"\n"];
    va_end(args);
    const char *path = getenv("SIMCAST_LOG");
    if (!path) return;
    FILE *f = fopen(path, "a");
    if (f) { fputs(line.UTF8String, f); fclose(f); }
}

static SimPose currentPose(void) {
    return ((SimPose (*)(id, SEL))objc_msgSend)(gHeadset, sel_registerName("hmdPose"));
}

static id hookedInit(id self, SEL _cmd) {
    id result = ((id (*)(id, SEL))gOriginalInit)(self, _cmd);
    if (result) {
        gHeadset = [result retain];
        hlog(@"simulated headset captured");
    }
    return result;
}

static void receiveLoop(int port) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in addr = {.sin_len = sizeof(addr), .sin_family = AF_INET, .sin_port = htons(port)};
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    if (fd < 0 || bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        hlog(@"cannot listen on UDP %d: %s", port, strerror(errno));
        return;
    }
    hlog(@"listening for head poses on 127.0.0.1:%d", port);

    SimPose origin = {};
    CFAbsoluteTime last = 0;
    PosePacket pkt;
    for (;;) {
        ssize_t n = recv(fd, &pkt, sizeof(pkt), 0);
        if (n != sizeof(pkt)) continue;
        gLatestPacket = pkt;
        if (!gHeadset) continue;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - last > 1.0) {
            // New tracking session: carry on from wherever the simulator's
            // camera is now, so mouse and keyboard navigation still combine.
            origin = currentPose();
            if (simd_length(origin.rotation.vector) < 0.5) origin.rotation = simd_quaternion(0.0f, 0.0f, 0.0f, 1.0f);
            hlog(@"tracking started from position %.2f %.2f %.2f rotation %.3f %.3f %.3f %.3f",
                 origin.position.x, origin.position.y, origin.position.z,
                 origin.rotation.vector.x, origin.rotation.vector.y, origin.rotation.vector.z, origin.rotation.vector.w);
        }
        last = now;
        simd_quatf head = simd_normalize(simd_quaternion(pkt.q[0], pkt.q[1], pkt.q[2], pkt.q[3]));
        SimPose pose;
        pose.rotation = simd_mul(origin.rotation, head);
        pose.position = origin.position + simd_act(origin.rotation, simd_make_float3(pkt.p[0], pkt.p[1], pkt.p[2]));
        ((void (*)(id, SEL, SimPose))objc_msgSend)(gHeadset, sel_registerName("setHMDPose:"), pose);
    }
}

// MARK: Stereo
//
// The simulator renders one view. For stereo, successive frames are rendered
// from the left and then the right eye by shifting the view's eye offset
// (not the head pose, so apps see a steady head). Each left/right pair is
// packed side by side at half resolution and handed to simcast through a
// shared file, with a UDP datagram announcing each new pair.

#define DYLD_INTERPOSE(_replacement, _original) \
    __attribute__((used)) static struct { const void *r; const void *o; } _interpose_##_original \
    __attribute__((section("__DATA,__interpose"))) = {(const void *)&_replacement, (const void *)&_original};

static BOOL gStereo;
static float gHalfIPD = 0.032f;
static long gTransformXOffset = -2;      // where transform.columns[3].x lives inside cp_view; -2 = not looked for yet
static PosePacket gPairPose;

typedef struct { void *view; float base, written; } PatchedView;
static PatchedView gPatched[32];

static id<MTLTexture> gScaler, gPair;    // full-size mip chain used to halve each eye; the side-by-side pair
static uint8_t *gShared;
static size_t gSharedFrameBytes;
static uint32_t gPairWidth, gPairHeight, gSequence;
static int gFrameSocket = -1;
static struct sockaddr_in gFrameAddress;

typedef struct {
    uint32_t magic, sequence, width, height, index;
    PosePacket pose;
} FrameNotice;

static int eyeFor(cp_drawable_t d) {
    return (int)(cp_drawable_get_presentation_frame_index(d) & 1);   // 0 left, 1 right
}

// Find the eye offset inside cp_view by changing a copy and asking the real accessor.
static void findTransformOffset(cp_view_t view) {
    static char scratch[512];
    memcpy(scratch, (void *)view, sizeof(scratch));
    gTransformXOffset = -1;
    float before = cp_view_get_transform((cp_view_t)scratch).columns[3].x;
    for (long off = 0; off + 4 <= 256; off += 4) {
        float *p = (float *)(scratch + off), saved = *p;
        *p = saved + 1.0f;
        float after = cp_view_get_transform((cp_view_t)scratch).columns[3].x;
        *p = saved;
        if (fabsf(after - before - 1.0f) < 1e-4f) { gTransformXOffset = off; break; }
    }
    if (gTransformXOffset < 0) hlog(@"stereo unavailable: could not locate the eye offset in cp_view");
    else hlog(@"stereo: eye offset found at cp_view+%ld", gTransformXOffset);
}

static cp_view_t hookedGetView(cp_drawable_t d, size_t index) {
    cp_view_t view = cp_drawable_get_view(d, index);
    if (!gStereo || index != 0 || !view) return view;
    if (gTransformXOffset == -2) findTransformOffset(view);
    if (gTransformXOffset < 0) return view;
    float *x = (float *)((char *)view + gTransformXOffset);
    PatchedView *slot = NULL;
    for (int i = 0; i < 32 && !slot; i++) if (gPatched[i].view == (void *)view || !gPatched[i].view) slot = &gPatched[i];
    if (!slot) return view;
    // If the value is not the one we last wrote, the system refreshed it: take it as the new centre.
    if (slot->view != (void *)view || *x != slot->written) { slot->view = (void *)view; slot->base = *x; }
    int eye = eyeFor(d);
    slot->written = slot->base + (eye ? gHalfIPD : -gHalfIPD);
    *x = slot->written;
    if (eye == 0) gPairPose = gLatestPacket;
    return view;
}
DYLD_INTERPOSE(hookedGetView, cp_drawable_get_view)

static BOOL prepareOutput(id<MTLTexture> source) {
    uint32_t eyeW = (uint32_t)source.width / 2, eyeH = (uint32_t)source.height / 2;
    if (gPair && gPairWidth == eyeW * 2 && gPairHeight == eyeH) return gShared != NULL;
    [gScaler release]; [gPair release];
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:source.pixelFormat width:source.width height:source.height mipmapped:YES];
    desc.mipmapLevelCount = 2;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    gScaler = [source.device newTextureWithDescriptor:desc];
    desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:source.pixelFormat width:eyeW * 2 height:eyeH mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    gPair = [source.device newTextureWithDescriptor:desc];
    gPairWidth = eyeW * 2; gPairHeight = eyeH;

    if (gShared) munmap(gShared, 64 + 2 * gSharedFrameBytes);
    gShared = NULL;
    gSharedFrameBytes = (size_t)gPairWidth * gPairHeight * 4;
    const char *path = getenv("SIMCAST_FRAMES") ?: "/tmp/simcast-frames.bin";
    int fd = open(path, O_RDWR | O_CREAT, 0600);
    size_t total = 64 + 2 * gSharedFrameBytes;
    if (fd < 0 || ftruncate(fd, (off_t)total) != 0) { hlog(@"stereo: cannot create %s: %s", path, strerror(errno)); if (fd >= 0) close(fd); return NO; }
    void *map = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (map == MAP_FAILED) { hlog(@"stereo: cannot map %s", path); return NO; }
    gShared = map;
    hlog(@"stereo: publishing %ux%u side-by-side pairs to %s", gPairWidth, gPairHeight, path);
    return YES;
}

static void publishPair(PosePacket pose) {
    uint32_t index = gSequence & 1;
    [gPair getBytes:gShared + 64 + index * gSharedFrameBytes bytesPerRow:gPairWidth * 4
         fromRegion:MTLRegionMake2D(0, 0, gPairWidth, gPairHeight) mipmapLevel:0];
    FrameNotice notice = {.magic = 0x31464353 /* "SCF1" */, .sequence = gSequence++, .width = gPairWidth, .height = gPairHeight, .index = index, .pose = pose};
    sendto(gFrameSocket, &notice, sizeof(notice), 0, (struct sockaddr *)&gFrameAddress, sizeof(gFrameAddress));
}

static void hookedEncodePresent(cp_drawable_t d, id<MTLCommandBuffer> commandBuffer) {
    if (gStereo && gTransformXOffset >= 0) {
        id<MTLTexture> source = cp_drawable_get_color_texture(d, 0);
        if (source && prepareOutput(source)) {
            int eye = eyeFor(d);
            NSUInteger eyeW = gPairWidth / 2;
            id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
            [blit copyFromTexture:source sourceSlice:0 sourceLevel:0 toTexture:gScaler destinationSlice:0 destinationLevel:0 sliceCount:1 levelCount:1];
            [blit generateMipmapsForTexture:gScaler];
            [blit copyFromTexture:gScaler sourceSlice:0 sourceLevel:1 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(eyeW, gPairHeight, 1)
                        toTexture:gPair destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(eye ? eyeW : 0, 0, 0)];
            [blit endEncoding];
            if (eye == 1) {
                PosePacket pose = gPairPose;
                [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> done) { publishPair(pose); }];
            }
        }
    }
    cp_drawable_encode_present(d, commandBuffer);
}
DYLD_INTERPOSE(hookedEncodePresent, cp_drawable_encode_present)

static void startStereo(void) {
    if (!getenv("SIMCAST_STEREO")) return;
    if (getenv("SIMCAST_IPD")) gHalfIPD = (float)atof(getenv("SIMCAST_IPD")) / 2000.0f;   // millimetres
    gFrameSocket = socket(AF_INET, SOCK_DGRAM, 0);
    gFrameAddress.sin_len = sizeof(gFrameAddress);
    gFrameAddress.sin_family = AF_INET;
    gFrameAddress.sin_port = htons(getenv("SIMCAST_FRAME_PORT") ? atoi(getenv("SIMCAST_FRAME_PORT")) : 8768);
    gFrameAddress.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    gLatestPacket.q[3] = 1;
    gStereo = YES;
    hlog(@"stereo enabled, eye separation %.1f mm", gHalfIPD * 2000);
}

// MARK: Startup

__attribute__((constructor)) static void start(void) {
    hlog(@"=== simhook loaded in %@ (pid %d)", NSProcessInfo.processInfo.processName, getpid());
    startStereo();
    Class cls = NSClassFromString(@"RSSimulatedHeadset");
    Method init = cls ? class_getInstanceMethod(cls, @selector(init)) : NULL;
    if (!init || !class_getInstanceMethod(cls, sel_registerName("setHMDPose:")) || !class_getInstanceMethod(cls, sel_registerName("hmdPose"))) {
        hlog(@"RSSimulatedHeadset is missing or has changed; head tracking is unavailable on this simulator version");
        return;
    }
    gOriginalInit = method_setImplementation(init, (IMP)hookedInit);
    int port = getenv("SIMCAST_POSE_PORT") ? atoi(getenv("SIMCAST_POSE_PORT")) : 8767;
    [NSThread detachNewThreadWithBlock:^{ receiveLoop(port); }];
}
