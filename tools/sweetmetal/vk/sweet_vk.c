#include <sched.h>
#include <errno.h>
#include "sweet_vk.h"

#include <dlfcn.h>
#include <string.h>
#include <time.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>

#include "../sweetmetal_log.h"

#define SWEET_VK_TAG "SWEET VK"

static PFN_vkVoidFunction
vk_get(PFN_vkGetInstanceProcAddr gipa, VkInstance instance, const char *name)
{
	PFN_vkVoidFunction fn = gipa(instance, name);

	if (fn == NULL) {
		smtl_log("%s: missing entry point %s", SWEET_VK_TAG, name);
	}
	return fn;
}


/*
 * Count the device memory this process holds: the kernel's Mali client refuses an allocation past
 * CSF_MAX_BOS (1024) objects or CSF_MAX_WIRED (1 GiB) in all (xnu patch 0426), and a failure must say
 * which limit it met. Sizes are kept by handle in a small open-addressing table.
 */
#define MEM_HASH 4096
static PFN_vkAllocateMemory mem_real_alloc;
static PFN_vkFreeMemory mem_real_free;
static struct { VkDeviceMemory mem; VkDeviceSize size; int imported; } mem_tab[MEM_HASH];
static unsigned mem_live;
static unsigned long long mem_bytes;
static unsigned mem_fail_logs;
static unsigned long long mem_next_report = 256ull << 20;

static unsigned mem_slot(VkDeviceMemory m);

/*
 * SMTL_SHADER_STATS=1: Mesa's own per-shader statistics (BIFROST_MESA_DEBUG=shaderdb prints them to stderr, which
 * backboardd's launchd job discards) go into this log, each tagged with the pipeline being built
 * (sweet_vk_pipe_tag, set by the caller). stderr becomes a non-blocking pipe drained after each pipeline; a full
 * pipe drops output instead of blocking the render thread.
 */
char sweet_vk_pipe_tag[96];
static int svk_err_fd = -2;

static void
svk_stderr_drain(void)
{
	static char buf[8192];
	static size_t have;
	ssize_t n;

	if (svk_err_fd == -2) {
		const char *e = getenv("SMTL_SHADER_STATS");
		int p[2];

		svk_err_fd = -1;
		if (e != NULL && e[0] == '1' && pipe(p) == 0) {
			fcntl(p[0], F_SETFL, fcntl(p[0], F_GETFL) | O_NONBLOCK);
			fcntl(p[1], F_SETFL, fcntl(p[1], F_GETFL) | O_NONBLOCK);
			if (dup2(p[1], 2) == 2) {
				svk_err_fd = p[0];
				smtl_log("%s: shader stats: stderr goes to this log", SWEET_VK_TAG);
			}
			close(p[1]);
		}
	}
	if (svk_err_fd < 0) {
		return;
	}
	while ((n = read(svk_err_fd, buf + have, sizeof(buf) - 1 - have)) > 0) {
		char *line = buf, *nl;

		have += (size_t)n;
		buf[have] = 0;
		while ((nl = strchr(line, '\n')) != NULL) {
			*nl = 0;
			if (*line && strstr(line, "SWEET ") == NULL) {	/* smtl_log writes stderr too: not its own lines again */
				smtl_log("shader stats [%s]: %.300s", sweet_vk_pipe_tag[0] ? sweet_vk_pipe_tag : "?", line);
			}
			line = nl + 1;
		}
		have = strlen(line);
		memmove(buf, line, have);
		if (have == sizeof(buf) - 1) {
			have = 0;
		}
	}
}

/* 1 when t's image lies in imported (IOSurface) memory; SMTL_PERF_DRAWS only, no lock (a stale answer is harmless) */
int
sweet_vk_tex_imported(const struct sweet_vk_tex *t)
{
	if (t == NULL || t->mem == VK_NULL_HANDLE) {
		return 0;
	}
	for (unsigned i = 0, k = mem_slot(t->mem); i < MEM_HASH; i++, k = (k + 1) & (MEM_HASH - 1)) {
		if (mem_tab[k].mem == t->mem) {
			return mem_tab[k].imported;
		}
		if (mem_tab[k].mem == VK_NULL_HANDLE) {
			return 0;
		}
	}
	return 0;
}

/* device memory this process holds now (all sweet_vk allocations, imported surfaces included) */
unsigned long long
sweet_vk_mem_held(void)
{
	return mem_bytes;
}

/*
 * What the held device memory is made of: object count and MiB per allocation size (the 8 largest
 * shares), imported IOSurface memory apart. Logged each time the total passes another 128 MiB and on
 * the first refusals: backboardd reached the kernel's 1 GiB cap while the user animated (runs
 * cycle-20261218T183658Z, ...184546Z), after which CA's textures fail and widgets show old memory.
 */
static void
mem_report(const char *why)
{
	struct { VkDeviceSize size; int imported; unsigned n; } h[64];
	unsigned hn = 0, imp_n = 0;
	unsigned long long imp_b = 0;
	char line[512];
	int o;

	for (unsigned k = 0; k < MEM_HASH; k++) {
		unsigned j;

		if (mem_tab[k].mem == VK_NULL_HANDLE) {
			continue;
		}
		if (mem_tab[k].imported) {
			imp_n++;
			imp_b += mem_tab[k].size;
		}
		for (j = 0; j < hn; j++) {
			if (h[j].size == mem_tab[k].size && h[j].imported == mem_tab[k].imported) {
				break;
			}
		}
		if (j == hn && hn < 64) {
			h[hn].size = mem_tab[k].size;
			h[hn].imported = mem_tab[k].imported;
			h[hn].n = 0;
			hn++;
		}
		if (j < hn) {
			h[j].n++;
		}
	}
	o = snprintf(line, sizeof(line), "%s: device memory %s: %u objects %llu MiB (imported %u, %llu MiB); by size:",
	    SWEET_VK_TAG, why, mem_live, mem_bytes >> 20, imp_n, imp_b >> 20);
	for (unsigned t = 0; t < 8 && o > 0 && o < (int)sizeof(line) - 48; t++) {
		unsigned best = hn;

		for (unsigned j = 0; j < hn; j++) {
			if (h[j].n != 0 && (best == hn || h[j].n * h[j].size > h[best].n * h[best].size)) {
				best = j;
			}
		}
		if (best == hn) {
			break;
		}
		o += snprintf(line + o, sizeof(line) - o, " %ux%lluK%s", h[best].n, (unsigned long long)(h[best].size >> 10),
		    h[best].imported ? "i" : "");
		h[best].n = 0;
	}
	smtl_log("%s", line);
}

static unsigned
mem_slot(VkDeviceMemory m)
{
	return (unsigned)(((uintptr_t)m >> 3) * 2654435761u) & (MEM_HASH - 1);
}

static VKAPI_ATTR VkResult VKAPI_CALL
mem_count_alloc(VkDevice dev, const VkMemoryAllocateInfo *ai, const VkAllocationCallbacks *cb, VkDeviceMemory *out)
{
	VkResult r = mem_real_alloc(dev, ai, cb, out);

	if (r != VK_SUCCESS) {
		if (mem_fail_logs++ < 40 || mem_fail_logs % 1000 == 0) {
			smtl_log("%s: device memory refused for %llu bytes: %u objects, %llu MiB held", SWEET_VK_TAG,
			    (unsigned long long)ai->allocationSize, mem_live, mem_bytes >> 20);
			if (mem_fail_logs <= 3) {
				mem_report("at refusal");
			}
		}
		return r;
	}
	mem_live++;
	mem_bytes += ai->allocationSize;
	if ((mem_live & 127) == 0) {
		smtl_log("%s: device memory: %u objects, %llu MiB held", SWEET_VK_TAG, mem_live, mem_bytes >> 20);
	}
	for (unsigned i = 0, k = mem_slot(*out); i < MEM_HASH; i++, k = (k + 1) & (MEM_HASH - 1)) {
		if (mem_tab[k].mem == VK_NULL_HANDLE) {
			const VkBaseInStructure *pn = ai->pNext;

			mem_tab[k].mem = *out;
			mem_tab[k].size = ai->allocationSize;
			mem_tab[k].imported = 0;
			for (; pn != NULL; pn = pn->pNext) {
				if (pn->sType == VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR) {
					mem_tab[k].imported = 1;
				}
			}
			break;
		}
	}
	if (mem_bytes >= mem_next_report) {
		mem_report("passed");
		mem_next_report = (mem_bytes & ~((128ull << 20) - 1)) + (128ull << 20);
	}
	return r;
}

static VKAPI_ATTR void VKAPI_CALL
mem_count_free(VkDevice dev, VkDeviceMemory m, const VkAllocationCallbacks *cb)
{
	if (m != VK_NULL_HANDLE) {
		for (unsigned i = 0, k = mem_slot(m); i < MEM_HASH; i++, k = (k + 1) & (MEM_HASH - 1)) {
			if (mem_tab[k].mem == m) {
				mem_bytes -= mem_tab[k].size;
				mem_live--;
				/* backward-shift delete keeps the probe chains intact */
				for (unsigned j = (k + 1) & (MEM_HASH - 1); mem_tab[j].mem != VK_NULL_HANDLE; j = (j + 1) & (MEM_HASH - 1)) {
					unsigned h = mem_slot(mem_tab[j].mem);

					if (((j - h) & (MEM_HASH - 1)) >= ((j - k) & (MEM_HASH - 1))) {
						mem_tab[k] = mem_tab[j];
						k = j;
					}
				}
				mem_tab[k].mem = VK_NULL_HANDLE;
				break;
			}
		}
	}
	mem_real_free(dev, m, cb);
}

static int
vk_memory_type(struct sweet_vk *vk, uint32_t type_bits, VkMemoryPropertyFlags want,
    uint32_t *out)
{
	VkPhysicalDeviceMemoryProperties props;
	PFN_vkGetPhysicalDeviceMemoryProperties get;

	get = (PFN_vkGetPhysicalDeviceMemoryProperties)
	    vk_get(vk->gipa, vk->instance, "vkGetPhysicalDeviceMemoryProperties");
	if (get == NULL) {
		return -1;
	}
	get(vk->phys, &props);
	for (uint32_t i = 0; i < props.memoryTypeCount; i++) {
		if ((type_bits & (1u << i)) &&
		    (props.memoryTypes[i].propertyFlags & want) == want) {
			*out = i;
			return 0;
		}
	}
	return -1;
}

static int
sweet_vk_open_unlocked(struct sweet_vk *vk, const char *icd_path)
{
	PFN_vkCreateInstance create_instance;
	PFN_vkEnumeratePhysicalDevices enumerate_devices;
	PFN_vkGetPhysicalDeviceQueueFamilyProperties get_queues;
	PFN_vkCreateDevice create_device;
	PFN_vkGetDeviceProcAddr get_device_proc;
	PFN_vkCreateCommandPool create_pool;
	VkApplicationInfo app = { 0 };
	VkInstanceCreateInfo instance_info = { 0 };
	VkDeviceQueueCreateInfo queue_info = { 0 };
	VkDeviceCreateInfo device_info = { 0 };
	VkCommandPoolCreateInfo pool_info = { 0 };
	VkPhysicalDevice devices[4];
	VkQueueFamilyProperties queues[8];
	VkResult result;
	float priority = 1.0f;
	uint32_t count = 0;

	memset(vk, 0, sizeof(*vk));
	vk->lib = dlopen(icd_path, RTLD_NOW | RTLD_LOCAL);
	if (vk->lib == NULL) {
		smtl_log("%s: dlopen(%s) failed: %s", SWEET_VK_TAG, icd_path, dlerror());
		return -1;
	}
	vk->gipa = (PFN_vkGetInstanceProcAddr)dlsym(vk->lib, "vk_icdGetInstanceProcAddr");
	if (vk->gipa == NULL) {
		smtl_log("%s: no vk_icdGetInstanceProcAddr in %s", SWEET_VK_TAG, icd_path);
		return -1;
	}
	create_instance = (PFN_vkCreateInstance)vk_get(vk->gipa, VK_NULL_HANDLE,
	    "vkCreateInstance");
	if (create_instance == NULL) {
		return -1;
	}
	app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
	app.pApplicationName = "SweetMetal";
	app.applicationVersion = 1;
	app.pEngineName = "PixOS";
	app.engineVersion = 1;
	app.apiVersion = VK_API_VERSION_1_2;
	instance_info.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
	instance_info.pApplicationInfo = &app;
	result = create_instance(&instance_info, NULL, &vk->instance);
	if (result != VK_SUCCESS) {
		smtl_log("%s: vkCreateInstance -> %d", SWEET_VK_TAG, result);
		return -1;
	}

	enumerate_devices = (PFN_vkEnumeratePhysicalDevices)
	    vk_get(vk->gipa, vk->instance, "vkEnumeratePhysicalDevices");
	get_queues = (PFN_vkGetPhysicalDeviceQueueFamilyProperties)
	    vk_get(vk->gipa, vk->instance, "vkGetPhysicalDeviceQueueFamilyProperties");
	create_device = (PFN_vkCreateDevice)vk_get(vk->gipa, vk->instance, "vkCreateDevice");
	if (enumerate_devices == NULL || get_queues == NULL || create_device == NULL) {
		return -1;
	}
	result = enumerate_devices(vk->instance, &count, NULL);
	if (result != VK_SUCCESS || count == 0) {
		smtl_log("%s: no physical device (%d, count %u)", SWEET_VK_TAG, result, count);
		return -1;
	}
	if (count > 4) {
		count = 4;
	}
	result = enumerate_devices(vk->instance, &count, devices);
	if (result != VK_SUCCESS || count == 0) {
		return -1;
	}
	vk->phys = devices[0];

	/*
	 * M5: what the backend can do. CA's translated shaders use set 1 descriptor arrays (runtime arrays of
	 * sampled images and samplers) and read vertex data through 64-bit buffer device addresses
	 * (PhysicalStorageBuffer), so the device has to enable bufferDeviceAddress, runtimeDescriptorArray and
	 * the array-indexing features; log the answers once.
	 */
	{
		PFN_vkGetPhysicalDeviceProperties get_props = (PFN_vkGetPhysicalDeviceProperties)
		    vk_get(vk->gipa, vk->instance, "vkGetPhysicalDeviceProperties");
		PFN_vkGetPhysicalDeviceFeatures2 get_features2 = (PFN_vkGetPhysicalDeviceFeatures2)
		    vk_get(vk->gipa, vk->instance, "vkGetPhysicalDeviceFeatures2");
		VkPhysicalDeviceProperties props;
		VkPhysicalDeviceVulkan12Features f12;

		if (get_props != NULL) {
			get_props(vk->phys, &props);
			for (unsigned i = 0; i < 3; i++) {
				vk->max_wg[i] = props.limits.maxComputeWorkGroupSize[i];
			}
			vk->max_dim2d = props.limits.maxImageDimension2D;
			vk->max_color_att = props.limits.maxColorAttachments;
			vk->max_stage_images = props.limits.maxPerStageDescriptorSampledImages;
			vk->max_stage_samplers = props.limits.maxPerStageDescriptorSamplers;
			smtl_log("%s: maxColorAttachments %u maxPerStageDescriptorSampledImages %u maxPerStageDescriptorSamplers %u",
			    SWEET_VK_TAG, vk->max_color_att, vk->max_stage_images, vk->max_stage_samplers);
			smtl_log("%s: %s api %u.%u.%u driver %#x vulkan12 %d maxImageDimension2D %u", SWEET_VK_TAG, props.deviceName,
			    VK_VERSION_MAJOR(props.apiVersion), VK_VERSION_MINOR(props.apiVersion),
			    VK_VERSION_PATCH(props.apiVersion), props.driverVersion,
			    props.apiVersion >= VK_API_VERSION_1_2, vk->max_dim2d);
		}
		if (get_features2 != NULL) {
			memset(&f12, 0, sizeof(f12));
			f12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
			{
				VkPhysicalDeviceFeatures2 f2 = { 0 };

				f2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2;
				f2.pNext = &f12;
				get_features2(vk->phys, &f2);
			}
			smtl_log("%s: features: bufferDeviceAddress %d runtimeDescriptorArray %d "
			    "sampledImageArrayNonUniform %d descriptorIndexing %d", SWEET_VK_TAG,
			    f12.bufferDeviceAddress, f12.runtimeDescriptorArray,
			    f12.shaderSampledImageArrayNonUniformIndexing, f12.descriptorIndexing);
			vk->bda = f12.bufferDeviceAddress;
			vk->runtime_arrays = f12.runtimeDescriptorArray;
			vk->f12_checked = 1;
		}
	}

	count = 8;
	get_queues(vk->phys, &count, queues);
	vk->qfam = 0;
	for (uint32_t i = 0; i < count; i++) {
		if (queues[i].queueCount > 0 &&
		    (queues[i].queueFlags & VK_QUEUE_GRAPHICS_BIT)) {
			vk->qfam = i;
			break;
		}
	}
	if (count == 0 || queues[vk->qfam].queueCount == 0) {
		smtl_log("%s: no queue family", SWEET_VK_TAG);
		return -1;
	}
	queue_info.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
	queue_info.queueFamilyIndex = vk->qfam;
	queue_info.queueCount = 1;
	queue_info.pQueuePriorities = &priority;
	device_info.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
	device_info.queueCreateInfoCount = 1;
	device_info.pQueueCreateInfos = &queue_info;
	{
		static VkPhysicalDeviceVulkan12Features want12;
		static VkPhysicalDeviceFeatures2 want2;

		if (vk->bda || vk->runtime_arrays) {
			memset(&want12, 0, sizeof(want12));
			want12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
			want12.bufferDeviceAddress = vk->bda ? VK_TRUE : VK_FALSE;
			want12.runtimeDescriptorArray = vk->runtime_arrays ? VK_TRUE : VK_FALSE;
			want12.shaderSampledImageArrayNonUniformIndexing = VK_TRUE;
			want12.shaderStorageImageArrayNonUniformIndexing = VK_TRUE;
			memset(&want2, 0, sizeof(want2));
			want2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2;
			want2.features.shaderSampledImageArrayDynamicIndexing = VK_TRUE;
			want2.features.samplerAnisotropy = VK_TRUE;
			want2.pNext = &want12;
			device_info.pNext = &want2;
			smtl_log("%s: enabling bufferDeviceAddress %d, runtimeDescriptorArray %d",
			    SWEET_VK_TAG, want12.bufferDeviceAddress, want12.runtimeDescriptorArray);
		}
	}
	{
		/* IOSurface import (sweet_vk_tex_import): only when the driver has all three */
		static const char *const want[] = { "VK_KHR_external_memory_fd", "VK_EXT_external_memory_dma_buf",
		    "VK_EXT_image_drm_format_modifier" };
		static const char *names[4];
		static VkPhysicalDeviceShaderTileImageFeaturesEXT tif;
		const char *fte = getenv("SMTL_FETCH_TILE");
		int want_tile = fte == NULL || *fte != '0', have_tile = 0;
		PFN_vkEnumerateDeviceExtensionProperties enum_ext = (PFN_vkEnumerateDeviceExtensionProperties)vk_get(vk->gipa,
		    vk->instance, "vkEnumerateDeviceExtensionProperties");
		VkExtensionProperties ext[256];
		uint32_t n = 256, have = 0;

		if (enum_ext != NULL && enum_ext(vk->phys, NULL, &n, ext) >= 0) {
			for (uint32_t i = 0; i < n; i++) {
				have_tile |= strcmp(ext[i].extensionName, "VK_EXT_shader_tile_image") == 0;
			}
			for (unsigned w = 0; w < 3; w++) {
				for (uint32_t i = 0; i < n; i++) {
					if (strcmp(ext[i].extensionName, want[w]) == 0) {
						have++;
						break;
					}
				}
			}
		}
		vk->can_import = have == 3;
		device_info.enabledExtensionCount = 0;
		if (vk->can_import) {
			for (unsigned w = 0; w < 3; w++) {
				names[device_info.enabledExtensionCount++] = want[w];
			}
		}
		/*
		 * Tile image fetch (2026-12-27, on by default since 2026-12-28, SMTL_FETCH_TILE=0 off): CA's framebuffer fetch as
		 * a tile image read (gen-ca-tile.py), so a fetch draw needs no copy of its target and does not end its merged pass
		 * (SMTL_PASS_DUMP, run cycle-20261227T132246Z: the fetch groups cut the home screen target into 7 passes a frame,
		 * 2 of them full). Run cycle-20261227T230444Z (with svk_sub_color): swipe swaps 28.5 -> 30.8 per s; ca194 colours
		 * checked by the user.
		 */
		if (want_tile && have_tile) {
			names[device_info.enabledExtensionCount++] = "VK_EXT_shader_tile_image";
			memset(&tif, 0, sizeof(tif));
			tif.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_TILE_IMAGE_FEATURES_EXT;
			tif.shaderTileImageColorReadAccess = VK_TRUE;
			tif.pNext = (void *)device_info.pNext;
			device_info.pNext = &tif;
			vk->tile_image = 1;
		}
		if (device_info.enabledExtensionCount) {
			device_info.ppEnabledExtensionNames = names;
		}
		smtl_log("%s: tile image fetch %s (wanted %d, driver has it %d)", SWEET_VK_TAG, vk->tile_image ? "on" : "off",
		    want_tile, have_tile);
		smtl_log("%s: IOSurface import extensions %s (%u of 3)", SWEET_VK_TAG, vk->can_import ? "on" : "off", have);
	}
	result = create_device(vk->phys, &device_info, NULL, &vk->dev);
	if (result != VK_SUCCESS) {
		smtl_log("%s: vkCreateDevice -> %d", SWEET_VK_TAG, result);
		return -1;
	}

	get_device_proc = (PFN_vkGetDeviceProcAddr)
	    vk_get(vk->gipa, vk->instance, "vkGetDeviceProcAddr");
#define GET_DEV(field, name) do { \
	vk->field = (PFN_vk##field)get_device_proc(vk->dev, name); \
	if (vk->field == NULL) { smtl_log("%s: missing %s", SWEET_VK_TAG, name); return -1; } \
} while (0)
#define GET_DEV_AS(field, type, name) do { \
	vk->field = (type)get_device_proc(vk->dev, name); \
	if (vk->field == NULL) { smtl_log("%s: missing %s", SWEET_VK_TAG, name); return -1; } \
} while (0)
	GET_DEV(CreateBuffer, "vkCreateBuffer");
	GET_DEV(DestroyBuffer, "vkDestroyBuffer");
	GET_DEV(GetBufferMemoryRequirements, "vkGetBufferMemoryRequirements");
	GET_DEV(AllocateMemory, "vkAllocateMemory");
	GET_DEV(FreeMemory, "vkFreeMemory");
	GET_DEV(BindBufferMemory, "vkBindBufferMemory");
	GET_DEV(MapMemory, "vkMapMemory");
	GET_DEV(UnmapMemory, "vkUnmapMemory");
	GET_DEV(InvalidateMappedMemoryRanges, "vkInvalidateMappedMemoryRanges");
	mem_real_alloc = vk->AllocateMemory;
	mem_real_free = vk->FreeMemory;
	vk->AllocateMemory = mem_count_alloc;
	vk->FreeMemory = mem_count_free;
	GET_DEV(AllocateCommandBuffers, "vkAllocateCommandBuffers");
	GET_DEV(FreeCommandBuffers, "vkFreeCommandBuffers");
	GET_DEV(BeginCommandBuffer, "vkBeginCommandBuffer");
	GET_DEV(EndCommandBuffer, "vkEndCommandBuffer");
	GET_DEV(CmdFillBuffer, "vkCmdFillBuffer");
	GET_DEV(CmdCopyBuffer, "vkCmdCopyBuffer");
	GET_DEV(QueueSubmit, "vkQueueSubmit");
	GET_DEV(CreateShaderModule, "vkCreateShaderModule");
	GET_DEV(CreateDescriptorSetLayout, "vkCreateDescriptorSetLayout");
	GET_DEV(CreatePipelineLayout, "vkCreatePipelineLayout");
	GET_DEV(CreateComputePipelines, "vkCreateComputePipelines");
	GET_DEV(CreateDescriptorPool, "vkCreateDescriptorPool");
	GET_DEV(AllocateDescriptorSets, "vkAllocateDescriptorSets");
	GET_DEV(UpdateDescriptorSets, "vkUpdateDescriptorSets");
	GET_DEV(CmdBindPipeline, "vkCmdBindPipeline");
	GET_DEV(CmdBindDescriptorSets, "vkCmdBindDescriptorSets");
	GET_DEV(CmdDispatch, "vkCmdDispatch");
	GET_DEV(CreateImage, "vkCreateImage");
	GET_DEV(GetImageMemoryRequirements, "vkGetImageMemoryRequirements");
	GET_DEV(BindImageMemory, "vkBindImageMemory");
	GET_DEV(CreateImageView, "vkCreateImageView");
	GET_DEV(CreateRenderPass, "vkCreateRenderPass");
	GET_DEV(CreateFramebuffer, "vkCreateFramebuffer");
	GET_DEV(CreateGraphicsPipelines, "vkCreateGraphicsPipelines");
	GET_DEV(CmdBeginRenderPass, "vkCmdBeginRenderPass");
	GET_DEV(CmdEndRenderPass, "vkCmdEndRenderPass");
	GET_DEV(CmdDraw, "vkCmdDraw");
	GET_DEV(CmdDrawIndexed, "vkCmdDrawIndexed");
	GET_DEV(CmdBindVertexBuffers, "vkCmdBindVertexBuffers");
	GET_DEV(CmdBindIndexBuffer, "vkCmdBindIndexBuffer");
	GET_DEV(CmdPushConstants, "vkCmdPushConstants");
	GET_DEV(CmdSetViewport, "vkCmdSetViewport");
	GET_DEV(CmdSetScissor, "vkCmdSetScissor");
	GET_DEV_AS(CreateFramebuffer2, PFN_vkCreateFramebuffer, "vkCreateFramebuffer");
	GET_DEV(CreateSampler, "vkCreateSampler");
	GET_DEV(CmdCopyImageToBuffer, "vkCmdCopyImageToBuffer");
	GET_DEV(CmdCopyImage, "vkCmdCopyImage");
	GET_DEV(CmdBlitImage, "vkCmdBlitImage");
	GET_DEV(CmdCopyBufferToImage, "vkCmdCopyBufferToImage");
	GET_DEV(CmdPipelineBarrier, "vkCmdPipelineBarrier");
	{
		PFN_vkResetCommandPool rp = (PFN_vkResetCommandPool)get_device_proc(vk->dev, "vkResetCommandPool");
		vk->ResetCommandPool = rp;
	}
	GET_DEV(CmdClearColorImage, "vkCmdClearColorImage");
	GET_DEV(QueueWaitIdle, "vkQueueWaitIdle");
	vk->CreateFence = (PFN_vkCreateFence)get_device_proc(vk->dev, "vkCreateFence");
	vk->ResetFences = (PFN_vkResetFences)get_device_proc(vk->dev, "vkResetFences");
	vk->GetFenceStatus = (PFN_vkGetFenceStatus)get_device_proc(vk->dev, "vkGetFenceStatus");
	vk->WaitForFences = (PFN_vkWaitForFences)get_device_proc(vk->dev, "vkWaitForFences");
	vk->CreateCommandPool = (PFN_vkCreateCommandPool)get_device_proc(vk->dev, "vkCreateCommandPool");
	vk->CreateQueryPool = (PFN_vkCreateQueryPool)get_device_proc(vk->dev, "vkCreateQueryPool");
	vk->CmdResetQueryPool = (PFN_vkCmdResetQueryPool)get_device_proc(vk->dev, "vkCmdResetQueryPool");
	vk->CmdWriteTimestamp = (PFN_vkCmdWriteTimestamp)get_device_proc(vk->dev, "vkCmdWriteTimestamp");
	vk->GetQueryPoolResults = (PFN_vkGetQueryPoolResults)get_device_proc(vk->dev, "vkGetQueryPoolResults");
#undef GET_DEV

	create_pool = (PFN_vkCreateCommandPool)get_device_proc(vk->dev,
	    "vkCreateCommandPool");
	if (create_pool == NULL) {
		return -1;
	}
	pool_info.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
	pool_info.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
	pool_info.queueFamilyIndex = vk->qfam;
	result = create_pool(vk->dev, &pool_info, NULL, &vk->pool);
	if (result != VK_SUCCESS) {
		smtl_log("%s: vkCreateCommandPool -> %d", SWEET_VK_TAG, result);
		return -1;
	}
	{
		PFN_vkGetDeviceQueue get_queue = (PFN_vkGetDeviceQueue)
		    get_device_proc(vk->dev, "vkGetDeviceQueue");
		VkCommandBufferAllocateInfo ai = { 0 };

		if (get_queue == NULL) {
			return -1;
		}
		get_queue(vk->dev, vk->qfam, 0, &vk->queue);
		ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
		ai.commandPool = vk->pool;
		ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
		ai.commandBufferCount = SWEET_VK_CMDS;
		if (vk->AllocateCommandBuffers(vk->dev, &ai, vk->cmds) != VK_SUCCESS) {
			return -1;
		}
	}
	return 0;
}

/*
 * Small buffers share memory: the kernel's Mali client holds at most SWEET_MALI_MAX_BOS (1024) buffer objects per
 * process (xnu patch 0105), one per vkAllocateMemory, and CA keeps more small MTLBuffers alive than that (run
 * cycle-20261218T061058Z: handle 1024 reached at ~790 MiB mapped in total, then every allocation failed and the
 * USB log drowned in the errors). A buffer of at most 256 KiB takes a slot of its power-of-two class (16 KiB up)
 * in a chunk of 64 slots; the chunk's memory is mapped once and never freed. Its VkDeviceMemory handle is not
 * handed out (mem stays VK_NULL_HANDLE): the slot is found again by the VkBuffer when it is destroyed.
 * Small textures (at most 256 KiB) take slots too, in chunks of their own memory type:
 * backboardd held 973 objects (381 MiB) after the App Library and the clock widget and every later texture
 * failed (run cycle-20261218T122921Z, the screen froze); most of them were small layer textures.
 */
#define SLAB_CLASSES 5		/* 16, 32, 64, 128, 256 KiB */
#define SLAB_MIN_SHIFT 14
#define SLAB_SLOTS 64
#define SLAB_CHUNKS 64		/* per class */
#define SLAB_HASH 32768		/* live slab buffers, open addressing by VkBuffer */

struct slab_chunk {
	VkDeviceMemory mem;
	uint8_t *map;
	uint64_t used;
};
/* kind 0: buffers (host-visible); kind 1: images (device-local, one memory type); both mapped */
static struct slab_chunk slab_chunk[2][SLAB_CLASSES][SLAB_CHUNKS];
static unsigned slab_chunks[2][SLAB_CLASSES];
static uint32_t slab_image_type = UINT32_MAX;
static struct {
	uint64_t key;		/* the VkBuffer or VkImage; 0: empty; 1: deleted */
	uint16_t kind, cls, chunk, slot;
} slab_live[SLAB_HASH];
static unsigned slab_live_count;

static unsigned
slab_hash(uint64_t x)
{

	x ^= x >> 29;
	x *= 0xbf58476d1ce4e5b9ull;
	x ^= x >> 32;
	return (unsigned)(x & (SLAB_HASH - 1));
}

