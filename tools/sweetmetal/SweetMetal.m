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
 * Patent) and UniXNU NativeMetal (MIT), this file is a small independent implementation.
 *
 * SAFETY: only processes named in /usr/local/etc/sweetmetal-clients may get a device
 * (default: "sweetmetaltest"). Everyone else, in particular backboardd, gets nil and
 * keeps using the working GLES path; a registered device that cannot draw aborts the
 * window server, which is why stage M0 must not reach it.
 */
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <IOKit/IOReturn.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <ctype.h>
#include <dlfcn.h>

#include "sweetmetal_log.h"
#include "vk/sweet_vk.h"
#include "sweet_m3_spv.h"
#include "sweet_m4_spv.h"
#include "ca_function_names.h"	/* M5 probe: CA's QuartzCore function names, empty unless CA_METALLIB was set */
#include "ca_spv.h"		/* M5: CA's translated pipelines, empty unless CA_METALLIB/METAL2VULKAN were set */

#define SMTL_DEVICE_CLASS "SweetMTLDevice"

/*
 * M5: bytes per pixel of the MTLPixelFormats CoreAnimation allocates on our device (run
 * cycle-20261207T014628Z asked for 23 R16Uint, 25 R16Float, 43 BGR5A1Unorm, 55 R32Float, 80 BGRA8Unorm
 * and 105 RG32Float). The textures are CPU memory, so only the row layout matters; 0 = not supported.
 */
static unsigned
smtl_format_bpp(NSUInteger fmt)
{
	if (fmt >= 10 && fmt <= 14) {
		return 1;			/* R8 */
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
	return 0;
}
/* M5: function names of an MTLB container (defined next to the CA pipeline helpers, used by SweetMTLLibrary). */
static NSArray<NSString *> *smtl_metallib_names(NSData *data);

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
@interface SweetForward : NSObject
@end

@implementation SweetForward

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel
{
	Method method = class_getInstanceMethod(object_getClass(self), sel);

	if (method != NULL) {
		return [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
	}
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

- (void)forwardInvocation:(NSInvocation *)invocation
{
	NSUInteger size = invocation.methodSignature.methodReturnLength;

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
	struct sweet_vk *vk;
	id dev;
	NSString *label;
	VkBuffer buf;
	VkDeviceMemory mem;
	void *map;
	NSUInteger length;
	NSUInteger options;
}
- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v length:(NSUInteger)len
    options:(NSUInteger)opts bytes:(const void *)bytes;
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

@class SweetMTLBlitEncoder;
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
}
- (id)initWithDevice:(id)d width:(NSUInteger)width height:(NSUInteger)height
    format:(NSUInteger)format;
- (id)initWithDevice:(id)d width:(NSUInteger)width height:(NSUInteger)height
    format:(NSUInteger)format base:(void *)base bytesPerRow:(NSUInteger)bytes_per_row;
- (unsigned)bytesPerPixel;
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
}
- (id)initWithDevice:(id)d vertex:(NSString *)v fragment:(NSString *)f;
- (void)setVk:(VkPipeline)p layout:(VkPipelineLayout)l pass:(VkRenderPass)rp;
@end

@interface SweetMTLFunction : SweetForward <MTLFunction> {
@public
	struct sweet_vk *vk;
	id dev;
	NSString *name;
	NSString *label;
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
	id fragment_textures[8];
	unsigned fragment_texture_count;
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
	smtl_log("MTLBuffer: %lu bytes, VkBuffer %p mapped %p", (unsigned long)len,
	    (void *)buf, map);
	return self;
}

- (void)dealloc
{
	if (vk != NULL) {
		sweet_vk_buffer_destroy(vk, buf, mem);
	}
	[label release];
	[dev release];
	[super dealloc];
}

- (NSUInteger)length { return length; }
- (void *)contents { return map; }
- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }
- (MTLStorageMode)storageMode { return MTLStorageModeShared; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeUntracked; }
- (MTLResourceOptions)resourceOptions { return MTLResourceStorageModeShared; }
- (void)didModifyRange:(NSRange)range { (void)range; }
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
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences
{
	return [self commandBuffer];
}

@end

@implementation SweetMTLCommandBuffer

