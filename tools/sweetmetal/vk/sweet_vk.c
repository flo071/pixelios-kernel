#include "sweet_vk.h"

#include <dlfcn.h>
#include <string.h>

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

int
sweet_vk_open(struct sweet_vk *vk, const char *icd_path)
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
	GET_DEV(CreateBuffer, "vkCreateBuffer");
	GET_DEV(DestroyBuffer, "vkDestroyBuffer");
	GET_DEV(GetBufferMemoryRequirements, "vkGetBufferMemoryRequirements");
	GET_DEV(AllocateMemory, "vkAllocateMemory");
	GET_DEV(FreeMemory, "vkFreeMemory");
	GET_DEV(BindBufferMemory, "vkBindBufferMemory");
	GET_DEV(MapMemory, "vkMapMemory");
	GET_DEV(UnmapMemory, "vkUnmapMemory");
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
	GET_DEV(CmdCopyImageToBuffer, "vkCmdCopyImageToBuffer");
	GET_DEV(CmdPipelineBarrier, "vkCmdPipelineBarrier");
	{
		PFN_vkResetCommandPool rp = (PFN_vkResetCommandPool)get_device_proc(vk->dev, "vkResetCommandPool");
		vk->ResetCommandPool = rp;
	}
	GET_DEV(CmdClearColorImage, "vkCmdClearColorImage");
	GET_DEV(QueueWaitIdle, "vkQueueWaitIdle");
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

int
sweet_vk_buffer_create(struct sweet_vk *vk, VkDeviceSize size, VkBuffer *buf,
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
	mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
	mai.allocationSize = req.size;
	mai.memoryTypeIndex = type;
	result = vk->AllocateMemory(vk->dev, &mai, NULL, mem);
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

void
sweet_vk_buffer_destroy(struct sweet_vk *vk, VkBuffer buf, VkDeviceMemory mem)
{
	if (buf != VK_NULL_HANDLE) {
		vk->DestroyBuffer(vk->dev, buf, NULL);
	}
	if (mem != VK_NULL_HANDLE) {
		vk->FreeMemory(vk->dev, mem, NULL);
	}
}

int
sweet_vk_cmd_submit(struct sweet_vk *vk, VkCommandBuffer cb)
{
	VkSubmitInfo submit = { 0 };

	submit.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
	submit.commandBufferCount = 1;
	submit.pCommandBuffers = &cb;
	if (vk->QueueSubmit(vk->queue, 1, &submit, VK_NULL_HANDLE) != VK_SUCCESS) {
		return -1;
	}
	return vk->QueueWaitIdle(vk->queue) == VK_SUCCESS ? 0 : -1;
}

VkCommandBuffer
sweet_vk_cmd_begin(struct sweet_vk *vk)
{
	VkCommandBufferBeginInfo bi = { 0 };
	VkCommandBuffer cb = vk->cmds[vk->cmd_next++ % SWEET_VK_CMDS];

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


void
sweet_vk_cmd_free(struct sweet_vk *vk, VkCommandBuffer cb)
{
	/* the buffers are pre-allocated and reused by sweet_vk_cmd_begin; nothing to free per call */
	(void)vk;
	(void)cb;
}

int
sweet_vk_fill(struct sweet_vk *vk, VkBuffer dst, VkDeviceSize off, VkDeviceSize size,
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

int
sweet_vk_copy(struct sweet_vk *vk, VkBuffer src, VkDeviceSize src_off, VkBuffer dst,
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

int
sweet_vk_compute_create(struct sweet_vk *vk, const uint32_t *spv, size_t bytes,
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

int
sweet_vk_compute_bind(struct sweet_vk *vk, struct sweet_vk_compute *c, VkBuffer buf)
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

int
sweet_vk_compute_run(struct sweet_vk *vk, struct sweet_vk_compute *c, uint32_t gx,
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

int
sweet_vk_triangle(struct sweet_vk *vk, uint32_t width, uint32_t height,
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

int
sweet_vk_clear_image(struct sweet_vk *vk, uint32_t width, uint32_t height, const float clear[4], void **pixels)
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
	pc.size = 64;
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

int
sweet_vk_ca_pipeline(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor, int dst_factor,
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
	sub.colorAttachmentCount = 1;
	sub.pColorAttachments = &att_ref;
	rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
	rpci.attachmentCount = 1;
	rpci.pAttachments = &att;
	rpci.subpassCount = 1;
	rpci.pSubpasses = &sub;
	smtl_log("SWEET VK: ca_pipeline %d enter (rp)", vk_format);
	if (vk->CreateRenderPass(vk->dev, &rpci, NULL, pass) != VK_SUCCESS) {
		return -1;
	}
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
		VkResult pr = vk->CreateGraphicsPipelines(vk->dev, VK_NULL_HANDLE, 1, &gpci, NULL, pipeline);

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

void
sweet_vk_ca_pipeline_destroy(struct sweet_vk *vk, VkPipeline pipeline, VkPipelineLayout layout, VkRenderPass pass)
{
	PFN_vkDestroyPipeline dp = (PFN_vkDestroyPipeline)vk_get(vk->gipa, vk->instance, "vkDestroyPipeline");
	PFN_vkDestroyPipelineLayout dl = (PFN_vkDestroyPipelineLayout)vk_get(vk->gipa, vk->instance, "vkDestroyPipelineLayout");
	PFN_vkDestroyRenderPass dr = (PFN_vkDestroyRenderPass)vk_get(vk->gipa, vk->instance, "vkDestroyRenderPass");

	if (pipeline != VK_NULL_HANDLE && dp != NULL) dp(vk->dev, pipeline, NULL);
	if (layout != VK_NULL_HANDLE && dl != NULL) dl(vk->dev, layout, NULL);
	if (pass != VK_NULL_HANDLE && dr != NULL) dr(vk->dev, pass, NULL);
}
