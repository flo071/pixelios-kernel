/*
 * sweet_vk: the small Vulkan seam shared by the stage-M1 gate (sweetvktest) and the stage-M2 Metal
 * device (SweetMetal.bundle), docs/research/46.
 *
 * There is no Vulkan loader on the port: the PanVK ICD is opened directly with dlopen() and every
 * entry point is resolved through vk_icdGetInstanceProcAddr. The ICD's drm* symbols come from the
 * embedding image (panvk_drm_devices.c + sweet_drm_csf.c), which the Metal bundle links in.
 *
 * M2 scope: one instance, one physical device, one queue, one command pool, host-visible/coherent
 * buffers and synchronous fill/copy. No swapchain, no WSI, no teardown on the device (the known
 * vkDestroyDevice EXC_GUARD is an M2 item; process exit reclaims it).
 */
#ifndef SWEET_VK_H
#define SWEET_VK_H

#include <stdint.h>
#include <vulkan/vulkan.h>

struct sweet_vk {
	void *lib;
	PFN_vkGetInstanceProcAddr gipa;
	VkInstance instance;
	VkPhysicalDevice phys;
	VkDevice dev;
	VkQueue queue;
	uint32_t qfam;
	VkCommandPool pool;

	PFN_vkCreateBuffer CreateBuffer;
	PFN_vkDestroyBuffer DestroyBuffer;
	PFN_vkGetBufferMemoryRequirements GetBufferMemoryRequirements;
	PFN_vkAllocateMemory AllocateMemory;
	PFN_vkFreeMemory FreeMemory;
	PFN_vkBindBufferMemory BindBufferMemory;
	PFN_vkMapMemory MapMemory;
	PFN_vkUnmapMemory UnmapMemory;
	PFN_vkAllocateCommandBuffers AllocateCommandBuffers;
	PFN_vkFreeCommandBuffers FreeCommandBuffers;
	PFN_vkBeginCommandBuffer BeginCommandBuffer;
	PFN_vkEndCommandBuffer EndCommandBuffer;
	PFN_vkCmdFillBuffer CmdFillBuffer;
	PFN_vkCmdCopyBuffer CmdCopyBuffer;
	PFN_vkQueueSubmit QueueSubmit;
	PFN_vkCmdPipelineBarrier CmdPipelineBarrier;
	PFN_vkQueueWaitIdle QueueWaitIdle;
};

/* Open the ICD at `icd_path` and create instance/device/queue/pool. 0 on success, -1 on failure
 * (each step logs through `log`). */
int sweet_vk_open(struct sweet_vk *vk, const char *icd_path);

/* A host-visible, coherent buffer with a permanent CPU mapping; out_map is the base. */
int sweet_vk_buffer_create(struct sweet_vk *vk, VkDeviceSize size, VkBuffer *buf,
    VkDeviceMemory *mem, void **out_map);
void sweet_vk_buffer_destroy(struct sweet_vk *vk, VkBuffer buf, VkDeviceMemory mem);

/* Command-buffer helpers for the Metal blit encoder: begin records ONE_TIME, submit waits. */
VkCommandBuffer sweet_vk_cmd_begin(struct sweet_vk *vk);
int sweet_vk_cmd_submit(struct sweet_vk *vk, VkCommandBuffer cb);
void sweet_vk_cmd_free(struct sweet_vk *vk, VkCommandBuffer cb);

/* Transfer-to-transfer barrier: the next blit sees the previous blit's writes. */
void sweet_vk_cmd_barrier(struct sweet_vk *vk, VkCommandBuffer cb);

/* Synchronous transfer commands (submit + vkQueueWaitIdle). 0 on success. */
int sweet_vk_fill(struct sweet_vk *vk, VkBuffer dst, VkDeviceSize off, VkDeviceSize size,
    uint32_t value);
int sweet_vk_copy(struct sweet_vk *vk, VkBuffer src, VkDeviceSize src_off, VkBuffer dst,
    VkDeviceSize dst_off, VkDeviceSize size);

#endif /* SWEET_VK_H */
