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

#define SWEET_VK_MAX_LEVELS 14	/* mip levels of one texture: 8192 pixels wide */
#define SWEET_VK_CA_CX 3	/* constexpr samplers of one CA pair: variable_blur_frag_lph has three */

struct sweet_vk {
	void *lib;
	PFN_vkGetInstanceProcAddr gipa;
	VkInstance instance;
	VkPhysicalDevice phys;
	VkDevice dev;
	VkQueue queue;
	uint32_t qfam;
	VkCommandPool pool;
	int bda;			/* M5: bufferDeviceAddress supported (the CA shaders read buffers by address) */
	int runtime_arrays;		/* M5: runtimeDescriptorArray supported (CA's set 1 image/sampler arrays) */
	int f12_checked;
	int can_import;			/* IOSurface import extensions enabled (sweet_vk_tex_import) */
	int tile_image;			/* VK_EXT_shader_tile_image colour reads enabled (SMTL_FETCH_TILE=1) */
	uint32_t max_wg[3];		/* VkPhysicalDeviceLimits maxComputeWorkGroupSize (Metal maxThreadsPerThreadgroup) */
	uint32_t max_dim2d;		/* VkPhysicalDeviceLimits maxImageDimension2D (Metal maxTextureWidth2D/Height2D) */
	uint32_t max_color_att;		/* VkPhysicalDeviceLimits maxColorAttachments (Metal maxColorAttachments) */
	uint32_t max_stage_images;	/* maxPerStageDescriptorSampledImages (Metal maxFragmentTextures) */
	uint32_t max_stage_samplers;	/* maxPerStageDescriptorSamplers (Metal maxFragmentSamplers) */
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
	PFN_vkInvalidateMappedMemoryRanges InvalidateMappedMemoryRanges;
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
	PFN_vkCmdDrawIndexed CmdDrawIndexed;
	PFN_vkCmdBindVertexBuffers CmdBindVertexBuffers;
	PFN_vkCmdBindIndexBuffer CmdBindIndexBuffer;
	PFN_vkCmdPushConstants CmdPushConstants;
	PFN_vkCmdSetViewport CmdSetViewport;
	PFN_vkCmdSetScissor CmdSetScissor;
	PFN_vkCreateFramebuffer CreateFramebuffer2;
	PFN_vkCreateSampler CreateSampler;
	PFN_vkCmdCopyBufferToImage CmdCopyBufferToImage;
	PFN_vkCmdCopyImageToBuffer CmdCopyImageToBuffer;
	PFN_vkCmdCopyImage CmdCopyImage;
	PFN_vkCmdBlitImage CmdBlitImage;
	PFN_vkCmdPipelineBarrier CmdPipelineBarrier;
	PFN_vkResetCommandPool ResetCommandPool;
	PFN_vkCmdClearColorImage CmdClearColorImage;
	PFN_vkQueueWaitIdle QueueWaitIdle;
	PFN_vkCreateFence CreateFence;		/* batch slots (2026-12-26) */
	PFN_vkResetFences ResetFences;
	PFN_vkGetFenceStatus GetFenceStatus;
	PFN_vkWaitForFences WaitForFences;
	PFN_vkCreateCommandPool CreateCommandPool;
	/* SMTL_PERF_GPU (optional; NULL when the driver lacks them) */
	PFN_vkCreateQueryPool CreateQueryPool;
	PFN_vkCmdResetQueryPool CmdResetQueryPool;
	PFN_vkCmdWriteTimestamp CmdWriteTimestamp;
	PFN_vkGetQueryPoolResults GetQueryPoolResults;
	VkQueryPool ts_pool;
};

/* Open the ICD at `icd_path` and create instance/device/queue/pool. 0 on success, -1 on failure
 * (each step logs through `log`). */
int sweet_vk_open(struct sweet_vk *vk, const char *icd_path);
void sweet_vk_serialize(int on);	/* recursive lock shared with every sweet_vk_* entry point */

/* A host-visible, coherent buffer with a permanent CPU mapping; out_map is the base. */
int sweet_vk_buffer_create(struct sweet_vk *vk, VkDeviceSize size, VkBuffer *buf,
    VkDeviceMemory *mem, void **out_map);
void sweet_vk_buffer_destroy(struct sweet_vk *vk, VkBuffer buf, VkDeviceMemory mem);
/* M5: the buffer's device address (bufferDeviceAddress), 0 when unsupported. */
uint64_t sweet_vk_buffer_address(struct sweet_vk *vk, VkBuffer buf);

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
/* M5: destroy a sampler created by sweet_vk_sampler_create. */
void sweet_vk_sampler_destroy(struct sweet_vk *vk, VkSampler s);