static int
slab_alloc_chunk(struct sweet_vk *vk, unsigned kind, unsigned cls, uint32_t type, struct slab_chunk *c)
{
	VkMemoryAllocateInfo mai = { 0 };
	VkMemoryAllocateFlagsInfo flags = { 0 };
	void *map = NULL;

	mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
	mai.allocationSize = (VkDeviceSize)SLAB_SLOTS << (SLAB_MIN_SHIFT + cls);
	mai.memoryTypeIndex = type;
	if (vk->bda && kind == 0) {
		flags.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO;
		flags.flags = VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT;
		mai.pNext = &flags;
	}
	if (vk->AllocateMemory(vk->dev, &mai, NULL, &c->mem) != VK_SUCCESS) {
		c->mem = VK_NULL_HANDLE;
		return -1;
	}
	/* image chunks are mapped too, though SweetMetal never writes them: PanVK zeroes an image's CRC state at bind
	 * through the memory's host mapping, and without one it maps the BO for the moment, which crashed backboardd
	 * at the first slab image bound past the chunk's start (run cycle-20261218T123742Z, SIGSEGV in memset right
	 * after tex_create; mesa src/panfrost/vulkan/panvk_image.c panvk_image_plane_bind_mem) */
	if (vk->MapMemory(vk->dev, c->mem, 0, VK_WHOLE_SIZE, 0, &map) != VK_SUCCESS) {
		vk->FreeMemory(vk->dev, c->mem, NULL);
		c->mem = VK_NULL_HANDLE;
		return -1;
	}
	c->map = map;
	c->used = 0;
	return 0;
}

/* 0: the buffer (kind 0) or image (kind 1) is bound into a slab slot; 1: not a slab size (or no room): use an
 * object of its own */
static int
slab_bind_kind(struct sweet_vk *vk, unsigned kind, uint64_t key, const VkMemoryRequirements *req, uint32_t type,
    void **out_map)
{
	unsigned cls, k, ci, slot, h;
	struct slab_chunk *c = NULL;
	VkDeviceSize off;
	VkResult r;

	if (req->size > ((VkDeviceSize)1 << (SLAB_MIN_SHIFT + SLAB_CLASSES - 1)) ||
	    req->alignment > ((VkDeviceSize)1 << SLAB_MIN_SHIFT) || slab_live_count >= SLAB_HASH / 2) {
		return 1;
	}
	if (kind == 1) {	/* image chunks hold one memory type: the first image's */
		if (slab_image_type == UINT32_MAX) {
			slab_image_type = type;
		}
		if (type != slab_image_type) {
			return 1;
		}
	}
	for (cls = 0; ((VkDeviceSize)1 << (SLAB_MIN_SHIFT + cls)) < req->size; cls++) {
	}
	for (ci = 0; ci < slab_chunks[kind][cls]; ci++) {
		if (slab_chunk[kind][cls][ci].used != ~0ull) {
			c = &slab_chunk[kind][cls][ci];
			break;
		}
	}
	if (c == NULL) {
		if (slab_chunks[kind][cls] >= SLAB_CHUNKS) {
			return 1;
		}
		ci = slab_chunks[kind][cls];
		c = &slab_chunk[kind][cls][ci];
		if (slab_alloc_chunk(vk, kind, cls, type, c) != 0) {
			return 1;
		}
		slab_chunks[kind][cls]++;
	}
	for (slot = 0; slot < SLAB_SLOTS && (c->used & (1ull << slot)); slot++) {
	}
	off = (VkDeviceSize)slot << (SLAB_MIN_SHIFT + cls);
	r = kind == 0 ? vk->BindBufferMemory(vk->dev, (VkBuffer)(uintptr_t)key, c->mem, off) :
	    vk->BindImageMemory(vk->dev, (VkImage)(uintptr_t)key, c->mem, off);
	if (r != VK_SUCCESS) {
		return 1;
	}
	c->used |= 1ull << slot;
	for (h = slab_hash(key), k = 0; k < SLAB_HASH; k++, h = (h + 1) & (SLAB_HASH - 1)) {
		if (slab_live[h].key == 0 || slab_live[h].key == 1) {
			slab_live[h].key = key;
			slab_live[h].kind = (uint16_t)kind;
			slab_live[h].cls = (uint16_t)cls;
			slab_live[h].chunk = (uint16_t)ci;
			slab_live[h].slot = (uint16_t)slot;
			slab_live_count++;
			break;
		}
	}
	if (out_map != NULL) {
		*out_map = c->map != NULL ? c->map + (size_t)off : NULL;
	}
	return 0;
}

static int
slab_bind(struct sweet_vk *vk, VkBuffer buf, const VkMemoryRequirements *req, uint32_t type, void **out_map)
{
	return slab_bind_kind(vk, 0, (uint64_t)(uintptr_t)buf, req, type, out_map);
}

/* 1: the buffer or image was in a slab and its slot is free again */
static int
slab_release_key(uint64_t key)
{
	unsigned h, k;

	if (slab_live_count == 0 || key <= 1) {
		return 0;
	}
	for (h = slab_hash(key), k = 0; k < SLAB_HASH && slab_live[h].key != 0;
	    k++, h = (h + 1) & (SLAB_HASH - 1)) {
		if (slab_live[h].key == key) {
			slab_chunk[slab_live[h].kind][slab_live[h].cls][slab_live[h].chunk].used &=
			    ~(1ull << slab_live[h].slot);
			slab_live[h].key = 1;
			slab_live_count--;
			return 1;
		}
	}
	return 0;
}

static int
slab_release(VkBuffer buf)
{
	return slab_release_key((uint64_t)(uintptr_t)buf);
}

static int
sweet_vk_buffer_create_unlocked(struct sweet_vk *vk, VkDeviceSize size, VkBuffer *buf,
    VkDeviceMemory *mem, void **out_map)
{
	VkBufferCreateInfo bci = { 0 };
	VkMemoryRequirements req;
	VkMemoryAllocateInfo mai = { 0 };
	VkResult result;
	uint32_t type;

	bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
	bci.size = size;
	bci.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT |
	    VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
	if (vk->bda) {	/* M5: CA's shaders read buffers through their 64-bit device address */
		bci.usage |= VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
	}
	bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
	result = vk->CreateBuffer(vk->dev, &bci, NULL, buf);
	if (result != VK_SUCCESS) {
		smtl_log("%s: vkCreateBuffer(%llu) -> %d", SWEET_VK_TAG,
		    (unsigned long long)size, result);
		return -1;
	}
	vk->GetBufferMemoryRequirements(vk->dev, *buf, &req);
	if (vk_memory_type(vk, req.memoryTypeBits,
	    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
	    &type) != 0) {
		smtl_log("%s: no host-visible coherent memory type", SWEET_VK_TAG);
		return -1;
	}
	*mem = VK_NULL_HANDLE;
	if (slab_bind(vk, *buf, &req, type, out_map) == 0) {
		return 0;
	}
	mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
	mai.allocationSize = req.size;
	mai.memoryTypeIndex = type;
	{
		VkMemoryAllocateFlagsInfo flags = { 0 };

		if (vk->bda) {
			flags.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO;
			flags.flags = VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT;
			mai.pNext = &flags;
		}
		result = vk->AllocateMemory(vk->dev, &mai, NULL, mem);
	}
	if (result != VK_SUCCESS) {
		smtl_log("%s: vkAllocateMemory -> %d", SWEET_VK_TAG, result);
		return -1;
	}
	result = vk->BindBufferMemory(vk->dev, *buf, *mem, 0);
	if (result != VK_SUCCESS) {
		smtl_log("%s: vkBindBufferMemory -> %d", SWEET_VK_TAG, result);
		return -1;
	}
	if (vk->MapMemory(vk->dev, *mem, 0, VK_WHOLE_SIZE, 0, out_map) != VK_SUCCESS) {
		smtl_log("%s: vkMapMemory failed", SWEET_VK_TAG);
		return -1;
	}
	return 0;
}

static void
sweet_vk_buffer_destroy_unlocked(struct sweet_vk *vk, VkBuffer buf, VkDeviceMemory mem)
{
	if (buf != VK_NULL_HANDLE) {
		vk->DestroyBuffer(vk->dev, buf, NULL);
		(void)slab_release(buf);	/* a slab buffer's slot is free once the buffer is gone */
	}
	if (mem != VK_NULL_HANDLE) {
		vk->FreeMemory(vk->dev, mem, NULL);
	}
}

/* SMTL_PERF counters (see sweet_vk_perf_take); written under the device lock */
static struct sweet_vk_perf svk_perf;

static uint64_t
svk_now_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static const char *svk_entry_fn;	/* the locked entry point now running (svk_lock_from), for SMTL_PERF */

static void
svk_perf_by(const char *fn, uint64_t dt)
{
	unsigned i;

	if (fn == NULL) {
		fn = "?";
	}
	for (i = 0; i < 12 && svk_perf.by_fn[i] != NULL && svk_perf.by_fn[i] != fn; i++) {
	}
	if (i == 12) {
		i = 11;
		svk_perf.by_fn[i] = "(other)";
	} else {
		svk_perf.by_fn[i] = fn;
	}
	svk_perf.by_n[i]++;
	svk_perf.by_ns[i] += dt;
}

/*
 * SMTL_PERF_GPU: GPU timestamps around the CA draws of a batch, in normal batched operation (SMTL_PERF_DRAWS
 * submits every draw alone instead). The kernel hands Mesa no timestamp frequency (the DRM shim reports panthor
 * 1.0, without TIMESTAMP_INFO), so ticks are converted here with the CPU timebase: the kernel reports
 * gPEClockFrequencyInfo.timebase_frequency_hz as the GPU timestamp frequency (sweet_mali_csf.c csf info)
 * [guess: the Mali TIMESTAMP counter runs off the system counter; checked in the log against the submit wall time].
 */
#define SVK_TS_MAX 256
static void (*svk_ts_cb)(uint32_t, uint64_t, uint64_t);
static VkCommandBuffer svk_ts_batch;	/* the command buffer the slots below belong to */
static unsigned svk_ts_used;		/* queries written into it */
static struct { uint32_t cookie; int copy; } svk_ts_slot[SVK_TS_MAX];	/* what each query ends; slot 0 = batch start */
static unsigned long svk_ts_untimed;
/*
 * SMTL_PASS_TIME=1 (diagnostic, 2026-12-27): a timestamp after every merged render pass, the interval since the previous
 * one (its barriers, copies and the pass) summed by render area: < 0.1 Mpx, < 0.5, < 1.5, < 2.5, >= 2.5 Mpx (a full
 * 1125x2436 target). A tiler runs a pass tile by tile, so per-draw timestamps inside a merged pass say nothing; between
 * passes they do. Cookie bit 31 marks a pass, bits 0..30 its area in units of 1024 px.
 */
#define SVK_PT_BUCKETS 5
static unsigned long svk_pt_n[SVK_PT_BUCKETS];
static unsigned long long svk_pt_ns[SVK_PT_BUCKETS], svk_pt_px[SVK_PT_BUCKETS];

static int
svk_pt_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_PASS_TIME");

		on = e != NULL && *e == '1';
	}
	return on;
}

static void
svk_pt_note(uint32_t cookie, uint64_t ns)
{
	uint64_t px = (uint64_t)(cookie & 0x7fffffffu) << 10;
	unsigned b = px < 100000 ? 0 : px < 500000 ? 1 : px < 1500000 ? 2 : px < 2500000 ? 3 : 4;

	svk_pt_n[b]++;
	svk_pt_ns[b] += ns;
	svk_pt_px[b] += px;
}

void
sweet_vk_set_gpu_time_cb(void (*cb)(uint32_t cookie, uint64_t draw_ns, uint64_t copy_ns))
{
	svk_ts_cb = cb;
}

/* a new batch command buffer: reset the queries and write the start timestamp (slot 0); before any draw is recorded */
static void
svk_ts_begin(struct sweet_vk *vk, VkCommandBuffer cb)
{
	svk_ts_batch = VK_NULL_HANDLE;
	svk_ts_used = 0;
	if (cb == VK_NULL_HANDLE || (svk_ts_cb == NULL && !svk_pt_on()) || vk->CmdWriteTimestamp == NULL || vk->CmdResetQueryPool == NULL ||
	    vk->GetQueryPoolResults == NULL) {
		return;
	}
	if (vk->ts_pool == VK_NULL_HANDLE) {
		VkQueryPoolCreateInfo qi = { 0 };
		static int failed;

		if (failed || vk->CreateQueryPool == NULL) {
			return;
		}
		qi.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO;
		qi.queryType = VK_QUERY_TYPE_TIMESTAMP;
		qi.queryCount = SVK_TS_MAX;
		if (vk->CreateQueryPool(vk->dev, &qi, NULL, &vk->ts_pool) != VK_SUCCESS) {
			failed = 1;
			smtl_log("%s: SMTL_PERF_GPU: no timestamp query pool", SWEET_VK_TAG);
			return;
		}
	}
	vk->CmdResetQueryPool(cb, vk->ts_pool, 0, SVK_TS_MAX);
	vk->CmdWriteTimestamp(cb, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, vk->ts_pool, 0);
	svk_ts_slot[0].cookie = 0;
	svk_ts_slot[0].copy = 0;
	svk_ts_batch = cb;
	svk_ts_used = 1;
}

/* a timestamp after the command just recorded into cb's batch; the query index or -1 (untimed batch, batch full) */
static int
svk_ts_write(struct sweet_vk *vk, VkCommandBuffer cb, uint32_t cookie, int copy)
{
	if (svk_ts_batch != cb || svk_ts_used == 0) {
		return -1;
	}
	if (svk_ts_used >= SVK_TS_MAX) {
		svk_ts_untimed++;
		return -1;
	}
	vk->CmdWriteTimestamp(cb, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, vk->ts_pool, svk_ts_used);
	svk_ts_slot[svk_ts_used].cookie = cookie;
	svk_ts_slot[svk_ts_used].copy = copy;
	return (int)svk_ts_used++;
}

/* after cb has run (every submit waits for the queue): hand the batch's draw times to the callback */
static void
svk_ts_collect(struct sweet_vk *vk, VkCommandBuffer cb)
{
	uint64_t r[SVK_TS_MAX][2];
	static double tick_ns;
	uint64_t copy_ns = 0;

	if (svk_ts_batch != cb || svk_ts_used < 2 || (svk_ts_cb == NULL && !svk_pt_on())) {
		svk_ts_batch = VK_NULL_HANDLE;
		return;
	}
	if (tick_ns == 0) {
		mach_timebase_info_data_t tb;

		mach_timebase_info(&tb);
		tick_ns = (double)tb.numer / tb.denom;
	}
	if (vk->GetQueryPoolResults(vk->dev, vk->ts_pool, 0, svk_ts_used, sizeof(r), r, sizeof(r[0]),
	    VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT) >= 0) {
		for (unsigned i = 1; i < svk_ts_used; i++) {
			uint64_t d;

			if (!r[i][1] || !r[i - 1][1] || r[i][0] < r[i - 1][0]) {
				copy_ns = 0;
				continue;
			}
			d = (uint64_t)((r[i][0] - r[i - 1][0]) * tick_ns);
			if (svk_ts_slot[i].cookie & 0x80000000u) {
				svk_pt_note(svk_ts_slot[i].cookie, d + copy_ns);
				copy_ns = 0;
				continue;
			}
			if (svk_ts_cb == NULL) {
				continue;
			}
			if (svk_ts_slot[i].copy) {
				copy_ns += d;	/* charged to the draw whose fetch copy it was, with that draw */
				continue;
			}
			svk_ts_cb(svk_ts_slot[i].cookie, d + copy_ns, copy_ns);
			copy_ns = 0;
		}
	}
	svk_ts_batch = VK_NULL_HANDLE;
	svk_ts_used = 0;
}

/*
 * Asynchronous commit end (2026-12-26). sweet_vk_flush_async submits the commit's last batch and returns without waiting
 * (svk_defer for that one submit); the batch stays pending until svk_settle_unlocked waits for the queue. Everything that
 * reuses what a pending batch uses settles first: every non-create entry point (svk_lock_from), sweet_vk_cmd_begin_unlocked
 * (it resets the whole command pool) and sweet_vk_settle (the command buffer's completion, SweetMetal's completion queue).
 * The batch staging buffer is reused only after the settle. The panel shows a frame only after its GPU jobs completed through
 * the kernel present gate (boot-arg sweetfb_gate=1, xnu 0343/0447). Run cycle-20261226T204851Z: ~700 ms of every 2 s of
 * animation were the commit-end wait, with CoreAnimation's render lock held.
 */
static int svk_defer;
static int svk_pending;
static VkCommandBuffer svk_pending_cb = VK_NULL_HANDLE;
static void svk_perf_by(const char *fn, uint64_t dt);

/*
 * Batch slots (2026-12-26). The batch used the shared command pool, which sweet_vk_cmd_begin_unlocked resets as a whole, and one
 * staging buffer, so the next commit's first draw had to wait for the previous commit's batch (run cycle-20261226T222122Z: ~500 ms
 * of every 2 s of animation, SpringBoard hangs of 170-630 ms). A batch now records into one of SVK_SLOTS slots, each with its own
 * command pool, command buffer, staging buffer and fence; opening a batch waits only for the batch that last used its slot
 * (SVK_SLOTS batches back). gen counts a slot's uses: a ticket (slot, gen) is done once the slot's fence signaled or the slot
 * was reused. Any wait for the whole queue (svk_settle_unlocked, a synchronous submit) marks every slot done.
 * SMTL_SLOTS=0 keeps the shared pool for batches.
 */
#define SVK_SLOTS 2
#define SVK_BSTAGE_SIZE (16ull << 20)
struct svk_bst {
	VkBuffer buf;
	VkDeviceMemory mem;
	void *map;
	VkDeviceSize used;
	int failed;
};
static struct svk_slot {
	VkCommandPool pool;
	VkCommandBuffer cb;
	VkFence fence;
	int pending;		/* submitted with the fence, not seen done */
	uint64_t gen;
	struct svk_bst st;
	int broken;		/* setup failed: not used */
	volatile int waiters;	/* threads in sweet_vk_wait_ticket's fence wait (outside the lock): no reset meanwhile */
	uint64_t serial;	/* svk_serial_sub of its last submit */
	VkDescriptorPool dpool;	/* descriptor sets of its batches, reset when the slot is reused */
} svk_slot[SVK_SLOTS];
static int svk_cur = -1;	/* slot of the open batch, -1 = shared pool (or none open) */
static unsigned svk_slot_next;
static struct svk_bst svk_bstage_shared;	/* the open batch's staging when it uses the shared pool */
#define svk_bstage (*(svk_cur >= 0 ? &svk_slot[svk_cur].st : &svk_bstage_shared))
static VkFence svk_submit_fence = VK_NULL_HANDLE;	/* the fence of the next deferred submit */

/*
 * Deferred destruction (2026-12-26). Destroying a texture or buffer submitted the open batch and waited for the queue first
 * (run cycle-20261226T231053Z: 231 tex_destroy waits, 0.8 s). A destroyed object now waits in svk_zombie until every batch
 * that may use it has run: tagged with the serial of the open batch (or the last submitted one), freed once svk_serial_done
 * reaches it. Batches run in queue order, so a slot seen done completes every serial up to its own.
 */
static uint64_t svk_serial_sub, svk_serial_done;
#define SVK_ZOMBIES 4096
static struct svk_zombie {
	uint64_t tag;
	int is_tex;
	struct sweet_vk_tex t;
	VkBuffer buf;
	VkDeviceMemory mem;
} *svk_zombie;
static unsigned svk_nzombie;
static void sweet_vk_tex_destroy_unlocked(struct sweet_vk *vk, struct sweet_vk_tex *t);
static void sweet_vk_buffer_destroy_unlocked(struct sweet_vk *vk, VkBuffer buf, VkDeviceMemory mem);
static int svk_zombie_add(int is_tex, const struct sweet_vk_tex *t, VkBuffer buf, VkDeviceMemory mem);

/* old images of renamed targets (SMTL_VK_RENAME), reused for the next rename of the same size */
#define SVK_SPARES 6	/* a frame renames 1125x1344 up to 3 times (6 MB each), two batches can be in flight */
static struct sweet_vk_tex svk_spare[SVK_SPARES];
static unsigned svk_nspare;

/* a full pool lets its oldest spare go: spares of a size no longer renamed must not block the pool */
static void
svk_spare_put(struct sweet_vk *vk, const struct sweet_vk_tex *t)
{
	if (svk_nspare >= SVK_SPARES) {
		sweet_vk_tex_destroy_unlocked(vk, &svk_spare[0]);
		memmove(&svk_spare[0], &svk_spare[1], (SVK_SPARES - 1) * sizeof(svk_spare[0]));
		svk_nspare--;
	}
	svk_spare[svk_nspare++] = *t;
}

static void
svk_note_done(uint64_t serial)
{
	if (serial > svk_serial_done) {
		svk_serial_done = serial;
	}
}

static void
svk_zombies_reap(struct sweet_vk *vk)
{
	unsigned k = 0;

	if (vk == NULL) {
		return;
	}
	for (unsigned i = 0; i < svk_nzombie; i++) {
		struct svk_zombie *z = &svk_zombie[i];

		if (z->tag <= svk_serial_done) {
			if (z->is_tex == 2) {
				svk_spare_put(vk, &z->t);	/* a renamed target's old image waits for the next rename (svk_rename) */
			} else if (z->is_tex) {
				sweet_vk_tex_destroy_unlocked(vk, &z->t);
			} else {
				sweet_vk_buffer_destroy_unlocked(vk, z->buf, z->mem);
			}
		} else {
			svk_zombie[k++] = *z;
		}
	}
	svk_nzombie = k;
}

/* the whole queue has run: every slot is done, its staging free */
static void
svk_slots_all_done(void)
{
	svk_note_done(svk_serial_sub);
	for (unsigned i = 0; i < SVK_SLOTS; i++) {
		if (svk_slot[i].pending) {
			svk_slot[i].pending = 0;
			if ((int)i != svk_cur) {
				svk_slot[i].st.used = 0;
			}
		}
	}
	svk_bstage_shared.used = 0;
}

static int
sweet_vk_cmd_submit_unlocked(struct sweet_vk *vk, VkCommandBuffer cb)
{
	VkSubmitInfo submit = { 0 };
	uint64_t t0 = svk_now_ns(), dt;
	int r;

	submit.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
	submit.commandBufferCount = 1;
	submit.pCommandBuffers = &cb;
	if (vk->QueueSubmit(vk->queue, 1, &submit, svk_defer ? svk_submit_fence : VK_NULL_HANDLE) != VK_SUCCESS) {
		return -1;
	}
	if (svk_defer) {
		svk_pending = 1;
		svk_pending_cb = cb;
		svk_perf.submits++;
		return 0;
	}
	r = vk->QueueWaitIdle(vk->queue) == VK_SUCCESS ? 0 : -1;
	if (r == 0) {
		svk_pending = 0;	/* every earlier batch has run too */
		svk_pending_cb = VK_NULL_HANDLE;
		svk_slots_all_done();
		svk_zombies_reap(vk);
	}
	dt = svk_now_ns() - t0;
	if (r == 0) {
		svk_ts_collect(vk, cb);
	}
	svk_perf.submits++;
	svk_perf.submit_ns += dt;
	svk_perf_by(svk_entry_fn, dt);
	if (dt > svk_perf.submit_max_ns) {
		svk_perf.submit_max_ns = dt;
	}
	return r;
}

/*
 * CA draws batched into one command buffer: each draw was its own submit followed by vkQueueWaitIdle, 200..600
 * per 2 s and 0.3..1.0 s of them while animating (SMTL_PERF, runs cycle-20261218T161047Z and T161915Z). The draws
 * of a pass now go into svk_batch_cb and are submitted together when anything else needs the queue or the command
 * pool: any other entry point (svk_lock flushes), sweet_vk_cmd_begin_unlocked (it resets the whole pool), and
 * the points in ca_draw that destroy or reset what recorded draws still use (framebuffers, the descriptor pool, the
 * framebuffer-fetch copy). The order of commands on the queue is unchanged, so are the layout transitions.
 */
static int sweet_vk_cmd_submit_unlocked(struct sweet_vk *vk, VkCommandBuffer cb);
static struct sweet_vk *svk_batch_vk;
static VkCommandBuffer svk_batch_cb = VK_NULL_HANDLE;
static unsigned svk_batch_draws;

/*
 * Batch staging (2026-12-26): a texture upload used to submit the open draw batch, wait, then submit and wait for its own copy
 * (run cycle-20261226T202133Z: 79 uploads per 10 s, each flushing the batch, 222 ms of waits). Uploads now copy their rows into
 * this linear buffer and record the copy into the open batch, in order with the draws around it (every draw ends its render pass,
 * so none is open between draws). The buffer is reused from its start once the batch has run: the batch submit still waits for
 * the queue. An upload that does not fit takes the old path. SMTL_UPLOAD_FLUSH=1 restores the old path for every upload.
 */

static int sweet_vk_buffer_create_unlocked(struct sweet_vk *vk, VkDeviceSize size, VkBuffer *buf, VkDeviceMemory *mem,
    void **out_map);

/* a region of `size` bytes of the batch staging buffer for a copy recorded into the open batch; 0 and *off, or -1 */
static int
svk_bstage_alloc(struct sweet_vk *vk, VkDeviceSize size, VkDeviceSize *off)
{
	if (svk_bstage.failed) {
		return -1;
	}
	if (svk_bstage.buf == VK_NULL_HANDLE) {
		if (sweet_vk_buffer_create_unlocked(vk, SVK_BSTAGE_SIZE, &svk_bstage.buf, &svk_bstage.mem, &svk_bstage.map) != 0 ||
		    svk_bstage.map == NULL) {
			svk_bstage.failed = 1;
			smtl_log("%s: batch staging buffer (%llu bytes) not available, uploads keep their own submit", SWEET_VK_TAG,
			    (unsigned long long)SVK_BSTAGE_SIZE);
			return -1;
		}
	}
	if (size > SVK_BSTAGE_SIZE - svk_bstage.used) {
		return -1;
	}
	*off = svk_bstage.used;
	svk_bstage.used += (size + 255u) & ~(VkDeviceSize)255u;
	if (svk_bstage.used > SVK_BSTAGE_SIZE) {
		svk_bstage.used = SVK_BSTAGE_SIZE;
	}
	return 0;
}

/* "settle:<entry>": which entry point waited for the pending batches (perf "submits by entry"); interned, at most 32 names */
static const char *
svk_settle_key(const char *fn)
{
	static struct { const char *fn; char key[64]; } k[32];
	static unsigned n;

	if (fn == NULL) {
		return "settle:?";
	}
	for (unsigned i = 0; i < n; i++) {
		if (k[i].fn == fn) {
			return k[i].key;
		}
	}
	if (n == 32) {
		return "settle:other";
	}
	k[n].fn = fn;
	snprintf(k[n].key, sizeof(k[n].key), "settle:%s", fn);
	return k[n++].key;
}

/* wait for the pending batch (see svk_defer), hand its draw times to the callback, free the batch staging buffer */
static void
svk_settle_unlocked(struct sweet_vk *vk)
{
	uint64_t t0, dt;

	if (!svk_pending) {
		return;
	}
	t0 = svk_now_ns();
	(void)vk->QueueWaitIdle(vk->queue);
	dt = svk_now_ns() - t0;
	svk_ts_collect(vk, svk_pending_cb);
	svk_pending = 0;
	svk_pending_cb = VK_NULL_HANDLE;
	svk_slots_all_done();
	svk_zombies_reap(vk);
	svk_perf.submit_ns += dt;
	svk_perf_by(svk_settle_key(svk_entry_fn), dt);
	if (dt > svk_perf.submit_max_ns) {
		svk_perf.submit_max_ns = dt;
	}
}

static int svk_last_slot = -1;	/* slot of the last deferred batch */

static void svk_pend_close(void);

static int svk_dump_on(void);
static int svk_dump_left;
static int
svk_batch_flush_unlocked_why(unsigned why)
{
	VkCommandBuffer cb;
	struct sweet_vk *vk = svk_batch_vk;
	unsigned n = svk_batch_draws;

	svk_pend_close();	/* the open render pass of merged draws ends before the batch does */
	cb = svk_batch_cb;
	if (cb == VK_NULL_HANDLE) {
		return 0;
	}
	if (svk_dump_on()) {
		smtl_log("PASS %u batch end (why %u, %u draws)", ++sweet_vk_dump_seq, why, n);
		svk_dump_left--;
	}
	svk_batch_cb = VK_NULL_HANDLE;
	svk_batch_draws = 0;
	svk_perf.flush[why < 6 ? why : 0]++;
	svk_perf.batched += n;
	{
		int s = svk_cur;
		int dfr = svk_defer;

		if (dfr && s >= 0) {
			if (vk->ResetFences(vk->dev, 1, &svk_slot[s].fence) == VK_SUCCESS) {
				svk_submit_fence = svk_slot[s].fence;
			} else {
				dfr = svk_defer = 0;	/* no fence: submit and wait */
			}
		} else if (dfr) {
			svk_defer = 0;	/* a shared-pool batch is not left in flight: its pool is reset by the next cmd_begin */
			dfr = 0;
		}
		svk_serial_sub++;	/* this batch's serial (before the submit: a synchronous one marks it done) */
		if (vk->EndCommandBuffer(cb) != VK_SUCCESS || sweet_vk_cmd_submit_unlocked(vk, cb) != 0) {
			smtl_log("%s: batch of %u draw(s) failed to submit", SWEET_VK_TAG, n);
			svk_submit_fence = VK_NULL_HANDLE;
			svk_cur = -1;
			if (s >= 0) {
				svk_slot[s].st.used = 0;
			}
			svk_bstage_shared.used = 0;
			return -1;
		}
		svk_submit_fence = VK_NULL_HANDLE;
		svk_cur = -1;
		if (s >= 0) {
			svk_slot[s].serial = svk_serial_sub;
		}
		if (dfr) {
			svk_slot[s].pending = 1;
			svk_last_slot = s;
		} else if (s >= 0) {
			svk_slot[s].st.used = 0;	/* the submit waited for the queue */
		}
	}
	return 0;
}

/*
 * The colour format of each render pass a pipeline was created with. Every pipeline has its own VkRenderPass, so a
 * target drawn by two pipelines saw its framebuffer recreated (and the draw batch flushed) at each change of
 * pipeline: ca59 still made 0.8 submits per draw (SMTL_PERF, run cycle-20261218T163131Z). A framebuffer may be used
 * with any render pass compatible with the one it was made for (Vulkan spec, "Render Pass Compatibility": same
 * attachment count, formats and sample counts; load/store ops and layouts do not count). All of ours have one
 * single-sampled colour attachment, so equal formats are compatible.
 */
#define SVK_PASS_FORMATS 1024
static struct { VkRenderPass pass; int format, load; } svk_pass_format[SVK_PASS_FORMATS];
static unsigned svk_pass_formats;

/* load: 1 when the pass loads its attachment (VK_ATTACHMENT_LOAD_OP_LOAD): only those may carry several draws (svk_pend) */
static void
svk_pass_note(VkRenderPass pass, int format, int load)
{
	if (svk_pass_formats < SVK_PASS_FORMATS) {
		svk_pass_format[svk_pass_formats].pass = pass;
		svk_pass_format[svk_pass_formats].format = format;
		svk_pass_format[svk_pass_formats].load = load;
		svk_pass_formats++;
	}
}

static int
svk_pass_loads(VkRenderPass pass)
{
	for (unsigned i = svk_pass_formats; i-- > 0; ) {
		if (svk_pass_format[i].pass == pass) {
			return svk_pass_format[i].load;
		}
	}
	return 0;
}

