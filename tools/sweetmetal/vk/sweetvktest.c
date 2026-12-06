/*
 * sweetvktest: stage-M1 gate for the cheetah Metal path (docs/research/46).
 *
 * Opens the PanVK ICD directly (no Vulkan loader), lets it enumerate the DRM device through
 * the fake libdrm shim (tools/sweetmetal/vk/panvk_drm_devices.c) and sweet_drm_csf, and asks
 * for a VkDevice on the Mali-G710. A PASS here means the Vulkan backend of the Metal route
 * works on this port; only then is it worth implementing Metal objects on top (stage M2).
 *
 * Run from a launchd job (signed, like the other test binaries). Output: /dev/console, stderr
 * and /private/var/dev/sweetmetal.log.
 */
#include <vulkan/vulkan.h>

#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "../sweetmetal_log.h"

/*
 * Exported by Mesa's PanVK (src/panfrost/vulkan/panvk_instance.c). Weak, so the test also builds
 * when the driver is a separate dylib that is dlopen()ed at run time (the static build resolves it
 * at link time). The dylib contains the Vulkan driver; the drm* shim symbols it needs come from
 * this executable (panvk_drm_devices.c) through Darwin's dynamic lookup.
 */
#define SWEETVK_ICD_PATH "/usr/local/lib/libvulkan_panfrost.dylib"
__attribute__((weak)) extern VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
vk_icdGetInstanceProcAddr(VkInstance instance, const char *pName);

/* sweet_drm_csf.c: opens the SweetMaliCSF user client and the stand-in device fd. */
extern int sweet_drm_csf_open(void);

typedef PFN_vkVoidFunction (VKAPI_PTR *sweet_icd_gipa_fn)(VkInstance, const char *);

static sweet_icd_gipa_fn
sweet_icd_entry(void)
{
	const char *path = SWEETVK_ICD_PATH;
	void *lib;

	if (vk_icdGetInstanceProcAddr != NULL) {
		smtl_log("ICD linked into the test binary");
		return (sweet_icd_gipa_fn)vk_icdGetInstanceProcAddr;
	}
	lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
	if (lib == NULL) {
		smtl_log("dlopen(%s) failed: %s", path, dlerror());
		return NULL;
	}
	smtl_log("ICD dlopen(%s) ok", path);
	return (sweet_icd_gipa_fn)dlsym(lib, "vk_icdGetInstanceProcAddr");
}

static const char *
vk_result_name(VkResult r)
{
	switch (r) {
	case VK_SUCCESS: return "VK_SUCCESS";
	case VK_NOT_READY: return "VK_NOT_READY";
	case VK_TIMEOUT: return "VK_TIMEOUT";
	case VK_INCOMPLETE: return "VK_INCOMPLETE";
	case VK_ERROR_OUT_OF_HOST_MEMORY: return "VK_ERROR_OUT_OF_HOST_MEMORY";
	case VK_ERROR_OUT_OF_DEVICE_MEMORY: return "VK_ERROR_OUT_OF_DEVICE_MEMORY";
	case VK_ERROR_INITIALIZATION_FAILED: return "VK_ERROR_INITIALIZATION_FAILED";
	case VK_ERROR_DEVICE_LOST: return "VK_ERROR_DEVICE_LOST";
	case VK_ERROR_INCOMPATIBLE_DRIVER: return "VK_ERROR_INCOMPATIBLE_DRIVER";
	default: return "VK_ERROR_other";
	}
}

static PFN_vkVoidFunction
vk_get(PFN_vkGetInstanceProcAddr gipa, VkInstance instance, const char *name)
{
	PFN_vkVoidFunction fn = gipa(instance, name);

	if (fn == NULL) {
		smtl_log("missing entry point %s", name);
	}
	return fn;
}

