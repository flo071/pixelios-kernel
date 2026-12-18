/*
 * sweetmetaltest: stage-M2 gate (docs/research/46).
 *
 * With the SweetMetal.bundle installed and an allow-listed client (this binary), Metal must return a
 * device whose buffers, command queue, command buffer and blit encoder work over Vulkan/PanVK:
 *   newBufferWithLength -> fillBuffer -> copyFromBuffer -> commit -> contents check.
 * The M1 discovery checks are kept in front of it; the M0 smoke path (no queue) is history.
 *
 * Run from the org.pixelios.sweetmetaltest launchd job (signed with ldid -S: the SWEET AMFI patch
 * panics on an unsigned job). Output: /dev/console, stderr and /private/var/dev/sweetmetal.log.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#import <IOKit/IOReturn.h>
#import <IOKit/IOKitLib.h>

/* the bundle's private hook (SweetMetal.m); declared here so the test binary needs no shim link */
@interface NSObject (SweetPanelSurface)
- (unsigned)sweetPanelSurfaceID;
- (unsigned long long)sweetMappingArenaUsed;
- (unsigned)sweetCaPipelineSelfTest;
- (unsigned)sweetCaDrawSelfTest;
@end
#import <objc/runtime.h>

#include <stdint.h>
#include <math.h>
#include <stdlib.h>

#include "sweetmetal_log.h"

/* ---- framebuffer present (AppleCLCD user client, patch 0046/0427): the CA swap path ---- */
#define FB_SWAP_REC 0x46c

static void
put32(uint8_t *rec, size_t off, uint32_t v)
{
	memcpy(rec + off, &v, 4);
}

static io_connect_t
fb_open(void)
{
	io_service_t svc = IOServiceGetMatchingService(0, IOServiceMatching("AppleCLCD"));
	io_connect_t conn = 0;

	if (svc == 0) {
		return 0;
	}
	if (IOServiceOpen(svc, mach_task_self(), 0, &conn) != KERN_SUCCESS) {
		conn = 0;
	}
	IOObjectRelease(svc);
	return conn;
}

/* SwapBegin + SwapEnd with one layer: our surface, src rect a -> dst rect b in the panel memory. */
static int
fb_present(io_connect_t conn, uint32_t surface_id, uint32_t sw, uint32_t sh, uint32_t pw, uint32_t ph)
{
	uint8_t rec[FB_SWAP_REC] = { 0 };
	uint64_t out[1] = { 0 };
	uint32_t n = 1;
	uint32_t swap_id;

	if (IOConnectCallMethod(conn, 4, NULL, 0, NULL, 0, out, &n, NULL, NULL) != KERN_SUCCESS) {
		return -1;
	}
	swap_id = (uint32_t)out[0];
	put32(rec, 0x50, swap_id);
	put32(rec, 0x54, surface_id);		/* layer 0 surface */
	put32(rec, 0x64 + 0, 0);		/* a: sx, sy, w, h */
	put32(rec, 0x64 + 4, 0);
	put32(rec, 0x64 + 8, sw);
	put32(rec, 0x64 + 12, sh);
	put32(rec, 0xc4 + 0, 0);		/* b: dx, dy, w, h */
	put32(rec, 0xc4 + 4, 0);
	put32(rec, 0xc4 + 8, pw);
	put32(rec, 0xc4 + 12, ph);
	put32(rec, 0x104, 1);			/* layer 0 enabled */
	return IOConnectCallMethod(conn, 5, NULL, 0, rec, sizeof(rec), NULL, NULL, NULL, NULL) == KERN_SUCCESS ? 0 : -1;
}

static int
all_bytes(const void *p, size_t n, uint8_t v)
{
	const uint8_t *b = (const uint8_t *)p;

	for (size_t i = 0; i < n; i++) {
		if (b[i] != v) {
			smtl_log("byte %zu is 0x%02x, expected 0x%02x", i, b[i], v);
			return 0;
		}
	}
	return 1;
}