/* 1 when a framebuffer made for pass a also serves pass b */
static int
svk_pass_compatible(VkRenderPass a, VkRenderPass b)
{
	int fa = -1, fb = -1;

	if (a == b) {
		return 1;
	}
	for (unsigned i = svk_pass_formats; i-- > 0 && (fa < 0 || fb < 0); ) {
		if (fa < 0 && svk_pass_format[i].pass == a) {
			fa = svk_pass_format[i].format;
		}
		if (fb < 0 && svk_pass_format[i].pass == b) {
			fb = svk_pass_format[i].format;
		}
	}
	return fa >= 0 && fa == fb;
}

static VkCommandBuffer sweet_vk_cmd_begin_unlocked(struct sweet_vk *vk);

static int
svk_slots_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_SLOTS");

		on = e == NULL || *e != '0';
	}
	return on;
}

/* set up slot s once: its pool, command buffer and fence (staging comes with its first upload) */
static int
svk_slot_setup(struct sweet_vk *vk, struct svk_slot *sl)
{
	VkCommandPoolCreateInfo pi = { 0 };
	VkCommandBufferAllocateInfo ai = { 0 };
	VkFenceCreateInfo fi = { 0 };

	if (sl->cb != VK_NULL_HANDLE) {
		return 0;
	}
	if (sl->broken || vk->CreateCommandPool == NULL || vk->CreateFence == NULL || vk->ResetFences == NULL ||
	    vk->GetFenceStatus == NULL || vk->WaitForFences == NULL || vk->ResetCommandPool == NULL) {
		sl->broken = 1;
		return -1;
	}
	pi.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
	pi.queueFamilyIndex = vk->qfam;
	fi.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
	if (vk->CreateCommandPool(vk->dev, &pi, NULL, &sl->pool) != VK_SUCCESS || vk->CreateFence(vk->dev, &fi, NULL, &sl->fence) != VK_SUCCESS) {
		sl->broken = 1;
		smtl_log("%s: batch slot setup failed, batches keep the shared pool", SWEET_VK_TAG);
		return -1;
	}
	ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
	ai.commandPool = sl->pool;
	ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
	ai.commandBufferCount = 1;
	if (vk->AllocateCommandBuffers(vk->dev, &ai, &sl->cb) != VK_SUCCESS) {
		sl->cb = VK_NULL_HANDLE;
		sl->broken = 1;
		return -1;
	}
	return 0;
}

/* open a batch in the next slot, waiting only for that slot's previous batch; the shared pool when slots are off or broken */
static VkCommandBuffer
svk_batch_begin(struct sweet_vk *vk)
{
	VkCommandBufferBeginInfo bi = { 0 };
	struct svk_slot *sl;
	unsigned s;

	if (!svk_slots_on()) {
		svk_cur = -1;
		return sweet_vk_cmd_begin_unlocked(vk);
	}
	s = svk_slot_next++ % SVK_SLOTS;
	sl = &svk_slot[s];
	if (svk_slot_setup(vk, sl) != 0) {
		svk_cur = -1;
		return sweet_vk_cmd_begin_unlocked(vk);
	}
	if (sl->pending) {
		uint64_t t0 = svk_now_ns(), dt;

		(void)vk->WaitForFences(vk->dev, 1, &sl->fence, VK_TRUE, 10000000000ull);
		dt = svk_now_ns() - t0;
		sl->pending = 0;
		svk_note_done(sl->serial);
		svk_perf.submit_ns += dt;
		svk_perf_by("slot wait", dt);
		if (svk_pending_cb == sl->cb) {
			svk_pending_cb = VK_NULL_HANDLE;
		}
	}
	svk_pending = 0;
	for (unsigned i = 0; i < SVK_SLOTS; i++) {
		svk_pending |= svk_slot[i].pending;
	}
	while (__atomic_load_n(&sl->waiters, __ATOMIC_ACQUIRE) != 0) {
		sched_yield();	/* a ticket waiter on this (signaled) fence returns at once; the fence is reset only at submit */
	}
	sl->gen++;
	sl->st.used = 0;
	svk_zombies_reap(vk);
	if (sl->dpool != VK_NULL_HANDLE) {
		static PFN_vkResetDescriptorPool rdp;

		if (rdp == NULL) {
			rdp = (PFN_vkResetDescriptorPool)vk_get(vk->gipa, vk->instance, "vkResetDescriptorPool");
		}
		if (rdp == NULL || rdp(vk->dev, sl->dpool, 0) != VK_SUCCESS) {
			sl->broken = 1;
			svk_cur = -1;
			return sweet_vk_cmd_begin_unlocked(vk);
		}
	}
	if (vk->ResetCommandPool(vk->dev, sl->pool, 0) != VK_SUCCESS) {
		sl->broken = 1;
		svk_cur = -1;
		return sweet_vk_cmd_begin_unlocked(vk);
	}
	bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
	bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
	if (vk->BeginCommandBuffer(sl->cb, &bi) != VK_SUCCESS) {
		sl->broken = 1;
		svk_cur = -1;
		return sweet_vk_cmd_begin_unlocked(vk);
	}
	svk_cur = (int)s;
	return sl->cb;
}

static VkCommandBuffer
sweet_vk_cmd_begin_unlocked(struct sweet_vk *vk)
{
	VkCommandBufferBeginInfo bi = { 0 };
	VkCommandBuffer cb;

	if (svk_batch_cb != VK_NULL_HANDLE) {
		(void)svk_batch_flush_unlocked_why(1);	/* the pool reset below would discard the batch */
	}
	svk_settle_unlocked(vk);	/* the pool reset below would also reset a pending batch's command buffer */
	svk_cur = -1;
	cb = vk->cmds[vk->cmd_next++ % SWEET_VK_CMDS];

	/*
	 * Reuse the pre-allocated command buffers and reset the whole pool: allocating/freeing one buffer per frame
	 * (and resetting only the buffer) leaked the PanVK command-pool BOs into the shim's mapping arena
	 * (~0.35 MB/frame; the panel run died with EXC_GUARD after ~300 frames). We always wait for the queue after a
	 * submit, so no buffer is in flight here.
	 */
	if (vk->ResetCommandPool == NULL || vk->ResetCommandPool(vk->dev, vk->pool, 0) != VK_SUCCESS) {
		VkCommandBufferAllocateInfo ai = { 0 };

		smtl_log("%s: reset of a reused command buffer failed", SWEET_VK_TAG);
		ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
		ai.commandPool = vk->pool;
		ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
		ai.commandBufferCount = 1;
		if (vk->AllocateCommandBuffers(vk->dev, &ai, &cb) != VK_SUCCESS) {
			return VK_NULL_HANDLE;
		}
	}
	bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
	bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
	if (vk->BeginCommandBuffer(cb, &bi) != VK_SUCCESS) {
		return VK_NULL_HANDLE;
	}
	return cb;
}


static void
sweet_vk_cmd_free_unlocked(struct sweet_vk *vk, VkCommandBuffer cb)
{
	/* the buffers are pre-allocated and reused by sweet_vk_cmd_begin; nothing to free per call */
	(void)vk;
	(void)cb;
}

static int
sweet_vk_fill_unlocked(struct sweet_vk *vk, VkBuffer dst, VkDeviceSize off, VkDeviceSize size,
    uint32_t value)
{
	VkCommandBuffer cb = sweet_vk_cmd_begin(vk);

	if (cb == VK_NULL_HANDLE) {
		return -1;
	}
	vk->CmdFillBuffer(cb, dst, off, size, value);
	if (vk->EndCommandBuffer(cb) != VK_SUCCESS) {
		return -1;
	}
	{
		int r = sweet_vk_cmd_submit(vk, cb);
		sweet_vk_cmd_free(vk, cb);
		return r;
	}
}

static int
sweet_vk_copy_unlocked(struct sweet_vk *vk, VkBuffer src, VkDeviceSize src_off, VkBuffer dst,
    VkDeviceSize dst_off, VkDeviceSize size)
{
	VkCommandBuffer cb = sweet_vk_cmd_begin(vk);
	VkBufferCopy region = { 0 };

	if (cb == VK_NULL_HANDLE) {
		return -1;
	}
	region.srcOffset = src_off;
	region.dstOffset = dst_off;
	region.size = size;
	vk->CmdCopyBuffer(cb, src, dst, 1, &region);
	if (vk->EndCommandBuffer(cb) != VK_SUCCESS) {
		return -1;
	}
	{
		int r = sweet_vk_cmd_submit(vk, cb);
		sweet_vk_cmd_free(vk, cb);
		return r;
	}
}

static int
sweet_vk_compute_create_unlocked(struct sweet_vk *vk, const uint32_t *spv, size_t bytes,
    struct sweet_vk_compute *c)
{
	VkShaderModuleCreateInfo smci = { 0 };
	VkDescriptorSetLayoutBinding binding = { 0 };
	VkDescriptorSetLayoutCreateInfo dslci = { 0 };
	VkPipelineLayoutCreateInfo plci = { 0 };
	VkPipelineShaderStageCreateInfo stage = { 0 };
	VkComputePipelineCreateInfo cpci = { 0 };
	VkDescriptorPoolSize size = { 0 };
	VkDescriptorPoolCreateInfo dpci = { 0 };
	VkDescriptorSetAllocateInfo dsai = { 0 };
	VkResult result;

	memset(c, 0, sizeof(*c));
	smci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
	smci.codeSize = bytes;
	smci.pCode = spv;
	result = vk->CreateShaderModule(vk->dev, &smci, NULL, &c->module);
	if (result != VK_SUCCESS) {
		smtl_log("SWEET VK: vkCreateShaderModule -> %d", result);
		return -1;
	}
	binding.binding = 0;
	binding.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
	binding.descriptorCount = 1;
	binding.stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
	dslci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
	dslci.bindingCount = 1;
	dslci.pBindings = &binding;
	result = vk->CreateDescriptorSetLayout(vk->dev, &dslci, NULL, &c->set_layout);
	if (result != VK_SUCCESS) {
		return -1;
	}
	plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
	plci.setLayoutCount = 1;
	plci.pSetLayouts = &c->set_layout;
	result = vk->CreatePipelineLayout(vk->dev, &plci, NULL, &c->pipe_layout);
	if (result != VK_SUCCESS) {
		return -1;
	}
	stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
	stage.module = c->module;
	stage.pName = "main";
	cpci.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
	cpci.stage = stage;
	cpci.layout = c->pipe_layout;
	result = vk->CreateComputePipelines(vk->dev, VK_NULL_HANDLE, 1, &cpci, NULL,
	    &c->pipeline);
	if (result != VK_SUCCESS) {
		smtl_log("SWEET VK: vkCreateComputePipelines -> %d", result);
		return -1;
	}
	size.type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
	size.descriptorCount = 1;
	dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
	dpci.maxSets = 1;
	dpci.poolSizeCount = 1;
	dpci.pPoolSizes = &size;
	result = vk->CreateDescriptorPool(vk->dev, &dpci, NULL, &c->pool);
	if (result != VK_SUCCESS) {
		return -1;
	}
	dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
	dsai.descriptorPool = c->pool;
	dsai.descriptorSetCount = 1;
	dsai.pSetLayouts = &c->set_layout;
	result = vk->AllocateDescriptorSets(vk->dev, &dsai, &c->set);
	if (result != VK_SUCCESS) {
		return -1;
	}
	return 0;
}

static int
sweet_vk_compute_bind_unlocked(struct sweet_vk *vk, struct sweet_vk_compute *c, VkBuffer buf)
{
	VkDescriptorBufferInfo info = { 0 };
	VkWriteDescriptorSet write = { 0 };

	info.buffer = buf;
	info.offset = 0;
	info.range = VK_WHOLE_SIZE;
	write.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	write.dstSet = c->set;
	write.dstBinding = 0;
	write.descriptorCount = 1;
	write.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
	write.pBufferInfo = &info;
	vk->UpdateDescriptorSets(vk->dev, 1, &write, 0, NULL);
	return 0;
}

static int
sweet_vk_compute_run_unlocked(struct sweet_vk *vk, struct sweet_vk_compute *c, uint32_t gx,
    uint32_t gy, uint32_t gz)
{
	VkCommandBuffer cb = sweet_vk_cmd_begin(vk);
	int r;

	if (cb == VK_NULL_HANDLE) {
		return -1;
	}
	vk->CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, c->pipeline);
	vk->CmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, c->pipe_layout,
	    0, 1, &c->set, 0, NULL);
	vk->CmdDispatch(cb, gx, gy, gz);
	if (vk->EndCommandBuffer(cb) != VK_SUCCESS) {
		return -1;
	}
	r = sweet_vk_cmd_submit(vk, cb);
	sweet_vk_cmd_free(vk, cb);
	return r;
}

/*
 * Reusable render target: image, view, render pass, framebuffer, pipeline and the readback buffer are created
 * once per size and reused. The M4b-2 panel animation (run cycle-20261206T192612Z) allocated a fresh 1440x3120
 * image + readback per frame (18 MB each, every boNew page zeroed and flushed), which stuttered the UI, tore
 * the panel and grew the shim's mapping arena past 15 GB until the process died with EXC_GUARD.
 */
#define SWEET_RT_MAX 4
struct sweet_rt {
	uint32_t w, h;
	VkImage image;
	VkDeviceMemory image_mem;
	VkImageView view;
	VkRenderPass pass;
	VkFramebuffer fb;
	VkPipelineLayout layout;
	VkPipeline pipeline;
	VkBuffer readback;
	VkDeviceMemory readback_mem;
	void *readback_map;
};
static struct sweet_rt sweet_rts[SWEET_RT_MAX];
static unsigned sweet_rt_next;

static struct sweet_rt *
sweet_rt_get(struct sweet_vk *vk, uint32_t width, uint32_t height,
    const uint32_t *vert_spv, size_t vert_bytes, const uint32_t *frag_spv, size_t frag_bytes)
{
	struct sweet_rt *rt;
	VkImageCreateInfo ici = { 0 };
	VkMemoryRequirements req;
	VkMemoryAllocateInfo mai = { 0 };
	VkImageViewCreateInfo ivci = { 0 };
	VkAttachmentDescription att = { 0 };
	VkAttachmentReference att_ref = { 0 };
	VkSubpassDescription sub = { 0 };
	VkRenderPassCreateInfo rpci = { 0 };
	VkFramebufferCreateInfo fbci = { 0 };
	VkShaderModuleCreateInfo smci = { 0 };
	VkPipelineShaderStageCreateInfo stages[2] = { { 0 } };
	VkPipelineVertexInputStateCreateInfo vi = { 0 };
	VkPipelineInputAssemblyStateCreateInfo ia = { 0 };
	VkViewport viewport = { 0 };
	VkRect2D scissor = { { 0, 0 }, { 0, 0 } };
	VkPipelineViewportStateCreateInfo vp = { 0 };
	VkPipelineRasterizationStateCreateInfo rs = { 0 };
	VkPipelineMultisampleStateCreateInfo ms = { 0 };
	VkPipelineColorBlendAttachmentState cba = { 0 };
	VkPipelineColorBlendStateCreateInfo cb = { 0 };
	VkPipelineLayoutCreateInfo plci = { 0 };
	VkGraphicsPipelineCreateInfo gpci = { 0 };
	VkShaderModule vert = VK_NULL_HANDLE;
	VkShaderModule frag = VK_NULL_HANDLE;
	VkDeviceSize bytes = (VkDeviceSize)width * height * 4;
	uint32_t type;

	for (unsigned i = 0; i < SWEET_RT_MAX; i++) {
		if (sweet_rts[i].image != VK_NULL_HANDLE && sweet_rts[i].w == width && sweet_rts[i].h == height) {
			return &sweet_rts[i];
		}
	}
	rt = &sweet_rts[sweet_rt_next++ % SWEET_RT_MAX];
	if (rt->image != VK_NULL_HANDLE) {
		return rt;	/* one size per process in this stage; reuse the slot as is */
	}
	memset(rt, 0, sizeof(*rt));
	rt->w = width;
	rt->h = height;

	ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
	ici.imageType = VK_IMAGE_TYPE_2D;
	ici.format = VK_FORMAT_R8G8B8A8_UNORM;
	ici.extent.width = width;
	ici.extent.height = height;
	ici.extent.depth = 1;
	ici.mipLevels = 1;
	ici.arrayLayers = 1;
	ici.samples = VK_SAMPLE_COUNT_1_BIT;
	ici.tiling = VK_IMAGE_TILING_OPTIMAL;
	ici.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
	ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
	ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
	if (vk->CreateImage(vk->dev, &ici, NULL, &rt->image) != VK_SUCCESS) {
		goto fail;
	}
	vk->GetImageMemoryRequirements(vk->dev, rt->image, &req);
	if (vk_memory_type(vk, req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, &type) != 0 &&
	    vk_memory_type(vk, req.memoryTypeBits, 0, &type) != 0) {
		goto fail;
	}
	mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
	mai.allocationSize = req.size;
	mai.memoryTypeIndex = type;
	if (vk->AllocateMemory(vk->dev, &mai, NULL, &rt->image_mem) != VK_SUCCESS ||
	    vk->BindImageMemory(vk->dev, rt->image, rt->image_mem, 0) != VK_SUCCESS) {
		goto fail;
	}
	ivci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
	ivci.image = rt->image;
	ivci.viewType = VK_IMAGE_VIEW_TYPE_2D;
	ivci.format = VK_FORMAT_R8G8B8A8_UNORM;
	ivci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	ivci.subresourceRange.levelCount = 1;
	ivci.subresourceRange.layerCount = 1;
	if (vk->CreateImageView(vk->dev, &ivci, NULL, &rt->view) != VK_SUCCESS) {
		goto fail;
	}

	att.format = VK_FORMAT_R8G8B8A8_UNORM;
	att.samples = VK_SAMPLE_COUNT_1_BIT;
	att.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
	att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
	att.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
	att.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
	att.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
	att.finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
	att_ref.attachment = 0;
	att_ref.layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
	sub.colorAttachmentCount = 1;
	sub.pColorAttachments = &att_ref;
	rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
	rpci.attachmentCount = 1;
	rpci.pAttachments = &att;
	rpci.subpassCount = 1;
	rpci.pSubpasses = &sub;
	if (vk->CreateRenderPass(vk->dev, &rpci, NULL, &rt->pass) != VK_SUCCESS) {
		goto fail;
	}
	fbci.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
	fbci.renderPass = rt->pass;
	fbci.attachmentCount = 1;
	fbci.pAttachments = &rt->view;
	fbci.width = width;
	fbci.height = height;
	fbci.layers = 1;
	if (vk->CreateFramebuffer(vk->dev, &fbci, NULL, &rt->fb) != VK_SUCCESS) {
		goto fail;
	}

	smci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
	smci.codeSize = vert_bytes;
	smci.pCode = vert_spv;
	if (vk->CreateShaderModule(vk->dev, &smci, NULL, &vert) != VK_SUCCESS) {
		goto fail;
	}
	smci.codeSize = frag_bytes;
	smci.pCode = frag_spv;
	if (vk->CreateShaderModule(vk->dev, &smci, NULL, &frag) != VK_SUCCESS) {
		goto fail;
	}
	stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
	stages[0].module = vert;
	stages[0].pName = "main";
	stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
	stages[1].module = frag;
	stages[1].pName = "main";
	vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
	ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
	ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
	/*
	 * Metal's clip space has +Y up, Vulkan's has +Y down: a negative viewport height flips the screen-space
	 * Y, which is what Metal semantics need (the M4b-2 demo showed the triangle apex at the bottom).
	 */
	viewport.x = 0.0f;
	viewport.y = (float)height;
	viewport.width = (float)width;
	viewport.height = -(float)height;
	viewport.maxDepth = 1.0f;
	scissor.extent.width = width;
	scissor.extent.height = height;
	vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
	vp.viewportCount = 1;
	vp.pViewports = &viewport;
	vp.scissorCount = 1;
	vp.pScissors = &scissor;
	rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
	rs.polygonMode = VK_POLYGON_MODE_FILL;
	rs.cullMode = VK_CULL_MODE_NONE;
	rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
	rs.lineWidth = 1.0f;
	ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
	ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
	cba.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
	    VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
	cb.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
	cb.attachmentCount = 1;
	cb.pAttachments = &cba;
	plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
	if (vk->CreatePipelineLayout(vk->dev, &plci, NULL, &rt->layout) != VK_SUCCESS) {
		goto fail;
	}
	gpci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
	gpci.stageCount = 2;
	gpci.pStages = stages;
	gpci.pVertexInputState = &vi;
	gpci.pInputAssemblyState = &ia;
	gpci.pViewportState = &vp;
	gpci.pRasterizationState = &rs;
	gpci.pMultisampleState = &ms;
	gpci.pColorBlendState = &cb;
	gpci.layout = rt->layout;
	gpci.renderPass = rt->pass;
	gpci.subpass = 0;
	if (vk->CreateGraphicsPipelines(vk->dev, VK_NULL_HANDLE, 1, &gpci, NULL,
	    &rt->pipeline) != VK_SUCCESS) {
		goto fail;
	}
	if (sweet_vk_buffer_create(vk, bytes, &rt->readback, &rt->readback_mem, &rt->readback_map) != 0) {
		goto fail;
	}
	if (vert != VK_NULL_HANDLE) {
		PFN_vkDestroyShaderModule d = (PFN_vkDestroyShaderModule)vk_get(vk->gipa, vk->instance, "vkDestroyShaderModule");
		if (d != NULL) d(vk->dev, vert, NULL);
	}
	if (frag != VK_NULL_HANDLE) {
		PFN_vkDestroyShaderModule d = (PFN_vkDestroyShaderModule)vk_get(vk->gipa, vk->instance, "vkDestroyShaderModule");
		if (d != NULL) d(vk->dev, frag, NULL);
	}
	return rt;

fail:
	if (vert != VK_NULL_HANDLE) {
		PFN_vkDestroyShaderModule d = (PFN_vkDestroyShaderModule)vk_get(vk->gipa, vk->instance, "vkDestroyShaderModule");
		if (d != NULL) d(vk->dev, vert, NULL);
	}
	if (frag != VK_NULL_HANDLE) {
		PFN_vkDestroyShaderModule d = (PFN_vkDestroyShaderModule)vk_get(vk->gipa, vk->instance, "vkDestroyShaderModule");
		if (d != NULL) d(vk->dev, frag, NULL);
	}
	smtl_log("SWEET VK: render target %ux%u failed", width, height);
	return NULL;
}

static int
sweet_vk_triangle_unlocked(struct sweet_vk *vk, uint32_t width, uint32_t height,
    const uint32_t *vert_spv, size_t vert_bytes, const uint32_t *frag_spv, size_t frag_bytes,
    const float clear[4], int draw, void **pixels)
{
	struct sweet_rt *rt = sweet_rt_get(vk, width, height, vert_spv, vert_bytes, frag_spv, frag_bytes);
	VkCommandBuffer cmd;
	VkRenderPassBeginInfo rpbi = { 0 };
	VkClearValue clear_value = { 0 };
	VkBufferImageCopy region = { 0 };
	VkDeviceSize bytes = (VkDeviceSize)width * height * 4;

	if (rt == NULL) {
		return -1;
	}
	cmd = sweet_vk_cmd_begin(vk);
	if (cmd == VK_NULL_HANDLE) {
		return -1;
	}
	clear_value.color.float32[0] = clear[0];
	clear_value.color.float32[1] = clear[1];
	clear_value.color.float32[2] = clear[2];
	clear_value.color.float32[3] = clear[3];
	rpbi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
	rpbi.renderPass = rt->pass;
	rpbi.framebuffer = rt->fb;
	rpbi.renderArea.extent.width = width;
	rpbi.renderArea.extent.height = height;
	rpbi.clearValueCount = 1;
	rpbi.pClearValues = &clear_value;
	vk->CmdBeginRenderPass(cmd, &rpbi, VK_SUBPASS_CONTENTS_INLINE);
	if (draw) {
		vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, rt->pipeline);
		vk->CmdDraw(cmd, 3, 1, 0, 0);
	}
	vk->CmdEndRenderPass(cmd);
	/*
	 * Submit the render pass on its own and wait: in one command buffer the image->buffer copy (compute
	 * subqueue) overtook the fragment job and read a half-written image (runs cycle-20261206T154734Z /
	 * ...160330Z).
	 */
	if (vk->EndCommandBuffer(cmd) != VK_SUCCESS || sweet_vk_cmd_submit(vk, cmd) != 0) {
		sweet_vk_cmd_free(vk, cmd);
		return -1;
	}
	sweet_vk_cmd_free(vk, cmd);
	cmd = sweet_vk_cmd_begin(vk);
	if (cmd == VK_NULL_HANDLE) {
		return -1;
	}
	{
		VkImageMemoryBarrier b = { 0 };

		b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
		b.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
		b.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
		b.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
		b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
		b.image = rt->image;
		b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
		b.subresourceRange.levelCount = 1;
		b.subresourceRange.layerCount = 1;
		b.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
		b.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
		vk->CmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
		    0, NULL, 0, NULL, 1, &b);
	}
	region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	region.imageSubresource.layerCount = 1;
	region.imageExtent.width = width;
	region.imageExtent.height = height;
	region.imageExtent.depth = 1;
	vk->CmdCopyImageToBuffer(cmd, rt->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
	    rt->readback, 1, &region);
	if (vk->EndCommandBuffer(cmd) != VK_SUCCESS || sweet_vk_cmd_submit(vk, cmd) != 0) {
		sweet_vk_cmd_free(vk, cmd);
		return -1;
	}
	sweet_vk_cmd_free(vk, cmd);
	*pixels = malloc(bytes);
	if (*pixels == NULL) {
		return -1;
	}
	memcpy(*pixels, rt->readback_map, bytes);
	{
		const uint8_t *px = (const uint8_t *)*pixels;
		size_t centre = ((size_t)(height / 2) * width + width / 2) * 4;

		smtl_log("SWEET VK: triangle pixels %ux%u: corner %u,%u,%u,%u centre %u,%u,%u,%u (reused target)", width, height,
		    px[0], px[1], px[2], px[3], px[centre], px[centre + 1], px[centre + 2], px[centre + 3]);
	}
	return 0;
}

static int
sweet_vk_clear_image_unlocked(struct sweet_vk *vk, uint32_t width, uint32_t height, const float clear[4], void **pixels)
{
	VkImageCreateInfo ici = { 0 };
	VkMemoryRequirements req;
	VkMemoryAllocateInfo mai = { 0 };
	VkImage image = VK_NULL_HANDLE;
	VkDeviceMemory image_mem = VK_NULL_HANDLE;
	VkBuffer readback = VK_NULL_HANDLE;
	VkDeviceMemory readback_mem = VK_NULL_HANDLE;
	void *readback_map = NULL;
	VkCommandBuffer cmd = VK_NULL_HANDLE;
	VkImageSubresourceRange range = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
	VkImageMemoryBarrier barrier = { 0 };
	VkClearColorValue color;
	VkBufferImageCopy region = { 0 };
	VkDeviceSize bytes = (VkDeviceSize)width * height * 4;
	uint32_t type;
	int ret = -1;

	ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
	ici.imageType = VK_IMAGE_TYPE_2D;
	ici.format = VK_FORMAT_R8G8B8A8_UNORM;
	ici.extent.width = width;
	ici.extent.height = height;
	ici.extent.depth = 1;
	ici.mipLevels = 1;
	ici.arrayLayers = 1;
	ici.samples = VK_SAMPLE_COUNT_1_BIT;
	ici.tiling = VK_IMAGE_TILING_OPTIMAL;
	ici.usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
	ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
	ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
	if (vk->CreateImage(vk->dev, &ici, NULL, &image) != VK_SUCCESS) {
		goto out;
	}
	vk->GetImageMemoryRequirements(vk->dev, image, &req);
	if (vk_memory_type(vk, req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, &type) != 0 &&
	    vk_memory_type(vk, req.memoryTypeBits, 0, &type) != 0) {
		goto out;
	}
	mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
	mai.allocationSize = req.size;
	mai.memoryTypeIndex = type;
	if (vk->AllocateMemory(vk->dev, &mai, NULL, &image_mem) != VK_SUCCESS ||
	    vk->BindImageMemory(vk->dev, image, image_mem, 0) != VK_SUCCESS) {
		goto out;
	}
	if (sweet_vk_buffer_create(vk, bytes, &readback, &readback_mem, &readback_map) != 0) {
		goto out;
	}
	memset(readback_map, 0xee, 64);	/* a copy that never runs leaves these */
	cmd = sweet_vk_cmd_begin(vk);
	if (cmd == VK_NULL_HANDLE) {
		goto out;
	}
	barrier.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
	barrier.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
	barrier.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
	barrier.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
	barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
	barrier.image = image;
	barrier.subresourceRange = range;
	barrier.srcAccessMask = 0;
	barrier.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
	vk->CmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
	    0, NULL, 0, NULL, 1, &barrier);
	color.float32[0] = clear[0];
	color.float32[1] = clear[1];
	color.float32[2] = clear[2];
	color.float32[3] = clear[3];
	vk->CmdClearColorImage(cmd, image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &color, 1, &range);
	barrier.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
	barrier.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
	barrier.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
	barrier.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
	vk->CmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
	    0, NULL, 0, NULL, 1, &barrier);
	region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	region.imageSubresource.layerCount = 1;
	region.imageExtent.width = width;
	region.imageExtent.height = height;
	region.imageExtent.depth = 1;
	vk->CmdCopyImageToBuffer(cmd, image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, readback, 1, &region);
	if (vk->EndCommandBuffer(cmd) != VK_SUCCESS || sweet_vk_cmd_submit(vk, cmd) != 0) {
		goto out;
	}
	sweet_vk_cmd_free(vk, cmd);
	cmd = VK_NULL_HANDLE;
	*pixels = malloc(bytes);
	if (*pixels == NULL) {
		goto out;
	}
	memcpy(*pixels, readback_map, bytes);
	{
		const uint8_t *p = (const uint8_t *)*pixels;

		smtl_log("SWEET VK: clear-image %ux%u corner %u,%u,%u,%u", width, height, p[0], p[1], p[2], p[3]);
	}
	ret = 0;
	/* M4a gate: keep the image (freeing an image BO walks the shim's overlapping user mappings and crashes,
	 * see the triangle gate); the process exits right after. */
	return ret;
out:
	if (cmd != VK_NULL_HANDLE) {
		sweet_vk_cmd_free(vk, cmd);
	}
	return ret;
}

/*
 * The CA modules (translated by gen-ca-spv.py) use set 1: binding 0 = a runtime array of sampled images and
 * binding 2 = a runtime array of samplers, plus 36 bytes of push constants. A pipeline layout has to declare
 * sets consecutively from 0, so set 0 is an empty layout. Built once per device.
 */
#define CA_TEX_BINDINGS 32
static VkPipelineLayout ca_layout;
static VkDescriptorSetLayout ca_set1;
/*
 * M6: the layout for modules from the crates.io metal2vulkan 0.1.0 CLI (app libraries such as ActivityRingsUI):
 * Metal buffer arguments are storage buffers in set 0 at binding = buffer index, texture 0 at binding 32 and
 * sampler 0 at binding 33 [obs: spirv-dis of the translated ARUI modules]. A vertex and a fragment buffer can
 * share an index, so the generator (gen-app-spv.py) moves fragment buffer bindings up by APP_FRAG_BUF_BASE.
 */
#define APP_VERT_BUFS 8
#define APP_FRAG_BUF_BASE 16
#define APP_TEX_BINDING 32
#define APP_SAMPLER_BINDING 33
static VkPipelineLayout app_layout;
static VkDescriptorSetLayout app_set0;