/* M4a bisect: clear an image with vkCmdClearColorImage, copy it back, return the pixels (no render pass). */
int sweet_vk_clear_image(struct sweet_vk *vk, uint32_t width, uint32_t height, const float clear[4], void **pixels);

/*
 * M5: a texture as a VkImage with a persistent host-visible staging buffer. The Metal object keeps a CPU
 * mirror; upload() pushes it into the image before a draw, download() pulls the image back after a render
 * pass (so getBytes/replaceRegion and the IOSurface copies stay coherent).
 */
struct sweet_vk_tex {
	VkImage image;
	VkDeviceMemory mem;		/* VK_NULL_HANDLE when slab is set: the image lies in a shared slab chunk */
	int slab;
	/* mip levels (1 = none). With more, `view` and `fb` are level 0, `sample_view` covers every level, and a
	 * render into level k > 0 uses lview[k]/lfb[k]; llayout holds each level's layout (layout = level 0's) */
	uint32_t levels;
	int llayout[SWEET_VK_MAX_LEVELS];
	VkImageView lview[SWEET_VK_MAX_LEVELS];
	VkFramebuffer lfb[SWEET_VK_MAX_LEVELS];
	VkRenderPass lfb_pass[SWEET_VK_MAX_LEVELS];
	VkImageView view;
	VkFramebuffer fb;		/* cached for the render pass it was made for */
	VkRenderPass fb_pass;
	VkBuffer stage;
	VkDeviceMemory stage_mem;
	void *stage_map;
	VkDeviceSize stage_size;
	uint32_t width, height;
	int vk_format;
	int layout;			/* current image layout (VkImageLayout) */
	unsigned bpp;
	VkImageView sample_view;	/* sampled through a swizzle (A8Unorm: alpha from red); NULL: view */
	/* sweet_vk_tex_tile: an imported surface drawn through a tiled image; the surface's own (linear) image, its memory and
	 * the view and framebuffer made for it before, kept until the texture goes */
	int tiled;
	int lin_layout;
	VkImage lin_image;
	VkDeviceMemory lin_mem;
	VkImageView lin_view;
	VkFramebuffer lin_fb;
};

/* or'ed into vk_format for sweet_vk_tex_create: an A8Unorm texture held in R8_UNORM, sampled as (0, 0, 0, r) the
 * way metal2vulkan's runtime views it (FormatEmulation::AlphaInRed: the translated modules do not convert) */
#define SWEET_VK_ALPHA_IN_RED 0x40000000

/* t becomes an image in IOSurface surface_id's memory (linear, rows row_pitch apart); 0, or -1 when the driver or
 * the kernel cannot import it (then use sweet_vk_tex_create) */
int sweet_vk_tex_import(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h, uint32_t row_pitch,
    uint32_t surface_id, uint64_t size, struct sweet_vk_tex *t);
int sweet_vk_tex_create_levels(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h,
    uint32_t levels, struct sweet_vk_tex *t);
/*
 * An imported surface the GPU draws into gets a tiled (OPTIMAL) image of its own: draws, copies and samples use it, and
 * sweet_vk_tex_tile_xfer copies between it and the surface (push = to the surface). 0 = tiled now (or already), -1 = left
 * as it was. Both record into the open batch.
 */
