/*
 * panvk_drm_devices.c: the libdrm device enumeration PanVK needs on the PixOS cheetah port
 * (stage M1, docs/research/46).
 *
 * PanVK's vk_instance enumerates physical devices with drmGetDevices2() and then opens the
 * render node path to get an fd for pan_kmod_dev_create(). There is no DRM on iOS: the same
 * fake xf86drm.h that the Gallium build uses (pixelios-userland tools/mesa-csf 0001, extended
 * by tools/sweetmetal/mesa/0004) declares these calls, and sweet_drm_csf.c emulates every
 * panthor ioctl regardless of the fd. So one fake device with the render node "/dev/null"
 * is enough: open("/dev/null", O_RDWR) succeeds, stat() gives a stable rdev, and the fd is
 * only ever used as a token by drmIoctl().
 */
#include <stdlib.h>
#include <string.h>

#include "xf86drm.h"

#define FAKE_RENDER_NODE "/dev/null"

int
drmGetDevices2(uint32_t flags, drmDevicePtr devices[], int max_devices)
{
	drmDevicePtr device;
	char **nodes;

	(void)flags;
	if (devices == NULL || max_devices < 1) {
		return 1;
	}
	device = calloc(1, sizeof(*device));
	nodes = calloc(DRM_NODE_MAX, sizeof(*nodes));
	if (device == NULL || nodes == NULL) {
		free(device);
		free(nodes);
		return -1;
	}
	nodes[DRM_NODE_RENDER] = strdup(FAKE_RENDER_NODE);
	if (nodes[DRM_NODE_RENDER] == NULL) {
		free(nodes);
		free(device);
		return -1;
	}
	device->nodes = nodes;
	device->available_nodes = 1 << DRM_NODE_RENDER;
	device->bustype = DRM_BUS_PLATFORM;
	devices[0] = device;
	return 1;
}

void
drmFreeDevices(drmDevicePtr devices[], int count)
{
	if (devices == NULL) {
		return;
	}
	for (int i = 0; i < count; i++) {
		drmDevicePtr device = devices[i];

		if (device == NULL) {
			continue;
		}
		if (device->nodes != NULL) {
			for (int n = 0; n < DRM_NODE_MAX; n++) {
				free(device->nodes[n]);
			}
			free(device->nodes);
		}
		free(device);
		devices[i] = NULL;
	}
}

int
drmGetDevice2(int fd, uint32_t flags, drmDevicePtr *device)
{
	drmDevicePtr devices[1] = { NULL };

	(void)fd;
	if (device == NULL) {
		return -1;
	}
	if (drmGetDevices2(flags, devices, 1) != 1) {
		return -1;
	}
	*device = devices[0];
	return 0;
}

void
drmFreeDevice(drmDevicePtr *device)
{
	if (device == NULL || *device == NULL) {
		return;
	}
	drmFreeDevices(device, 1);
	*device = NULL;
}

/* wsi_common_drm.c compares two devices; every fake device is the same /dev/null node. */
int
drmDevicesEqual(drmDevicePtr a, drmDevicePtr b)
{
	if (a == NULL || b == NULL) {
		return 0;
	}
	return a == b || (a->bustype == b->bustype &&
	    a->available_nodes == b->available_nodes &&
	    a->nodes[DRM_NODE_RENDER] != NULL && b->nodes[DRM_NODE_RENDER] != NULL &&
	    strcmp(a->nodes[DRM_NODE_RENDER], b->nodes[DRM_NODE_RENDER]) == 0);
}