static int
app_pipeline_layout(struct sweet_vk *vk, VkPipelineLayout *out)
{
	VkDescriptorSetLayoutBinding binds[APP_VERT_BUFS * 2 + 2];
	VkDescriptorSetLayoutCreateInfo slci = { 0 };
	VkPipelineLayoutCreateInfo plci = { 0 };
	unsigned n = 0;

	if (app_layout != VK_NULL_HANDLE) {
		*out = app_layout;
		return 0;
	}
	memset(binds, 0, sizeof(binds));
	for (unsigned i = 0; i < APP_VERT_BUFS; i++) {
		binds[n].binding = i;
		binds[n].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
		binds[n].descriptorCount = 1;
		binds[n].stageFlags = VK_SHADER_STAGE_VERTEX_BIT;
		n++;
		binds[n].binding = APP_FRAG_BUF_BASE + i;
		binds[n].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
		binds[n].descriptorCount = 1;
		binds[n].stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
		n++;
	}
	binds[n].binding = APP_TEX_BINDING;
	binds[n].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
	binds[n].descriptorCount = 1;
	binds[n].stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
	n++;
	binds[n].binding = APP_SAMPLER_BINDING;
	binds[n].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
	binds[n].descriptorCount = 1;
	binds[n].stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
	n++;
	slci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
	slci.bindingCount = n;
	slci.pBindings = binds;
	if (vk->CreateDescriptorSetLayout == NULL || vk->CreateDescriptorSetLayout(vk->dev, &slci, NULL, &app_set0) != VK_SUCCESS) {
		app_set0 = VK_NULL_HANDLE;
		return -1;
	}
	plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
	plci.setLayoutCount = 1;
	plci.pSetLayouts = &app_set0;
	if (vk->CreatePipelineLayout(vk->dev, &plci, NULL, &app_layout) != VK_SUCCESS) {
		PFN_vkDestroyDescriptorSetLayout d = (PFN_vkDestroyDescriptorSetLayout)vk_get(vk->gipa, vk->instance, "vkDestroyDescriptorSetLayout");

		if (d != NULL) d(vk->dev, app_set0, NULL);
		app_set0 = VK_NULL_HANDLE;
		app_layout = VK_NULL_HANDLE;
		return -1;
	}
	*out = app_layout;
	return 0;
}

static int
ca_pipeline_layout(struct sweet_vk *vk, VkPipelineLayout *out)
{
	VkDescriptorSetLayoutBinding binds[2] = { { 0 } };
	VkDescriptorSetLayoutCreateInfo slci = { 0 };
	VkDescriptorSetLayout layouts[2];
	VkPushConstantRange pc = { 0 };
	VkPipelineLayoutCreateInfo plci = { 0 };
	VkDescriptorSetLayout empty = VK_NULL_HANDLE;

	if (ca_layout != VK_NULL_HANDLE) {
		*out = ca_layout;
		return 0;
	}
	slci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
	if (vk->CreateDescriptorSetLayout == NULL || vk->CreateDescriptorSetLayout(vk->dev, &slci, NULL, &empty) != VK_SUCCESS) {
		return -1;
	}
	binds[0].binding = 0;
	binds[0].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
	binds[0].descriptorCount = CA_TEX_BINDINGS;
	binds[0].stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
	binds[1].binding = 2;
	binds[1].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
	binds[1].descriptorCount = CA_TEX_BINDINGS;
	binds[1].stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
	slci.bindingCount = 2;
	slci.pBindings = binds;
	if (vk->CreateDescriptorSetLayout(vk->dev, &slci, NULL, &ca_set1) != VK_SUCCESS) {
		PFN_vkDestroyDescriptorSetLayout d = (PFN_vkDestroyDescriptorSetLayout)vk_get(vk->gipa, vk->instance, "vkDestroyDescriptorSetLayout");
		if (d != NULL) d(vk->dev, empty, NULL);
		return -1;
	}
	layouts[0] = empty;
	layouts[1] = ca_set1;
	pc.stageFlags = VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT;
	pc.offset = 0;
	/* M7: the specialised pairs push up to 128 bytes (metal2vulkan's window on the runtime floor); variable_blur's
	 * fragment fields pass that window and are translated for 256 bytes, PanVK's maxPushConstantsSize
	 * (mesa src/panfrost/vulkan/panvk_vX_physical_device.c), so they need no parameter block in memory */
	pc.size = 256;
	plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
	plci.setLayoutCount = 2;
	plci.pSetLayouts = layouts;
	plci.pushConstantRangeCount = 1;
	plci.pPushConstantRanges = &pc;
	if (vk->CreatePipelineLayout(vk->dev, &plci, NULL, &ca_layout) != VK_SUCCESS) {
		ca_layout = VK_NULL_HANDLE;
		PFN_vkDestroyDescriptorSetLayout d = (PFN_vkDestroyDescriptorSetLayout)vk_get(vk->gipa, vk->instance, "vkDestroyDescriptorSetLayout");
		if (d != NULL) {
			d(vk->dev, ca_set1, NULL);
			d(vk->dev, empty, NULL);
		}
		ca_set1 = VK_NULL_HANDLE;
		return -1;
	}
	{
		PFN_vkDestroyDescriptorSetLayout d = (PFN_vkDestroyDescriptorSetLayout)vk_get(vk->gipa, vk->instance, "vkDestroyDescriptorSetLayout");
		if (d != NULL) d(vk->dev, empty, NULL);	/* the pipeline layout keeps its own reference */
	}
	*out = ca_layout;
	return 0;
}

/*
 * Tile image fetch (SMTL_FETCH_TILE=1) needs colour attachment 0 to be input attachment 0 of the subpass as well. PanVK lowers
 * OpColorAttachmentReadEXT to a tile load whose format conversion it takes from the input attachment table at index rt + 1
 * (panvk_nir_lower_tile_image.c), and fills that table from the subpass's input attachments (prepare_iam_sysvals,
 * vk_render_pass.c subpass->ial.colors): a legacy render pass whose colour attachment is not also an input attachment leaves
 * the entry unset, so every tile read returned garbage (ca191, ca192: the whole screen red/black). An attachment used as colour
 * and input attachment in one subpass takes VK_IMAGE_LAYOUT_GENERAL there; initial and final layouts stay as they were.
 */
static void
svk_sub_color(struct sweet_vk *vk, VkSubpassDescription *sub, VkAttachmentReference *ref)
{
	static int ia = -1;

	if (ia < 0) {
		const char *e = getenv("SMTL_TILE_IA");	/* 0: leave the input attachment out (the broken state, a negative control for the pixel probe) */

		ia = e == NULL || *e != '0';
	}
	sub->colorAttachmentCount = 1;
	sub->pColorAttachments = ref;
	if (vk->tile_image && ia) {
		ref->layout = VK_IMAGE_LAYOUT_GENERAL;
		sub->inputAttachmentCount = 1;
		sub->pInputAttachments = ref;
	}
}

static int
sweet_vk_ca_pipeline_unlocked(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor, int dst_factor,
    const uint32_t *vert, size_t vert_bytes, const uint32_t *frag, size_t frag_bytes,
    VkPipeline *pipeline, VkPipelineLayout *layout, VkRenderPass *pass)
{
	VkAttachmentDescription att = { 0 };
	VkAttachmentReference att_ref = { 0 };
	VkSubpassDescription sub = { 0 };
	VkRenderPassCreateInfo rpci = { 0 };
	VkShaderModuleCreateInfo smci = { 0 };
	VkShaderModule vs = VK_NULL_HANDLE, fs = VK_NULL_HANDLE;
	VkPipelineShaderStageCreateInfo stages[2] = { { 0 } };
	VkVertexInputBindingDescription bind = { 0 };
	VkVertexInputAttributeDescription attr[4] = { { 0 } };
	VkPipelineVertexInputStateCreateInfo vi = { 0 };
	VkPipelineInputAssemblyStateCreateInfo ia = { 0 };
	VkViewport viewport = { 0 };
	VkRect2D scissor = { { 0, 0 }, { 1, 1 } };
	VkPipelineViewportStateCreateInfo vp = { 0 };
	VkPipelineRasterizationStateCreateInfo rs = { 0 };
	VkPipelineMultisampleStateCreateInfo ms = { 0 };
	VkPipelineColorBlendAttachmentState cba = { 0 };
	VkPipelineColorBlendStateCreateInfo cb = { 0 };
	VkPipelineLayoutCreateInfo plci = { 0 };
	VkGraphicsPipelineCreateInfo gpci = { 0 };
	int ret = -1;

	att.format = (VkFormat)vk_format;
	att.samples = VK_SAMPLE_COUNT_1_BIT;
	att.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
	att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
	att.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
	att.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
	att.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
	att.finalLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	att_ref.attachment = 0;
	att_ref.layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
	svk_sub_color(vk, &sub, &att_ref);
	rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
	rpci.attachmentCount = 1;
	rpci.pAttachments = &att;
	rpci.subpassCount = 1;
	rpci.pSubpasses = &sub;
	smtl_log("SWEET VK: ca_pipeline %d enter (rp)", vk_format);
	if (vk->CreateRenderPass(vk->dev, &rpci, NULL, pass) != VK_SUCCESS) {
		return -1;
	}
	svk_pass_note(*pass, vk_format, 0);	/* loadOp clear */
	smtl_log("SWEET VK: ca_pipeline rp %p (sm)", *pass);
	smci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
	smci.codeSize = vert_bytes;
	smci.pCode = vert;
	if (vk->CreateShaderModule(vk->dev, &smci, NULL, &vs) != VK_SUCCESS) {
		goto out;
	}
	smci.codeSize = frag_bytes;
	smci.pCode = frag;
	if (vk->CreateShaderModule(vk->dev, &smci, NULL, &fs) != VK_SUCCESS) {
		goto out;
	}
	smtl_log("SWEET VK: ca_pipeline shaders %p %p", vs, fs);
	stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
	stages[0].module = vs;
	stages[0].pName = "main";
	stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
	stages[1].module = fs;
	stages[1].pName = "main";
	bind.binding = 0;
	bind.stride = 32;
	bind.inputRate = VK_VERTEX_INPUT_RATE_VERTEX;
	for (unsigned i = 0; i < 4; i++) {
		attr[i].location = i;
		attr[i].binding = 0;
		attr[i].format = VK_FORMAT_R32G32B32A32_SFLOAT;
		attr[i].offset = i * 16;
	}
	vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
	vi.vertexBindingDescriptionCount = 1;
	vi.pVertexBindingDescriptions = &bind;
	vi.vertexAttributeDescriptionCount = 4;
	vi.pVertexAttributeDescriptions = attr;
	ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
	ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
	viewport.width = 1.0f;
	viewport.height = 1.0f;
	viewport.maxDepth = 1.0f;
	scissor.extent.width = 1;
	scissor.extent.height = 1;
	vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
	vp.viewportCount = 1;
	vp.pViewports = &viewport;
	vp.scissorCount = 1;
	vp.pScissors = &scissor;
	rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
	rs.polygonMode = VK_POLYGON_MODE_FILL;
	rs.cullMode = VK_CULL_MODE_NONE;
	rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
	rs.lineWidth = 1.0f;
	ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
	ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
	cba.blendEnable = blend_enable ? VK_TRUE : VK_FALSE;
	cba.srcColorBlendFactor = (VkBlendFactor)src_factor;
	cba.dstColorBlendFactor = (VkBlendFactor)dst_factor;
	cba.colorBlendOp = VK_BLEND_OP_ADD;
	cba.srcAlphaBlendFactor = (VkBlendFactor)src_factor;
	cba.dstAlphaBlendFactor = (VkBlendFactor)dst_factor;
	cba.alphaBlendOp = VK_BLEND_OP_ADD;
	cba.colorWriteMask = 0xF;
	cb.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
	cb.attachmentCount = 1;
	cb.pAttachments = &cba;
	plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
	if (ca_pipeline_layout(vk, layout) != 0) {
		goto out;
	}
	smtl_log("SWEET VK: ca_pipeline layout %p (create)", *layout);
	gpci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
	gpci.stageCount = 2;
	gpci.pStages = stages;
	gpci.pVertexInputState = &vi;
	gpci.pInputAssemblyState = &ia;
	gpci.pViewportState = &vp;
	gpci.pRasterizationState = &rs;
	gpci.pMultisampleState = &ms;
	gpci.pColorBlendState = &cb;
	gpci.layout = *layout;
	gpci.renderPass = *pass;
	{
		VkResult pr;

		svk_stderr_drain();	/* earlier output keeps its own tag */
		pr = vk->CreateGraphicsPipelines(vk->dev, VK_NULL_HANDLE, 1, &gpci, NULL, pipeline);
		svk_stderr_drain();

		smtl_log("SWEET VK: ca_pipeline create -> %d (pipeline %p)", pr, *pipeline);
		if (pr != VK_SUCCESS) {
			goto out_no_destroy;
		}
	}
	ret = 0;
	return ret;
out_no_destroy:
	return ret;
out:
	if (vs != VK_NULL_HANDLE) {
		PFN_vkDestroyShaderModule d = (PFN_vkDestroyShaderModule)vk_get(vk->gipa, vk->instance, "vkDestroyShaderModule");
		if (d != NULL) d(vk->dev, vs, NULL);
	}
	if (fs != VK_NULL_HANDLE) {
		PFN_vkDestroyShaderModule d = (PFN_vkDestroyShaderModule)vk_get(vk->gipa, vk->instance, "vkDestroyShaderModule");
		if (d != NULL) d(vk->dev, fs, NULL);
	}
	return ret;
}

static void
sweet_vk_ca_pipeline_destroy_unlocked(struct sweet_vk *vk, VkPipeline pipeline, VkPipelineLayout layout, VkRenderPass pass)
{
	PFN_vkDestroyPipeline dp = (PFN_vkDestroyPipeline)vk_get(vk->gipa, vk->instance, "vkDestroyPipeline");
	PFN_vkDestroyPipelineLayout dl = (PFN_vkDestroyPipelineLayout)vk_get(vk->gipa, vk->instance, "vkDestroyPipelineLayout");
	PFN_vkDestroyRenderPass dr = (PFN_vkDestroyRenderPass)vk_get(vk->gipa, vk->instance, "vkDestroyRenderPass");

	if (pipeline != VK_NULL_HANDLE && dp != NULL) dp(vk->dev, pipeline, NULL);
	/* the CA pipeline layout is shared by every CA pipeline and lives for the device's lifetime: destroying
	 * it here left the next vkCreateGraphicsPipelines with a stale handle (object-type assertion, run
	 * cycle-20261207T030107Z) */
	if (layout != VK_NULL_HANDLE && layout != ca_layout && layout != app_layout && dl != NULL) dl(vk->dev, layout, NULL);
	if (pass != VK_NULL_HANDLE && dr != NULL) dr(vk->dev, pass, NULL);
}

/* M5: the device address of a buffer (0 when the backend has no bufferDeviceAddress). */
static uint64_t
sweet_vk_buffer_address_unlocked(struct sweet_vk *vk, VkBuffer buf)
{
	VkBufferDeviceAddressInfo info = { 0 };
	PFN_vkGetBufferDeviceAddress get;

	if (!vk->bda || buf == VK_NULL_HANDLE) {
		return 0;
	}
	get = (PFN_vkGetBufferDeviceAddress)vk_get(vk->gipa, vk->instance, "vkGetBufferDeviceAddress");
	if (get == NULL) {
		return 0;
	}
	info.sType = VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO;
	info.buffer = buf;
	return (uint64_t)get(vk->dev, &info);
}

/* ---- M5 textures: a VkImage plus a staging buffer ---------------------------------------------- */

/*
 * Stage masks per layout (2026-12-27, SMTL_BARRIER_ALL=1 = ALL_COMMANDS on both sides as before). PanVK's CSF queue runs
 * three subqueues (vertex/tiler, fragment, compute) and a barrier makes the subqueues of its second scope wait for those of
 * its first (panvk_cmd_buffer.h vk_stages_to_subqueue_mask): ALL_COMMANDS -> ALL_COMMANDS stopped the vertex/tiler work of
 * every pass after a layout change until the fragment work before it had drained, so no two passes overlapped. A sampled
 * image is read in fragment shaders here (CA's vertex functions read buffers only), so a render target that becomes a
 * texture now makes only the fragment subqueue wait. SMTL_BARRIER_VS=1 adds the vertex shader to the second scope.
 */
static VkPipelineStageFlags
svk_layout_stages(int layout, int second)
{
	static int all = -1, vs = -1;

	if (all < 0) {
		const char *e = getenv("SMTL_BARRIER_ALL"), *v = getenv("SMTL_BARRIER_VS");

		all = e != NULL && *e == '1';
		vs = v != NULL && *v == '1';
	}
	if (all) {
		return VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
	}
	switch (layout) {
	case VK_IMAGE_LAYOUT_UNDEFINED:
		return second ? VK_PIPELINE_STAGE_ALL_COMMANDS_BIT : VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT;
	case VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL:
		return VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
	case VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL:
		return VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT |
		    (!second || vs ? VK_PIPELINE_STAGE_VERTEX_SHADER_BIT : 0);
	case VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL:
	case VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL:
		return VK_PIPELINE_STAGE_TRANSFER_BIT;
	default:
		return VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
	}
}

static void
sweet_vk_level_barrier(struct sweet_vk *vk, VkCommandBuffer cb, struct sweet_vk_tex *t, int new_layout,
    uint32_t level, int old_layout)
{
	VkImageMemoryBarrier b = { 0 };

	b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
	b.oldLayout = (VkImageLayout)old_layout;
	b.newLayout = (VkImageLayout)new_layout;
	b.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
	b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
	b.image = t->image;
	b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	b.subresourceRange.baseMipLevel = level;
	b.subresourceRange.levelCount = 1;
	b.subresourceRange.layerCount = 1;
	if (old_layout == VK_IMAGE_LAYOUT_UNDEFINED) {
		b.srcAccessMask = 0;
	} else if (old_layout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL) {
		b.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
	} else if (old_layout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL) {
		b.srcAccessMask = VK_ACCESS_SHADER_READ_BIT;
	} else if (old_layout == VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL) {
		b.srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
	} else if (old_layout == VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL) {
		b.srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
	}
	if (new_layout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL) {
		b.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
	} else if (new_layout == VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL) {
		b.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
	} else if (new_layout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL) {
		b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
	} else if (new_layout == VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL) {
		b.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
	}
	vk->CmdPipelineBarrier(cb, svk_layout_stages(old_layout, 0), svk_layout_stages(new_layout, 1), 0, 0, NULL, 0, NULL, 1, &b);
}

/* the barrier sweet_vk_level_barrier would record, appended to b[*n] instead (svk_barriers: several in one call) */
static void
svk_level_barrier_fill(VkImageMemoryBarrier *b, struct sweet_vk_tex *t, int new_layout, uint32_t level, int old_layout)
{
	memset(b, 0, sizeof(*b));
	b->sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
	b->oldLayout = (VkImageLayout)old_layout;
	b->newLayout = (VkImageLayout)new_layout;
	b->srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
	b->dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
	b->image = t->image;
	b->subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	b->subresourceRange.baseMipLevel = level;
	b->subresourceRange.levelCount = 1;
	b->subresourceRange.layerCount = 1;
	b->srcAccessMask = old_layout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL ? VK_ACCESS_TRANSFER_WRITE_BIT :
	    old_layout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL ? VK_ACCESS_SHADER_READ_BIT :
	    old_layout == VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL ? VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT :
	    old_layout == VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL ? VK_ACCESS_TRANSFER_READ_BIT : 0;
	b->dstAccessMask = new_layout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL ? VK_ACCESS_TRANSFER_WRITE_BIT :
	    new_layout == VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL ? VK_ACCESS_TRANSFER_READ_BIT :
	    new_layout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL ? VK_ACCESS_SHADER_READ_BIT :
	    new_layout == VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL ? VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT : 0;
}

/*
 * Two images' layout changes in ONE vkCmdPipelineBarrier (2026-12-27): each call is a full wait of the queue with our
 * ALL_COMMANDS stage masks, and a framebuffer-fetch draw made four (target and copy before the copy, copy and target
 * after it). Same tracking as sweet_vk_image_barrier_levels: only levels not in the layout yet get a barrier.
 */
static void
svk_barriers2(struct sweet_vk *vk, VkCommandBuffer cb, struct sweet_vk_tex *a, int la, uint32_t afirst, uint32_t acount,
    struct sweet_vk_tex *b, int lb, uint32_t bfirst, uint32_t bcount)
{
	VkImageMemoryBarrier bar[32];
	unsigned n = 0;
	struct { struct sweet_vk_tex *t; int l; uint32_t first, count; } w[2] = { { a, la, afirst, acount }, { b, lb, bfirst, bcount } };

	for (unsigned k = 0; k < 2; k++) {
		struct sweet_vk_tex *t = w[k].t;

		if (t == NULL) {
			continue;
		}
		if (t->levels <= 1) {
			if (w[k].first == 0 && w[k].count > 0 && t->layout != w[k].l) {
				svk_level_barrier_fill(&bar[n++], t, w[k].l, 0, t->layout);
				t->layout = w[k].l;
			}
			continue;
		}
		for (uint32_t l = w[k].first; l < w[k].first + w[k].count && l < t->levels && n < 32; l++) {
			if (t->llayout[l] != w[k].l) {
				svk_level_barrier_fill(&bar[n++], t, w[k].l, l, t->llayout[l]);
				t->llayout[l] = w[k].l;
			}
		}
		t->layout = t->llayout[0];
	}
	if (n > 0) {
		VkPipelineStageFlags src = 0, dst = 0;

		for (unsigned i = 0; i < n; i++) {
			src |= svk_layout_stages(bar[i].oldLayout, 0);
			dst |= svk_layout_stages(bar[i].newLayout, 1);
		}
		vk->CmdPipelineBarrier(cb, src, dst, 0, 0, NULL, 0, NULL, n, bar);
	}
}

/* levels [first, first + count) of t to new_layout, each from the layout it is in */
static void
sweet_vk_image_barrier_levels(struct sweet_vk *vk, VkCommandBuffer cb, struct sweet_vk_tex *t, int new_layout,
    uint32_t first, uint32_t count)
{
	if (t->levels <= 1) {
		if (first == 0 && count > 0 && t->layout != new_layout) {
			sweet_vk_level_barrier(vk, cb, t, new_layout, 0, t->layout);
			t->layout = new_layout;
		}
		return;
	}
	for (uint32_t l = first; l < first + count && l < t->levels; l++) {
		if (t->llayout[l] != new_layout) {
			sweet_vk_level_barrier(vk, cb, t, new_layout, l, t->llayout[l]);
			t->llayout[l] = new_layout;
		}
	}
	t->layout = t->llayout[0];
}

static void
sweet_vk_image_barrier(struct sweet_vk *vk, VkCommandBuffer cb, struct sweet_vk_tex *t, int new_layout)
{
	sweet_vk_image_barrier_levels(vk, cb, t, new_layout, 0, t->levels ? t->levels : 1);
}

/* An IOSurface's memory as the image's (sweet_vk_tex_import): the stand-in dma-buf fd and the surface's row pitch. */
struct svk_import {
	int fd;
	VkDeviceSize size;
	uint32_t row_pitch;
};

static int sweet_vk_tex_create2_unlocked(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h,
    uint32_t levels, struct sweet_vk_tex *t, const struct svk_import *imp);

static int
sweet_vk_tex_create_unlocked(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h,
    uint32_t levels, struct sweet_vk_tex *t)
{
	return sweet_vk_tex_create2_unlocked(vk, vk_format, bpp, w, h, levels, t, NULL);
}

static int
sweet_vk_tex_create2_unlocked(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h,
    uint32_t levels, struct sweet_vk_tex *t, const struct svk_import *imp)
{
	VkImageCreateInfo ici = { 0 };
	VkSubresourceLayout plane = { 0 };
	VkImageDrmFormatModifierExplicitCreateInfoEXT modi = { 0 };
	VkExternalMemoryImageCreateInfo exti = { 0 };
	VkMemoryRequirements req;
	VkMemoryAllocateInfo mai = { 0 };
	VkImageViewCreateInfo vci = { 0 };
	uint32_t type;
	VkResult r;
	int alpha_in_red = (vk_format & SWEET_VK_ALPHA_IN_RED) != 0;

	vk_format &= ~SWEET_VK_ALPHA_IN_RED;
	memset(t, 0, sizeof(*t));
	t->width = w;
	t->height = h;
	t->vk_format = vk_format;
	t->bpp = bpp;
	t->layout = VK_IMAGE_LAYOUT_UNDEFINED;
	{
		/* at most the full chain of the larger side (Metal refuses more) and SWEET_VK_MAX_LEVELS */
		uint32_t full = 1, m = w > h ? w : h;

		while ((m >>= 1) != 0) {
			full++;
		}
		levels = levels < 1 ? 1 : levels > full ? full : levels;
		levels = levels > SWEET_VK_MAX_LEVELS ? SWEET_VK_MAX_LEVELS : levels;
	}
	t->levels = levels;
	for (uint32_t l = 0; l < SWEET_VK_MAX_LEVELS; l++) {
		t->llayout[l] = VK_IMAGE_LAYOUT_UNDEFINED;
	}
	ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
	ici.imageType = VK_IMAGE_TYPE_2D;
	ici.format = (VkFormat)vk_format;
	ici.extent.width = w;
	ici.extent.height = h;
	ici.extent.depth = 1;
	ici.mipLevels = levels;
	ici.arrayLayers = 1;
	ici.samples = VK_SAMPLE_COUNT_1_BIT;
	ici.tiling = VK_IMAGE_TILING_OPTIMAL;
	ici.usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
	    VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
	ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
	ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
	if (imp != NULL) {
		/* linear rows at the surface's own pitch (VK_EXT_image_drm_format_modifier, DRM_FORMAT_MOD_LINEAR = 0) in
		 * memory imported as a dma-buf (VK_EXT_external_memory_dma_buf), the way libsweetgl imports surfaces
		 * (pixelios-userland tools/sweetgl-eagl/eagl_mesa.c import_resource: modifier LINEAR, stride = pitch) */
		plane.rowPitch = imp->row_pitch;
		modi.sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT;
		modi.drmFormatModifier = 0;
		modi.drmFormatModifierPlaneCount = 1;
		modi.pPlaneLayouts = &plane;
		exti.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO;
		exti.pNext = &modi;
		exti.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
		ici.pNext = &exti;
		ici.tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT;
		ici.mipLevels = 1;
		t->levels = levels = 1;
	}
	smtl_log("%s: tex_create %ux%u fmt %d bpp %u levels %u enter", SWEET_VK_TAG, w, h, vk_format, bpp, levels);
	r = vk->CreateImage(vk->dev, &ici, NULL, &t->image);
	if (r != VK_SUCCESS) {
		smtl_log("%s: vkCreateImage %ux%u fmt %d -> %d", SWEET_VK_TAG, w, h, vk_format, r);
		return -1;
	}
	smtl_log("%s: tex_create image %p", SWEET_VK_TAG, t->image);
	vk->GetImageMemoryRequirements(vk->dev, t->image, &req);
	if (vk_memory_type(vk, req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, &type) != 0) {
		return -1;
	}
	t->mem = VK_NULL_HANDLE;
	if (imp != NULL) {
		VkImportMemoryFdInfoKHR fdi = { 0 };
		VkMemoryDedicatedAllocateInfo ded = { 0 };

		if (req.size > imp->size) {
			smtl_log("%s: import %ux%u pitch %u needs %llu bytes, the surface has %llu", SWEET_VK_TAG, w, h,
			    imp->row_pitch, (unsigned long long)req.size, (unsigned long long)imp->size);
			return -1;
		}
		ded.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO;
		ded.image = t->image;
		fdi.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR;
		fdi.pNext = &ded;
		fdi.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
		fdi.fd = imp->fd;	/* the driver owns it on success (Vulkan spec, VkImportMemoryFdInfoKHR) */
		mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
		mai.pNext = &fdi;
		mai.allocationSize = imp->size;
		mai.memoryTypeIndex = type;
		r = vk->AllocateMemory(vk->dev, &mai, NULL, &t->mem);
		if (r != VK_SUCCESS) {
			smtl_log("%s: import of %ux%u (%llu bytes) -> %d", SWEET_VK_TAG, w, h, (unsigned long long)imp->size, r);
			t->mem = VK_NULL_HANDLE;
			return -2;	/* the fd was not taken */
		}
		if (vk->BindImageMemory(vk->dev, t->image, t->mem, 0) != VK_SUCCESS) {
			return -1;
		}
	} else if (slab_bind_kind(vk, 1, (uint64_t)(uintptr_t)t->image, &req, type, NULL) == 0) {
		t->slab = 1;
		smtl_log("%s: tex_create slab slot size %llu", SWEET_VK_TAG, (unsigned long long)req.size);
	} else {
		mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
		mai.allocationSize = req.size;
		mai.memoryTypeIndex = type;
		if (vk->AllocateMemory(vk->dev, &mai, NULL, &t->mem) != VK_SUCCESS) {
			smtl_log("%s: tex_create allocate failed", SWEET_VK_TAG);
			return -1;
		}
		smtl_log("%s: tex_create memory %p size %llu", SWEET_VK_TAG, t->mem, (unsigned long long)req.size);
		if (vk->BindImageMemory(vk->dev, t->image, t->mem, 0) != VK_SUCCESS) {
			return -1;
		}
	}
	vci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
	vci.image = t->image;
	vci.viewType = VK_IMAGE_VIEW_TYPE_2D;
	vci.format = (VkFormat)vk_format;
	vci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	vci.subresourceRange.levelCount = 1;
	vci.subresourceRange.layerCount = 1;
	smtl_log("%s: tex_create view enter", SWEET_VK_TAG);
	if (vk->CreateImageView(vk->dev, &vci, NULL, &t->view) != VK_SUCCESS) {
		return -1;
	}
	smtl_log("%s: tex_create view %p", SWEET_VK_TAG, t->view);
	if (alpha_in_red || levels > 1) {
		/* the view shaders sample: every level (CA's variable blur picks its level per pixel from a mask) */
		vci.subresourceRange.levelCount = levels;
		if (alpha_in_red) {
			vci.components.r = VK_COMPONENT_SWIZZLE_ZERO;
			vci.components.g = VK_COMPONENT_SWIZZLE_ZERO;
			vci.components.b = VK_COMPONENT_SWIZZLE_ZERO;
			vci.components.a = VK_COMPONENT_SWIZZLE_R;
		}
		if (vk->CreateImageView(vk->dev, &vci, NULL, &t->sample_view) != VK_SUCCESS) {
			t->sample_view = VK_NULL_HANDLE;
			return -1;
		}
	}
	t->stage_size = (VkDeviceSize)w * h * bpp;
	smtl_log("%s: texture %ux%u vk format %d (%u bytes/pixel, staging %llu bytes on first transfer)", SWEET_VK_TAG,
	    w, h, vk_format, bpp, (unsigned long long)t->stage_size);
	return 0;
}

/*
 * All textures share one staging buffer, grown to the largest transfer so far: every transfer waits for the queue
 * (sweet_vk_cmd_submit_unlocked) under the sweet_vk lock, so no two use it at once. A staging buffer per texture
 * doubled the GPU memory of every uploaded texture and took a second kernel buffer object for each; backboardd
 * reached the kernel's limits (CSF_MAX_BOS 1024 objects, CSF_MAX_WIRED 1 GiB, xnu patch 0426) in runs
 * cycle-20261218T112329Z and T113143Z and its later allocations failed.
 */
static struct {
	VkBuffer buf;
	VkDeviceMemory mem;
	void *map;
	VkDeviceSize size;
} stage_shared;