int
main(void)
{
	sweet_icd_gipa_fn icd_gipa = sweet_icd_entry();
	PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)icd_gipa;
	PFN_vkCreateInstance create_instance;
	PFN_vkEnumeratePhysicalDevices enumerate_devices;
	PFN_vkGetPhysicalDeviceProperties get_properties;
	PFN_vkGetPhysicalDeviceQueueFamilyProperties get_queues;
	PFN_vkCreateDevice create_device;
	PFN_vkDestroyDevice destroy_device;
	PFN_vkDestroyInstance destroy_instance;
	VkApplicationInfo app = { 0 };
	VkInstanceCreateInfo instance_info = { 0 };
	VkInstance instance = VK_NULL_HANDLE;
	VkPhysicalDevice devices[4];
	VkPhysicalDeviceProperties props;
	VkQueueFamilyProperties queues[8];
	VkDeviceQueueCreateInfo queue_info = { 0 };
	VkDeviceCreateInfo device_info = { 0 };
	VkDevice device = VK_NULL_HANDLE;
	float priority = 1.0f;
	uint32_t count = 0;
	VkResult result;

	{
		Dl_info info;

		if (icd_gipa != NULL && dladdr((void *)icd_gipa, &info) != 0) {
			smtl_log("ICD base %p %s", info.dli_fbase, info.dli_fname);
		}
	}
	smtl_log("start (pid %d); opening the CSF user client", (int)getpid());
	if (sweet_drm_csf_open() < 0) {
		smtl_log("RESULT: FAIL sweet_drm_csf_open failed");
		return 1;
	}

	create_instance = (PFN_vkCreateInstance)vk_get(gipa, VK_NULL_HANDLE, "vkCreateInstance");
	if (create_instance == NULL) {
		smtl_log("RESULT: FAIL no vkCreateInstance");
		return 1;
	}
	app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
	app.pApplicationName = "sweetvktest";
	app.applicationVersion = 1;
	app.pEngineName = "PixOS";
	app.engineVersion = 1;
	app.apiVersion = VK_API_VERSION_1_2;
	instance_info.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
	instance_info.pApplicationInfo = &app;
	result = create_instance(&instance_info, NULL, &instance);
	smtl_log("vkCreateInstance(1.2) -> %d %s", result, vk_result_name(result));
	if (result != VK_SUCCESS) {
		smtl_log("RESULT: FAIL vkCreateInstance");
		return 1;
	}

	enumerate_devices = (PFN_vkEnumeratePhysicalDevices)
	    vk_get(gipa, instance, "vkEnumeratePhysicalDevices");
	get_properties = (PFN_vkGetPhysicalDeviceProperties)
	    vk_get(gipa, instance, "vkGetPhysicalDeviceProperties");
	get_queues = (PFN_vkGetPhysicalDeviceQueueFamilyProperties)
	    vk_get(gipa, instance, "vkGetPhysicalDeviceQueueFamilyProperties");
	create_device = (PFN_vkCreateDevice)vk_get(gipa, instance, "vkCreateDevice");
	destroy_device = (PFN_vkDestroyDevice)vk_get(gipa, instance, "vkDestroyDevice");
	destroy_instance = (PFN_vkDestroyInstance)vk_get(gipa, instance, "vkDestroyInstance");
	if (enumerate_devices == NULL || get_properties == NULL || get_queues == NULL ||
	    create_device == NULL || destroy_device == NULL || destroy_instance == NULL) {
		smtl_log("RESULT: FAIL incomplete PanVK dispatch");
		return 1;
	}

	result = enumerate_devices(instance, &count, NULL);
	smtl_log("vkEnumeratePhysicalDevices -> %d %s, count %u", result,
	    vk_result_name(result), count);
	if (result != VK_SUCCESS || count == 0) {
		smtl_log("RESULT: FAIL no Vulkan physical device (PanVK could not open the G710)");
		return 1;
	}
	if (count > 4) {
		count = 4;
	}
	result = enumerate_devices(instance, &count, devices);
	smtl_log("vkEnumeratePhysicalDevices(list) -> %d %s, count %u", result,
	    vk_result_name(result), count);

	memset(&props, 0, sizeof(props));
	get_properties(devices[0], &props);
	smtl_log("device \"%s\" api %u.%u.%u driver %u.%u.%u vendor 0x%04x device 0x%04x type %d",
	    props.deviceName,
	    VK_API_VERSION_MAJOR(props.apiVersion), VK_API_VERSION_MINOR(props.apiVersion),
	    VK_API_VERSION_PATCH(props.apiVersion),
	    VK_API_VERSION_MAJOR(props.driverVersion), VK_API_VERSION_MINOR(props.driverVersion),
	    VK_API_VERSION_PATCH(props.driverVersion),
	    props.vendorID, props.deviceID, props.deviceType);

	memset(queues, 0, sizeof(queues));
	count = 8;
	get_queues(devices[0], &count, queues);
	smtl_log("queue families %u, first flags 0x%x count %u", count,
	    count ? queues[0].queueFlags : 0, count ? queues[0].queueCount : 0);
	if (count == 0 || queues[0].queueCount == 0) {
		smtl_log("RESULT: FAIL no queue family");
		return 1;
	}

	queue_info.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
	queue_info.queueFamilyIndex = 0;
	queue_info.queueCount = 1;
	queue_info.pQueuePriorities = &priority;
	device_info.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
	device_info.queueCreateInfoCount = 1;
	device_info.pQueueCreateInfos = &queue_info;
	smtl_log("calling vkCreateDevice (family 0, 1 queue)");
	result = create_device(devices[0], &device_info, NULL, &device);
	smtl_log("vkCreateDevice -> %d %s", result, vk_result_name(result));
	if (result == VK_SUCCESS) {
		/* The gate is device creation. vkDestroyDevice currently trips a mapping guard in the
		 * userland BO teardown (EXC_GUARD on the ring buffer's CPU mapping, 2026-12-06); that is
		 * an M2 item, so the test records the PASS and lets process exit tear the client down. */
		smtl_log("RESULT: PASS PanVK opened the G710 and created a VkDevice (stage M1)");
		return 0;
	}
	smtl_log("RESULT: FAIL vkCreateDevice");
	destroy_instance(instance, NULL);
	return 1;
}
