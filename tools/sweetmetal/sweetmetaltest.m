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
#import <objc/runtime.h>

#include <stdint.h>

#include "sweetmetal_log.h"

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
		return 0;
	}
}