static int
sweet_vk_tex_stage_unlocked(struct sweet_vk *vk, struct sweet_vk_tex *t)
{
	VkDeviceSize want = (t->stage_size + 0xFFFFF) & ~(VkDeviceSize)0xFFFFF;	/* whole MiB, fewer regrows */

	if (stage_shared.buf != VK_NULL_HANDLE && stage_shared.size >= t->stage_size) {
		return 0;
	}
	if (stage_shared.buf != VK_NULL_HANDLE) {
		sweet_vk_buffer_destroy_unlocked(vk, stage_shared.buf, stage_shared.mem);
		memset(&stage_shared, 0, sizeof(stage_shared));
	}
	if (sweet_vk_buffer_create_unlocked(vk, want, &stage_shared.buf, &stage_shared.mem, &stage_shared.map) != 0) {
		smtl_log("%s: staging %ux%u (%llu bytes) failed", SWEET_VK_TAG, t->width, t->height,
		    (unsigned long long)want);
		if (stage_shared.buf != VK_NULL_HANDLE || stage_shared.mem != VK_NULL_HANDLE) {
			sweet_vk_buffer_destroy_unlocked(vk, stage_shared.buf, stage_shared.mem);
		}
		memset(&stage_shared, 0, sizeof(stage_shared));
		return -1;
	}
	stage_shared.size = want;
	smtl_log("%s: shared staging now %llu bytes", SWEET_VK_TAG, (unsigned long long)want);
	return 0;
}

/*
 * Read-back staging in CPU-cached memory. stage_shared is host-visible coherent memory without the CPU cache:
 * reading a 10.5 MB screen back out of it took ~25 ms (~400 MB/s, SMTL_PERF run cycle-20261218T161915Z). Vulkan
 * 1.x spec, "Memory Heaps": HOST_CACHED memory is cached on the host; when it is not also HOST_COHERENT, device
 * writes become visible to the host only after vkInvalidateMappedMemoryRanges. No cached type: stage_shared.
 */
static struct {
	VkBuffer buf;
	VkDeviceMemory mem;
	void *map;
	VkDeviceSize size;
	int coherent;
	int unavailable;
} stage_read;

static int
sweet_vk_read_stage_unlocked(struct sweet_vk *vk, VkDeviceSize need)
{
	VkDeviceSize want = (need + 0xFFFFF) & ~(VkDeviceSize)0xFFFFF;
	VkBufferCreateInfo bci = { 0 };
	VkMemoryRequirements req;
	VkMemoryAllocateInfo mai = { 0 };
	uint32_t type;

	if (stage_read.unavailable) {
		return -1;
	}
	if (stage_read.buf != VK_NULL_HANDLE && stage_read.size >= need) {
		return 0;
	}
	if (stage_read.buf != VK_NULL_HANDLE) {
		vk->DestroyBuffer(vk->dev, stage_read.buf, NULL);
		vk->FreeMemory(vk->dev, stage_read.mem, NULL);
		stage_read.buf = VK_NULL_HANDLE;
		stage_read.mem = VK_NULL_HANDLE;
		stage_read.size = 0;
	}
	bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
	bci.size = want;
	bci.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
	bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
	if (vk->CreateBuffer(vk->dev, &bci, NULL, &stage_read.buf) != VK_SUCCESS) {
		stage_read.buf = VK_NULL_HANDLE;
		return -1;
	}
	vk->GetBufferMemoryRequirements(vk->dev, stage_read.buf, &req);
	stage_read.coherent = 1;
	if (vk_memory_type(vk, req.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
	    VK_MEMORY_PROPERTY_HOST_CACHED_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, &type) != 0) {
		stage_read.coherent = 0;
		if (vk_memory_type(vk, req.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
		    VK_MEMORY_PROPERTY_HOST_CACHED_BIT, &type) != 0) {
			smtl_log("%s: no host-cached memory type, read-backs stay uncached", SWEET_VK_TAG);
			vk->DestroyBuffer(vk->dev, stage_read.buf, NULL);
			stage_read.buf = VK_NULL_HANDLE;
			stage_read.unavailable = 1;
			return -1;
		}
	}
	mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
	mai.allocationSize = req.size;
	mai.memoryTypeIndex = type;
	if (vk->AllocateMemory(vk->dev, &mai, NULL, &stage_read.mem) != VK_SUCCESS ||
	    vk->BindBufferMemory(vk->dev, stage_read.buf, stage_read.mem, 0) != VK_SUCCESS ||
	    vk->MapMemory(vk->dev, stage_read.mem, 0, VK_WHOLE_SIZE, 0, &stage_read.map) != VK_SUCCESS) {
		smtl_log("%s: cached read staging (%llu bytes) failed", SWEET_VK_TAG, (unsigned long long)want);
		vk->DestroyBuffer(vk->dev, stage_read.buf, NULL);
		if (stage_read.mem != VK_NULL_HANDLE) {
			vk->FreeMemory(vk->dev, stage_read.mem, NULL);
		}
		stage_read.buf = VK_NULL_HANDLE;
		stage_read.mem = VK_NULL_HANDLE;
		return -1;
	}
	stage_read.size = want;
	smtl_log("%s: cached read staging now %llu bytes (memory type %u, %s)", SWEET_VK_TAG,
	    (unsigned long long)want, type, stage_read.coherent ? "coherent" : "invalidated after each copy");
	return 0;
}

static void
sweet_vk_tex_destroy_unlocked(struct sweet_vk *vk, struct sweet_vk_tex *t)
{
	PFN_vkDestroyImage di = (PFN_vkDestroyImage)vk_get(vk->gipa, vk->instance, "vkDestroyImage");
	PFN_vkDestroyImageView dv = (PFN_vkDestroyImageView)vk_get(vk->gipa, vk->instance, "vkDestroyImageView");

	if (t->fb != VK_NULL_HANDLE) {
		PFN_vkDestroyFramebuffer df = (PFN_vkDestroyFramebuffer)vk_get(vk->gipa, vk->instance,
		    "vkDestroyFramebuffer");

		if (df != NULL) df(vk->dev, t->fb, NULL);
	}
	for (uint32_t l = 1; l < SWEET_VK_MAX_LEVELS; l++) {
		if (t->lfb[l] != VK_NULL_HANDLE) {
			PFN_vkDestroyFramebuffer df = (PFN_vkDestroyFramebuffer)vk_get(vk->gipa, vk->instance,
			    "vkDestroyFramebuffer");

			if (df != NULL) df(vk->dev, t->lfb[l], NULL);
		}
		if (t->lview[l] != VK_NULL_HANDLE && dv != NULL) dv(vk->dev, t->lview[l], NULL);
	}
	if (t->view != VK_NULL_HANDLE && dv != NULL) dv(vk->dev, t->view, NULL);
	if (t->sample_view != VK_NULL_HANDLE && dv != NULL) dv(vk->dev, t->sample_view, NULL);
	if (t->tiled) {
		if (t->lin_fb != VK_NULL_HANDLE) {
			PFN_vkDestroyFramebuffer df = (PFN_vkDestroyFramebuffer)vk_get(vk->gipa, vk->instance, "vkDestroyFramebuffer");

			if (df != NULL) df(vk->dev, t->lin_fb, NULL);
		}
		if (t->lin_view != VK_NULL_HANDLE && dv != NULL) dv(vk->dev, t->lin_view, NULL);
		if (t->lin_image != VK_NULL_HANDLE && di != NULL) di(vk->dev, t->lin_image, NULL);
		if (t->lin_mem != VK_NULL_HANDLE) vk->FreeMemory(vk->dev, t->lin_mem, NULL);
	}
	if (t->image != VK_NULL_HANDLE && di != NULL) di(vk->dev, t->image, NULL);
	if (t->slab && t->image != VK_NULL_HANDLE) (void)slab_release_key((uint64_t)(uintptr_t)t->image);
	if (t->mem != VK_NULL_HANDLE) vk->FreeMemory(vk->dev, t->mem, NULL);
	if (t->stage != VK_NULL_HANDLE) sweet_vk_buffer_destroy_unlocked(vk, t->stage, t->stage_mem);
	memset(t, 0, sizeof(*t));
}

static int
sweet_vk_tex_upload_unlocked(struct sweet_vk *vk, struct sweet_vk_tex *t, const void *pixels, unsigned bpr)
{
	VkBufferImageCopy region = { 0 };
	VkCommandBuffer cb;

	if (pixels == NULL || bpr < t->width * t->bpp) {
		return -1;
	}
	smtl_log("%s: tex_upload %ux%u enter (layout %d, bpr %u)", SWEET_VK_TAG, t->width, t->height,
	    t->layout, bpr);
	if (sweet_vk_tex_stage_unlocked(vk, t) != 0) {
		return -1;
	}
	for (uint32_t row = 0; row < t->height; row++) {
		memcpy((uint8_t *)stage_shared.map + (VkDeviceSize)row * t->width * t->bpp,
		    (const uint8_t *)pixels + (VkDeviceSize)row * bpr, (size_t)t->width * t->bpp);
	}
	smtl_log("%s: tex_upload rows copied", SWEET_VK_TAG);
	cb = sweet_vk_cmd_begin(vk);
	if (cb == VK_NULL_HANDLE) {
		return -1;
	}
	smtl_log("%s: tex_upload cmd %p", SWEET_VK_TAG, cb);
	sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
	smtl_log("%s: tex_upload barrier 1 done (layout %d)", SWEET_VK_TAG, t->layout);
	region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	region.imageSubresource.layerCount = 1;
	region.imageExtent.width = t->width;
	region.imageExtent.height = t->height;
	region.imageExtent.depth = 1;
	vk->CmdCopyBufferToImage(cb, stage_shared.buf, t->image,
	    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
	smtl_log("%s: tex_upload copy recorded", SWEET_VK_TAG);
	sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
	smtl_log("%s: tex_upload barrier 2 done", SWEET_VK_TAG);
	if (vk->EndCommandBuffer(cb) != VK_SUCCESS || sweet_vk_cmd_submit(vk, cb) != 0) {
		sweet_vk_cmd_free(vk, cb);
		return -1;
	}
	smtl_log("%s: tex_upload submitted", SWEET_VK_TAG);
	sweet_vk_cmd_free(vk, cb);
	return 0;
}

/* Read the rectangle x,y w*h of level 0 back into `pixels` (the whole image's rows, `bpr` apart). */
static int
sweet_vk_tex_download_rect_unlocked(struct sweet_vk *vk, struct sweet_vk_tex *t, uint32_t x, uint32_t y, uint32_t w,
    uint32_t h, void *pixels, unsigned bpr)
{
	VkBufferImageCopy region = { 0 };
	VkCommandBuffer cb;
	int cached;
	const uint8_t *src;
	size_t row_bytes;

	if (pixels == NULL || bpr < t->width * t->bpp || w == 0 || h == 0 || x >= t->width || y >= t->height ||
	    w > t->width - x || h > t->height - y) {
		return -1;
	}
	smtl_log("%s: tex_download %ux%u (layout %d)", SWEET_VK_TAG, t->width, t->height, t->layout);
	cached = sweet_vk_read_stage_unlocked(vk, (VkDeviceSize)t->width * t->height * t->bpp) == 0;
	if (!cached && sweet_vk_tex_stage_unlocked(vk, t) != 0) {
		return -1;
	}
	cb = sweet_vk_cmd_begin(vk);
	if (cb == VK_NULL_HANDLE) {
		return -1;
	}
	sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
	region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	region.imageSubresource.layerCount = 1;
	region.imageOffset.x = (int32_t)x;
	region.imageOffset.y = (int32_t)y;
	region.imageExtent.width = w;
	region.imageExtent.height = h;
	region.imageExtent.depth = 1;
	vk->CmdCopyImageToBuffer(cb, t->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
	    cached ? stage_read.buf : stage_shared.buf, 1, &region);
	sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
	if (cached) {
		/* make the transfer write available to the host before vkQueueWaitIdle returns (spec, "Host
		 * Write Ordering" / "Memory Dependencies": host reads need a dependency with VK_ACCESS_HOST_READ) */
		VkMemoryBarrier mb = { 0 };

		mb.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
		mb.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
		mb.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
		vk->CmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &mb, 0,
		    NULL, 0, NULL);
	}
	if (vk->EndCommandBuffer(cb) != VK_SUCCESS || sweet_vk_cmd_submit(vk, cb) != 0) {
		sweet_vk_cmd_free(vk, cb);
		return -1;
	}
	sweet_vk_cmd_free(vk, cb);
	if (cached && !stage_read.coherent) {
		VkMappedMemoryRange range = { 0 };

		range.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE;
		range.memory = stage_read.mem;
		range.size = VK_WHOLE_SIZE;
		(void)vk->InvalidateMappedMemoryRanges(vk->dev, 1, &range);
	}
	src = (const uint8_t *)(cached ? stage_read.map : stage_shared.map);
	row_bytes = (size_t)w * t->bpp;
	if (x == 0 && w == t->width && (size_t)bpr == row_bytes) {
		memcpy((uint8_t *)pixels + (size_t)y * bpr, src, row_bytes * h);
		return 0;
	}
	for (uint32_t row = 0; row < h; row++) {
		memcpy((uint8_t *)pixels + (size_t)(y + row) * bpr + (size_t)x * t->bpp, src + (size_t)row * row_bytes,
		    row_bytes);
	}
	return 0;
}

static int
sweet_vk_tex_download_unlocked(struct sweet_vk *vk, struct sweet_vk_tex *t, void *pixels, unsigned bpr)
{
	return sweet_vk_tex_download_rect_unlocked(vk, t, 0, 0, t->width, t->height, pixels, bpr);
}

/* One texel of level 0 as stored (bpp bytes, at most 16), for the SMTL_CA_WATCH diagnostic. */
static int
sweet_vk_tex_read_texel_unlocked(struct sweet_vk *vk, struct sweet_vk_tex *t, uint32_t x, uint32_t y, uint8_t *out)
{
	VkBufferImageCopy region = { 0 };
	VkCommandBuffer cb;

	if (x >= t->width || y >= t->height || t->bpp == 0 || t->bpp > 16 || t->image == VK_NULL_HANDLE) {
		return -1;
	}
	if (sweet_vk_tex_stage_unlocked(vk, t) != 0) {
		return -1;
	}
	cb = sweet_vk_cmd_begin(vk);
	if (cb == VK_NULL_HANDLE) {
		return -1;
	}
	sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
	region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	region.imageSubresource.layerCount = 1;
	region.imageOffset.x = (int32_t)x;
	region.imageOffset.y = (int32_t)y;
	region.imageExtent.width = 1;
	region.imageExtent.height = 1;
	region.imageExtent.depth = 1;
	vk->CmdCopyImageToBuffer(cb, t->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, stage_shared.buf, 1, &region);
	sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
	if (vk->EndCommandBuffer(cb) != VK_SUCCESS || sweet_vk_cmd_submit(vk, cb) != 0) {
		sweet_vk_cmd_free(vk, cb);
		return -1;
	}
	sweet_vk_cmd_free(vk, cb);
	memcpy(out, stage_shared.map, t->bpp);
	return 0;
}

/* ---- M5: CA's draws --------------------------------------------------------------------------- */

static int
sweet_vk_ca_pipeline2_unlocked(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor,
    int dst_factor, const uint32_t *vert, size_t vert_bytes, const uint32_t *frag, size_t frag_bytes,
    const struct ca_vertex_attr *attrs, unsigned attr_count, const struct ca_vertex_buf *bufs,
    unsigned buf_count, int topology, VkPipeline *pipeline, VkPipelineLayout *layout,
    VkRenderPass *pass)
{
	return sweet_vk_ca_pipeline3(vk, vk_format, blend_enable, src_factor, dst_factor, src_factor, dst_factor, 0,
	    vert, vert_bytes, frag, frag_bytes, attrs, attr_count, bufs, buf_count, topology, pipeline, layout, pass);
}

/* app: 1 = the buffer-argument layout of app modules (app_pipeline_layout), 0 = CA's push-constant layout */
static int
sweet_vk_ca_pipeline3_unlocked(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor,
    int dst_factor, int src_alpha_factor, int dst_alpha_factor, int app, const uint32_t *vert, size_t vert_bytes,
    const uint32_t *frag, size_t frag_bytes, const struct ca_vertex_attr *attrs, unsigned attr_count,
    const struct ca_vertex_buf *bufs, unsigned buf_count, int topology, VkPipeline *pipeline,
    VkPipelineLayout *layout, VkRenderPass *pass)
{
	VkAttachmentDescription att = { 0 };
	VkAttachmentReference att_ref = { 0 };
	VkSubpassDescription sub = { 0 };
	VkRenderPassCreateInfo rpci = { 0 };
	VkShaderModuleCreateInfo smci = { 0 };
	VkShaderModule vs = VK_NULL_HANDLE, fs = VK_NULL_HANDLE;
	VkPipelineShaderStageCreateInfo stages[2] = { { 0 } };
	VkVertexInputBindingDescription binds[8];
	VkVertexInputAttributeDescription attr[16];
	VkPipelineVertexInputStateCreateInfo vi = { 0 };
	VkPipelineInputAssemblyStateCreateInfo ia = { 0 };
	VkPipelineViewportStateCreateInfo vp = { 0 };
	VkPipelineRasterizationStateCreateInfo rs = { 0 };
	VkPipelineMultisampleStateCreateInfo ms = { 0 };
	VkPipelineColorBlendAttachmentState cba = { 0 };
	VkPipelineColorBlendStateCreateInfo cb = { 0 };
	VkDynamicState dyn[2] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
	VkPipelineDynamicStateCreateInfo ds = { 0 };
	VkGraphicsPipelineCreateInfo gpci = { 0 };
	int ret = -1;

	if (attr_count > 16 || buf_count > 8) {
		return -1;
	}
	att.format = (VkFormat)vk_format;
	att.samples = VK_SAMPLE_COUNT_1_BIT;
	att.loadOp = VK_ATTACHMENT_LOAD_OP_LOAD;	/* the pass itself sets clear via the begin info */
	att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
	att.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
	att.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
	att.initialLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	att.finalLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	att_ref.attachment = 0;
	att_ref.layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
	svk_sub_color(vk, &sub, &att_ref);
	rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
	rpci.attachmentCount = 1;
	rpci.pAttachments = &att;
	rpci.subpassCount = 1;
	rpci.pSubpasses = &sub;
	smtl_log("%s: ca_pipeline2 enter fmt %d attrs %u bufs %u topo %d", SWEET_VK_TAG, vk_format,
	    attr_count, buf_count, topology);
	if (vk->CreateRenderPass(vk->dev, &rpci, NULL, pass) != VK_SUCCESS) {
		return -1;
	}
	svk_pass_note(*pass, vk_format, 1);	/* loadOp load */
	smci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
	smci.codeSize = vert_bytes;
	smci.pCode = vert;
	if (vk->CreateShaderModule(vk->dev, &smci, NULL, &vs) != VK_SUCCESS) {
		goto out;
	}
	smci.codeSize = frag_bytes;
	smci.pCode = frag;
	if (vk->CreateShaderModule(vk->dev, &smci, NULL, &fs) != VK_SUCCESS) {
		goto out;
	}
	smtl_log("%s: ca_pipeline2 modules ok", SWEET_VK_TAG);
	stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
	stages[0].module = vs;
	stages[0].pName = "main";
	stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
	stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
	stages[1].module = fs;
	stages[1].pName = "main";
	for (unsigned i = 0; i < buf_count; i++) {
		binds[i].binding = i;
		binds[i].stride = bufs[i].stride;
		binds[i].inputRate = bufs[i].per_instance ? VK_VERTEX_INPUT_RATE_INSTANCE :
		    VK_VERTEX_INPUT_RATE_VERTEX;
	}
	for (unsigned i = 0; i < attr_count; i++) {
		attr[i].location = (uint32_t)attrs[i].location;
		attr[i].binding = attrs[i].buffer;
		attr[i].format = (VkFormat)attrs[i].vk_format;
		attr[i].offset = attrs[i].offset;
	}
	vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
	vi.vertexBindingDescriptionCount = buf_count;
	vi.pVertexBindingDescriptions = buf_count ? binds : NULL;
	vi.vertexAttributeDescriptionCount = attr_count;
	vi.pVertexAttributeDescriptions = attr_count ? attr : NULL;
	ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
	ia.topology = (VkPrimitiveTopology)topology;
	ia.primitiveRestartEnable = VK_FALSE;
	vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
	vp.viewportCount = 1;
	vp.scissorCount = 1;
	ds.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
	ds.dynamicStateCount = 2;
	ds.pDynamicStates = dyn;
	rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
	rs.polygonMode = VK_POLYGON_MODE_FILL;
	rs.cullMode = VK_CULL_MODE_NONE;
	rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
	rs.lineWidth = 1.0f;
	ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
	ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
	cba.blendEnable = blend_enable ? VK_TRUE : VK_FALSE;
	cba.srcColorBlendFactor = (VkBlendFactor)src_factor;
	cba.dstColorBlendFactor = (VkBlendFactor)dst_factor;
	cba.colorBlendOp = VK_BLEND_OP_ADD;
	cba.srcAlphaBlendFactor = (VkBlendFactor)src_alpha_factor;
	cba.dstAlphaBlendFactor = (VkBlendFactor)dst_alpha_factor;
	cba.alphaBlendOp = VK_BLEND_OP_ADD;
	cba.colorWriteMask = 0xf;
	cb.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
	cb.attachmentCount = 1;
	cb.pAttachments = &cba;
	if ((app ? app_pipeline_layout(vk, layout) : ca_pipeline_layout(vk, layout)) != 0) {
		goto out;
	}
	smtl_log("%s: ca_pipeline2 layout %p renderpass %p", SWEET_VK_TAG, *layout, *pass);
	gpci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
	gpci.stageCount = 2;
	gpci.pStages = stages;
	gpci.pVertexInputState = &vi;
	gpci.pInputAssemblyState = &ia;
	gpci.pViewportState = &vp;
	gpci.pRasterizationState = &rs;
	gpci.pMultisampleState = &ms;
	gpci.pColorBlendState = &cb;
	gpci.pDynamicState = &ds;
	gpci.layout = *layout;
	gpci.renderPass = *pass;
	{
		VkResult pr;

		svk_stderr_drain();	/* earlier output keeps its own tag */
		pr = vk->CreateGraphicsPipelines(vk->dev, VK_NULL_HANDLE, 1, &gpci, NULL, pipeline);
		svk_stderr_drain();

		if (pr != VK_SUCCESS) {
			smtl_log("%s: ca_pipeline2 create -> %d", SWEET_VK_TAG, pr);
			goto out;
		}
	}
	smtl_log("%s: ca_pipeline2 pipeline %p", SWEET_VK_TAG, *pipeline);
	ret = 0;
out:
	if (vs != VK_NULL_HANDLE) {
		PFN_vkDestroyShaderModule d = (PFN_vkDestroyShaderModule)vk_get(vk->gipa, vk->instance,
		    "vkDestroyShaderModule");
		if (d != NULL) d(vk->dev, vs, NULL);
	}
	if (fs != VK_NULL_HANDLE) {
		PFN_vkDestroyShaderModule d = (PFN_vkDestroyShaderModule)vk_get(vk->gipa, vk->instance,
		    "vkDestroyShaderModule");
		if (d != NULL) d(vk->dev, fs, NULL);
	}
	return ret;
}

#define CA_TEX_SLOTS 32
static VkSampler ca_default_sampler;
/* M7: constexpr samplers by their metal2vulkan word (sampler.rs: bits 0-2/3-5/6-8 address s/t/r, 0 clamp to zero
 * or border, 1 edge, 2 repeat, 3 mirrored repeat; 9-10/11-12 mag/min filter, 1 linear) and the framebuffer-fetch copy */
static struct { uint32_t word; VkSampler s; } ca_cx[8];
static struct sweet_vk_tex ca_shadow;

static VkSampler
ca_constexpr_sampler(struct sweet_vk *vk, uint32_t w)
{
	static const int mode[4] = { 3, 2, 0, 1 };	/* -> VkSamplerAddressMode */
	VkSamplerCreateInfo sci = { 0 };
	unsigned i;

	for (i = 0; i < 8 && ca_cx[i].s != VK_NULL_HANDLE; i++) {
		if (ca_cx[i].word == w) {
			return ca_cx[i].s;
		}
	}
	if (i == 8 || vk->CreateSampler == NULL) {
		return VK_NULL_HANDLE;
	}
	sci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
	sci.magFilter = ((w >> 9) & 3) == 1 ? VK_FILTER_LINEAR : VK_FILTER_NEAREST;
	sci.minFilter = ((w >> 11) & 3) == 1 ? VK_FILTER_LINEAR : VK_FILTER_NEAREST;
	sci.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
	sci.addressModeU = (VkSamplerAddressMode)mode[(w & 7) & 3];
	sci.addressModeV = (VkSamplerAddressMode)mode[((w >> 3) & 7) & 3];
	sci.addressModeW = (VkSamplerAddressMode)mode[((w >> 6) & 7) & 3];
	sci.maxLod = VK_LOD_CLAMP_NONE;
	if (vk->CreateSampler(vk->dev, &sci, NULL, &ca_cx[i].s) != VK_SUCCESS) {
		ca_cx[i].s = VK_NULL_HANDLE;
		return VK_NULL_HANDLE;
	}
	ca_cx[i].word = w;
	smtl_log("%s: M7 constexpr sampler %#x (mag %d min %d address %d/%d)", SWEET_VK_TAG, w, sci.magFilter,
	    sci.minFilter, sci.addressModeU, sci.addressModeV);
	return ca_cx[i].s;
}
static VkDescriptorPool ca_desc_pool;
static VkCommandBuffer svk_batch_begin(struct sweet_vk *vk);

/*
 * A pool of descriptor sets for CA draws, one set per draw. With 64 sets CA's animations (4352 draws per 2 s) filled it
 * 62 times per 2 s and the waits before its resets took 772 of those ms (SMTL_PERF "cause: pool", run
 * cycle-20261221T103045Z). 1024 sets first, 64 if the driver refuses that much. 0, or -1.
 */
static int
svk_make_desc_pool(struct sweet_vk *vk, VkDescriptorPool *out)
{
	static const uint32_t try_sets[2] = { 1024, 64 };

	*out = VK_NULL_HANDLE;
	for (unsigned k = 0; k < 2 && *out == VK_NULL_HANDLE; k++) {
		VkDescriptorPoolSize sizes[3];
		VkDescriptorPoolCreateInfo pci = { 0 };
		uint32_t n = try_sets[k];

		sizes[0].type = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
		sizes[0].descriptorCount = CA_TEX_SLOTS * n;
		sizes[1].type = VK_DESCRIPTOR_TYPE_SAMPLER;
		sizes[1].descriptorCount = CA_TEX_SLOTS * n;
		sizes[2].type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;	/* M6: app buffer arguments */
		sizes[2].descriptorCount = APP_VERT_BUFS * 2 * n;
		pci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
		pci.maxSets = n;
		pci.poolSizeCount = 3;
		pci.pPoolSizes = sizes;
		if (vk->CreateDescriptorPool(vk->dev, &pci, NULL, out) != VK_SUCCESS) {
			*out = VK_NULL_HANDLE;
		} else {
			smtl_log("%s: CA descriptor pool of %u sets", SWEET_VK_TAG, n);
		}
	}
	return *out != VK_NULL_HANDLE ? 0 : -1;
}

static VkSampler
ca_sampler(struct sweet_vk *vk)
{
	VkSamplerCreateInfo sci = { 0 };

	if (ca_default_sampler != VK_NULL_HANDLE) {
		return ca_default_sampler;
	}
	if (vk->CreateSampler == NULL) {
		return VK_NULL_HANDLE;
	}
	sci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
	sci.magFilter = VK_FILTER_LINEAR;
	sci.minFilter = VK_FILTER_LINEAR;
	sci.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
	sci.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
	sci.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
	sci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
	sci.maxLod = 0.0f;
	if (vk->CreateSampler(vk->dev, &sci, NULL, &ca_default_sampler) != VK_SUCCESS) {
		ca_default_sampler = VK_NULL_HANDLE;
	}
	return ca_default_sampler;
}

/*
 * Merged render passes (2026-12-27, SMTL_VK_MERGE=0 turns it off). Every CA draw was its own VkRenderPass with loadOp
 * load and storeOp store, so on the Mali tiler each draw read and wrote back every tile under its render area: with
 * ~130 draws per frame on the 1440x3120 panel (CA scissors are mostly the whole target) a swipe frame took 30-40 ms
 * of GPU time from submit to fence (perf frames, run cycle-20261227T020407Z) while the GL path, which keeps a frame's
 * draws to one framebuffer in one pass, gave twice the distinct frames. Now consecutive draws into the same
 * framebuffer are kept back here and recorded into ONE render pass whose render area is the union of their
 * scissors, as soon as anything else has to be recorded: a draw into another target or level, a draw that needs a
 * barrier, a clear or a framebuffer-fetch copy first, an upload, a mip chain, a panel twin blit, or the batch's end
 * (svk_batch_flush_unlocked_why). Only passes that load their attachment are merged (svk_pass_loads): a clearing
 * pass per draw cleared its area each time. Draw order, pipelines, descriptor sets, push constants, viewports and
 * scissors stay as they were recorded; draws in one Vulkan subpass are blended in submission order.
 */
#define SVK_PEND_MAX 256
#define SVK_PEND_PUSH 256	/* PanVK's maxPushConstantsSize (see ca_pipeline) */
struct svk_pdraw {
	VkPipeline pipe;
	VkPipelineLayout layout;
	VkDescriptorSet set;
	int app;
	uint32_t push_len;
	uint8_t push[SVK_PEND_PUSH];
	VkBuffer vb[8];
	VkDeviceSize vboff[8];
	unsigned vbo_count;
	VkBuffer ibo;
	VkDeviceSize ibo_off;
	int index_type;
	uint32_t index_count, vertex_count;
	VkViewport vp;
	VkRect2D sc;
	int cover;			/* opaque cover rectangle (ca_draw cover_*), clipped to sc */
	int32_t cx0, cy0, cx1, cy1;
};
/*
 * Fetch groups (2026-12-27): a framebuffer-fetch draw needs the target as it was just before it, copied into ca_shadow, so it
 * ended the merged pass (1500 pass ends per 2 s in swipes, perf pass ends of run cycle-20261227T023210Z). Now a fetch draw
 * splits the open pass instead: the draws before the split go out as one pass, then ONE copy of every fetch region of the group,
 * then the draws from the split on as a second pass. A later fetch draw joins the same group when its copy region does not
 * overlap the scissor of any draw of the group before it (dirty[]): the target there is still what the copy saw. CA's scissors
 * are cut to the vertex bounds for these draws (SweetMetal.m, SMTL_BOUNDS_SCISSOR), so icons and labels side by side stay one
 * group. SVK_NOSPLIT = no fetch draw in the open pass.
 */
#define SVK_NOSPLIT 0xFFFFFFFFu
#define SVK_PEND_COPIES 64
#define SVK_PEND_DIRTY 128
/*
 * Two open merged passes (2026-12-27, SMTL_VK_SIDE=0 = one): a draw into another target ended the open pass even when it had
 * nothing to do with it (790-1290 "target" pass ends per 2 s in swipes, run cycle-20261227T034604Z), and the next draw into
 * the big CA target reloaded and stored its whole area again. Now a second pass (the side pass) opens for the other target and
 * the first stays open, as long as neither needs the other: the new draw samples no image the open pass draws into, and the open
 * pass samples nothing the new draw writes or changes the layout of (reads[]). A draw that does need it ends that pass first.
 * The passes are independent, so they go out in the order they were opened. Anything recorded outside ca_draw (uploads, mip
 * chains, panel twins, the batch end) ends both.
 */
