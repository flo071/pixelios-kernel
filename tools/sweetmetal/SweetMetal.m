/*
 * SweetMetal: a Metal driver bundle for the PixOS cheetah port (Pixel 7 Pro, gs201,
 * Mali-G710 through the Mesa/panthor stack, patches 0425/0426).
 *
 * Stage M0 is discovery and census only: this makes Metal.framework find, load and
 * register a device, answers the MTLDevice queries a registration needs, and logs every
 * selector Metal sends that this stage does not implement. It draws nothing, creates no
 * queue and touches no GPU memory. Stage M1 replaces the stubs with Vulkan (PanVK) work.
 *
 * The iOS 16.7 contract, read from the 20H392 cache by the ios-fuxi metal lane
 * (docs/research/46 has the citations): _MTLRegisterDevices matches IOAcceleratorES and
 * reads MetalPluginName/MetalPluginClassName from it, loads
 * /System/Library/Extensions/<MetalPluginName>.bundle and calls -initWithAcceleratorPort:
 * on the class. _MTLAddDevice then requires MTLDevice and MTLDeviceSPI conformance and
 * calls -initLimits and -initFeatureQueries; anything else it sends is forwarded.
 *
 * _MTLDevice is a private class. We do not link it and do not use private headers: the
 * class is built at load time from the runtime object (objc_allocateClassPair), guarded
 * by the 528-byte instance size that iOS 16.7's _MTLDevice has. No Apple code is copied;
 * the runtime-subclass + forwarding technique is public in ios-fuxi (BSD-2-Clause-
 * Patent) and UniXNU NativeMetal (BSD-2-Clause-Patent, its LICENSE), this file is a small independent
 * implementation.
 *
 * SAFETY: only processes named in /usr/local/etc/sweetmetal-clients may get a device
 * (default: "sweetmetaltest"). Everyone else, in particular backboardd, gets nil and
 * keeps using the working GLES path; a registered device that cannot draw aborts the
 * window server, which is why stage M0 must not reach it.
 */
#include <mach/mach_time.h>
#include <libkern/OSCacheControl.h>
#include <mach-o/loader.h>
#import <Foundation/Foundation.h>
#include <os/lock.h>
#import <IOSurface/IOSurfaceRef.h>
#import <IOKit/IOReturn.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <objc/objc-exception.h>

#include <ctype.h>
#include <pthread.h>
#include <unistd.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <mach-o/dyld.h>
#include <stdatomic.h>

#include "sweetmetal_log.h"
#include "vk/sweet_vk.h"
static void smtl_probe_draw(struct sweet_vk *vk, const struct ca_draw *d, unsigned idx, const char *fname);
static void smtl_watch_draw(struct sweet_vk *vk, const struct ca_draw *d, unsigned idx, id pipeline);
static void smtl_redscan(const uint8_t *pixels, size_t bpr, unsigned w, unsigned h);
#include "sweet_m3_spv.h"
#include "sweet_m4_spv.h"
#include "ca_function_names.h"	/* M5 probe: CA's QuartzCore function names, empty unless CA_METALLIB was set */
#include "ca_spv.h"		/* M5: CA's translated pipelines, empty unless CA_METALLIB/METAL2VULKAN were set */
#include "ca_var.h"		/* M7: CA's specialised uber-shader pairs (gen-ca-variants.py), empty unless CA_VAR_H was set */
#include "ca_var_tile.h"	/* their fetch modules as tile image reads (gen-ca-tile.py), empty without ca_var.h */
#include "app_spv.h"		/* M6: app/framework libraries (gen-app-spv.py), empty unless APP_METALLIBS was set */

extern int sweet_drm_csf_heap_small;	/* sweet_drm_csf.c (Mesa CSF shim, linked into this bundle) */
extern int sweet_drm_csf_heap_min;	/* sweet_drm_csf.c: at least this many initial tiler heap chunks when heap_small is off */

#define SMTL_DEVICE_CLASS "SweetMTLDevice"

/*
 * A library file's bytes, mapped (clean file pages, outside the jetsam footprint) and owned by the caller. Before,
 * every newLibraryWithFile/URL and newDefaultLibraryWithBundle read the whole file into malloc through an autoreleased NSData; FitnessWidget's
 * render thread never drained its pool, so each pass kept another 3104 KB copy of ActivityRingsUI's default.metallib
 * (MTLB magic in the in-use blocks, log cycle-20261217T132805Z) until jetsam's 30 MB limit.
 */
static NSData *
smtl_map_file(NSString *p)
{
	if (p == nil) {
		return nil;
	}
	return [[NSData alloc] initWithContentsOfFile:p options:NSDataReadingMappedAlways error:NULL];
}

/* large in-use blocks of the default zone (>= 64 KiB): size and first 16 bytes, to name what accumulates */
static unsigned smtl_big_n;
static void
smtl_big_rec(task_t task, void *ctx, unsigned type, vm_range_t *r, unsigned n)
{
	(void)task;
	(void)ctx;
	(void)type;
	for (unsigned i = 0; i < n; i++) {
		if (r[i].size >= 65536 && smtl_big_n++ < 40) {
			const uint8_t *b = (const uint8_t *)r[i].address;

			smtl_log("M6 mem:     block %#lx %lu KB: %02x%02x%02x%02x%02x%02x%02x%02x %02x%02x%02x%02x%02x%02x%02x%02x",
			    (unsigned long)r[i].address, (unsigned long)(r[i].size >> 10), b[0], b[1], b[2], b[3], b[4], b[5], b[6],
			    b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
		}
	}
}

static kern_return_t
smtl_local_reader(task_t task, vm_address_t addr, vm_size_t size, void **out)
{
	(void)task;
	(void)size;
	*out = (void *)addr;
	return KERN_SUCCESS;
}

/* SWEETMTL_MEMDIAG=1: the M6 memory witnesses below (off by default; they found the leaks behind FitnessWidget's kills) */
static int
smtl_memdiag_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SWEETMTL_MEMDIAG");

		on = e != NULL && e[0] == '1';
	}
	return on;
}

/* SMTL_TILE_TARGETS=0: CA draws straight into the imported display surfaces again (sweet_vk.c sweet_vk_tex_tile) */
static int
smtl_tile_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_TILE_TARGETS");

		on = e == NULL || e[0] != '0';
	}
	return on;
}

/*
 * SMTL_TILE_LAZY=0: copy every tiled display surface back to its IOSurface at each commit again. Default: a surface that has a
 * panel twin is not copied back, because the twin is scaled from the tiled image and the kernel shows the twin; what changed
 * stays recorded and goes to the surface when something does read it (CPU access, eviction, the twin dropped or turned off).
 * Swipes copied ~11 MB per frame (run cycle-20261227T064533Z: 680 MB per 2 s at 32 commits/s).
 */
static int
smtl_tile_lazy_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_TILE_LAZY");

		on = e == NULL || e[0] != '0';
	}
	return on;
}
static unsigned long smtl_tile_lazy_skips, smtl_tile_lazy_late;	/* perf: copies left out at commit; late copies (CPU read, twin gone) */

/* M6 memory witness (FitnessWidget's 30 MB jetsam limit): footprint and malloc use at a named point, first 80 calls */
static void
smtl_memmark(const char *where)
{
	static int n;
	task_vm_info_data_t vi = { 0 };
	mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;
	malloc_statistics_t ms = { 0 };

	if (!smtl_memdiag_on() || n++ >= 80) {
		return;
	}
	(void)task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vn);
	malloc_zone_statistics(NULL, &ms);
	smtl_log("M6 mem: %s: KB footprint %llu internal %llu malloc in use %lu", where,
	    (unsigned long long)(vi.phys_footprint >> 10), (unsigned long long)(vi.internal >> 10),
	    (unsigned long)(ms.size_in_use >> 10));
	if (strcmp(where, "commit enter") == 0) {	/* which malloc zone grows */
		vm_address_t *zones = NULL;
		unsigned nz = 0;

		if (malloc_get_all_zones(mach_task_self(), NULL, &zones, &nz) == KERN_SUCCESS) {
			for (unsigned i = 0; i < nz && i < 8; i++) {
				malloc_zone_t *z = (malloc_zone_t *)zones[i];
				malloc_statistics_t zs = { 0 };

				malloc_zone_statistics(z, &zs);
				smtl_log("M6 mem:   zone %u %s: KB in use %lu, %u blocks, peak KB %lu", i,
				    z->zone_name ? z->zone_name : "?", (unsigned long)(zs.size_in_use >> 10), zs.blocks_in_use,
				    (unsigned long)(zs.max_size_in_use >> 10));
				if (i == 0 && z->introspect != NULL && z->introspect->enumerator != NULL) {
					smtl_big_n = 0;
					z->introspect->enumerator(mach_task_self(), NULL, MALLOC_PTR_IN_USE_RANGE_TYPE, (vm_address_t)z,
					    smtl_local_reader, smtl_big_rec);
				}
			}
		}
	}
}

/*
 * M5: bytes per pixel of the MTLPixelFormats CoreAnimation allocates on our device (run
 * cycle-20261207T014628Z asked for 23 R16Uint, 25 R16Float, 43 BGR5A1Unorm, 55 R32Float, 80 BGRA8Unorm
 * and 105 RG32Float). The textures are CPU memory, so only the row layout matters; 0 = not supported.
 */
static unsigned
smtl_format_bpp(NSUInteger fmt)
{
	if (fmt == 1 || (fmt >= 10 && fmt <= 14) || fmt == 253) {
		return 1;			/* A8 (CA's glyph and mask images), R8, Stencil8 */
	}
	if (fmt == 250) {
		return 2;			/* Depth16Unorm */
	}
	if (fmt >= 260 && fmt <= 262) {
		return 8;			/* Depth32Float_Stencil8, X32/X24_Stencil8 (MTLPixelFormat.h; chronod asks for 260) */
	}
	if ((fmt >= 20 && fmt <= 25) || (fmt >= 30 && fmt <= 34) || (fmt >= 40 && fmt <= 43)) {
		return 2;			/* R16, RG8, B5G6R5/A1BGR5/ABGR4/BGR5A1 */
	}
	if ((fmt >= 53 && fmt <= 55) || (fmt >= 60 && fmt <= 65) || (fmt >= 70 && fmt <= 74) ||
	    (fmt >= 80 && fmt <= 81) || (fmt >= 90 && fmt <= 94)) {
		return 4;			/* R32, RG16, RGBA8, BGRA8, RGB10A2/RG11B10/RGB9E5/BGR10A2 */
	}
	if ((fmt >= 103 && fmt <= 105) || (fmt >= 110 && fmt <= 115) || (fmt >= 252 && fmt <= 255)) {
		return 8;			/* RG32, RGBA16, depth/stencil */
	}
	if (fmt >= 123 && fmt <= 125) {
		return 16;			/* RGBA32 */
	}
	if (fmt == 550 || fmt == 551) {
		/*
		 * RGB10A8_2P_XR10 (+ _sRGB), private (metal2vulkan's RGB10A82PXR10, RESOURCE-ID.md). CoreAnimation builds its
		 * blur pipelines for 550 (downsample/narrow_blur, cycle-20261218T090219Z) while the intermediates it draws
		 * into are BGRA8; mapped like the XR formats to B8G8R8A8 (smtl_pixel_vk_format) instead of UNDEFINED.
		 */
		return 4;
	}
	if (fmt >= 552 && fmt <= 555) {
		/*
		 * BGRA10_XR / BGR10_XR (+ _sRGB), MTLPixelFormat.h. We have no extended-range formats: stored as BGRA8 (4 bytes,
		 * smtl_pixel_vk_format maps them to B8G8R8A8), losing only the range beyond 0..1. AegirPoster renders its
		 * offscreen passes in 555 (cycle-20261217T181604Z); its layers get BGRA8 through the userland pixxr dylib.
		 */
		return 4;
	}
	return 0;
}
/* M5: function names of an MTLB container (defined next to the CA pipeline helpers, used by SweetMTLLibrary). */
static NSArray<NSString *> *smtl_metallib_names(NSData *data);
static int smtl_pixel_vk_format(NSUInteger f);
static const uint32_t *ca_spv_vert_words(NSString *name);
static size_t ca_spv_vert_size(NSString *name);
static const uint32_t *ca_spv_frag_words(NSString *name);
static size_t ca_spv_frag_size(NSString *name);

#define SMTL_CLIENTS      "/usr/local/etc/sweetmetal-clients"
#define SMTL_DEFAULT_CLIENT "sweetmetaltest"

/* iOS 16.7 (20H392) _MTLDevice instance size; a different system gets a loud refusal. */
#define SMTL_MTLDEVICE_SIZE 528

static char smtl_owner_key;

/* The only per-device state. The runtime class cannot carry ivars (the base layout is private). */
@interface SweetOwner : NSObject {
@public
	uint64_t registry;
	struct sweet_vk vk;	/* stage M2: instance/device/queue/pool, opened lazily for allowed clients */
	int vk_ok;
}
@end
@implementation SweetOwner
@end

static uint64_t
sweet_owner_registry(id self)
{
	SweetOwner *owner = (SweetOwner *)objc_getAssociatedObject(self, &smtl_owner_key);

	return owner != nil ? owner->registry : 0;
}

static struct sweet_vk *
sweet_device_vk(id self)
{
	SweetOwner *owner = (SweetOwner *)objc_getAssociatedObject(self, &smtl_owner_key);

	return (owner != NULL && owner->vk_ok) ? &owner->vk : NULL;
}

/*
 * Method donor for selectors stage M0 does not implement. Metal and its protocols supply the
 * exact type encoding, so a forwarded call returns zeroes of the documented shape instead of
 * running an inherited implementation against an uninitialised private base object.
 */
/*
 * Call tracer (diagnostic, 2026-12-17): for the processes named in /usr/local/etc/sweetmetal-trace every method of
 * our Metal classes is routed through forwardInvocation: (original kept as smtlT_<name>), and the first 3 calls of
 * each selector are logged ("trace N sel on Class"), 3000 lines at most. Used to see where CoreAnimation stops
 * before encoding its first frame. Off unless the file names the process.
 */
static int smtl_trace_on;

static void
smtl_trace_note(SEL sel, id obj)
{
	static os_unfair_lock lk = OS_UNFAIR_LOCK_INIT;
	static CFMutableDictionaryRef counts;
	static unsigned total;
	uintptr_t n;

	os_unfair_lock_lock(&lk);
	if (counts == NULL) {
		counts = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
	}
	n = (uintptr_t)CFDictionaryGetValue(counts, sel) + 1;
	CFDictionarySetValue(counts, sel, (const void *)n);
	if (n <= 3 && total < 3000) {
		total++;
		os_unfair_lock_unlock(&lk);
		smtl_log("trace %lu %s on %s", (unsigned long)n, sel_getName(sel), object_getClassName(obj));
		return;
	}
	os_unfair_lock_unlock(&lk);
}

static void
smtl_trace_class(Class cls)
{
	static const char *skip[] = { "forwardInvocation:", "methodSignatureForSelector:", "respondsToSelector:", "retain",
		"release", "autorelease", "dealloc", "retainCount", "class", "isKindOfClass:", "isMemberOfClass:",
		"conformsToProtocol:", "hash", "isEqual:", "self", "zone", "_tryRetain", "_isDeallocating",
		"allowsWeakReference", "retainWeakReference", "description", "debugDescription", "superclass", "isProxy",
		"init", "allocWithZone:", "copyWithZone:", "copy", "performSelector:", NULL };
	unsigned count = 0;
	Method *methods;

	if (cls == Nil) {
		return;
	}
	methods = class_copyMethodList(cls, &count);
	for (unsigned i = 0; i < count; i++) {
		SEL sel = method_getName(methods[i]);
		const char *name = sel_getName(sel);
		IMP imp = method_getImplementation(methods[i]);
		char tn[256];
		int skipped = strncmp(name, ".cxx_", 5) == 0 || strncmp(name, "smtlT_", 6) == 0 ||
		    imp == (IMP)_objc_msgForward;

		/* NSObject's own methods stay untouched: forwarding itself uses some of them (forwardingTargetForSelector:) */
		skipped = skipped || class_getInstanceMethod([NSObject class], sel) != NULL;
		for (unsigned k = 0; !skipped && skip[k] != NULL; k++) {
			skipped = strcmp(name, skip[k]) == 0;
		}
		if (skipped) {
			continue;
		}
		snprintf(tn, sizeof(tn), "smtlT_%s", name);
		if (class_addMethod(cls, sel_registerName(tn), imp, method_getTypeEncoding(methods[i]))) {
			method_setImplementation(methods[i], (IMP)_objc_msgForward);
		}
	}
	free(methods);
}

static int
smtl_trace_wanted(void)
{
	char buf[512];
	const char *me = getprogname();
	int fd = open("/usr/local/etc/sweetmetal-trace", O_RDONLY), n;

	if (fd < 0 || me == NULL) {
		if (fd >= 0) {
			close(fd);
		}
		return 0;
	}
	n = (int)read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0) {
		return 0;
	}
	buf[n] = 0;
	for (char *save = NULL, *t = strtok_r(buf, "\n", &save); t != NULL; t = strtok_r(NULL, "\n", &save)) {
		if (strcmp(t, me) == 0) {
			return 1;
		}
	}
	return 0;
}

@interface SweetForward : NSObject
- (NSMethodSignature *)smtlProtocolSignature:(SEL)sel;
@end

static int smtl_buffer_quiet;	/* M6: no log line for the per-draw setBytes buffers */

@implementation SweetForward

/*
 * Selectors CA calls on every command buffer and encoder that we had no method for: each went through
 * methodSignatureForSelector's walk over every protocol of the process and an NSInvocation. The kernel PC sampler
 * (run cycle-20261218T173656Z, sweetpcsamp=2) put ~75% of backboardd's render thread in objc protocol lookups
 * (DenseMap<const char *, Protocol *>, StringHashTable::tryGetIndex, protocol_getMethod) while the user swiped;
 * "unsupported protectionOptions on SweetMTLCommandBuffer" reached its 1000th log line. Answered here with the
 * value forwarding returned (0 / nothing).
 */
- (NSUInteger)protectionOptions { return 0; }
- (void)setProtectionOptions:(NSUInteger)options { (void)options; }
- (void)setLabel:(NSString *)l { (void)l; }

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel
{
	Method method = class_getInstanceMethod(object_getClass(self), sel);
	/* the protocol walk below, once per selector: its answer does not change */
	static NSMutableDictionary *cache;
	static os_unfair_lock cache_lock = OS_UNFAIR_LOCK_INIT;
	NSValue *key = [NSValue valueWithPointer:sel];
	NSMethodSignature *hit;

	if (method != NULL) {
		return [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
	}
	os_unfair_lock_lock(&cache_lock);
	hit = [[cache objectForKey:key] retain];
	os_unfair_lock_unlock(&cache_lock);
	if (hit != nil) {
		return [hit autorelease];
	}
	hit = [self smtlProtocolSignature:sel];
	os_unfair_lock_lock(&cache_lock);
	if (cache == nil) {
		cache = [[NSMutableDictionary alloc] init];
	}
	[cache setObject:hit forKey:key];
	os_unfair_lock_unlock(&cache_lock);
	return hit;
}

- (NSMethodSignature *)smtlProtocolSignature:(SEL)sel
{
	{
		unsigned count = 0;
		Protocol *__unsafe_unretained *protocols = objc_copyProtocolList(&count);
		const char *types = NULL;

		for (unsigned i = 0; i < count && types == NULL; i++) {
			for (int required = 0; required < 2 && types == NULL; required++) {
				types = protocol_getMethodDescription(protocols[i], sel, required, YES).types;
			}
		}
		free(protocols);
		if (types != NULL) {
			return [NSMethodSignature signatureWithObjCTypes:types];
		}
	}
	return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}

/*
 * Diagnostic (2026-12-17): CoreAnimation sets up its whole Metal renderer on our device and then never encodes a
 * frame, without calling anything we forward. Log the respondsToSelector: questions we answer NO (60 per process),
 * the likely place where it decides against Metal. Copied onto the device class too (sweet_copy_methods).
 */
- (BOOL)respondsToSelector:(SEL)sel
{
	static unsigned logged;
	BOOL r = class_respondsToSelector(object_getClass(self), sel);

	if (!r && logged < 60) {
		logged++;
		smtl_log("respondsToSelector %s on %s -> NO", sel_getName(sel), object_getClassName(self));
	}
	return r;
}

- (void)forwardInvocation:(NSInvocation *)invocation
{
	NSUInteger size = invocation.methodSignature.methodReturnLength;

	if (smtl_trace_on) {	/* traced method: log, then run the original under its smtlT_ name */
		char tn[256];
		SEL tsel;

		snprintf(tn, sizeof(tn), "smtlT_%s", sel_getName(invocation.selector));
		tsel = sel_registerName(tn);
		if (class_respondsToSelector(object_getClass(self), tsel)) {
			smtl_trace_note(invocation.selector, self);
			invocation.selector = tsel;
			[invocation invoke];
			return;
		}
	}

	smtl_log("unsupported %s on %s", sel_getName(invocation.selector), object_getClassName(self));
	if (size != 0) {
		void *zero = calloc(1, size);
		if (zero != NULL) {
			[invocation setReturnValue:zero];
			free(zero);
		}
	}
}

@end

/*
 * Stage M2 objects: buffer, command queue, command buffer and blit encoder over Vulkan. They are
 * plain NSObject subclasses that declare the public MTL protocols; private selectors fall through
 * SweetForward (log + zero), so no private Metal base class is needed for the transfer path.
 */

@interface SweetMTLBuffer : SweetForward <MTLBuffer> {
@public
	uint64_t gpu_address;		/* M5: VkBuffer device address, 0 when the backend has none */
	struct sweet_vk *vk;
	id dev;
	NSString *label;
	VkBuffer buf;
	VkDeviceMemory mem;
	void *map;
	NSUInteger length;
	NSUInteger options;
	/* M7: newBufferWithBytesNoCopy: the client's memory is the buffer's contents; the VkBuffer gets a copy of it
	 * when a command buffer that uses it is replayed (syncClient). CA keeps its vertex data so. */
	void *client;
	void (^client_free)(void *, NSUInteger);
	unsigned client_gen;		/* the commit generation of the last copy */
}
- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v length:(NSUInteger)len
    options:(NSUInteger)opts bytes:(const void *)bytes;
- (void)syncClient:(unsigned)gen;
@end

@interface SweetMTLQueue : SweetForward <MTLCommandQueue> {
	struct sweet_vk *vk;
	id dev;
	NSString *label;
}
- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v;
@end

/* CA (backboardd) sets these private _MTLCommandQueue properties when it wires a queue to IOGPU; we have no
 * IOGPU submission path, so accept and log once (M5 probe). */
@interface SweetMTLQueue (Private)
- (void)setSubmissionQueue:(id)q;
- (void)setCompletionQueue:(id)q;
@end

/* M5: an MTLSamplerState over a VkSampler (CA/apps create these before binding textures). */
@interface SweetMTLSamplerState : SweetForward <MTLSamplerState> {
@public
	id dev;
	VkSampler vk_sampler;
	NSString *label;
	uint32_t word;			/* M7: metal2vulkan's SamplerWord of the descriptor (RESOURCE-ID.md "The sampler word") */
}
- (id)initWithDevice:(id)d sampler:(VkSampler)s;
@end

@class SweetMTLBlitEncoder;

/* M5: CA allocates through an MTLHeap (newHeapWithDescriptor:). The heaps here are virtual: every buffer or
 * texture allocated from one comes from the device, which is what the Metal object identity needs. */
@interface SweetMTLHeap : SweetForward <MTLHeap> {
@public
	id dev;
	NSUInteger heap_size;
	NSUInteger used;
}
- (id)initWithDevice:(id)d size:(NSUInteger)size;
@end
@class SweetMTLComputeEncoder;
@class SweetMTLRenderEncoder;

@interface SweetMTLTexture : SweetForward <MTLTexture> {
@public
	id dev;
	NSString *label;
	NSUInteger w;
	NSUInteger h;
	NSUInteger pixel_format;
	NSUInteger usage;
	uint8_t *pixels;
	NSUInteger bpr;		/* row stride of `pixels` (an IOSurface's may be padded) */
	unsigned bpp;		/* bytes per pixel of `pixel_format` (M5: CA uses 1/2/4/8/16 bytes) */
	int owns_pixels;	/* 0: `pixels` is an IOSurface's base address */
	struct sweet_vk_tex gpu;	/* M5: the VkImage + staging buffer, created on first GPU use */
	int gpu_ready;
	int gpu_attempted;
	int gpu_clean;		/* the image holds the current `pixels` */
	int cpu_stale;		/* `pixels` is older than the image (a pass wrote it, nobody read it back yet) */
	int gpu_direct;		/* the image lies in the IOSurface's own memory (sweet_vk_tex_import): no copies */
	/* gpu.tiled: what passes changed since the surface was last brought up to date (smtl_tile_flush), x0 >= x1 = nothing */
	uint32_t tile_x0, tile_y0, tile_x1, tile_y1;
	int tile_listed;
	uint64_t surface_size;	/* IOSurfaceGetAllocSize of surface_id, for the import */
	NSUInteger storage_mode;	/* the descriptor's MTLStorageMode, reported back (chronod asks) */
	unsigned surface_id;		/* M7: the IOSurface it wraps (0 = none), for the pass witness */
	unsigned levels;		/* the descriptor's mipmapLevelCount (0 = 1) */
	unsigned purge_state;		/* MTLPurgeableState last set: 2 non-volatile, 3 volatile, 4 empty */
	int in_volatile;		/* listed in smtl_volatile (see smtl_purge_volatile) */
	int smtl_tex_counted;		/* counted in smtl_tex_live */
	int in_resident;		/* listed in smtl_resident (see smtl_evict) */
	int rr_watch;			/* SMTL_PERF: log this texture's retains and releases (smtl_rr_note) */
	uint64_t last_use;		/* CLOCK_MONOTONIC ns of the last gpuTexture */
}
- (id)initWithDevice:(id)d width:(NSUInteger)width height:(NSUInteger)height
    format:(NSUInteger)format;
- (id)initWithDevice:(id)d width:(NSUInteger)width height:(NSUInteger)height
    format:(NSUInteger)format base:(void *)base bytesPerRow:(NSUInteger)bytes_per_row;
- (unsigned)bytesPerPixel;
- (struct sweet_vk_tex *)gpuTexture;
- (int)syncToGpu;
- (void)syncFromGpu;
- (void)syncFromGpuX:(uint32_t)x y:(uint32_t)y w:(uint32_t)rw h:(uint32_t)rh;
- (void)syncCpu;
- (void)gpuDrew;
@end

@interface SweetMTLRenderPipeline : SweetForward <MTLRenderPipelineState> {
@public
	id dev;
	NSString *label;
	NSString *vertex_name;
	NSString *fragment_name;
	VkPipeline vk_pipeline;		/* M5: built from CA's translated SPIR-V; VK_NULL_HANDLE for the M4 test pipeline */
	VkPipelineLayout vk_layout;
	VkRenderPass vk_pass;
	/* M5 draw path: what the pipeline was built from, so a variant per primitive topology can be made. */
	struct ca_vertex_attr attr[16];
	unsigned attr_count;
	struct ca_vertex_buf vb[8];
	unsigned vb_count;
	int vk_format, blend, src_factor, dst_factor;
	int base_topology;		/* the VkPrimitiveTopology vk_pipeline was built with */
	int tile_fetch;			/* built with the tile image form of its fetch module (SMTL_FETCH_TILE) */
	VkPipeline vk_var[6];		/* variants per VkPrimitiveTopology 0..5, built on first use */
	/* M6: an app pipeline (from a .pipelinelib): buffer-argument layout, its own SPIR-V, alpha factors */
	int app, src_alpha, dst_alpha;
	const uint32_t *app_v, *app_f;
	unsigned app_vsz, app_fsz;
	const struct ca_var_entry *var;	/* M7: a specialised CA pair: push fields per metal2vulkan's identity domains */
}
- (id)initWithDevice:(id)d vertex:(NSString *)v fragment:(NSString *)f;
- (void)setVk:(VkPipeline)p layout:(VkPipelineLayout)l pass:(VkRenderPass)rp;
- (VkPipeline)vkPipelineForTopology:(int)topology push:(const void *)push len:(unsigned)len;
@end

@interface SweetMTLFunction : SweetForward <MTLFunction> {
@public
	struct sweet_vk *vk;
	id dev;
	NSString *name;
	NSString *label;
	uint64_t fc_hash;		/* M7: hash of the function-constant values it was specialised with */
	int fc_set;
}
- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v name:(NSString *)n;
@end

@interface SweetMTLLibrary : SweetForward <MTLLibrary> {
	struct sweet_vk *vk;
	id dev;
	NSString *label;
	NSString *path;		/* M5: the metallib CA asked for (logged on function lookup) */
	NSArray *names;		/* M5: that metallib's function names, parsed from the MTLB container */
}
- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v;
- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v path:(NSString *)p;
@end

@interface SweetMTLComputePipeline : SweetForward <MTLComputePipelineState> {
@public
	struct sweet_vk *vk;
	id dev;
	NSString *label;
	struct sweet_vk_compute compute;
	int created;
}
- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v;
@end

static unsigned long smtl_perf_passes;	/* SMTL_PERF: CA passes that drew (see smtl_perf_commit) */
static unsigned smtl_volatile_n;	/* purgeable textures, see smtl_purge_volatile */
static volatile int smtl_tex_live, smtl_tex_big_live;	/* SMTL_PERF: SweetMTLTextures alive (big: >= 1 Mpx) */
static volatile int smtl_cb_live;	/* SMTL_PERF: SweetMTLCommandBuffers alive */
static int smtl_perf_on(void);

/*
 * SMTL_PERF: who asks for the big own-memory textures that stay alive (run cycle-20261218T191035Z: textures
 * alive 182 -> 374, 10 -> 22 of 1 Mpx or more, none given back). The first 24 are logged with the return
 * addresses of their callers as image+offset, to be resolved against the shared cache offline.
 */
/*
 * SMTL_PERF retain witness: CA's textures only ever grow (run cycle-20261218T202639Z: 6 -> 1313 alive, 3 -> 65 of
 * 1 Mpx or more, no fall), and with their GPU images evicted their CPU pixels drove backboardd into paging until
 * the UI froze. Big textures number 6, 7 and 8 log each retain and release with the callers (image+offset), 60 lines
 * each at most, to name who keeps them.
 */
static void
smtl_rr_note(void *obj, const char *what, unsigned long rc)
{
	static int lines;
	void *pcs[10];
	char line[700];
	int k, o;

	if (lines >= 180) {
		return;
	}
	lines++;
	k = backtrace(pcs, 10);
	o = snprintf(line, sizeof(line), "perf rr %p %s -> %lu from:", obj, what, rc);
	for (int i = 2; i < k && o > 0 && o < (int)sizeof(line) - 80; i++) {
		Dl_info di;

		if (dladdr(pcs[i], &di) != 0 && di.dli_fname != NULL) {
			const char *nm = strrchr(di.dli_fname, '/') != NULL ? strrchr(di.dli_fname, '/') + 1 : di.dli_fname;

			o += snprintf(line + o, sizeof(line) - o, " %s+0x%lx", nm,
			    (unsigned long)((uintptr_t)pcs[i] - (uintptr_t)di.dli_fbase));
		}
	}
	smtl_log("%s", line);
}

static int smtl_big_seen;

/*
 * SMTL_PERF: the big textures alive, to see whether the ones CA no longer uses are still held by more than one
 * owner (the retain witness above was spent on a live one). Logged every 2 s with the perf memory line.
 */
#define SMTL_BIG_MAX 4096
static void *smtl_big[SMTL_BIG_MAX];
static unsigned smtl_big_n;
static os_unfair_lock smtl_big_lock = OS_UNFAIR_LOCK_INIT;

static void
smtl_big_texture_witness(unsigned long w, unsigned long h)
{
	static int n;
	void *pcs[14];
	char line[900];
	int k, o;

	if (!smtl_perf_on() || n >= 24) {
		return;
	}
	n++;
	k = backtrace(pcs, 14);
	o = snprintf(line, sizeof(line), "perf big texture %d %lux%lu from:", n, w, h);
	for (int i = 2; i < k && o > 0 && o < (int)sizeof(line) - 80; i++) {
		Dl_info di;
		const char *nm = "?";

		if (dladdr(pcs[i], &di) != 0 && di.dli_fname != NULL) {
			nm = strrchr(di.dli_fname, '/') != NULL ? strrchr(di.dli_fname, '/') + 1 : di.dli_fname;
			o += snprintf(line + o, sizeof(line) - o, " %s+0x%lx", nm,
			    (unsigned long)((uintptr_t)pcs[i] - (uintptr_t)di.dli_fbase));
		} else {
			o += snprintf(line + o, sizeof(line) - o, " %p", pcs[i]);
		}
	}
	smtl_log("%s", line);
}

/*
 * SMTL_PERF: who reads big textures back from the GPU. Downloads cost 245 ms for 84 MB in one 7.7 s window and up to
 * 127 MB per 2 s while animating, with no eviction read-backs (run cycle-20261221T062748Z, user saw hangs). The first
 * 40 whole-texture downloads of 1 MB or more log their caller.
 */
static void
smtl_download_witness(unsigned long w, unsigned long h, unsigned bpp)
{
	static int n;
	void *pcs[12];
	char line[900];
	int k, o;

	if (!smtl_perf_on() || n >= 40 || w * h * bpp < (1ul << 20)) {
		return;
	}
	n++;
	k = backtrace(pcs, 12);
	o = snprintf(line, sizeof(line), "perf download %d %lux%lu from:", n, w, h);
	for (int i = 1; i < k && o > 0 && o < (int)sizeof(line) - 80; i++) {
		Dl_info di;

		if (dladdr(pcs[i], &di) != 0 && di.dli_fname != NULL) {
			const char *nm = strrchr(di.dli_fname, '/') != NULL ? strrchr(di.dli_fname, '/') + 1 : di.dli_fname;

			o += snprintf(line + o, sizeof(line) - o, " %s+0x%lx", nm,
			    (unsigned long)((uintptr_t)pcs[i] - (uintptr_t)di.dli_fbase));
		} else {
			o += snprintf(line + o, sizeof(line) - o, " %p", pcs[i]);
		}
	}
	smtl_log("%s", line);
}
static unsigned long smtl_purge_calls[5], smtl_purged, smtl_purged_mib;
static unsigned smtl_resident_n;	/* own-memory textures with a GPU image, see smtl_evict */
static unsigned long smtl_evicted, smtl_evicted_mib, smtl_evict_readbacks;
static uint64_t smtl_perf_now(void);
static int smtl_abl_skip(const char *fname, unsigned long long fhash, int clear, uint64_t px);
static int smtl_fstat_on(void);
static void smtl_fstat_note(const char *fname, unsigned long long fhash, uint64_t px);
static int smtl_perf_draws_on(void);
static int smtl_perf_gpu_on(void);
static void smtl_twin_note(id target);
static void smtl_twin_flush(struct sweet_vk *vk);
static void smtl_pixprobe(void);
static void smtl_tile_note(id tex, uint32_t x, uint32_t y, uint32_t w, uint32_t h);
static void smtl_tile_push(struct sweet_vk *vk, id tex);
static void smtl_tile_flush(struct sweet_vk *vk);
static unsigned long smtl_twin_blits, smtl_twin_blit_ns;	/* SMTL_PERF: panel twin scaling (smtl_twin_flush) */
static uint32_t smtl_perf_draw_note(const char *frag, unsigned long long fhash, unsigned level, unsigned w, unsigned h, int fetch,
    uint64_t ns, uint64_t area, const struct ca_draw *cd);

/* M5: one recorded CA draw: the encoder's state at the draw call. */
#define SMTL_MAX_DRAWS 512	/* M7: CA's compositor fills 64 in many passes (run cycle-20261217T234506Z) */
struct smtl_draw {
	id pipeline;
	int type;
	NSUInteger vertex_count;
	NSUInteger index_count;
	NSUInteger index_type;
	id ibo;
	NSUInteger ibo_offset;
	float viewport[4];
	NSUInteger scissor[4];
	id vb[8];
	NSUInteger vboff[8];
	unsigned vb_count;
	id tex[16];
	unsigned tex_count;
	uint8_t push[256];
	unsigned push_len;
	/* M7: a specialised pair's samplers (element 1 + slot), its constexpr samplers (elements 31, 30) and whether
	 * it reads color attachment 0 (framebuffer fetch: sampled-image element 30) */
	VkSampler smp[16];
	uint32_t cx[SWEET_VK_CA_CX];
	unsigned cx_count;
	int fetch;
	int var;
	/* M6: buffer arguments of an app pipeline: index b = vertex buffer b (0..7) / fragment buffer b-16 */
	id sb[24];
	NSUInteger sboff[24];
	uint32_t sb_mask;
};

/* SMTL_CA_VDUMP=<fragment hash hex> (diagnostic): for the first 16 draws of pairs with that fragment variant, log
 * the pipeline's vertex attributes and the first 6 indices with the vertices they name (each bound attribute
 * decoded as floats/halfs). The Control Center sliders' backdrop draw (fixed_frag 9973a205518c408b) computes its
 * continuous-corner coverage from texcoord1 (location 2) and leaves the corners unclipped (runs
 * cycle-20261218T145630Z: red, then white with another wallpaper); this shows what texcoord1 carries. */
static float
smtl_half(uint16_t h)
{
	uint32_t sign = (uint32_t)(h >> 15) << 31, e = (h >> 10) & 31, m = h & 1023, f;

	if (e == 0) {
		return (h >> 15 ? -1.0f : 1.0f) * (float)m / 16777216.0f;
	}
	if (e == 31) {
		f = sign | 0x7f800000u | (m << 13);
	} else {
		f = sign | ((e + 112) << 23) | (m << 13);
	}
	float r;
	memcpy(&r, &f, 4);
	return r;
}

static id smtl_ring;	/* M7: the bytes ring (defined with smtl_ring_base below) */

/* the CPU address of a pushed buffer field (device address less 2^31, per varPush): the bytes ring or a bound
 * buffer the draw retained; NULL when neither holds it */
static const uint8_t *
smtl_vdump_cpu(const struct smtl_draw *dr, unsigned off, size_t want)
{
	uint64_t q, a;
	SweetMTLBuffer *r = (SweetMTLBuffer *)smtl_ring;

	if (off + 8 > sizeof(dr->push)) {
		return NULL;
	}
	memcpy(&q, dr->push + off, 8);
	a = q + 0x80000000ull;
	if ([r isKindOfClass:[SweetMTLBuffer class]] && r->gpu_address && r->map && a >= r->gpu_address &&
	    a + want <= r->gpu_address + r->length) {
		return (const uint8_t *)r->map + (a - r->gpu_address);
	}
	for (unsigned k = 0; k < 24; k++) {
		SweetMTLBuffer *b = (SweetMTLBuffer *)dr->sb[k];

		if ([b isKindOfClass:[SweetMTLBuffer class]] && b->gpu_address && b->map && a >= b->gpu_address &&
		    a + want <= b->gpu_address + b->length) {
			return (const uint8_t *)b->map + (a - b->gpu_address);
		}
	}
	return NULL;
}

static void
smtl_vdump(SweetMTLRenderPipeline *p, const struct smtl_draw *dr)
{
	static int on = -1;
	static unsigned long long want;
	static unsigned dumps, vw, vh;
	char line[384];
	size_t o;

	if (on < 0) {
		const char *e = getenv("SMTL_CA_VDUMP");

		/* hash[:W:H]: W x H filters on the texture in slot 3 (default 207x459, the slider backdrop copy) */
		on = e != NULL && sscanf(e, "%llx", &want) == 1;
		if (on && sscanf(e, "%*llx%*[^0-9]%u%*[^0-9]%u", &vw, &vh) != 2) {
			vw = 207;
			vh = 459;
		}
		smtl_log("vdump: %s %016llx tex3 %ux%u", on ? "on" : "off", want, vw, vh);
	}
	if (!on || dumps >= 40 || p->var == NULL || (unsigned long long)p->var->fhash != want) {
		return;
	}
	{
		/* only the slider backdrops: their copy is 207x459 (run cycle-20261218T151457Z); home screen icons
		 * use the same pair and used up the dumps before the Control Center opened */
		SweetMTLTexture *t3 = (SweetMTLTexture *)dr->tex[3];

		if (![t3 isKindOfClass:[SweetMTLTexture class]] || t3->w != vw || t3->h != vh) {
			return;
		}
	}
	dumps++;
	o = (size_t)snprintf(line, sizeof(line), "vdump %u: %s %016llx, %u attrs:", dumps,
	    p->vertex_name != nil ? [p->vertex_name UTF8String] : "?", (unsigned long long)p->var->vhash, p->attr_count);
	for (unsigned a = 0; a < p->attr_count && o < sizeof(line) - 40; a++) {
		o += (size_t)snprintf(line + o, sizeof(line) - o, " [loc %d vkfmt %d off %u buf %u]", p->attr[a].location,
		    p->attr[a].vk_format, p->attr[a].offset, p->attr[a].buffer);
	}
	o += (size_t)snprintf(line + o, sizeof(line) - o, " type %d count %lu idx %lu", dr->type,
	    (unsigned long)dr->vertex_count, (unsigned long)dr->index_count);
	smtl_log("%s", line);
	{
		/* the push words and the head of each pushed buffer field (the corner shape's parameters come from
		 * fragment buffer 1: v4 at 0, clamp bounds at 112) */
		o = (size_t)snprintf(line, sizeof(line), "vdump %u: push", dumps);
		for (unsigned w = 0; w < 28 && o < sizeof(line) - 12; w++) {
			o += (size_t)snprintf(line + o, sizeof(line) - o, " %08x", ((const uint32_t *)dr->push)[w]);
		}
		smtl_log("%s", line);
		for (unsigned f = 0; f < p->var->field_count; f++) {
			const struct ca_var_field *fl = &p->var->fields[f];
			const float *fb;

			if (fl->kind != 0 || fl->cls != 0 || (fb = (const float *)smtl_vdump_cpu(dr, fl->offset, 128)) == NULL) {
				continue;
			}
			o = (size_t)snprintf(line, sizeof(line), "vdump %u: stage %u buffer %u:", dumps, fl->stage, fl->index);
			for (unsigned w = 0; w < 32 && o < sizeof(line) - 14; w++) {
				o += (size_t)snprintf(line + o, sizeof(line) - o, " %g", fb[w]);
			}
			smtl_log("%s", line);
		}
	}
	for (unsigned n = 0; n < 16; n++) {
		unsigned v = n;

		o = (size_t)snprintf(line, sizeof(line), "vdump %u: vertex %u:", dumps, v);
		for (unsigned a = 0; a < p->attr_count && o < sizeof(line) - 60; a++) {
			unsigned bi = p->attr[a].buffer, stride = p->vb[bi < 8 ? bi : 0].stride;
			SweetMTLBuffer *b = bi < 8 ? (SweetMTLBuffer *)dr->vb[bi] : nil;
			size_t at;

			if (![b isKindOfClass:[SweetMTLBuffer class]] || b->map == NULL) {
				o += (size_t)snprintf(line + o, sizeof(line) - o, " L%d=nobuf", p->attr[a].location);
				continue;
			}
			at = dr->vboff[bi] + (size_t)v * stride + p->attr[a].offset;
			if (at + 16 > b->length) {
				o += (size_t)snprintf(line + o, sizeof(line) - o, " L%d=oob", p->attr[a].location);
				continue;
			}
			const uint8_t *q = (const uint8_t *)b->map + at;
			const float *f = (const float *)q;
			const uint16_t *h = (const uint16_t *)q;

			switch (p->attr[a].vk_format) {
			case 109: /* R32G32B32A32_SFLOAT */
				o += (size_t)snprintf(line + o, sizeof(line) - o, " L%d=(%g %g %g %g)", p->attr[a].location, f[0], f[1], f[2], f[3]);
				break;
			case 103: /* R32G32_SFLOAT */
				o += (size_t)snprintf(line + o, sizeof(line) - o, " L%d=(%g %g)", p->attr[a].location, f[0], f[1]);
				break;
			case 97: /* R16G16B16A16_SFLOAT */
				o += (size_t)snprintf(line + o, sizeof(line) - o, " L%d=h(%g %g %g %g)", p->attr[a].location,
				    smtl_half(h[0]), smtl_half(h[1]), smtl_half(h[2]), smtl_half(h[3]));
				break;
			case 83: /* R16G16_SFLOAT */
				o += (size_t)snprintf(line + o, sizeof(line) - o, " L%d=h(%g %g)", p->attr[a].location,
				    smtl_half(h[0]), smtl_half(h[1]));
				break;
			default:
				o += (size_t)snprintf(line + o, sizeof(line) - o, " L%d=raw(%08x %08x)", p->attr[a].location,
				    ((const uint32_t *)q)[0], ((const uint32_t *)q)[1]);
				break;
			}
		}
		smtl_log("%s", line);
	}
}

/*
 * SMTL_FETCH_TILE=1: the fragment module a variant pipeline is built with. A fetch variant (FetchedColor push field)
 * takes its tile image form (ca_var_tile.h) when the device enabled VK_EXT_shader_tile_image; its draws then skip the
 * fetch copy (cd.fetch 0).
 */
static const uint32_t *
smtl_var_frag(struct sweet_vk *vk, const struct ca_var_entry *var, unsigned *size, int *tile)
{
	*size = var->fsz;
	*tile = 0;
	if (vk != NULL && vk->tile_image) {
		for (unsigned i = 0; i < sizeof(ca_var_tile) / sizeof(ca_var_tile[0]); i++) {
			if (ca_var_tile[i].orig == var->fw && ca_var_tile[i].tw != NULL) {
				*size = ca_var_tile[i].tsz;
				*tile = 1;
				return ca_var_tile[i].tw;
			}
		}
	}
	return var->fw;
}

/*
 * Opaque cover (sweet_vk.c svk_pend_emit, SMTL_LOAD_SKIP): a draw without blending (CA's fragment variants never discard: none of the
 * 90 translated ones has OpKill / OpTerminateInvocation / OpDemoteToHelperInvocation) whose vertices form one axis-aligned
 * rectangle as two triangles that share a diagonal writes every pixel whose centre lies inside it. A 4-vertex strip
 * (0 1 2, 1 2 3) or a 6-vertex list (0 1 2, 3 4 5) only; each vertex must sit on a corner of the bounding box (0.01 px).
 */
static void
smtl_cover_test(struct ca_draw *cd, unsigned n, const float *qx, const float *qy, float x0, float y0, float x1, float y1,
    uint32_t tw, uint32_t th)
{
	static const unsigned strip[6] = { 0, 1, 2, 1, 2, 3 }, list[6] = { 0, 1, 2, 3, 4, 5 };
	const unsigned *tri = n == 4 && cd->topology == 4 ? strip : n == 6 && cd->topology == 3 ? list : NULL;
	unsigned corner[6], miss[2];
	float cx0, cy0, cx1, cy1;

	if (tri == NULL || !(x1 - x0 >= 1.0f) || !(y1 - y0 >= 1.0f)) {
		return;
	}
	for (unsigned i = 0; i < n; i++) {
		int ox = fabsf(qx[i] - x0) < 0.01f ? 0 : fabsf(qx[i] - x1) < 0.01f ? 1 : -1;
		int oy = fabsf(qy[i] - y0) < 0.01f ? 0 : fabsf(qy[i] - y1) < 0.01f ? 1 : -1;

		if (ox < 0 || oy < 0) {
			return;
		}
		corner[i] = (unsigned)ox | (unsigned)oy << 1;
	}
	for (unsigned t = 0; t < 2; t++) {
		unsigned a = corner[tri[3 * t]], b = corner[tri[3 * t + 1]], c = corner[tri[3 * t + 2]];

		if (a == b || b == c || a == c) {
			return;
		}
		miss[t] = 6 - a - b - c;	/* corners 0..3 sum to 6 */
	}
	if ((miss[0] ^ miss[1]) != 3) {	/* the two missing corners must be opposite: the triangles share a diagonal */
		return;
	}
	/* pixel i is drawn when x0 <= i + 0.5 < x1: i in [ceil(x0 - 0.5), ceil(x1 - 0.5)); 0.01 px inwards for rounding */
	cx0 = ceilf(x0 - 0.49f);
	cy0 = ceilf(y0 - 0.49f);
	cx1 = ceilf(x1 - 0.51f);
	cy1 = ceilf(y1 - 0.51f);
	cx0 = cx0 < 0 ? 0 : cx0;
	cy0 = cy0 < 0 ? 0 : cy0;
	cx1 = cx1 > (float)tw ? (float)tw : cx1;
	cy1 = cy1 > (float)th ? (float)th : cy1;
	if (!(cx1 > cx0) || !(cy1 > cy0)) {
		return;
	}
	cd->cover = 1;
	cd->cover_x0 = (uint32_t)cx0;
	cd->cover_y0 = (uint32_t)cy0;
	cd->cover_x1 = (uint32_t)cx1;
	cd->cover_y1 = (uint32_t)cy1;
}

/*
 * Vertex bounds (the framebuffer fetch copy and, since the scissor cut, every CA draw's render area): the target
 * rectangle a CA fixed_vert draw can cover, from its vertices on the CPU. CA's fixed_vert_* take a float4 (or float2) pixel position at location 0 and a float4x4 (column-major) in vertex
 * buffer field 2 that maps it to clip space (vdump, run cycle-20261218T145630Z: 2/1125, -2/2436, -1, 1 for a
 * 1125x2436 target). Clip to pixels through the Metal viewport (y down). 0 when anything does not fit that shape:
 * the copy then covers the whole scissor as before. SMTL_FETCH_BOUNDS=0 turns it off.
 */
static int
smtl_fetch_bounds(SweetMTLRenderPipeline *p, const struct smtl_draw *dr, struct ca_draw *cd)
{
	static int on = -1;
	const float *m = NULL;
	const struct ca_vertex_attr *pos = NULL;
	SweetMTLBuffer *vbuf, *ibuf = nil;
	unsigned stride, n;
	float x0 = 1e30f, y0 = 1e30f, x1 = -1e30f, y1 = -1e30f;
	float qx[6], qy[6];	/* the pixel positions of a quad's vertices, for the opaque cover test */
	uint32_t tw, th;

	cd->cover = 0;
	if (on < 0) {
		const char *e = getenv("SMTL_FETCH_BOUNDS");

		on = e == NULL || *e != '0';
	}
	if (!on || p->var == NULL || p->vertex_name == nil || ![p->vertex_name hasPrefix:@"fixed_vert"]) {
		return 0;
	}
	for (unsigned f = 0; f < p->var->field_count; f++) {
		const struct ca_var_field *fl = &p->var->fields[f];

		if (fl->kind == 0 && fl->cls == 0 && fl->stage == 0 && fl->index == 2) {
			m = (const float *)smtl_vdump_cpu(dr, fl->offset, 64);
			break;
		}
	}
	for (unsigned a = 0; a < p->attr_count; a++) {
		if (p->attr[a].location == 0) {
			pos = &p->attr[a];
		}
	}
	if (m == NULL || pos == NULL || (pos->vk_format != 109 && pos->vk_format != 103) || pos->buffer >= 8) {
		return 0;
	}
	vbuf = (SweetMTLBuffer *)dr->vb[pos->buffer];
	stride = p->vb[pos->buffer].stride;
	if (![vbuf isKindOfClass:[SweetMTLBuffer class]] || vbuf->map == NULL || stride == 0) {
		return 0;
	}
	n = (unsigned)(dr->index_count ? dr->index_count : dr->vertex_count);
	if (n == 0 || n > 4096) {
		return 0;
	}
	if (dr->index_count) {
		ibuf = (SweetMTLBuffer *)dr->ibo;
		if (![ibuf isKindOfClass:[SweetMTLBuffer class]] || ibuf->map == NULL ||
		    dr->ibo_offset + (size_t)n * (dr->index_type == MTLIndexTypeUInt32 ? 4 : 2) > ibuf->length) {
			return 0;
		}
	}
	for (unsigned i = 0; i < n; i++) {
		size_t v = i, at;
		float in[4] = { 0, 0, 0, 1 }, c[4];

		if (ibuf != nil) {
			const uint8_t *q = (const uint8_t *)ibuf->map + dr->ibo_offset;

			v = dr->index_type == MTLIndexTypeUInt32 ? ((const uint32_t *)q)[i] : ((const uint16_t *)q)[i];
		}
		at = dr->vboff[pos->buffer] + v * stride + pos->offset;
		if (at + (pos->vk_format == 109 ? 16 : 8) > vbuf->length) {
			return 0;
		}
		memcpy(in, (const uint8_t *)vbuf->map + at, pos->vk_format == 109 ? 16 : 8);
		for (unsigned r = 0; r < 4; r++) {
			c[r] = m[r] * in[0] + m[4 + r] * in[1] + m[8 + r] * in[2] + m[12 + r] * in[3];
		}
		if (!(c[3] > 1e-6f) || c[0] != c[0] || c[1] != c[1]) {
			return 0;	/* behind the eye or NaN: no simple bound */
		}
		{
			float px = dr->viewport[0] + (c[0] / c[3] * 0.5f + 0.5f) * dr->viewport[2];
			float py = dr->viewport[1] + (0.5f - c[1] / c[3] * 0.5f) * dr->viewport[3];

			x0 = px < x0 ? px : x0;
			x1 = px > x1 ? px : x1;
			y0 = py < y0 ? py : y0;
			y1 = py > y1 ? py : y1;
			if (i < 6) {
				qx[i] = px;
				qy[i] = py;
			}
		}
	}
	tw = cd->target->width >> cd->target_level;
	th = cd->target->height >> cd->target_level;
	if (p->blend == 0) {
		smtl_cover_test(cd, n, qx, qy, x0, y0, x1, y1, tw, th);
	}
	/* 2 pixels of margin for rasterisation rounding; then clamp to the target */
	x0 -= 2.0f;
	y0 -= 2.0f;
	x1 += 2.0f;
	y1 += 2.0f;
	x0 = x0 < 0 ? 0 : x0;
	y0 = y0 < 0 ? 0 : y0;
	x1 = x1 > (float)tw ? (float)tw : x1;
	y1 = y1 > (float)th ? (float)th : y1;
	if (!(x1 > x0) || !(y1 > y0)) {
		cd->fetch_x = 0;
		cd->fetch_y = 0;
		cd->fetch_w = 1;	/* off the target: a 1x1 copy, harmless */
		cd->fetch_h = 1;
		return 1;
	}
	cd->fetch_x = (uint32_t)x0;
	cd->fetch_y = (uint32_t)y0;
	cd->fetch_w = (uint32_t)ceilf(x1) - cd->fetch_x;
	cd->fetch_h = (uint32_t)ceilf(y1) - cd->fetch_y;
	{
		static unsigned logs;

		if (logs++ < 12) {
			smtl_log("fetch bounds %u: %s + %s: %u,%u %ux%u of %ux%u (scissor %lu,%lu %lux%lu, %u vertices)", logs,
			    [p->vertex_name UTF8String], p->fragment_name != nil ? [p->fragment_name UTF8String] : "?", cd->fetch_x,
			    cd->fetch_y, cd->fetch_w, cd->fetch_h, tw, th, (unsigned long)dr->scissor[0], (unsigned long)dr->scissor[1],
			    (unsigned long)dr->scissor[2], (unsigned long)dr->scissor[3], n);
		}
	}
	return 1;
}

/* asynchronous commit end (see -commit): on by default, SMTL_ASYNC=0 turns it off */
static int
smtl_async_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_ASYNC");

		on = e == NULL || *e != '0';
		smtl_log("asynchronous commit end %s", on ? "on (SMTL_ASYNC=0 turns it off)" : "off");
	}
	return on;
}

static char smtl_complete_key;
static int smtl_trim_due;	/* an asynchronous commit skipped its trim: the next commit runs it before its GPU work */

/* the serial queue on which asynchronous commits complete (sweet_vk_settle, then the handlers) */
static dispatch_queue_t
smtl_complete_queue(void)
{
	static dispatch_queue_t q;
	static dispatch_once_t once;

	dispatch_once(&once, ^{
		q = dispatch_queue_create("SweetMetal.complete", DISPATCH_QUEUE_SERIAL);
		dispatch_queue_set_specific(q, &smtl_complete_key, &smtl_complete_key, NULL);
	});
	return q;
}

@interface SweetMTLCommandBuffer : SweetForward <MTLCommandBuffer> {
@public
	struct sweet_vk *vk;
	id dev;
	VkCommandBuffer cb;
	int recording;
	int committed;
	int completed;
	NSError *error;
	NSMutableArray *handlers;
	NSMutableArray *sched_handlers;	/* addScheduledHandler: (2026-12-26), called once the commit's GPU work is submitted */
	int scheduled;
	double gpu_t0, gpu_t1;		/* GPUStartTime / GPUEndTime: host time (s) at the commit's start and at its completion */
	NSString *label;
	id pipeline;
	id buffer;
	NSUInteger buffer_offset;
	MTLSize groups;
	MTLSize threads;
	int has_compute;
	id render_texture;
	id render_pipeline;
	float clear_color[4];
	int has_render;
	struct smtl_draw *draws;	/* M5: the CA draws of this buffer (SMTL_MAX_DRAWS) */
	unsigned draw_count;
	int render_load;		/* the pass keeps the attachment's content (MTLLoadActionLoad) */
	unsigned render_level;		/* the colour attachment's mip level */
}
- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v;
@end

@interface SweetMTLBlitEncoder : SweetForward <MTLBlitCommandEncoder> {
	SweetMTLCommandBuffer *command;
	int ended;
}
- (id)initWithCommandBuffer:(SweetMTLCommandBuffer *)cmd;
@end

@interface SweetMTLComputeEncoder : SweetForward <MTLComputeCommandEncoder> {
	SweetMTLCommandBuffer *command;
	int ended;
}
- (id)initWithCommandBuffer:(SweetMTLCommandBuffer *)cmd;
@end

@interface SweetMTLRenderEncoder : SweetForward <MTLRenderCommandEncoder> {
	SweetMTLCommandBuffer *command;
	int ended;
	id pipeline;			/* M5: the CA pipeline of this pass (sweet_vk_pipeline set = CA's) */
	id vertex_buffers[8];		/* M5 probe: what CA binds, so the next step knows the surface it needs */
	NSUInteger vertex_offsets[8];
	unsigned vertex_buffer_count;
	id fragment_buffers[8];
	NSUInteger fragment_offsets[8];
	unsigned fragment_buffer_count;
	id vertex_bytes_buf[8];		/* M6: setVertexBytes/setFragmentBytes of app pipelines as small buffers */
	id fragment_bytes_buf[8];
	id fragment_textures[16];
	unsigned fragment_texture_count;
	id vertex_textures[4];
	unsigned vertex_texture_count;
	id fragment_samplers[16];
	unsigned fragment_sampler_count;
	uint64_t vertex_bytes_addr[8];	/* M7: device address of setVertexBytes/setFragmentBytes copies (0 = none) */
	uint64_t fragment_bytes_addr[8];
	uint32_t vbytes_len[8];		/* their lengths (a SlotBounds field's buffer length) */
	uint32_t fbytes_len[8];
	uint8_t vertex_bytes[256];	/* setVertexBytes: Metal's push constants */
	NSUInteger vertex_bytes_len;
	uint8_t fragment_bytes[256];
	NSUInteger fragment_bytes_len;
	NSUInteger stencil_reference;
	NSUInteger cull_mode;
	id depth_state;
	MTLClearColor blend_color;	/* setBlendColorRed:... (same {red, green, blue, alpha} layout) */
	MTLViewport viewport;
	MTLScissorRect scissor;
	unsigned draws;
}
- (id)initWithCommandBuffer:(SweetMTLCommandBuffer *)cmd;
@end

@implementation SweetMTLBuffer

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v length:(NSUInteger)len
    options:(NSUInteger)opts bytes:(const void *)bytes
{
	self = [super init];
	if (self == nil) {
		return nil;
	}
	dev = [d retain];
	vk = v;
	length = len;
	options = opts;
	if (len == 0 || len > (1u << 30)) {
		smtl_log("MTLBuffer: bad length %lu", (unsigned long)len);
		[self release];
		return nil;
	}
	if (sweet_vk_buffer_create(vk, len, &buf, &mem, &map) != 0) {
		smtl_log("MTLBuffer: VkBuffer %lu failed", (unsigned long)len);
		[self release];
		return nil;
	}
	if (bytes != NULL) {
		memcpy(map, bytes, len);
	}
	gpu_address = sweet_vk_buffer_address(vk, buf);
	if (!smtl_buffer_quiet) {
		smtl_log("MTLBuffer: %lu bytes, VkBuffer %p mapped %p address %#llx", (unsigned long)len,
		    (void *)buf, map, (unsigned long long)gpu_address);
	}
	return self;
}

- (void)dealloc
{
	if (vk != NULL) {
		sweet_vk_buffer_destroy(vk, buf, mem);
	}
	if (client_free != nil) {
		client_free(client, length);
		[client_free release];
	}
	[label release];
	[dev release];
	[super dealloc];
}

- (void)syncClient:(unsigned)gen
{
	if (client != NULL && client_gen != gen) {
		memcpy(map, client, length);
		client_gen = gen;
	}
}

- (NSUInteger)length { return length; }
- (void *)contents { return client != NULL ? client : map; }
- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }
- (MTLStorageMode)storageMode { return MTLStorageModeShared; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeUntracked; }
- (MTLResourceOptions)resourceOptions { return MTLResourceStorageModeShared; }
- (void)didModifyRange:(NSRange)range { (void)range; }

/* M7: a linear texture over the buffer's bytes (CA keeps layer images so: 600x600, 1380x900 ... "nil linear texture
 * from buffer" in backboardd until now, run cycle-20261217T232816Z). The texture reads the contents in place; the
 * buffer stays alive with it. */
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor offset:(NSUInteger)offset
    bytesPerRow:(NSUInteger)bytes_per_row
{
	SweetMTLTexture *t;

	if (descriptor == nil || offset >= length || [descriptor height] == 0 ||
	    offset + bytes_per_row * ([descriptor height] - 1) > length) {
		smtl_log("M7: linear texture %lux%lu bpr %lu at %lu does not fit the buffer (%lu bytes)",
		    (unsigned long)[descriptor width], (unsigned long)[descriptor height], (unsigned long)bytes_per_row,
		    (unsigned long)offset, (unsigned long)length);
		return nil;
	}
	t = [[SweetMTLTexture alloc] initWithDevice:dev width:[descriptor width] height:[descriptor height]
	    format:[descriptor pixelFormat] base:(uint8_t *)[self contents] + offset bytesPerRow:bytes_per_row];
	if (t != nil) {
		objc_setAssociatedObject(t, (const void *)&smtl_buffer_quiet, self, OBJC_ASSOCIATION_RETAIN);
		t->usage = [descriptor usage];	/* see the device's newTextureWithDescriptor: */
	}
	return t;
}

/* the private spelling CA uses (172 "unsupported" per boot, run cycle-20261217T234506Z) */
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)descriptor offset:(NSUInteger)offset
    bytesPerRow:(NSUInteger)bytes_per_row bytesPerImage:(NSUInteger)bytes_per_image
{
	(void)bytes_per_image;
	return [self newTextureWithDescriptor:descriptor offset:offset bytesPerRow:bytes_per_row];
}

/* Metal on Apple GPUs exposes a buffer's GPU address (M5: CA's shaders read vertex data through it). */
- (uint64_t)gpuAddress { return gpu_address; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
	(void)state;
	return MTLPurgeableStateNonVolatile;
}

@end

@implementation SweetMTLQueue

- (void)setSubmissionQueue:(id)q
{
	static int once;

	if (!once++) {
		smtl_log("MTLQueue: setSubmissionQueue %p accepted (no IOGPU submission path in M5)", q);
	}
}

- (void)setCompletionQueue:(id)q
{
	static int once;

	if (!once++) {
		smtl_log("MTLQueue: setCompletionQueue %p accepted (no IOGPU completion path in M5)", q);
	}
}

/* CA sets the queue's GPU priority (M5 trace: setGPUPriority: on SweetMTLQueue); we schedule nothing, so
 * accept it and say so once. */
- (void)setGPUPriority:(NSUInteger)priority
{
	static int once;

	if (!once++) {
		smtl_log("MTLQueue: setGPUPriority %lu accepted (no-op)", (unsigned long)priority);
	}
}

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		vk = v;
	}
	return self;
}

- (void)dealloc { [label release]; [dev release]; [super dealloc]; }
- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }
- (void)insertDebugCaptureBoundary {}
- (id<MTLCommandBuffer>)commandBuffer
{
	return [[[SweetMTLCommandBuffer alloc] initWithDevice:dev vk:vk] autorelease];
}
/* the descriptor's options (retained references, error options, log state) change nothing on this synchronous path */
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(id)descriptor
{
	(void)descriptor;
	return [self commandBuffer];
}

- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences
{
	return [self commandBuffer];
}

@end

static id smtl_ring;	/* M7: the bytes ring (defined with smtl_ring_base below) */

@interface SweetMTLCommandBuffer (SweetAsync)
- (void)finishCommit;
- (void)runScheduled;
@end

/*
 * When the scheduled handlers run. At submission (SMTL_SCHED_EARLY=1) CA swaps the frame before the GPU has drawn it and starts the
 * next one into buffers the panel copy may still read: torn, flickering parts (run cycle-20261226T220710Z; the kernel acknowledges a
 * swap at once). Default: right before the completed handlers, which still lets CA give its cached textures back (backboardd stayed
 * at ~400 MiB instead of growing to 4 GiB, same run).
 */
static int
smtl_sched_early(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_SCHED_EARLY");

		on = e != NULL && *e == '1';
	}
	return on;
}

/* host time in seconds on CACurrentMediaTime's clock (mach_absolute_time) */
static double
smtl_host_seconds(void)
{
	static mach_timebase_info_data_t tb;

	if (tb.denom == 0) {
		mach_timebase_info(&tb);
	}
	return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

/*
 * Draw arrays of finished command buffers, kept zeroed for the next ones: each command buffer calloc'ed and freed its own
 * (SMTL_MAX_DRAWS entries, ~600 KB: fresh zero pages from the kernel per frame).
 */
#define SMTL_DRAWS_POOL 8
static struct smtl_draw *smtl_draws_pool[SMTL_DRAWS_POOL];
static unsigned smtl_draws_npool;
static os_unfair_lock smtl_draws_lock = OS_UNFAIR_LOCK_INIT;

static struct smtl_draw *
smtl_draws_get(void)
{
	struct smtl_draw *d = NULL;

	os_unfair_lock_lock(&smtl_draws_lock);
	if (smtl_draws_npool > 0) {
		d = smtl_draws_pool[--smtl_draws_npool];
	}
	os_unfair_lock_unlock(&smtl_draws_lock);
	return d != NULL ? d : calloc(SMTL_MAX_DRAWS, sizeof(*d));
}

static void
smtl_draws_put(struct smtl_draw *d)
{
	if (d == NULL) {
		return;
	}
	os_unfair_lock_lock(&smtl_draws_lock);
	if (smtl_draws_npool < SMTL_DRAWS_POOL) {
		smtl_draws_pool[smtl_draws_npool++] = d;
		d = NULL;
	}
	os_unfair_lock_unlock(&smtl_draws_lock);
	free(d);
}

@implementation SweetMTLCommandBuffer

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		vk = v;
		handlers = [[NSMutableArray alloc] init];
		sched_handlers = [[NSMutableArray alloc] init];
		draws = smtl_draws_get();
		__sync_fetch_and_add(&smtl_cb_live, 1);
	}
	return self;
}

/* M5: execute the recorded CA draws into this pass's target. Called when a render encoder of this buffer
 * ends its pass by a new encoder starting, and at commit: CA encodes several passes (offscreen surfaces, then
 * the screen) into one command buffer, and running them all at commit into the last encoder's target drew the
 * screen's draws into a 512x32 blur surface (run cycle-20261218T105438Z: empty draws with a 1125x2436 viewport
 * on a 512x32 target). */
- (void)runCaPass
{
	unsigned gpu_draws = 0;
	/* what the pass's draws can have changed (their scissors): only that is read back into an IOSurface */
	uint32_t dirty_x0 = UINT32_MAX, dirty_y0 = UINT32_MAX, dirty_x1 = 0, dirty_y1 = 0;
	int dirty_all = !render_load || render_level != 0;

	/* M5: CA's own render pass, executed draw by draw. */
	SweetMTLTexture *target = (SweetMTLTexture *)render_texture;
	struct sweet_vk_tex *target_tex;

	if (render_load || target->gpu_direct) {
		/* keep what is already there; a surface the GPU draws into directly also needs the CPU's pending writes
		 * out of the cache first, or their later write-back would land over the frame (syncToGpu) */
		[target syncToGpu];
	}
	target_tex = [target gpuTexture];
	if (target->gpu_direct && target_tex != NULL && !target_tex->tiled && smtl_tile_on() && target->w * target->h >= (1u << 20) &&
	    sweet_vk_tex_tile(vk, target_tex) == 0 && render_load) {
		/* the tiled image starts as the surface is now (sweet_vk.c sweet_vk_tex_tile) */
		(void)sweet_vk_tex_tile_xfer(vk, target_tex, 0, 0, 0, (uint32_t)target->w, (uint32_t)target->h);
	}
	if (target->gpu_direct) {
		smtl_twin_note(target);
	}
	{
		/* M7: buffers over client memory (newBufferWithBytesNoCopy) get their current contents, once per commit */
		static unsigned gen;

		gen++;
		for (unsigned i = 0; i < draw_count; i++) {
			struct smtl_draw *dr = &draws[i];

			for (unsigned k = 0; k < dr->vb_count && k < 8; k++) {
				if ([dr->vb[k] isKindOfClass:[SweetMTLBuffer class]]) [(SweetMTLBuffer *)dr->vb[k] syncClient:gen];
			}
			for (unsigned k = 0; k < 24; k++) {
				if ([dr->sb[k] isKindOfClass:[SweetMTLBuffer class]]) [(SweetMTLBuffer *)dr->sb[k] syncClient:gen];
			}
			if ([dr->ibo isKindOfClass:[SweetMTLBuffer class]]) [(SweetMTLBuffer *)dr->ibo syncClient:gen];
		}
	}
	for (unsigned i = 0; target_tex != NULL && i < draw_count; i++) {
		struct smtl_draw *dr = &draws[i];
		SweetMTLRenderPipeline *p = (SweetMTLRenderPipeline *)dr->pipeline;
		struct ca_draw cd;
		int topo;

		if (![p isKindOfClass:[SweetMTLRenderPipeline class]]) {
			continue;
		}
		/*
		 * MTLPrimitiveType -> VkPrimitiveTopology. Until 2026-12-16 this table was off by one (strip -> 6,
		 * triangle list -> 4 = VK TRIANGLE_STRIP), so lists were drawn as strips; the 3-vertex self-test
		 * cannot tell them apart. Metal has no fan.
		 */
		switch (dr->type) {
		case MTLPrimitiveTypePoint: topo = 0; break;		/* POINT_LIST */
		case MTLPrimitiveTypeLine: topo = 1; break;		/* LINE_LIST */
		case MTLPrimitiveTypeLineStrip: topo = 2; break;	/* LINE_STRIP */
		case MTLPrimitiveTypeTriangleStrip: topo = 4; break;	/* TRIANGLE_STRIP */
		default: topo = 3; break;				/* TRIANGLE_LIST */
		}
		memset(&cd, 0, sizeof(cd));
		cd.pipeline = [p vkPipelineForTopology:topo push:&dr->push len:dr->push_len];
		cd.layout = p->vk_layout;
		cd.pass = p->vk_pass;
		cd.target = target_tex;
		cd.target_level = render_level;
		cd.clear = (gpu_draws == 0 && !render_load);	/* the first draw that runs (a stub draw 0 is skipped) */
		cd.clear_color[0] = clear_color[0];
		cd.clear_color[1] = clear_color[1];
		cd.clear_color[2] = clear_color[2];
		cd.clear_color[3] = clear_color[3];
		cd.viewport_x = (int32_t)dr->viewport[0];
		cd.viewport_y = (int32_t)dr->viewport[1];
		cd.viewport_w = (uint32_t)dr->viewport[2];
		cd.viewport_h = (uint32_t)dr->viewport[3];
		cd.scissor_x = (uint32_t)dr->scissor[0];
		cd.scissor_y = (uint32_t)dr->scissor[1];
		cd.scissor_w = (uint32_t)dr->scissor[2];
		cd.scissor_h = (uint32_t)dr->scissor[3];
		cd.push = dr->push;
		cd.push_len = dr->push_len;
		cd.vertex_count = (uint32_t)dr->vertex_count;
		cd.index_count = (uint32_t)dr->index_count;
		cd.index_type = dr->index_type == MTLIndexTypeUInt32 ? 1 /* UINT32 */ : 0 /* UINT16 */;
		cd.ibo_offset = dr->ibo_offset;
		cd.topology = topo;
		if (dr->ibo != nil) {
			SweetMTLBuffer *b = (SweetMTLBuffer *)dr->ibo;

			if ([b isKindOfClass:[SweetMTLBuffer class]]) {
				cd.ibo = b->buf;
			}
		}
		for (unsigned k = 0; k < dr->vb_count && k < 8; k++) {
			SweetMTLBuffer *b = (SweetMTLBuffer *)dr->vb[k];

			if ([b isKindOfClass:[SweetMTLBuffer class]]) {
				cd.vbo[cd.vbo_count].buf = b->buf;
				cd.vbo[cd.vbo_count].offset = dr->vboff[k];
				cd.vbo_count++;
			} else if (dr->var && smtl_ring != nil) {
				/* M7: bindings are by slot; an empty slot reads the ring's zero page instead of
				 * shifting the following buffers down one binding */
				cd.vbo[cd.vbo_count].buf = ((SweetMTLBuffer *)smtl_ring)->buf;
				cd.vbo[cd.vbo_count].offset = 0;
				cd.vbo_count++;
			}
		}
		if (dr->var) {
			/* M7: textures keep their slot (element 1 + slot); a missing one stays NULL (the filler) */
			cd.var = 1;
			cd.fetch = dr->fetch && !p->tile_fetch;
			int have_bounds = smtl_fetch_bounds(p, dr, &cd);

			if (dr->fetch && !have_bounds) {
				/* a fetch draw without vertex bounds copies its whole scissor (often the whole target) */
				static const void *seen[32];
				static unsigned nseen;
				unsigned k;

				for (k = 0; k < nseen && seen[k] != (const void *)p; k++) {
				}
				if (k == nseen && nseen < 32) {
					seen[nseen++] = p;
					smtl_log("fetch without bounds: %s + %s, %lu vertices, scissor %lu,%lu %lux%lu of %ux%u",
					    p->vertex_name != nil ? [p->vertex_name UTF8String] : "?",
					    p->fragment_name != nil ? [p->fragment_name UTF8String] : "?",
					    (unsigned long)(dr->index_count ? dr->index_count : dr->vertex_count), (unsigned long)dr->scissor[0],
					    (unsigned long)dr->scissor[1], (unsigned long)dr->scissor[2], (unsigned long)dr->scissor[3],
					    cd.target->width, cd.target->height);
				}
			} else if (have_bounds) {
				/*
				 * The scissor cut to the vertex bounds as well: CA sets a full-screen scissor for small quads, and
				 * the render area (= scissor) decides which tiles the GPU loads and stores for the draw's own pass;
				 * after b166af3 the full-screen draws still cost ~0.2 ms each (SMTL_PERF_GPU, run
				 * cycle-20261221T204015Z). No pixel outside the vertex bounds can be drawn, so the result is the
				 * same. SMTL_BOUNDS_SCISSOR=0 turns it off.
				 */
				static int cut = -1;
				uint32_t tw = cd.target->width >> cd.target_level, th = cd.target->height >> cd.target_level;
				uint32_t sx0 = cd.scissor_x, sy0 = cd.scissor_y;
				uint32_t sx1 = cd.scissor_w ? sx0 + cd.scissor_w : tw, sy1 = cd.scissor_h ? sy0 + cd.scissor_h : th;
				uint32_t bx1 = cd.fetch_x + cd.fetch_w, by1 = cd.fetch_y + cd.fetch_h;

				if (cut < 0) {
					const char *e = getenv("SMTL_BOUNDS_SCISSOR");

					cut = e == NULL || *e != '0';
				}
				sx0 = sx0 > cd.fetch_x ? sx0 : cd.fetch_x;
				sy0 = sy0 > cd.fetch_y ? sy0 : cd.fetch_y;
				sx1 = sx1 < bx1 ? sx1 : bx1;
				sy1 = sy1 < by1 ? sy1 : by1;
				if (cut && sx1 > sx0 && sy1 > sy0) {
					cd.scissor_x = sx0;
					cd.scissor_y = sy0;
					cd.scissor_w = sx1 - sx0;
					cd.scissor_h = sy1 - sy0;
				}
				if (!cd.fetch) {
					cd.fetch_w = cd.fetch_h = 0;
				}
			}
			cd.cx_count = dr->cx_count;
			memcpy(cd.cx, dr->cx, sizeof(cd.cx));
			memcpy(cd.smp, dr->smp, sizeof(cd.smp));
			for (unsigned k = 0; k < dr->tex_count && k < 16; k++) {
				SweetMTLTexture *t = (SweetMTLTexture *)dr->tex[k];

				if ([t isKindOfClass:[SweetMTLTexture class]] && [t syncToGpu] == 0) {
					cd.tex[k] = [t gpuTexture];
				}
			}
			cd.tex_count = dr->tex_count;
		}
		for (unsigned k = 0; !dr->var && k < dr->tex_count && k < 8; k++) {
			SweetMTLTexture *t = (SweetMTLTexture *)dr->tex[k];

			if (![t isKindOfClass:[SweetMTLTexture class]] || [t syncToGpu] != 0) {
				continue;
			}
			cd.tex[cd.tex_count++] = [t gpuTexture];
		}
		if (p->app) {
			static int dumped;

			cd.app = 1;
			if (dumped < 3 && getenv("SWEETMTL_APPDIAG") != NULL) {
				/* M6 diagnostic: the head of each bound buffer argument as floats */
				for (unsigned k = 0; k < 24 && dumped < 3; k++) {
					SweetMTLBuffer *b = (SweetMTLBuffer *)dr->sb[k];
					const float *f;

					if (!(dr->sb_mask & (1u << k)) || ![b isKindOfClass:[SweetMTLBuffer class]]) {
						continue;
					}
					f = (const float *)((const uint8_t *)b->map + dr->sboff[k]);
					smtl_log("M6 diag: draw %u buffer %u (%lu bytes, offset %lu): %g %g %g %g | %g %g %g %g | %g %g %g %g | %g %g %g %g",
					    i, k, (unsigned long)b->length, (unsigned long)dr->sboff[k],
					    f[0], f[1], f[2], f[3], b->length >= 32 ? f[4] : 0, b->length >= 32 ? f[5] : 0,
					    b->length >= 32 ? f[6] : 0, b->length >= 32 ? f[7] : 0,
					    b->length >= 48 ? f[8] : 0, b->length >= 48 ? f[9] : 0, b->length >= 48 ? f[10] : 0,
					    b->length >= 48 ? f[11] : 0, b->length >= 64 ? f[12] : 0, b->length >= 64 ? f[13] : 0,
					    b->length >= 64 ? f[14] : 0, b->length >= 64 ? f[15] : 0);
				}
				smtl_log("M6 diag: draw %u type %d index %lu type %lu ibo off %lu, viewport %gx%g at %g,%g, scissor %lux%lu, clear %d (%g %g %g %g)",
				    i, dr->type, (unsigned long)dr->index_count, (unsigned long)dr->index_type,
				    (unsigned long)dr->ibo_offset, dr->viewport[2], dr->viewport[3], dr->viewport[0], dr->viewport[1],
				    (unsigned long)dr->scissor[2], (unsigned long)dr->scissor[3], (i == 0 && !render_load),
				    clear_color[0], clear_color[1], clear_color[2], clear_color[3]);
				dumped++;
			}
			for (unsigned k = 0; k < 24; k++) {
				SweetMTLBuffer *b = (SweetMTLBuffer *)dr->sb[k];

				if (!(dr->sb_mask & (1u << k)) || ![b isKindOfClass:[SweetMTLBuffer class]] ||
				    dr->sboff[k] >= b->length) {
					continue;
				}
				cd.sbuf[k].buf = b->buf;
				cd.sbuf[k].offset = dr->sboff[k];
				cd.sbuf[k].range = b->length - dr->sboff[k];
				cd.sbuf_mask |= 1u << k;
			}
		}
		if (p->var != NULL) {
			smtl_vdump(p, dr);
		}
		if (cd.pipeline == VK_NULL_HANDLE || (cd.ibo == VK_NULL_HANDLE && cd.index_count)) {
			continue;
		}
		uint64_t pd_t0 = smtl_perf_draws_on() ? smtl_perf_now() : 0;

		if (smtl_perf_gpu_on()) {
			/* SMTL_PERF_GPU: the draw's key now; its GPU time arrives once its batch has run (smtl_perf_gpu_cb) */
			cd.perf_cookie = smtl_perf_draw_note(p->fragment_name != nil ? [p->fragment_name UTF8String] : "?",
			    p->var != NULL ? (unsigned long long)p->var->fhash : 0ull, cd.target_level, cd.target->width >> cd.target_level,
			    cd.target->height >> cd.target_level, cd.fetch, 0,
			    (uint64_t)(cd.scissor_w ? cd.scissor_w : cd.target->width >> cd.target_level) *
			    (cd.scissor_h ? cd.scissor_h : cd.target->height >> cd.target_level), &cd);
		}

		{
			const char *fn = p->fragment_name != nil ? [p->fragment_name UTF8String] : NULL;
			unsigned long long fh = p->var != NULL ? (unsigned long long)p->var->fhash : 0ull;
			uint64_t px = (uint64_t)(cd.scissor_w ? cd.scissor_w : cd.target->width >> cd.target_level) *
			    (cd.scissor_h ? cd.scissor_h : cd.target->height >> cd.target_level);

			if (smtl_fstat_on()) {
				smtl_fstat_note(fn, fh, px);
			}
			if (smtl_abl_skip(fn, fh, cd.clear, px)) {
				continue;
			}
		}
		if (sweet_vk_dump_active()) {
			smtl_log("PASS %u draw %s %016llx -> %ux%u L%u scis %u,%u %ux%u blend %d %d/%d tex0 %ux%u ntex %u clear %d fetch %d tgt %p t0 %p",
			    ++sweet_vk_dump_seq,
			    p->fragment_name != nil ? [p->fragment_name UTF8String] : "?",
			    p->var != NULL ? (unsigned long long)p->var->fhash : 0ull, cd.target->width, cd.target->height, cd.target_level,
			    cd.scissor_x, cd.scissor_y, cd.scissor_w, cd.scissor_h, p->blend, p->src_factor, p->dst_factor,
			    cd.tex_count && cd.tex[0] ? cd.tex[0]->width : 0, cd.tex_count && cd.tex[0] ? cd.tex[0]->height : 0,
			    cd.tex_count, cd.clear, cd.fetch, (void *)cd.target, cd.tex_count ? (void *)cd.tex[0] : NULL);
		}
		if (sweet_vk_ca_draw(vk, &cd) != 0) {
			error = [[NSError alloc] initWithDomain:@"SweetMetal" code:5 userInfo:nil];
			smtl_log("M5: CA draw %u failed (%s + %s)", i,
			    p->vertex_name != nil ? [p->vertex_name UTF8String] : "?",
			    p->fragment_name != nil ? [p->fragment_name UTF8String] : "?");
			break;
		}
		if (pd_t0 != 0) {
			/* SMTL_PERF_DRAWS: run this draw alone and charge its GPU time to its shader and target size */
			(void)sweet_vk_flush(vk);
			smtl_perf_draw_note(p->fragment_name != nil ? [p->fragment_name UTF8String] : "?",
			    p->var != NULL ? (unsigned long long)p->var->fhash : 0ull, cd.target_level, cd.target->width >> cd.target_level,
			    cd.target->height >> cd.target_level, cd.fetch, smtl_perf_now() - pd_t0,
			    (uint64_t)(cd.scissor_w ? cd.scissor_w : cd.target->width >> cd.target_level) *
			    (cd.scissor_h ? cd.scissor_h : cd.target->height >> cd.target_level), &cd);
		}
		smtl_probe_draw(vk, &cd, i, p->fragment_name != nil ? [p->fragment_name UTF8String] : "?");
		smtl_watch_draw(vk, &cd, i, p);
		if (cd.clear || cd.scissor_w == 0 || cd.scissor_h == 0) {
			dirty_all = 1;
		} else {
			uint32_t x1 = cd.scissor_x + cd.scissor_w, y1 = cd.scissor_y + cd.scissor_h;

			dirty_x0 = cd.scissor_x < dirty_x0 ? cd.scissor_x : dirty_x0;
			dirty_y0 = cd.scissor_y < dirty_y0 ? cd.scissor_y : dirty_y0;
			dirty_x1 = x1 > dirty_x1 ? x1 : dirty_x1;
			dirty_y1 = y1 > dirty_y1 ? y1 : dirty_y1;
		}
		gpu_draws++;
	}
	/*
	 * the pass's draws were recorded into one batch (sweet_vk.c svk_batch_cb). A target in our own memory is read
	 * only through this process's own calls, each of which submits the batch first, so its pass stays open and
	 * the next pass's draws join it; commit submits what is left. One submit per pass was still ~3 ms of waiting
	 * each, 110..135 per 2 s (SMTL_PERF, run cycle-20261218T163948Z). An IOSurface or buffer target is read by
	 * others (the display, the app): its pass goes out now.
	 */
	/*
	 * ... but a target read by others is only read after the commit: the display after CA's swap and other
	 * processes after CA's commit reply, both after commit's own submit (each pass going out alone was 210
	 * submits per 2 s, ~1 s of waiting, run cycle-20261218T234118Z). SMTL_PASS_FLUSH=1 submits per pass again.
	 */
	static int pass_flush = -1;

	if (pass_flush < 0) {
		const char *pf = getenv("SMTL_PASS_FLUSH");

		pass_flush = pf != NULL && pf[0] == '1';
	}
	if (gpu_draws > 0 && (target_tex == NULL || (pass_flush && !target->owns_pixels)) && sweet_vk_flush(vk) != 0) {
		smtl_log("MTLCommandBuffer: CA pass of %u draw(s) failed on the GPU", gpu_draws);
	}
	if (target_tex != NULL) {
		/* after the pass the VkImage holds the frame: mark it current so syncFromGpu copies it back. A pass
		 * that clears instead of loading never called syncToGpu, so gpu_clean stayed 0 and the CPU mirror
		 * (what the app and the compositor read) was never updated (run cycle-20261216T233758Z: an opaque
		 * red clear read back as 0 non-zero pixels) */
		if (gpu_draws > 0) {
			target->gpu_clean = 1;
		}
		if (target->owns_pixels) {
			/* a texture in our own memory is read on the CPU only through this class (getBytes, a blit,
			 * replaceRegion): read it back when that happens. Every pass read its target back (11 MB for
			 * a screen-sized offscreen), 0.4..1.2 s of every 2 s while animating (SMTL_PERF, run
			 * cycle-20261218T161047Z). IOSurface- and buffer-backed targets are read by others (the display,
			 * the app) and stay read back at once. */
			if (gpu_draws > 0) {
				target->cpu_stale = 1;
			}
		} else if (!dirty_all && gpu_draws > 0 && getenv("SMTL_FULL_READBACK") == NULL) {
			/*
			 * A pass that loads the target changes only what its draws' scissors cover; the rest of the
			 * CPU mirror already matches the image. Whole-screen read-backs cost ~25 ms each out of the
			 * uncached staging memory, PanVK offering no host-cached type (run cycle-20261218T163131Z).
			 */
			uint32_t x1 = dirty_x1 < target->w ? dirty_x1 : (uint32_t)target->w;
			uint32_t y1 = dirty_y1 < target->h ? dirty_y1 : (uint32_t)target->h;

			if (dirty_x0 < x1 && dirty_y0 < y1) {
				[target syncFromGpuX:dirty_x0 y:dirty_y0 w:x1 - dirty_x0 h:y1 - dirty_y0];
			}
		} else {
			[target syncFromGpu];
		}
	}
	if (gpu_draws > 0) {
		smtl_perf_passes++;
	}
	if (gpu_draws > 0 && target->bpp == 4 && render_level == 0 && getenv("SMTL_CA_REDSCAN") != NULL) {
		[target syncCpu];
		smtl_redscan(target->pixels, target->bpr, (unsigned)target->w, (unsigned)target->h);
	}
	if (gpu_draws > 0 && ((SweetMTLRenderPipeline *)render_pipeline)->app && target->pixels != NULL &&
	    target->bpp == 4) {
		/* M6 witness: how much of the target the app's draws covered (alpha != 0), and its centre row's
		 * first covered pixel, read back from the CPU mirror after the GPU pass (the first 12 passes only:
		 * scanning every pass cost a full read of the target) */
		static int logged;
		unsigned long covered = 0, any = 0;
		uint32_t first = 0;

		if (logged < 12) {
			[target syncCpu];
		}
		for (NSUInteger y = 0; logged < 12 && y < target->h; y++) {
			const uint32_t *row = (const uint32_t *)(target->pixels + y * target->bpr);

			for (NSUInteger x = 0; x < target->w; x++) {
				any += row[x] != 0;
				if ((row[x] >> 24) != 0) {
					covered++;
					if (first == 0 && y == target->h / 2) {
						first = row[x];
					}
				}
			}
		}
		if (logged++ < 12) {
			/* memory witness per pass: the widget dies at its 30 MB jetsam limit (log cycle-20261217T121757Z) */
			task_vm_info_data_t vi = { 0 };
			mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;
			malloc_statistics_t ms = { 0 };

			(void)task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vn);
			malloc_zone_statistics(NULL, &ms);
			smtl_log("M6: app pass %u draw(s) -> %lux%lu target (load %d): %lu covered, %lu non-zero of %lu pixels, centre-row first 0x%08x; "
			    "KB footprint %llu internal %llu malloc in use %lu allocated %lu",
			    gpu_draws, (unsigned long)target->w, (unsigned long)target->h, render_load, covered, any,
			    (unsigned long)(target->w * target->h), first, (unsigned long long)(vi.phys_footprint >> 10),
			    (unsigned long long)(vi.internal >> 10), (unsigned long)(ms.size_in_use >> 10), (unsigned long)(ms.size_allocated >> 10));
		}
	}
	if (gpu_draws > 0 && ((SweetMTLRenderPipeline *)render_pipeline)->var != NULL && target->pixels != NULL &&
	    target->bpp == 4) {
		/* M7 witness: what CA's own compositor left in its target (every 8th pixel of every 8th row), the first
		 * 40 passes and then every 200th */
		static unsigned passes;
		unsigned long any = 0, opaque = 0, n = 0;
		uint32_t centre;

		static int m7_every = -1;

		if (m7_every < 0) {
			/* every 200th pass read a whole target back (11 MB, ~25 ms) for this log line: only on request now */
			m7_every = getenv("SMTL_M7_EVERY") != NULL;
		}
		if (passes < 40 || (m7_every && passes % 200 == 0)) {
			[target syncCpu];
			for (NSUInteger y = 0; y < target->h; y += 8) {
				const uint32_t *row = (const uint32_t *)(target->pixels + y * target->bpr);

				for (NSUInteger x = 0; x < target->w; x += 8, n++) {
					any += (row[x] & 0xffffff) != 0;
					opaque += (row[x] >> 24) == 0xff;
				}
			}
			centre = *(const uint32_t *)(target->pixels + (target->h / 2) * target->bpr + (target->w / 2) * 4);
			smtl_log("M7: CA pass %u: %u draw(s) -> %lux%lu target fmt %lu (load %d, %s %u): %lu/%lu sampled pixels coloured, "
			    "%lu opaque, centre 0x%08x", passes, gpu_draws, (unsigned long)target->w, (unsigned long)target->h,
			    (unsigned long)target->pixel_format, render_load, target->owns_pixels ? "own memory" :
			    (target->surface_id ? "IOSurface" : "buffer"), target->surface_id,
			    any, n, opaque, centre);
		}
		passes++;
	}
	if (gpu_draws > 0) {
		static int logged;

		if (!logged++) {
			smtl_log("M5: CA command buffer committed: %u draw(s) on the GPU, first target %lux%lu",
			    gpu_draws, (unsigned long)target->w, (unsigned long)target->h);
		}
	}
}

/* run the pass recorded so far (see runCaPass) and start an empty one, before the next encoder's target or a
 * blit's immediate copy */
- (void)flushRenderPass
{
	if (!has_render || draw_count == 0 || render_texture == nil || render_pipeline == nil ||
	    ![render_pipeline isKindOfClass:[SweetMTLRenderPipeline class]]) {
		return;
	}
	sweet_vk_serialize(1);
	if ((has_render && render_pipeline != nil && render_texture != nil && [render_pipeline isKindOfClass:[SweetMTLRenderPipeline class]] && (((SweetMTLRenderPipeline *)render_pipeline)->vk_pipeline != VK_NULL_HANDLE || ![((SweetMTLRenderPipeline *)render_pipeline)->vertex_name isEqualToString:@"m4_vertex"]))) {
		[self runCaPass];
	}
	sweet_vk_serialize(0);
	[self releaseDrawObjects];
	has_render = 0;
}

- (void)releaseDrawObjects
{
	if (draws == NULL) {
		return;
	}
	for (unsigned i = 0; i < draw_count; i++) {
		[draws[i].pipeline release];
		[draws[i].ibo release];
		for (unsigned k = 0; k < draws[i].vb_count; k++) {
			[draws[i].vb[k] release];
		}
		for (unsigned k = 0; k < draws[i].tex_count; k++) {
			[draws[i].tex[k] release];
		}
		for (unsigned k = 0; k < 24; k++) {
			[draws[i].sb[k] release];
		}
	}
	/* only the entries used: the rest are still zero (2026-12-27: clearing all 512, ~600 KB, after every pass was a quarter
	 * of the render thread's CPU samples while swiping, SWEET PCSAMP run cycle-20261227T061518Z) */
	memset(draws, 0, sizeof(*draws) * draw_count);
	draw_count = 0;
}

- (void)releaseDraws
{
	[self releaseDrawObjects];
	smtl_draws_put(draws);
	draws = NULL;
}

- (void)dealloc
{
	__sync_fetch_and_sub(&smtl_cb_live, 1);
	[self releaseDraws];
	/*
	 * The encoders' retained state: never released before, so every render target stayed alive with its CPU mirror,
	 * VkImage and staging buffer (FitnessWidget grew by one 386x386 target per pass up to its 30 MB jetsam limit; no
	 * texture was ever freed, log cycle-20261217T125619Z).
	 */
	[render_texture release];
	[render_pipeline release];
	[pipeline release];
	[buffer release];
	[handlers release];
	[sched_handlers release];
	[error release];
	[label release];
	[dev release];
	[super dealloc];
}

- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }
- (MTLCommandBufferStatus)status
{
	if (completed) {
		return MTLCommandBufferStatusCompleted;
	}
	if (scheduled) {
		return MTLCommandBufferStatusScheduled;
	}
	return committed ? MTLCommandBufferStatusCommitted : MTLCommandBufferStatusNotEnqueued;
}
- (NSError *)error { return error; }

- (id<MTLBlitCommandEncoder>)blitCommandEncoder
{
	if (committed) {
		return nil;
	}
	[self flushRenderPass];	/* a blit copies at once: the passes encoded before it come first */
	/* M2 executes each blit as its own submit+wait (below): the known CSF FLUSH_CACHE2 stall makes a
	 * barrier inside one job unreliable, and separate submits order a fill before its copy. */
	return [[[SweetMTLBlitEncoder alloc] initWithCommandBuffer:self] autorelease];
}

- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:
    (MTLRenderPassDescriptor *)descriptor
{
	MTLRenderPassColorAttachmentDescriptor *att;

	if (committed || descriptor == nil) {
		return nil;
	}
	[self flushRenderPass];	/* the previous encoder's draws go to its own target */
	att = descriptor.colorAttachments[0];
	[render_texture release];
	render_texture = [att.texture retain];
	render_load = [att loadAction] == MTLLoadActionLoad;
	render_level = (unsigned)[att level];
	if (render_level != 0) {
		smtl_log("ONCE render pass into mip level %u", render_level);
	}
	{
		MTLClearColor clear = att.clearColor;
		clear_color[0] = (float)clear.red;
		clear_color[1] = (float)clear.green;
		clear_color[2] = (float)clear.blue;
		clear_color[3] = (float)clear.alpha;
	}
	has_render = 1;
	return [[[SweetMTLRenderEncoder alloc] initWithCommandBuffer:self] autorelease];
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoder
{
	if (committed) {
		return nil;
	}
	has_compute = 1;
	return [[[SweetMTLComputeEncoder alloc] initWithCommandBuffer:self] autorelease];
}

- (void)enqueue {}

/*
 * SMTL_PERF=1: every 2 s one line per process: commits, CA passes and draws, and where the time went (whole commits
 * on this thread; inside them the Vulkan submits that wait for the GPU, draws, uploads and read-backs of CPU
 * mirrors). For the slow-animation work (2026-12-18): which part of a frame costs what.
 */
static unsigned long smtl_perf_commits;
/*
 * Frame timing of asynchronous commits (2026-12-27): submit -> fence done (GPU incl. queueing), fence -> handlers done, and the
 * gap between two commit starts. Run cycle-20261227T011940Z: 19 distinct frames/s in swipes with backboardd 40 ms busy and 26 ms
 * GPU wait per 2 s, and no gain at a fixed 572 MHz (cycle-20261227T015047Z): where does a frame's time go?
 */
static volatile uint64_t smtl_ft_n, smtl_ft_gpu_ns, smtl_ft_gpu_max, smtl_ft_hd_ns, smtl_ft_hd_max, smtl_ft_gap_ns, smtl_ft_gap_max, smtl_ft_gap_n;
static uint64_t smtl_ft_last_start;

static void
smtl_ft_max(volatile uint64_t *m, uint64_t v)
{
	uint64_t o = __atomic_load_n(m, __ATOMIC_RELAXED);

	while (v > o && !__atomic_compare_exchange_n(m, &o, v, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
	}
}
static unsigned long long smtl_perf_commit_ns, smtl_perf_commit_max_ns, smtl_perf_t0;

static unsigned long smtl_perf_flushes;
static unsigned long long smtl_perf_flush_ns;

/* clean + invalidate the CPU data cache over [p, p + len) (libkern/OSCacheControl.h sys_dcache_flush) */
static void
smtl_cache_flush(void *p, size_t len)
{
	uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);

	sys_dcache_flush(p, len);
	smtl_perf_flushes++;
	smtl_perf_flush_ns += clock_gettime_nsec_np(CLOCK_MONOTONIC) - t0;
}

/*
 * SMTL_PERF_DRAWS=1 (with SMTL_PERF): every CA draw is submitted on its own and its wall time (recording, submit,
 * the wait for the GPU) is charged to (fragment function, variant hash, target level size, framebuffer fetch);
 * every 10 s the 16 most expensive keys are logged. Which draws cost the GPU time while animating (ca65: submit
 * waits 0.7..1.7 s of every 2 s, run cycle-20261218T174912Z). Slows the frame down: for finding, not for feel.
 */
#define SMTL_PD_KEYS 256
static struct smtl_pd {
	char frag[48];
	unsigned long long fhash;
	unsigned level, w, h;
	int fetch;
	unsigned long n;
	unsigned long long ns, max_ns, area;	/* area: scissor pixels summed */
	/* why a draw costs what it does: vertices (or indices), input texture pixels (all levels' level 0), inputs that
	 * are imported IOSurfaces (linear) or mipmapped, and draws that clear their target first */
	unsigned long long verts, in_px;
	unsigned long n_imported, n_mips, n_clear;
	unsigned long long copy_ns;	/* SMTL_PERF_GPU, filled from smtl_pd_copy_ns just before the dump sorts */
	unsigned long timed;
} smtl_pd[SMTL_PD_KEYS];
static unsigned smtl_pd_n;
static uint64_t smtl_pd_t0;
static uint32_t smtl_pd_gen = 1;	/* SMTL_PERF_GPU cookies: generation << 16 | key index + 1; a dump starts a new one */
static unsigned long long smtl_pd_copy_ns[SMTL_PD_KEYS];	/* SMTL_PERF_GPU: fetch-copy share of smtl_pd[i].ns */
static unsigned long smtl_pd_timed[SMTL_PD_KEYS];	/* SMTL_PERF_GPU: draws whose GPU time came back */

static int
smtl_perf_draws_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_PERF_DRAWS");

		on = e != NULL && *e != '0';
	}
	return on;
}

static int
smtl_pd_cmp(const void *a, const void *b)
{
	const struct smtl_pd *x = a, *y = b;

	return x->ns < y->ns ? 1 : x->ns > y->ns ? -1 : 0;
}

/*
 * SMTL_PERF_GPU=1 (with SMTL_PERF): like SMTL_PERF_DRAWS, but in normal batched operation; the time charged is the
 * GPU's own (timestamps between the draws of a batch, sweet_vk.c svk_ts_*), so the run feels as without it.
 */
static int
smtl_perf_gpu_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_PERF_GPU");

		on = e != NULL && *e != '0';
	}
	return on;
}

static void
smtl_perf_gpu_cb(uint32_t cookie, uint64_t draw_ns, uint64_t copy_ns)
{
	unsigned i = (cookie & 0xFFFFu) - 1u;

	if ((cookie >> 16) != (smtl_pd_gen & 0xFFFFu) || i >= smtl_pd_n) {
		return;	/* recorded before the last dump */
	}
	smtl_pd[i].ns += draw_ns;
	smtl_pd_copy_ns[i] += copy_ns;
	smtl_pd_timed[i]++;
	if (draw_ns > smtl_pd[i].max_ns) {
		smtl_pd[i].max_ns = draw_ns;
	}
}

static uint32_t
smtl_perf_draw_note(const char *frag, unsigned long long fhash, unsigned level, unsigned w, unsigned h, int fetch,
    uint64_t ns, uint64_t area, const struct ca_draw *cd)
{
	struct smtl_pd *k = NULL;
	uint32_t cookie = 0;
	uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);

	for (unsigned i = 0; i < smtl_pd_n; i++) {
		if (smtl_pd[i].fhash == fhash && smtl_pd[i].w == w && smtl_pd[i].h == h && smtl_pd[i].level == level &&
		    smtl_pd[i].fetch == fetch && strncmp(smtl_pd[i].frag, frag, sizeof(smtl_pd[i].frag) - 1) == 0) {
			k = &smtl_pd[i];
			break;
		}
	}
	if (k == NULL && smtl_pd_n < SMTL_PD_KEYS) {
		k = &smtl_pd[smtl_pd_n++];
		memset(k, 0, sizeof(*k));
		strlcpy(k->frag, frag, sizeof(k->frag));
		k->fhash = fhash;
		k->level = level;
		k->w = w;
		k->h = h;
		k->fetch = fetch;
		smtl_pd_copy_ns[k - smtl_pd] = 0;
		smtl_pd_timed[k - smtl_pd] = 0;
	}
	if (k != NULL) {
		k->n++;
		k->ns += ns;
		k->area += area;
		k->verts += cd->index_count ? cd->index_count : cd->vertex_count;
		k->n_clear += cd->clear != 0;
		{
			int imp = 0, mips = 0;

			for (unsigned i = 0; i < cd->tex_count && i < 16; i++) {
				const struct sweet_vk_tex *t = cd->tex[i];

				if (t == NULL) {
					continue;
				}
				k->in_px += (unsigned long long)t->width * t->height;
				imp |= sweet_vk_tex_imported(t);
				mips |= t->levels > 1;
			}
			k->n_imported += imp;
			k->n_mips += mips;
		}
		if (ns > k->max_ns) {
			k->max_ns = ns;
		}
		cookie = ((smtl_pd_gen & 0xFFFFu) << 16) | (uint32_t)(k - smtl_pd + 1);
	}
	if (smtl_pd_t0 == 0) {
		smtl_pd_t0 = now;
	}
	if (now - smtl_pd_t0 >= 10000000000ull && smtl_pd_n > 0) {
		unsigned long long total = 0;
		char line[384];

		for (unsigned i = 0; i < smtl_pd_n; i++) {
			smtl_pd[i].copy_ns = smtl_pd_copy_ns[i];
			smtl_pd[i].timed = smtl_pd_timed[i];
		}
		qsort(smtl_pd, smtl_pd_n, sizeof(smtl_pd[0]), smtl_pd_cmp);
		for (unsigned i = 0; i < smtl_pd_n; i++) {
			total += smtl_pd[i].ns;
		}
		snprintf(line, sizeof(line), "perf draws %.0f ms: %u keys, %.1f ms in draws%s", (now - smtl_pd_t0) / 1e6, smtl_pd_n,
		    total / 1e6, smtl_perf_gpu_on() ? " (GPU timestamps)" : "");
		smtl_log("%s", line);
		for (unsigned i = 0; i < smtl_pd_n && i < 16; i++) {
			snprintf(line, sizeof(line), "perf draw %2u: %.1f ms %4.1f%% n %lu avg %.2f max %.2f ms scis %.2f Mpx  %s %016llx L%u %ux%u%s"
			    " | verts %.0f in %.2f Mpx imp %lu mips %lu clear %lu",
			    i, smtl_pd[i].ns / 1e6, 100.0 * smtl_pd[i].ns / (total ? total : 1), smtl_pd[i].n,
			    smtl_pd[i].ns / 1e6 / smtl_pd[i].n, smtl_pd[i].max_ns / 1e6, smtl_pd[i].area / 1e6 / smtl_pd[i].n,
			    smtl_pd[i].frag, smtl_pd[i].fhash,
			    smtl_pd[i].level, smtl_pd[i].w, smtl_pd[i].h, smtl_pd[i].fetch ? " fetch" : "",
			    (double)smtl_pd[i].verts / smtl_pd[i].n, smtl_pd[i].in_px / 1e6 / smtl_pd[i].n, smtl_pd[i].n_imported,
			    smtl_pd[i].n_mips, smtl_pd[i].n_clear);
			if (smtl_perf_gpu_on()) {
				size_t o = strlen(line);

				snprintf(line + o, sizeof(line) - o, " | timed %lu copy %.1f ms", smtl_pd[i].timed, smtl_pd[i].copy_ns / 1e6);
			}
			smtl_log("%s", line);
		}
		smtl_pd_n = 0;
		smtl_pd_t0 = now;
		smtl_pd_gen++;
		if ((smtl_pd_gen & 0xFFFFu) == 0) {
			smtl_pd_gen++;
		}
	}
	return cookie;
}

static uint64_t
smtl_perf_now(void)
{
	return clock_gettime_nsec_np(CLOCK_MONOTONIC);
}

/*
 * Ablation and fragment statistics (diagnostic, 2026-12-27). A tiler runs a merged pass tile by tile, so GPU timestamps
 * cannot split one pass into its draws; instead, leave a group of fragment variants out and compare the commit fence
 * time. SMTL_SKIP_FRAG=g1/g2/...: groups of members joined by ':', each a leading part of the 16-digit fragment hash (ca_var.h fhash)
 * or a substring of the fragment function name. SMTL_SKIP_PERIOD=N (default 6 s) cycles the state each N s: 0 = nothing left
 * out, k = group k. Draws that clear their target are never left out. The perf row "ablation" names the state of the
 * window (mixed when it changed inside it). SMTL_FRAG_STATS=1 adds the twelve fragment variants with the most scissor
 * area of each window.
 */
#define SMTL_ABL_GROUPS 6
#define SMTL_ABL_MEMBERS 8
static struct {
	int init, ngroups;
	unsigned period_s;
	unsigned nmem[SMTL_ABL_GROUPS];
	char mem[SMTL_ABL_GROUPS][SMTL_ABL_MEMBERS][48];
	int win_state;	/* state seen in this window, -2 = none yet, -1 = mixed */
	unsigned long skipped;
	unsigned long long skipped_px;
} smtl_abl = { .win_state = -2 };
#define SMTL_FSTAT_N 64
static struct {
	unsigned long long fhash, px;
	unsigned long n;
	char name[40];
} smtl_fstat[SMTL_FSTAT_N];
static unsigned smtl_fstat_used;

static void
smtl_abl_init(void)
{
	const char *e = getenv("SMTL_SKIP_FRAG"), *q;
	const char *per = getenv("SMTL_SKIP_PERIOD");

	smtl_abl.init = 1;
	smtl_abl.period_s = per != NULL && atoi(per) > 0 ? (unsigned)atoi(per) : 6;
	if (e == NULL || *e == 0) {
		return;
	}
	smtl_abl.ngroups = 1;
	for (q = e; *q && smtl_abl.ngroups <= SMTL_ABL_GROUPS; ) {
		unsigned g = (unsigned)smtl_abl.ngroups - 1, m = smtl_abl.nmem[g];
		size_t len = strcspn(q, ":/");

		if (len > 0 && len < sizeof(smtl_abl.mem[0][0]) && m < SMTL_ABL_MEMBERS) {
			memcpy(smtl_abl.mem[g][m], q, len);
			smtl_abl.mem[g][m][len] = 0;
			smtl_abl.nmem[g]++;
		}
		q += len;
		if (*q == '/') {
			if (smtl_abl.ngroups == SMTL_ABL_GROUPS) {
				break;
			}
			smtl_abl.ngroups++;
		}
		if (*q) {
			q++;
		}
	}
	for (int g = 0; g < smtl_abl.ngroups; g++) {
		smtl_log("ablation group %d: %u members, first %s", g + 1, smtl_abl.nmem[g], smtl_abl.nmem[g] ? smtl_abl.mem[g][0] : "-");
	}
}

/* 1 when this draw is left out in the current ablation state */
static int
smtl_abl_skip(const char *fname, unsigned long long fhash, int clear, uint64_t px)
{
	char hx[20];
	int state;

	if (!smtl_abl.init) {
		smtl_abl_init();
	}
	if (smtl_abl.ngroups == 0) {
		return 0;
	}
	state = (int)((smtl_perf_now() / 1000000000ull / smtl_abl.period_s) % (unsigned)(smtl_abl.ngroups + 1));
	smtl_abl.win_state = smtl_abl.win_state == -2 || smtl_abl.win_state == state ? state : -1;
	if (state == 0 || clear) {
		return 0;
	}
	snprintf(hx, sizeof(hx), "%016llx", fhash);
	for (unsigned m = 0; m < smtl_abl.nmem[state - 1]; m++) {
		const char *w = smtl_abl.mem[state - 1][m];

		if (strncmp(hx, w, strlen(w)) == 0 || (fname != NULL && strstr(fname, w) != NULL)) {
			smtl_abl.skipped++;
			smtl_abl.skipped_px += px;
			return 1;
		}
	}
	return 0;
}

static int
smtl_fstat_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_FRAG_STATS");

		on = e != NULL && *e == '1';
	}
	return on;
}

static void
smtl_fstat_note(const char *fname, unsigned long long fhash, uint64_t px)
{
	unsigned i;

	for (i = 0; i < smtl_fstat_used && smtl_fstat[i].fhash != fhash; i++) {
	}
	if (i == smtl_fstat_used) {
		if (smtl_fstat_used == SMTL_FSTAT_N) {
			return;
		}
		smtl_fstat_used++;
		smtl_fstat[i].fhash = fhash;
		smtl_fstat[i].px = 0;
		smtl_fstat[i].n = 0;
		snprintf(smtl_fstat[i].name, sizeof(smtl_fstat[i].name), "%s", fname != NULL ? fname : "?");
	}
	smtl_fstat[i].n++;
	smtl_fstat[i].px += px;
}

/* the ablation state and fragment statistics of the window just ended (perf dump) */
static void
smtl_abl_report(void)
{
	if (smtl_abl.ngroups > 0) {
		smtl_log("perf ablation: state %d (%s), left out %lu draws %.1f Mpx", smtl_abl.win_state,
		    smtl_abl.win_state == -1 ? "mixed" : smtl_abl.win_state == -2 ? "no draws" : smtl_abl.win_state == 0 ? "all drawn" : "group out",
		    smtl_abl.skipped, smtl_abl.skipped_px / 1e6);
	}
	smtl_abl.win_state = -2;
	smtl_abl.skipped = 0;
	smtl_abl.skipped_px = 0;
	if (smtl_fstat_on() && smtl_fstat_used) {
		char line[1400];
		size_t o = 0;
		unsigned char done[SMTL_FSTAT_N] = { 0 };

		line[0] = 0;
		for (unsigned k = 0; k < 12 && o < sizeof(line) - 120; k++) {
			unsigned best = SMTL_FSTAT_N;

			for (unsigned i = 0; i < smtl_fstat_used; i++) {
				if (!done[i] && (best == SMTL_FSTAT_N || smtl_fstat[i].px > smtl_fstat[best].px)) {
					best = i;
				}
			}
			if (best == SMTL_FSTAT_N) {
				break;
			}
			done[best] = 1;
			o += (size_t)snprintf(line + o, sizeof(line) - o, "%s%s %016llx %lu %.1f", k ? "; " : "", smtl_fstat[best].name,
			    smtl_fstat[best].fhash, smtl_fstat[best].n, smtl_fstat[best].px / 1e6);
		}
		smtl_log("perf frags (name hash draws Mpx): %s", line);
		smtl_fstat_used = 0;
	}
}

/*
 * SMTL_PERF stall witness: backboardd's render thread stopped for good with the GPU idle (run
 * cycle-20261218T193523Z, after evictions began). A thread checks once a second; when no commit came for 5 s
 * after commits had come, it logs every thread's frame-pointer chain (16 frames, image+offset), once per quiet
 * stretch and 6 times at most.
 */
static volatile uint64_t smtl_last_commit_ns;
static void smtl_trim(struct sweet_vk *vk);	/* see the eviction section */

/* one thread's frame-pointer chain (16 frames, image+offset) as one log line after PREFIX */
static void
smtl_thread_stack_log(thread_act_t t, const char *prefix)
{
	arm_thread_state64_t st;
	mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
	char line[1024];
	int o;
	uint64_t pcs[18];
	int k = 0;

	if (thread_suspend(t) != KERN_SUCCESS) {
		return;
	}
	if (thread_get_state(t, ARM_THREAD_STATE64, (thread_state_t)&st, &cnt) == KERN_SUCCESS) {
		uint64_t fp = __darwin_arm_thread_state64_get_fp(st);

		pcs[k++] = __darwin_arm_thread_state64_get_pc(st);
		pcs[k++] = __darwin_arm_thread_state64_get_lr(st);
		while (k < 18 && fp != 0 && (fp & 7) == 0) {
			uint64_t *f = (uint64_t *)fp;
			vm_size_t got = 0;
			uint64_t pair[2];

			if (vm_read_overwrite(mach_task_self(), (vm_address_t)f, sizeof(pair), (vm_address_t)pair, &got) !=
			    KERN_SUCCESS || got != sizeof(pair) || pair[0] <= fp) {
				break;
			}
			pcs[k++] = pair[1] & 0x0000000fffffffffull;
			fp = pair[0];
		}
	}
	(void)thread_resume(t);	/* nothing that can take a lock (dladdr, logging) ran while it was suspended */
	o = snprintf(line, sizeof(line), "%s", prefix);
	for (int j = 0; j < k && o > 0 && o < (int)sizeof(line) - 64; j++) {
		Dl_info di;

		if (dladdr((void *)(uintptr_t)(pcs[j] & 0x0000000fffffffffull), &di) != 0 && di.dli_fname != NULL) {
			const char *nm = strrchr(di.dli_fname, '/') != NULL ? strrchr(di.dli_fname, '/') + 1 : di.dli_fname;

			o += snprintf(line + o, sizeof(line) - o, " %s+0x%lx", nm,
			    (unsigned long)((pcs[j] & 0x0000000fffffffffull) - (uintptr_t)di.dli_fbase));
		} else {
			o += snprintf(line + o, sizeof(line) - o, " 0x%llx", (unsigned long long)pcs[j]);
		}
	}
	smtl_log("%s", line);
}

static void
smtl_stall_dump(void)
{
	thread_act_array_t th = NULL;
	mach_msg_type_number_t n = 0;

	if (task_threads(mach_task_self(), &th, &n) != KERN_SUCCESS) {
		return;
	}
	for (mach_msg_type_number_t i = 0; i < n; i++) {
		char prefix[48];

		if (th[i] == mach_thread_self()) {
			continue;
		}
		snprintf(prefix, sizeof(prefix), "perf stall: thread %u:", i);
		smtl_thread_stack_log(th[i], prefix);
	}
	for (mach_msg_type_number_t i = 0; i < n; i++) {
		mach_port_deallocate(mach_task_self(), th[i]);
	}
	vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof(th[0]));
}

/*
 * Slow-commit witness (SMTL_PERF): run cycle-20261222T130759Z had one backboardd commit of 2822 ms while its GPU
 * submits stayed below 30 ms, and SpringBoard's CA commit waited 2.5 s in mach_msg for backboardd meanwhile (pixhang).
 * The commit records its thread and start; the watch thread logs that thread's stack when a commit has run 250 ms,
 * 1 s and 2 s (40 slow commits at most).
 */
static volatile uint64_t smtl_commit_start_ns;
static volatile thread_act_t smtl_commit_thread;

static void *
smtl_stall_watch(void *arg)
{
	uint64_t dumped = 0;
	int dumps = 0;

	uint64_t slow_seen = 0;
	int slow_logged = 0, slow_step = 0;

	(void)arg;
	for (unsigned tick = 0;; tick++) {
		uint64_t last = smtl_last_commit_ns, start = smtl_commit_start_ns;
		thread_act_t ct = smtl_commit_thread;

		usleep(50000);
		if (start != 0 && start == smtl_commit_start_ns && ct != MACH_PORT_NULL && slow_logged < 40) {
			static const uint64_t at_ms[3] = { 250, 1000, 2000 };
			uint64_t ms = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1000000ull;

			if (start != slow_seen) {
				slow_seen = start;
				slow_step = 0;
			}
			if (slow_step < 3 && ms >= at_ms[slow_step]) {
				char prefix[64];

				snprintf(prefix, sizeof(prefix), "perf slow commit: %llu ms, committing thread:", (unsigned long long)ms);
				smtl_thread_stack_log(ct, prefix);
				if (slow_step++ == 0) {
					slow_logged++;
				}
			}
		}
		if (tick % 20 != 0 || dumps >= 6) {
			continue;
		}
		/* one dump per quiet stretch: an idle screen also stops committing, so the hang is among the first few */
		if (last != 0 && last != dumped && clock_gettime_nsec_np(CLOCK_MONOTONIC) - last > 5000000000ull) {
			smtl_log("perf stall: no commit for 5 s, threads:");
			smtl_stall_dump();
			dumped = last;
			dumps++;
		}
	}
	return NULL;
}

static int
smtl_perf_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_PERF");

		on = e != NULL && *e != '0';
		smtl_log("perf: %s", on ? "on" : "off");
		if (on) {
			/* load addresses of the images outside the dyld shared cache (SweetMetal, the Vulkan driver, the DRM
			 * emulation), so that the kernel PC sampler's rows (boot-arg sweetpcsamp, xnu patch 0263) can be
			 * symbolised with llvm-nm of those files */
			for (uint32_t i = 0; i < _dyld_image_count(); i++) {
				const struct mach_header *mh = _dyld_get_image_header(i);
				const char *name = _dyld_get_image_name(i);

				if (mh != NULL && name != NULL && !(mh->flags & MH_DYLIB_IN_CACHE)) {
					smtl_log("perf image %p slide %#lx %s", (const void *)mh, (unsigned long)_dyld_get_image_vmaddr_slide(i),
					    name);
				}
			}
		}
	}
	return on;
}

static void
smtl_perf_commit(uint64_t ns)
{
	uint64_t now = smtl_perf_now();
	struct sweet_vk_perf v;
	char line[384];
	double wall;

	if (smtl_last_commit_ns == 0) {
		pthread_t wt;

		if (pthread_create(&wt, NULL, smtl_stall_watch, NULL) == 0) {
			pthread_detach(wt);
		}
	}
	smtl_last_commit_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
	smtl_perf_commits++;
	smtl_perf_commit_ns += ns;
	if (ns > smtl_perf_commit_max_ns) {
		smtl_perf_commit_max_ns = ns;
	}
	if (smtl_perf_t0 == 0) {
		smtl_perf_t0 = now;
		return;
	}
	if (now - smtl_perf_t0 < 2000000000ull) {
		return;
	}
	wall = (double)(now - smtl_perf_t0) / 1e6;
	sweet_vk_perf_take(&v);
	snprintf(line, sizeof(line), "perf %.0f ms: %lu commits (%.1f/s, %.1f ms busy, max %.1f ms), %lu passes, "
	    "%lu draws %.1f ms, %lu submits %.1f ms (max %.2f ms), %lu uploads %.1f ms %.1f MB, %lu downloads %.1f ms %.1f MB",
	    wall, smtl_perf_commits, smtl_perf_commits * 1000.0 / wall, smtl_perf_commit_ns / 1e6,
	    smtl_perf_commit_max_ns / 1e6, smtl_perf_passes, v.draws, v.draw_ns / 1e6, v.submits, v.submit_ns / 1e6,
	    v.submit_max_ns / 1e6, v.uploads, v.upload_ns / 1e6, v.upload_bytes / 1048576.0, v.downloads,
	    v.download_ns / 1e6, v.download_bytes / 1048576.0);
	smtl_log("%s", line);
	{
		uint64_t n = __atomic_exchange_n(&smtl_ft_n, 0, __ATOMIC_RELAXED);
		uint64_t g = __atomic_exchange_n(&smtl_ft_gpu_ns, 0, __ATOMIC_RELAXED), gm = __atomic_exchange_n(&smtl_ft_gpu_max, 0, __ATOMIC_RELAXED);
		uint64_t h = __atomic_exchange_n(&smtl_ft_hd_ns, 0, __ATOMIC_RELAXED), hm = __atomic_exchange_n(&smtl_ft_hd_max, 0, __ATOMIC_RELAXED);
		uint64_t gn = smtl_ft_gap_n, gp = smtl_ft_gap_ns, gpm = smtl_ft_gap_max;

		smtl_ft_gap_n = smtl_ft_gap_ns = smtl_ft_gap_max = 0;
		if (n != 0 && gn != 0) {
			smtl_log("perf frames: %llu async commits: submit->fence avg %.1f max %.1f ms, fence->handlers avg %.1f max %.1f ms; "
			    "commit start gap avg %.1f max %.1f ms", (unsigned long long)n, g / 1e6 / n, gm / 1e6, h / 1e6 / n, hm / 1e6,
			    gp / 1e6 / gn, gpm / 1e6);
		}
	}
	smtl_log("perf batches: %lu cache flushes %.1f ms; %lu draws in %lu submits; cause: entry %lu, begin %lu, "
	    "framebuffer %lu, pool %lu, fetch copy %lu, pass end %lu; %lu uploads in the batch; %lu draws in %lu render passes",
	    smtl_perf_flushes, smtl_perf_flush_ns / 1e6, v.batched, v.flush[0] + v.flush[1] + v.flush[2] + v.flush[3] + v.flush[4] +
	    v.flush[5], v.flush[0], v.flush[1], v.flush[2], v.flush[3], v.flush[4], v.flush[5], v.batched_uploads, v.rdraws, v.rpasses);
	smtl_log("perf pass ends: target %lu, batch %lu, pass %lu, clear %lu, fetch %lu, target barrier %lu, reads target %lu, "
	    "texture barrier %lu, other %lu; fetch draws grouped %lu, side passes %lu; tiled surface copies %.1f MB, "
	    "left out %lu, late %lu; passes without load %lu (%.1f Mpx); target ends: other reads it %lu, samples other %lu, "
	    "third target %lu; barrier joins %lu; renamed targets %lu (%lu new)", v.rwhy[0],
	    v.rwhy[1], v.rwhy[2], v.rwhy[3], v.rwhy[4], v.rwhy[5], v.rwhy[6], v.rwhy[7], v.rwhy[8], v.rwhy[9], v.rwhy[10],
	    v.tile_bytes / 1e6, smtl_tile_lazy_skips, smtl_tile_lazy_late, v.load_skips, v.load_skip_px / 1e6, v.rwhy[11], v.rwhy[12],
	    v.rwhy[13], v.rwhy[14], v.rwhy[15], v.rwhy[16]);
	smtl_tile_lazy_skips = smtl_tile_lazy_late = 0;
	smtl_abl_report();
	if (v.pt_n[0] + v.pt_n[1] + v.pt_n[2] + v.pt_n[3] + v.pt_n[4]) {
		static const char *nm[5] = { "<0.1", "<0.5", "<1.5", "<2.5", ">=2.5" };
		char line[400];
		size_t o = 0;

		line[0] = 0;
		for (unsigned b = 0; b < 5; b++) {
			o += (size_t)snprintf(line + o, sizeof(line) - o, "%s%s Mpx: %lu passes %.1f ms (%.0f Mpx)", b ? "; " : "", nm[b],
			    v.pt_n[b], v.pt_ns[b] / 1e6, v.pt_px[b] / 1e6);
		}
		smtl_log("perf pass time: %s", line);
	}
	{
		char by[640];
		size_t o = 0;

		by[0] = 0;
		for (unsigned i = 0; i < 12 && v.by_fn[i] != NULL && o < sizeof(by) - 1; i++) {
			int k = snprintf(by + o, sizeof(by) - o, "%s%s %lu %.1f ms", i ? ", " : "", v.by_fn[i], v.by_n[i],
			    v.by_ns[i] / 1e6);

			o += k > 0 ? (size_t)k : 0;
		}
		smtl_log("perf submits by entry: %s", by);
	}
	smtl_log("perf memory: textures alive %d (%d of 1 Mpx or more), command buffers alive %d; panel twin blits %lu "
	    "%.1f ms", smtl_tex_live, smtl_tex_big_live, smtl_cb_live, smtl_twin_blits, smtl_twin_blit_ns / 1e6);
	smtl_twin_blits = smtl_twin_blit_ns = 0;
	smtl_pixprobe();
	{
		/* big textures by idle time and retain count: CA's idle cache entries should be held once */
		uint64_t tnow = clock_gettime_nsec_np(CLOCK_MONOTONIC);
		unsigned idle = 0, rc1 = 0, rc2 = 0, rc3 = 0, own = 0, surf = 0;

		os_unfair_lock_lock(&smtl_big_lock);
		for (unsigned i = 0; i < smtl_big_n; i++) {
			SweetMTLTexture *bt = (SweetMTLTexture *)smtl_big[i];
			unsigned long rc;

			if (bt->last_use + 10000000000ull > tnow) {
				continue;
			}
			idle++;
			rc = (unsigned long)[bt retainCount];
			rc1 += rc == 1;
			rc2 += rc == 2;
			rc3 += rc >= 3;
			own += bt->owns_pixels != 0;
			surf += bt->owns_pixels == 0;
		}
		os_unfair_lock_unlock(&smtl_big_lock);
		smtl_log("perf memory: big textures idle 10 s or more: %u (own %u, surface %u); held once %u, twice %u, more %u",
		    idle, own, surf, rc1, rc2, rc3);
	}
	{
		/* the process as the system sees it: GPU memory held above vs. what pages and the compressor carry */
		task_vm_info_data_t vi = { 0 };
		mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;

		(void)task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vn);
		smtl_log("perf memory: footprint %llu MiB, internal %llu MiB, compressed %llu MiB, resident %llu MiB",
		    (unsigned long long)(vi.phys_footprint >> 20), (unsigned long long)(vi.internal >> 20),
		    (unsigned long long)(vi.compressed >> 20), (unsigned long long)(vi.resident_size >> 20));
	}
	smtl_log("perf memory: %llu MiB held; purgeable calls: query %lu, non-volatile %lu, volatile %lu, empty %lu; "
	    "%u volatile listed; purged %lu textures %lu MiB; %u resident, evicted %lu (%lu MiB, %lu read back)",
	    sweet_vk_mem_held() >> 20, smtl_purge_calls[1], smtl_purge_calls[2], smtl_purge_calls[3], smtl_purge_calls[4],
	    smtl_volatile_n, smtl_purged, smtl_purged_mib, smtl_resident_n, smtl_evicted, smtl_evicted_mib,
	    smtl_evict_readbacks);
	smtl_perf_commits = smtl_perf_passes = 0;
	smtl_perf_flushes = 0;
	smtl_perf_flush_ns = 0;
	smtl_perf_commit_ns = smtl_perf_commit_max_ns = 0;
	smtl_perf_t0 = now;
}

- (void)commit
{
	uint64_t perf_t0;

	if (committed) {
		return;
	}
	committed = 1;
	gpu_t0 = smtl_host_seconds();
	perf_t0 = smtl_perf_on() ? smtl_perf_now() : 0;
	if (perf_t0 != 0) {
		static __thread thread_act_t self_port;	/* one send right per thread, kept: the watch thread samples it */

		if (self_port == MACH_PORT_NULL) {
			self_port = mach_thread_self();
		}
		smtl_commit_thread = self_port;
		smtl_commit_start_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
		if (smtl_ft_last_start != 0 && smtl_commit_start_ns - smtl_ft_last_start < 1000000000ull) {	/* animation only: idle gaps are not frames */
			uint64_t d = smtl_commit_start_ns - smtl_ft_last_start;

			smtl_ft_gap_n++;
			smtl_ft_gap_ns += d;
			if (d > smtl_ft_gap_max) {
				smtl_ft_gap_max = d;
			}
		}
		smtl_ft_last_start = smtl_commit_start_ns;
	}
	smtl_memmark("commit enter");
	sweet_vk_serialize(1);	/* the whole GPU part of a commit, against other threads' commits (see sweet_vk.c svk_lock) */
	if (smtl_trim_due && vk != NULL) {
		smtl_trim_due = 0;
		smtl_trim(vk);
	}
	{
		unsigned gpu_draws = 0;

	if (has_compute && pipeline != nil && buffer != nil) {
		SweetMTLComputePipeline *p = (SweetMTLComputePipeline *)pipeline;
		SweetMTLBuffer *b = (SweetMTLBuffer *)buffer;

		if (!p->created ||
		    sweet_vk_compute_bind(vk, &p->compute, b->buf) != 0 ||
		    sweet_vk_compute_run(vk, &p->compute, groups.width, groups.height,
		    groups.depth) != 0) {
			error = [[NSError alloc] initWithDomain:@"SweetMetal" code:3 userInfo:nil];
			smtl_log("MTLCommandBuffer: compute dispatch failed");
		} else {
			smtl_log("MTLCommandBuffer: compute dispatch %lux%lux%lu done (threads %lux%lux%lu)",
			    (unsigned long)groups.width, (unsigned long)groups.height,
			    (unsigned long)groups.depth, (unsigned long)threads.width,
			    (unsigned long)threads.height, (unsigned long)threads.depth);
		}
	}
	/* The M4 triangle below is for sweetmetaltest's own pipeline only: a command buffer whose first pipeline is a
	 * stub (a CA pair not translated yet) still runs here, its stub draws skipped (run cycle-20261218T061058Z:
	 * otherwise the test triangle was drawn over CA's frame and the buffer's real draws were dropped). */
	if ((has_render && render_pipeline != nil && render_texture != nil && [render_pipeline isKindOfClass:[SweetMTLRenderPipeline class]] && (((SweetMTLRenderPipeline *)render_pipeline)->vk_pipeline != VK_NULL_HANDLE || ![((SweetMTLRenderPipeline *)render_pipeline)->vertex_name isEqualToString:@"m4_vertex"]))) {
		[self runCaPass];
	} else if (has_render && render_pipeline != nil && render_texture != nil) {
		SweetMTLTexture *t = (SweetMTLTexture *)render_texture;
		void *render_pixels = NULL;
		{
			/* M4a bisect: image clear + readback without a render pass (does the image/copy path work at all?) */
			const float clear_test[4] = { 0.4f, 0.5f, 0.6f, 1.0f };
			void *clear_pixels = NULL;

			if (sweet_vk_clear_image(vk, 256, 256, clear_test, &clear_pixels) == 0) {
				const uint8_t *p = (const uint8_t *)clear_pixels;

				smtl_log("MTLCommandBuffer: clear-image test corner %u,%u,%u,%u (want 102,128,153,255)", p[0], p[1], p[2], p[3]);
				free(clear_pixels);
			} else {
				smtl_log("MTLCommandBuffer: clear-image test failed");
			}
		}

		{
			/* M4a bisect: a render pass with loadOp CLEAR and no draw (does the clear reach the image?). */
			const float clear_only[4] = { 0.25f, 0.5f, 0.75f, 1.0f };
			void *bisect_pixels = NULL;

			if (sweet_vk_triangle(vk, (uint32_t)t->w, (uint32_t)t->h,
			    sweet_m4_vert_spv, sweet_m4_vert_spv_size,
			    sweet_m4_frag_spv, sweet_m4_frag_spv_size,
			    clear_only, 0, &bisect_pixels) == 0) {
				const uint8_t *p = (const uint8_t *)bisect_pixels;

				smtl_log("MTLCommandBuffer: render-pass clear corner %u,%u,%u,%u (want 63,127,191,255)",
				    p[0], p[1], p[2], p[3]);
				free(bisect_pixels);
			} else {
				smtl_log("MTLCommandBuffer: render-pass clear failed");
			}
		}
		if (sweet_vk_triangle(vk, (uint32_t)t->w, (uint32_t)t->h,
		    sweet_m4_vert_spv, sweet_m4_vert_spv_size,
		    sweet_m4_frag_spv, sweet_m4_frag_spv_size,
		    clear_color, 1, &render_pixels) != 0) {
			error = [[NSError alloc] initWithDomain:@"SweetMetal" code:4 userInfo:nil];
			smtl_log("MTLCommandBuffer: render triangle failed");
		} else if (!t->owns_pixels) {
			for (NSUInteger row = 0; row < t->h; row++) {
				memcpy(t->pixels + row * t->bpr, (uint8_t *)render_pixels + row * t->w * 4,
				    t->w * 4);
			}
			free(render_pixels);
			smtl_log("MTLCommandBuffer: render triangle %lux%lu into the IOSurface done",
			    (unsigned long)t->w, (unsigned long)t->h);
		} else {
			free(t->pixels);
			t->pixels = render_pixels;
			smtl_log("MTLCommandBuffer: render triangle %lux%lu done",
			    (unsigned long)t->w, (unsigned long)t->h);
		}
	}
	(void)gpu_draws;
	}
	if (vk != NULL && smtl_async_on()) {
		/*
		 * Asynchronous commit end (2026-12-26, SMTL_ASYNC=0 turns it off): the panel twins are recorded into the open batch,
		 * the batch goes out without a wait and commit returns, so CoreAnimation's render lock is not held while the GPU
		 * runs (~700 ms of every 2 s of animation, run cycle-20261226T204851Z). The draws' objects, the completed state and
		 * the handlers follow on smtl_complete_q once everything submitted has run (sweet_vk_settle). The trim runs at the
		 * start of the next commit's GPU work instead (it may read textures back, which waits for the GPU).
		 */
		uint64_t ticket = 0;

		smtl_tile_flush(vk);
		smtl_twin_flush(vk);
		if (sweet_vk_flush_async(vk, &ticket) != 0) {
			smtl_log("MTLCommandBuffer: the commit's last CA passes failed on the GPU");
		}
		sweet_vk_serialize(0);
		if (perf_t0 != 0) {
			smtl_commit_start_ns = 0;
			smtl_perf_commit(smtl_perf_now() - perf_t0);
		}
		smtl_trim_due = 1;
		if (smtl_sched_early()) {
			[self runScheduled];
		}
		[self retain];
		{
			uint64_t t_sub = perf_t0 != 0 ? clock_gettime_nsec_np(CLOCK_MONOTONIC) : 0;

			dispatch_async(smtl_complete_queue(), ^{
				sweet_vk_wait_ticket(vk, ticket);	/* this commit's batch only, without holding the GPU lock */
				uint64_t t_f = t_sub != 0 ? clock_gettime_nsec_np(CLOCK_MONOTONIC) : 0;
				[self finishCommit];
				if (t_sub != 0) {
					uint64_t t_h = clock_gettime_nsec_np(CLOCK_MONOTONIC);

					__atomic_add_fetch(&smtl_ft_n, 1, __ATOMIC_RELAXED);
					__atomic_add_fetch(&smtl_ft_gpu_ns, t_f - t_sub, __ATOMIC_RELAXED);
					__atomic_add_fetch(&smtl_ft_hd_ns, t_h - t_f, __ATOMIC_RELAXED);
					smtl_ft_max(&smtl_ft_gpu_max, t_f - t_sub);
					smtl_ft_max(&smtl_ft_hd_max, t_h - t_f);
				}
				[self release];
			});
		}
		return;
	}
	if (vk != NULL) {
		smtl_tile_flush(vk);
	}
	if (vk != NULL && sweet_vk_flush(vk) != 0) {	/* passes left open in the batch (runCaPass) */
		smtl_log("MTLCommandBuffer: the commit's last CA passes failed on the GPU");
	}
	if (vk != NULL) {
		smtl_twin_flush(vk);
		smtl_trim(vk);
	}
	sweet_vk_serialize(0);
	if (perf_t0 != 0) {
		smtl_commit_start_ns = 0;
		smtl_perf_commit(smtl_perf_now() - perf_t0);
	}
	[self finishCommit];
}

/* the commit's GPU work is submitted: the scheduled handlers (CA registers one per frame, 80 "unsupported" in run cycle-20261226T215336Z) */
- (void)runScheduled
{
	NSArray *todo;

	@synchronized (self) {
		scheduled = 1;
		todo = [sched_handlers copy];
		[sched_handlers removeAllObjects];
	}
	for (id handler in todo) {
		void (^block)(id<MTLCommandBuffer>) = handler;
		block(self);
	}
	[todo release];
}

- (void)addScheduledHandler:(MTLCommandBufferHandler)block
{
	int now;

	if (block == nil) {
		return;
	}
	@synchronized (self) {
		now = scheduled;
		if (!now) {
			id c = [block copy];

			[sched_handlers addObject:c];
			[c release];
		}
	}
	if (now) {
		block(self);
	}
}

/* the command buffer's GPU work has run: drop its draws, mark it completed, call the handlers (commit, or smtl_complete_q) */
- (void)finishCommit
{
	NSArray *todo;

	smtl_memmark("commit GPU part done");
	[self releaseDraws];
	gpu_t1 = smtl_host_seconds();
	[self runScheduled];	/* no-op when already run (SMTL_SCHED_EARLY=1) */
	@synchronized (self) {
		completed = 1;
		todo = [handlers copy];
		[handlers removeAllObjects];
	}
	smtl_log("MTLCommandBuffer: commit %s", error == nil ? "Completed" : "Failed");
	for (id handler in todo) {
		void (^block)(id<MTLCommandBuffer>) = handler;
		block(self);
	}
	[todo release];
	/* the pass is done: drop its target and pipelines now, not only when the app drops this command buffer */
	[render_texture release];
	render_texture = nil;
	[render_pipeline release];
	render_pipeline = nil;
	smtl_memmark("commit handlers done");
}

/* no GPU timestamps: host time at commit and at completion instead (CACurrentMediaTime's clock; 0 before) */
- (CFTimeInterval)GPUStartTime { return gpu_t0; }
- (CFTimeInterval)GPUEndTime { return completed ? gpu_t1 : 0; }
- (CFTimeInterval)kernelStartTime { return gpu_t0; }
- (CFTimeInterval)kernelEndTime { return completed ? gpu_t1 : 0; }

/* commit runs the whole pass synchronously, so scheduled/submitted are reached when commit returns */
- (void)waitUntilScheduled
{
	[self waitUntilCompleted];
}

- (void)commitAndWaitUntilSubmitted
{
	[self commit];
}

- (void)waitUntilCompleted
{
	if (!committed) {
		[self commit];
	}
	if (!completed) {
		if (dispatch_get_specific(&smtl_complete_key) != NULL) {
			/* called from a completion handler: this buffer's completion is queued behind it; the GPU work is done */
			sweet_vk_settle(vk);
		} else {
			dispatch_sync(smtl_complete_queue(), ^{});	/* the queue is serial: this buffer's completion ran before */
		}
	}
}

- (void)addCompletedHandler:(MTLCommandBufferHandler)block
{
	int now;

	if (block == nil) {
		return;
	}
	@synchronized (self) {
		now = completed;
		if (!now) {
			id c = [block copy];

			[handlers addObject:c];
			[c release];
		}
	}
	if (now) {
		block(self);
	}
}

@end

/* SMTL_CA_PROBE (diagnostic): after a CA draw into a mid-sized offscreen target, read back the target and its
 * first textures and log the texel at two normalized points as stored bytes (BGRA8 images: b,g,r,a), to see
 * which draw of a backdrop chain changes the colour order. First 40 such draws per process. With a value other
 * than 1 (SMTL_CA_PROBE=variable_blur_frag) only draws whose fragment function name contains it are probed, at
 * any target size, with every bound texture (the black header of the App Library, run cycle-20261218T122102Z). */
static void
smtl_probe_draw(struct sweet_vk *vk, const struct ca_draw *d, unsigned idx, const char *fname)
{
	static int on = -1, count;
	static const char *only;
	const float pts[2][2] = { { 0.5f, 0.3f }, { 0.85f, 0.15f } };
	char line[1024];
	size_t n = 0;

	if (on < 0) {
		only = getenv("SMTL_CA_PROBE");
		on = only != NULL;
		if (only != NULL && (only[0] == 0 || strcmp(only, "1") == 0)) {
			only = NULL;
		}
		smtl_log("probe: %s (first draw target %ux%u bpp %u)", on ? "on" : "off", d->target ? d->target->width : 0,
		    d->target ? d->target->height : 0, d->target ? d->target->bpp : 0);
	}
	if (!on || count >= 40 || d->target == NULL) {
		return;
	}
	if (only != NULL ? fname == NULL || strstr(fname, only) == NULL : d->target->width < 300 ||
	    d->target->height < 100 || (d->target->width >= 1125 && d->target->height >= 2436)) {
		return;
	}
	count++;
	for (unsigned k = 0; k < (only != NULL ? 17u : 4u) && n < sizeof(line) - 96; k++) {
		struct sweet_vk_tex *t = k == 0 ? d->target : (k - 1 < d->tex_count ? d->tex[k - 1] : NULL);
		uint8_t *px;

		if (t == NULL || t->bpp != 4 || t->image == VK_NULL_HANDLE) {
			continue;
		}
		px = malloc((size_t)t->width * t->height * 4);
		if (px == NULL || sweet_vk_tex_download(vk, t, px, t->width * 4) != 0) {
			free(px);
			continue;
		}
		n += (size_t)snprintf(line + n, sizeof(line) - n, " %s%u=%ux%u/vk%d", k == 0 ? "dst" : "t", k == 0 ? 0 : k - 1,
		    t->width, t->height, t->vk_format);
		for (unsigned q = 0; q < 2; q++) {
			const uint8_t *c = px + ((size_t)(pts[q][1] * t->height) * t->width + (size_t)(pts[q][0] * t->width)) * 4;

			n += (size_t)snprintf(line + n, sizeof(line) - n, " [%u,%u,%u,%u]", c[0], c[1], c[2], c[3]);
		}
		free(px);
	}
	smtl_log("probe draw %u:%s", idx, line);
	if (only != NULL && d->push != NULL) {
		/* the pushed words of a filtered draw, 8 bytes a group, to check the pair's fields against its meta */
		const uint8_t *b = d->push;

		n = 0;
		for (unsigned o = 0; o + 8 <= d->push_len && n < sizeof(line) - 24; o += 8) {
			uint64_t q;

			memcpy(&q, b + o, 8);
			n += (size_t)snprintf(line + n, sizeof(line) - n, " %u:%llx", o, (unsigned long long)q);
		}
		smtl_log("probe push %u (%u bytes, cx %u):%s", idx, d->push_len, d->cx_count, line);
	}
}

/* SMTL_CA_WATCH=x:y[:x:y...] (diagnostic, up to 8 points): after every CA draw into a screen-sized target whose
 * scissor holds a watched pixel, read that texel back and log the draw when it changed it (pair, variant hashes,
 * bound textures): which draw paints the red corners of the Control Center sliders (photo of run
 * cycle-20261218T135020Z: bottom right of both sliders, top in an earlier boot). First 3000 changes. */
#define SMTL_WATCH_MAX 8
static int smtl_watch_npts = -1;
static unsigned smtl_watch_x[SMTL_WATCH_MAX], smtl_watch_y[SMTL_WATCH_MAX];
static uint8_t smtl_watch_last[SMTL_WATCH_MAX][4];
#define npts smtl_watch_npts
#define wx smtl_watch_x
#define wy smtl_watch_y
#define last smtl_watch_last
static void
smtl_watch_draw(struct sweet_vk *vk, const struct ca_draw *d, unsigned idx, id pipeline)
{
	static unsigned count;
	SweetMTLRenderPipeline *p = (SweetMTLRenderPipeline *)pipeline;

	if (npts < 0) {
		const char *e = getenv("SMTL_CA_WATCH");

		/* any separator: sweetenv splits its value at commas, so the boot image passes x:y */
		npts = 0;
		while (e != NULL && *e != '\0' && npts < SMTL_WATCH_MAX) {
			char *end;
			unsigned long x, y;

			while (*e != '\0' && (*e < '0' || *e > '9')) {
				e++;
			}
			x = strtoul(e, &end, 10);
			if (end == e) {
				break;
			}
			e = end;
			while (*e != '\0' && (*e < '0' || *e > '9')) {
				e++;
			}
			y = strtoul(e, &end, 10);
			if (end == e) {
				break;
			}
			e = end;
			wx[npts] = (unsigned)x;
			wy[npts] = (unsigned)y;
			smtl_log("watch: point %d (%u,%u)", npts, wx[npts], wy[npts]);
			npts++;
		}
		smtl_log("watch: %s, %d points", npts > 0 ? "on" : "off", npts);
	}
	{
		/* SMTL_CA_TWATCH=WxH: every draw into a WxH target logs its corner texel (3,3) and centre texel after the
		 * draw: whether the Control Center slider backdrop copy (459x459, run cycle-20261218T150635Z) loses its
		 * corners before it is drawn back with them unclipped */
		static int ton = -1;
		static unsigned tw, th, tcount, tx[2], ty[2];

		if (ton < 0) {
			const char *e = getenv("SMTL_CA_TWATCH");

			/* W:H[:x0:y0:x1:y1]: the two points read as "top" and "bottom" (default the centre column 10 from
			 * each end) */
			ton = e != NULL && sscanf(e, "%u%*[^0-9]%u", &tw, &th) == 2;
			if (ton && sscanf(e, "%*u%*[^0-9]%*u%*[^0-9]%u%*[^0-9]%u%*[^0-9]%u%*[^0-9]%u", &tx[0], &ty[0], &tx[1],
			    &ty[1]) != 4) {
				tx[0] = tx[1] = tw / 2;
				ty[0] = 10;
				ty[1] = th > 10 ? th - 10 : 0;
			}
			smtl_log("twatch: %s %ux%u points %u,%u %u,%u", ton ? "on" : "off", tw, th, tx[0], ty[0], tx[1], ty[1]);
		}
		if (ton && tcount < 400 && d->target != NULL && d->target->width == tw && d->target->height == th &&
		    d->target->bpp == 4 && d->target_level == 0) {
			uint8_t c[16] = { 0 }, m[16] = { 0 }, top[16] = { 0 }, bot[16] = { 0 };
			char line[384];

			(void)sweet_vk_tex_read_texel(vk, d->target, 3, 3, c);
			(void)sweet_vk_tex_read_texel(vk, d->target, tw / 2, th / 2, m);
			/* the red band of run cycle-20261218T145630Z spans the slider's width at one end */
			(void)sweet_vk_tex_read_texel(vk, d->target, tx[0], ty[0], top);
			(void)sweet_vk_tex_read_texel(vk, d->target, tx[1], ty[1], bot);
			tcount++;
			snprintf(line, sizeof(line), "twatch draw %u: %s %016llx + %s %016llx -> %p corner bgra[%u,%u,%u,%u] centre "
			    "bgra[%u,%u,%u,%u] top bgra[%u,%u,%u,%u] bottom bgra[%u,%u,%u,%u] scissor %u,%u %ux%u tex0 %ux%u blend %d %d/%d", idx,
			    p->vertex_name != nil ? [p->vertex_name UTF8String] : "?",
			    p->var != NULL ? (unsigned long long)p->var->vhash : 0ull,
			    p->fragment_name != nil ? [p->fragment_name UTF8String] : "?",
			    p->var != NULL ? (unsigned long long)p->var->fhash : 0ull, (void *)d->target, c[0], c[1], c[2], c[3],
			    m[0], m[1], m[2], m[3], top[0], top[1], top[2], top[3], bot[0], bot[1], bot[2], bot[3], (unsigned)d->scissor_x, (unsigned)d->scissor_y, (unsigned)d->scissor_w,
			    (unsigned)d->scissor_h, d->tex_count > 3 && d->tex[3] != NULL ? d->tex[3]->width : 0,
			    d->tex_count > 3 && d->tex[3] != NULL ? d->tex[3]->height : 0, p->blend, p->src_factor, p->dst_factor);
			smtl_log("%s", line);
		}
	}
	if (npts <= 0 || count >= 3000 || d->target == NULL || d->target->width < 1000 || d->target->height < 2000 ||
	    d->target->bpp != 4 || d->target_level != 0) {
		return;
	}
	for (int k = 0; k < npts; k++) {
		uint8_t px[16] = { 0 };
		char texs[256] = "";
		size_t n = 0;

		if (d->scissor_w != 0 && (wx[k] < d->scissor_x || wx[k] >= d->scissor_x + d->scissor_w ||
		    wy[k] < d->scissor_y || wy[k] >= d->scissor_y + d->scissor_h)) {
			continue;
		}
		static int watch_all = -1;

		if (watch_all < 0) {
			/* SMTL_CA_WATCH_ALL=1: log every draw over a watched pixel, also those that leave it unchanged (last[] is
			 * shared by every target, so "unchanged" hid draws into the screen after one into an offscreen) */
			const char *e = getenv("SMTL_CA_WATCH_ALL");

			watch_all = e != NULL && e[0] == '1';
		}
		if (sweet_vk_tex_read_texel(vk, d->target, wx[k], wy[k], px) != 0 || (!watch_all && memcmp(px, last[k], 4) == 0)) {
			continue;
		}
		for (unsigned t = 0; t < d->tex_count && t < 16 && n < sizeof(texs) - 32; t++) {
			if (d->tex[t] != NULL) {
				n += (size_t)snprintf(texs + n, sizeof(texs) - n, " t%u=%ux%u", t, d->tex[t]->width,
				    d->tex[t]->height);
			}
		}
		count++;
		/* formatted here and logged through "%s", which smtl_log never limits: its per-site cap of 40 lines
		 * swallowed every change after boot (run cycle-20261218T143950Z) */
		char line[384];
		snprintf(line, sizeof(line), "watch p%d draw %u: %s %016llx + %s %016llx -> bgra[%u,%u,%u,%u] (was [%u,%u,%u,%u]) target %p "
		    "scissor %u,%u %ux%u%s", k, idx, p->vertex_name != nil ? [p->vertex_name UTF8String] : "?",
		    p->var != NULL ? (unsigned long long)p->var->vhash : 0ull,
		    p->fragment_name != nil ? [p->fragment_name UTF8String] : "?",
		    p->var != NULL ? (unsigned long long)p->var->fhash : 0ull, px[0], px[1], px[2], px[3], last[k][0],
		    last[k][1], last[k][2], last[k][3], (void *)d->target, (unsigned)d->scissor_x, (unsigned)d->scissor_y,
		    (unsigned)d->scissor_w, (unsigned)d->scissor_h, texs);
		smtl_log("%s", line);
		memcpy(last[k], px, 4);
	}
}

/* SMTL_CA_REDSCAN=x0:y0:x1:y1 (diagnostic): after each CA pass into a screen-sized target, at most every 500 ms,
 * look for opaque pure red (R > 200, G and B < 60) in that rectangle of the CPU mirror, log the red pixels' count
 * and bounding box when it changes, and move the SMTL_CA_WATCH points onto up to 8 red pixels at least 24 pixels
 * apart: the red corners of the Control Center sliders move between boots and the photo-derived points missed
 * them (run cycle-20261218T144806Z). */
static void
smtl_redscan(const uint8_t *pixels, size_t bpr, unsigned w, unsigned h)
{
	static int on = -1;
	static unsigned rx0, ry0, rx1, ry1, scans;
	static unsigned long lastn = ~0ul;
	static uint64_t lastt;
	unsigned long n = 0;
	unsigned bx0 = ~0u, by0 = ~0u, bx1 = 0, by1 = 0, found = 0, fx[SMTL_WATCH_MAX], fy[SMTL_WATCH_MAX];
	uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);

	if (on < 0) {
		const char *e = getenv("SMTL_CA_REDSCAN");

		on = e != NULL && sscanf(e, "%u%*[^0-9]%u%*[^0-9]%u%*[^0-9]%u", &rx0, &ry0, &rx1, &ry1) == 4;
		smtl_log("redscan: %s (%u,%u)-(%u,%u)", on ? "on" : "off", rx0, ry0, rx1, ry1);
	}
	if (!on || pixels == NULL || w < 1000 || h < 2000 || now - lastt < 500000000ull || scans >= 2000) {
		return;
	}
	lastt = now;
	scans++;
	for (unsigned y = ry0; y < ry1 && y < h; y++) {
		const uint8_t *row = pixels + (size_t)y * bpr;

		for (unsigned x = rx0; x < rx1 && x < w; x++) {
			const uint8_t *px = row + (size_t)x * 4;	/* BGRA */
			int near = 0;

			if (!(px[2] > 200 && px[1] < 60 && px[0] < 60 && px[3] > 200)) {
				continue;
			}
			n++;
			bx0 = x < bx0 ? x : bx0;
			by0 = y < by0 ? y : by0;
			bx1 = x > bx1 ? x : bx1;
			by1 = y > by1 ? y : by1;
			for (unsigned k = 0; k < found; k++) {
				near |= (x > fx[k] ? x - fx[k] : fx[k] - x) < 24 && (y > fy[k] ? y - fy[k] : fy[k] - y) < 24;
			}
			if (!near && found < SMTL_WATCH_MAX) {
				fx[found] = x;
				fy[found] = y;
				found++;
			}
		}
	}
	if (n == lastn) {
		return;
	}
	lastn = n;
	{
		char line[384];
		size_t o = (size_t)snprintf(line, sizeof(line), "redscan %u: %lu red px", scans, n);

		if (n > 0) {
			o += (size_t)snprintf(line + o, sizeof(line) - o, " in (%u,%u)-(%u,%u), watch", bx0, by0, bx1, by1);
			for (unsigned k = 0; k < found && o < sizeof(line) - 16; k++) {
				o += (size_t)snprintf(line + o, sizeof(line) - o, " %u:%u", fx[k], fy[k]);
			}
		}
		smtl_log("%s", line);
	}
	if (found > 0) {
		npts = (int)found;
		for (unsigned k = 0; k < found; k++) {
			wx[k] = fx[k];
			wy[k] = fy[k];
			memset(last[k], 0, 4);
		}
	}
}
#undef npts
#undef wx
#undef wy
#undef last

@implementation SweetMTLBlitEncoder

- (id)initWithCommandBuffer:(SweetMTLCommandBuffer *)cmd
{
	self = [super init];
	if (self != nil) {
		command = [cmd retain];
	}
	return self;
}

- (void)dealloc { [command release]; [super dealloc]; }

- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range value:(uint8_t)value
{
	SweetMTLBuffer *b = (SweetMTLBuffer *)buffer;
	uint32_t pattern = (uint32_t)value * 0x01010101u;

	if (command == nil || ![b isKindOfClass:[SweetMTLBuffer class]] ||
	    range.location + range.length > b->length || (range.length & 3)) {
		smtl_log("MTLBlitEncoder: fillBuffer refused (range %lu+%lu)",
		    (unsigned long)range.location, (unsigned long)range.length);
		return;
	}
	if (sweet_vk_fill(command->vk, b->buf, range.location, range.length, pattern) != 0) {
		smtl_log("MTLBlitEncoder: fill submit failed");
	}
}

- (void)copyFromBuffer:(id<MTLBuffer>)source sourceOffset:(NSUInteger)source_offset
    toBuffer:(id<MTLBuffer>)destination destinationOffset:(NSUInteger)destination_offset
    size:(NSUInteger)size
{
	SweetMTLBuffer *s = (SweetMTLBuffer *)source;
	SweetMTLBuffer *d = (SweetMTLBuffer *)destination;
	VkBufferCopy region = { 0 };

	if (command == nil || ![s isKindOfClass:[SweetMTLBuffer class]] ||
	    ![d isKindOfClass:[SweetMTLBuffer class]] ||
	    source_offset + size > s->length || destination_offset + size > d->length) {
		smtl_log("MTLBlitEncoder: copy refused (%lu bytes)", (unsigned long)size);
		return;
	}
	region.srcOffset = source_offset;
	region.dstOffset = destination_offset;
	region.size = size;
	if (sweet_vk_copy(command->vk, s->buf, source_offset, d->buf,
	    destination_offset, size) != 0) {
		smtl_log("MTLBlitEncoder: copy submit failed");
	}
}

/*
 * M5: the CA textures are CPU memory (tools/sweetmetal/SweetMetal.m, SweetMTLTexture), so a texture copy is a
 * row copy. Only regions inside both textures are copied; a format mismatch copies the common prefix of the
 * two row spans (CoreAnimation copies same-format surfaces). GPU-side copies arrive with the VkImage texture
 * path.
 */
- (void)copyFromTexture:(id<MTLTexture>)source_texture sourceSlice:(NSUInteger)source_slice
    sourceLevel:(NSUInteger)source_level sourceOrigin:(MTLOrigin)source_origin
    sourceSize:(MTLSize)source_size toTexture:(id<MTLTexture>)destination_texture
    destinationSlice:(NSUInteger)destination_slice destinationLevel:(NSUInteger)destination_level
    destinationOrigin:(MTLOrigin)destination_origin
{
	SweetMTLTexture *src = (SweetMTLTexture *)source_texture;
	SweetMTLTexture *dst = (SweetMTLTexture *)destination_texture;
	NSUInteger rows, src_pitch, dst_pitch, bytes;

	if (command == nil || ![src isKindOfClass:[SweetMTLTexture class]] ||
	    ![dst isKindOfClass:[SweetMTLTexture class]]) {
		smtl_log("MTLBlitEncoder: texture copy refused (not our textures)");
		return;
	}
	(void)source_slice; (void)source_level; (void)destination_slice; (void)destination_level;
	if (source_origin.x + source_size.width > src->w || source_origin.y + source_size.height > src->h ||
	    destination_origin.x + source_size.width > dst->w || destination_origin.y + source_size.height > dst->h ||
	    source_size.width == 0 || source_size.height == 0) {
		smtl_log("MTLBlitEncoder: texture copy out of bounds (%lux%lu at %lu,%lu -> %lu,%lu)",
		    (unsigned long)source_size.width, (unsigned long)source_size.height,
		    (unsigned long)source_origin.x, (unsigned long)source_origin.y,
		    (unsigned long)destination_origin.x, (unsigned long)destination_origin.y);
		return;
	}
	rows = source_size.height;
	src_pitch = src->bpp * source_size.width;
	dst_pitch = dst->bpp * source_size.width;
	bytes = src_pitch < dst_pitch ? src_pitch : dst_pitch;
	if (src->bpp != dst->bpp) {
		static int once;

		if (!once++) {
			smtl_log("MTLBlitEncoder: texture copy between %u and %u byte pixels (copying %lu bytes per row)",
			    src->bpp, dst->bpp, (unsigned long)bytes);
		}
	}
	[src syncCpu];
	[dst syncCpu];
	for (NSUInteger row = 0; row < rows; row++) {
		memcpy(dst->pixels + (destination_origin.y + row) * dst->bpr + destination_origin.x * dst->bpp,
		    src->pixels + (source_origin.y + row) * src->bpr + source_origin.x * src->bpp, bytes);
	}
	dst->gpu_clean = 0;	/* the copy went to the CPU mirror: the next GPU use uploads it */
	smtl_log("MTLBlitEncoder: texture copy %lux%lu (format %lu -> %lu)", (unsigned long)source_size.width,
	    (unsigned long)source_size.height, (unsigned long)src->pixel_format, (unsigned long)dst->pixel_format);
}

- (void)generateMipmapsForTexture:(id<MTLTexture>)texture
{
	SweetMTLTexture *t = (SweetMTLTexture *)texture;
	struct sweet_vk_tex *g;

	if (command == nil || ![t isKindOfClass:[SweetMTLTexture class]] || t->levels <= 1) {
		return;
	}
	[t syncToGpu];
	g = [t gpuTexture];
	if (g == NULL || sweet_vk_tex_gen_mips(command->vk, g) != 0) {
		smtl_log("MTLBlitEncoder: generateMipmapsForTexture %lux%lu failed", (unsigned long)t->w,
		    (unsigned long)t->h);
	}
}

- (void)endEncoding
{
	ended = 1;
}

- (void)updateFence:(id<MTLFence>)fence { (void)fence; }
- (void)waitForFence:(id<MTLFence>)fence { (void)fence; }

@end


@implementation SweetMTLFunction

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v name:(NSString *)n
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		vk = v;
		name = [n copy];
	}
	return self;
}

- (void)dealloc { [label release]; [name release]; [dev release]; [super dealloc]; }
- (NSString *)name { return name; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }
- (MTLFunctionType)functionType
{
	if ([name isEqualToString:@"m4_vertex"]) {
		return MTLFunctionTypeVertex;
	}
	if ([name isEqualToString:@"m4_fragment"]) {
		return MTLFunctionTypeFragment;
	}
	return MTLFunctionTypeKernel;
}
- (id<MTLDevice>)device { return dev; }

@end

/*
 * M7: the function-constant values a client specialises a function with (CA's fixed_* uber shaders: translated
 * without them, the fragment module has no texture access at all). The key is the FNV-1a 64 hash of the canonical
 * string gen-ca-variants.py builds too: the constants sorted by name, each "name=Type:value;" (Type the MTLDataType
 * suffix, value without spaces), parsed from [MTLFunctionConstantValues description] ("name: N; type:
 * MTLDataTypeT; value: (V)"). Each new (function, hash) is logged once per process as "FCV <hash> <function>
 * n=<count> @<offset>: <entries>" in 200-character pieces; the first variant of a function lists every constant
 * (the template gen-ca-variants.py takes names and types from), later ones only the non-zero values.
 */
NSMutableDictionary *smtl_fc_texts;	/* "function hash" -> @[head, text] (retained: MRC build) */

/* (Re)log a constant set's FCV lines. Called again when no translated pair exists for it: the log transport
 * sometimes interleaves two lines (run cycle-20261218T061058Z lost one set that way). */
static void
smtl_fc_relog(NSString *fn, uint64_t h)
{
	NSArray *e = [smtl_fc_texts objectForKey:[NSString stringWithFormat:@"%@ %016llx", fn, (unsigned long long)h]];
	NSString *head, *text;
	NSUInteger o = 0;

	if (e == nil) {
		return;
	}
	head = e[0];
	text = e[1];
	do {
		NSString *piece = [text substringWithRange:NSMakeRange(o, MIN((NSUInteger)200, [text length] - o))];
		smtl_log("%s @%u: %s", [head UTF8String], (unsigned)o, [piece UTF8String]);
		o += 200;
	} while (o < [text length]);
}

static uint64_t
smtl_fc_hash(NSString *fn, id values)
{
	static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
	static NSMutableSet *seen;		/* "function hash" already logged (retained: MRC build) */
	static NSMutableSet *templates;		/* functions whose full list was logged */
	NSString *desc;
	NSMutableArray *all, *nonzero;
	const char *c;
	uint64_t h = 0xcbf29ce484222325ull;

	if (values == nil || fn == nil) {
		return 0;
	}
	desc = [values description];
	all = [NSMutableArray array];
	nonzero = [NSMutableArray array];
	for (c = [desc UTF8String]; c != NULL && (c = strstr(c, "name: ")) != NULL; ) {
		const char *n = c + 6, *ne = strchr(n, ';');
		const char *t = ne != NULL ? strstr(ne, "type: MTLDataType") : NULL;
		const char *te = t != NULL ? strchr(t + 17, ';') : NULL;
		const char *v = te != NULL ? strstr(te, "value: (") : NULL;
		const char *ve = v != NULL ? strchr(v + 8, ')') : NULL;
		NSMutableString *val;
		int zero = 1;

		if (ve == NULL) {
			break;
		}
		val = [NSMutableString string];
		for (const char *x = v + 8; x < ve; x++) {
			if (*x != ' ') {
				[val appendFormat:@"%c", *x];
				if (*x != '0' && *x != ',') {
					zero = 0;
				}
			}
		}
		NSString *e = [NSString stringWithFormat:@"%.*s=%.*s:%@;", (int)(ne - n), n, (int)(te - (t + 17)), t + 17, val];
		[all addObject:e];
		if (!zero) {
			[nonzero addObject:e];
		}
		c = ve;
	}
	if ([all count] == 0) {
		return 0;
	}
	[all sortUsingSelector:@selector(compare:)];
	[nonzero sortUsingSelector:@selector(compare:)];
	for (NSString *e in all) {
		for (const char *x = [e UTF8String]; *x != '\0'; x++) {
			h = (h ^ (uint8_t)*x) * 0x100000001b3ull;
		}
	}
	NSString *key = [NSString stringWithFormat:@"%@ %016llx", fn, (unsigned long long)h];
	BOOL fresh, full;
	os_unfair_lock_lock(&lock);
	if (seen == nil) {
		seen = [[NSMutableSet alloc] init];
		templates = [[NSMutableSet alloc] init];
	}
	fresh = ![seen containsObject:key] && [seen count] < 400;
	full = fresh && ![templates containsObject:fn];
	if (fresh) {
		[seen addObject:key];
	}
	if (full) {
		[templates addObject:fn];
	}
	os_unfair_lock_unlock(&lock);
	if (fresh) {
		NSString *text = [(full ? all : nonzero) componentsJoinedByString:@""];
		NSString *head = [NSString stringWithFormat:@"FCV %016llx %@ n=%u%s", (unsigned long long)h, fn,
		    (unsigned)[all count], full ? " full" : ""];

		os_unfair_lock_lock(&lock);
		if (smtl_fc_texts == nil) {
			smtl_fc_texts = [[NSMutableDictionary alloc] init];
		}
		[smtl_fc_texts setObject:@[head, text] forKey:key];
		os_unfair_lock_unlock(&lock);
		smtl_fc_relog(fn, h);
	}
	return h;
}

/* M7: a copy of setVertexBytes/setFragmentBytes data the GPU reaches by address (the translated modules read every
 * buffer slot through its device address). One 8 MiB ring per process; the first 4 KiB stay zero and are the
 * address of a slot with nothing bound. A command buffer's draws run at commit, long before the ring wraps. */
#define SMTL_RING_SIZE (8u << 20)
#define SMTL_RING_ZERO 4096u
static id smtl_ring;
static NSUInteger smtl_ring_off = SMTL_RING_ZERO;
static os_unfair_lock smtl_ring_lock = OS_UNFAIR_LOCK_INIT;

static uint64_t
smtl_ring_base(id dev)
{
	if (smtl_ring == nil && dev != nil) {
		smtl_buffer_quiet = 1;
		smtl_ring = [dev newBufferWithLength:SMTL_RING_SIZE options:0];
		smtl_buffer_quiet = 0;
		if (smtl_ring != nil) {
			memset(((SweetMTLBuffer *)smtl_ring)->map, 0, SMTL_RING_ZERO);
			smtl_log("M7: bytes ring %u bytes at %#llx", SMTL_RING_SIZE,
			    (unsigned long long)((SweetMTLBuffer *)smtl_ring)->gpu_address);
		}
	}
	return smtl_ring != nil ? ((SweetMTLBuffer *)smtl_ring)->gpu_address : 0;
}

static uint64_t
smtl_ring_copy(id dev, const void *bytes, NSUInteger length)
{
	uint64_t base, addr;

	if (bytes == NULL || length == 0 || length > 65536) {
		return 0;
	}
	os_unfair_lock_lock(&smtl_ring_lock);
	base = smtl_ring_base(dev);
	if (base == 0) {
		os_unfair_lock_unlock(&smtl_ring_lock);
		return 0;
	}
	if (smtl_ring_off + length > SMTL_RING_SIZE) {
		smtl_ring_off = SMTL_RING_ZERO;
	}
	memcpy((uint8_t *)((SweetMTLBuffer *)smtl_ring)->map + smtl_ring_off, bytes, length);
	addr = base + smtl_ring_off;
	smtl_ring_off = (smtl_ring_off + length + 255) & ~(NSUInteger)255;
	os_unfair_lock_unlock(&smtl_ring_lock);
	return addr;
}

/* M7: metal2vulkan's TextureWord (RESOURCE-ID.md "The texture word") for an unswizzled colour format: the raw
 * MTLPixelFormat in bits 16-31; border texels (bit 3c+b: channel c reads 1 for border colour b = 0 transparent
 * black, 1 opaque black, 2 opaque white); bit 12 where the format has no alpha. */
static uint32_t
smtl_texture_word(NSUInteger fmt)
{
	int alpha = 1, red_only = 0;
	uint32_t w;

	switch (fmt) {
	case 10: case 11: case 12: case 13: case 14: case 20: case 25: case 53: case 54: case 55:	/* R8/R16/R32 */
		alpha = 0; red_only = 1; break;
	case 554: case 555:	/* BGR10_XR(_sRGB) */
		alpha = 0; break;
	default:
		break;
	}
	if (fmt == 550 || fmt == 551) {
		fmt = fmt == 550 ? 80 : 81;	/* held as BGRA8 (smtl_pixel_vk_format): read it as such, not as two planes */
	}
	w = (uint32_t)(fmt & 0xffff) << 16;
	if (fmt == 1) {					/* A8Unorm: alpha only, 1 for opaque black and white */
		return w | (1u << 10) | (1u << 11);
	}
	w |= 1u << 2;					/* red reads 1 for opaque white */
	if (!red_only) {
		w |= (1u << 5) | (1u << 8);		/* green, blue for opaque white */
	}
	if (alpha) {
		w |= (1u << 10) | (1u << 11);		/* alpha for opaque black and white */
	} else {
		w |= (1u << 9) | (1u << 10) | (1u << 11) | (1u << 12);
	}
	return w;
}

@implementation SweetMTLLibrary

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		vk = v;
	}
	return self;
}

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v path:(NSString *)p
{
	self = [self initWithDevice:d vk:v];
	if (self != nil && p != nil) {
		path = [p copy];
	}
	return self;
}

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v path:(NSString *)p data:(NSData *)data
{
	self = [self initWithDevice:d vk:v path:p];
	if (self != nil && data != nil) {
		names = [smtl_metallib_names(data) retain];
		smtl_log("MTLLibrary: %s has %lu functions", p != nil ? [p UTF8String] : "(data)",
		    (unsigned long)[names count]);
	}
	return self;
}

- (void)dealloc { [names release]; [path release]; [label release]; [dev release]; [super dealloc]; }
- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }

- (NSArray<NSString *> *)functionNames
{
	if ([names count] != 0) {	/* M5: the metallib's own names, parsed from its MTLB container */
		return names;
	}
	if (path != nil) {	/* M5 probe: CA's own library - report the names we generated from the metallib */
		NSMutableArray *names = [NSMutableArray arrayWithCapacity:sweet_ca_function_names_count];
		static int logged;

		for (unsigned i = 0; i < sweet_ca_function_names_count; i++) {
			[names addObject:[NSString stringWithUTF8String:sweet_ca_function_names[i]]];
		}
		if (!logged++) {
			smtl_log("M5: functionNames -> %u names from %s", sweet_ca_function_names_count, [path UTF8String]);
		}
		return names;
	}
	return @[@"buf_i3p7", @"m4_vertex", @"m4_fragment"];
}

- (id<MTLFunction>)newFunctionWithName:(NSString *)n
{
	if (path != nil) {
		if ([names count] != 0 && n != nil && ![names containsObject:n]) {
			smtl_log("M5: function \"%s\" is not in %s", [n UTF8String], [path UTF8String]);
		}
		smtl_log("M5: function \"%s\" from %s", n != nil ? [n UTF8String] : "(nil)", [path UTF8String]);
		if (n == nil) {
			return nil;
		}
		return [[SweetMTLFunction alloc] initWithDevice:dev vk:vk name:n];
	}
	if (n == nil || !([n isEqualToString:@"buf_i3p7"] ||
	    [n isEqualToString:@"m4_vertex"] || [n isEqualToString:@"m4_fragment"])) {
		smtl_log("MTLLibrary: no function \"%s\" (M3/M4: buf_i3p7, m4_vertex, m4_fragment)",
		    n != nil ? [n UTF8String] : "(nil)");
		return nil;
	}
	return [[SweetMTLFunction alloc] initWithDevice:dev vk:vk name:n];
}

/* CA loads its functions by descriptor (MTLFunctionDescriptor), not by name (M5 probe: backboardd aborted
 * with "Metal failed to load fragment function" while this was forwarded). */
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor error:(NSError **)err
{
	(void)err;
	if (descriptor == nil) {
		return nil;
	}
	smtl_log("M5: function descriptor \"%s\"%s", [[descriptor name] UTF8String],
	    [descriptor specializedName] != nil ? " (specialized)" : "");
	{
		SweetMTLFunction *f = (SweetMTLFunction *)[self newFunctionWithName:[descriptor name]];

		if (f != nil && [descriptor constantValues] != nil) {
			f->fc_hash = smtl_fc_hash([descriptor name], [descriptor constantValues]);
			f->fc_set = f->fc_hash != 0;
		}
		return f;
	}
}

- (id<MTLFunction>)newFunctionWithName:(NSString *)n constantValues:(id)values
    error:(NSError **)err
{
	(void)err;
	{
		SweetMTLFunction *f = (SweetMTLFunction *)[self newFunctionWithName:n];

		if (f != nil && values != nil) {
			f->fc_hash = smtl_fc_hash(n, values);
			f->fc_set = f->fc_hash != 0;
		}
		return f;
	}
}

/* private variant MapKit's snapshot service uses (1991 calls, run cycle-20261217T144651Z); the archive is not consulted */
- (id<MTLFunction>)newFunctionWithName:(NSString *)n constantValues:(id)values pipelineLibrary:(id)library
    error:(NSError **)err
{
	(void)library;
	return [self newFunctionWithName:n constantValues:values error:err];
}

@end

@implementation SweetMTLComputePipeline

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		vk = v;
	}
	return self;
}

- (void)dealloc { [label release]; [dev release]; [super dealloc]; }
- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }
- (NSUInteger)maxTotalThreadsPerThreadgroup { return 64; }
- (NSUInteger)threadExecutionWidth { return 64; }

@end

@implementation SweetMTLComputeEncoder

- (void)setLabel:(NSString *)s { (void)s; }	/* debug markers: nothing to record */
- (NSString *)label { return nil; }
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }
- (void)insertDebugSignpost:(NSString *)s { (void)s; }

- (id)initWithCommandBuffer:(SweetMTLCommandBuffer *)cmd
{
	self = [super init];
	if (self != nil) {
		command = [cmd retain];
	}
	return self;
}

- (void)dealloc { [command release]; [super dealloc]; }

- (void)setComputePipelineState:(id<MTLComputePipelineState>)state
{
	[command->pipeline release];
	command->pipeline = [state retain];
}

- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index != 0) {
		smtl_log("MTLComputeEncoder: only buffer index 0 is supported (got %lu)",
		    (unsigned long)index);
		return;
	}
	[command->buffer release];
	command->buffer = [buffer retain];
	command->buffer_offset = offset;
}

- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)threads
{
	command->groups = groups;
	command->threads = threads;
}

- (void)endEncoding { ended = 1; }
- (void)updateFence:(id<MTLFence>)fence { (void)fence; }
- (void)waitForFence:(id<MTLFence>)fence { (void)fence; }

@end


@implementation SweetMTLSamplerState

- (id)initWithDevice:(id)d sampler:(VkSampler)s
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		vk_sampler = s;
	}
	return self;
}

- (void)dealloc
{
	struct sweet_vk *vk = sweet_device_vk(dev);

	if (vk_sampler != VK_NULL_HANDLE && vk != NULL) {
		sweet_vk_sampler_destroy(vk, vk_sampler);
	}
	[label release];
	[dev release];
	[super dealloc];
}

- (id<MTLDevice>)device { return dev; }
- (MTLSamplerDescriptor *)descriptor { return nil; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }

@end

@implementation SweetMTLHeap

- (id)initWithDevice:(id)d size:(NSUInteger)size
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		heap_size = size;
	}
	return self;
}

- (void)dealloc { [dev release]; [super dealloc]; }
- (id<MTLDevice>)device { return dev; }
- (NSUInteger)size { return heap_size; }
- (NSUInteger)usedSize { return used; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment { (void)alignment; return heap_size - used; }
- (MTLStorageMode)storageMode { return MTLStorageModeShared; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHeapType)type { return MTLHeapTypeAutomatic; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { return state; }

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
	id<MTLBuffer> b = [(id<MTLDevice>)dev newBufferWithLength:length options:options];

	used += length;
	return b;
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
	id<MTLTexture> t = [(id<MTLDevice>)dev newTextureWithDescriptor:descriptor];

	used += [descriptor width] * [descriptor height] * 4;
	return t;
}

@end

/*
 * Purgeable textures. CA keeps released render targets in a cache and marks them volatile, counting on the
 * system to take that memory back under pressure. Nothing did here: backboardd's device memory grew to the
 * kernel's 1 GiB cap (run cycle-20261218T185406Z: 33 screen-sized 1127x2438 targets held, 997 MiB), after
 * which new textures failed and widgets showed stale memory. Volatile textures with a GPU image are listed;
 * when an allocation fails, or the held total passes SMTL_PURGE_MIB (default 896), their images are freed
 * and they report MTLPurgeableStateEmpty, as Metal does, so CA redraws them before use.
 */
#define SMTL_VOLATILE_MAX 2048
static SweetMTLTexture *smtl_volatile[SMTL_VOLATILE_MAX];
static os_unfair_lock smtl_volatile_lock = OS_UNFAIR_LOCK_INIT;

static void
smtl_volatile_add(SweetMTLTexture *t)
{
	os_unfair_lock_lock(&smtl_volatile_lock);
	if (!t->in_volatile && smtl_volatile_n < SMTL_VOLATILE_MAX) {
		smtl_volatile[smtl_volatile_n++] = t;
		t->in_volatile = 1;
	}
	os_unfair_lock_unlock(&smtl_volatile_lock);
}

static void
smtl_volatile_remove(SweetMTLTexture *t)
{
	os_unfair_lock_lock(&smtl_volatile_lock);
	if (t->in_volatile) {
		for (unsigned i = 0; i < smtl_volatile_n; i++) {
			if (smtl_volatile[i] == t) {
				smtl_volatile[i] = smtl_volatile[--smtl_volatile_n];
				break;
			}
		}
		t->in_volatile = 0;
	}
	os_unfair_lock_unlock(&smtl_volatile_lock);
}

/* free the GPU images of volatile textures, largest first, until `want` bytes are free (0: all); returns bytes */
static unsigned long long
smtl_purge_volatile(struct sweet_vk *vk, unsigned long long want)
{
	unsigned long long freed = 0;

	if (vk == NULL) {
		return 0;
	}
	(void)sweet_vk_flush(vk);
	os_unfair_lock_lock(&smtl_volatile_lock);
	while (smtl_volatile_n > 0 && (want == 0 || freed < want)) {
		unsigned best = 0;
		SweetMTLTexture *t;
		unsigned long long sz;

		for (unsigned i = 1; i < smtl_volatile_n; i++) {
			if (smtl_volatile[i]->w * smtl_volatile[i]->h * smtl_volatile[i]->bpp >
			    smtl_volatile[best]->w * smtl_volatile[best]->h * smtl_volatile[best]->bpp) {
				best = i;
			}
		}
		t = smtl_volatile[best];
		smtl_volatile[best] = smtl_volatile[--smtl_volatile_n];
		t->in_volatile = 0;
		sz = (unsigned long long)t->w * t->h * t->bpp;
		if (t->gpu_ready && !t->gpu_direct) {
			sweet_vk_tex_destroy(vk, &t->gpu);
			memset(&t->gpu, 0, sizeof(t->gpu));
			t->gpu_ready = t->gpu_attempted = t->gpu_clean = t->cpu_stale = 0;
			t->purge_state = 4;
			freed += sz;
			smtl_purged++;
			smtl_purged_mib += sz >> 20;
		}
	}
	os_unfair_lock_unlock(&smtl_volatile_lock);
	return freed;
}

/*
 * Eviction. CA never gives its cached render surfaces back (CA::OGL::MetalContext::create_surface from
 * RenderSurface::set_dest, capture_backdrop, filter_backdrop, PingPongState: run cycle-20261218T191850Z),
 * never marks them volatile and keeps them past currentAllocatedSize; backboardd's device memory reached the
 * kernel's 1 GiB cap within ~2 minutes of use every time. Own-memory textures keep a CPU copy of their pixels and
 * IOSurface textures have the surface, so their GPU image can go (ca76, run cycle-20261218T195151Z: with only
 * own-memory ones evictable 995 MiB stayed held by surface textures, 220 MiB of it imported): the least recently used ones (none used in the last 250 ms) are read back if a
 * pass changed them, their image freed, and they upload again on their next use. Before an allocation would
 * pass SMTL_PURGE_MIB (default 896) of held memory, and after a refused one.
 */
#define SMTL_RESIDENT_MAX 4096
static SweetMTLTexture *smtl_resident[SMTL_RESIDENT_MAX];

static void
smtl_resident_add(SweetMTLTexture *t)
{
	os_unfair_lock_lock(&smtl_volatile_lock);
	if (!t->in_resident && smtl_resident_n < SMTL_RESIDENT_MAX) {
		smtl_resident[smtl_resident_n++] = t;
		t->in_resident = 1;
	}
	os_unfair_lock_unlock(&smtl_volatile_lock);
}

static void
smtl_resident_remove(SweetMTLTexture *t)
{
	os_unfair_lock_lock(&smtl_volatile_lock);
	if (t->in_resident) {
		for (unsigned i = 0; i < smtl_resident_n; i++) {
			if (smtl_resident[i] == t) {
				smtl_resident[i] = smtl_resident[--smtl_resident_n];
				break;
			}
		}
		t->in_resident = 0;
	}
	os_unfair_lock_unlock(&smtl_volatile_lock);
}

static unsigned long long smtl_evict_idle(struct sweet_vk *vk, unsigned long long want, uint64_t idle_ns,
    unsigned long long readback_max);
#define smtl_evict(vk, want) smtl_evict_idle((vk), (want), 250000000ull, ~0ull)

@implementation SweetMTLTexture

- (id)initWithDevice:(id)d width:(NSUInteger)width height:(NSUInteger)height
    format:(NSUInteger)format
{
	self = [super init];
	if (self == nil) {
		return nil;
	}
	dev = [d retain];
	w = width;
	h = height;
	pixel_format = format;
	bpp = smtl_format_bpp(format);
	smtl_log("ONCE texture %lux%lu fmt %lu bpp %u (own memory)", (unsigned long)w, (unsigned long)h,
	    (unsigned long)format, bpp);
	if (bpp == 0) {
		smtl_log("MTLTexture: format %lu has no known pixel size", (unsigned long)format);
		[self release];
		return nil;
	}
	bpr = w * bpp;
	owns_pixels = 1;
	smtl_tex_counted = 1;
	__sync_fetch_and_add(&smtl_tex_live, 1);
	if (w * h >= 1000000) {
		__sync_fetch_and_add(&smtl_tex_big_live, 1);
		smtl_big_texture_witness((unsigned long)w, (unsigned long)h);
		os_unfair_lock_lock(&smtl_big_lock);
		if (smtl_big_n < SMTL_BIG_MAX) {
			smtl_big[smtl_big_n++] = self;
		}
		os_unfair_lock_unlock(&smtl_big_lock);
		if (smtl_perf_on()) {
			int nb = __sync_add_and_fetch(&smtl_big_seen, 1);

			rr_watch = nb >= 6 && nb <= 8;
		}
	}
	gpu_attempted = gpu_ready = gpu_clean = 0;
	pixels = calloc(w * h, bpp);
	if (width == 0 || height == 0 || pixels == NULL) {
		[self release];
		return nil;
	}
	smtl_log("MTLTexture: %lux%lu format %lu (%u bytes per pixel)", (unsigned long)w, (unsigned long)h,
	    (unsigned long)format, bpp);
	return self;
}

/* Stage M4b: a texture backed by an IOSurface (newTextureWithDescriptor:iosurface:plane:). */
- (id)initWithDevice:(id)d width:(NSUInteger)width height:(NSUInteger)height
    format:(NSUInteger)format base:(void *)base bytesPerRow:(NSUInteger)bytes_per_row
{
	self = [super init];
	if (self == nil) {
		return nil;
	}
	dev = [d retain];
	w = width;
	h = height;
	pixel_format = format;
	bpp = smtl_format_bpp(format);
	smtl_log("ONCE texture %lux%lu fmt %lu bpp %u (IOSurface)", (unsigned long)w, (unsigned long)h,
	    (unsigned long)format, bpp);
	bpr = bytes_per_row ? bytes_per_row : width * bpp;
	owns_pixels = 0;
	smtl_tex_counted = 1;
	__sync_fetch_and_add(&smtl_tex_live, 1);
	if (w * h >= 1000000) {
		__sync_fetch_and_add(&smtl_tex_big_live, 1);
	}
	gpu_attempted = gpu_ready = gpu_clean = 0;
	pixels = base;
	if (bpp == 0 || width == 0 || height == 0 || pixels == NULL || bpr < width * bpp) {
		[self release];
		return nil;
	}
	smtl_log("MTLTexture: %lux%lu format %lu over an IOSurface (row %lu)", (unsigned long)w,
	    (unsigned long)h, (unsigned long)format, (unsigned long)bpr);
	return self;
}

- (void)dealloc
{
	struct sweet_vk *vk = sweet_device_vk(dev);

	smtl_volatile_remove(self);
	smtl_resident_remove(self);
	if (smtl_tex_counted) {
		__sync_fetch_and_sub(&smtl_tex_live, 1);
		if (w * h >= 1000000) {
			__sync_fetch_and_sub(&smtl_tex_big_live, 1);
			os_unfair_lock_lock(&smtl_big_lock);
			for (unsigned i = 0; i < smtl_big_n; i++) {
				if (smtl_big[i] == (void *)self) {
					smtl_big[i] = smtl_big[--smtl_big_n];
					break;
				}
			}
			os_unfair_lock_unlock(&smtl_big_lock);
		}
	}
	if (gpu_ready && vk != NULL) {
		sweet_vk_tex_destroy(vk, &gpu);
	}
	if (owns_pixels) {
		free(pixels);
	}
	if (w * h >= 65536) {
		smtl_memmark("large texture freed");
	}
	[label release];
	[dev release];
	[super dealloc];
}

/* M5: the VkImage for this texture, created on first use. NULL when the format has no Vulkan equivalent
 * or the device has no Vulkan side (the M4 CPU-only paths). */
- (struct sweet_vk_tex *)gpuTexture
{
	struct sweet_vk *vk = sweet_device_vk(dev);
	int vk_format = smtl_pixel_vk_format(pixel_format);

	last_use = clock_gettime_nsec_np(CLOCK_MONOTONIC);
	if (gpu_ready) {
		return &gpu;
	}
	if (gpu_attempted || vk == NULL || vk_format == 0 || bpp == 0 || w == 0 || h == 0) {
		return NULL;
	}
	gpu_attempted = 1;
	if (surface_id != 0 && surface_size != 0 && !owns_pixels && bpp == 4 && levels <= 1 && getenv("SMTL_NO_IMPORT") == NULL &&
	    sweet_vk_tex_import(vk, vk_format, bpp, (uint32_t)w, (uint32_t)h, (uint32_t)bpr, surface_id, surface_size, &gpu) == 0) {
		/* the GPU draws into the surface itself: nothing to upload or read back, only the CPU cache to keep in step */
		gpu_ready = 1;
		gpu_direct = 1;
		gpu_clean = 0;	/* syncToGpu writes back what the CPU cache holds of the surface */
		smtl_resident_add(self);
		return &gpu;
	}
	{
		static unsigned long long limit;
		unsigned long long need = (unsigned long long)w * h * bpp;

		if (limit == 0) {
			const char *e = getenv("SMTL_PURGE_MIB");

			/*
			 * 896: CA keeps 600..900 MiB in use while animating. At 640 the eviction read back ~870 textures in a
			 * 15 min run, frames up to 226 ms, and the read-back pixels drove the system compressor (run
			 * cycle-20261219T124752Z); at 896: 176 read back, no frame over 50 ms (cycle-20261219T131447Z).
			 * The kernel refuses past 1 GiB per client (SweetMaliCSF.cpp CSF_MAX_WIRED).
			 */
			limit = (unsigned long long)(e != NULL && atoi(e) > 0 ? atoi(e) : 896) << 20;
		}
		if (sweet_vk_mem_held() + need > limit) {
			(void)smtl_purge_volatile(vk, sweet_vk_mem_held() + need - limit);
		}
		if (sweet_vk_mem_held() + need > limit) {
			(void)smtl_evict(vk, sweet_vk_mem_held() + need - limit + (64ull << 20));
		}
	}
	if (purge_state == 4) {
		purge_state = 2;	/* a purged texture used again: it is in use, its contents start empty */
	}
	if (sweet_vk_tex_create_levels(vk, vk_format | (pixel_format == 1 ? SWEET_VK_ALPHA_IN_RED : 0), bpp, (uint32_t)w,
	    (uint32_t)h, levels ? levels : 1, &gpu) != 0 &&
	    (smtl_purge_volatile(vk, 0) + smtl_evict(vk, 256ull << 20) == 0 ||
	    sweet_vk_tex_create_levels(vk, vk_format | (pixel_format == 1 ? SWEET_VK_ALPHA_IN_RED : 0), bpp, (uint32_t)w,
	    (uint32_t)h, levels ? levels : 1, &gpu) != 0)) {
		smtl_log("MTLTexture: no GPU texture for %lux%lu format %lu", (unsigned long)w,
		    (unsigned long)h, (unsigned long)pixel_format);
		return NULL;
	}
	gpu_ready = 1;
	gpu_clean = 0;
	if (pixels != NULL) {
		smtl_resident_add(self);
	}
	return &gpu;
}

/* Push the CPU mirror into the VkImage (no-op when the image already matches it). */
- (int)syncToGpu
{
	struct sweet_vk *vk = sweet_device_vk(dev);
	struct sweet_vk_tex *t;

	if (gpu_clean) {
		return 0;
	}
	t = [self gpuTexture];
	if (t == NULL || vk == NULL) {
		return -1;
	}
	if (gpu_direct) {
		/* CPU writes still in the data cache reach the memory the GPU reads, and cannot be written back later over
		 * what the GPU draws (clean + invalidate to the point of coherency) */
		smtl_cache_flush(pixels, bpr * h);
		if (t->tiled) {
			(void)sweet_vk_tex_tile_xfer(vk, t, 0, 0, 0, (uint32_t)w, (uint32_t)h);	/* the CPU's writes into the tiled image */
		}
		gpu_clean = 1;
		return 0;
	}
	if (sweet_vk_tex_upload(vk, t, pixels, (unsigned)bpr) != 0) {
		return -1;
	}
	gpu_clean = 1;
	return 0;
}

/* Pull the VkImage back into the CPU mirror (after a render pass wrote it). */
- (void)syncFromGpu
{
	struct sweet_vk *vk = sweet_device_vk(dev);

	if (!gpu_ready || !gpu_clean || pixels == NULL || vk == NULL) {
		return;
	}
	if (gpu_direct) {
		if (gpu.tiled) {
			smtl_tile_note(self, 0, 0, (uint32_t)w, (uint32_t)h);
		}
		[self gpuDrew];
		return;
	}
	smtl_download_witness((unsigned long)w, (unsigned long)h, bpp);
	if (sweet_vk_tex_download(vk, &gpu, pixels, (unsigned)bpr) != 0) {
		smtl_log("MTLTexture: download of %lux%lu failed", (unsigned long)w, (unsigned long)h);
		return;
	}
	cpu_stale = 0;
}

/* Pull one rectangle of the VkImage back (a pass that loaded the target changed only that). */
- (void)syncFromGpuX:(uint32_t)x y:(uint32_t)y w:(uint32_t)rw h:(uint32_t)rh
{
	struct sweet_vk *vk = sweet_device_vk(dev);

	if (!gpu_ready || !gpu_clean || pixels == NULL || vk == NULL) {
		return;
	}
	if (gpu_direct) {
		if (gpu.tiled) {
			smtl_tile_note(self, x, y, rw, rh);	/* what the pass changed goes to the surface at commit */
		}
		[self gpuDrew];
		return;
	}
	if (sweet_vk_tex_download_rect(vk, &gpu, x, y, rw, rh, pixels, (unsigned)bpr) != 0) {
		smtl_log("MTLTexture: download of %ux%u at %u,%u of %lux%lu failed", rw, rh, x, y, (unsigned long)w,
		    (unsigned long)h);
	}
}

/* A direct (imported) image after a pass drew it (and the batch went out): drop the CPU cache's stale lines of the
 * surface so that the CPU readers (the framebuffer's present copy, getBytes) see what the GPU wrote. */
- (void)gpuDrew
{
	if (gpu_direct && pixels != NULL) {
		smtl_cache_flush(pixels, bpr * h);
	}
}

/* Before the CPU reads or partly writes `pixels`: fetch what the GPU drew since the last read-back. */
- (void)syncCpu
{
	if (gpu_ready && gpu_direct && gpu.tiled && tile_x0 < tile_x1 && tile_y0 < tile_y1) {
		/* the CPU reads the surface: what only the tiled image holds goes there first (left out at commit, smtl_tile_flush) */
		struct sweet_vk *vk = sweet_device_vk(dev);

		if (vk != NULL) {
			smtl_tile_push(vk, self);
			(void)sweet_vk_flush(vk);
			smtl_tile_lazy_late++;
		}
	}
	if (cpu_stale) {
		[self syncFromGpu];
		cpu_stale = 0;
	}
}
- (id)retain
{
	id r = [super retain];

	if (rr_watch) {
		smtl_rr_note(self, "retain", (unsigned long)[self retainCount]);
	}
	return r;
}
- (oneway void)release
{
	if (rr_watch) {
		smtl_rr_note(self, "release", (unsigned long)[self retainCount] - 1);
	}
	[super release];
}
- (id)autorelease
{
	if (rr_watch) {
		smtl_rr_note(self, "autorelease", (unsigned long)[self retainCount]);
	}
	return [super autorelease];
}
- (NSUInteger)width { return w; }
- (NSUInteger)height { return h; }
- (NSUInteger)depth { return 1; }
- (NSUInteger)mipmapLevelCount { return gpu_ready && gpu.levels ? gpu.levels : levels ? levels : 1; }
- (NSUInteger)sampleCount { return 1; }
- (NSUInteger)pixelFormat { return pixel_format; }
- (NSUInteger)storageMode { return storage_mode; }
/* MTLPurgeableState: 1 keep current (query), 2 non-volatile, 3 volatile, 4 empty; returns the previous state */
- (NSUInteger)setPurgeableState:(NSUInteger)state
{
	unsigned prev = purge_state ? purge_state : 2;

	if (state < 5) {
		smtl_purge_calls[state]++;
	}
	if (state <= 1 || state > 4 || !owns_pixels) {
		return prev;	/* IOSurface textures: their memory is the surface's, nothing to give back */
	}
	if (state == 3) {
		purge_state = 3;
		if (gpu_ready) {
			smtl_volatile_add(self);
		}
		return prev;
	}
	smtl_volatile_remove(self);
	if (state == 4 && gpu_ready) {
		struct sweet_vk *vk = sweet_device_vk(dev);

		if (vk != NULL) {
			(void)sweet_vk_flush(vk);
			sweet_vk_tex_destroy(vk, &gpu);
			memset(&gpu, 0, sizeof(gpu));
		}
		gpu_ready = gpu_attempted = gpu_clean = cpu_stale = 0;
	}
	purge_state = state == 4 ? 4 : 2;
	return prev;
}
- (NSUInteger)cpuCacheMode { return 0; }	/* MTLCPUCacheModeDefaultCache */
- (NSUInteger)hazardTrackingMode { return 2; }	/* MTLHazardTrackingModeTracked: we finish every pass before returning */
- (unsigned)bytesPerPixel { return bpp; }
- (NSUInteger)usage { return usage; }
- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }

- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)bytes_per_row
    fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
{
	(void)level;
	smtl_memmark("texture getBytes");
	{
		static int n;

		if (smtl_memdiag_on() && n++ < 8) {
			smtl_log("M6 mem: getBytes %p %lux%lu retainCount %lu into %p row %lu region %lux%lu", (void *)self, (unsigned long)w,
			    (unsigned long)h, (unsigned long)[self retainCount], bytes, (unsigned long)bytes_per_row,
			    (unsigned long)region.size.width, (unsigned long)region.size.height);
		}
	}
	if (bytes == NULL || region.origin.x + region.size.width > w ||
	    region.origin.y + region.size.height > h) {
		return;
	}
	[self syncCpu];
	for (NSUInteger row = 0; row < region.size.height; row++) {
		memcpy((uint8_t *)bytes + row * bytes_per_row,
		    pixels + (region.origin.y + row) * bpr + region.origin.x * bpp,
		    region.size.width * bpp);
	}
}

/* CA uploads through the slice variant (M5 run cycle-20261207T015830Z); our textures are 2D. */
- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
    withBytes:(const void *)bytes bytesPerRow:(NSUInteger)bytes_per_row
    bytesPerImage:(NSUInteger)bytes_per_image
{
	(void)slice;
	(void)bytes_per_image;
	[self replaceRegion:region mipmapLevel:level withBytes:bytes bytesPerRow:bytes_per_row];
}

- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
    withBytes:(const void *)bytes bytesPerRow:(NSUInteger)bytes_per_row
{
	(void)level;
	[self syncCpu];	/* a partial write must land on the current pixels, not a stale mirror */
	gpu_clean = 0;
	if (bytes == NULL || region.origin.x + region.size.width > w ||
	    region.origin.y + region.size.height > h) {
		return;
	}
	for (NSUInteger row = 0; row < region.size.height; row++) {
		memcpy(pixels + (region.origin.y + row) * bpr + region.origin.x * bpp,
		    (const uint8_t *)bytes + row * bytes_per_row, region.size.width * bpp);
	}
}

@end

/*
 * Panel twins (xnu 0427 selectors 120/121, as libsweetgl does them; SMTL_PANELTWIN=0 turns them off). The kernel
 * scales CA's 1125x2436 display surface to the 1440x3119 panel area with the CPU in present(): 47..54 ms per
 * present while animating (run cycle-20261218T204721Z, sweetfb_copytime), the frame-rate ceiling. backboardd's
 * display surfaces get a twin IOSurface of exactly the scaled size, imported as GPU memory; after each commit that
 * drew a display surface the GPU scales it (linear blit) into its twin, and present() copies the twin 1:1.
 * Display surfaces: imported, BGRA8, exactly the logical size, created by this process (the kernel refuses a twin
 * for another process' surface, xnu 0443; such a surface is remembered and skipped). Framebuffer RAM only.
 */
/* IOKit's user-client calls (linked with -framework IOKit; the iOS SDK carries no IOKit headers) */
typedef mach_port_t smtl_io_object_t;
extern CFMutableDictionaryRef IOServiceMatching(const char *name);
extern smtl_io_object_t IOServiceGetMatchingService(mach_port_t main_port, CFDictionaryRef matching);
extern kern_return_t IOServiceOpen(smtl_io_object_t service, task_port_t owning_task, uint32_t type, mach_port_t *connect);
extern kern_return_t IOConnectCallMethod(mach_port_t connection, uint32_t selector, const uint64_t *input,
    uint32_t input_cnt, const void *input_struct, size_t input_struct_cnt, uint64_t *output, uint32_t *output_cnt,
    void *output_struct, size_t *output_struct_cnt);

#define SMTL_TWINS 4
#define SMTL_TWIN_FAILS 1000000	/* twin creations failing in a row before the twins are turned off: never (run cycle-20261226T223447Z: 20 in a row turned them off, CPU scaling copy = torn, soft picture) */
static unsigned smtl_twin_fails_in_row;
static struct smtl_twin {
	unsigned disp;		/* display surface id (0 = free) */
	SweetMTLTexture *src;	/* its texture (retained) */
	IOSurfaceRef surf;	/* the twin */
	struct sweet_vk_tex tex;	/* the twin's image (imported) */
} smtl_twin[SMTL_TWINS];
static int smtl_twin_state;	/* 0 not set up, 1 on, -1 off */
static uint32_t smtl_twin_conn, smtl_twin_sw, smtl_twin_sh, smtl_twin_lw, smtl_twin_lh;
static unsigned smtl_twin_next, smtl_twin_refused[64], smtl_twin_nref;	/* refused: a ring */
static SweetMTLTexture *smtl_twin_pending[SMTL_TWINS];
static unsigned smtl_twin_npending;

/*
 * Pixel probe (2026-12-28, SMTL_PIXPROBE=0 turns it off): the speed benches saw no colours, so a tile-fetch bug that turned
 * the whole screen red/black (ca191, ca192) passed them. Each perf row samples a 32 x 64 grid of every panel twin (the
 * scaled picture the kernel copies to the panel, CPU-visible IOSurface memory; read only, no lock, a frame being written
 * just mixes two frames) and logs the mean colour and the share of red, black and white samples. A run's rows can then be
 * compared with a known good run; it does not replace looking at the screen.
 */
static void
smtl_pixprobe(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_PIXPROBE");

		on = e == NULL || *e != '0';
	}
	if (!on || smtl_twin_state != 1) {
		return;
	}
	for (unsigned i = 0; i < SMTL_TWINS; i++) {
		const uint8_t *base;
		size_t bpr, w, h;
		unsigned long sb = 0, sg = 0, sr = 0, n = 0, red = 0, black = 0, white = 0;

		if (smtl_twin[i].disp == 0 || smtl_twin[i].surf == NULL) {
			continue;
		}
		base = IOSurfaceGetBaseAddress(smtl_twin[i].surf);
		bpr = IOSurfaceGetBytesPerRow(smtl_twin[i].surf);
		w = IOSurfaceGetWidth(smtl_twin[i].surf);
		h = IOSurfaceGetHeight(smtl_twin[i].surf);
		if (base == NULL || w < 32 || h < 64) {
			continue;
		}
		for (size_t gy = 0; gy < 64; gy++) {
			const uint8_t *row = base + (gy * h / 64 + h / 128) * bpr;

			for (size_t gx = 0; gx < 32; gx++) {
				const uint8_t *px = row + (gx * w / 32 + w / 64) * 4;	/* BGRA8 */
				unsigned b = px[0], g = px[1], r = px[2];

				sb += b;
				sg += g;
				sr += r;
				n++;
				red += r >= 128 && g < 64 && b < 64;
				black += r < 16 && g < 16 && b < 16;
				white += r > 240 && g > 240 && b > 240;
			}
		}
		smtl_log("perf pixels: twin of surface %u %zux%zu mean rgb %lu/%lu/%lu red %lu%% black %lu%% white %lu%%",
		    smtl_twin[i].disp, w, h, sr / n, sg / n, sb / n, red * 100 / n, black * 100 / n, white * 100 / n);
	}
}

/* a display surface whose panel twin is registered with the kernel: the panel shows the twin, not the surface */
static int
smtl_twin_has(SweetMTLTexture *t)
{
	if (smtl_twin_state != 1 || t->surface_id == 0) {
		return 0;
	}
	for (unsigned i = 0; i < SMTL_TWINS; i++) {
		if (smtl_twin[i].disp == t->surface_id && smtl_twin[i].src == t) {
			return 1;
		}
	}
	return 0;
}

/* a twin goes away: the kernel shows the surface itself again, so it gets what only the tiled image holds */
static void
smtl_twin_late_push(SweetMTLTexture *t)
{
	if (t != nil && t->gpu_ready && t->gpu.tiled && t->tile_x0 < t->tile_x1 && t->tile_y0 < t->tile_y1) {
		smtl_tile_push(sweet_device_vk(t->dev), t);
		smtl_tile_lazy_late++;
	}
}

static void
smtl_twin_off(const char *why, int e)
{
	for (unsigned i = 0; i < SMTL_TWINS; i++) {	/* the kernel must not keep copying twins nobody refreshes */
		if (smtl_twin[i].disp != 0) {
			uint64_t in[2] = { smtl_twin[i].disp, 0 };

			smtl_twin_late_push(smtl_twin[i].src);

			(void)IOConnectCallMethod(smtl_twin_conn, 121, in, 2, NULL, 0, NULL, NULL, NULL, NULL);
			smtl_twin[i].disp = 0;	/* the GPU image and IOSurface stay: cheaper than a racy teardown */
		}
	}
	smtl_twin_state = -1;
	smtl_log("panel twin OFF: %s (%#x); the kernel keeps its CPU scaling copy", why, e);
}

static void
smtl_twin_setup(void)
{
	const char *e = getenv("SMTL_PANELTWIN");
	const char *me = getprogname();
	smtl_io_object_t svc;
	uint64_t out[9] = { 0 };
	uint32_t n = 9;
	kern_return_t r;

	smtl_twin_state = -1;
	if ((e != NULL && e[0] == '0') || me == NULL || strcmp(me, "backboardd") != 0) {
		return;
	}
	svc = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("AppleCLCD"));
	if (svc == MACH_PORT_NULL || IOServiceOpen(svc, mach_task_self(), 0, &smtl_twin_conn) != KERN_SUCCESS) {
		smtl_twin_off("no AppleCLCD connection", 0);
		return;
	}
	r = IOConnectCallMethod(smtl_twin_conn, 120, NULL, 0, NULL, 0, out, &n, NULL, NULL);
	if (r != KERN_SUCCESS || n < 8 || out[4] == 0 || out[5] == 0) {
		smtl_twin_off("selector 120", r);
		return;
	}
	smtl_twin_lw = (uint32_t)out[2];
	smtl_twin_lh = (uint32_t)out[3];
	smtl_twin_sw = (uint32_t)out[4];
	smtl_twin_sh = (uint32_t)out[5];
	smtl_twin_state = 1;
	smtl_log("panel twin ON: panel %llux%llu, logical %ux%u, twin %ux%u", (unsigned long long)out[0],
	    (unsigned long long)out[1], smtl_twin_lw, smtl_twin_lh, smtl_twin_sw, smtl_twin_sh);
}

/* runCaPass: an imported target was drawn; a display surface among them gets its twin refreshed at commit */
static void
smtl_twin_note(id target)
{
	SweetMTLTexture *t = (SweetMTLTexture *)target;

	if (smtl_twin_state == 0) {
		smtl_twin_setup();
	}
	if (smtl_twin_state != 1 || t->pixel_format != 80 || t->w != smtl_twin_lw || t->h != smtl_twin_lh ||
	    t->surface_id == 0) {
		return;
	}
	for (unsigned i = 0; i < smtl_twin_nref && i < 64; i++) {
		if (smtl_twin_refused[i] == t->surface_id) {
			return;
		}
	}
	for (unsigned i = 0; i < smtl_twin_npending; i++) {
		if (smtl_twin_pending[i] == t) {
			return;
		}
	}
	if (smtl_twin_npending < SMTL_TWINS) {
		smtl_twin_pending[smtl_twin_npending++] = [t retain];
	}
}

/*
 * Tiled surfaces (sweet_vk.c sweet_vk_tex_tile): every pass's dirty rectangle was copied to the surface at its end, ~1 GB per
 * second while swiping because CA draws the display surface in several passes a frame (run cycle-20261227T050619Z). The
 * rectangles are now joined per surface and copied once, at commit, before the batch goes out (and before an eviction).
 */
#define SMTL_TILE_PENDING 16
static SweetMTLTexture *smtl_tile_pending[SMTL_TILE_PENDING];
static unsigned smtl_tile_npending;

static void
smtl_tile_push(struct sweet_vk *vk, id tex)
{
	SweetMTLTexture *t = (SweetMTLTexture *)tex;

	if (t->gpu_ready && t->gpu.tiled && t->tile_x0 < t->tile_x1 && t->tile_y0 < t->tile_y1) {
		(void)sweet_vk_tex_tile_xfer(vk, &t->gpu, 1, t->tile_x0, t->tile_y0, t->tile_x1 - t->tile_x0, t->tile_y1 - t->tile_y0);
	}
	t->tile_x0 = t->tile_y0 = t->tile_x1 = t->tile_y1 = 0;
}

static void
smtl_tile_note(id tex, uint32_t x, uint32_t y, uint32_t w, uint32_t h)
{
	SweetMTLTexture *t = (SweetMTLTexture *)tex;

	if (w == 0 || h == 0) {
		return;
	}
	if (t->tile_x0 >= t->tile_x1) {
		t->tile_x0 = x;
		t->tile_y0 = y;
		t->tile_x1 = x + w;
		t->tile_y1 = y + h;
	} else {
		t->tile_x0 = x < t->tile_x0 ? x : t->tile_x0;
		t->tile_y0 = y < t->tile_y0 ? y : t->tile_y0;
		t->tile_x1 = x + w > t->tile_x1 ? x + w : t->tile_x1;
		t->tile_y1 = y + h > t->tile_y1 ? y + h : t->tile_y1;
	}
	if (!t->tile_listed) {
		if (smtl_tile_npending == SMTL_TILE_PENDING) {
			smtl_tile_push(sweet_device_vk(t->dev), t);	/* no room in the list: this one goes now */
			return;
		}
		t->tile_listed = 1;
		smtl_tile_pending[smtl_tile_npending++] = [t retain];
	}
}

static int smtl_twin_has(SweetMTLTexture *t);

static void
smtl_tile_flush(struct sweet_vk *vk)
{
	for (unsigned i = 0; i < smtl_tile_npending; i++) {
		SweetMTLTexture *t = smtl_tile_pending[i];

		if (smtl_tile_lazy_on() && smtl_twin_has(t)) {
			smtl_tile_lazy_skips++;	/* the rectangle stays recorded; the twin is scaled from the tiled image */
		} else {
			smtl_tile_push(vk, t);
		}
		t->tile_listed = 0;
		[t release];
	}
	smtl_tile_npending = 0;
}

static struct smtl_twin *
smtl_twin_for(struct sweet_vk *vk, SweetMTLTexture *t)
{
	struct smtl_twin *tw = NULL;
	int32_t w = (int32_t)smtl_twin_sw, h = (int32_t)smtl_twin_sh, bpe = 4, fmt = 0x42475241;	/* 'BGRA' */
	int32_t bpr = (int32_t)((smtl_twin_sw * 4 + 255) & ~255u);
	CFMutableDictionaryRef d;
	IOSurfaceRef s;
	uint64_t in[2];
	kern_return_t r;

	for (unsigned i = 0; i < SMTL_TWINS; i++) {
		if (smtl_twin[i].disp == t->surface_id) {
			return &smtl_twin[i];
		}
	}
	for (unsigned i = 0; i < SMTL_TWINS && tw == NULL; i++) {
		if (smtl_twin[i].disp == 0) {
			tw = &smtl_twin[i];
		}
	}
	if (tw == NULL) {	/* CA made new display surfaces: drop the oldest pair, the kernel's side first */
		tw = &smtl_twin[smtl_twin_next++ % SMTL_TWINS];
		smtl_twin_late_push(tw->src);
		in[0] = tw->disp;
		in[1] = 0;
		(void)IOConnectCallMethod(smtl_twin_conn, 121, in, 2, NULL, 0, NULL, NULL, NULL, NULL);
		sweet_vk_tex_destroy(vk, &tw->tex);
		CFRelease(tw->surf);
		[tw->src release];
		smtl_log("panel twin: dropped the pair of display surface %u", tw->disp);
		memset(tw, 0, sizeof(*tw));
	}
	d = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	{
		const struct { CFStringRef k; int32_t *v; } kv[] = { { kIOSurfaceWidth, &w }, { kIOSurfaceHeight, &h },
			{ kIOSurfaceBytesPerElement, &bpe }, { kIOSurfaceBytesPerRow, &bpr }, { kIOSurfacePixelFormat, &fmt } };

		for (unsigned i = 0; i < sizeof(kv) / sizeof(kv[0]); i++) {
			CFNumberRef num = CFNumberCreate(NULL, kCFNumberSInt32Type, kv[i].v);

			CFDictionarySetValue(d, kv[i].k, num);
			CFRelease(num);
		}
	}
	/*
	 * A failed twin is retried on the next commit; only SMTL_TWIN_FAILS failures in a row turn the twins off. One refused
	 * import (run cycle-20261226T220710Z, surface 775 "stand-in fd refused") switched them off for good, and the kernel's
	 * CPU scaling copy took over for the rest of the boot: a visibly softer picture.
	 */
	s = IOSurfaceCreate(d);
	CFRelease(d);
	if (s == NULL || sweet_vk_tex_import(vk, smtl_pixel_vk_format(80), 4, smtl_twin_sw, smtl_twin_sh,
	    (uint32_t)IOSurfaceGetBytesPerRow(s), (unsigned)IOSurfaceGetID(s), (uint64_t)IOSurfaceGetAllocSize(s), &tw->tex) != 0) {
		static unsigned logged;

		if (s != NULL) {
			CFRelease(s);
		}
		memset(tw, 0, sizeof(*tw));
		if (++smtl_twin_fails_in_row >= SMTL_TWIN_FAILS) {
			smtl_twin_off(s == NULL ? "IOSurfaceCreate" : "twin import", (int)smtl_twin_fails_in_row);
		} else if (logged++ < 20) {
			smtl_log("panel twin: %s failed for display surface %u (%u in a row), retried on the next commit",
			    s == NULL ? "IOSurfaceCreate" : "twin import", t->surface_id, smtl_twin_fails_in_row);
		}
		return NULL;
	}
	smtl_twin_fails_in_row = 0;
	in[0] = t->surface_id;
	in[1] = IOSurfaceGetID(s);
	r = IOConnectCallMethod(smtl_twin_conn, 121, in, 2, NULL, 0, NULL, NULL, NULL, NULL);
	if (r != KERN_SUCCESS) {
		sweet_vk_tex_destroy(vk, &tw->tex);
		CFRelease(s);
		memset(tw, 0, sizeof(*tw));
		if (r == (kern_return_t)0xe00002e2) {	/* kIOReturnNotPermitted: not our surface (xnu 0443) */
			smtl_twin_refused[smtl_twin_nref++ % 64] = t->surface_id;
			smtl_log("panel twin: surface %u is not this process' display surface (kernel refused)", t->surface_id);
			return NULL;
		}
		smtl_twin_off("selector 121", r);
		return NULL;
	}
	tw->disp = t->surface_id;
	tw->src = [t retain];
	tw->surf = s;
	smtl_log("panel twin: display surface %u -> twin %u (%ux%u bpr %lu)", tw->disp, (unsigned)IOSurfaceGetID(s),
	    smtl_twin_sw, smtl_twin_sh, (unsigned long)IOSurfaceGetBytesPerRow(s));
	return tw;
}

/* commit end, after the frame's passes went out: scale every display surface the commit drew into its twin */
static void
smtl_twin_flush(struct sweet_vk *vk)
{
	unsigned n = smtl_twin_npending;

	smtl_twin_npending = 0;
	for (unsigned i = 0; i < n; i++) {
		SweetMTLTexture *t = smtl_twin_pending[i];
		struct smtl_twin *tw = smtl_twin_state == 1 ? smtl_twin_for(vk, t) : NULL;
		struct sweet_vk_tex *src = tw != NULL ? [t gpuTexture] : NULL;

		if (tw != NULL && src != NULL) {
			uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);

			if (sweet_vk_tex_blit_scaled(vk, src, &tw->tex) != 0) {
				smtl_log("panel twin: scaling surface %u failed", tw->disp);
			}
			smtl_twin_blits++;
			smtl_twin_blit_ns += clock_gettime_nsec_np(CLOCK_MONOTONIC) - t0;
		}
		[t release];
	}
}

static unsigned long long
smtl_evict_idle(struct sweet_vk *vk, unsigned long long want, uint64_t idle_ns, unsigned long long readback_max)
{
	unsigned long long readback = 0;
	SweetMTLTexture *skipped[32];
	unsigned nskipped = 0;
	SEL try_retain = sel_registerName("_tryRetain");
	uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
	unsigned long long freed = 0;

	if (vk == NULL) {
		return 0;
	}
	(void)sweet_vk_flush(vk);
	while (freed < want) {
		SweetMTLTexture *t = nil;
		unsigned best = SMTL_RESIDENT_MAX;
		unsigned long long sz;

		os_unfair_lock_lock(&smtl_volatile_lock);
		for (unsigned i = 0; i < smtl_resident_n; i++) {
			SweetMTLTexture *c = smtl_resident[i];

			if (c->last_use + idle_ns <= now && (best == SMTL_RESIDENT_MAX ||
			    c->last_use < smtl_resident[best]->last_use)) {
				best = i;
			}
		}
		if (best != SMTL_RESIDENT_MAX) {
			t = smtl_resident[best];
			smtl_resident[best] = smtl_resident[--smtl_resident_n];
			t->in_resident = 0;
			/* a texture whose dealloc already started waits on this lock to unlist itself: leave it alone */
			if (!((BOOL (*)(id, SEL))objc_msgSend)(t, try_retain)) {
				t = nil;
			}
		}
		os_unfair_lock_unlock(&smtl_volatile_lock);
		if (best == SMTL_RESIDENT_MAX) {
			break;
		}
		if (t == nil) {
			continue;
		}
		if (t->gpu_ready && t->gpu_direct) {
			/* an imported surface: its memory is the surface's own, nothing to save; imported again on next use */
			sz = (unsigned long long)t->bpr * t->h;
			smtl_tile_push(vk, t);	/* the surface gets what only the tiled image holds */
			[t gpuDrew];
			sweet_vk_tex_destroy(vk, &t->gpu);
			memset(&t->gpu, 0, sizeof(t->gpu));
			t->gpu_ready = t->gpu_attempted = t->gpu_clean = t->gpu_direct = t->cpu_stale = 0;
			freed += sz;
			smtl_evicted++;
			smtl_evicted_mib += sz >> 20;
		} else if (t->gpu_ready && t->pixels != NULL) {
			if (t->cpu_stale && readback + (unsigned long long)t->w * t->h * t->bpp > readback_max) {
				/*
				 * Over this call's read-back budget: keep it listed and look further. The budget was checked
				 * before the read-back only, so the trim read back a whole screen (11 MB) or a 3088x3088
				 * texture (38 MB) in one commit (download witness, run cycle-20261221T064349Z).
				 */
				if (nskipped < sizeof(skipped) / sizeof(skipped[0])) {
					skipped[nskipped++] = t;	/* still retained; listed again below */
					continue;
				}
				[t release];
				smtl_resident_add(t);
				break;
			}
			if (t->cpu_stale) {
				[t syncCpu];
				smtl_evict_readbacks++;
				readback += (unsigned long long)t->w * t->h * t->bpp;
			}
			if (!t->cpu_stale) {
				sz = (unsigned long long)t->w * t->h * t->bpp;
				sweet_vk_tex_destroy(vk, &t->gpu);
				memset(&t->gpu, 0, sizeof(t->gpu));
				t->gpu_ready = t->gpu_attempted = t->gpu_clean = 0;
				freed += sz;
				smtl_evicted++;
				smtl_evicted_mib += sz >> 20;
			}
		}
		[t release];
	}
	for (unsigned i = 0; i < nskipped; i++) {
		smtl_resident_add(skipped[i]);
		[skipped[i] release];
	}
	return freed;
}

/*
 * Trim (2026-12-20): with only the eviction at SMTL_PURGE_MIB, opening an app or the App Library pushed held memory
 * past the limit and one allocation read back up to 95 MB of textures in a single frame (frames of 165..268 ms, run
 * cycle-20261220T095939Z; the user saw hangs opening apps, the App Library, Control Center and the widget page).
 * After each commit, while more than SMTL_TRIM_MIB (default 640, 0 = off) is held, textures unused for 3 s are
 * evicted, at most 16 MiB and 4 MiB of read-back per commit, so the next burst of allocations finds room. A texture
 * whose read-back alone exceeds that budget is left to the eviction at the limit.
 */
static void
smtl_trim(struct sweet_vk *vk)
{
	static long long low = -1;
	unsigned long long held;

	if (low < 0) {
		const char *e = getenv("SMTL_TRIM_MIB");

		low = (long long)(e != NULL ? atoi(e) : 640) << 20;
		if (low < 0) {
			low = 0;
		}
	}
	if (low == 0 || (held = sweet_vk_mem_held()) <= (unsigned long long)low) {
		return;
	}
	(void)smtl_evict_idle(vk, held - (unsigned long long)low < (16ull << 20) ? held - (unsigned long long)low : (16ull << 20),
	    3000000000ull, 4ull << 20);
}

@implementation SweetMTLRenderPipeline

- (id)initWithDevice:(id)d vertex:(NSString *)v fragment:(NSString *)f
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		vertex_name = [v copy];
		fragment_name = [f copy];
	}
	return self;
}

- (void)setVk:(VkPipeline)p layout:(VkPipelineLayout)l pass:(VkRenderPass)rp
{
	vk_pipeline = p;
	vk_layout = l;
	vk_pass = rp;
}

/* M5: a variant of this pipeline for the draw's primitive topology (CA draws triangle strips for its
 * quads and lists for the path geometry). Built on first use and cached. */
- (VkPipeline)vkPipelineForTopology:(int)topology push:(const void *)push len:(unsigned)len
{
	struct sweet_vk *vk = sweet_device_vk(dev);
	VkPipeline *slot = NULL;
	VkPipeline p = VK_NULL_HANDLE;

	(void)push;
	(void)len;
	if (vk == NULL || vk_pipeline == VK_NULL_HANDLE) {	/* a stub (no SPIR-V): never build a variant of it (vk format 0 asserted in PanVK, run cycle-20261217T224501Z) */
		return VK_NULL_HANDLE;
	}
	if (topology == base_topology || topology < 0 || topology > 5) {
		return vk_pipeline;
	}
	slot = &vk_var[topology];
	if (*slot != VK_NULL_HANDLE) {
		return *slot;
	}
	snprintf(sweet_vk_pipe_tag, sizeof(sweet_vk_pipe_tag), "%s %016llx topo %d", [fragment_name UTF8String],
	    var != NULL ? (unsigned long long)var->fhash : 0ull, topology);
	unsigned tfsz = 0;
	int ttile = 0;
	const uint32_t *tfw = var != NULL ? smtl_var_frag(vk, var, &tfsz, &ttile) : NULL;

	if (var != NULL ? sweet_vk_ca_pipeline3(vk, vk_format, blend, src_factor, dst_factor, src_alpha, dst_alpha, 0,
	    var->vw, var->vsz, tfw, tfsz, attr, attr_count, vb, vb_count, topology, slot, &vk_layout,
	    &vk_pass) != 0 :
	    app ? sweet_vk_ca_pipeline3(vk, vk_format, blend, src_factor, dst_factor, src_alpha, dst_alpha, 1,
	    app_v, app_vsz, app_f, app_fsz, NULL, 0, NULL, 0, topology, slot, &vk_layout, &vk_pass) != 0 :
	    sweet_vk_ca_pipeline2(vk, vk_format, blend, src_factor, dst_factor,
	    ca_spv_vert_words(vertex_name), ca_spv_vert_size(vertex_name),
	    ca_spv_frag_words(fragment_name), ca_spv_frag_size(fragment_name),
	    attr, attr_count, vb, vb_count, topology, slot, &vk_layout, &vk_pass) != 0) {
		smtl_log("M5: topology variant %d of %s + %s failed", topology,
		    [vertex_name UTF8String], [fragment_name UTF8String]);
		*slot = VK_NULL_HANDLE;
	}
	return *slot;
}

- (void)dealloc
{
	struct sweet_vk *vk = sweet_device_vk(dev);

	if (vk != NULL) {
		for (int t = 0; t < 6; t++) {
			sweet_vk_ca_pipeline_destroy(vk, vk_var[t], VK_NULL_HANDLE, VK_NULL_HANDLE);
		}
		sweet_vk_ca_pipeline_destroy(vk, vk_pipeline, vk_layout, vk_pass);
	}
	[vertex_name release];
	[fragment_name release];
	[label release];
	[dev release];
	[super dealloc];
}

- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }

@end

@implementation SweetMTLRenderEncoder

- (id)initWithCommandBuffer:(SweetMTLCommandBuffer *)cmd
{
	self = [super init];
	if (self != nil) {
		command = [cmd retain];
		viewport.width = 0;
		viewport.height = 0;
	}
	return self;
}

- (void)dealloc
{
	for (unsigned i = 0; i < 8; i++) {
		[vertex_buffers[i] release];
		[fragment_buffers[i] release];
		[vertex_bytes_buf[i] release];
		[fragment_bytes_buf[i] release];
	}
	for (unsigned i = 0; i < 16; i++) {
		[fragment_textures[i] release];
		[fragment_samplers[i] release];
	}
	for (unsigned i = 0; i < 4; i++) {
		[vertex_textures[i] release];
	}
	[depth_state release];
	[pipeline release];
	[command release];
	[super dealloc];
}

- (id<MTLDevice>)device { return command != nil ? [command device] : nil; }

- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state
{
	[pipeline release];
	pipeline = [state retain];
	[command->render_pipeline release];
	command->render_pipeline = [state retain];
}

- (void)setViewport:(MTLViewport)vp
{
	viewport = vp;
}

- (void)setScissorRect:(MTLScissorRect)rect
{
	scissor = rect;
}

- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index >= 8) {
		return;
	}
	[vertex_buffers[index] release];
	vertex_buffers[index] = [buffer retain];
	vertex_offsets[index] = offset;
	[vertex_bytes_buf[index] release];	/* the last binding of an index wins */
	vertex_bytes_buf[index] = nil;
	vertex_bytes_addr[index] = 0;
	if (index + 1 > vertex_buffer_count) {
		vertex_buffer_count = (unsigned)index + 1;
	}
}

- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained [_Nonnull])buffers
    offsets:(const NSUInteger [_Nonnull])offsets withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setVertexBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
	}
}

/* Metal's setVertexBytes/setFragmentBytes are the small inline constants; the translated modules see them
 * as push constants. Record the bytes (the GPU path copies them into a push-constant write). */
/* M6: for an app pipeline, inline bytes are a buffer argument like any other: copy them into a small
 * buffer bound at that index (CA's pipelines keep reading them as push constants below). */
- (void)appBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index fragment:(int)frag
{
	SweetMTLRenderPipeline *p = (SweetMTLRenderPipeline *)pipeline;
	id b;

	if (index >= 8 || bytes == NULL || length == 0 || ![p isKindOfClass:[SweetMTLRenderPipeline class]] || !p->app) {
		return;
	}
	smtl_buffer_quiet = 1;
	b = [[self device] newBufferWithBytes:bytes length:length options:0];
	smtl_buffer_quiet = 0;
	if (frag) {
		[fragment_bytes_buf[index] release];
		fragment_bytes_buf[index] = b;
	} else {
		[vertex_bytes_buf[index] release];
		vertex_bytes_buf[index] = b;
	}
}

- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
	if (index < 8) {
		vertex_bytes_addr[index] = smtl_ring_copy([self device], bytes, length);
		vbytes_len[index] = (uint32_t)length;
		/* the last binding of an index wins: a buffer bound before must not stay the vertex data (M7: CA's
		 * small quads came from the previous draw's arena, fans from the top-left corner on the panel) */
		[vertex_buffers[index] release];
		vertex_buffers[index] = nil;
		vertex_offsets[index] = 0;
		if (index + 1 > vertex_buffer_count) {
			vertex_buffer_count = (unsigned)index + 1;
		}
	}
	[self appBytes:bytes length:length atIndex:index fragment:0];
	if (index != 0 || bytes == NULL || length > sizeof(vertex_bytes)) {
		return;
	}
	memcpy(vertex_bytes, bytes, length);
	vertex_bytes_len = length;
}

- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
	if (index < 8) {
		fragment_bytes_addr[index] = smtl_ring_copy([self device], bytes, length);
		fbytes_len[index] = (uint32_t)length;
	}
	[self appBytes:bytes length:length atIndex:index fragment:1];
	if (index != 0 || bytes == NULL || length > sizeof(fragment_bytes)) {
		return;
	}
	memcpy(fragment_bytes, bytes, length);
	fragment_bytes_len = length;
}

/* only the offset of an already bound buffer changes (CA in chronod: 282 + 190 calls, run cycle-20261217T144651Z) */
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index < 8) {
		vertex_offsets[index] = offset;
	}
}

- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index < 8) {
		fragment_offsets[index] = offset;
	}
}

- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index >= 8) {
		return;
	}
	[fragment_buffers[index] release];
	fragment_buffers[index] = [buffer retain];
	fragment_offsets[index] = offset;
	[fragment_bytes_buf[index] release];
	fragment_bytes_buf[index] = nil;
	fragment_bytes_addr[index] = 0;
	if (index + 1 > fragment_buffer_count) {
		fragment_buffer_count = (unsigned)index + 1;
	}
}

- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
	if (index >= 4) {
		return;
	}
	[vertex_textures[index] release];
	vertex_textures[index] = [texture retain];
	if (index + 1 > vertex_texture_count) {
		vertex_texture_count = (unsigned)index + 1;
	}
}

- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
	if (index >= 16) {
		return;
	}
	[fragment_samplers[index] release];
	fragment_samplers[index] = [sampler retain];
	if (index + 1 > fragment_sampler_count) {
		fragment_sampler_count = (unsigned)index + 1;
	}
}

- (void)setDepthStencilState:(id<MTLDepthStencilState>)state { depth_state = [state retain]; }
- (void)setStencilReferenceValue:(uint32_t)value { stencil_reference = value; }
- (void)setCullMode:(MTLCullMode)mode { cull_mode = mode; }
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a
{
	blend_color.red = r;
	blend_color.green = g;
	blend_color.blue = b;
	blend_color.alpha = a;
}

- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
	if (index >= 16) {
		return;
	}
	[fragment_textures[index] release];
	fragment_textures[index] = [texture retain];
	if (index + 1 > fragment_texture_count) {
		fragment_texture_count = (unsigned)index + 1;
	}
}

/*
 * Private Metal binding of a texture and its sampler in one call. CA binds its YCbCr photo textures this way (the
 * format 500 ones SweetMetal converts into own BGRA8 textures): the WWDC_2022 wallpaper's Head.HEIC (1105x1160, no
 * alpha) never reached its draw, so its red 'Head Mask' showed through where an iPhone shows the head (watch runs
 * cycle-20261220T215435Z / T225229Z: "unsupported setFragmentTexture:atTextureIndex:samplerState:atSamplerIndex:").
 * With it (run ca142, 2026-12-21) the wallpaper matched an iPhone and the Control Center's red corners were gone too.
 * The vertex variant ignores the sampler: vertex samplers are not bound here.
 */
- (void)setFragmentTexture:(id<MTLTexture>)texture atTextureIndex:(NSUInteger)texture_index
    samplerState:(id<MTLSamplerState>)sampler atSamplerIndex:(NSUInteger)sampler_index
{
	[self setFragmentTexture:texture atIndex:texture_index];
	[self setFragmentSamplerState:sampler atIndex:sampler_index];
}

- (void)setVertexTexture:(id<MTLTexture>)texture atTextureIndex:(NSUInteger)texture_index
    samplerState:(id<MTLSamplerState>)sampler atSamplerIndex:(NSUInteger)sampler_index
{
	(void)sampler;
	(void)sampler_index;
	[self setVertexTexture:texture atIndex:texture_index];
}

/* One line per draw: the M5 probe records CA's command stream; the GPU side follows once we know it. */
- (void)logDraw:(const char *)what type:(MTLPrimitiveType)type count:(NSUInteger)count
    indexCount:(NSUInteger)index_count
{
	SweetMTLRenderPipeline *p = (SweetMTLRenderPipeline *)pipeline;
	SweetMTLBuffer *vb = vertex_buffer_count > 0 ? (SweetMTLBuffer *)vertex_buffers[0] : nil;
	SweetMTLTexture *ft = fragment_texture_count > 0 ? (SweetMTLTexture *)fragment_textures[0] : nil;

	draws++;
	{
		/* one line per pipeline pair and target shape: where each of CA's passes draws, and whether on the GPU */
		SweetMTLTexture *rt = (SweetMTLTexture *)command->render_texture;
		int is_p = [p isKindOfClass:[SweetMTLRenderPipeline class]];

		char texs[400] = "";
		size_t tl = 0;

		/* every bound fragment texture and sampler word: which variant reads what (dot pattern of run
		 * cycle-20261218T070607Z under CA's translucent materials) */
		for (unsigned i = 0; i < 16 && tl + 60 < sizeof(texs); i++) {
			SweetMTLTexture *t = (SweetMTLTexture *)fragment_textures[i];
			SweetMTLSamplerState *st = (SweetMTLSamplerState *)fragment_samplers[i];

			if ([t isKindOfClass:[SweetMTLTexture class]]) {
				/* size and IOSurface id too: which image CA reads as a backdrop (ca25: wallpaper left,
				 * black right in the App Library with CA_DISABLE_INPLACE_SHADERS) */
				tl += (size_t)snprintf(texs + tl, sizeof(texs) - tl, " t%u=%lux%lu/fmt%lu/s%u", i,
				    (unsigned long)t->w, (unsigned long)t->h, (unsigned long)t->pixel_format, t->surface_id);
			}
			if ([st isKindOfClass:[SweetMTLSamplerState class]]) {
				tl += (size_t)snprintf(texs + tl, sizeof(texs) - tl, " s%u=%#x", i, st->word);
			}
		}
		smtl_log("ONCE draw %s %016llx + %s %016llx%s -> %lux%lu fmt %lu s%u:%s",
		    is_p && p->vertex_name != nil ? [p->vertex_name UTF8String] : "?",
		    is_p && p->var != NULL ? (unsigned long long)p->var->vhash : 0ull,
		    is_p && p->fragment_name != nil ? [p->fragment_name UTF8String] : "?",
		    is_p && p->var != NULL ? (unsigned long long)p->var->fhash : 0ull,
		    is_p && p->vk_pipeline != VK_NULL_HANDLE ? (p->var != NULL ? " (var)" : " (M5)") : " (stub)",
		    [rt isKindOfClass:[SweetMTLTexture class]] ? (unsigned long)rt->w : 0,
		    [rt isKindOfClass:[SweetMTLTexture class]] ? (unsigned long)rt->h : 0,
		    [rt isKindOfClass:[SweetMTLTexture class]] ? (unsigned long)rt->pixel_format : 0,
		    [rt isKindOfClass:[SweetMTLTexture class]] ? rt->surface_id : 0, texs);
	}
	smtl_log("M5: %s %lu%s%s (pipeline %s%s%s, viewport %.0fx%.0f at %.0f,%.0f, scissor %lux%lu, "
	    "vertex buffers %u [%lu bytes%s], fragment textures %u [%lux%lu fmt %lu])",
	    what, (unsigned long)(index_count ? index_count : count),
	    index_count ? " indices" : " vertices",
	    [p isKindOfClass:[SweetMTLRenderPipeline class]] && p->vk_pipeline != VK_NULL_HANDLE ? "" : " (M4 stub)",
	    [p isKindOfClass:[SweetMTLRenderPipeline class]] && p->vertex_name != nil ?
	    [p->vertex_name UTF8String] : "?", [p isKindOfClass:[SweetMTLRenderPipeline class]] &&
	    p->fragment_name != nil ? " + " : "", [p isKindOfClass:[SweetMTLRenderPipeline class]] &&
	    p->fragment_name != nil ? [p->fragment_name UTF8String] : "",
	    viewport.width, viewport.height, viewport.originX, viewport.originY,
	    (unsigned long)scissor.width, (unsigned long)scissor.height, vertex_buffer_count,
	    (unsigned long)(vb != nil ? vb->length : 0), vertex_offsets[0] ? " with offset" : "",
	    fragment_texture_count, ft != nil ? (unsigned long)ft->w : 0, ft != nil ? (unsigned long)ft->h : 0,
	    ft != nil ? (unsigned long)ft->pixel_format : 0);
	(void)type;
	if (vb != nil) {
		smtl_log("M5:   vertex buffer 0: %lu bytes at offset %lu", (unsigned long)vb->length,
		    (unsigned long)vertex_offsets[0]);
	}
}

/*
 * M7: the push block of a specialised CA pair under metal2vulkan's identity domains (docs/API.md section 5 and
 * RESOURCE-ID.md of the translator): a buffer slot pushes its device address (bound buffer + offset, the
 * setBytes copy, or the ring's zero page) less 2^31; a texture slot k its resource ID, index 1 + k (set 1's
 * sampled-image element the draw writes) | TextureWord << 32; a sampler slot k index 1 + k | SamplerWord << 32;
 * a constexpr sampler the u32 index of the element holding it (31, then 30); a read of colour attachment 0 the
 * u32 index 30 of the sampled-image element holding a copy of the target from before the draw.
 */
- (void)varPush:(struct smtl_draw *)d
{
	const struct ca_var_entry *v = ((SweetMTLRenderPipeline *)pipeline)->var;
	uint64_t zero = smtl_ring_base([self device]);

	memset(d->push, 0, sizeof(d->push));
	d->push_len = v->push_end > 128 ? 256 : 128;
	d->var = 1;
	for (unsigned f = 0; f < v->field_count; f++) {
		const struct ca_var_field *fl = &v->fields[f];
		uint64_t q = 0;

		if (fl->offset + fl->size > sizeof(d->push)) {
			continue;
		}
		if (fl->kind == 0 && fl->cls == 0) {		/* buffer slot */
			unsigned k = fl->index;
			uint64_t a = zero;

			if (k < 8 && fl->stage == 0) {
				SweetMTLBuffer *b = (SweetMTLBuffer *)vertex_buffers[k];

				a = vertex_bytes_addr[k] ? vertex_bytes_addr[k] :
				    [b isKindOfClass:[SweetMTLBuffer class]] && b->gpu_address ? b->gpu_address + vertex_offsets[k] : zero;
				if (!vertex_bytes_addr[k] && [b isKindOfClass:[SweetMTLBuffer class]] && d->sb[k] == nil) {
					d->sb[k] = [b retain];
				}
			} else if (k < 8) {
				SweetMTLBuffer *b = (SweetMTLBuffer *)fragment_buffers[k];

				a = fragment_bytes_addr[k] ? fragment_bytes_addr[k] :
				    [b isKindOfClass:[SweetMTLBuffer class]] && b->gpu_address ? b->gpu_address + fragment_offsets[k] : zero;
				if (!fragment_bytes_addr[k] && [b isKindOfClass:[SweetMTLBuffer class]] && d->sb[16 + k] == nil) {
					d->sb[16 + k] = [b retain];
				}
			}
			q = a - 0x80000000ull;
		} else if (fl->kind == 0 && fl->cls == 1) {	/* texture slot */
			SweetMTLTexture *t = fl->stage == 1 && fl->index < 16 ? (SweetMTLTexture *)fragment_textures[fl->index] : nil;

			if ([t isKindOfClass:[SweetMTLTexture class]]) {
				q = (uint64_t)(1 + fl->index) | (uint64_t)smtl_texture_word(t->pixel_format) << 32;
			}
		} else if (fl->kind == 0 && fl->cls == 2) {	/* sampler slot */
			SweetMTLSamplerState *st = fl->stage == 1 && fl->index < 16 ?
			    (SweetMTLSamplerState *)fragment_samplers[fl->index] : nil;

			q = 1 + fl->index;
			if ([st isKindOfClass:[SweetMTLSamplerState class]]) {
				q |= (uint64_t)st->word << 32;
				d->smp[fl->index] = st->vk_sampler;
			}
		} else if (fl->kind == 1) {			/* framebuffer fetch of colour attachment 0 */
			q = 30;
			d->fetch = 1;
		} else if (fl->kind == 2 && d->cx_count < SWEET_VK_CA_CX) {	/* constexpr sampler */
			d->cx[d->cx_count] = fl->extra;
			q = 31 - d->cx_count;
			d->cx_count++;
		} else if (fl->kind == 3) {			/* ZeroAddress: 16 zero bytes nothing writes */
			/* API.md: the device's fence word lies SEQ_CST_FENCE_WORD (256) bytes past it; both stay
			 * inside the ring's zero page, clear of its start (the address of an unbound slot) */
			q = zero + 2048;
		} else if (fl->kind == 4 && fl->cls == 0 && fl->index < 8) {	/* SlotBounds: before, length */
			unsigned k = fl->index;
			uint64_t before = 0, len = 0;
			SweetMTLBuffer *b = (SweetMTLBuffer *)(fl->stage == 0 ? vertex_buffers[k] : fragment_buffers[k]);
			uint64_t bytes = fl->stage == 0 ? vertex_bytes_addr[k] : fragment_bytes_addr[k];

			if (bytes) {
				len = fl->stage == 0 ? vbytes_len[k] : fbytes_len[k];
			} else if ([b isKindOfClass:[SweetMTLBuffer class]]) {
				before = fl->stage == 0 ? vertex_offsets[k] : fragment_offsets[k];
				len = b->length;
			}
			q = (before & 0xffffffffull) | (len & 0xffffffffull) << 32;
		}
		memcpy(d->push + fl->offset, &q, fl->size < 8 ? fl->size : 8);
	}
}

/* Snapshot the encoder state into the command buffer's draw list. */
- (void)recordDraw:(const char *)what type:(MTLPrimitiveType)type vertexCount:(NSUInteger)count
    indexCount:(NSUInteger)index_count indexType:(MTLIndexType)index_type
    indexBuffer:(id<MTLBuffer>)index_buffer indexOffset:(NSUInteger)index_offset
{
	struct smtl_draw *d;
	unsigned i;

	[self logDraw:what type:type count:count indexCount:index_count];
	if (command->draws == NULL || command->draw_count >= SMTL_MAX_DRAWS) {
		return;
	}
	d = &command->draws[command->draw_count++];
	memset(d, 0, sizeof(*d));
	d->pipeline = [pipeline retain];
	d->type = (int)type;
	d->vertex_count = count;
	d->index_count = index_count;
	d->index_type = (NSUInteger)index_type;
	d->ibo = [index_buffer retain];
	d->ibo_offset = index_offset;
	d->viewport[0] = (float)viewport.originX;
	d->viewport[1] = (float)viewport.originY;
	d->viewport[2] = (float)viewport.width;
	d->viewport[3] = (float)viewport.height;
	d->scissor[0] = scissor.x;
	d->scissor[1] = scissor.y;
	d->scissor[2] = scissor.width;
	d->scissor[3] = scissor.height;
	for (i = 0; i < vertex_buffer_count && i < 8; i++) {
		d->vb[i] = [vertex_buffers[i] retain];
		d->vboff[i] = vertex_offsets[i];
		if (d->vb[i] == nil && vertex_bytes_addr[i] != 0 && smtl_ring != nil) {
			/* setVertexBytes data as a vertex buffer: its copy in the bytes ring */
			d->vb[i] = [smtl_ring retain];
			d->vboff[i] = (NSUInteger)(vertex_bytes_addr[i] - ((SweetMTLBuffer *)smtl_ring)->gpu_address);
		}
	}
	d->vb_count = vertex_buffer_count > 8 ? 8 : vertex_buffer_count;
	for (i = 0; i < fragment_texture_count && i < 16; i++) {
		d->tex[i] = [fragment_textures[i] retain];
	}
	d->tex_count = fragment_texture_count > 16 ? 16 : fragment_texture_count;
	if ([pipeline isKindOfClass:[SweetMTLRenderPipeline class]] && ((SweetMTLRenderPipeline *)pipeline)->var != NULL) {
		[self varPush:d];
		return;
	}
	if ([pipeline isKindOfClass:[SweetMTLRenderPipeline class]] && ((SweetMTLRenderPipeline *)pipeline)->app) {
		for (i = 0; i < 8; i++) {
			id vb = vertex_bytes_buf[i] != nil ? vertex_bytes_buf[i] : vertex_buffers[i];
			id fb = fragment_bytes_buf[i] != nil ? fragment_bytes_buf[i] : fragment_buffers[i];

			if (vb != nil) {
				d->sb[i] = [vb retain];
				d->sboff[i] = vertex_bytes_buf[i] != nil ? 0 : vertex_offsets[i];
				d->sb_mask |= 1u << i;
			}
			if (fb != nil) {
				d->sb[16 + i] = [fb retain];
				d->sboff[16 + i] = fragment_bytes_buf[i] != nil ? 0 : fragment_offsets[i];
				d->sb_mask |= 1u << (16 + i);
			}
		}
		{
			static int logged;

			if (logged++ < 12) {
				smtl_log("M6: app draw buffers mask %#x (vertex %u bound, fragment %u bound, %u textures)",
				    d->sb_mask, vertex_buffer_count, fragment_buffer_count, d->tex_count);
			}
		}
	}
	if (vertex_bytes_len > 0) {
		memcpy(d->push, vertex_bytes, vertex_bytes_len < 64 ? vertex_bytes_len : 64);
		d->push_len = (unsigned)(vertex_bytes_len < 64 ? vertex_bytes_len : 64);
	} else if (fragment_bytes_len > 0) {
		memcpy(d->push, fragment_bytes, fragment_bytes_len < 64 ? fragment_bytes_len : 64);
		d->push_len = (unsigned)(fragment_bytes_len < 64 ? fragment_bytes_len : 64);
	} else if (d->vb_count > 0) {
		/* metal2vulkan puts the shader's small buffer arguments into push constants; with no
		 * setVertexBytes: call, CA's constants are the head of the first vertex buffer. */
		SweetMTLBuffer *b = (SweetMTLBuffer *)vertex_buffers[0];
		uint8_t *src = b != nil ? (uint8_t *)b->map + vertex_offsets[0] : NULL;

		if (src != NULL) {
			NSUInteger n = b->length - vertex_offsets[0];

			if (n > 64) {
				n = 64;
			}
			memcpy(d->push, src, n);
			d->push_len = (unsigned)n;
		}
	}
}

- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start
    vertexCount:(NSUInteger)count
{
	command->has_render = 1;
	[self recordDraw:"draw" type:type vertexCount:count indexCount:0 indexType:0 indexBuffer:nil
	    indexOffset:0];
}

- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start
    vertexCount:(NSUInteger)count instanceCount:(NSUInteger)instances
{
	command->has_render = 1;
	[self recordDraw:"draw" type:type vertexCount:count indexCount:0 indexType:0 indexBuffer:nil
	    indexOffset:0];
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)index_count
    indexType:(MTLIndexType)index_type indexBuffer:(id<MTLBuffer>)index_buffer
    indexBufferOffset:(NSUInteger)index_buffer_offset
{
	command->has_render = 1;
	[self recordDraw:"drawIndexed" type:type vertexCount:0 indexCount:index_count
	    indexType:index_type indexBuffer:index_buffer indexOffset:index_buffer_offset];
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)index_count
    indexType:(MTLIndexType)index_type indexBuffer:(id<MTLBuffer>)index_buffer
    indexBufferOffset:(NSUInteger)index_buffer_offset instanceCount:(NSUInteger)instances
{
	command->has_render = 1;
	[self recordDraw:"drawIndexed" type:type vertexCount:0 indexCount:index_count
	    indexType:index_type indexBuffer:index_buffer indexOffset:index_buffer_offset];
}

- (void)endEncoding
{
	ended = 1;
	if (draws > 0) {
		smtl_log("M5: render encoder ended (%u draws)", draws);
	}
}
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages
{
	(void)fence;
	(void)stages;
}
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages
{
	(void)fence;
	(void)stages;
}

@end

/*
 * M5: the function names of an Apple Metal library, parsed from the MTLB container at runtime (same walk as
 * tools/sweetmetal/gen-ca-names.py). CoreAnimation opens several of the system's metallibs by path; each has to
 * report its own [functionNames], or CA stops at the library (run cycle-20261207T015830Z ended after loading
 * HDRProcessing.framework/default.metallib, whose functions our three-name stub did not have).
 */
static NSArray<NSString *> *
smtl_metallib_names(NSData *data)
{
	const uint8_t *d = (const uint8_t *)[data bytes];
	NSUInteger len = [data length];
	NSMutableArray *names = [NSMutableArray array];
	NSUInteger i = 0;

	if (d == NULL || len < 8 || memcmp(d, "MTLB", 4) != 0) {
		return names;
	}
	while (i + 6 <= len) {
		/* find the next NAME record */
		while (i + 4 <= len && memcmp(d + i, "NAME", 4) != 0) {
			i++;
		}
		if (i + 6 > len) {
			break;
		}
		NSUInteger n = (NSUInteger)d[i + 4] | ((NSUInteger)d[i + 5] << 8);
		if (i + 6 + n > len) {
			break;
		}
		NSString *name = [[NSString alloc] initWithBytes:d + i + 6 length:n
		    encoding:NSUTF8StringEncoding];
		if (name != nil) {
			NSRange nul = [name rangeOfString:@"\0"];

			[names addObject:nul.location == NSNotFound ? name : [name substringToIndex:nul.location]];
			[name release];
		}
		NSUInteger o = i + 6 + n;
		while (o + 6 <= len) {
			if (memcmp(d + o, "NAME", 4) == 0) {
				break;
			}
			if (memcmp(d + o, "ENDT", 4) == 0) {
				o += 8;
				break;
			}
			o += 6 + ((NSUInteger)d[o + 4] | ((NSUInteger)d[o + 5] << 8));
		}
		i = o > i ? o : i + 1;
	}
	return names;
}

/* M5: the bundle's Mach-O base, once; a crash log's addresses inside the bundle symbolize with
 * llvm-addr2line -e out/SweetMetal.bundle/SweetMetal <addr - base>. */
static void
smtl_log_image_base(void)
{
	static int done;

	if (!done++) {
		Dl_info info;

		if (dladdr((void *)smtl_log_image_base, &info) != 0) {
			smtl_log("M5: bundle base %p", info.dli_fbase);
		}
	}
}

/* ---- M5: CA's translated pipelines ---- */
static const struct ca_spv_entry *
ca_spv_find(NSString *name, int stage)
{
	const char *n;

	if (name == nil) {
		return NULL;
	}
	n = [name UTF8String];
	for (unsigned i = 0; i < ca_spv_count; i++) {
		if (ca_spv[i].stage == stage && ca_spv[i].name != NULL && strcmp(ca_spv[i].name, n) == 0) {
			return &ca_spv[i];
		}
	}
	return NULL;
}

static const uint32_t *ca_spv_vert_words(NSString *name)
{
	const struct ca_spv_entry *e = ca_spv_find(name, 0);

	return e != NULL ? e->words : NULL;
}

static size_t ca_spv_vert_size(NSString *name)
{
	const struct ca_spv_entry *e = ca_spv_find(name, 0);

	return e != NULL ? e->size : 0;
}

static const uint32_t *ca_spv_frag_words(NSString *name)
{
	const struct ca_spv_entry *e = ca_spv_find(name, 1);

	return e != NULL ? e->words : NULL;
}

static size_t ca_spv_frag_size(NSString *name)
{
	const struct ca_spv_entry *e = ca_spv_find(name, 1);

	return e != NULL ? e->size : 0;
}

/* MTLPixelFormat -> VkFormat of the color attachment CA builds its pipeline for. */
static int
ca_vk_format(NSUInteger fmt)
{
	return smtl_pixel_vk_format(fmt);
}

/* MTLVertexFormat -> VkFormat (M5: CA's vertex descriptor decides the pipeline's input state). */
static int
smtl_vertex_vk_format(NSUInteger f)
{
	switch (f) {
	case 1: return 20;	case 2: return 27;	case 3: return 41;	/* UChar2/3/4 */
	case 4: return 21;	case 5: return 28;	case 6: return 42;	/* Char2/3/4 */
	case 7: return 16;	case 8: return 24;	case 9: return 37;	/* normalized UChar2/3/4 */
	case 10: return 17;	case 11: return 25;	case 12: return 38;	/* normalized Char2/3/4 */
	case 13: return 81;	case 14: return 88;	case 15: return 95;	/* UShort2/3/4 */
	case 16: return 82;	case 17: return 89;	case 18: return 96;	/* Short2/3/4 */
	case 19: return 77;	case 20: return 84;	case 21: return 91;	/* normalized UShort2/3/4 */
	case 22: return 78;	case 23: return 85;	case 24: return 92;	/* normalized Short2/3/4 */
	case 25: return 83;	case 26: return 90;	case 27: return 97;	/* Half2/3/4 */
	case 28: return 100;	case 29: return 103;	case 30: return 106;	/* Float, Float2, Float3 */
	case 31: return 109;						/* Float4 */
	case 32: return 99;	case 33: return 102;	case 34: return 105;	/* Int, Int2, Int3 */
	case 35: return 108;						/* Int4 */
	case 36: return 98;	case 37: return 101;	case 38: return 104;	/* UInt, UInt2, UInt3 */
	case 39: return 107;						/* UInt4 */
	default: return 0;
	}
}

/* MTLPixelFormat -> VkFormat of a texture or color attachment (M5: the formats CA allocates). */
static int
smtl_pixel_vk_format(NSUInteger f)
{
	switch (f) {
	case 1: return 9;	/* A8Unorm held as R8_UNORM: the translated modules read its alpha from red (RESOURCE-ID.md) */
	case 10: return 9;	case 11: return 15;	case 12: return 10;	/* R8 */
	case 13: return 13;	case 14: return 14;
	case 20: return 70;	case 22: return 71;	case 23: return 74;	/* R16 */
	case 24: return 75;	case 25: return 76;
	case 30: return 16;	case 31: return 22;	case 32: return 17;	/* RG8 */
	case 33: return 20;	case 34: return 21;
	case 40: return 5;	case 41: return 0;	case 42: return 3;	/* B5G6R5, A1BGR5, ABGR4 */
	case 43: return 8;						/* BGR5A1 -> A1R5G5B5 */
	case 53: return 98;	case 54: return 99;	case 55: return 100;	/* R32 */
	case 60: return 77;	case 62: return 78;	case 63: return 81;	/* RG16 */
	case 64: return 82;	case 65: return 83;
	case 70: return 37;	case 71: return 43;	case 72: return 38;	/* RGBA8 */
	case 73: return 41;	case 74: return 42;
	case 80: return 44;	case 81: return 50;			/* BGRA8 */
	case 552: case 554: return 44;	case 553: case 555: return 50;	/* XR -> BGRA8 (see smtl_format_bpp) */
	case 550: return 44;	case 551: return 50;	/* RGB10A8_2P_XR10(_sRGB): CA's blur pipelines (see smtl_format_bpp) */
	case 90: return 58;	case 94: return 64;			/* RGB10A2 / BGR10A2 */
	case 103: return 101;	case 104: return 102;	case 105: return 103;	/* RG32 */
	case 110: return 91;	case 112: return 92;	case 113: return 95;	/* RGBA16 */
	case 114: return 96;	case 115: return 97;
	case 123: return 107;	case 124: return 108;	case 125: return 109;	/* RGBA32 */
	default: return 0;
	}
}

/* MTLBlendFactor -> VkBlendFactor (the numeric spaces differ from SRC_ALPHA on). */
static int
ca_vk_blend(NSUInteger f)
{
	switch (f) {
	case MTLBlendFactorZero: return 0;
	case MTLBlendFactorOne: return 1;
	case MTLBlendFactorSourceColor: return 2;
	case MTLBlendFactorOneMinusSourceColor: return 3;
	case MTLBlendFactorDestinationColor: return 4;
	case MTLBlendFactorOneMinusDestinationColor: return 5;
	case MTLBlendFactorSourceAlpha: return 6;
	case MTLBlendFactorOneMinusSourceAlpha: return 7;
	case MTLBlendFactorDestinationAlpha: return 8;
	case MTLBlendFactorOneMinusDestinationAlpha: return 9;
	case MTLBlendFactorBlendColor: return 10;
	case MTLBlendFactorOneMinusBlendColor: return 11;
	case MTLBlendFactorBlendAlpha: return 12;
	case MTLBlendFactorOneMinusBlendAlpha: return 13;
	case MTLBlendFactorSourceAlphaSaturated: return 14;
	default: return 1;	/* One */
	}
}

/* ---- M6: binary pipeline archives (.pipelinelib) ------------------------------------------------------------
 *
 * A .pipelinelib is a directory: pipelines.desc (the descriptors) plus per-GPU binaries (pipelines.g13p, ...) we
 * cannot use. pipelines.desc [obs: ActivityRingsUI ARUIPrecompiledPipeline and PencilKit_iOS archives, 20H392]:
 *   u32 n, u32 section offset[n] (11 sections). A section is u32 count + u32 offsets relative to the section.
 *   section 0: libraries, entry {u32 1, u32 8, name} ("default.metallib", relative to the archive's directory)
 *   section 3: render pipeline names; section 7: render pipeline records; 1/5: specialized functions (not read);
 *   6: compute pipelines (not read).
 *   A record is a property list: u8 count, then {u8 key, u8 size, value} with u32 values that are offsets into
 *   the record: key 0 name, 1 vertex function, 2 fragment function, 8 color attachment array.
 *   A function entry is {u32 2, u32 off name, u32 off kind, ...}; kind 1 = a function of the library by name.
 *   A color attachment array is {u32 count, u32 offsets...}; each attachment is a property list with MTL enum
 *   values: key 1 pixelFormat, 2 blendingEnabled, 3 sourceRGB, 4 destinationRGB, 6 sourceAlpha, 7 destinationAlpha
 *   (absent keys keep Metal's defaults). Key 0 and keys 5/8/9 (operations, write mask) are logged, not applied:
 *   the key meanings are inferred from the ARUI states (e.g. alpha reduction: src Zero, dst SourceAlpha) [guess].
 */
struct smtl_plib_att {
	NSUInteger format, src_rgb, dst_rgb, src_a, dst_a;
	int blend;
};

static const struct app_spv_entry *
app_spv_find(const char *lib, NSString *name, int stage)
{
	const char *n = [name UTF8String];

	for (unsigned i = 0; i < app_spv_count; i++) {
		if (app_spv[i].name != NULL && app_spv[i].stage == stage && strcmp(app_spv[i].lib, lib) == 0 &&
		    strcmp(app_spv[i].name, n) == 0) {
			return &app_spv[i];
		}
	}
	return NULL;
}

@interface SweetMTLPipelineLibrary : SweetForward {
@public
	id dev;
	NSString *label;
	NSString *path;
	NSString *libtag;	/* the archive's parent directory name, e.g. ActivityRingsUI.framework */
	NSData *desc;
	NSMutableDictionary *records;	/* pipeline name -> NSNumber record offset in desc */
}
- (id)initWithDevice:(id)d path:(NSString *)p;
@end

@implementation SweetMTLPipelineLibrary

static int
plib_u32(NSData *d, NSUInteger o, uint32_t *v)
{
	if (o + 4 > [d length]) {
		return -1;
	}
	memcpy(v, (const uint8_t *)[d bytes] + o, 4);
	return 0;
}

/* property list at o: value of key k, or -1 */
static int64_t
plib_prop(NSData *d, NSUInteger o, unsigned key)
{
	const uint8_t *b = [d bytes];
	NSUInteger len = [d length], q;
	unsigned n;

	if (o >= len) {
		return -1;
	}
	n = b[o];
	q = o + 1;
	for (unsigned i = 0; i < n && q + 2 <= len; i++) {
		unsigned k = b[q], sz = b[q + 1];
		uint32_t v = 0;

		if (q + 2 + sz > len) {
			return -1;
		}
		if (sz == 4) {
			memcpy(&v, b + q + 2, 4);
		} else if (sz == 1) {
			v = b[q + 2];
		}
		if (k == key) {
			return v;
		}
		q += 2 + sz;
	}
	return -1;
}

static NSString *
plib_str(NSData *d, NSUInteger o)
{
	const char *b = (const char *)[d bytes];
	NSUInteger len = [d length], e = o;

	while (e < len && b[e] != 0) {
		e++;
	}
	if (o >= len || e >= len) {
		return nil;
	}
	return [[[NSString alloc] initWithBytes:b + o length:e - o encoding:NSUTF8StringEncoding] autorelease];
}

- (id)initWithDevice:(id)d path:(NSString *)p
{
	uint32_t n = 0, sec7 = 0, count = 0;

	self = [super init];
	if (self == nil) {
		return nil;
	}
	dev = [d retain];
	path = [p copy];
	libtag = [[[p stringByDeletingLastPathComponent] lastPathComponent] copy];
	desc = [[NSData alloc] initWithContentsOfFile:[p stringByAppendingPathComponent:@"pipelines.desc"]];
	records = [NSMutableDictionary new];
	if (desc == nil || plib_u32(desc, 0, &n) != 0 || n < 8 || plib_u32(desc, 4 + 7 * 4, &sec7) != 0 ||
	    plib_u32(desc, sec7, &count) != 0 || count > 4096) {
		smtl_log("M6: %s: no readable pipelines.desc", [p UTF8String]);
		[self release];
		return nil;
	}
	for (uint32_t i = 0; i < count; i++) {
		uint32_t rel = 0;
		int64_t name_off;
		NSString *name;

		if (plib_u32(desc, sec7 + 4 + 4 * i, &rel) != 0) {
			break;
		}
		name_off = plib_prop(desc, sec7 + rel, 0);
		name = name_off >= 0 ? plib_str(desc, sec7 + rel + (NSUInteger)name_off) : nil;
		if (name != nil) {
			records[name] = @(sec7 + rel);
		}
	}
	smtl_log("M6: pipeline archive %s (%s): %lu render pipelines", [p UTF8String], [libtag UTF8String],
	    (unsigned long)[records count]);
	return self;
}

- (void)dealloc
{
	[records release];
	[desc release];
	[libtag release];
	[path release];
	[label release];
	[dev release];
	[super dealloc];
}

- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *c = [s copy]; [label release]; label = c; }
- (NSArray *)pipelineNames { return [records allKeys]; }

/* function entry at o: its name when it is a plain library function (kind 1) */
- (NSString *)functionAt:(NSUInteger)o
{
	uint32_t cnt = 0, off_name = 0, off_kind = 0, kind = 0;

	if (plib_u32(desc, o, &cnt) != 0 || cnt < 2 || plib_u32(desc, o + 4, &off_name) != 0 ||
	    plib_u32(desc, o + 8, &off_kind) != 0 || plib_u32(desc, o + off_kind, &kind) != 0) {
		return nil;
	}
	if (kind != 1) {
		smtl_log("M6: function entry kind %u (specialized functions are not read)", kind);
		return nil;
	}
	return plib_str(desc, o + off_name);
}

- (id)newRenderPipelineStateWithName:(NSString *)name options:(NSUInteger)options
    reflection:(id *)reflection error:(NSError **)err
{
	struct sweet_vk *vk = sweet_device_vk(dev);
	NSNumber *rec = name != nil ? records[name] : nil;
	NSUInteger r;
	int64_t vo, fo, ao;
	NSString *vfn, *ffn;
	struct smtl_plib_att att = { 80 /* BGRA8Unorm */, MTLBlendFactorOne, MTLBlendFactorZero, MTLBlendFactorOne,
	    MTLBlendFactorZero, 0 };
	const struct app_spv_entry *ve, *fe;
	SweetMTLRenderPipeline *ret;
	VkPipeline pl = VK_NULL_HANDLE;
	VkPipelineLayout lay = VK_NULL_HANDLE;
	VkRenderPass rp = VK_NULL_HANDLE;

	(void)options;
	if (reflection != NULL) {
		*reflection = nil;
	}
	if (err != NULL) {
		*err = nil;
	}
	if (rec == nil || vk == NULL) {
		smtl_log("M6: %s: no pipeline \"%s\"", [libtag UTF8String], name != nil ? [name UTF8String] : "(nil)");
		return nil;
	}
	/*
	 * One pipeline state per archive entry and process: ActivityRingsUI builds a renderer per ring view, and each
	 * asked for the same 5 pipelines again; every PanVK compile kept compiler memory, so FitnessWidget's malloc
	 * footprint grew to 28 MiB and jetsam (30 MiB) killed it after its third view (log rings3-20261217T061229Z).
	 * Pipeline states are immutable in Metal, so handing out the same object is what a cache is allowed to do.
	 */
	static NSMutableDictionary *plib_cache;
	NSString *ckey = [NSString stringWithFormat:@"%p/%@/%@", (void *)vk, libtag, name];	/* VkPipelines belong to one VkDevice */

	@synchronized([SweetMTLPipelineLibrary class]) {
		SweetMTLRenderPipeline *hit;

		if (plib_cache == nil) {
			plib_cache = [[NSMutableDictionary alloc] init];
		}
		hit = plib_cache[ckey];
		if (hit != nil) {
			return [hit retain];
		}
	}
	r = [rec unsignedIntegerValue];
	vo = plib_prop(desc, r, 1);
	fo = plib_prop(desc, r, 2);
	ao = plib_prop(desc, r, 8);
	vfn = vo >= 0 ? [self functionAt:r + (NSUInteger)vo] : nil;
	ffn = fo >= 0 ? [self functionAt:r + (NSUInteger)fo] : nil;
	if (ao >= 0) {
		uint32_t na = 0, rel = 0;

		if (plib_u32(desc, r + (NSUInteger)ao, &na) == 0 && na >= 1 &&
		    plib_u32(desc, r + (NSUInteger)ao + 4, &rel) == 0) {
			NSUInteger a = r + (NSUInteger)ao + rel;
			int64_t v;

			if ((v = plib_prop(desc, a, 1)) >= 0) att.format = (NSUInteger)v;
			if ((v = plib_prop(desc, a, 2)) >= 0) att.blend = v != 0;
			if ((v = plib_prop(desc, a, 3)) >= 0) att.src_rgb = (NSUInteger)v;
			if ((v = plib_prop(desc, a, 4)) >= 0) att.dst_rgb = (NSUInteger)v;
			if ((v = plib_prop(desc, a, 6)) >= 0) att.src_a = (NSUInteger)v;
			if ((v = plib_prop(desc, a, 7)) >= 0) att.dst_a = (NSUInteger)v;
			if (plib_prop(desc, a, 5) > 0 || plib_prop(desc, a, 8) > 0 || plib_prop(desc, a, 9) >= 0) {
				smtl_log("M6: %s: attachment keys 5/8/9 (blend operations, write mask) are not applied",
				    [name UTF8String]);
			}
		}
		if (na > 1) {
			smtl_log("M6: %s has %u color attachments; only the first is used", [name UTF8String], na);
		}
	}
	ve = vfn != nil ? app_spv_find([libtag UTF8String], vfn, 0) : NULL;
	fe = ffn != nil ? app_spv_find([libtag UTF8String], ffn, 1) : NULL;
	smtl_log("M6: %s \"%s\": %s + %s (format %lu blend %d rgb %lu/%lu alpha %lu/%lu) spirv %d/%d",
	    [libtag UTF8String], [name UTF8String], vfn != nil ? [vfn UTF8String] : "?", ffn != nil ? [ffn UTF8String] : "?",
	    (unsigned long)att.format, att.blend, (unsigned long)att.src_rgb, (unsigned long)att.dst_rgb,
	    (unsigned long)att.src_a, (unsigned long)att.dst_a, ve != NULL, fe != NULL);
	ret = [[SweetMTLRenderPipeline alloc] initWithDevice:dev vertex:vfn fragment:ffn];
	if (ve == NULL || fe == NULL || ca_vk_format(att.format) == 0) {
		return ret;	/* a pipeline that draws nothing, as before (no SPIR-V for it) */
	}
	ret->app = 1;
	ret->app_v = ve->words;
	ret->app_vsz = ve->size;
	ret->app_f = fe->words;
	ret->app_fsz = fe->size;
	ret->vk_format = ca_vk_format(att.format);
	ret->blend = att.blend;
	ret->src_factor = ca_vk_blend(att.src_rgb);
	ret->dst_factor = ca_vk_blend(att.dst_rgb);
	ret->src_alpha = ca_vk_blend(att.src_a);
	ret->dst_alpha = ca_vk_blend(att.dst_a);
	ret->base_topology = 3;	/* TRIANGLE_LIST */
	if (sweet_vk_ca_pipeline3(vk, ret->vk_format, ret->blend, ret->src_factor, ret->dst_factor, ret->src_alpha,
	    ret->dst_alpha, 1, ret->app_v, ret->app_vsz, ret->app_f, ret->app_fsz, NULL, 0, NULL, 0, 3, &pl, &lay,
	    &rp) == 0) {
		[ret setVk:pl layout:lay pass:rp];
		task_vm_info_data_t vi = { 0 };
		mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;
		malloc_statistics_t ms = { 0 };

		(void)task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vn);
		malloc_zone_statistics(NULL, &ms);
		smtl_log("M6: %s -> VkPipeline %p (KB footprint %llu malloc in use %lu)", [name UTF8String], pl,
		    (unsigned long long)(vi.phys_footprint >> 10), (unsigned long)(ms.size_in_use >> 10));
	} else {
		smtl_log("M6: %s: VkPipeline failed", [name UTF8String]);
		return ret;	/* not cached: a later request may succeed */
	}
	@synchronized([SweetMTLPipelineLibrary class]) {
		if (plib_cache[ckey] == nil) {
			plib_cache[ckey] = ret;
		}
	}
	return ret;
}

- (id)newRenderPipelineStateWithName:(NSString *)name options:(NSUInteger)options
    reflection:(id *)reflection error:(NSError **)err completionHandler:(id)handler
{
	(void)handler;
	return [self newRenderPipelineStateWithName:name options:options reflection:reflection error:err];
}

- (id)newRenderPipelineStateWithName:(NSString *)name error:(NSError **)err
{
	return [self newRenderPipelineStateWithName:name options:0 reflection:NULL error:err];
}

@end

/* Is this process allowed to see the stage-M0 device? Default: only the smoke test. */
static int
sweet_client_allowed(const char *name)
{
	FILE *file;
	char line[128];
	int allowed = 0;

	if (name == NULL) {
		return 0;
	}
	if (strcmp(name, SMTL_DEFAULT_CLIENT) == 0) {
		return 1;
	}
	file = fopen(SMTL_CLIENTS, "r");
	if (file == NULL) {
		return 0;
	}
	while (fgets(line, sizeof(line), file) != NULL) {
		char *first = line;
		char *end;

		while (*first != '\0' && isspace((unsigned char)*first)) {
			first++;
		}
		end = first + strlen(first);
		while (end > first && isspace((unsigned char)end[-1])) {
			*--end = '\0';
		}
		if (*first == '\0' || *first == '#') {
			continue;
		}
		if (strcmp(first, name) == 0) {
			allowed = 1;
			break;
		}
		/*
		 * "*": every process except those whose CoreAnimation then renders with Metal, which must be named on their own
		 * line: backboardd/SpringBoard prefer a Metal composite CA never encodes and the display stalls (docs/research/46
		 * 4j/4k); chronod (widget host) renders the widgets through CA's Metal pipelines, which have no SPIR-V yet, and
		 * every widget turns black (run cycle-20261217T144651Z); MapKit's snapshot service renders map images with its own
		 * untranslated shaders and the Maps widget turns black (user, run census3). Metal census runs.
		 */
		if (strcmp(first, "*") == 0 && strcmp(name, "backboardd") != 0 && strcmp(name, "SpringBoard") != 0 &&
		    strcmp(name, "chronod") != 0 && strcmp(name, "com.apple.MapKit.SnapshotService") != 0) {
			allowed = 1;
		}
	}
	fclose(file);
	return allowed;
}

/* Device methods copied onto the runtime class. No ivars; state lives in the associated object. */
@interface SweetDeviceMethods : NSObject
@end

@implementation SweetDeviceMethods

- (id)init
{
	smtl_log("plain init refused; Metal must use initWithAcceleratorPort:");
	[self release];
	return nil;
}

- (id)initWithAcceleratorPort:(uint32_t)port
{
	const char *proc = getprogname();
	uint64_t registry = 0;
	void *iokit;
	int rc = -1;

	if (proc == NULL) {
		proc = "?";
	}
	smtl_log("initWithAcceleratorPort %u in %s", port, proc);
	if (port == 0) {
		smtl_log("accelerator port 0, refusing");
		[self release];
		return nil;
	}
	if (!sweet_client_allowed(proc)) {
		smtl_log("refusing: %s is not in %s (default client only: %s)", proc,
		    SMTL_CLIENTS, SMTL_DEFAULT_CLIENT);
		[self release];
		return nil;
	}

	iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
	if (iokit != NULL) {
		int (*get_registry_id)(uint32_t, uint64_t *) = (int (*)(uint32_t, uint64_t *))
		    dlsym(iokit, "IORegistryEntryGetRegistryEntryID");
		if (get_registry_id != NULL) {
			rc = get_registry_id(port, &registry);
		}
		dlclose(iokit);
	}
	if (rc != 0 || registry == 0) {
		smtl_log("registry id failed (rc %d, id %llu), refusing", rc,
		    (unsigned long long)registry);
		[self release];
		return nil;
	}
	{
		SweetOwner *owner = [SweetOwner new];

		if (owner == nil) {
			[self release];
			return nil;
		}
		owner->registry = registry;
		objc_setAssociatedObject(self, &smtl_owner_key, owner,
		    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		[owner release];
	}
	{
		SweetOwner *owner = (SweetOwner *)objc_getAssociatedObject(self, &smtl_owner_key);

		/*
		 * Device memory a Metal client does not need, counted against small jetsam limits (FitnessWidget: 30 MiB,
		 * killed at 21776 KB iokit_mapped, log rings-20261217T054943Z): PanVK's u_trace copy buffer is 10 MiB by
		 * default (panvk_vX_utrace.c get_utrace_clone_mem_size, used only when tracing is on). Set before the device
		 * opens; an explicit environment value wins. The tiler heap's 5 x 2 MiB initial chunks stay CPU-mapped
		 * (12192 KB iokit_mapped at the 30 MB kill, log cycle-20261217T112405Z), so sweet_drm_csf_heap_small caps
		 * them at 2. The group 1 cs 2 seq 10 hang once blamed on the cap was the shim's syncobj bug (one pending
		 * signal per syncobj); the shim still has no heap growth path.
		 */
		setenv("PANVK_UTRACE_CLONE_MEM_SIZE", "65536", 0);
		sweet_drm_csf_heap_small = 1;
		if (strcmp(getprogname(), "backboardd") == 0) {
			/*
			 * The CA render server has no small jetsam limit, and its merged render passes (sweet_vk.c svk_pend) bin
			 * far more per pass than a widget: 2 x 2 MiB without growth hung the tiler (run cycle-20261227T042713Z).
			 * 16 x 2 MiB. SMTL_HEAP_CHUNKS=N overrides (0 = Mesa's own initial count).
			 */
			const char *e = getenv("SMTL_HEAP_CHUNKS");

			sweet_drm_csf_heap_small = 0;
			sweet_drm_csf_heap_min = e != NULL ? atoi(e) : 16;
		}
		if (owner == NULL ||
		    sweet_vk_open(&owner->vk, "/usr/local/lib/libvulkan_panfrost.dylib") != 0) {
			smtl_log("Vulkan device open failed; refusing the Metal device");
			[self release];
			return nil;
		}
		owner->vk_ok = 1;
		smtl_log("Vulkan device open (M2 transfer path)");
		if (smtl_perf_gpu_on()) {
			sweet_vk_set_gpu_time_cb(smtl_perf_gpu_cb);
			smtl_log("SMTL_PERF_GPU: CA draws timed with GPU timestamps");
		}
	}
	smtl_log("device up: registryID %llu, M2 transfer path (buffers/queue/blit)",
	    (unsigned long long)registry);
	return self;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-missing-super-calls"
- (void)dealloc
{
	objc_setAssociatedObject(self, &smtl_owner_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	/* The private base initialiser never ran, so only dispose the instance. */
	object_dispose(self);
}
#pragma clang diagnostic pop

- (NSString *)name
{
	return @"PixOS SweetMetal M0 (Mali-G710, discovery only)";
}

- (NSString *)vendorName
{
	return @"PixOS";
}

- (uint64_t)registryID
{
	return sweet_owner_registry(self);
}

- (NSUInteger)maxBufferLength
{
	return (NSUInteger)256 << 20;
}

/* M5: CA read these and got zero through the forwarding stub. */
- (NSUInteger)maxTextureLayers { return 2048; }
- (NSUInteger)maxComputeThreadgroupMemory { return 64 * 1024; }

- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)descriptor
{
	struct sweet_vk *vk = sweet_device_vk(self);
	struct sweet_vk_sampler_params sp;
	VkSampler s = VK_NULL_HANDLE;

	if (vk == NULL || descriptor == nil) {
		return nil;
	}
	memset(&sp, 0, sizeof(sp));
	sp.min_filter = [descriptor minFilter] == MTLSamplerMinMagFilterNearest ? 0 : 1;
	sp.mag_filter = [descriptor magFilter] == MTLSamplerMinMagFilterNearest ? 0 : 1;
	sp.mip_filter = [descriptor mipFilter] == MTLSamplerMipFilterNearest ? 0 :
	    ([descriptor mipFilter] == MTLSamplerMipFilterNotMipmapped ? 0 : 1);
	/* MTLSamplerAddressMode -> VkSamplerAddressMode (raw values differ: Metal's 0 is clamp-to-edge, Vulkan's 0
	 * repeat; until 2026-12-17 they were passed through, so CA's clamped samplers repeated) */
	{
		static const int vk_mode[6] = { 2, 2, 0, 1, 3, 3 };	/* edge, mirror-clamp (no ext), repeat, mirror, zero, border */

		sp.address_u = vk_mode[[descriptor sAddressMode] < 6 ? [descriptor sAddressMode] : 0];
		sp.address_v = vk_mode[[descriptor tAddressMode] < 6 ? [descriptor tAddressMode] : 0];
		sp.address_w = vk_mode[[descriptor rAddressMode] < 6 ? [descriptor rAddressMode] : 0];
	}
	sp.max_lod = (float)[descriptor lodMaxClamp];
	sp.min_lod = (float)[descriptor lodMinClamp];
	sp.lod_bias = 0.0f;
	sp.compare = -1;
	if (sweet_vk_sampler_create(vk, &sp, &s) != 0) {
		smtl_log("newSamplerStateWithDescriptor: Vulkan sampler failed (min %lu mag %lu)",
		    (unsigned long)[descriptor minFilter], (unsigned long)[descriptor magFilter]);
		return nil;
	}
	/* new* returns +1 (Cocoa ownership rule): autoreleased, ARC callers over-released it (FitnessWidget SIGSEGV in objc_release under an autorelease pool pop, log cycle-20261217T135126Z) */
	{
		SweetMTLSamplerState *st = [[SweetMTLSamplerState alloc] initWithDevice:self sampler:s];
		uint32_t w = 0;

		/* metal2vulkan's SamplerWord (RESOURCE-ID.md "The sampler word"): raw Metal values per field */
		w |= [descriptor normalizedCoordinates] ? 0 : 1u;
		w |= [descriptor minFilter] == MTLSamplerMinMagFilterLinear ? 1u << 1 : 0;
		w |= [descriptor magFilter] == MTLSamplerMinMagFilterLinear ? 1u << 2 : 0;
		w |= (uint32_t)([descriptor mipFilter] & 3) << 3;
		w |= (uint32_t)([descriptor sAddressMode] & 7) << 5;
		w |= (uint32_t)([descriptor tAddressMode] & 7) << 8;
		w |= (uint32_t)([descriptor rAddressMode] & 7) << 11;
		w |= (uint32_t)([descriptor borderColor] & 3) << 14;
		w |= (uint32_t)([descriptor maxAnisotropy] > 1) << 21;
		w |= (15u - 15u) << 26;	/* lodMaxClamp: level 15 (any clamp at or past 15 levels) */
		{
			float mx = [descriptor lodMaxClamp], mn = [descriptor lodMinClamp];
			unsigned lmax = mx >= 15.0f ? 15 : (unsigned)(mx + 0.5f), lmin = mn <= 0.0f ? 0 : (mn >= 15.0f ? 15 : (unsigned)(mn + 0.5f));

			w |= (lmin & 15u) << 22;
			w |= ((15u - lmax) & 15u) << 26;
		}
		if (st != nil) {
			st->word = w;
		}
		return st;
	}
}

- (BOOL)supportsVertexAmplificationCount:(NSUInteger)count { (void)count; return NO; }
- (BOOL)supportsExtendedXRNFormats { return NO; }
/*
 * CA's CAMetalLayer raises CAMetalLayerInvalid "unsupported extended range format" when a layer gets an XR10 pixel
 * format and the device says NO here (QuartzCore 20H392 layer_private_check_pixel_format 0x1883712dc); AegirPoster
 * sets one and aborted on every launch (run cycle-20261219T122813Z: 71 launches). The XR formats are held as BGRA8
 * (smtl_pixel_vk_format). YES only for AegirPoster, so backboardd and the other clients keep picking what they did.
 */
- (BOOL)supportsExtendedXR10Formats
{
	return strcmp(getprogname(), "AegirPoster") == 0;
}
/*
 * Row alignment of IOSurface-backed textures. 64 bytes: the pitch xnu 0159/0467 gives large surfaces so Mali can import
 * them linearly (docs/research/46 4m); CollectionsPoster asks.
 */
- (NSUInteger)iosurfaceTextureAlignmentBytes { return 64; }

/* PanVK's VkPhysicalDeviceLimits maxComputeWorkGroupSize (from the kernel's max_threads_per_wg) */
- (MTLSize)maxThreadsPerThreadgroup
{
	struct sweet_vk *vk = sweet_device_vk(self);

	if (vk == NULL) {
		return MTLSizeMake(0, 0, 0);
	}
	return MTLSizeMake(vk->max_wg[0], vk->max_wg[1], vk->max_wg[2]);
}

/* fences order work between encoders; every pass here finishes before commit returns, so a fence has nothing to do */
- (id)newFence
{
	return [SweetForward new];	/* +1 */
}

- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)descriptor
{
	NSUInteger size = descriptor != nil ? [descriptor size] : 0;

	smtl_log("M5: newHeapWithDescriptor %lu bytes (virtual heap over the device)", (unsigned long)size);
	return [[SweetMTLHeap alloc] initWithDevice:self size:size];	/* +1, see newSamplerStateWithDescriptor */
}

- (uint64_t)dedicatedMemorySize
{
	return 0;
}

- (uint64_t)sharedMemorySize
{
	return (uint64_t)[NSProcessInfo processInfo].physicalMemory;
}

- (uint64_t)recommendedMaxWorkingSetSize
{
	return (uint64_t)512 << 20;
}

/*
 * The device memory this process holds. It returned 0: CA sizes its cache of released render targets by
 * it against recommendedMaxWorkingSetSize (assumed; CA never called setPurgeableState in run
 * cycle-20261218T190217Z), and backboardd kept screen-sized targets until the kernel's 1 GiB cap.
 */
- (uint64_t)currentAllocatedSize
{
	return sweet_vk_mem_held();
}

- (BOOL)hasUnifiedMemory
{
	return YES;
}

- (BOOL)isLowPower
{
	return NO;
}

- (BOOL)isHeadless
{
	return YES;
}

- (BOOL)isRemovable
{
	return NO;
}

/*
 * M5: what the device claims. PanVK on the Mali-G710 provides the classic Metal 2 feature sets (the
 * Vulkan 1.1/1.2 core, BGRA8 render targets, indirect draws, 32-bit indices), so claim the iOS GPU
 * families 1-3 and the Common families; do NOT claim family 4/5 (Apple-specific wide colour, lossless
 * compression, SIMD-scoped) and not Metal 3. Every query is logged once - CoreAnimation's choice of its
 * Metal compositor depends on these answers.
 */
#define SMTL_FAMILY_LOG 64
static struct { NSUInteger v; int yes; } smtl_family_seen[SMTL_FAMILY_LOG];
static unsigned smtl_family_n;

static void
smtl_log_capability(const char *what, NSUInteger v, int yes)
{
	for (unsigned i = 0; i < smtl_family_n; i++) {
		if (smtl_family_seen[i].v == v && strcmp(what, "family") == 0) {
			return;
		}
	}
	if (smtl_family_n < SMTL_FAMILY_LOG) {
		smtl_family_seen[smtl_family_n].v = v;
		smtl_family_seen[smtl_family_n].yes = yes;
		smtl_family_n++;
	}
	smtl_log("M5: supports%s %lu -> %s", what, (unsigned long)v, yes ? "YES" : "no");
}

- (BOOL)supportsFamily:(NSUInteger)family
{
	/*
	 * M5 experiment: also claim Apple4/Apple5. PanVK on the G710 covers what those families promise
	 * (Vulkan 1.1/1.2 core, BGRA8 render targets, indirect draws, 32-bit indices); the open question is
	 * whether CoreAnimation's Metal compositor needs one of them before it encodes its frames.
	 */
	int yes = (family >= 1001 && family <= 1005) ||		/* MTLGPUFamilyApple1..5 */
	    (family >= 3001 && family <= 3003);			/* MTLGPUFamilyCommon1..3 */

	smtl_log_capability("Family", family, yes);
	return yes;
}

- (BOOL)supportsFeatureSet:(NSUInteger)set
{
	/* MTLFeatureSet_iOS_GPUFamily{1,2,3}_vN: 0-10 except the GLES-3-only 4; iOS families 1-3 all editions */
	/* M5: also 11 (iOS_GPUFamily4_v1), 15 (4_v2) and 16 (5_v1) - CA asks for 11/16/17 and its Metal
	 * compositor may gate on them (the families above are already claimed). */
	static const NSUInteger supported[] = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
	int yes = 0;

	for (unsigned i = 0; i < sizeof(supported) / sizeof(supported[0]); i++) {
		if (supported[i] == set) {
			yes = 1;
			break;
		}
	}
	smtl_log_capability("FeatureSet", set, yes);
	return yes;
}

- (BOOL)supportsTextureSampleCount:(NSUInteger)count
{
	return count == 1;
}

- (BOOL)supportsRaytracing
{
	return NO;
}

- (BOOL)supportsFunctionPointers
{
	return NO;
}

- (BOOL)supportsDynamicLibraries
{
	return NO;
}

- (BOOL)supportsPullModelInterpolation
{
	return NO;
}

- (BOOL)supportsRasterOrderGroups
{
	return NO;
}

- (BOOL)areProgrammableSamplePositionsSupported
{
	return NO;
}

- (BOOL)areBarycentricCoordsSupported
{
	return NO;
}

- (BOOL)areRasterOrderGroupsSupported
{
	return NO;
}

- (NSUInteger)readWriteTextureSupport
{
	return 0;
}

- (BOOL)supportsMemorylessRenderTargets
{
	return NO;
}

- (BOOL)supportsNativeHardwareFP16
{
	return NO;
}

- (BOOL)supportsTileShaders
{
	return NO;
}

- (BOOL)supportsSIMDGroup
{
	return NO;
}

- (BOOL)supportsYCBCRFormats
{
	return NO;
}

- (BOOL)supportsYCBCRFormats12
{
	return NO;
}

- (BOOL)supportsYCBCRPackedFormats12
{
	return NO;
}

- (NSUInteger)minConstantBufferAlignmentBytes
{
	return 256;
}

- (NSUInteger)deviceLinearReadOnlyTextureAlignmentBytes
{
	return 16;
}

- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(NSUInteger)format
{
	(void)format;
	return 16;
}

- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(NSUInteger)format
{
	(void)format;
	return 16;
}

- (NSUInteger)iosurfaceReadOnlyTextureAlignmentBytes
{
	return 256;
}

- (NSUInteger)maxFragmentTextures
{
	/*
	 * PanVK's maxPerStageDescriptorSampledImages. Was 0 (M0 placeholder); CA::OGL::new_metal_context stores it at
	 * ctx+0xa18 (20H392 QuartzCore 0x188488710).
	 */
	struct sweet_vk *vk = sweet_device_vk(self);

	return vk != NULL ? vk->max_stage_images : 0;
}

- (NSUInteger)maxFragmentSamplers
{
	/*
	 * PanVK's maxPerStageDescriptorSamplers. Was 0 (M0 placeholder); CA::OGL::new_metal_context stores it (or
	 * maxFragmentTextures, whichever it picks) at ctx+0xa18 (20H392 QuartzCore 0x188488718).
	 */
	struct sweet_vk *vk = sweet_device_vk(self);

	return vk != NULL ? vk->max_stage_samplers : 0;
}

- (NSUInteger)maxTextureWidth2D
{
	/*
	 * PanVK's maxImageDimension2D. Was 0 (an M0 placeholder): CoreAnimation's MetalContext::get_surface compares the
	 * display surface with this limit and dropped every one ("Ignoring [1125 x 2436] invalid surface dimensions", 29x in
	 * cycle-20261217T203924Z), so its Metal compositor never had a target and presented black frames.
	 */
	struct sweet_vk *vk = sweet_device_vk(self);

	return vk != NULL ? vk->max_dim2d : 0;
}

- (NSUInteger)maxTextureHeight2D
{
	/*
	 * PanVK's maxImageDimension2D. Was 0 (an M0 placeholder): CoreAnimation's MetalContext::get_surface compares the
	 * display surface with this limit and dropped every one ("Ignoring [1125 x 2436] invalid surface dimensions", 29x in
	 * cycle-20261217T203924Z), so its Metal compositor never had a target and presented black frames.
	 */
	struct sweet_vk *vk = sweet_device_vk(self);

	return vk != NULL ? vk->max_dim2d : 0;
}

- (NSUInteger)maxColorAttachments
{
	/*
	 * PanVK's maxColorAttachments. Was 0 (M0 placeholder): CA::OGL::new_metal_context stores min(maxColorAttachments, 3)
	 * at ctx+0xa38 and MetalContext::create_surface refuses every surface type above it, so with 0 each offscreen
	 * surface failed (SMTL_CA_VTHOOK run cycle-20261218T084713Z: create_surface type 1 ... -> 0x0, every call) and CA
	 * had no backdrop buffer, no blur and no offscreen passes (20H392 QuartzCore 0x188488738..0x188488758, 0x18830cba4).
	 */
	struct sweet_vk *vk = sweet_device_vk(self);

	return vk != NULL ? vk->max_color_att : 0;
}

/* M0 creates nothing. Each of these logs once so the next stage knows the call order. */
- (id)newCommandQueue
{
	struct sweet_vk *vk = sweet_device_vk(self);

	if (vk == NULL) {
		smtl_log("newCommandQueue: no Vulkan device");
		return nil;
	}
	smtl_log("newCommandQueue: M2 queue");
	return [[SweetMTLQueue alloc] initWithDevice:self vk:vk];
}

- (id)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count
{
	if (count == 0) {
		return nil;
	}
	return [self newCommandQueue];
}

- (id)newBufferWithLength:(NSUInteger)length options:(NSUInteger)options
{
	struct sweet_vk *vk = sweet_device_vk(self);

	if (vk == NULL) {
		smtl_log("newBufferWithLength: no Vulkan device");
		return nil;
	}
	return [[SweetMTLBuffer alloc] initWithDevice:self vk:vk length:length
	    options:options bytes:NULL];
}

/* M7: CA's vertex arena (162 calls per boot, run cycle-20261217T230120Z, all "unsupported" until now: every CA draw
 * read vertex buffer 0 as nil). The client's pages stay the contents; replay copies them into the VkBuffer. */
- (id)newBufferWithBytesNoCopy:(void *)bytes length:(NSUInteger)length options:(NSUInteger)options
    deallocator:(void (^)(void *, NSUInteger))deallocator
{
	struct sweet_vk *vk = sweet_device_vk(self);
	SweetMTLBuffer *b;

	if (vk == NULL || bytes == NULL) {
		return nil;
	}
	smtl_buffer_quiet = 1;
	b = [[SweetMTLBuffer alloc] initWithDevice:self vk:vk length:length options:options bytes:bytes];
	smtl_buffer_quiet = 0;
	if (b != nil) {
		b->client = bytes;
		b->client_free = [deallocator copy];
	}
	return b;
}

- (id)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length
    options:(NSUInteger)options
{
	struct sweet_vk *vk = sweet_device_vk(self);

	if (vk == NULL || bytes == NULL) {
		smtl_log("newBufferWithBytes: no Vulkan device or no bytes");
		return nil;
	}
	return [[SweetMTLBuffer alloc] initWithDevice:self vk:vk length:length
	    options:options bytes:bytes];
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
	struct sweet_vk *vk = sweet_device_vk(self);
	NSUInteger width, height, format;

	if (vk == NULL || descriptor == nil) {
		return nil;
	}
	width = [descriptor width];
	height = [descriptor height];
	format = [descriptor pixelFormat];
	if (smtl_format_bpp(format) == 0) {
		smtl_log("newTextureWithDescriptor: format %lu has no known pixel size",
		    (unsigned long)format);
		return nil;
	}
	{
		SweetMTLTexture *t = [[SweetMTLTexture alloc] initWithDevice:self width:width height:height format:format];

		if (t != nil) {
			t->storage_mode = [descriptor storageMode];
			/* the descriptor's usage (ShaderRead/Write, RenderTarget): it stayed 0, so every texture said no
			 * shader may read it, and CA never captured a backdrop (runs cycle-20261218T072808Z..081640Z) */
			t->usage = [descriptor usage];
			/* mip levels: CA's variable blur draws its chain into levels 1.. of one texture and reads them
			 * by a per-pixel level; with one level its source stayed empty and the App Library's header
			 * drew black (probe, run cycle-20261218T124557Z) */
			t->levels = [descriptor mipmapLevelCount] > 1 ? (unsigned)[descriptor mipmapLevelCount] : 1;
			if (t->levels > 1) {
				smtl_log("ONCE texture %lux%lu fmt %lu with %u mip levels", (unsigned long)width,
				    (unsigned long)height, (unsigned long)format, t->levels);
			}
		}
		return t;
	}
}

extern uint32_t sweet_drm_csf_panel_id(void);	/* the shim (tools/mesa-csf), patch 0460 */
extern uint64_t sweet_drm_csf_arena_used(void);	/* the shim's CPU-mapping arena, for the per-frame leak check */

/* Stage M4b-2: the framebuffer's panel surface id (patch 0460 via the shim), 0 if none. Not a Metal API; the
 * gate reaches it through a category declaration, so the test binary needs no shim link. */
- (unsigned)sweetPanelSurfaceID
{
	return (unsigned)sweet_drm_csf_panel_id();
}

- (unsigned long long)sweetMappingArenaUsed
{
	return sweet_drm_csf_arena_used();
}

/* M5 bisect: run the CA pipeline builder with the known-good M4 modules. 1 = built and destroyed,
 * 0 = the builder refused, and a crash here means the builder itself is at fault. */
- (unsigned)sweetCaPipelineSelfTest
{
	struct sweet_vk *vk = sweet_device_vk(self);
	VkPipeline p = VK_NULL_HANDLE;
	VkPipelineLayout l = VK_NULL_HANDLE;
	VkRenderPass rp = VK_NULL_HANDLE;
	int r;

	if (vk == NULL) {
		return 0;
	}
	r = sweet_vk_ca_pipeline(vk, 44 /* B8G8R8A8_UNORM */, 0, 1, 1,
	    sweet_m4_vert_spv, sweet_m4_vert_spv_size, sweet_m4_frag_spv, sweet_m4_frag_spv_size,
	    &p, &l, &rp);
	smtl_log("M5: selftest ca_pipeline -> %d (pipeline %p layout %p pass %p)", r, p, l, rp);
	if (r == 0) {
		sweet_vk_ca_pipeline_destroy(vk, p, l, rp);
	}
	return r == 0 ? 1 : 0;
}

/* M5: end-to-end draw check without CA: the same ca_draw path (VkImage target, render pass, vertex
 * attributes/none, download) with the known-good M4 modules. Returns 1 when the draw changed pixels. */
- (unsigned)sweetCaDrawSelfTest
{
	struct sweet_vk *vk = sweet_device_vk(self);
	VkPipeline p = VK_NULL_HANDLE;
	VkPipelineLayout l = VK_NULL_HANDLE;
	VkRenderPass rp = VK_NULL_HANDLE;
	struct ca_draw cd;
	struct sweet_vk_tex *g;
	unsigned changed = 0;
	unsigned char clear_r, clear_g, clear_b;

	if (vk == NULL) {
		return 0;
	}
	if (sweet_vk_ca_pipeline2(vk, 44 /* B8G8R8A8_UNORM */, 0, 1, 1,
	    sweet_m4_vert_spv, sweet_m4_vert_spv_size, sweet_m4_frag_spv, sweet_m4_frag_spv_size,
	    NULL, 0, NULL, 0, 4 /* TRIANGLE_LIST */, &p, &l, &rp) != 0) {
		smtl_log("M5: selftest draw - pipeline failed");
		return 0;
	}
	{
		SweetMTLTexture *t = [[SweetMTLTexture alloc] initWithDevice:self width:64 height:64
		    format:80 /* BGRA8Unorm */];

		g = [t gpuTexture];
		if (g == NULL) {
			smtl_log("M5: selftest draw - no GPU texture");
			return 0;
		}
		memset(&cd, 0, sizeof(cd));
		cd.pipeline = p;
		cd.layout = l;
		cd.pass = rp;
		cd.target = g;
		cd.clear = 1;
		cd.clear_color[0] = 0.0f;
		cd.clear_color[1] = 0.0f;
		cd.clear_color[2] = 0.0f;
		cd.clear_color[3] = 1.0f;
		cd.viewport_w = 64;
		cd.viewport_h = 64;
		cd.scissor_w = 64;
		cd.scissor_h = 64;
		cd.vertex_count = 3;
		cd.topology = 4;
		smtl_log_image_base();
		/* transfer round trip first: upload a pattern, download it, compare */
		if ([t syncToGpu] != 0) {
			smtl_log("M5: selftest draw - upload failed");
		} else {
			uint8_t *check = malloc((size_t)t->w * t->h * t->bpp);

			memset(check, 0, (size_t)t->w * t->h * t->bpp);
			if (check != NULL && sweet_vk_tex_download(vk, g, check, (unsigned)t->bpr) == 0) {
				if (memcmp(check, t->pixels, (size_t)t->w * t->h * t->bpp) == 0) {
					smtl_log("M5: selftest transfer upload+download -> PASS");
				} else {
					smtl_log("M5: selftest transfer upload+download -> MISMATCH");
				}
			} else {
				smtl_log("M5: selftest transfer download failed");
			}
			free(check);
		}
		smtl_log("M5: selftest draw - starting the draw");
		{
			int dr = sweet_vk_ca_draw(vk, &cd);

			smtl_log("M5: selftest draw - ca_draw returned %d", dr);
			if (dr != 0) {
				[t release];
				return 0;
			}
		}
		smtl_log("M5: selftest draw - downloading");
		if (sweet_vk_tex_download(vk, g, t->pixels, (unsigned)t->bpr) != 0) {
			smtl_log("M5: selftest draw - download failed");
			[t release];
			return 0;
		}
		clear_r = ((unsigned char *)t->pixels)[0];
		clear_g = ((unsigned char *)t->pixels)[1];
		clear_b = ((unsigned char *)t->pixels)[2];
		for (NSUInteger i = 0; i < t->w * t->h; i++) {
			const unsigned char *px = (const unsigned char *)t->pixels + i * t->bpp;

			if (px[0] != clear_r || px[1] != clear_g || px[2] != clear_b) {
				changed++;
			}
		}
		smtl_log("M5: selftest draw 64x64 -> %u pixels changed (corner %u,%u,%u), clear %u,%u,%u",
		    changed, ((unsigned char *)t->pixels)[0], ((unsigned char *)t->pixels)[1],
		    ((unsigned char *)t->pixels)[2], clear_r, clear_g, clear_b);
		[t release];
	}
	sweet_vk_ca_pipeline_destroy(vk, p, l, rp);
	return changed > 0 ? 1 : 0;
}

/*
 * CA asks for MTLPixelFormat 500 (a private Apple format: both planes of a biplanar YCbCr 4:2:0 surface sampled as one
 * texture, converted to RGB by the sampler -- QuartzCore has no YCbCr shader among the functions we translate) for photo
 * surfaces: '420f' 1105x1160 and 1380x1812 from the wallpaper posters (run cycle-20261219T222034Z). Refusing them made CA
 * retry 10 times a second and the poster hand out new surfaces again and again (run cycle-20261219T213711Z: backboardd
 * +430 MiB at boot, later the 2 GiB thrash). Vulkan has no format for that here, so the CPU converts once into an own
 * BGRA8 texture (a photo does not change; later writes to the surface are not seen). Matrix: the surface's
 * IOSurfaceYCbCrMatrix attachment ("ITU_R_709_2" -> BT.709, else BT.601), range from the FourCC ('420f' full,
 * '420v' video). Chroma: nearest sample of the 2x2 block.
 */
#define SMTL_PIXEL_FORMAT_YCBCR420_2P 500
static void
smtl_ycbcr420_to_bgra(const uint8_t *y_plane, size_t y_row, const uint8_t *c_plane, size_t c_row, uint8_t *out, size_t w,
    size_t h, bool full, bool bt709)
{
	/* 16.16 fixed point; coefficients of BT.601 / BT.709 (ITU-R BT.601-7 and BT.709-6, Kr/Kb 0.299/0.114 and 0.2126/0.0722) */
	const int32_t cr_r = bt709 ? 103206 : 91881, cb_g = bt709 ? 12276 : 22554, cr_g = bt709 ? 30679 : 46802,
	    cb_b = bt709 ? 121609 : 116130;
	const int32_t ys = full ? 65536 : 76309, cs = full ? 65536 : 74711;	/* video range: 255/219 and 255/224 */
	const int32_t yo = full ? 0 : 16;

	for (size_t j = 0; j < h; j++) {
		const uint8_t *yl = y_plane + j * y_row, *cl = c_plane + (j / 2) * c_row;
		uint8_t *o = out + j * w * 4;

		for (size_t i = 0; i < w; i++) {
			int32_t yy = ((int32_t)yl[i] - yo) * ys;
			int32_t cb = (((int32_t)cl[(i & ~(size_t)1)] - 128) * cs) >> 16;
			int32_t cr = (((int32_t)cl[(i & ~(size_t)1) + 1] - 128) * cs) >> 16;
			int32_t r = (yy + cr_r * cr) >> 16, g = (yy - cb_g * cb - cr_g * cr) >> 16, b = (yy + cb_b * cb) >> 16;

			o[4 * i + 0] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
			o[4 * i + 1] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
			o[4 * i + 2] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
			o[4 * i + 3] = 255;
		}
	}
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
    iosurface:(IOSurfaceRef)iosurface plane:(NSUInteger)plane
{
	struct sweet_vk *vk = sweet_device_vk(self);

	NSUInteger width, height, format, bpr, sfmt;
	void *base;

	if (vk != NULL && descriptor != nil && iosurface != NULL && plane != 0) {
		smtl_log("newTextureWithDescriptor:iosurface: plane %lu refused (id %#x format %lu)", (unsigned long)plane,
		    (unsigned)IOSurfaceGetID(iosurface), (unsigned long)[descriptor pixelFormat]);
	}
	if (vk == NULL || descriptor == nil || iosurface == NULL || plane != 0) {
		return nil;
	}
	width = [descriptor width];
	height = [descriptor height];
	format = [descriptor pixelFormat];
	sfmt = (NSUInteger)IOSurfaceGetPixelFormat(iosurface);
	if (format == SMTL_PIXEL_FORMAT_YCBCR420_2P && (sfmt == 0x34323066u || sfmt == 0x34323076u) &&
	    IOSurfaceGetPlaneCount(iosurface) == 2 && (NSUInteger)IOSurfaceGetWidth(iosurface) == width &&
	    (NSUInteger)IOSurfaceGetHeight(iosurface) == height && width > 0 && height > 0 && width <= 8192 && height <= 8192) {
		/* SweetMetal does not link Metal.framework: the class comes from the process (Metal is loaded, it loaded us) */
		MTLTextureDescriptor *d = [(Class)objc_getClass("MTLTextureDescriptor") texture2DDescriptorWithPixelFormat:
		    MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
		id<MTLTexture> t;
		uint8_t *rgb;
		bool bt709 = false;
		CFTypeRef m = IOSurfaceCopyValue(iosurface, CFSTR("IOSurfaceYCbCrMatrix"));

		if (m != NULL) {
			bt709 = CFGetTypeID(m) == CFStringGetTypeID() && CFStringFind((CFStringRef)m, CFSTR("709"), 0).location != kCFNotFound;
			CFRelease(m);
		}
		[d setUsage:[descriptor usage]];
		t = [self newTextureWithDescriptor:d];
		rgb = t != nil ? malloc(width * height * 4) : NULL;
		if (rgb == NULL || IOSurfaceLock(iosurface, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess) {
			free(rgb);
			[t release];
			smtl_log("newTextureWithDescriptor:iosurface: YCbCr id %#x %lux%lu: no texture, memory or lock",
			    (unsigned)IOSurfaceGetID(iosurface), (unsigned long)width, (unsigned long)height);
			return nil;
		}
		smtl_ycbcr420_to_bgra(IOSurfaceGetBaseAddressOfPlane(iosurface, 0), IOSurfaceGetBytesPerRowOfPlane(iosurface, 0),
		    IOSurfaceGetBaseAddressOfPlane(iosurface, 1), IOSurfaceGetBytesPerRowOfPlane(iosurface, 1), rgb, width, height,
		    sfmt == 0x34323066u, bt709);
		IOSurfaceUnlock(iosurface, kIOSurfaceLockReadOnly, NULL);
		[t replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:rgb bytesPerRow:width * 4];
		free(rgb);
		smtl_log("newTextureWithDescriptor:iosurface: YCbCr id %#x %lux%lu %s %s -> own BGRA8 texture",
		    (unsigned)IOSurfaceGetID(iosurface), (unsigned long)width, (unsigned long)height,
		    sfmt == 0x34323066u ? "full" : "video", bt709 ? "BT.709" : "BT.601");
		return t;
	}
	/*
	 * Beyond RGBA8/BGRA8: any 4-byte format over a single-plane surface with 4-byte elements is the same memory read
	 * another way. SpringBoard asks for R32Uint (53) with ShaderWrite over 'BGRA' 787x1705 surfaces, again and again
	 * with new ids (run cycle-20261219T224725Z); MTLPixelFormat 53..55 are bpp 4 here (smtl_format_bpp).
	 */
	if (format != MTLPixelFormatRGBA8Unorm && format != MTLPixelFormatBGRA8Unorm && smtl_format_bpp(format) == 4 &&
	    format >= 53 && format <= 55 && IOSurfaceGetPlaneCount(iosurface) == 0 && IOSurfaceGetBytesPerElement(iosurface) == 4) {
		static unsigned logged;

		if (logged++ < 8) {
			smtl_log("newTextureWithDescriptor:iosurface: id %#x format %lu over 4-byte surface %#lx accepted",
			    (unsigned)IOSurfaceGetID(iosurface), (unsigned long)format, (unsigned long)sfmt);
		}
	} else if (format != MTLPixelFormatRGBA8Unorm && format != MTLPixelFormatBGRA8Unorm) {
		/*
		 * Which surface CA cannot texture, once per surface id (16 ids): run cycle-20261219T213711Z failed 10 times a second on
		 * IOSurface 0x1c with format 500 while backboardd held 430 MiB more than in runs without it. FourCC, size, planes and
		 * allocation tell what kind of content it is (camera/video/photo YCbCr or something else).
		 */
		static uint32_t seen[16];
		static unsigned n_seen;
		uint32_t sid = (uint32_t)IOSurfaceGetID(iosurface);
		bool known = false;

		for (unsigned i = 0; i < n_seen; i++) {
			known = known || seen[i] == sid;
		}
		if (!known && n_seen < 16) {
			uint32_t fcc = (uint32_t)sfmt;
			char cc[5] = { (char)(fcc >> 24), (char)(fcc >> 16), (char)(fcc >> 8), (char)fcc, 0 };

			for (unsigned i = 0; i < 4; i++) {
				cc[i] = isprint((unsigned char)cc[i]) ? cc[i] : '.';
			}
			seen[n_seen++] = sid;
			smtl_log("newTextureWithDescriptor:iosurface: refused id %#x format %lu plane %lu: surface '%s' (%#x) %zux%zu planes %zu "
			    "row %zu alloc %zu KiB; texture %lux%lu usage %#lx",
			    sid, (unsigned long)format, (unsigned long)plane, cc, fcc, IOSurfaceGetWidth(iosurface), IOSurfaceGetHeight(iosurface),
			    IOSurfaceGetPlaneCount(iosurface), IOSurfaceGetBytesPerRow(iosurface), IOSurfaceGetAllocSize(iosurface) >> 10,
			    (unsigned long)width, (unsigned long)height, (unsigned long)[descriptor usage]);
		}
		smtl_log("newTextureWithDescriptor:iosurface: only RGBA8/BGRA8 (got %lu)", (unsigned long)format);
		return nil;
	}
	if ((NSUInteger)IOSurfaceGetWidth(iosurface) != width || (NSUInteger)IOSurfaceGetHeight(iosurface) != height) {
		smtl_log("newTextureWithDescriptor:iosurface: %lux%lu does not match the texture %lux%lu",
		    (unsigned long)IOSurfaceGetWidth(iosurface), (unsigned long)IOSurfaceGetHeight(iosurface),
		    (unsigned long)width, (unsigned long)height);
		return nil;
	}
	if (IOSurfaceLock(iosurface, kIOSurfaceLockAvoidSync, NULL) != kIOReturnSuccess) {
		smtl_log("newTextureWithDescriptor:iosurface: lock failed");
		return nil;
	}
	base = IOSurfaceGetBaseAddress(iosurface);
	bpr = (NSUInteger)IOSurfaceGetBytesPerRow(iosurface);
	smtl_log("newTextureWithDescriptor:iosurface: id %u %lux%lu base %p row %lu fmt %#lx (texture %#lx)",
	    (unsigned)IOSurfaceGetID(iosurface), (unsigned long)width, (unsigned long)height, base,
	    (unsigned long)bpr, (unsigned long)sfmt, (unsigned long)format);
	IOSurfaceUnlock(iosurface, kIOSurfaceLockAvoidSync, NULL);
	{
		SweetMTLTexture *t = [[SweetMTLTexture alloc] initWithDevice:self width:width height:height
		    format:format base:base bytesPerRow:bpr];

		if (t != nil) {
			t->surface_id = (unsigned)IOSurfaceGetID(iosurface);
			t->surface_size = (uint64_t)IOSurfaceGetAllocSize(iosurface);
			t->usage = [descriptor usage];	/* see newTextureWithDescriptor: */
		}
		return t;
	}
}

- (void)setGPUPriority:(NSUInteger)priority
{
	smtl_log("M5: setGPUPriority %lu (no-op)", (unsigned long)priority);
}

/* M6: binary pipeline archives (.pipelinelib): read pipelines.desc and build its pipelines from the library's
 * SPIR-V (app_spv). nil when the archive cannot be read, which makes CA fall back to compiling as before. */
- (id)newPipelineLibraryWithFilePath:(NSString *)path error:(NSError **)err
{
	if (err != NULL) {
		*err = nil;
	}
	if (path == nil || sweet_device_vk(self) == NULL) {
		return nil;
	}
	{
		/* only archives whose library we translated (gen-app-spv.py); for any other (QuartzCore's own
		 * default.pipelinelib) nil keeps CA compiling from descriptors as before */
		const char *tag = [[[path stringByDeletingLastPathComponent] lastPathComponent] UTF8String];
		unsigned have = 0;

		for (unsigned i = 0; tag != NULL && i < app_spv_count; i++) {
			have += app_spv[i].lib != NULL && strcmp(app_spv[i].lib, tag) == 0;
		}
		if (have == 0) {
			static int logged;

			if (logged++ < 4) {
				smtl_log("M6: newPipelineLibraryWithFilePath: %s -> nil (no SPIR-V for %s)", [path UTF8String],
				    tag != NULL ? tag : "?");
			}
			return nil;
		}
	}
	return [[SweetMTLPipelineLibrary alloc] initWithDevice:self path:path];
}

- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor
{
	static int logged;

	if (!logged++) {
		smtl_log("M5: newDepthStencilStateWithDescriptor depth %d %lu/%lu stencil %d (stub, no depth attachment)",
		    (int)[descriptor isDepthWriteEnabled], (unsigned long)[descriptor depthCompareFunction],
		    (unsigned long)[descriptor depthCompareFunction], (int)(descriptor.frontFaceStencil != nil));
	}
	return [SweetForward new];	/* +1, see newSamplerStateWithDescriptor */
}

/* M7: a specialised CA pair: CA's vertex layout with each Metal attribute at the location the translated module
 * reads it (ca_var_entry.loc; attributes the module does not read are left out), blending as described. */
- (id)newVarPipeline:(MTLRenderPipelineDescriptor *)descriptor var:(const struct ca_var_entry *)var format:(int)vfmt
{
	struct sweet_vk *vk = sweet_device_vk(self);
	MTLRenderPipelineColorAttachmentDescriptor *att = descriptor.colorAttachments[0];
	MTLVertexDescriptor *vd = descriptor.vertexDescriptor;
	SweetMTLRenderPipeline *ret = [[SweetMTLRenderPipeline alloc] initWithDevice:self
	    vertex:[[descriptor vertexFunction] name] fragment:[[descriptor fragmentFunction] name]];
	VkPipeline p = VK_NULL_HANDLE;
	VkPipelineLayout l = VK_NULL_HANDLE;
	VkRenderPass rp = VK_NULL_HANDLE;
	unsigned max_buffer = 0;

	if (vd != nil) {
		for (NSUInteger i = 0; i < 16 && ret->attr_count < 16; i++) {
			NSInteger fmt = (NSInteger)[vd.attributes[i] format];
			int vfmt_attr = fmt != 0 ? smtl_vertex_vk_format((NSUInteger)fmt) : 0;

			if (vfmt_attr == 0 || var->loc[i] < 0) {
				continue;
			}
			{
				static unsigned vd_logged;

				if (vd_logged < 24) {
					vd_logged++;
					smtl_log("M7: vertex attribute %lu -> location %d: format %ld offset %lu buffer %lu stride %lu",
					    (unsigned long)i, var->loc[i], (long)fmt, (unsigned long)[vd.attributes[i] offset],
					    (unsigned long)[vd.attributes[i] bufferIndex],
					    (unsigned long)[vd.layouts[[vd.attributes[i] bufferIndex]] stride]);
				}
			}
			ret->attr[ret->attr_count].location = var->loc[i];
			ret->attr[ret->attr_count].vk_format = vfmt_attr;
			ret->attr[ret->attr_count].offset = (uint32_t)[vd.attributes[i] offset];
			ret->attr[ret->attr_count].buffer = (uint32_t)[vd.attributes[i] bufferIndex];
			if (ret->attr[ret->attr_count].buffer + 1 > max_buffer) {
				max_buffer = ret->attr[ret->attr_count].buffer + 1;
			}
			ret->attr_count++;
		}
		for (unsigned b = 0; b < max_buffer && b < 8; b++) {
			ret->vb[b].stride = (uint32_t)[vd.layouts[b] stride];
			ret->vb[b].per_instance = [vd.layouts[b] stepFunction] == MTLVertexStepFunctionPerInstance;
		}
		ret->vb_count = max_buffer > 8 ? 8 : max_buffer;
	}
	ret->var = var;
	ret->vk_format = vfmt;
	ret->blend = (int)[att isBlendingEnabled];
	ret->src_factor = ca_vk_blend([att sourceRGBBlendFactor]);
	ret->dst_factor = ca_vk_blend([att destinationRGBBlendFactor]);
	ret->src_alpha = ca_vk_blend([att sourceAlphaBlendFactor]);
	ret->dst_alpha = ca_vk_blend([att destinationAlphaBlendFactor]);
	snprintf(sweet_vk_pipe_tag, sizeof(sweet_vk_pipe_tag), "%s %016llx", var->fname, (unsigned long long)var->fhash);
	unsigned tfsz = 0;
	const uint32_t *tfw = smtl_var_frag(vk, var, &tfsz, &ret->tile_fetch);

	if (sweet_vk_ca_pipeline3(vk, vfmt, ret->blend, ret->src_factor, ret->dst_factor, ret->src_alpha, ret->dst_alpha,
	    0, var->vw, var->vsz, tfw, tfsz, ret->attr, ret->attr_count, ret->vb, ret->vb_count,
	    4 /* TRIANGLE_STRIP: CA's quads */, &p, &l, &rp) != 0) {
		smtl_log("M7: pipeline %s %016llx + %s %016llx failed", var->vname, (unsigned long long)var->vhash,
		    var->fname, (unsigned long long)var->fhash);
		[ret release];
		return nil;
	}
	[ret setVk:p layout:l pass:rp];
	ret->base_topology = 4;
	smtl_log("M7: pipeline %s %016llx + %s %016llx -> VkPipeline %p (%u attributes, %u fields, blend %d %d/%d)",
	    var->vname, (unsigned long long)var->vhash, var->fname, (unsigned long long)var->fhash, p, ret->attr_count,
	    var->field_count, ret->blend, ret->src_factor, ret->dst_factor);
	return ret;
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:
    (MTLRenderPipelineDescriptor *)descriptor error:(NSError **)err
{
	struct sweet_vk *vk = sweet_device_vk(self);
	id<MTLFunction> vertex;
	id<MTLFunction> fragment;

	(void)err;
	if (vk == NULL || descriptor == nil) {
		return nil;
	}
	vertex = [descriptor vertexFunction];
	fragment = [descriptor fragmentFunction];
	if (vertex == nil || fragment == nil) {
		smtl_log("newRenderPipelineState: missing vertex/fragment function");
		return nil;
	}
	{
		MTLRenderPipelineColorAttachmentDescriptor *att = descriptor.colorAttachments[0];
		const struct ca_spv_entry *ve = ca_spv_find([vertex name], 0);
		const struct ca_spv_entry *fe = ca_spv_find([fragment name], 1);
		int vfmt = ca_vk_format([att pixelFormat]);

		smtl_log("newRenderPipelineState: %s + %s (format %lu blend %d src %lu dst %lu op %lu)",
		    [[vertex name] UTF8String], [[fragment name] UTF8String], (unsigned long)[att pixelFormat],
		    (int)[att isBlendingEnabled], (unsigned long)[att sourceRGBBlendFactor],
		    (unsigned long)[att destinationRGBBlendFactor], (unsigned long)[att rgbBlendOperation]);
		smtl_log("M5: lookup v=%d f=%d count=%u vfmt=%d", ve != NULL, fe != NULL, ca_spv_count, vfmt);
		{
			SweetMTLFunction *vf = (SweetMTLFunction *)vertex, *ff = (SweetMTLFunction *)fragment;
			const struct ca_var_entry *var = NULL;

			if ([vf isKindOfClass:[SweetMTLFunction class]] && [ff isKindOfClass:[SweetMTLFunction class]] &&
			    1) {	/* a function without constants has hash 0 (gen-ca-variants.py PLAIN_PAIRS) */
				for (unsigned i = 0; i < ca_var_count; i++) {
					if (ca_var[i].vname != NULL && ca_var[i].vhash == vf->fc_hash &&
					    ca_var[i].fhash == ff->fc_hash && strcmp(ca_var[i].vname, [[vertex name] UTF8String]) == 0 &&
					    strcmp(ca_var[i].fname, [[fragment name] UTF8String]) == 0) {
						var = &ca_var[i];
						break;
					}
				}
				if (var == NULL) {
					smtl_log("M7: no variant for %s %016llx + %s %016llx", [[vertex name] UTF8String],
					    (unsigned long long)vf->fc_hash, [[fragment name] UTF8String],
					    (unsigned long long)ff->fc_hash);
					smtl_fc_relog([vertex name], vf->fc_hash);
					smtl_fc_relog([fragment name], ff->fc_hash);
				}
			}
			if (var != NULL && vfmt != 0) {
				id r = [self newVarPipeline:descriptor var:var format:vfmt];

				if (r != nil) {
					return r;
				}
			}
		}
		if (ve != NULL && fe != NULL && vfmt != 0) {	/* M5: CA's own pipeline */
			VkPipeline p = VK_NULL_HANDLE;
			VkPipelineLayout l = VK_NULL_HANDLE;
			VkRenderPass rp = VK_NULL_HANDLE;
			SweetMTLRenderPipeline *ret = [[SweetMTLRenderPipeline alloc] initWithDevice:self
			    vertex:[vertex name] fragment:[fragment name]];
			MTLVertexDescriptor *vd = descriptor.vertexDescriptor;
			unsigned max_buffer = 0;

			/* the descriptor's vertex layout becomes the pipeline's input state */
			if (vd != nil) {
				for (NSUInteger i = 0; i < 31 && ret->attr_count < 16; i++) {
					NSInteger fmt = (NSInteger)[vd.attributes[i] format];
					int vfmt_attr = fmt != 0 ? smtl_vertex_vk_format((NSUInteger)fmt) : 0;

					if (vfmt_attr == 0) {
						continue;
					}
					ret->attr[ret->attr_count].location = (int)i;
					ret->attr[ret->attr_count].vk_format = vfmt_attr;
					ret->attr[ret->attr_count].offset = (uint32_t)[vd.attributes[i] offset];
					ret->attr[ret->attr_count].buffer = (uint32_t)[vd.attributes[i] bufferIndex];
					if (ret->attr[ret->attr_count].buffer + 1 > max_buffer) {
						max_buffer = ret->attr[ret->attr_count].buffer + 1;
					}
					ret->attr_count++;
				}
				for (unsigned b = 0; b < max_buffer && b < 8; b++) {
					ret->vb[b].stride = (uint32_t)[vd.layouts[b] stride];
					ret->vb[b].per_instance =
					    [vd.layouts[b] stepFunction] == MTLVertexStepFunctionPerInstance;
				}
				ret->vb_count = max_buffer > 8 ? 8 : max_buffer;
			}
			ret->vk_format = vfmt;
			ret->blend = (int)[att isBlendingEnabled];
			ret->src_factor = ca_vk_blend([att sourceRGBBlendFactor]);
			ret->dst_factor = ca_vk_blend([att destinationRGBBlendFactor]);
			if (sweet_vk_ca_pipeline2(vk, vfmt, ret->blend, ret->src_factor, ret->dst_factor,
			    ve->words, ve->size, fe->words, fe->size, ret->attr, ret->attr_count,
			    ret->vb, ret->vb_count, 4 /* TRIANGLE_STRIP: CA's quads */, &p, &l, &rp) == 0) {
				[ret setVk:p layout:l pass:rp];
				ret->base_topology = 4;
				smtl_log("M5: pipeline %s + %s -> VkPipeline %p (vk format %d, %u vertex attributes, "
				    "%u vertex buffers)", [[vertex name] UTF8String], [[fragment name] UTF8String], p,
				    vfmt, ret->attr_count, ret->vb_count);
			} else {
				smtl_log("M5: pipeline %s + %s failed", [[vertex name] UTF8String], [[fragment name] UTF8String]);
			}
			return ret;
		}
	}
	return [[SweetMTLRenderPipeline alloc] initWithDevice:self vertex:[vertex name]
	    fragment:[fragment name]];
}

static id
smtl_library_from_file(id dev, struct sweet_vk *vk, NSString *p)
{
	NSData *data = smtl_map_file(p);
	id lib = [[SweetMTLLibrary alloc] initWithDevice:dev vk:vk path:p data:data];

	[data release];
	return lib;
}

- (id<MTLLibrary>)newLibraryWithFile:(NSString *)path error:(NSError **)err
{
	struct sweet_vk *vk = sweet_device_vk(self);

	(void)err;
	if (vk == NULL) {
		return nil;
	}
	smtl_log("newLibraryWithFile: %s (M5: functions from the file's own MTLB table)",
	    path != nil ? [path UTF8String] : "(nil)");
	return smtl_library_from_file(self, vk, path);
}

/* M5: an app's own library ([NSBundle mainBundle] default.metallib). SpringBoard calls this for its
 * bundle; nil made every one of its pipeline descriptors miss its functions. */
- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)err
{
	struct sweet_vk *vk = sweet_device_vk(self);
	NSString *p = nil;

	(void)err;
	if (vk == NULL) {
		return nil;
	}
	if (bundle != nil) {
		p = [bundle pathForResource:@"default" ofType:@"metallib"];
	}
	if (p == nil) {
		smtl_log("newDefaultLibraryWithBundle: %s has no default.metallib",
		    bundle != nil ? [[bundle bundlePath] UTF8String] : "(nil)");
		return [[SweetMTLLibrary alloc] initWithDevice:self vk:vk];
	}
	smtl_log("newDefaultLibraryWithBundle: %s", [p UTF8String]);
	return smtl_library_from_file(self, vk, p);
}

- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)err
{
	struct sweet_vk *vk = sweet_device_vk(self);
	NSString *p = url != nil ? [url path] : nil;

	(void)err;
	if (vk == NULL) {
		return nil;
	}
	smtl_log("newLibraryWithURL: %s (M5 probe: functions are logged, no SPIR-V yet)",
	    p != nil ? [p UTF8String] : "(nil)");
	return smtl_library_from_file(self, vk, p);
}

- (id<MTLLibrary>)newLibraryWithData:(NSData *)data error:(NSError **)err
{
	struct sweet_vk *vk = sweet_device_vk(self);

	(void)err;
	if (vk == NULL) {
		return nil;
	}
	smtl_log("newLibraryWithData: %lu bytes (M5: functions from the data's own MTLB table)",
	    (unsigned long)[data length]);
	return [[SweetMTLLibrary alloc] initWithDevice:self vk:vk path:nil data:data];
}

- (id<MTLLibrary>)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options
    error:(NSError **)err
{
	struct sweet_vk *vk = sweet_device_vk(self);

	(void)source;
	(void)options;
	(void)err;
	if (vk == NULL) {
		return nil;
	}
	smtl_log("newLibraryWithSource: M3 has no MSL compiler; using the embedded SPIR-V");
	return [[SweetMTLLibrary alloc] initWithDevice:self vk:vk];
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function
    error:(NSError **)err
{
	struct sweet_vk *vk = sweet_device_vk(self);
	SweetMTLComputePipeline *pipeline;

	(void)err;
	if (vk == NULL || function == nil) {
		return nil;
	}
	pipeline = [[SweetMTLComputePipeline alloc] initWithDevice:self vk:vk];
	if (pipeline == nil) {
		return nil;
	}
	if (sweet_vk_compute_create(vk, sweet_m3_spv, sweet_m3_spv_size,
	    &pipeline->compute) != 0) {
		smtl_log("newComputePipelineState: Vulkan pipeline create failed");
		[pipeline release];
		return nil;
	}
	pipeline->created = 1;
	smtl_log("newComputePipelineState: M3 pipeline (%s) ready",
	    [[function name] UTF8String]);
	return pipeline;
}

/* CA builds pipelines by descriptor with reflection (M5 trace); the compute side gets the M3 pipeline like the
 * function variant, so CA has a state object to hold on to. */
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:
    (MTLComputePipelineDescriptor *)descriptor options:(MTLPipelineOption)options
    reflection:(MTLAutoreleasedComputePipelineReflection *)reflection error:(NSError **)err
{
	(void)options;
	if (reflection != NULL) {
		*reflection = nil;
	}
	if (descriptor == nil) {
		return nil;
	}
	return [self newComputePipelineStateWithFunction:[descriptor computeFunction] error:err];
}

- (void)initLimits
{
	smtl_log("initLimits (registration hook, nothing to set in M0)");
}

- (void)initFeatureQueries
{
	smtl_log("initFeatureQueries (registration hook, no families claimed)");
}

- (id)_deviceWrapper
{
	return self;
}

@end

static id
sweet_alloc(Class cls, SEL sel, NSZone *zone)
{
	(void)sel;
	(void)zone;
	return class_createInstance(cls, 0);
}

static void
sweet_class_initialize(Class cls, SEL sel)
{
	(void)cls;
	(void)sel;
}

static void
sweet_copy_methods(Class from, Class to)
{
	unsigned count = 0;
	Method *methods = class_copyMethodList(from, &count);

	for (unsigned i = 0; i < count; i++) {
		class_replaceMethod(to, method_getName(methods[i]),
		    method_getImplementation(methods[i]), method_getTypeEncoding(methods[i]));
	}
	free(methods);
}

/* Point every unimplemented protocol method at the forwarding path, so its exact ABI is used. */
static void
sweet_reject_protocol(Class cls, Protocol *protocol)
{
	if (protocol == NULL) {
		return;
	}
	for (int required = 0; required < 2; required++) {
		unsigned count = 0;
		struct objc_method_description *methods =
		    protocol_copyMethodDescriptionList(protocol, required, YES, &count);

		for (unsigned i = 0; i < count; i++) {
			if (class_getInstanceMethod(cls, methods[i].name) == NULL) {
				class_addMethod(cls, methods[i].name, (IMP)_objc_msgForward,
				    methods[i].types);
			}
		}
		free(methods);
	}
	{
		unsigned count = 0;
		Protocol *__unsafe_unretained *parents = protocol_copyProtocolList(protocol, &count);

		for (unsigned i = 0; i < count; i++) {
			sweet_reject_protocol(cls, parents[i]);
		}
		free(parents);
	}
}

static void
sweet_forward_inherited(Class cls, Class base)
{
	for (Class walk = base; walk != Nil && walk != [NSObject class];
	    walk = class_getSuperclass(walk)) {
		unsigned count = 0;
		Method *methods = class_copyMethodList(walk, &count);

		for (unsigned i = 0; i < count; i++) {
			const char *name = sel_getName(method_getName(methods[i]));

			if (strncmp(name, ".cxx_", 5) != 0) {
				class_addMethod(cls, method_getName(methods[i]),
				    (IMP)_objc_msgForward, method_getTypeEncoding(methods[i]));
			}
		}
		free(methods);
	}
}

static Class
sweet_make_device_class(void)
{
	static const char *protocols[] = { "MTLDevice", "MTLDeviceSPI" };
	Class base = objc_getClass("_MTLDevice");
	Class cls;
	size_t size;

	if (base == Nil) {
		smtl_log("_MTLDevice not found; Metal is not loaded, no device class registered");
		return Nil;
	}
	size = class_getInstanceSize(base);
	if (size != SMTL_MTLDEVICE_SIZE) {
		smtl_log("_MTLDevice instance size %zu != %d (iOS 16.7); refusing to subclass",
		    size, SMTL_MTLDEVICE_SIZE);
		return Nil;
	}
	cls = objc_allocateClassPair(base, SMTL_DEVICE_CLASS, 0);
	if (cls == Nil) {
		smtl_log("objc_allocateClassPair(%s) failed", SMTL_DEVICE_CLASS);
		return Nil;
	}

	sweet_forward_inherited(cls, base);
	sweet_copy_methods([NSObject class], cls);
	sweet_copy_methods([SweetForward class], cls);
	sweet_copy_methods([SweetDeviceMethods class], cls);

	for (unsigned i = 0; i < sizeof(protocols) / sizeof(protocols[0]); i++) {
		Protocol *protocol = objc_getProtocol(protocols[i]);

		if (protocol == NULL) {
			smtl_log("protocol %s not found", protocols[i]);
			continue;
		}
		sweet_reject_protocol(cls, protocol);
		class_addProtocol(cls, protocol);
	}

	class_replaceMethod(object_getClass(cls), @selector(allocWithZone:),
	    (IMP)sweet_alloc, "@@:^v");
	class_replaceMethod(object_getClass(cls), @selector(initialize),
	    (IMP)sweet_class_initialize, "v@:");
	objc_registerClassPair(cls);
	smtl_log("registered %s on _MTLDevice (instance size %zu)", SMTL_DEVICE_CLASS, size);
	return cls;
}

/*
 * CA_PRINT_BACKDROPS / CA_PRINT_OFFSCREENS print to stdout/stderr, which launchd sends nowhere: when either is in
 * the environment (sweetenv), the process's stdout and stderr go into a pipe whose lines are logged, each distinct
 * line once; at most 400 lines that name no backdrop/filter/blur/offscreen (the USB log dies under floods). SweetMetal's own lines are skipped (they also go to
 * stderr and would loop).
 */
static void *
smtl_stdio_reader(void *arg)
{
	FILE *in = fdopen((int)(intptr_t)arg, "r");
	char line[400];
	unsigned n = 0;

	while (in != NULL && fgets(line, sizeof(line), in) != NULL) {
		line[strcspn(line, "\n")] = 0;
		int keep = strcasestr(line, "backdrop") != NULL || strcasestr(line, "filter") != NULL ||
		    strcasestr(line, "blur") != NULL || strcasestr(line, "offscreen") != NULL;

		if (strncmp(line, SMTL_TAG, strlen(SMTL_TAG)) == 0 || line[0] == 0 || (!keep && n >= 400)) {
			continue;
		}
		n += !keep;
		smtl_log("ONCE stdio: %s", line);
	}
	return NULL;
}

static void
smtl_capture_stdio(void)
{
	int fd[2];
	pthread_t t;

	if (getenv("CA_PRINT_BACKDROPS") == NULL && getenv("CA_PRINT_OFFSCREENS") == NULL &&
	    getenv("CA_PRINT_TREE") == NULL) {
		return;
	}
	if (pipe(fd) != 0) {
		return;
	}
	setvbuf(stdout, NULL, _IOLBF, 0);
	setvbuf(stderr, NULL, _IOLBF, 0);
	dup2(fd[1], 1);
	dup2(fd[1], 2);
	close(fd[1]);
	if (pthread_create(&t, NULL, smtl_stdio_reader, (void *)(intptr_t)fd[0]) == 0) {
		pthread_detach(t);
	}
	smtl_log("stdout/stderr captured for CA_PRINT_*");
}

/*
 * CA vtable probe (SMTL_CA_VTHOOK=1, backboardd only): logs which virtual methods of QuartzCore's
 * CA::OGL::MetalContext the CA renderer calls, so a run shows whether the blur path (capture_backdrop ->
 * create_surface, GaussianBlurFilter::render -> blur_surface) is reached and what MetalContext::get answers.
 * It patches only the vtable (data, made a private copy with VM_PROT_COPY), never code. The addresses are from
 * the iOS 16.6 (20H392) shared cache's symbol table (~/pixelios-artifacts/dsc-20H392, __ZTVN2CA3OGL12MetalContextE
 * at 0x1d5b2ffd8, 129 slots up to 0x400; slot 0xa0 MetalContext::get 0x1882f1394, 0x248 create_surface 0x18830cb4c,
 * 0x310 blur_surface 0x18834d3b8); the probe checks slot 0xa0 and gives up on any other cache.
 */
#define SMTL_VT_ADDR 0x1d5b2ffe8ull		/* vtable symbol + 0x10 (offset-to-top, typeinfo) */
#define SMTL_VT_SLOTS 129
#define SMTL_VT_GET_ADDR 0x1882f1394ull
static uintptr_t smtl_vt_orig[SMTL_VT_SLOTS];
static _Atomic unsigned smtl_vt_count[SMTL_VT_SLOTS];
extern char smtl_vt_thunks[];

__asm__(
    ".text\n"
    ".p2align 2\n"
    "_smtl_vt_common:\n"
    "	sub sp, sp, #0xe0\n"
    "	stp x0, x1, [sp, #0x00]\n"
    "	stp x2, x3, [sp, #0x10]\n"
    "	stp x4, x5, [sp, #0x20]\n"
    "	stp x6, x7, [sp, #0x30]\n"
    "	stp x8, x30, [sp, #0x40]\n"
    "	stp q0, q1, [sp, #0x60]\n"
    "	stp q2, q3, [sp, #0x80]\n"
    "	stp q4, q5, [sp, #0xa0]\n"
    "	stp q6, q7, [sp, #0xc0]\n"
    "	mov x0, x16\n"
    "	bl _smtl_vt_note\n"
    "	mov x16, x0\n"
    "	ldp q6, q7, [sp, #0xc0]\n"
    "	ldp q4, q5, [sp, #0xa0]\n"
    "	ldp q2, q3, [sp, #0x80]\n"
    "	ldp q0, q1, [sp, #0x60]\n"
    "	ldp x8, x30, [sp, #0x40]\n"
    "	ldp x6, x7, [sp, #0x30]\n"
    "	ldp x4, x5, [sp, #0x20]\n"
    "	ldp x2, x3, [sp, #0x10]\n"
    "	ldp x0, x1, [sp, #0x00]\n"
    "	add sp, sp, #0xe0\n"
    "	br x16\n"
    ".p2align 3\n"
    ".globl _smtl_vt_thunks\n"
    "_smtl_vt_thunks:\n"
    ".set smtl_i, 0\n"
    ".rept 129\n"
    "	mov x16, #smtl_i\n"
    "	b _smtl_vt_common\n"
    ".set smtl_i, smtl_i + 1\n"
    ".endr\n");

__attribute__((used)) uintptr_t
smtl_vt_note(unsigned slot)
{
	unsigned n = atomic_fetch_add(&smtl_vt_count[slot], 1) + 1;

	if (n == 1 || n == 10 || n == 100 || n == 1000 || n == 10000 || n == 100000) {
		smtl_log("vt slot 0x%x call %u", slot * 8, n);
	}
	return smtl_vt_orig[slot];
}

static unsigned long
smtl_vt_get(void *ctx, unsigned prop)
{
	static _Atomic unsigned char seen[256][4];
	static _Atomic unsigned other;
	unsigned long r = ((unsigned long (*)(void *, unsigned))smtl_vt_orig[0xa0 / 8])(ctx, prop);
	unsigned v = (unsigned)(r & 0xff);

	if (prop < 256 && v < 4) {
		if (atomic_exchange(&seen[prop][v], 1) == 0) {
			smtl_log("vt get(0x%x) = %lu (0x%lx)", prop, (unsigned long)v, r);
		}
	} else if (atomic_fetch_add(&other, 1) < 64) {
		smtl_log("vt get(0x%x) = 0x%lx", prop, r);
	}
	return r;
}

static void *
smtl_vt_create_surface(void *ctx, int type, const int32_t *b, unsigned flags)
{
	static _Atomic unsigned n;
	void *r = ((void *(*)(void *, int, const int32_t *, unsigned))smtl_vt_orig[0x248 / 8])(ctx, type, b, flags);

	if (atomic_fetch_add(&n, 1) < 200) {
		smtl_log("vt create_surface type %d [%d %d %d %d] flags 0x%x -> %p", type, b[0], b[1], b[2], b[3], flags, r);
	}
	return r;
}

static void
smtl_vt_blur_surface(void *ctx, float r, void *surf, float f2, const float *params, float *out)
{
	static _Atomic unsigned n;

	if (atomic_fetch_add(&n, 1) < 200) {
		smtl_log("vt blur_surface r %.2f f2 %.2f surf %p params %.2f %.2f mode %d", r, f2, surf,
		    params[0], params[1], ((const int *)params)[10]);
	}
	((void (*)(void *, float, void *, float, const float *, float *))smtl_vt_orig[0x310 / 8])(ctx, r, surf, f2,
	    params, out);
}

static void
smtl_ca_vthook(void)
{
	uintptr_t slide = 0;
	int found = 0;

	if (getenv("SMTL_CA_VTHOOK") == NULL || strcmp(getprogname(), "backboardd") != 0) {
		return;
	}
	for (uint32_t i = 0; i < _dyld_image_count(); i++) {
		const char *name = _dyld_get_image_name(i);

		if (name != NULL && strstr(name, "/QuartzCore.framework/QuartzCore") != NULL) {
			slide = (uintptr_t)_dyld_get_image_vmaddr_slide(i);
			found = 1;
			break;
		}
	}
	if (!found) {
		smtl_log("vthook: QuartzCore not loaded");
		return;
	}
	uintptr_t *vt = (uintptr_t *)(SMTL_VT_ADDR + slide);

	if (vt[0xa0 / 8] != SMTL_VT_GET_ADDR + slide) {
		smtl_log("vthook: slot 0xa0 is 0x%lx, not MetalContext::get 0x%llx (other cache?), off",
		    (unsigned long)vt[0xa0 / 8], SMTL_VT_GET_ADDR + slide);
		return;
	}
	memcpy(smtl_vt_orig, vt, sizeof(smtl_vt_orig));
	vm_address_t page = (vm_address_t)vt & ~(vm_address_t)vm_page_mask;
	vm_size_t len = ((vm_address_t)(vt + SMTL_VT_SLOTS) - page + vm_page_mask) & ~(vm_size_t)vm_page_mask;
	kern_return_t kr = vm_protect(mach_task_self(), page, len, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);

	if (kr != KERN_SUCCESS) {
		smtl_log("vthook: vm_protect %d, off", kr);
		return;
	}
	for (unsigned s = 0; s < SMTL_VT_SLOTS; s++) {
		if (smtl_vt_orig[s] != 0) {
			vt[s] = (uintptr_t)(smtl_vt_thunks + 8 * s);
		}
	}
	vt[0xa0 / 8] = (uintptr_t)smtl_vt_get;
	vt[0x248 / 8] = (uintptr_t)smtl_vt_create_surface;
	vt[0x310 / 8] = (uintptr_t)smtl_vt_blur_surface;
	vm_protect(mach_task_self(), page, len, FALSE, VM_PROT_READ);
	smtl_log("vthook: MetalContext vtable hooked (slide 0x%lx)", (unsigned long)slide);
}

/*
 * Uncaught Objective-C exceptions: AegirPoster aborts right after its Metal device is up (run
 * cycle-20261219T103811Z: 77 launches, each sig 6 from _objc_terminate in an FBSSerialQueue block), and the
 * reason only reaches the crash annotations, which nobody reads here. Name, reason and the first frames as
 * image+offset are logged before the previous handler (CoreFoundation's) runs.
 */
static objc_uncaught_exception_handler smtl_prev_uncaught;

static void
smtl_uncaught(id e)
{
	char line[900];
	int o;
	NSArray *pcs = nil;

	@try {
		o = snprintf(line, sizeof(line), "uncaught exception %s: %.300s; from:",
		    [[[e name] description] UTF8String] ?: "?", [[[e reason] description] UTF8String] ?: "(no reason)");
		pcs = [e callStackReturnAddresses];
		for (NSUInteger i = 1; i < [pcs count] && i < 16 && o > 0 && o < (int)sizeof(line) - 80; i++) {
			void *pc = (void *)(uintptr_t)[[pcs objectAtIndex:i] unsignedLongLongValue];
			Dl_info di;

			if (dladdr(pc, &di) != 0 && di.dli_fname != NULL) {
				const char *nm = strrchr(di.dli_fname, '/') != NULL ? strrchr(di.dli_fname, '/') + 1 : di.dli_fname;

				o += snprintf(line + o, sizeof(line) - o, " %s+0x%lx", nm,
				    (unsigned long)((uintptr_t)pc - (uintptr_t)di.dli_fbase));
			} else {
				o += snprintf(line + o, sizeof(line) - o, " %p", pc);
			}
		}
		smtl_log("%s", line);
	} @catch (id inner) {
		smtl_log("uncaught exception (could not describe it)");
	}
	if (smtl_prev_uncaught != NULL) {
		smtl_prev_uncaught(e);
	}
}

__attribute__((constructor)) static void
sweet_metal_register(void)
{
	Class dev = sweet_make_device_class();

	smtl_capture_stdio();
	smtl_prev_uncaught = objc_setUncaughtExceptionHandler(smtl_uncaught);
	smtl_ca_vthook();

	if (smtl_trace_wanted()) {
		static const char *names[] = { "SweetMTLBuffer", "SweetMTLQueue", "SweetMTLCommandBuffer", "SweetMTLBlitEncoder",
			"SweetMTLFunction", "SweetMTLLibrary", "SweetMTLComputePipeline", "SweetMTLComputeEncoder",
			"SweetMTLSamplerState", "SweetMTLHeap", "SweetMTLTexture", "SweetMTLRenderPipeline",
			"SweetMTLRenderEncoder", "SweetMTLPipelineLibrary", NULL };

		smtl_trace_class(dev);
		for (unsigned i = 0; names[i] != NULL; i++) {
			smtl_trace_class(objc_getClass(names[i]));
		}
		smtl_trace_on = 1;
		smtl_log("call trace on (sweetmetal-trace)");
	}
}