- (id)initWithDevice:(id)d vk:(struct sweet_vk *)v
{
	self = [super init];
	if (self != nil) {
		dev = [d retain];
		vk = v;
		handlers = [[NSMutableArray alloc] init];
	}
	return self;
}

- (void)dealloc
{
	[handlers release];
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
	return committed ? MTLCommandBufferStatusCommitted : MTLCommandBufferStatusNotEnqueued;
}
- (NSError *)error { return error; }

- (id<MTLBlitCommandEncoder>)blitCommandEncoder
{
	if (committed) {
		return nil;
	}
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
	att = descriptor.colorAttachments[0];
	[render_texture release];
	render_texture = [att.texture retain];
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

- (void)commit
{
	if (committed) {
		return;
	}
	committed = 1;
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
	if (has_render && render_pipeline != nil && render_texture != nil &&
	    [render_pipeline isKindOfClass:[SweetMTLRenderPipeline class]] &&
	    ((SweetMTLRenderPipeline *)render_pipeline)->vk_pipeline != VK_NULL_HANDLE) {
		/* M5: CA's own render pass. The M4 bisect/draw below is the gate's; CA's draws are recorded by the
		 * render encoder and executed here once the texture/BDA path exists. */
		static int logged;

		if (!logged++) {
			smtl_log("M5: CA command buffer committed (render pass recorded, GPU path next)");
		}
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
	completed = 1;
	smtl_log("MTLCommandBuffer: commit %s", error == nil ? "Completed" : "Failed");
	for (id handler in handlers) {
		void (^block)(id<MTLCommandBuffer>) = handler;
		block(self);
	}
	[handlers removeAllObjects];
}

- (void)waitUntilCompleted
{
	if (!committed) {
		[self commit];
	}
	completed = 1;
}

- (void)addCompletedHandler:(MTLCommandBufferHandler)block
{
	if (block == nil) {
		return;
	}
	[handlers addObject:[block copy]];
	if (completed) {
		block(self);
		[handlers removeAllObjects];
	}
}

@end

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
	for (NSUInteger row = 0; row < rows; row++) {
		memcpy(dst->pixels + (destination_origin.y + row) * dst->bpr + destination_origin.x * dst->bpp,
		    src->pixels + (source_origin.y + row) * src->bpr + source_origin.x * src->bpp, bytes);
	}
	smtl_log("MTLBlitEncoder: texture copy %lux%lu (format %lu -> %lu)", (unsigned long)source_size.width,
	    (unsigned long)source_size.height, (unsigned long)src->pixel_format, (unsigned long)dst->pixel_format);
}

- (void)generateMipmapsForTexture:(id<MTLTexture>)texture
{
	static int once;

	if (!once++) {
		smtl_log("MTLBlitEncoder: generateMipmapsForTexture no-op (our textures are single-level)");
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
	return [self newFunctionWithName:[descriptor name]];
}

- (id<MTLFunction>)newFunctionWithName:(NSString *)n constantValues:(id)values
    error:(NSError **)err
{
	(void)values;
	(void)err;
	return [self newFunctionWithName:n];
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
	if (bpp == 0) {
		smtl_log("MTLTexture: format %lu has no known pixel size", (unsigned long)format);
		[self release];
		return nil;
	}
	bpr = w * bpp;
	owns_pixels = 1;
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
	bpr = bytes_per_row ? bytes_per_row : width * bpp;
	owns_pixels = 0;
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
	if (owns_pixels) {
		free(pixels);
	}
	[label release];
	[dev release];
	[super dealloc];
}
- (NSUInteger)width { return w; }
- (NSUInteger)height { return h; }
- (NSUInteger)depth { return 1; }
- (NSUInteger)mipmapLevelCount { return 1; }
- (NSUInteger)sampleCount { return 1; }
- (NSUInteger)pixelFormat { return pixel_format; }
- (unsigned)bytesPerPixel { return bpp; }
- (NSUInteger)usage { return usage; }
- (id<MTLDevice>)device { return dev; }
- (NSString *)label { return label; }
- (void)setLabel:(NSString *)s { NSString *n = [s copy]; [label release]; label = n; }

- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)bytes_per_row
    fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
{
	(void)level;
	if (bytes == NULL || region.origin.x + region.size.width > w ||
	    region.origin.y + region.size.height > h) {
		return;
	}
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

- (void)dealloc
{
	struct sweet_vk *vk = sweet_device_vk(dev);

	if (vk != NULL) {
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
		[fragment_textures[i] release];
	}
	[pipeline release];
	[command release];
	[super dealloc];
}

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

- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
	if (index >= 8) {
		return;
	}
	[fragment_textures[index] release];
	fragment_textures[index] = [texture retain];
	if (index + 1 > fragment_texture_count) {
		fragment_texture_count = (unsigned)index + 1;
	}
}

/* One line per draw: the M5 probe records CA's command stream; the GPU side follows once we know it. */
- (void)logDraw:(const char *)what type:(MTLPrimitiveType)type count:(NSUInteger)count
    indexCount:(NSUInteger)index_count
{
	SweetMTLRenderPipeline *p = (SweetMTLRenderPipeline *)pipeline;
	SweetMTLBuffer *vb = vertex_buffer_count > 0 ? (SweetMTLBuffer *)vertex_buffers[0] : nil;
	SweetMTLTexture *ft = fragment_texture_count > 0 ? (SweetMTLTexture *)fragment_textures[0] : nil;

	draws++;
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

- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start
    vertexCount:(NSUInteger)count
{
	command->has_render = 1;
	[self logDraw:"draw" type:type count:count indexCount:0];
}

- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start
    vertexCount:(NSUInteger)count instanceCount:(NSUInteger)instances
{
	command->has_render = 1;
	[self logDraw:"draw" type:type count:count indexCount:0];
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)index_count
    indexType:(MTLIndexType)index_type indexBuffer:(id<MTLBuffer>)index_buffer
    indexBufferOffset:(NSUInteger)index_buffer_offset
{
	command->has_render = 1;
	[self logDraw:"drawIndexed" type:type count:0 indexCount:index_count];
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)index_count
    indexType:(MTLIndexType)index_type indexBuffer:(id<MTLBuffer>)index_buffer
    indexBufferOffset:(NSUInteger)index_buffer_offset instanceCount:(NSUInteger)instances
{
	command->has_render = 1;
	[self logDraw:"drawIndexed" type:type count:0 indexCount:index_count];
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

/* MTLPixelFormat -> VkFormat of the color attachment CA builds its pipeline for. */
static int
ca_vk_format(NSUInteger fmt)
{
	switch (fmt) {
	case MTLPixelFormatBGRA8Unorm: return 44;	/* VK_FORMAT_B8G8R8A8_UNORM */
	case MTLPixelFormatBGRA8Unorm_sRGB: return 50;	/* VK_FORMAT_B8G8R8A8_SRGB */
	case MTLPixelFormatRGBA8Unorm: return 37;	/* VK_FORMAT_R8G8B8A8_UNORM */
	case MTLPixelFormatRGBA8Unorm_sRGB: return 43;	/* VK_FORMAT_R8G8B8A8_SRGB */
	case MTLPixelFormatRGBA16Float: return 97;	/* VK_FORMAT_R16G16B16A16_SFLOAT */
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

		if (owner == NULL ||
		    sweet_vk_open(&owner->vk, "/usr/local/lib/libvulkan_panfrost.dylib") != 0) {
			smtl_log("Vulkan device open failed; refusing the Metal device");
			[self release];
			return nil;
		}
		owner->vk_ok = 1;
		smtl_log("Vulkan device open (M2 transfer path)");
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

- (uint64_t)currentAllocatedSize
{
	return 0;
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
	int yes = (family >= 1001 && family <= 1003) ||		/* MTLGPUFamilyApple1..3 */
	    (family >= 3001 && family <= 3003);			/* MTLGPUFamilyCommon1..3 */

	smtl_log_capability("Family", family, yes);
	return yes;
}

- (BOOL)supportsFeatureSet:(NSUInteger)set
{
	/* MTLFeatureSet_iOS_GPUFamily{1,2,3}_vN: 0-10 except the GLES-3-only 4; iOS families 1-3 all editions */
	static const NSUInteger supported[] = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 13, 14 };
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
	return 0;
}

- (NSUInteger)maxFragmentSamplers
{
	return 0;
}

- (NSUInteger)maxTextureWidth2D
{
	return 0;
}

- (NSUInteger)maxTextureHeight2D
{
	return 0;
}

- (NSUInteger)maxColorAttachments
{
	return 0;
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
	return [[SweetMTLTexture alloc] initWithDevice:self width:width height:height
	    format:format];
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

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
    iosurface:(IOSurfaceRef)iosurface plane:(NSUInteger)plane
{
	struct sweet_vk *vk = sweet_device_vk(self);
	NSUInteger width, height, format, bpr, sfmt;
	void *base;

	if (vk == NULL || descriptor == nil || iosurface == NULL || plane != 0) {
		return nil;
	}
	width = [descriptor width];
	height = [descriptor height];
	format = [descriptor pixelFormat];
	sfmt = (NSUInteger)IOSurfaceGetPixelFormat(iosurface);
	if (format != MTLPixelFormatRGBA8Unorm && format != MTLPixelFormatBGRA8Unorm) {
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
	return [[SweetMTLTexture alloc] initWithDevice:self width:width height:height
	    format:format base:base bytesPerRow:bpr];
}

- (void)setGPUPriority:(NSUInteger)priority
{
	smtl_log("M5: setGPUPriority %lu (no-op)", (unsigned long)priority);
}

/* CA's binary pipeline archive (M5): we have no archives, and nil makes CA fall back to compiling. */
- (id)newPipelineLibraryWithFilePath:(NSString *)path error:(NSError **)err
{
	static int logged;

	(void)err;
	if (!logged++) {
		smtl_log("M5: newPipelineLibraryWithFilePath: %s -> nil (no archives; CA compiles instead)",
		    path != nil ? [path UTF8String] : "(nil)");
	}
	return nil;
}

- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor
{
	static int logged;

	if (!logged++) {
		smtl_log("M5: newDepthStencilStateWithDescriptor depth %d %lu/%lu stencil %d (stub, no depth attachment)",
		    (int)[descriptor isDepthWriteEnabled], (unsigned long)[descriptor depthCompareFunction],
		    (unsigned long)[descriptor depthCompareFunction], (int)(descriptor.frontFaceStencil != nil));
	}
	return [[SweetForward new] autorelease];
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
		if (ve != NULL && fe != NULL && vfmt != 0) {	/* M5: CA's own pipeline */
			VkPipeline p = VK_NULL_HANDLE;
			VkPipelineLayout l = VK_NULL_HANDLE;
			VkRenderPass rp = VK_NULL_HANDLE;
			SweetMTLRenderPipeline *ret = [[SweetMTLRenderPipeline alloc] initWithDevice:self
			    vertex:[vertex name] fragment:[fragment name]];

			if (sweet_vk_ca_pipeline(vk, vfmt, (int)[att isBlendingEnabled],
			    ca_vk_blend([att sourceRGBBlendFactor]), ca_vk_blend([att destinationRGBBlendFactor]),
			    ve->words, ve->size, fe->words, fe->size, &p, &l, &rp) == 0) {
				[ret setVk:p layout:l pass:rp];
				smtl_log("M5: pipeline %s + %s -> VkPipeline %p (vk format %d)",
				    [[vertex name] UTF8String], [[fragment name] UTF8String], p, vfmt);
			} else {
				smtl_log("M5: pipeline %s + %s failed", [[vertex name] UTF8String], [[fragment name] UTF8String]);
			}
			return ret;
		}
	}
	return [[SweetMTLRenderPipeline alloc] initWithDevice:self vertex:[vertex name]
	    fragment:[fragment name]];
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
	return [[SweetMTLLibrary alloc] initWithDevice:self vk:vk path:path
	    data:(path != nil ? [NSData dataWithContentsOfFile:path] : nil)];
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
	return [[SweetMTLLibrary alloc] initWithDevice:self vk:vk path:p
	    data:(p != nil ? [NSData dataWithContentsOfFile:p] : nil)];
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

__attribute__((constructor)) static void
sweet_metal_register(void)
{
	(void)sweet_make_device_class();
}