#define SVK_PEND_READS 32
struct svk_pendpass {
	struct sweet_vk *vk;
	VkCommandBuffer cb;
	VkFramebuffer fb;
	VkRenderPass pass;
	struct sweet_vk_tex *target;	/* the framebuffer's image (level 0 when split is set) */
	unsigned n;
	unsigned split;			/* first draw after the group's copy, SVK_NOSPLIT = none */
	unsigned ncp, ndirty;
	unsigned order;			/* when it was opened (the passes go out oldest first) */
	unsigned nreads;
	int reads_full;			/* reads[] overflowed: depends on everything */
	struct sweet_vk_tex *reads[SVK_PEND_READS];	/* images its draws sample (ca_shadow for fetch draws) */
	VkImageCopy cp[SVK_PEND_COPIES];
	VkRect2D dirty[SVK_PEND_DIRTY];
	struct svk_pdraw d[SVK_PEND_MAX];
};
static struct svk_pendpass svk_pp[2] = { { .split = SVK_NOSPLIT }, { .split = SVK_NOSPLIT } };
static struct svk_pendpass *svk_pcur = &svk_pp[0];
static unsigned svk_pp_order;
#define svk_pend (*svk_pcur)
static unsigned long svk_pend_passes, svk_pend_draws;
static unsigned long long svk_tile_bytes;	/* copied between tiled images and their surfaces (perf) */
/* why an open merged pass was ended by a draw (perf): 0 other target, 1 other batch, 2 pass, 3 clear, 4 fetch, 5 target barrier,
 * 6 reads its target, 7 texture barrier, 8 full or perf; ends by uploads, mips, twins and batch ends are not counted */
/* [9]: fetch draws that joined a group, [10]: draws that opened a side pass (no pass end); the "target" ends [0] split by cause:
 * [11] the other open pass reads this draw's target, [12] this draw samples the other pass's target, [13] a third target (the
 * older pass goes out); [14]: draws that joined their pass with a barrier on a texture the pass does not read (SMTL_VK_BARJOIN) */
static unsigned long svk_pend_why[17];	/* [15]: targets renamed at a clear (SMTL_VK_RENAME), [16]: of them from a new image */	/* render passes begun for CA draws, and the draws in them (perf) */

static int
svk_merge_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_VK_MERGE");

		on = e == NULL || *e != '0';
	}
	return on;
}

static void svk_barriers2(struct sweet_vk *vk, VkCommandBuffer cb, struct sweet_vk_tex *a, int la, uint32_t afirst,
    uint32_t acount, struct sweet_vk_tex *b, int lb, uint32_t bfirst, uint32_t bcount);

/*
 * SMTL_PASS_DUMP="TxN" (diagnostic, default off): T seconds after the first CA draw, log every render pass of the next N batches
 * ("PASS m" merged, "PASS s" a single draw's own pass) with its target, render area and draws, and "PASS batch end" per batch.
 * Shows which full-target passes a frame has (each loads and stores its whole area).
 */
static int svk_dump_left = -1;
static uint64_t svk_dump_t;
/* each dump line carries a sequence number (smtl_log never limits "PASS " lines) */
unsigned sweet_vk_dump_seq;

static int
svk_dump_on(void)
{
	if (svk_dump_left < 0) {
		const char *e = getenv("SMTL_PASS_DUMP");
		unsigned t = 0, n = 0;

		svk_dump_left = 0;
		if (e != NULL && sscanf(e, "%ux%u", &t, &n) == 2 && n > 0) {
			svk_dump_left = (int)n;
			svk_dump_t = clock_gettime_nsec_np(CLOCK_MONOTONIC) + (uint64_t)t * 1000000000ull;
		}
	}
	return svk_dump_left > 0 && clock_gettime_nsec_np(CLOCK_MONOTONIC) >= svk_dump_t;
}

int
sweet_vk_dump_active(void)
{
	return svk_dump_on();
}

/*
 * Load skip (2026-12-27, SMTL_LOAD_SKIP=0 = off): a merged pass whose first draw is an opaque cover of the whole render
 * area need not load the target there: it begins with a compatible render pass whose loadOp is DONT_CARE. A full-target pass
 * loads 11 MB (SMTL_PASS_TIME: 1.2-2.7 ms each); CA starts the home screen and the display composite with such draws.
 */
static unsigned long svk_load_skips;
static unsigned long long svk_load_skip_px;
static struct { VkRenderPass load, dc; } svk_dc[16];
static unsigned svk_dc_n;

static int
svk_load_skip_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_LOAD_SKIP");

		on = e == NULL || *e != '0';
	}
	return on;
}

/* the DONT_CARE twin of a CA render pass (same attachment and subpass, so compatible), or VK_NULL_HANDLE */
static VkRenderPass
svk_pass_dontcare(struct sweet_vk *vk, VkRenderPass load)
{
	VkAttachmentDescription att = { 0 };
	VkAttachmentReference ref = { 0 };
	VkSubpassDescription sub = { 0 };
	VkRenderPassCreateInfo rpci = { 0 };
	VkRenderPass dc = VK_NULL_HANDLE;
	int fmt = -1;

	for (unsigned i = 0; i < svk_dc_n; i++) {
		if (svk_dc[i].load == load) {
			return svk_dc[i].dc;
		}
	}
	for (unsigned i = svk_pass_formats; i-- > 0; ) {
		if (svk_pass_format[i].pass == load) {
			fmt = svk_pass_format[i].format;
			break;
		}
	}
	if (fmt < 0 || svk_dc_n >= sizeof(svk_dc) / sizeof(svk_dc[0])) {
		return VK_NULL_HANDLE;
	}
	att.format = (VkFormat)fmt;
	att.samples = VK_SAMPLE_COUNT_1_BIT;
	att.loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
	att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
	att.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
	att.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
	att.initialLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	att.finalLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	ref.attachment = 0;
	ref.layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
	sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
	svk_sub_color(vk, &sub, &ref);
	rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
	rpci.attachmentCount = 1;
	rpci.pAttachments = &att;
	rpci.subpassCount = 1;
	rpci.pSubpasses = &sub;
	if (vk->CreateRenderPass(vk->dev, &rpci, NULL, &dc) != VK_SUCCESS) {
		dc = VK_NULL_HANDLE;
	}
	svk_dc[svk_dc_n].load = load;
	svk_dc[svk_dc_n].dc = dc;
	svk_dc_n++;
	smtl_log("%s: load skip pass for format %d: %p", SWEET_VK_TAG, fmt, (void *)dc);
	return dc;
}

/* draws [from, to) of the open merged pass as one render pass over the union of their scissors */
static void
svk_pend_emit(unsigned from, unsigned to)
{
	struct sweet_vk *vk = svk_pend.vk;
	VkRenderPassBeginInfo rpbi = { 0 };
	VkClearValue cv = { 0 };
	VkPipeline bound = VK_NULL_HANDLE;
	int32_t x0 = INT32_MAX, y0 = INT32_MAX, x1 = INT32_MIN, y1 = INT32_MIN;

	if (from >= to) {
		return;
	}
	for (unsigned i = from; i < to; i++) {
		const VkRect2D *r = &svk_pend.d[i].sc;

		x0 = r->offset.x < x0 ? r->offset.x : x0;
		y0 = r->offset.y < y0 ? r->offset.y : y0;
		x1 = r->offset.x + (int32_t)r->extent.width > x1 ? r->offset.x + (int32_t)r->extent.width : x1;
		y1 = r->offset.y + (int32_t)r->extent.height > y1 ? r->offset.y + (int32_t)r->extent.height : y1;
	}
	rpbi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
	rpbi.renderPass = svk_pend.pass;
	rpbi.framebuffer = svk_pend.fb;
	rpbi.renderArea.offset.x = x0;
	rpbi.renderArea.offset.y = y0;
	rpbi.renderArea.extent.width = (uint32_t)(x1 - x0);
	rpbi.renderArea.extent.height = (uint32_t)(y1 - y0);
	rpbi.clearValueCount = 1;
	rpbi.pClearValues = &cv;	/* not used: only loading passes are merged */
	if (svk_load_skip_on() && svk_pend.d[from].cover && svk_pend.d[from].cx0 <= x0 && svk_pend.d[from].cy0 <= y0 &&
	    svk_pend.d[from].cx1 >= x1 && svk_pend.d[from].cy1 >= y1) {
		VkRenderPass dc = svk_pass_dontcare(vk, svk_pend.pass);

		if (dc != VK_NULL_HANDLE) {
			rpbi.renderPass = dc;
			svk_load_skips++;
			svk_load_skip_px += (unsigned long long)(x1 - x0) * (unsigned long long)(y1 - y0);
		}
	}
	vk->CmdBeginRenderPass(svk_pend.cb, &rpbi, VK_SUBPASS_CONTENTS_INLINE);
	for (unsigned i = from; i < to; i++) {
		struct svk_pdraw *p = &svk_pend.d[i];

		if (p->pipe != bound) {
			vk->CmdBindPipeline(svk_pend.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->pipe);
			bound = p->pipe;
		}
		vk->CmdSetViewport(svk_pend.cb, 0, 1, &p->vp);
		vk->CmdSetScissor(svk_pend.cb, 0, 1, &p->sc);
		if (p->app) {
			vk->CmdBindDescriptorSets(svk_pend.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->layout, 0, 1, &p->set, 0, NULL);
		} else {
			if (p->push_len > 0) {
				vk->CmdPushConstants(svk_pend.cb, p->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
				    0, p->push_len, p->push);
			}
			vk->CmdBindDescriptorSets(svk_pend.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->layout, 1, 1, &p->set, 0, NULL);
			if (p->vbo_count) {
				vk->CmdBindVertexBuffers(svk_pend.cb, 0, p->vbo_count, p->vb, p->vboff);
			}
		}
		if (p->index_count) {
			vk->CmdBindIndexBuffer(svk_pend.cb, p->ibo, p->ibo_off, (VkIndexType)p->index_type);
			vk->CmdDrawIndexed(svk_pend.cb, p->index_count, 1, 0, 0, 0);
		} else {
			vk->CmdDraw(svk_pend.cb, p->vertex_count, 1, 0, 0);
		}
	}
	vk->CmdEndRenderPass(svk_pend.cb);
	if (svk_pt_on()) {
		uint64_t a = ((uint64_t)(x1 - x0) * (uint64_t)(y1 - y0)) >> 10;

		(void)svk_ts_write(vk, svk_pend.cb, 0x80000000u | (uint32_t)(a > 0x7fffffff ? 0x7fffffff : a), 0);
	}
	svk_pend_passes++;
	svk_pend_draws += to - from;
	if (svk_dump_on()) {
		double px = 0;

		for (unsigned i = from; i < to; i++) {
			px += (double)svk_pend.d[i].sc.extent.width * svk_pend.d[i].sc.extent.height;
		}
		smtl_log("PASS %u m target %ux%u fmt %d area %d,%d %ux%u (%.2f Mpx) draws %u (%.2f Mpx drawn)", ++sweet_vk_dump_seq, svk_pend.target->width,
		    svk_pend.target->height, svk_pend.target->vk_format, x0, y0, (unsigned)(x1 - x0), (unsigned)(y1 - y0),
		    (double)(x1 - x0) * (y1 - y0) / 1e6, to - from, px / 1e6);
	}
}

static void
svk_pend_close_cur(void)
{
	struct sweet_vk *vk = svk_pend.vk;
	unsigned n = svk_pend.n, split = svk_pend.split;

	if (n == 0) {
		return;
	}
	svk_pend.n = 0;
	svk_pend.split = SVK_NOSPLIT;
	if (split == SVK_NOSPLIT || split > n) {
		svk_pend_emit(0, n);
		return;
	}
	svk_pend_emit(0, split);
	/* the group's copy: the target as the draws before the split left it, at every fetch region of the group */
	svk_barriers2(vk, svk_pend.cb, svk_pend.target, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, 0,
	    svk_pend.target->levels ? svk_pend.target->levels : 1, &ca_shadow, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 0, 1);
	if (svk_pend.ncp > 0) {
		vk->CmdCopyImage(svk_pend.cb, svk_pend.target->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, ca_shadow.image,
		    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, svk_pend.ncp, svk_pend.cp);
	}
	svk_barriers2(vk, svk_pend.cb, &ca_shadow, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, 0, 1, svk_pend.target,
	    VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, 0, 1);
	svk_pend_emit(split, n);
}

/* end every open merged pass, oldest first */
static void
svk_pend_close(void)
{
	struct svk_pendpass *keep = svk_pcur;

	for (int k = 0; k < 2; k++) {
		struct svk_pendpass *a = &svk_pp[0], *b = &svk_pp[1];
		struct svk_pendpass *first = a->n && (!b->n || a->order < b->order) ? a : b;

		if (first->n == 0) {
			break;
		}
		svk_pcur = first;
		svk_pend_close_cur();
	}
	svk_pcur = keep;
}

static int
svk_side_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_VK_SIDE");

		on = e == NULL || *e != '0';
	}
	return on;
}

/*
 * SMTL_VK_BARJOIN=1 (2026-12-28, default off until checked by eye): a draw whose texture needs a barrier joins the open pass of
 * its target when that pass samples nothing of the texture. The barrier is recorded at once, the open pass only when it ends, so
 * the barrier still lies before all of the pass's draws, none of which reads the texture. "texture barrier" ended 570-750 passes
 * per 2 s in swipes (perf pass ends, runs cycle-20261228T012101Z and T014332Z). The other open pass is already checked this way.
 */
static int
svk_barjoin_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_VK_BARJOIN");

		on = e != NULL && *e == '1';
	}
	return on;
}

static int
svk_pp_reads(const struct svk_pendpass *q, const struct sweet_vk_tex *t)
{
	if (q->reads_full) {
		return 1;
	}
	for (unsigned i = 0; i < q->nreads; i++) {
		if (q->reads[i] == t) {
			return 1;
		}
	}
	return 0;
}

static void
svk_pp_note_read(struct svk_pendpass *q, struct sweet_vk_tex *t)
{
	if (t == NULL || svk_pp_reads(q, t)) {
		return;
	}
	if (q->nreads >= SVK_PEND_READS) {
		q->reads_full = 1;
		return;
	}
	q->reads[q->nreads++] = t;
}

/*
 * SMTL_VK_RENAME=1 (2026-12-28, default off until checked by eye): CA renders a folder icon or backdrop into a small target,
 * samples it in the big target, clears it and renders the next one: each clear ended the open pass of the big target, which
 * still sampled the old contents, and the big target was loaded and stored again (SMTL_PASS_DUMP of a swipe frame, run
 * cycle-20261228T023313Z: 5 passes on 1125x2436 a frame, 3 of them cut by clears of 1125x1344). A clear throws the whole
 * level away (CmdClearColorImage), so the target may take a new image there: the open pass keeps sampling the old image,
 * which waits as a zombie until its batch has run and then becomes a spare for the next rename of that size. Only plain
 * single-level images of 4 bytes a pixel (no IOSurface memory, no tiled twin, not the fetch shadow) whose own target pass is
 * not open; the open passes forget that they read the texture, since what they read is no longer it.
 */
static int
svk_rename_on(void)
{
	static int on = -1;

	if (on < 0) {
		const char *e = getenv("SMTL_VK_RENAME");

		on = e != NULL && *e == '1';
	}
	return on;
}

static void
svk_rename(struct sweet_vk *vk, struct sweet_vk_tex *t)
{
	struct sweet_vk_tex nt, old;
	int read = 0, fresh = 0;
	unsigned i;

	if (t->levels > 1 || t->tiled || t->lin_image != VK_NULL_HANDLE || t == &ca_shadow || t->bpp != 4 ||
	    t->image == VK_NULL_HANDLE || sweet_vk_tex_imported(t)) {
		return;
	}
	for (int k = 0; k < 2; k++) {
		const struct svk_pendpass *q = &svk_pp[k];

		if (q->n == 0) {
			continue;
		}
		if (q->target == t || q->reads_full) {
			return;
		}
		read |= svk_pp_reads(q, t);
	}
	if (!read) {
		return;
	}
	for (i = 0; i < svk_nspare; i++) {
		if (svk_spare[i].width == t->width && svk_spare[i].height == t->height && svk_spare[i].vk_format == t->vk_format &&
		    svk_spare[i].levels <= 1) {
			break;
		}
	}
	if (i < svk_nspare) {
		nt = svk_spare[i];
		svk_spare[i] = svk_spare[--svk_nspare];
	} else {
		memset(&nt, 0, sizeof(nt));
		if (sweet_vk_tex_create_unlocked(vk, t->vk_format, t->bpp, t->width, t->height, 1, &nt) != 0) {
			return;
		}
		fresh = 1;
	}
	old = *t;
	/* the staging buffer belongs to the texture, not to its image */
	nt.stage = old.stage;
	nt.stage_mem = old.stage_mem;
	nt.stage_map = old.stage_map;
	nt.stage_size = old.stage_size;
	old.stage = VK_NULL_HANDLE;
	old.stage_mem = VK_NULL_HANDLE;
	old.stage_map = NULL;
	old.stage_size = 0;
	if (!svk_zombie_add(2, &old, VK_NULL_HANDLE, VK_NULL_HANDLE)) {
		/* nothing in flight or no room: keep the image (and give the new one back) */
		nt.stage = VK_NULL_HANDLE;
		nt.stage_mem = VK_NULL_HANDLE;
		nt.stage_map = NULL;
		nt.stage_size = 0;
		svk_spare_put(vk, &nt);
		return;
	}
	*t = nt;
	for (int k = 0; k < 2; k++) {
		struct svk_pendpass *q = &svk_pp[k];
		unsigned m = 0;

		for (unsigned r = 0; r < q->nreads; r++) {
			if (q->reads[r] != t) {
				q->reads[m++] = q->reads[r];
			}
		}
		q->nreads = m;
	}
	svk_pend_why[15]++;
	svk_pend_why[16] += (unsigned long)fresh;
}

static int
svk_rect_overlap(const VkRect2D *a, const VkRect2D *b)
{
	return a->offset.x < b->offset.x + (int32_t)b->extent.width && b->offset.x < a->offset.x + (int32_t)a->extent.width &&
	    a->offset.y < b->offset.y + (int32_t)b->extent.height && b->offset.y < a->offset.y + (int32_t)a->extent.height;
}

/* 1 when recording a barrier on levels [first, first + count) of t to layout would emit one */
static int
svk_barrier_due(const struct sweet_vk_tex *t, int layout, uint32_t first, uint32_t count)
{
	if (t->levels <= 1) {
		return first == 0 && count > 0 && t->layout != layout;
	}
	for (uint32_t l = first; l < first + count && l < t->levels; l++) {
		if (t->llayout[l] != layout) {
			return 1;
		}
	}
	return 0;
}