int sweet_vk_tex_tile(struct sweet_vk *vk, struct sweet_vk_tex *t);
int sweet_vk_tex_tile_xfer(struct sweet_vk *vk, struct sweet_vk_tex *t, int push, uint32_t x, uint32_t y, uint32_t w, uint32_t h);
/* fill levels 1.. of a mipmapped texture from level 0 (MTLBlitCommandEncoder generateMipmapsForTexture:) */
int sweet_vk_tex_gen_mips(struct sweet_vk *vk, struct sweet_vk_tex *t);
/* SMTL_PERF: time spent in the Vulkan side, summed until sweet_vk_perf_take resets it (nanoseconds) */
struct sweet_vk_perf {
	unsigned long submits, draws, uploads, downloads;
	unsigned long long submit_ns, submit_max_ns, draw_ns, upload_ns, download_ns, upload_bytes, download_bytes;
	unsigned long flush[6];	/* batch submits by cause: other entry point, cmd_begin, framebuffer, descriptor pool, fetch copy, pass end */
	unsigned long batched;	/* draws that went out in those batches */
	unsigned long batched_uploads;	/* texture uploads recorded into the open draw batch (no submit of their own) */
	unsigned long long tile_bytes;	/* copied between tiled images and their surfaces (sweet_vk_tex_tile_xfer) */
	unsigned long rwhy[17];	/* why a draw ended an open merged pass (sweet_vk.c svk_pend_why); [9] fetch draws grouped, [10] side passes, [11]-[13] target causes, [14] barrier joins, [15]/[16] renames (new images) */
	unsigned long rpasses, rdraws;	/* render passes begun for CA draws and the draws in them (merged passes, SMTL_VK_MERGE) */
	unsigned long load_skips;	/* merged passes begun without loading their target (SMTL_LOAD_SKIP) */
	unsigned long long load_skip_px;	/* their render area */
	unsigned long pt_n[5];		/* SMTL_PASS_TIME: merged passes by render area bucket, their GPU time and area */
	unsigned long long pt_ns[5], pt_px[5];
	/* submits by the entry point that caused them (a batch flushed by svk_lock counts for the entry point taking
	 * the lock); names are static strings, NULL = unused slot */
	const char *by_fn[12];
	unsigned long by_n[12];
	unsigned long long by_ns[12];
};
void sweet_vk_perf_take(struct sweet_vk_perf *out);
/* the commit-end batch submitted without waiting; sweet_vk_settle waits for everything submitted (asynchronous commit, 2026-12-26) */
/* submit the open batch without waiting; *ticket (0 = nothing in flight) names it for sweet_vk_wait_ticket */
int sweet_vk_flush_async(struct sweet_vk *vk, uint64_t *ticket);
/* wait, without holding the GPU lock, until the batch of a ticket has run */
void sweet_vk_wait_ticket(struct sweet_vk *vk, uint64_t ticket);
void sweet_vk_settle(struct sweet_vk *vk);
/* submit the CA draws recorded so far (sweet_vk_ca_draw batches them) and wait for them; 0 on success */
unsigned long long sweet_vk_mem_held(void);
int sweet_vk_tex_imported(const struct sweet_vk_tex *t);
/* SMTL_SHADER_STATS: names the pipeline being built in the Mesa statistics logged for it */
extern char sweet_vk_pipe_tag[96];
int sweet_vk_tex_blit_scaled(struct sweet_vk *vk, struct sweet_vk_tex *src, struct sweet_vk_tex *dst);
int sweet_vk_flush(struct sweet_vk *vk);
/* SMTL_PASS_DUMP is logging this batch (diagnostic) */
int sweet_vk_dump_active(void);
extern unsigned sweet_vk_dump_seq;
/* one level-0 texel as stored (bpp bytes) into out (SMTL_CA_WATCH diagnostic) */
int sweet_vk_tex_read_texel(struct sweet_vk *vk, struct sweet_vk_tex *t, uint32_t x, uint32_t y, uint8_t *out);
int sweet_vk_tex_create(struct sweet_vk *vk, int vk_format, unsigned bpp, uint32_t w, uint32_t h,
    struct sweet_vk_tex *t);
void sweet_vk_tex_destroy(struct sweet_vk *vk, struct sweet_vk_tex *t);
int sweet_vk_tex_upload(struct sweet_vk *vk, struct sweet_vk_tex *t, const void *pixels, unsigned bpr);
/* the rectangle x,y w*h of level 0 only, into `pixels` laid out as the whole image (rows `bpr` apart) */
int sweet_vk_tex_download_rect(struct sweet_vk *vk, struct sweet_vk_tex *t, uint32_t x, uint32_t y, uint32_t w,
    uint32_t h, void *pixels, unsigned bpr);
int sweet_vk_tex_download(struct sweet_vk *vk, struct sweet_vk_tex *t, void *pixels, unsigned bpr);

/* M5: one CA draw with its own vertex layout and dynamic viewport/scissor. */
struct ca_vertex_attr {
	int location;
	int vk_format;
	uint32_t offset;
	uint32_t buffer;
};

struct ca_vertex_buf {
	uint32_t stride;
	int per_instance;
};

