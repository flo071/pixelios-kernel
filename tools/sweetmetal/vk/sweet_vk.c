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
		if (get_queue == NULL) {
			return -1;
		}
		get_queue(vk->dev, vk->qfam, 0, &vk->queue);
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
	VkCommandBufferAllocateInfo ai = { 0 };
	VkCommandBufferBeginInfo bi = { 0 };
	VkCommandBuffer cb = VK_NULL_HANDLE;

	ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
	ai.commandPool = vk->pool;
	ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
	ai.commandBufferCount = 1;
	if (vk->AllocateCommandBuffers(vk->dev, &ai, &cb) != VK_SUCCESS) {
		return VK_NULL_HANDLE;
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
	if (cb != VK_NULL_HANDLE) {
		vk->FreeCommandBuffers(vk->dev, vk->pool, 1, &cb);
	}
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