static int
sweet_vk_ca_draw_unlocked(struct sweet_vk *vk, const struct ca_draw *d)
{
	VkFramebufferCreateInfo fci = { 0 };
	VkRenderPassBeginInfo rpbi = { 0 };
	VkClearValue clear_value = { 0 };
	VkViewport vp;
	VkRect2D sc;
	VkDescriptorSetAllocateInfo ai = { 0 };
	VkDescriptorSet set = VK_NULL_HANDLE;
	VkWriteDescriptorSet writes[2] = { { 0 } };
	VkDescriptorImageInfo images[CA_TEX_SLOTS];
	VkDescriptorImageInfo samplers[CA_TEX_SLOTS];
	VkBuffer vb[8];
	VkDeviceSize vboff[8];
	VkFramebuffer fb = VK_NULL_HANDLE;
	VkCommandBuffer cb;
	uint32_t lvl, lw, lh;	/* the mip level drawn and its size */
	int mergeable, fetch_ok, defer_fetch;
	VkRect2D fr = { { 0, 0 }, { 0, 0 } };	/* the fetch copy region */
	int ret = -1;

	if (d->target == NULL || d->target->view == VK_NULL_HANDLE || d->pipeline == VK_NULL_HANDLE) {
		return -1;
	}
	if (vk->CreateFramebuffer2 == NULL || vk->CreateSampler == NULL) {
		return -1;
	}
	if (d->pass == VK_NULL_HANDLE) {
		return -1;
	}
	/* One framebuffer per target and render pass, kept until the texture goes away: CA draws the same
	 * target many times per frame, and destroying it per draw was the first suspect for the abort after
	 * the pass (run cycle-20261207T030905Z). */
	lvl = d->target_level < d->target->levels ? d->target_level : 0;
	if (d->clear && lvl == 0 && svk_rename_on() && svk_merge_on() && svk_side_on()) {
		svk_rename(vk, d->target);
	}
	lw = d->target->width >> lvl ? d->target->width >> lvl : 1;
	lh = d->target->height >> lvl ? d->target->height >> lvl : 1;
	if (lvl > 0) {
		/* a render into mip level lvl (CA's variable blur builds its chain with draws, one level each) */
		struct sweet_vk_tex *tt = d->target;

		if (tt->lview[lvl] == VK_NULL_HANDLE) {
			VkImageViewCreateInfo vci = { 0 };

			vci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
			vci.image = tt->image;
			vci.viewType = VK_IMAGE_VIEW_TYPE_2D;
			vci.format = (VkFormat)tt->vk_format;
			vci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
			vci.subresourceRange.baseMipLevel = lvl;
			vci.subresourceRange.levelCount = 1;
			vci.subresourceRange.layerCount = 1;
			if (vk->CreateImageView(vk->dev, &vci, NULL, &tt->lview[lvl]) != VK_SUCCESS) {
				tt->lview[lvl] = VK_NULL_HANDLE;
				return -1;
			}
		}
		if (tt->lfb[lvl] == VK_NULL_HANDLE || !svk_pass_compatible(tt->lfb_pass[lvl], d->pass)) {
			if (tt->lfb[lvl] != VK_NULL_HANDLE) {
				PFN_vkDestroyFramebuffer df = (PFN_vkDestroyFramebuffer)vk_get(vk->gipa,
				    vk->instance, "vkDestroyFramebuffer");

				(void)svk_batch_flush_unlocked_why(2);	/* recorded draws may still use it */
				if (df != NULL) df(vk->dev, tt->lfb[lvl], NULL);
				tt->lfb[lvl] = VK_NULL_HANDLE;
			}
			fci.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
			fci.renderPass = d->pass;
			fci.attachmentCount = 1;
			fci.pAttachments = &tt->lview[lvl];
			fci.width = lw;
			fci.height = lh;
			fci.layers = 1;
			if (vk->CreateFramebuffer2(vk->dev, &fci, NULL, &tt->lfb[lvl]) != VK_SUCCESS) {
				tt->lfb[lvl] = VK_NULL_HANDLE;
				return -1;
			}
			tt->lfb_pass[lvl] = d->pass;
		}
	} else if (d->target->fb == VK_NULL_HANDLE || !svk_pass_compatible(d->target->fb_pass, d->pass)) {
		if (d->target->fb != VK_NULL_HANDLE) {
			PFN_vkDestroyFramebuffer df = (PFN_vkDestroyFramebuffer)vk_get(vk->gipa,
			    vk->instance, "vkDestroyFramebuffer");

			(void)svk_batch_flush_unlocked_why(2);	/* recorded draws may still use it */
			if (df != NULL) df(vk->dev, d->target->fb, NULL);
			d->target->fb = VK_NULL_HANDLE;
		}
		fci.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
		fci.renderPass = d->pass;
		fci.attachmentCount = 1;
		fci.pAttachments = &d->target->view;
		fci.width = d->target->width;
		fci.height = d->target->height;
		fci.layers = 1;
		if (vk->CreateFramebuffer2(vk->dev, &fci, NULL, &d->target->fb) != VK_SUCCESS) {
			return -1;
		}
		d->target->fb_pass = d->pass;
	}
	fb = lvl > 0 ? d->target->lfb[lvl] : d->target->fb;
	/*
	 * Descriptor sets (2026-12-26): a batch in a slot takes its sets from the slot's own pool, reset when the slot is reused
	 * (svk_batch_begin), so no pool reset has to wait for the queue (run cycle-20261226T231053Z: 110 "cause: pool" flushes,
	 * each a synchronous submit). The batch is opened here, before the set is taken. A full slot pool, or a batch on the
	 * shared pool, takes the old path: ca_desc_pool, reset after a synchronous flush.
	 */
	if (svk_batch_cb == VK_NULL_HANDLE) {
		svk_batch_cb = svk_batch_begin(vk);
		svk_batch_vk = vk;
		svk_batch_draws = 0;
		svk_ts_begin(vk, svk_batch_cb);
	}
	set = VK_NULL_HANDLE;
	if (svk_cur >= 0) {
		struct svk_slot *sl = &svk_slot[svk_cur];

		if (sl->dpool == VK_NULL_HANDLE) {
			(void)svk_make_desc_pool(vk, &sl->dpool);
		}
		if (sl->dpool != VK_NULL_HANDLE) {
			ai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
			ai.descriptorPool = sl->dpool;
			ai.descriptorSetCount = 1;
			ai.pSetLayouts = d->app ? &app_set0 : &ca_set1;
			if (vk->AllocateDescriptorSets(vk->dev, &ai, &set) != VK_SUCCESS) {
				set = VK_NULL_HANDLE;
			}
		}
	}
	if (set == VK_NULL_HANDLE) {
	if (ca_desc_pool == VK_NULL_HANDLE) {
		(void)svk_make_desc_pool(vk, &ca_desc_pool);
		if (ca_desc_pool == VK_NULL_HANDLE) {
			goto out;
		}
	}
	ai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
	ai.descriptorPool = ca_desc_pool;
	ai.descriptorSetCount = 1;
	ai.pSetLayouts = d->app ? &app_set0 : &ca_set1;
	if (vk->AllocateDescriptorSets(vk->dev, &ai, &set) != VK_SUCCESS) {
		PFN_vkResetDescriptorPool rp = (PFN_vkResetDescriptorPool)vk_get(vk->gipa, vk->instance,
		    "vkResetDescriptorPool");

		(void)svk_batch_flush_unlocked_why(3);	/* the reset frees the sets recorded draws use */
		svk_settle_unlocked(vk);	/* and so may a batch in flight */
		if (rp == NULL || rp(vk->dev, ca_desc_pool, 0) != VK_SUCCESS ||
		    vk->AllocateDescriptorSets(vk->dev, &ai, &set) != VK_SUCCESS) {
			goto out;
		}
	}
	}
	memset(images, 0, sizeof(images));
	memset(samplers, 0, sizeof(samplers));
	{
		VkImageView filler = d->target->view;	/* M7: a var draw may leave slots (tex[0] too) NULL */

		for (unsigned i = d->tex_count; i-- > 0; ) {
			if (d->tex[i] != NULL && d->tex[i]->view != VK_NULL_HANDLE && d->tex[i] != d->target) {
				filler = d->tex[i]->view;
			}
		}
		VkSampler smp = ca_sampler(vk);

		for (unsigned i = 0; i < CA_TEX_SLOTS; i++) {
			VkImageView v = !d->var && i < d->tex_count && d->tex[i] != NULL && d->tex[i]->view != VK_NULL_HANDLE ?
			    d->tex[i]->view : filler;

			images[i].sampler = smp;
			images[i].imageView = v;
			images[i].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
			samplers[i].sampler = smp;
		}
	}
	if (d->var) {
		/* M7: element 0 is nil (no null descriptor here: the filler), texture slot k is element 1 + k */
		VkSampler smp = ca_sampler(vk);

		if (d->fetch) {
			/* the translated modules read the copy at their own pixel (metal2vulkan API.md, FetchedColor), so one
			 * copy as large as the largest target serves every pass: recreating it at each change of size ran
			 * backboardd out of device memory once every pass had its own target (run cycle-20261218T110635Z:
			 * 1000+ failed draws) */
			uint32_t sw = d->target->width, sh = d->target->height;

			if (ca_shadow.image != VK_NULL_HANDLE && (ca_shadow.width < d->target->width ||
			    ca_shadow.height < d->target->height || ca_shadow.vk_format != d->target->vk_format)) {
				if (ca_shadow.vk_format == d->target->vk_format) {
					sw = ca_shadow.width > sw ? ca_shadow.width : sw;
					sh = ca_shadow.height > sh ? ca_shadow.height : sh;
				}
				(void)svk_batch_flush_unlocked_why(4);
				sweet_vk_tex_destroy_unlocked(vk, &ca_shadow);
				memset(&ca_shadow, 0, sizeof(ca_shadow));
			}
			if (ca_shadow.image == VK_NULL_HANDLE && sweet_vk_tex_create_unlocked(vk, d->target->vk_format,
			    d->target->bpp, sw, sh, 1, &ca_shadow) != 0) {
				memset(&ca_shadow, 0, sizeof(ca_shadow));
				goto out;
			}
		}
		for (unsigned i = 0; i < CA_TEX_SLOTS; i++) {
			struct sweet_vk_tex *t = i >= 1 && i <= 16 && i - 1 < d->tex_count ? d->tex[i - 1] : NULL;

			if (i == 30 && d->fetch) {
				t = &ca_shadow;
			}
			if (t != NULL && t->view != VK_NULL_HANDLE) {
				images[i].imageView = t->sample_view != VK_NULL_HANDLE ? t->sample_view : t->view;
			}
			samplers[i].sampler = smp;
			if (i >= 1 && i <= 16 && d->smp[i - 1] != VK_NULL_HANDLE) {
				samplers[i].sampler = d->smp[i - 1];
			}
			if (i >= 32 - SWEET_VK_CA_CX && 31 - i < d->cx_count) {
				VkSampler c = ca_constexpr_sampler(vk, d->cx[31 - i]);

				if (c != VK_NULL_HANDLE) {
					samplers[i].sampler = c;
				}
			}
		}
	}
	if (d->app) {
		/* M6: one write per bound buffer argument, plus texture/sampler 0 (always written: a module that
		 * samples reads them, and the filler keeps the set complete) */
		VkWriteDescriptorSet aw[APP_VERT_BUFS * 2 + 2];
		VkDescriptorBufferInfo bi[APP_VERT_BUFS * 2];
		unsigned nw = 0, nb = 0;

		memset(aw, 0, sizeof(aw));
		for (unsigned b = 0; b < APP_FRAG_BUF_BASE + APP_VERT_BUFS && b < 32; b++) {
			if (!(d->sbuf_mask & (1u << b)) || d->sbuf[b].buf == VK_NULL_HANDLE) {
				continue;
			}
			bi[nb].buffer = d->sbuf[b].buf;
			bi[nb].offset = d->sbuf[b].offset;
			bi[nb].range = d->sbuf[b].range ? d->sbuf[b].range : VK_WHOLE_SIZE;
			aw[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
			aw[nw].dstSet = set;
			aw[nw].dstBinding = b;
			aw[nw].descriptorCount = 1;
			aw[nw].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
			aw[nw].pBufferInfo = &bi[nb];
			nw++;
			nb++;
		}
		aw[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
		aw[nw].dstSet = set;
		aw[nw].dstBinding = APP_TEX_BINDING;
		aw[nw].descriptorCount = 1;
		aw[nw].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
		aw[nw].pImageInfo = &images[0];
		nw++;
		aw[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
		aw[nw].dstSet = set;
		aw[nw].dstBinding = APP_SAMPLER_BINDING;
		aw[nw].descriptorCount = 1;
		aw[nw].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
		aw[nw].pImageInfo = &samplers[0];
		nw++;
		vk->UpdateDescriptorSets(vk->dev, nw, aw, 0, NULL);
		smtl_log("%s: app draw descriptor set %p (%u buffers, mask %#x, %u textures)", SWEET_VK_TAG, set, nb,
		    d->sbuf_mask, d->tex_count);
	} else {
	writes[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	writes[0].dstSet = set;
	writes[0].dstBinding = 0;
	writes[0].descriptorCount = CA_TEX_SLOTS;
	writes[0].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
	writes[0].pImageInfo = images;
	writes[1].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
	writes[1].dstSet = set;
	writes[1].dstBinding = 2;
	writes[1].descriptorCount = CA_TEX_SLOTS;
	writes[1].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
	writes[1].pImageInfo = samplers;
	vk->UpdateDescriptorSets(vk->dev, 2, writes, 0, NULL);
	smtl_log("%s: ca_draw descriptor set %p (%u textures)", SWEET_VK_TAG, set, d->tex_count);
	}

	if (svk_batch_cb == VK_NULL_HANDLE) {
		svk_batch_cb = svk_batch_begin(vk);
		svk_batch_vk = vk;
		svk_batch_draws = 0;
		svk_ts_begin(vk, svk_batch_cb);
	}
	cb = svk_batch_cb;
	if (cb == VK_NULL_HANDLE) {
		goto out;
	}
	clear_value.color.float32[0] = d->clear_color[0];
	clear_value.color.float32[1] = d->clear_color[1];
	clear_value.color.float32[2] = d->clear_color[2];
	clear_value.color.float32[3] = d->clear_color[3];
	rpbi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
	/* d->pass, not fci.renderPass: fci is only filled when the framebuffer is (re)created, so the second draw into a
	 * cached framebuffer began a NULL render pass (FitnessWidget SIGSEGV far 0x48, run cycle-20261216T223845Z) */
	rpbi.renderPass = d->pass;
	rpbi.framebuffer = fb;
	{
		/*
		 * The scissor (and render area) clamped to the target: Vulkan leaves a render area past the framebuffer
		 * undefined, and with CA's small offscreen targets (76x5, 128x8, 512x32) the fragment queue faulted
		 * right after such draws (CS fault 0x59/0x1059, cycle-20261218T090219Z and ..091035Z) and the GPU hung.
		 */
		uint32_t tw = lw, th = lh;
		uint32_t x = d->scissor_x < tw ? (uint32_t)d->scissor_x : tw, y = d->scissor_y < th ? (uint32_t)d->scissor_y : th;
		uint32_t w = d->scissor_w ? d->scissor_w : tw, h = d->scissor_h ? d->scissor_h : th;
		static unsigned clamp_logs;

		if (w > tw - x || h > th - y) {
			if (clamp_logs++ < 20) {
				smtl_log("%s: scissor %u,%u %ux%u clamped to target %ux%u", SWEET_VK_TAG, (unsigned)d->scissor_x,
				    (unsigned)d->scissor_y, w, h, tw, th);
			}
			w = w > tw - x ? tw - x : w;
			h = h > th - y ? th - y : h;
		}
		if (w == 0 || h == 0) {
			static unsigned empty_logs;

			if (empty_logs++ < 40) {
				smtl_log("%s: empty draw: scissor %u,%u %ux%u viewport %d,%d %ux%u target %ux%u", SWEET_VK_TAG,
				    (unsigned)d->scissor_x, (unsigned)d->scissor_y, (unsigned)d->scissor_w,
				    (unsigned)d->scissor_h, (int)d->viewport_x, (int)d->viewport_y, (unsigned)d->viewport_w,
				    (unsigned)d->viewport_h, tw, th);
			}
			/* nothing of the target is drawn: the draw succeeds without a submit (returning an error here
			 * made the encoder drop every later draw of the pass: frames flickered, run cycle-20261218T092049Z);
			 * nothing was recorded into the batch yet */
			ret = 0;
			goto out;
		}
		sc.offset.x = (int32_t)x;
		sc.offset.y = (int32_t)y;
		sc.extent.width = w;
		sc.extent.height = h;
	}
	rpbi.renderArea = sc;
	rpbi.clearValueCount = 1;
	rpbi.pClearValues = &clear_value;
	/* Metal's viewport is top-left origin, y down; a negative-height Vulkan viewport starts at the
	 * bottom edge (y + h) and flips the clip-space Y. */
	vp.x = (float)d->viewport_x;
	vp.width = d->viewport_w ? (float)d->viewport_w : (float)lw;
	vp.height = -(float)(d->viewport_h ? d->viewport_h : lh);
	vp.y = (float)d->viewport_y - vp.height;	/* = y + h */
	vp.minDepth = 0.0f;
	vp.maxDepth = 1.0f;
	/*
	 * Merged passes (svk_pend): may this draw join the open pass? Only if nothing has to be recorded before it. A fetch draw
	 * whose copy can be deferred (defer_fetch) joins a fetch group (see SVK_NOSPLIT) instead of ending the pass.
	 */
	mergeable = svk_merge_on() && svk_pass_loads(d->pass) && d->push_len <= SVK_PEND_PUSH && !d->perf_cookie;
	fetch_ok = d->var && d->fetch && lvl == 0 && vk->CmdCopyImage != NULL && ca_shadow.image != VK_NULL_HANDLE;
	defer_fetch = mergeable && fetch_ok;
	if (fetch_ok) {
		/* the copy region: only what the draw can touch (the scissor, and its vertex bounds when known) */
		fr = sc;
		if (d->fetch_w && d->fetch_h) {
			/*
			 * CA's fetch draws (blend modes reading the destination) are small quads under a full-screen scissor, and
			 * copying 1125x2436 before each was ~half of all GPU time (SMTL_PERF_GPU, run cycle-20261221T202702Z: 2.4 of
			 * 4.9 s per 10 s in copies, 1 ms each).
			 */
			int32_t x0 = sc.offset.x > (int32_t)d->fetch_x ? sc.offset.x : (int32_t)d->fetch_x;
			int32_t y0 = sc.offset.y > (int32_t)d->fetch_y ? sc.offset.y : (int32_t)d->fetch_y;
			int64_t x1 = (int64_t)sc.offset.x + sc.extent.width, y1 = (int64_t)sc.offset.y + sc.extent.height;
			int64_t fx1 = (int64_t)d->fetch_x + d->fetch_w, fy1 = (int64_t)d->fetch_y + d->fetch_h;

			x1 = x1 < fx1 ? x1 : fx1;
			y1 = y1 < fy1 ? y1 : fy1;
			if (x1 > x0 && y1 > y0) {
				fr.offset.x = x0;
				fr.offset.y = y0;
				fr.extent.width = (uint32_t)(x1 - x0);
				fr.extent.height = (uint32_t)(y1 - y0);
			} else {
				fr.extent.width = fr.extent.height = 0;	/* the draw covers nothing of the scissor: no copy */
			}
		}
	}
	if (!mergeable || !svk_side_on()) {
		/* one open pass: the one in slot 0 (a draw that is not merged is recorded at once, after everything open) */
		if (!mergeable) {
			svk_pend_close();
		}
		svk_pcur = &svk_pp[0];
	} else {
		struct svk_pendpass *own = NULL;

		for (int i = 0; i < 2; i++) {
			if (svk_pp[i].n && svk_pp[i].fb == fb && svk_pp[i].cb == cb) {
				own = &svk_pp[i];
			}
		}
		for (int i = 0; i < 2; i++) {
			struct svk_pendpass *q = &svk_pp[i];
			int dep;

			if (q->n == 0 || q == own) {
				continue;
			}
			/* does this draw need what q draws, or q what this draw writes or re-lays out? */
			dep = q->cb != cb || q->target == d->target || svk_pp_reads(q, d->target) ||
			    (d->var && d->fetch && (svk_pp_reads(q, &ca_shadow) || q->split != SVK_NOSPLIT));
			for (unsigned k = 0; !dep && k < d->tex_count && k < 16; k++) {
				dep = d->tex[k] != NULL && (d->tex[k] == q->target ||
				    (svk_pp_reads(q, d->tex[k]) && svk_barrier_due(d->tex[k], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, 0,
				    d->tex[k]->levels ? d->tex[k]->levels : 1)));
			}
			if (dep) {
				svk_pend_why[0]++;
				if (q->cb == cb && q->target != d->target && svk_pp_reads(q, d->target)) {
					svk_pend_why[11]++;
				} else {
					for (unsigned k = 0; k < d->tex_count && k < 16; k++) {
						if (d->tex[k] != NULL && d->tex[k] == q->target) {
							svk_pend_why[12]++;
							break;
						}
					}
				}
				svk_pcur = q;
				svk_pend_close_cur();
			}
		}
		if (own == NULL) {
			struct svk_pendpass *freep = svk_pp[0].n == 0 ? &svk_pp[0] : svk_pp[1].n == 0 ? &svk_pp[1] : NULL;

			if (freep == NULL) {
				/* both open for other targets: the older one goes out */
				svk_pcur = svk_pp[0].order < svk_pp[1].order ? &svk_pp[0] : &svk_pp[1];
				svk_pend_why[0]++;
				svk_pend_why[13]++;
				svk_pend_close_cur();
				freep = svk_pcur;
			} else if ((freep == &svk_pp[0] ? svk_pp[1].n : svk_pp[0].n) != 0) {
				svk_pend_why[10]++;	/* the other pass stays open */
			}
			own = freep;
		}
		svk_pcur = own;
	}
	if (svk_pend.n != 0) {
		int join = mergeable && svk_pend.cb == cb && svk_pend.fb == fb && svk_pend.n < SVK_PEND_MAX &&
		    svk_pass_compatible(svk_pend.pass, d->pass) && !d->clear && (!(d->var && d->fetch) || defer_fetch) &&
		    !svk_barrier_due(d->target, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, lvl, 1);
		int fetch_conflict = 0, barjoin = 0;

		for (unsigned i = 0; join && i < d->tex_count && i < 16; i++) {
			if (d->tex[i] == d->target) {
				join = 0;	/* reads its own target (a mip chain built by draws, or a feedback loop) */
			} else if (d->var && d->tex[i] != NULL &&
			    svk_barrier_due(d->tex[i], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, 0, d->tex[i]->levels ? d->tex[i]->levels : 1)) {
				if (svk_barjoin_on() && !svk_pp_reads(&svk_pend, d->tex[i])) {
					barjoin = 1;
				} else {
					join = 0;
				}
			}
		}
		if (join && barjoin) {
			svk_pend_why[14]++;
		}
		if (join && defer_fetch && svk_pend.split != SVK_NOSPLIT) {
			/* a second fetch draw of the group: its region must be as the group's copy saw it */
			if (svk_pend.ndirty >= SVK_PEND_DIRTY || svk_pend.ncp >= SVK_PEND_COPIES) {
				fetch_conflict = 1;
			}
			for (unsigned i = 0; !fetch_conflict && fr.extent.width && i < svk_pend.ndirty; i++) {
				fetch_conflict = svk_rect_overlap(&fr, &svk_pend.dirty[i]);
			}
			join = !fetch_conflict;
		}
		if (join && !(d->var && d->fetch) && svk_pend.split != SVK_NOSPLIT && svk_pend.ndirty >= SVK_PEND_DIRTY) {
			join = 0;	/* no room to note what this draw writes in the group */
		}
		if (!join) {
			unsigned w = 8;

			if (svk_pend.cb != cb) {
				w = 1;
			} else if (svk_pend.fb != fb) {
				w = 0;
			} else if (!svk_pass_loads(d->pass) || !svk_pass_compatible(svk_pend.pass, d->pass)) {
				w = 2;
			} else if (d->clear) {
				w = 3;
			} else if (d->var && d->fetch) {
				w = 4;
			} else if (svk_barrier_due(d->target, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, lvl, 1)) {
				w = 5;
			} else {
				for (unsigned i = 0; i < d->tex_count && i < 16; i++) {
					if (d->tex[i] == d->target) {
						w = 6;
						break;
					}
					if (d->var && d->tex[i] != NULL) {
						w = 7;
					}
				}
			}
			svk_pend_why[w]++;
			svk_pend_close_cur();	/* only this target's pass: the other one was checked above */
		} else if (defer_fetch) {
			svk_pend_why[9]++;
		}
	}
	if (fetch_ok && !defer_fetch) {
		/* M7: framebuffer fetch reads the target as it was before this draw (each draw is its own pass) */
		VkImageCopy ic = { 0 };

		svk_barriers2(vk, cb, d->target, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, 0, d->target->levels ? d->target->levels : 1,
		    &ca_shadow, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 0, 1);
		ic.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
		ic.srcSubresource.layerCount = 1;
		ic.dstSubresource = ic.srcSubresource;
		ic.srcOffset.x = fr.offset.x;
		ic.srcOffset.y = fr.offset.y;
		ic.extent.width = fr.extent.width;
		ic.extent.height = fr.extent.height;
		ic.dstOffset = ic.srcOffset;
		ic.extent.depth = 1;
		if (ic.extent.width) {
			vk->CmdCopyImage(cb, d->target->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, ca_shadow.image,
			    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &ic);
		}
		svk_barriers2(vk, cb, &ca_shadow, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, 0, 1,
		    d->target, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, lvl, 1);
		if (d->perf_cookie) {
			(void)svk_ts_write(vk, cb, d->perf_cookie, 1);
		}
	}
	for (unsigned i = 0; d->var && i < d->tex_count && i < 16; i++) {
		if (d->tex[i] != NULL && d->tex[i] != d->target) {
			sweet_vk_image_barrier(vk, cb, d->tex[i], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
		} else if (d->tex[i] == d->target && d->target->levels > 1) {
			/* the target's other levels are read while level lvl is drawn (a mip chain built by draws) */
			sweet_vk_image_barrier_levels(vk, cb, d->target, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, 0, lvl);
			sweet_vk_image_barrier_levels(vk, cb, d->target, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, lvl + 1,
			    d->target->levels - lvl - 1);
		}
	}
	sweet_vk_image_barrier_levels(vk, cb, d->target, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, lvl, 1);
	if (d->clear) {
		VkClearColorValue c = { { 0 } };
		VkImageSubresourceRange range = { 0 };

		c.float32[0] = d->clear_color[0];
		c.float32[1] = d->clear_color[1];
		c.float32[2] = d->clear_color[2];
		c.float32[3] = d->clear_color[3];
		range.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
		range.baseMipLevel = lvl;
		range.levelCount = 1;
		range.layerCount = 1;
		vk->CmdClearColorImage(cb, d->target->image, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, &c,
		    1, &range);
	}
	{
		/* SMTL_VK_SEQ=N: the 400 CA draws from the N-th on, one line each (pass merging diagnostic) */
		static long seq_from = -2, seq_i;

		if (seq_from == -2) {
			const char *e = getenv("SMTL_VK_SEQ");

			seq_from = e != NULL ? atol(e) : -1;
		}
		if (seq_from >= 0 && seq_i >= seq_from && seq_i < seq_from + 400) {
			smtl_log("%s: SEQ %ld fb %p L%u %ux%u pipe %p var %d fetch %d clear %d tex %u [%p %p] sc %d,%d %ux%u fetchrc %u,%u %ux%u pend %u",
			    SWEET_VK_TAG, seq_i, (void *)fb, lvl, lw, lh, (void *)d->pipeline, d->var, d->fetch, d->clear, d->tex_count,
			    d->tex_count > 0 ? (void *)d->tex[0] : NULL, d->tex_count > 1 ? (void *)d->tex[1] : NULL, sc.offset.x, sc.offset.y,
			    sc.extent.width, sc.extent.height, d->fetch_x, d->fetch_y, d->fetch_w, d->fetch_h, svk_pend.n);
		}
		seq_i++;
	}
	if (mergeable) {
		struct svk_pdraw *p;

		if (svk_pend.n == 0) {
			svk_pend.vk = vk;
			svk_pend.cb = cb;
			svk_pend.fb = fb;
			svk_pend.pass = d->pass;
			svk_pend.target = d->target;
			svk_pend.split = SVK_NOSPLIT;
			svk_pend.order = ++svk_pp_order;
			svk_pend.nreads = 0;
			svk_pend.reads_full = 0;
		}
		for (unsigned i = 0; i < d->tex_count && i < 16; i++) {
			svk_pp_note_read(&svk_pend, d->tex[i]);
		}
		if (d->var && d->fetch) {
			svk_pp_note_read(&svk_pend, &ca_shadow);
		}
		if (defer_fetch) {
			if (svk_pend.split == SVK_NOSPLIT) {
				svk_pend.split = svk_pend.n;	/* the draws so far go out before the group's copy */
				svk_pend.ncp = 0;
				svk_pend.ndirty = 0;
			}
			if (fr.extent.width && fr.extent.height) {
				VkImageCopy *ic = &svk_pend.cp[svk_pend.ncp++];

				memset(ic, 0, sizeof(*ic));
				ic->srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
				ic->srcSubresource.layerCount = 1;
				ic->dstSubresource = ic->srcSubresource;
				ic->srcOffset.x = fr.offset.x;
				ic->srcOffset.y = fr.offset.y;
				ic->dstOffset = ic->srcOffset;
				ic->extent.width = fr.extent.width;
				ic->extent.height = fr.extent.height;
				ic->extent.depth = 1;
			}
		}
		if (svk_pend.split != SVK_NOSPLIT) {
			svk_pend.dirty[svk_pend.ndirty++] = sc;	/* what this draw may write, for the group's later fetch draws */
		}
		p = &svk_pend.d[svk_pend.n++];
		p->cover = 0;
		if (d->cover) {
			int64_t sx1 = (int64_t)sc.offset.x + sc.extent.width, sy1 = (int64_t)sc.offset.y + sc.extent.height;

			p->cx0 = (int32_t)(d->cover_x0 > (uint32_t)sc.offset.x ? d->cover_x0 : (uint32_t)sc.offset.x);
			p->cy0 = (int32_t)(d->cover_y0 > (uint32_t)sc.offset.y ? d->cover_y0 : (uint32_t)sc.offset.y);
			p->cx1 = (int32_t)(d->cover_x1 < sx1 ? d->cover_x1 : sx1);
			p->cy1 = (int32_t)(d->cover_y1 < sy1 ? d->cover_y1 : sy1);
			p->cover = p->cx1 > p->cx0 && p->cy1 > p->cy0;
		}
		p->pipe = d->pipeline;
		p->layout = d->layout;
		p->set = set;
		p->app = d->app;
		p->push_len = d->push != NULL && !d->app ? d->push_len : 0;
		if (p->push_len) {
			memcpy(p->push, d->push, p->push_len);
		}
		p->vbo_count = d->app ? 0 : d->vbo_count;
		for (unsigned i = 0; i < p->vbo_count && i < 8; i++) {
			p->vb[i] = d->vbo[i].buf;
			p->vboff[i] = d->vbo[i].offset;
		}
		p->ibo = d->ibo;
		p->ibo_off = d->ibo_offset;
		p->index_type = d->index_type;
		p->index_count = d->index_count;
		p->vertex_count = d->vertex_count;
		p->vp = vp;
		p->sc = sc;
	} else {
		vk->CmdBeginRenderPass(cb, &rpbi, VK_SUBPASS_CONTENTS_INLINE);
		if (svk_dump_on()) {
			smtl_log("PASS %u s target %ux%u fmt %d lvl %u area %d,%d %ux%u (%.2f Mpx) clear %d fetch %d", ++sweet_vk_dump_seq, d->target->width,
			    d->target->height, d->target->vk_format, (unsigned)lvl, rpbi.renderArea.offset.x, rpbi.renderArea.offset.y,
			    rpbi.renderArea.extent.width, rpbi.renderArea.extent.height,
			    (double)rpbi.renderArea.extent.width * rpbi.renderArea.extent.height / 1e6, d->clear, d->var && d->fetch);
		}
		smtl_log("%s: ca_draw recording (pipeline %p layout %p)", SWEET_VK_TAG, d->pipeline, d->layout);
		vk->CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, d->pipeline);
		vk->CmdSetViewport(cb, 0, 1, &vp);
		vk->CmdSetScissor(cb, 0, 1, &sc);
		if (d->app) {	/* M6: no push constants, set 0, buffers through descriptors (no vertex input) */
			vk->CmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, d->layout, 0, 1, &set, 0, NULL);
		} else {
		if (d->push != NULL && d->push_len > 0) {
			vk->CmdPushConstants(cb, d->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
			    0, d->push_len, d->push);
		}
		vk->CmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, d->layout, 1, 1, &set, 0, NULL);
		}
		for (unsigned i = 0; !d->app && i < d->vbo_count; i++) {
			vb[i] = d->vbo[i].buf;
			vboff[i] = d->vbo[i].offset;
		}
		if (d->vbo_count && !d->app) {
			vk->CmdBindVertexBuffers(cb, 0, d->vbo_count, vb, vboff);
		}
		if (d->index_count) {
			vk->CmdBindIndexBuffer(cb, d->ibo, d->ibo_offset, (VkIndexType)d->index_type);
			vk->CmdDrawIndexed(cb, d->index_count, 1, 0, 0, 0);
		} else {
			vk->CmdDraw(cb, d->vertex_count, 1, 0, 0);
		}
		vk->CmdEndRenderPass(cb);
		svk_pend_passes++;
		svk_pend_draws++;
	}
	if (d->perf_cookie) {
		(void)svk_ts_write(vk, cb, d->perf_cookie, 0);
	}
	svk_batch_draws++;
	{
		static int nobatch = -1;

		if (nobatch < 0) {
			const char *e = getenv("SMTL_VK_NOBATCH");	/* A/B switch: one submit per draw as before */

			nobatch = e != NULL && *e != '0';
		}
		if (nobatch && svk_batch_flush_unlocked_why(5) != 0) {
			goto out;
		}
	}
	smtl_log("%s: ca_draw recorded", SWEET_VK_TAG);
	ret = 0;
out:
	return ret;
}

static int
sweet_vk_sampler_create_unlocked(struct sweet_vk *vk, const struct sweet_vk_sampler_params *p, VkSampler *out)
{
	VkSamplerCreateInfo sci = { 0 };

	if (vk->CreateSampler == NULL) {
		return -1;
	}
	sci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
	sci.magFilter = (VkFilter)p->mag_filter;
	sci.minFilter = (VkFilter)p->min_filter;
	sci.mipmapMode = (VkSamplerMipmapMode)p->mip_filter;
	sci.addressModeU = (VkSamplerAddressMode)p->address_u;
	sci.addressModeV = (VkSamplerAddressMode)p->address_v;
	sci.addressModeW = (VkSamplerAddressMode)p->address_w;
	sci.maxLod = p->max_lod;
	sci.minLod = p->min_lod;
	sci.mipLodBias = p->lod_bias;
	if (p->compare >= 0) {
		sci.compareEnable = VK_TRUE;
		sci.compareOp = (VkCompareOp)p->compare;
	}
	if (vk->CreateSampler(vk->dev, &sci, NULL, out) != VK_SUCCESS) {
		return -1;
	}
	return 0;
}

static void
sweet_vk_sampler_destroy_unlocked(struct sweet_vk *vk, VkSampler s)
{
	PFN_vkDestroySampler ds = (PFN_vkDestroySampler)vk_get(vk->gipa, vk->instance, "vkDestroySampler");

	if (s != VK_NULL_HANDLE && ds != NULL) {
		ds(vk->dev, s, NULL);
	}
}

/*
 * One lock around every exported entry point. Metal clients call from several threads at once (FitnessWidget: two
 * MTLCommandQueues, renderers on parallel threads), but all of them land on this device's single VkQueue and command
 * pool, which Vulkan requires to be externally synchronized (VkQueue, VkCommandPool: "Host Synchronization" in the
 * Vulkan spec). Added while chasing the FitnessWidget GPU hang; the hang itself stayed with the lock (log
 * cycle-20261217T102156Z) and was the CSF shim's syncobj handling. Recursive: entry points call each other.
 */
#include <pthread.h>
static pthread_mutex_t svk_mtx;
static pthread_once_t svk_once = PTHREAD_ONCE_INIT;

static void
svk_lock_init(void)
{
	pthread_mutexattr_t a;

	pthread_mutexattr_init(&a);
	pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
	pthread_mutex_init(&svk_mtx, &a);
	pthread_mutexattr_destroy(&a);
}

/* take the lock and leave a batch of recorded draws open (sweet_vk_ca_draw adds to it) */
static void
svk_lock_keep(void)
{
	pthread_once(&svk_once, svk_lock_init);
	pthread_mutex_lock(&svk_mtx);
}

/* take the lock and submit the open batch first: every other entry point uses the queue, the pool or objects
 * the batch records */
static void
svk_lock_from(const char *fn)
{
	svk_lock_keep();
	svk_entry_fn = fn;
	if (svk_batch_cb != VK_NULL_HANDLE) {
		(void)svk_batch_flush_unlocked_why(0);
	}
	if (svk_batch_vk != NULL) {
		svk_settle_unlocked(svk_batch_vk);	/* a pending commit-end batch (sweet_vk_flush_async) */
	}
}
#define svk_lock() svk_lock_from(__func__)

/*
 * Entry points that only create objects (images, buffers, memory, views) or query addresses touch neither the
 * queue, the command pool nor anything a recorded draw uses, so the open batch stays open (Vulkan "Host
 * Synchronization" names only the queue and the pool among what they share with a submit). Slab slots are handed
 * out free; a slot is freed only by a destroy, which flushes first. Run cycle-20261226T191804Z: 196 of ~370
 * submits per 10 s were tex_create_levels flushing the batch (472 ms of waits) although it records nothing.
 * SMTL_CREATE_FLUSH=1 restores the flush.
 */
static void
svk_lock_create_from(const char *fn)
{
	static int flush = -1;

	if (flush < 0) {
		const char *e = getenv("SMTL_CREATE_FLUSH");

		flush = e != NULL && *e == '1';
	}
	if (flush) {
		svk_lock_from(fn);
		return;
	}
	svk_lock_keep();
	svk_entry_fn = fn;
}
#define svk_lock_create() svk_lock_create_from(__func__)

static void
svk_unlock(void)
{
	pthread_mutex_unlock(&svk_mtx);
}

/* ---- locked entry points (the _unlocked bodies above) ---- */

int sweet_vk_open(struct sweet_vk *vk, const char *icd_path)
{
	int r;

	svk_lock();
	r = sweet_vk_open_unlocked(vk, icd_path);
	svk_unlock();
	return r;
}

int sweet_vk_buffer_create(struct sweet_vk *vk, VkDeviceSize size, VkBuffer *buf, VkDeviceMemory *mem, void **out_map)
{
	int r;

	svk_lock_create();
	r = sweet_vk_buffer_create_unlocked(vk, size, buf, mem, out_map);
	svk_unlock();
	return r;
}

void sweet_vk_buffer_destroy(struct sweet_vk *vk, VkBuffer buf, VkDeviceMemory mem)
{
	svk_lock_keep();
	svk_entry_fn = __func__;
	if (svk_zombie_add(0, NULL, buf, mem)) {
		svk_unlock();
		return;
	}
	svk_unlock();
	svk_lock();
	sweet_vk_buffer_destroy_unlocked(vk, buf, mem);
	svk_unlock();
}

uint64_t sweet_vk_buffer_address(struct sweet_vk *vk, VkBuffer buf)
{
	uint64_t r;

	svk_lock_create();
	r = sweet_vk_buffer_address_unlocked(vk, buf);
	svk_unlock();
	return r;
}

VkCommandBuffer sweet_vk_cmd_begin(struct sweet_vk *vk)
{
	VkCommandBuffer r;

	svk_lock();
	r = sweet_vk_cmd_begin_unlocked(vk);
	svk_unlock();
	return r;
}

int sweet_vk_cmd_submit(struct sweet_vk *vk, VkCommandBuffer cb)
{
	int r;

	svk_lock();
	r = sweet_vk_cmd_submit_unlocked(vk, cb);
	svk_unlock();
	return r;
}

void sweet_vk_cmd_free(struct sweet_vk *vk, VkCommandBuffer cb)
{
	svk_lock();
	sweet_vk_cmd_free_unlocked(vk, cb);
	svk_unlock();
}

int sweet_vk_compute_create(struct sweet_vk *vk, const uint32_t *spv, size_t bytes, struct sweet_vk_compute *c)
{
	int r;

	svk_lock();
	r = sweet_vk_compute_create_unlocked(vk, spv, bytes, c);
	svk_unlock();
	return r;
}

int sweet_vk_compute_bind(struct sweet_vk *vk, struct sweet_vk_compute *c, VkBuffer buf)
{
	int r;

	svk_lock();
	r = sweet_vk_compute_bind_unlocked(vk, c, buf);
	svk_unlock();
	return r;
}

int sweet_vk_compute_run(struct sweet_vk *vk, struct sweet_vk_compute *c, uint32_t gx, uint32_t gy, uint32_t gz)
{
	int r;

	svk_lock();
	r = sweet_vk_compute_run_unlocked(vk, c, gx, gy, gz);
	svk_unlock();
	return r;
}

int sweet_vk_ca_pipeline(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor, int dst_factor, const uint32_t *vert, size_t vert_bytes, const uint32_t *frag, size_t frag_bytes, VkPipeline *pipeline, VkPipelineLayout *layout, VkRenderPass *pass)
{
	int r;

	svk_lock_create();	/* creates only: the open batch stays open (2026-12-26) */
	r = sweet_vk_ca_pipeline_unlocked(vk, vk_format, blend_enable, src_factor, dst_factor, vert, vert_bytes, frag, frag_bytes, pipeline, layout, pass);
	svk_unlock();
	return r;
}

void sweet_vk_ca_pipeline_destroy(struct sweet_vk *vk, VkPipeline pipeline, VkPipelineLayout layout, VkRenderPass pass)
{
	svk_lock();
	sweet_vk_ca_pipeline_destroy_unlocked(vk, pipeline, layout, pass);
	svk_unlock();
}

void sweet_vk_sampler_destroy(struct sweet_vk *vk, VkSampler s)
{
	svk_lock();
	sweet_vk_sampler_destroy_unlocked(vk, s);
	svk_unlock();
}

int sweet_vk_clear_image(struct sweet_vk *vk, uint32_t width, uint32_t height, const float clear[4], void **pixels)
{
	int r;

	svk_lock();
	r = sweet_vk_clear_image_unlocked(vk, width, height, clear, pixels);
	svk_unlock();
	return r;
}

int sweet_vk_tex_create(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h, struct sweet_vk_tex *t)
{
	return sweet_vk_tex_create_levels(vk, vk_format, bpp, w, h, 1, t);
}

int sweet_vk_tex_create_levels(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h,
    uint32_t levels, struct sweet_vk_tex *t)
{
	int r;

	svk_lock_create();
	r = sweet_vk_tex_create_unlocked(vk, vk_format, bpp, w, h, levels, t);
	svk_unlock();
	return r;
}

/*
 * Make t an image in the memory of IOSurface `surface_id` (`size` bytes, rows `row_pitch` apart): the GPU then draws
 * into the surface itself and nothing is copied back. The surface goes to the driver as a stand-in dma-buf, as
 * libsweetgl does (eagl_mesa.c import_resource): a temp file whose size is the surface's, registered with the
 * CSF DRM emulation (sweet_drm_csf_register_surface, pixelios-userland tools/mesa-csf/sweet_drm_csf.c), which
 * turns drmPrimeFDToHandle on it into SweetMaliCSF importSurface (xnu patch 0426). 0, or -1 (t untouched).
 */
/*
 * Stand-in files, one per size (2026-12-26). Each import made a new temp file and sized it with ftruncate; on the HFS volume
 * that writes the whole size (18 MB for a display surface) to the UFS, ~200 imports per run, until the volume ran out of
 * space (run cycle-20261226T225600Z: ftruncate ENOSPC, every panel twin refused, the kernel's CPU scaling copy: torn and
 * soft). The driver only needs lseek(SEEK_END) to report the size and takes ownership of the fd it gets: each import now
 * gets a dup() of a kept file of that size, which shares the file and costs neither space nor writes.
 */
#define SVK_STANDINS 32
static struct { uint64_t size; int fd; } svk_standin[SVK_STANDINS];
static pthread_mutex_t svk_standin_lock = PTHREAD_MUTEX_INITIALIZER;

static int
svk_standin_fd(uint64_t size)
{
	int fd = -1, keep = -1;
	unsigned i;

	pthread_mutex_lock(&svk_standin_lock);
	for (i = 0; i < SVK_STANDINS && svk_standin[i].size != 0; i++) {
		if (svk_standin[i].size == size) {
			keep = svk_standin[i].fd;
			break;
		}
	}
	if (keep < 0) {
		FILE *f = tmpfile();

		if (f != NULL) {
			keep = dup(fileno(f));
			fclose(f);
		}
		if (keep >= 0 && ftruncate(keep, (off_t)size) != 0) {
			smtl_log("%s: stand-in file of %llu bytes: ftruncate errno %d", SWEET_VK_TAG, (unsigned long long)size, errno);
			close(keep);
			keep = -1;
		}
		if (keep >= 0 && i < SVK_STANDINS) {
			svk_standin[i].size = size;
			svk_standin[i].fd = keep;
		} else if (keep >= 0) {
			fd = keep;	/* table full: this one file goes to the driver */
			keep = -1;
		}
	}
	if (keep >= 0) {
		fd = dup(keep);
	}
	pthread_mutex_unlock(&svk_standin_lock);
	return fd;
}

int sweet_vk_tex_import(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h, uint32_t row_pitch,
    uint32_t surface_id, uint64_t size, struct sweet_vk_tex *t)
{
	static int (*reg)(int, uint32_t, uint64_t);
	static void (*unreg)(int);
	static int looked;
	struct svk_import imp;
	struct sweet_vk_tex nt;
	FILE *f;
	int fd, r;

	if (!vk->can_import || surface_id == 0 || size == 0) {
		return -1;
	}
	if (!looked) {
		looked = 1;
		reg = (int (*)(int, uint32_t, uint64_t))dlsym(RTLD_DEFAULT, "sweet_drm_csf_register_surface");
		unreg = (void (*)(int))dlsym(RTLD_DEFAULT, "sweet_drm_csf_unregister_surface");
		smtl_log("%s: surface registration %s", SWEET_VK_TAG, reg != NULL && unreg != NULL ? "found" : "missing");
	}
	if (reg == NULL || unreg == NULL) {
		return -1;
	}
	(void)f;
	fd = svk_standin_fd(size);
	if (fd < 0) {
		return -1;
	}
	{
		int tr = 0, te = 0, rr = reg(fd, surface_id, size);

		if (tr != 0 || rr != 0) {
			static unsigned logged;

			if (logged++ < 40) {
				smtl_log("%s: surface %u: stand-in fd %d refused (%s: %d, errno %d, size %llu)", SWEET_VK_TAG, surface_id, fd,
				    tr != 0 ? "ftruncate" : "register", tr != 0 ? tr : rr, tr != 0 ? te : 0, (unsigned long long)size);
			}
			close(fd);
			return -1;
		}
	}
	imp.fd = fd;
	imp.size = size;
	imp.row_pitch = row_pitch;
	svk_lock_create();	/* creates only (2026-12-26: 73 imports per run flushed the batch, 1.0 s) */
	r = sweet_vk_tex_create2_unlocked(vk, vk_format, bpp, w, h, 1, &nt, &imp);
	if (r != 0) {
		sweet_vk_tex_destroy_unlocked(vk, &nt);
	}
	svk_unlock();
	unreg(fd);
	if (r != 0) {
		if (r == -2) {
			close(fd);
		}
		smtl_log("%s: surface %u %ux%u pitch %u: import failed, read-back path", SWEET_VK_TAG, surface_id, w, h, row_pitch);
		return -1;
	}
	*t = nt;
	smtl_log("%s: surface %u %ux%u pitch %u imported (%llu bytes)", SWEET_VK_TAG, surface_id, w, h, row_pitch,
	    (unsigned long long)size);
	return 0;
}

/*
 * Tiled images for drawn surfaces (2026-12-27, SMTL_TILE_TARGETS=0 = off). CA draws straight into the display's surfaces,
 * imported linear (DRM_FORMAT_MOD_LINEAR), and Mali's tile loads and stores of a linear image are slow: a full-screen draw
 * cost 2.2..2.7 ms for 2.3 Mpx (SMTL_PERF_DRAWS, run cycle-20261227T045045Z), ~1 Gpx/s. The surface now gets a tiled image
 * that every draw, copy and sample uses; what a pass changed is copied to the surface at its end (the pass's dirty
 * rectangle, SweetMetal.m syncFromGpuX), and what the CPU wrote into the surface is copied in before the next pass.
 */
static VkCommandBuffer
svk_batch_open_locked(struct sweet_vk *vk)
{
	if (svk_batch_cb != VK_NULL_HANDLE && svk_batch_vk != vk) {
		(void)svk_batch_flush_unlocked_why(0);
	}
	if (svk_batch_cb == VK_NULL_HANDLE) {
		svk_batch_cb = svk_batch_begin(vk);
		svk_batch_vk = vk;
		svk_batch_draws = 0;
		svk_ts_begin(vk, svk_batch_cb);
	}
	svk_pend_close();
	return svk_batch_cb;
}

int sweet_vk_tex_tile(struct sweet_vk *vk, struct sweet_vk_tex *t)
{
	struct sweet_vk_tex o;

	if (t == NULL || t->image == VK_NULL_HANDLE) {
		return -1;
	}
	if (t->tiled) {
		return 0;
	}
	if (t->levels != 1 || vk->CmdCopyImage == NULL) {
		return -1;
	}
	svk_lock_keep();
	svk_entry_fn = __func__;
	svk_pend_close();	/* open merged passes hold the surface's framebuffer */
	if (sweet_vk_tex_create2_unlocked(vk, t->vk_format, t->bpp, t->width, t->height, 1, &o, NULL) != 0) {
		sweet_vk_tex_destroy_unlocked(vk, &o);
		svk_unlock();
		return -1;
	}
	t->lin_image = t->image;
	t->lin_mem = t->mem;
	t->lin_view = t->view;
	t->lin_fb = t->fb;
	t->lin_layout = t->layout;
	t->image = o.image;
	t->mem = o.mem;
	t->slab = o.slab;
	t->view = o.view;
	t->fb = VK_NULL_HANDLE;
	t->fb_pass = VK_NULL_HANDLE;
	t->layout = VK_IMAGE_LAYOUT_UNDEFINED;
	t->llayout[0] = VK_IMAGE_LAYOUT_UNDEFINED;
	t->tiled = 1;
	svk_unlock();
	smtl_log("%s: surface %ux%u drawn through a tiled image", SWEET_VK_TAG, t->width, t->height);
	return 0;
}

int sweet_vk_tex_tile_xfer(struct sweet_vk *vk, struct sweet_vk_tex *t, int push, uint32_t x, uint32_t y, uint32_t w, uint32_t h)
{
	struct sweet_vk_tex lin;
	VkImageCopy ic = { 0 };
	VkCommandBuffer cb;

	if (t == NULL || !t->tiled) {
		return -1;
	}
	if (x >= t->width || y >= t->height) {
		return 0;
	}
	w = w > t->width - x ? t->width - x : w;
	h = h > t->height - y ? t->height - y : h;
	if (w == 0 || h == 0) {
		return 0;
	}
	svk_lock_keep();
	svk_entry_fn = __func__;
	cb = svk_batch_open_locked(vk);
	if (cb == VK_NULL_HANDLE) {
		svk_unlock();
		return -1;
	}
	memset(&lin, 0, sizeof(lin));
	lin.image = t->lin_image;
	lin.levels = 1;
	ic.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	ic.srcSubresource.layerCount = 1;
	ic.dstSubresource = ic.srcSubresource;
	ic.srcOffset.x = ic.dstOffset.x = (int32_t)x;
	ic.srcOffset.y = ic.dstOffset.y = (int32_t)y;
	ic.extent.width = w;
	ic.extent.height = h;
	ic.extent.depth = 1;
	if (push) {
		sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
		/* the surface keeps what is outside the rectangle: its layout is carried, never UNDEFINED after the first copy */
		sweet_vk_level_barrier(vk, cb, &lin, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 0, t->lin_layout);
		vk->CmdCopyImage(cb, t->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, t->lin_image,
		    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &ic);
		t->lin_layout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
	} else {
		/* the tiled image is replaced over the rectangle; elsewhere it keeps its content */
		sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
		sweet_vk_level_barrier(vk, cb, &lin, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, 0,
		    t->lin_layout == VK_IMAGE_LAYOUT_UNDEFINED ? VK_IMAGE_LAYOUT_GENERAL : t->lin_layout);
		vk->CmdCopyImage(cb, t->lin_image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, t->image,
		    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &ic);
		t->lin_layout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
	}
	svk_tile_bytes += (unsigned long long)w * h * t->bpp;
	svk_unlock();
	return 0;
}

/* Levels 1.. from level 0, each a linear blit of the one above (Metal's generateMipmapsForTexture:). */
int sweet_vk_tex_gen_mips(struct sweet_vk *vk, struct sweet_vk_tex *t)
{
	VkCommandBuffer cb;
	int r = -1;

	if (t == NULL || t->image == VK_NULL_HANDLE || t->levels <= 1 || vk->CmdBlitImage == NULL) {
		return t != NULL && t->levels <= 1 ? 0 : -1;
	}
	/*
	 * Recorded into the open batch (opened here if none), in order with the draws (2026-12-26): it submitted and waited on
	 * its own (run cycle-20261226T231053Z: 61 per run, 1.1 s). SMTL_MIPS_FLUSH=1 keeps the old submit.
	 */
	{
		static int own = -1;

		if (own < 0) {
			const char *e = getenv("SMTL_MIPS_FLUSH");

			own = e != NULL && *e == '1';
		}
		if (own) {
			svk_lock();
			cb = sweet_vk_cmd_begin(vk);
		} else {
			svk_lock_keep();
			svk_entry_fn = __func__;
			if (svk_batch_cb != VK_NULL_HANDLE && svk_batch_vk != vk) {
				(void)svk_batch_flush_unlocked_why(0);
			}
			if (svk_batch_cb == VK_NULL_HANDLE) {
				svk_batch_cb = svk_batch_begin(vk);
				svk_batch_vk = vk;
				svk_batch_draws = 0;
				svk_ts_begin(vk, svk_batch_cb);
			}
			svk_pend_close();	/* the mip chain goes after the merged draws before it */
			cb = svk_batch_cb;
		}
		if (cb != VK_NULL_HANDLE && !own) {
			for (uint32_t l = 1; l < t->levels; l++) {
				VkImageBlit bl = { 0 };
				int32_t sw = (int32_t)(t->width >> (l - 1)), sh = (int32_t)(t->height >> (l - 1));
				int32_t dw = (int32_t)(t->width >> l), dh = (int32_t)(t->height >> l);

				sweet_vk_image_barrier_levels(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, l - 1, 1);
				sweet_vk_image_barrier_levels(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, l, 1);
				bl.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
				bl.srcSubresource.mipLevel = l - 1;
				bl.srcSubresource.layerCount = 1;
				bl.srcOffsets[1].x = sw > 0 ? sw : 1;
				bl.srcOffsets[1].y = sh > 0 ? sh : 1;
				bl.srcOffsets[1].z = 1;
				bl.dstSubresource = bl.srcSubresource;
				bl.dstSubresource.mipLevel = l;
				bl.dstOffsets[1].x = dw > 0 ? dw : 1;
				bl.dstOffsets[1].y = dh > 0 ? dh : 1;
				bl.dstOffsets[1].z = 1;
				vk->CmdBlitImage(cb, t->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, t->image,
				    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bl, VK_FILTER_LINEAR);
			}
			sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
			svk_unlock();
			return 0;
		}
	}
	if (cb != VK_NULL_HANDLE) {
		for (uint32_t l = 1; l < t->levels; l++) {
			VkImageBlit bl = { 0 };
			int32_t sw = (int32_t)(t->width >> (l - 1)), sh = (int32_t)(t->height >> (l - 1));
			int32_t dw = (int32_t)(t->width >> l), dh = (int32_t)(t->height >> l);

			sweet_vk_image_barrier_levels(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, l - 1, 1);
			sweet_vk_image_barrier_levels(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, l, 1);
			bl.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
			bl.srcSubresource.mipLevel = l - 1;
			bl.srcSubresource.layerCount = 1;
			bl.srcOffsets[1].x = sw > 0 ? sw : 1;
			bl.srcOffsets[1].y = sh > 0 ? sh : 1;
			bl.srcOffsets[1].z = 1;
			bl.dstSubresource = bl.srcSubresource;
			bl.dstSubresource.mipLevel = l;
			bl.dstOffsets[1].x = dw > 0 ? dw : 1;
			bl.dstOffsets[1].y = dh > 0 ? dh : 1;
			bl.dstOffsets[1].z = 1;
			vk->CmdBlitImage(cb, t->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, t->image,
			    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bl, VK_FILTER_LINEAR);
		}
		sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
		r = vk->EndCommandBuffer(cb) == VK_SUCCESS && sweet_vk_cmd_submit(vk, cb) == 0 ? 0 : -1;
		sweet_vk_cmd_free(vk, cb);
	}
	svk_unlock();
	return r;
}

/*
 * Panel twin (xnu 0427): the whole of `src` scaled (linear) onto the whole of `dst` and submitted, so the kernel can
 * copy `dst` to the panel 1:1 instead of scaling `src` with the CPU (run cycle-20261218T204721Z: 47..54 ms per
 * present while animating, sweetfb_copytime).
 */
int sweet_vk_tex_blit_scaled(struct sweet_vk *vk, struct sweet_vk_tex *src, struct sweet_vk_tex *dst)
{
	VkCommandBuffer cb;
	VkImageBlit bl = { 0 };
	int r = -1;

	if (src == NULL || dst == NULL || src->image == VK_NULL_HANDLE || dst->image == VK_NULL_HANDLE ||
	    vk->CmdBlitImage == NULL) {
		return -1;
	}
	svk_lock_keep();
	svk_entry_fn = __func__;
	if (svk_batch_cb != VK_NULL_HANDLE && svk_batch_vk == vk) {
		/* the panel twin of a commit: recorded into the commit's open batch, in order after its draws (2026-12-26) */
		svk_pend_close();
		cb = svk_batch_cb;
		sweet_vk_image_barrier(vk, cb, src, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
		sweet_vk_image_barrier(vk, cb, dst, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
		bl.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
		bl.srcSubresource.layerCount = 1;
		bl.srcOffsets[1].x = (int32_t)src->width;
		bl.srcOffsets[1].y = (int32_t)src->height;
		bl.srcOffsets[1].z = 1;
		bl.dstSubresource = bl.srcSubresource;
		bl.dstOffsets[1].x = (int32_t)dst->width;
		bl.dstOffsets[1].y = (int32_t)dst->height;
		bl.dstOffsets[1].z = 1;
		vk->CmdBlitImage(cb, src->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, dst->image,
		    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bl, VK_FILTER_LINEAR);
		sweet_vk_image_barrier(vk, cb, dst, VK_IMAGE_LAYOUT_GENERAL);
		svk_unlock();
		return 0;
	}
	svk_lock_from(__func__);
	svk_unlock();	/* svk_lock_from took the lock a second time (recursive) */
	cb = sweet_vk_cmd_begin(vk);
	if (cb != VK_NULL_HANDLE) {
		sweet_vk_image_barrier(vk, cb, src, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
		sweet_vk_image_barrier(vk, cb, dst, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
		bl.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
		bl.srcSubresource.layerCount = 1;
		bl.srcOffsets[1].x = (int32_t)src->width;
		bl.srcOffsets[1].y = (int32_t)src->height;
		bl.srcOffsets[1].z = 1;
		bl.dstSubresource = bl.srcSubresource;
		bl.dstOffsets[1].x = (int32_t)dst->width;
		bl.dstOffsets[1].y = (int32_t)dst->height;
		bl.dstOffsets[1].z = 1;
		vk->CmdBlitImage(cb, src->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, dst->image,
		    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bl, VK_FILTER_LINEAR);
		sweet_vk_image_barrier(vk, cb, dst, VK_IMAGE_LAYOUT_GENERAL);
		r = vk->EndCommandBuffer(cb) == VK_SUCCESS && sweet_vk_cmd_submit(vk, cb) == 0 ? 0 : -1;
		sweet_vk_cmd_free(vk, cb);
	}
	svk_unlock();
	return r;
}

/* 1 = queued in svk_zombie (see there), 0 = not needed (nothing in flight) or no room: destroy now after the old flush */
static int
svk_zombie_add(int is_tex, const struct sweet_vk_tex *t, VkBuffer buf, VkDeviceMemory mem)
{
	struct svk_zombie *z;

	if (svk_batch_cb == VK_NULL_HANDLE && !svk_pending) {
		return 0;
	}
	if (svk_zombie == NULL) {
		svk_zombie = calloc(SVK_ZOMBIES, sizeof(*svk_zombie));
	}
	if (svk_zombie == NULL || svk_nzombie == SVK_ZOMBIES) {
		return 0;
	}
	z = &svk_zombie[svk_nzombie++];
	z->tag = svk_serial_sub + (svk_batch_cb != VK_NULL_HANDLE ? 1 : 0);
	z->is_tex = is_tex;
	if (is_tex) {
		z->t = *t;
	} else {
		z->buf = buf;
		z->mem = mem;
	}
	return 1;
}

void sweet_vk_tex_destroy(struct sweet_vk *vk, struct sweet_vk_tex *t)
{
	svk_lock_keep();
	svk_entry_fn = __func__;
	if (svk_zombie_add(1, t, VK_NULL_HANDLE, VK_NULL_HANDLE)) {
		memset(t, 0, sizeof(*t));
		svk_unlock();
		return;
	}
	svk_unlock();
	svk_lock();
	sweet_vk_tex_destroy_unlocked(vk, t);
	svk_unlock();
}

/* the upload recorded into the open draw batch (see svk_bstage); 0 = recorded, 1 = not possible here (take the old path) */
static int
svk_tex_upload_batched(struct sweet_vk *vk, struct sweet_vk_tex *t, const void *pixels, unsigned bpr)
{
	static int off_switch = -1;
	VkBufferImageCopy region = { 0 };
	VkDeviceSize off, size;
	VkCommandBuffer cb;

	if (off_switch < 0) {
		const char *e = getenv("SMTL_UPLOAD_FLUSH");

		off_switch = e != NULL && *e == '1';
	}
	if (off_switch || pixels == NULL || bpr < t->width * t->bpp || svk_batch_cb == VK_NULL_HANDLE || svk_batch_vk != vk) {
		return 1;
	}
	size = (VkDeviceSize)t->width * t->height * t->bpp;
	if (svk_bstage_alloc(vk, size, &off) != 0) {
		return 1;
	}
	for (uint32_t row = 0; row < t->height; row++) {
		memcpy((uint8_t *)svk_bstage.map + off + (VkDeviceSize)row * t->width * t->bpp,
		    (const uint8_t *)pixels + (VkDeviceSize)row * bpr, (size_t)t->width * t->bpp);
	}
	svk_pend_close();	/* the upload goes after the merged draws before it */
	cb = svk_batch_cb;
	sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
	region.bufferOffset = off;
	region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
	region.imageSubresource.layerCount = 1;
	region.imageExtent.width = t->width;
	region.imageExtent.height = t->height;
	region.imageExtent.depth = 1;
	vk->CmdCopyBufferToImage(cb, svk_bstage.buf, t->image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
	sweet_vk_image_barrier(vk, cb, t, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
	svk_perf.batched_uploads++;
	return 0;
}

int sweet_vk_tex_upload(struct sweet_vk *vk, struct sweet_vk_tex *t, const void *pixels, unsigned bpr)
{
	int r;

	svk_lock_keep();
	svk_entry_fn = __func__;
	{
		uint64_t t0 = svk_now_ns();

		r = svk_tex_upload_batched(vk, t, pixels, bpr);
		if (r != 0) {
			if (svk_batch_cb != VK_NULL_HANDLE) {
				(void)svk_batch_flush_unlocked_why(0);
			}
			r = sweet_vk_tex_upload_unlocked(vk, t, pixels, bpr);
		}
		svk_perf.uploads++;
		svk_perf.upload_ns += svk_now_ns() - t0;
		svk_perf.upload_bytes += (unsigned long long)t->height * bpr;
	}
	svk_unlock();
	return r;
}

int sweet_vk_tex_read_texel(struct sweet_vk *vk, struct sweet_vk_tex *t, uint32_t x, uint32_t y, uint8_t *out)
{
	int r;

	svk_lock();
	r = sweet_vk_tex_read_texel_unlocked(vk, t, x, y, out);
	svk_unlock();
	return r;
}

int sweet_vk_tex_download_rect(struct sweet_vk *vk, struct sweet_vk_tex *t, uint32_t x, uint32_t y, uint32_t w,
    uint32_t h, void *pixels, unsigned bpr)
{
	int r;

	svk_lock();
	{
		uint64_t t0 = svk_now_ns();

		r = sweet_vk_tex_download_rect_unlocked(vk, t, x, y, w, h, pixels, bpr);
		svk_perf.downloads++;
		svk_perf.download_ns += svk_now_ns() - t0;
		svk_perf.download_bytes += (unsigned long long)w * h * t->bpp;
	}
	svk_unlock();
	return r;
}

int sweet_vk_tex_download(struct sweet_vk *vk, struct sweet_vk_tex *t, void *pixels, unsigned bpr)
{
	int r;

	svk_lock();
	{
		uint64_t t0 = svk_now_ns();

		r = sweet_vk_tex_download_unlocked(vk, t, pixels, bpr);
		svk_perf.downloads++;
		svk_perf.download_ns += svk_now_ns() - t0;
		svk_perf.download_bytes += (unsigned long long)t->height * t->width * t->bpp;
	}
	svk_unlock();
	return r;
}

int sweet_vk_ca_pipeline2(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor, int dst_factor, const uint32_t *vert, size_t vert_bytes, const uint32_t *frag, size_t frag_bytes, const struct ca_vertex_attr *attrs, unsigned attr_count, const struct ca_vertex_buf *bufs, unsigned buf_count, int topology, VkPipeline *pipeline, VkPipelineLayout *layout, VkRenderPass *pass)
{
	int r;

	svk_lock_create();	/* creates only: the open batch stays open (2026-12-26) */
	r = sweet_vk_ca_pipeline2_unlocked(vk, vk_format, blend_enable, src_factor, dst_factor, vert, vert_bytes, frag, frag_bytes, attrs, attr_count, bufs, buf_count, topology, pipeline, layout, pass);
	svk_unlock();
	return r;
}

int sweet_vk_ca_pipeline3(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor, int dst_factor, int src_alpha_factor, int dst_alpha_factor, int app, const uint32_t *vert, size_t vert_bytes, const uint32_t *frag, size_t frag_bytes, const struct ca_vertex_attr *attrs, unsigned attr_count, const struct ca_vertex_buf *bufs, unsigned buf_count, int topology, VkPipeline *pipeline, VkPipelineLayout *layout, VkRenderPass *pass)
{
	int r;

	svk_lock_create();	/* creates only: the open batch stays open (2026-12-26) */
	r = sweet_vk_ca_pipeline3_unlocked(vk, vk_format, blend_enable, src_factor, dst_factor, src_alpha_factor, dst_alpha_factor, app, vert, vert_bytes, frag, frag_bytes, attrs, attr_count, bufs, buf_count, topology, pipeline, layout, pass);
	svk_unlock();
	return r;
}

int sweet_vk_flush(struct sweet_vk *vk)
{
	int r;

	(void)vk;
	svk_lock_keep();
	svk_entry_fn = __func__;
	r = svk_batch_flush_unlocked_why(5);
	svk_unlock();
	return r;
}

/* submit the open batch without waiting for it (see svk_defer); 0 on success, *ticket = slot + 1 | gen << 8 (0: nothing in flight) */
int sweet_vk_flush_async(struct sweet_vk *vk, uint64_t *ticket)
{
	int r;

	svk_lock_keep();
	svk_entry_fn = __func__;
	if (svk_batch_vk == NULL) {
		svk_batch_vk = vk;
	}
	svk_last_slot = -1;
	svk_defer = 1;
	r = svk_batch_flush_unlocked_why(5);
	svk_defer = 0;
	*ticket = 0;
	if (svk_last_slot < 0) {	/* nothing new in flight: the newest pending batch, if any, holds this commit's earlier work */
		uint64_t best = 0;

		for (unsigned i = 0; i < SVK_SLOTS; i++) {
			if (svk_slot[i].pending && svk_slot[i].gen >= best) {
				best = svk_slot[i].gen;
				svk_last_slot = (int)i;
			}
		}
	}
	if (svk_last_slot >= 0 && svk_slot[svk_last_slot].pending) {
		*ticket = (uint64_t)(svk_last_slot + 1) | svk_slot[svk_last_slot].gen << 8;
	} else if (svk_pending) {
		*ticket = UINT64_MAX;	/* in flight without a slot: wait for the queue */
	}
	svk_unlock();
	return r;
}

/*
 * The completion of an asynchronous commit, on SweetMetal's completion queue. It used to wait for the queue with the GPU lock
 * held (sweet_vk_settle), which stalled the render thread's next draws for the whole wait. Now it waits for the slot's fence
 * outside the lock (vkWaitForFences may run concurrently with other device calls; the shim drops its own lock for the kernel
 * wait too). The fence is reset only by svk_batch_flush when the slot is submitted again, and svk_batch_begin first waits
 * until no thread waits on it (waiters), so a waiter never sees the fence reset under it.
 */
void sweet_vk_wait_ticket(struct sweet_vk *vk, uint64_t ticket)
{
	struct svk_slot *sl;
	unsigned s;
	uint64_t gen;
	VkFence f;
	VkResult r;

	if (ticket == 0) {
		return;
	}
	if (ticket == UINT64_MAX) {
		sweet_vk_settle(vk);
		return;
	}
	s = (unsigned)(ticket & 0xff) - 1;
	gen = ticket >> 8;
	if (s >= SVK_SLOTS) {
		return;
	}
	sl = &svk_slot[s];
	svk_lock_keep();
	if (sl->gen != gen || !sl->pending) {
		svk_unlock();
		return;
	}
	__atomic_add_fetch(&sl->waiters, 1, __ATOMIC_ACQ_REL);
	f = sl->fence;
	svk_unlock();
	r = vk->WaitForFences(vk->dev, 1, &f, VK_TRUE, 10000000000ull);
	__atomic_sub_fetch(&sl->waiters, 1, __ATOMIC_ACQ_REL);
	svk_lock_keep();
	if (sl->gen == gen && sl->pending && r == VK_SUCCESS) {
		sl->pending = 0;
		svk_note_done(sl->serial);
		svk_zombies_reap(vk);
		if (svk_pending_cb == sl->cb) {
			svk_pending_cb = VK_NULL_HANDLE;
		}
		svk_pending = 0;
		for (unsigned i = 0; i < SVK_SLOTS; i++) {
			svk_pending |= svk_slot[i].pending;
		}
	}
	svk_unlock();
	if (r != VK_SUCCESS) {
		smtl_log("%s: batch of slot %u: fence wait -> %d, waiting for the queue", SWEET_VK_TAG, s, r);
		sweet_vk_settle(vk);
	}
}

/* wait until everything submitted so far has run (the completion of an asynchronous commit) */
void sweet_vk_settle(struct sweet_vk *vk)
{
	svk_lock_keep();
	svk_settle_unlocked(svk_batch_vk != NULL ? svk_batch_vk : vk);
	svk_unlock();
}

void sweet_vk_perf_take(struct sweet_vk_perf *out)
{
	svk_lock_keep();
	svk_perf.tile_bytes = svk_tile_bytes;
	svk_tile_bytes = 0;
	svk_perf.load_skips = svk_load_skips;
	svk_perf.load_skip_px = svk_load_skip_px;
	svk_load_skips = 0;
	svk_load_skip_px = 0;
	for (unsigned b = 0; b < SVK_PT_BUCKETS; b++) {
		svk_perf.pt_n[b] = svk_pt_n[b];
		svk_perf.pt_ns[b] = svk_pt_ns[b];
		svk_perf.pt_px[b] = svk_pt_px[b];
		svk_pt_n[b] = 0;
		svk_pt_ns[b] = 0;
		svk_pt_px[b] = 0;
	}

	svk_perf.rpasses = svk_pend_passes;
	svk_perf.rdraws = svk_pend_draws;
	svk_pend_passes = svk_pend_draws = 0;
	memcpy(svk_perf.rwhy, svk_pend_why, sizeof(svk_perf.rwhy) < sizeof(svk_pend_why) ? sizeof(svk_perf.rwhy) : sizeof(svk_pend_why));
	memset(svk_pend_why, 0, sizeof(svk_pend_why));
	*out = svk_perf;
	memset(&svk_perf, 0, sizeof(svk_perf));
	svk_unlock();
}

int sweet_vk_ca_draw(struct sweet_vk *vk, const struct ca_draw *d)
{
	int r;

	svk_lock_keep();
	svk_entry_fn = __func__;
	{
		uint64_t t0 = svk_now_ns();

		r = sweet_vk_ca_draw_unlocked(vk, d);
		svk_perf.draws++;
		svk_perf.draw_ns += svk_now_ns() - t0;
	}
	svk_unlock();
	return r;
}

int sweet_vk_sampler_create(struct sweet_vk *vk, const struct sweet_vk_sampler_params *p, VkSampler *out)
{
	int r;

	svk_lock_create();	/* creates only: the open batch stays open (2026-12-26) */
	r = sweet_vk_sampler_create_unlocked(vk, p, out);
	svk_unlock();
	return r;
}

int sweet_vk_triangle(struct sweet_vk *vk, uint32_t width, uint32_t height, const uint32_t *vert_spv, size_t vert_bytes, const uint32_t *frag_spv, size_t frag_bytes, const float clear[4], int draw, void **pixels)
{
	int r;

	svk_lock();
	r = sweet_vk_triangle_unlocked(vk, width, height, vert_spv, vert_bytes, frag_spv, frag_bytes, clear, draw, pixels);
	svk_unlock();
	return r;
}

int sweet_vk_fill(struct sweet_vk *vk, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, uint32_t value)
{
	int r;

	svk_lock();
	r = sweet_vk_fill_unlocked(vk, dst, off, size, value);
	svk_unlock();
	return r;
}

int sweet_vk_copy(struct sweet_vk *vk, VkBuffer src, VkDeviceSize src_off, VkBuffer dst, VkDeviceSize dst_off, VkDeviceSize size)
{
	int r;

	svk_lock();
	r = sweet_vk_copy_unlocked(vk, src, src_off, dst, dst_off, size);
	svk_unlock();
	return r;
}

/* take (on = 1) or drop (on = 0) the entry-point lock around a sequence of calls that shares state above them */
void
sweet_vk_serialize(int on)
{
	/*
	 * the commit's own lock keeps the batch open: taking it (once per commit and again per render pass) submitted
	 * the batch each time, 420 of ~700 submits per 2 s (SMTL_PERF submits by entry, run cycle-20261218T234118Z).
	 * Only the commit's thread can add to the batch while it holds the lock; the commit submits it at its end.
	 */
	if (on) {
		svk_lock_keep();
		svk_entry_fn = __func__;
	} else {
		svk_unlock();
	}
}