struct ca_draw {
	VkPipeline pipeline;
	VkPipelineLayout layout;
	VkRenderPass pass;		/* the pass the pipeline was built for (per attachment format) */
	struct sweet_vk_tex *target;
	unsigned target_level;		/* the mip level drawn into (the pass's colour attachment level) */
	int clear;			/* loadOp clear instead of load */
	float clear_color[4];
	int32_t viewport_x, viewport_y;
	uint32_t viewport_w, viewport_h;
	uint32_t scissor_x, scissor_y, scissor_w, scissor_h;
	const void *push;
	uint32_t push_len;
	struct { VkBuffer buf; uint64_t offset; } vbo[8];
	unsigned vbo_count;
	VkBuffer ibo;
	uint64_t ibo_offset;
	uint32_t index_count;
	int index_type;			/* VkIndexType */
	uint32_t vertex_count;
	int topology;			/* VkPrimitiveTopology */
	struct sweet_vk_tex *tex[16];
	unsigned tex_count;
	/* M7: a specialised CA pair (gen-ca-variants.py): texture slot k at sampled-image element 1 + k, sampler slot
	 * k (smp[k], VK_NULL_HANDLE = the default) at sampler element 1 + k, constexpr samplers cx[] (metal2vulkan's
	 * constexpr word, low 32 bits) at sampler elements 31 down to 32 - SWEET_VK_CA_CX, and with fetch a copy of
	 * the target from before the draw at sampled-image element 30 */
	int var;
	VkSampler smp[16];
	uint32_t cx[SWEET_VK_CA_CX];
	unsigned cx_count;
	int fetch;
	/* M6: app modules (buffer arguments as storage buffers in set 0): binding b = vertex buffer b (0..7) or
	 * fragment buffer b-16 (16..23); sbuf_mask has bit b set when sbuf[b] is bound */
	int app;
	struct { VkBuffer buf; uint64_t offset, range; } sbuf[24];
	uint32_t sbuf_mask;
	/* SMTL_PERF_GPU: handed back to the callback of sweet_vk_set_gpu_time_cb with this draw's GPU time; 0 = untimed */
	uint32_t perf_cookie;
	/* framebuffer fetch: the part of the target the draw can cover (its vertices' bounding box); fetch_w 0 = the
	 * whole scissor. Only that part is copied into the fetch shadow before the draw. */
	uint32_t fetch_x, fetch_y, fetch_w, fetch_h;
	/* opaque cover: the draw writes every pixel of [cover_x0, cover_x1) x [cover_y0, cover_y1) without blending and its
	 * shader never discards (SweetMetal.m smtl_cover_test); a merged pass it starts and covers skips its load */
	int cover;
	uint32_t cover_x0, cover_y0, cover_x1, cover_y1;
};
/*
 * SMTL_PERF_GPU: cb(cookie, draw_ns, copy_ns) for each timed draw once its batch has run. draw_ns = GPU timestamp
 * after the draw minus the one after the previous timed command of the batch (so it includes its barriers and its
 * framebuffer-fetch copy); copy_ns = the fetch copy's share of that. The batch's first draw is measured from a
 * timestamp written at the batch start. NULL turns timing off.
 */
void sweet_vk_set_gpu_time_cb(void (*cb)(uint32_t cookie, uint64_t draw_ns, uint64_t copy_ns));

int sweet_vk_ca_pipeline2(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor,
    int dst_factor, const uint32_t *vert, size_t vert_bytes, const uint32_t *frag, size_t frag_bytes,
    const struct ca_vertex_attr *attrs, unsigned attr_count, const struct ca_vertex_buf *bufs,
    unsigned buf_count, int topology, VkPipeline *pipeline, VkPipelineLayout *layout,
    VkRenderPass *pass);
int sweet_vk_ca_pipeline3(struct sweet_vk *vk, int vk_format, int blend_enable, int src_factor,
    int dst_factor, int src_alpha_factor, int dst_alpha_factor, int app, const uint32_t *vert, size_t vert_bytes,
    const uint32_t *frag, size_t frag_bytes, const struct ca_vertex_attr *attrs, unsigned attr_count,
    const struct ca_vertex_buf *bufs, unsigned buf_count, int topology, VkPipeline *pipeline,
    VkPipelineLayout *layout, VkRenderPass *pass);
int sweet_vk_ca_draw(struct sweet_vk *vk, const struct ca_draw *d);

/* M5: a sampler from Metal's descriptor fields (filter/address modes/max LOD). 0 on success. */
struct sweet_vk_sampler_params {
	int min_filter, mag_filter, mip_filter;
	int address_u, address_v, address_w;
	float max_lod, min_lod, lod_bias;
	int compare;
};
int sweet_vk_sampler_create(struct sweet_vk *vk, const struct sweet_vk_sampler_params *p, VkSampler *out);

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
