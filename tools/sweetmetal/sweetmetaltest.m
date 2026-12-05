/*
 * sweetmetaltest: the stage-M0 Metal smoke test (docs/research/46).
 *
 * Calls the public MTLCreateSystemDefaultDevice(). With the kernel boot-arg sweetmetal=1 and
 * the SweetMetal.bundle installed, Metal.framework matches IOAcceleratorES, loads the bundle,
 * registers SweetMTLDevice and returns it here. The test then queries the device and asks for
 * a queue and a buffer, which stage M0 refuses on purpose: the log shows both halves (device
 * exists, work does not) and the next stage knows where to continue.
 *
 * Run from the org.pixelios.sweetmetaltest launchd job (signed with ldid -S: the SWEET AMFI
 * patch panics on an unsigned job). Output: /dev/console, stderr and
 * /private/var/dev/sweetmetal.log (the USB console drops lines under load).
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>

#include "sweetmetal_log.h"

int
main(void)
{
	@autoreleasepool {
		id<MTLDevice> device;
		id<MTLCommandQueue> queue;
		id<MTLBuffer> buffer;

		smtl_log("test start (pid %d, uid %d)", (int)getpid(), (int)geteuid());
		device = MTLCreateSystemDefaultDevice();
		smtl_log("MTLCreateSystemDefaultDevice -> %p class %s", device,
		    device != nil ? class_getName(object_getClass(device)) : "(nil)");
		if (device == nil) {
			smtl_log("RESULT: FAIL no Metal device (is sweetmetal=1 set and the bundle installed?)");
			return 1;
		}

		smtl_log("name \"%s\" registryID %llu maxBufferLength %lu unified %d",
		    [[device name] UTF8String], (unsigned long long)[device registryID],
		    (unsigned long)[device maxBufferLength], (int)[device hasUnifiedMemory]);
		smtl_log("supportsFamily(Apple1) %d",
		    (int)[device supportsFamily:MTLGPUFamilyApple1]);

		queue = [device newCommandQueue];
		smtl_log("newCommandQueue -> %p (M0 expects nil)", queue);
		buffer = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
		smtl_log("newBufferWithLength:4096 -> %p (M0 expects nil)", buffer);
		[queue release];
		[buffer release];

		smtl_log("RESULT: PASS device discovered; queue %s (stage M0 is discovery only)",
		    queue != nil ? "created" : "refused as designed");
	}
	return 0;
}
