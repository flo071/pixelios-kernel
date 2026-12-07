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
#define SWEET_VK_CMDS 4
	VkCommandBuffer cmds[SWEET_VK_CMDS];	/* reused: allocating per frame grew the shim mapping arena (M4 panel runs) */
	unsigned cmd_next;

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
	PFN_vkCreateShaderModule CreateShaderModule;
	PFN_vkCreateDescriptorSetLayout CreateDescriptorSetLayout;
	PFN_vkCreatePipelineLayout CreatePipelineLayout;
	PFN_vkCreateComputePipelines CreateComputePipelines;
	PFN_vkCreateDescriptorPool CreateDescriptorPool;
	PFN_vkAllocateDescriptorSets AllocateDescriptorSets;
	PFN_vkUpdateDescriptorSets UpdateDescriptorSets;
	PFN_vkCmdBindPipeline CmdBindPipeline;
	PFN_vkCmdBindDescriptorSets CmdBindDescriptorSets;
	PFN_vkCmdDispatch CmdDispatch;
	PFN_vkCreateImage CreateImage;
	PFN_vkGetImageMemoryRequirements GetImageMemoryRequirements;
	PFN_vkBindImageMemory BindImageMemory;
	PFN_vkCreateImageView CreateImageView;
	PFN_vkCreateRenderPass CreateRenderPass;
	PFN_vkCreateFramebuffer CreateFramebuffer;
	PFN_vkCreateGraphicsPipelines CreateGraphicsPipelines;
	PFN_vkCmdBeginRenderPass CmdBeginRenderPass;
	PFN_vkCmdEndRenderPass CmdEndRenderPass;
	PFN_vkCmdDraw CmdDraw;
	PFN_vkCmdCopyImageToBuffer CmdCopyImageToBuffer;
	PFN_vkCmdPipelineBarrier CmdPipelineBarrier;
	PFN_vkResetCommandPool ResetCommandPool;
	PFN_vkCmdClearColorImage CmdClearColorImage;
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

/* One compute pipeline with a single storage-buffer binding 0, plus its descriptor set. */
struct sweet_vk_compute {
	VkShaderModule module;
	VkDescriptorSetLayout set_layout;
	VkPipelineLayout pipe_layout;
	VkPipeline pipeline;
	VkDescriptorPool pool;
	VkDescriptorSet set;
};

int sweet_vk_compute_create(struct sweet_vk *vk, const uint32_t *spv, size_t bytes,
    struct sweet_vk_compute *c);
int sweet_vk_compute_bind(struct sweet_vk *vk, struct sweet_vk_compute *c, VkBuffer buf);
int sweet_vk_compute_run(struct sweet_vk *vk, struct sweet_vk_compute *c, uint32_t gx,
    uint32_t gy, uint32_t gz);

/* M5: one CA-style graphics pipeline: two SPIR-V modules, one color attachment of `vk_format`, optional
 * blending, a four-Float4 vertex input (the descriptor the CA modules were translated with). */
int sweet_vk_ca_pipeline(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor, int dst_factor,
    const uint32_t *vert, size_t vert_bytes, const uint32_t *frag, size_t frag_bytes,
    VkPipeline *pipeline, VkPipelineLayout *layout, VkRenderPass *pass);
void sweet_vk_ca_pipeline_destroy(struct sweet_vk *vk, VkPipeline pipeline, VkPipelineLayout layout, VkRenderPass pass);

/* M4a bisect: clear an image with vkCmdClearColorImage, copy it back, return the pixels (no render pass). */
int sweet_vk_clear_image(struct sweet_vk *vk, uint32_t width, uint32_t height, const float clear[4], void **pixels);

/* Stage-M4 gate: render one triangle (the m4.vert/m4.frag SPIR-V) into a width x height RGBA8 image,
 * copy it back and return a malloc'd RGBA8 buffer. 0 on success. */
int sweet_vk_triangle(struct sweet_vk *vk, uint32_t width, uint32_t height,
    const uint32_t *vert_spv, size_t vert_bytes, const uint32_t *frag_spv, size_t frag_bytes,
    const float clear[4], int draw, void **pixels);

/* Synchronous transfer commands (submit + vkQueueWaitIdle). 0 on success. */
int sweet_vk_fill(struct sweet_vk *vk, VkBuffer dst, VkDeviceSize off, VkDeviceSize size,
    uint32_t value);
int sweet_vk_copy(struct sweet_vk *vk, VkBuffer src, VkDeviceSize src_off, VkBuffer dst,
    VkDeviceSize dst_off, VkDeviceSize size);

#endif /* SWEET_VK_H */