int
main(void)
{
	@autoreleasepool {
		id<MTLDevice> device;
		id<MTLCommandQueue> queue;
		id<MTLBuffer> src;
		id<MTLBuffer> dst;
		id<MTLCommandBuffer> command;
		id<MTLBlitCommandEncoder> blit;
		int ok = 1;

		smtl_log("test start (pid %d, uid %d)", (int)getpid(), (int)geteuid());
		device = MTLCreateSystemDefaultDevice();
		(void)device;

		smtl_log("MTLCreateSystemDefaultDevice -> %p class %s", device,
		    device != nil ? class_getName(object_getClass(device)) : "(nil)");
		if (device == nil) {
			smtl_log("RESULT: FAIL no Metal device (sweetmetal=1 and the bundle installed?)");
			return 1;
		}
		smtl_log("name \"%s\" registryID %llu maxBufferLength %lu",
		    [[device name] UTF8String], (unsigned long long)[device registryID],
		    (unsigned long)[device maxBufferLength]);

		queue = [device newCommandQueue];
		if (queue == nil) {
			smtl_log("RESULT: FAIL newCommandQueue returned nil");
			return 1;
		}
		/* M5 bisect: the CA pipeline builder with the known-good M4 modules (a crash here means the
		 * builder, not CA's descriptors). */
		smtl_log("M5 selftest: ca_pipeline with M4 modules -> %s", [(id)device sweetCaPipelineSelfTest] ? "PASS" : "refused");
		smtl_log("M5 selftest: ca_draw (image, render pass, download) -> %s", [(id)device sweetCaDrawSelfTest] ? "PASS" : "FAIL");
		src = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
		dst = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
		if (src == nil || dst == nil) {
			smtl_log("RESULT: FAIL newBufferWithLength returned nil");
			return 1;
		}
		smtl_log("buffers: src %p dst %p length %lu/%lu", [src contents], [dst contents],
		    (unsigned long)[src length], (unsigned long)[dst length]);

		command = [queue commandBuffer];
		blit = [command blitCommandEncoder];
		if (command == nil || blit == nil) {
			smtl_log("RESULT: FAIL command buffer/blit encoder nil");
			return 1;
		}
		[blit fillBuffer:src range:NSMakeRange(0, 4096) value:0x5a];
		[blit copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:4096];
		[blit endEncoding];
		[command commit];
		[command waitUntilCompleted];
		smtl_log("command buffer status %d error %s", (int)[command status],
		    [command error] != nil ? [[[command error] description] UTF8String] : "none");

		ok = ok && all_bytes([src contents], 4096, 0x5a);
		ok = ok && all_bytes([dst contents], 4096, 0x5a);
		smtl_log("fill+copy verified: src=0x5a dst=0x5a: %s", ok ? "yes" : "NO");

		/* CPU-written bytes must be visible too (shared/coherent storage). */
		src = [device newBufferWithBytes:"PixOS M2" length:8
		    options:MTLResourceStorageModeShared];
		if (src == nil || memcmp([src contents], "PixOS M2", 8) != 0) {
			smtl_log("RESULT: FAIL newBufferWithBytes contents");
			return 1;
		}
		smtl_log("newBufferWithBytes verified");

		if (!ok) {
			smtl_log("RESULT: FAIL buffer contents after fill/copy");
			return 1;
		}
		smtl_log("M2 PASS: buffers and blit fill/copy");

		/* Stage M3: compute. The bundle embeds the SPIR-V of m3.comp (data[i] = i*3+7); the
		 * library/function names are the M3 mapping, the file path is not read yet. */
		{
			NSError *err = nil;
			id<MTLLibrary> library;
			id<MTLFunction> function;
			id<MTLComputePipelineState> pipeline;
			id<MTLBuffer> data;
			id<MTLCommandBuffer> cb;
			id<MTLComputeCommandEncoder> encoder;
			uint32_t *words;
			int m3_ok = 1;

			library = [device newLibraryWithFile:@"/usr/local/lib/SweetMetal.bundle/sweet_m3.metallib"
			    error:&err];
			if (library == nil) {
				smtl_log("RESULT: FAIL newLibraryWithFile");
				return 1;
			}
			smtl_log("library functions: %s", [[[library functionNames] componentsJoinedByString:@","] UTF8String]);
			function = [library newFunctionWithName:@"buf_i3p7"];
			if (function == nil) {
				smtl_log("RESULT: FAIL newFunctionWithName");
				return 1;
			}
			pipeline = [device newComputePipelineStateWithFunction:function error:&err];
			if (pipeline == nil) {
				smtl_log("RESULT: FAIL newComputePipelineState");
				return 1;
			}
			data = [device newBufferWithLength:64 * sizeof(uint32_t)
			    options:MTLResourceStorageModeShared];
			if (data == nil) {
				smtl_log("RESULT: FAIL compute buffer");
				return 1;
			}
			memset([data contents], 0, 64 * sizeof(uint32_t));
			cb = [queue commandBuffer];
			encoder = [cb computeCommandEncoder];
			[encoder setComputePipelineState:pipeline];
			[encoder setBuffer:data offset:0 atIndex:0];
			[encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1)
			    threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[encoder endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			smtl_log("compute status %d error %s", (int)[cb status],
			    [cb error] != nil ? [[[cb error] description] UTF8String] : "none");
			words = (uint32_t *)[data contents];
			for (uint32_t i = 0; i < 64; i++) {
				uint32_t want = i * 3u + 7u;
				if (words[i] != want) {
					smtl_log("compute: word %u is %u, expected %u", i, words[i], want);
					m3_ok = 0;
					break;
				}
			}
			if (!m3_ok) {
				smtl_log("RESULT: FAIL compute dispatch (stage M3)");
				return 1;
			}
			smtl_log("RESULT: PASS Metal compute (buf[i]=i*3+7) over PanVK (stage M3)");
		}

		/* Stage M4a: render one triangle into a 256x256 RGBA8 texture and read it back. */
		{
			NSError *err = nil;
			id<MTLLibrary> library;
			id<MTLFunction> vfn;
			id<MTLFunction> ffn;
			id<MTLTexture> texture;
			id<MTLRenderPipelineState> rpso;
			MTLTextureDescriptor *td;
			MTLRenderPipelineDescriptor *pd;
			MTLRenderPassDescriptor *rpd;
			id<MTLCommandBuffer> rcb;
			id<MTLRenderCommandEncoder> renc;
			uint8_t *px;
			uint8_t *center;
			int m4_ok = 1;

			library = [device newLibraryWithFile:@"m4" error:&err];
			vfn = [library newFunctionWithName:@"m4_vertex"];
			ffn = [library newFunctionWithName:@"m4_fragment"];
			td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
			    width:256 height:256 mipmapped:NO];
			td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
			texture = [device newTextureWithDescriptor:td];
			pd = [[MTLRenderPipelineDescriptor alloc] init];
			pd.vertexFunction = vfn;
			pd.fragmentFunction = ffn;
			pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
			rpso = [device newRenderPipelineStateWithDescriptor:pd error:&err];
			rpd = [MTLRenderPassDescriptor renderPassDescriptor];
			rpd.colorAttachments[0].texture = texture;
			rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
			rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
			rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.2, 0.3, 1.0);
			rcb = [queue commandBuffer];
			renc = [rcb renderCommandEncoderWithDescriptor:rpd];
			if (texture == nil || rpso == nil || renc == nil) {
				smtl_log("RESULT: FAIL M4 texture/pipeline/encoder");
				return 1;
			}
			[renc setRenderPipelineState:rpso];
			[renc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[renc endEncoding];
			[rcb commit];
			[rcb waitUntilCompleted];
			smtl_log("render status %d error %s", (int)[rcb status],
			    [rcb error] != nil ? [[[rcb error] description] UTF8String] : "none");
			px = malloc(256 * 256 * 4);
			if (px == NULL) {
				return 1;
			}
			[texture getBytes:px bytesPerRow:256 * 4
			    fromRegion:MTLRegionMake2D(0, 0, 256, 256) mipmapLevel:0];
			/* Clear is (0.1,0.2,0.3) -> (26,51,77); the triangle covers the centre. */
			if (abs((int)px[0] - 26) > 4 || abs((int)px[1] - 51) > 4 ||
			    abs((int)px[2] - 77) > 4) {
				smtl_log("render: corner is %u,%u,%u expected ~26,51,77", px[0], px[1], px[2]);
				m4_ok = 0;
			}
			center = px + (128 * 256 + 128) * 4;
			if (abs((int)center[0] - 26) <= 4 && abs((int)center[1] - 51) <= 4 &&
			    abs((int)center[2] - 77) <= 4) {
				smtl_log("render: centre still the clear colour %u,%u,%u", center[0],
				    center[1], center[2]);
				m4_ok = 0;
			}
			free(px);
			if (!m4_ok) {
				smtl_log("RESULT: FAIL M4 triangle");
				return 1;
			}
			smtl_log("RESULT: PASS Metal render triangle over PanVK (stage M4a)");

			/* Stage M4b-1: the same triangle, but the target is a real IOSurface (the CA-facing
			 * contract: newTextureWithDescriptor:iosurface:plane:). Verified through the surface. */
			{
				IOSurfaceRef surface;
				NSDictionary *props;
				id<MTLTexture> stex;
				MTLRenderPassDescriptor *srpd;
				id<MTLCommandBuffer> scb;
				id<MTLRenderCommandEncoder> senc;
				void *sbase;
				size_t sbpr;
				uint8_t *sp;
				uint8_t *scentre;
				int m4b_ok = 1;

				props = @{ (id)kIOSurfaceWidth: @256, (id)kIOSurfaceHeight: @256,
				    (id)kIOSurfaceBytesPerElement: @4,
				    (id)kIOSurfacePixelFormat: @(0x41424752) /* 'RGBA' */ };
				surface = IOSurfaceCreate((CFDictionaryRef)props);
				if (surface == NULL) {
					smtl_log("RESULT: FAIL M4b IOSurfaceCreate");
					return 1;
				}
				stex = [device newTextureWithDescriptor:td iosurface:surface plane:0];
				if (stex == nil) {
					smtl_log("RESULT: FAIL M4b newTextureWithDescriptor:iosurface:plane:");
					CFRelease(surface);
					return 1;
				}
				srpd = [MTLRenderPassDescriptor renderPassDescriptor];
				srpd.colorAttachments[0].texture = stex;
				srpd.colorAttachments[0].loadAction = MTLLoadActionClear;
				srpd.colorAttachments[0].storeAction = MTLStoreActionStore;
				srpd.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.2, 0.3, 1.0);
				scb = [queue commandBuffer];
				senc = [scb renderCommandEncoderWithDescriptor:srpd];
				if (senc == nil) {
					smtl_log("RESULT: FAIL M4b render encoder (IOSurface)");
					CFRelease(surface);
					return 1;
				}
				[senc setRenderPipelineState:rpso];
				[senc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
				[senc endEncoding];
				[scb commit];
				[scb waitUntilCompleted];
				if (IOSurfaceLock(surface, kIOSurfaceLockAvoidSync, NULL) != kIOReturnSuccess) {
					smtl_log("RESULT: FAIL M4b IOSurfaceLock");
					CFRelease(surface);
					return 1;
				}
				sbase = IOSurfaceGetBaseAddress(surface);
				sbpr = IOSurfaceGetBytesPerRow(surface);
				sp = (uint8_t *)sbase;
				scentre = sp + (128 * sbpr + 128 * 4);
				smtl_log("M4b surface %p row %zu: corner %u,%u,%u,%u centre %u,%u,%u,%u", sbase, sbpr,
				    sp[0], sp[1], sp[2], sp[3], scentre[0], scentre[1], scentre[2], scentre[3]);
				if (abs((int)sp[0] - 26) > 4 || abs((int)sp[1] - 51) > 4 || abs((int)sp[2] - 77) > 4) {
					m4b_ok = 0;
				}
				if (abs((int)scentre[0] - 26) <= 4 && abs((int)scentre[1] - 51) <= 4 &&
				    abs((int)scentre[2] - 77) <= 4) {
					m4b_ok = 0;
				}
				IOSurfaceUnlock(surface, kIOSurfaceLockAvoidSync, NULL);
				CFRelease(surface);
				if (!m4b_ok) {
					smtl_log("RESULT: FAIL M4b triangle in an IOSurface");
					return 1;
				}
				smtl_log("RESULT: PASS Metal render triangle into an IOSurface (stage M4b-1)");

				/*
				 * Stage M4b-2: the same object graph, but the target is the framebuffer's panel surface
				 * (its scanout buffer), so the display shows what Metal rendered. This draws over the live
				 * UI (and the 200-frame animation flashes for ~20 s), so it runs only when asked for:
				 * job env SWEETMETAL_PANEL=1 (make-overlay.py --job-env SWEETMETAL_PANEL=1).
				 */
				if (getenv("SWEETMETAL_PANEL") == NULL) {
					smtl_log("M4b-2: panel stages skipped (SWEETMETAL_PANEL not set)");
				} else {
					uint32_t pid = [(id)device sweetPanelSurfaceID];
					IOSurfaceRef panel = pid ? IOSurfaceLookup((IOSurfaceID)pid) : NULL;

					smtl_log("M4b-2: panel surface id %u -> %p", pid, panel);
					if (panel != NULL) {
						size_t pw = IOSurfaceGetWidth(panel), ph = IOSurfaceGetHeight(panel);
						size_t pbpr = IOSurfaceGetBytesPerRow(panel);
						uint8_t *saved_panel = NULL;

						/*
						 * Save what the display shows before the first write: the panel tests draw into
						 * the scanout buffer, and CoreAnimation composites on demand - a static screen is
						 * never repainted, so without this the test's triangle stays on the panel for the
						 * rest of the boot (user report 2026-12-07).
						 */
						if (IOSurfaceLock(panel, kIOSurfaceLockAvoidSync, NULL) == kIOReturnSuccess) {
							void *pbase = IOSurfaceGetBaseAddress(panel);

							saved_panel = malloc(pbpr * ph);
							if (saved_panel != NULL && pbase != NULL) {
								memcpy(saved_panel, pbase, pbpr * ph);
								smtl_log("M4b-2: panel content saved (%zux%zu, row %zu)", pw, ph, pbpr);
							} else {
								free(saved_panel);
								saved_panel = NULL;
							}
							IOSurfaceUnlock(panel, kIOSurfaceLockAvoidSync, NULL);
						}
						MTLTextureDescriptor *ptd =
						    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
							width:pw height:ph mipmapped:NO];
						id<MTLTexture> ptex = [device newTextureWithDescriptor:ptd iosurface:panel plane:0];

						if (ptex != nil) {
							MTLRenderPassDescriptor *prpd = [MTLRenderPassDescriptor renderPassDescriptor];
							id<MTLCommandBuffer> pcb = [queue commandBuffer];
							id<MTLRenderCommandEncoder> penc;

							prpd.colorAttachments[0].texture = ptex;
							prpd.colorAttachments[0].loadAction = MTLLoadActionClear;
							prpd.colorAttachments[0].storeAction = MTLStoreActionStore;
							prpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.4, 0.0, 1.0);
							penc = [pcb renderCommandEncoderWithDescriptor:prpd];
							[penc setRenderPipelineState:rpso];
							[penc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
							[penc endEncoding];
							[pcb commit];
							[pcb waitUntilCompleted];
							smtl_log("M4b-2: rendered %zux%zu into the panel surface (status %d)",
							    pw, ph, (int)[pcb status]);
							if ([pcb status] == MTLCommandBufferStatusCompleted) {
								smtl_log("RESULT: PASS Metal render into the panel surface (stage M4b-2)");
							} else {
								smtl_log("RESULT: FAIL M4b-2 panel render");
							}

							/* Stage M4b-2b: a few frames into the panel with a moving clear colour, so the
							 * display shows Metal output (the user saw the triangle, run ...192612Z). Keep
							 * this short: every frame allocates a fresh 1440x3120 image + readback (18 MB
							 * each), and 200 frames grew the shim's mapping arena past 15 GB and ended in an
							 * EXC_GUARD. The render target is now reused (one image + readback per size), so the
							 * loop is cheap again, but each frame still creates two command buffers whose pool
							 * BOs are not reused: 250+ frames (run cycle-20261206T220633Z) grow the shim's
							 * arena past ~110 MB and end in EXC_GUARD again (before the command buffers were reused). */
							if ([pcb status] == MTLCommandBufferStatusCompleted) {
								int frames = 0;

								for (int i = 0; i < 200; i++) {
									MTLRenderPassDescriptor *lpd = [MTLRenderPassDescriptor renderPassDescriptor];
									id<MTLCommandBuffer> lcb;
									id<MTLRenderCommandEncoder> lenc;

									lpd.colorAttachments[0].texture = ptex;
									lpd.colorAttachments[0].loadAction = MTLLoadActionClear;
									lpd.colorAttachments[0].storeAction = MTLStoreActionStore;
									lpd.colorAttachments[0].clearColor = MTLClearColorMake(
									    0.5 + 0.5 * sinf((float)i * 0.2f), 0.3, 0.5 + 0.5 * cosf((float)i * 0.2f), 1.0);
									lcb = [queue commandBuffer];
									lenc = [lcb renderCommandEncoderWithDescriptor:lpd];
									[lenc setRenderPipelineState:rpso];
									[lenc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
									[lenc endEncoding];
									[lcb commit];
									[lcb waitUntilCompleted];
									if ([lcb status] == MTLCommandBufferStatusCompleted) {
										frames++;
									}
									if ((i % 50) == 0) {
										smtl_log("M4b-2b: frame %d (status %d, mapping arena %llu bytes)", i,
										    (int)[lcb status], [(id)device sweetMappingArenaUsed]);
									}
									usleep(100000);
								}
								smtl_log("M4b-2b: %d panel frames rendered", frames);

								/* Stage M4b-3: present through the framebuffer's layer swap (the CA
								 * path) instead of writing the scanout buffer: our own surface is
								 * layer 0 and SwapEnd copies it into the panel memory. The swap skips
								 * the panel surface itself, so this uses a fresh IOSurface. */
								{
									io_connect_t fb = fb_open();
									NSDictionary *pprops = @{ (id)kIOSurfaceWidth: @(pw), (id)kIOSurfaceHeight: @(ph),
									    (id)kIOSurfaceBytesPerElement: @4,
									    (id)kIOSurfacePixelFormat: @(0x41424752) /* 'RGBA' */ };
									IOSurfaceRef own = IOSurfaceCreate((CFDictionaryRef)pprops);

									if (fb == 0) {
										smtl_log("RESULT: FAIL M4b-3 no AppleCLCD client");
									} else if (own == NULL) {
										smtl_log("RESULT: FAIL M4b-3 IOSurfaceCreate");
										IOServiceClose(fb);
									} else {
										MTLTextureDescriptor *otd =
										    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
											width:pw height:ph mipmapped:NO];
										id<MTLTexture> otex = [device newTextureWithDescriptor:otd iosurface:own plane:0];

										if (otex == nil) {
											smtl_log("RESULT: FAIL M4b-3 texture from the present surface");
										} else {
											MTLRenderPassDescriptor *opd = [MTLRenderPassDescriptor renderPassDescriptor];
											id<MTLCommandBuffer> ocb = [queue commandBuffer];
											id<MTLRenderCommandEncoder> oenc;

											opd.colorAttachments[0].texture = otex;
											opd.colorAttachments[0].loadAction = MTLLoadActionClear;
											opd.colorAttachments[0].storeAction = MTLStoreActionStore;
											opd.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.2, 0.3, 1.0);
											oenc = [ocb renderCommandEncoderWithDescriptor:opd];
											[oenc setRenderPipelineState:rpso];
											[oenc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
											[oenc endEncoding];
											[ocb commit];
											[ocb waitUntilCompleted];
											if ([ocb status] != MTLCommandBufferStatusCompleted) {
												smtl_log("RESULT: FAIL M4b-3 render");
											} else {
												int r = fb_present(fb, (uint32_t)IOSurfaceGetID(own), pw, ph, pw, ph);

												smtl_log("M4b-3: framebuffer swap of surface %u %zux%zu -> %s",
												    (unsigned)IOSurfaceGetID(own), pw, ph, r == 0 ? "ok" : "refused");
												if (r == 0) {
													smtl_log("RESULT: PASS Metal surface presented through the framebuffer swap (stage M4b-3)");
												}
											}
										}
										CFRelease(own);
										IOServiceClose(fb);
									}
								}
							}
						}
						/* put the display back: CA repaints a static screen only on change */
						if (saved_panel != NULL) {
							if (IOSurfaceLock(panel, kIOSurfaceLockAvoidSync, NULL) == kIOReturnSuccess) {
								void *pbase = IOSurfaceGetBaseAddress(panel);

								if (pbase != NULL) {
									memcpy(pbase, saved_panel, pbpr * ph);
									smtl_log("M4b-2c: panel content restored");
								}
								IOSurfaceUnlock(panel, kIOSurfaceLockAvoidSync, NULL);
							}
							free(saved_panel);
							saved_panel = NULL;
						}
						if (ptex == nil) {
							smtl_log("M4b-2: panel texture refused (%zux%zu, row %zu)", pw, ph,
							    IOSurfaceGetBytesPerRow(panel));
						}
						CFRelease(panel);
					}
				}
			}
		}
		return 0;
	}
}
